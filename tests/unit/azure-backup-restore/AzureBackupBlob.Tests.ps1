#Requires -Version 7.4
#Requires -Modules Pester

# src/scripts/dr-pipeline/stage-modules/restore/azure-backup-blob.ps1, the restore provider azure-backup-blob.
# What it guards: the options (sourceStorageAccountId, containers at most 100, prefixes at most 5, stagingProfile closed or shared-key, and the common
# ones); an OPERATIONAL Blob backup restores only in place, over the source account, so the provider reads findRestorableTimeRanges and answers
# unavailable(in-place-only) with the range in a finding and creates nothing and never sends a restore request; a VAULTED backup
# restores to a new run-scoped storage account that is never the source account, through the vault's system-assigned identity, with one restore
# request, a validate-restore before it, the refs recorded before the call that creates their resource, and the restored refs, the timings and the
# findings of the restore-provider-result result.
# EVERYTHING HERE RESTS ON DOCUMENTATION: no Backup vault and no Blob backup instance were available to read, so every shape under
# tests/azure-backup-restore/fixtures/providers/azure-backup-blob is synthetic, built from the Learn quotes and labelled so, and no test name or
# message says that a restore of Blob was validated live. A shape that is only documented is marked "documented only" in the name of its test.
# az is never reached: the shim az of Enter-NoAzureGuard stands first on the PATH, and the tests answer in the scope of ScanEngine.Common, where the
# real Invoke-ScanAzRest calls it. Every test writes only under $TestDrive.
# The role of the vault identity on the target account is the CUSTOM role 'Forge Backup Blob Restore Target', which is defined with explicit actions (the fixture
# role-custom-blob-restore-target.json is synthetic). The provider reads it by name and hands the REAL role helper of the stage-module framework the definition EXACTLY as read, never a subset:
# a role that the helper refuses is never granted, so a definition that holds a star or a non-read action of Microsoft.Authorization is unavailable(role) with the reason
# role-definition-privileged (it is not filtered and the helper is not called), and a role that is not defined is unavailable(role) with custom-role-missing.
# unverified: whether the Backup service needs the lock actions of the built-in role (Microsoft.Authorization/locks/write and delete) to restore into an account that the run
# created. Documented only; a live restore will show it.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'A Pester mock body runs in another scope, where $script: is not the one of this file, so what the mocks record lives in one table in the global scope that AfterAll removes.')]
param()

BeforeDiscovery {
    # The limits of the options: the bound itself and one past it.
    $script:ContainerLimitCase = @(
        @{ Count = 1; Verdict = 'accepts' }
        @{ Count = 99; Verdict = 'accepts' }
        @{ Count = 100; Verdict = 'accepts' }
        @{ Count = 101; Verdict = 'refuses' }
        @{ Count = 150; Verdict = 'refuses' }
    )
    $script:PrefixLimitCase = @(
        @{ Count = 1; Verdict = 'accepts' }
        @{ Count = 4; Verdict = 'accepts' }
        @{ Count = 5; Verdict = 'accepts' }
        @{ Count = 6; Verdict = 'refuses' }
        @{ Count = 9; Verdict = 'refuses' }
    )
    $script:BadContainerCase = @(
        @{ Name = 'Upper'; Because = 'a capital letter' }
        @{ Name = 'ab'; Because = 'two characters' }
        @{ Name = ('a' * 64); Because = '64 characters' }
        @{ Name = 'a--b'; Because = 'two hyphens in a row' }
        @{ Name = '-abc'; Because = 'a leading hyphen' }
        @{ Name = 'abc-'; Because = 'a trailing hyphen' }
        @{ Name = 'a_b'; Because = 'an underscore' }
        @{ Name = 'a b'; Because = 'a space' }
        @{ Name = 'a/b'; Because = 'a slash' }
        @{ Name = 'abc.'; Because = 'a period' }
    )
    $script:GoodContainerCase = @(
        @{ Name = 'abc' }
        @{ Name = ('a' * 63) }
        @{ Name = 'a-b-c' }
        @{ Name = '0a1' }
    )
    $script:BadProfileCase = @(
        @{ Value = 'open'; Suffix = ''; Because = 'a word that is not a profile' }
        @{ Value = 'Closed'; Suffix = ''; Because = 'a capital letter' }
        @{ Value = 'SHARED-KEY'; Suffix = ''; Because = 'capitals' }
        @{ Value = 'closed'; Suffix = ' '; Because = 'a trailing space' }
        @{ Value = ''; Suffix = ''; Because = 'an empty text' }
        @{ Value = 'closed'; Suffix = [string][char]0x200B; Because = 'a zero-width space after the word' }
        @{ Value = 'shared'; Suffix = ([string][char]0x00AD + '-key'); Because = 'a soft hyphen inside the word' }
    )
    # The names of the options that the provider reads (a scan of its reads equals the declared names).
    $script:OptionNameCase = @(
        @{ Names = @('containers', 'index', 'prefixes', 'propagationBudgetSeconds', 'recoveryPoint', 'sourceStorageAccountId', 'stagingProfile', 'timeoutMinutes', 'vaultId') }
    )
    # The definitions of the custom role that the provider must refuse: the 15 actions of the role plus what the case adds, or the built-in role as recorded, under the name of the custom one.
    $script:PrivilegedDefinitionCase = @(
        @{ Case = 'the built-in role as observed (18 actions, the star read of Microsoft.Authorization and the two lock actions among them)'; Kind = 'observed'; Extra = $null }
        @{ Case = 'a star'; Kind = 'action'; Extra = '*' }
        @{ Case = 'a star inside an action'; Kind = 'action'; Extra = 'Microsoft.Storage/storageAccounts/*/read' }
        @{ Case = 'the star read of Microsoft.Authorization'; Kind = 'action'; Extra = 'Microsoft.Authorization/*/read' }
        @{ Case = 'the write of role assignments'; Kind = 'action'; Extra = 'Microsoft.Authorization/roleAssignments/write' }
        @{ Case = 'the write of locks'; Kind = 'action'; Extra = 'Microsoft.Authorization/locks/write' }
        @{ Case = 'the delete of locks'; Kind = 'action'; Extra = 'Microsoft.Authorization/locks/delete' }
        @{ Case = 'an action of Microsoft.Authorization that is not a read, in capitals'; Kind = 'action'; Extra = 'MICROSOFT.AUTHORIZATION/locks/write' }
        @{ Case = 'a non-read action of Microsoft.Authorization in a second block of permissions'; Kind = 'second-block'; Extra = 'Microsoft.Authorization/elevateAccess/action' }
        @{ Case = 'a star in the data actions'; Kind = 'data'; Extra = 'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/*' }
        @{ Case = 'a data action that is a number'; Kind = 'data-number'; Extra = $null }
    )
    # A definition that the one judge of AzureBackupRest calls invalid (the words of Disk: the descriptors list one set of four words): an action that is not text, an
    # empty action and a block of permissions that is not an object. Before the move Blob called the first two privileged.
    $script:InvalidDefinitionCase = @(
        @{ Case = 'an action that is not a text'; Kind = 'not-text'; Extra = $null }
        @{ Case = 'an empty action'; Kind = 'action'; Extra = '' }
        @{ Case = 'a block of permissions that is a text'; Kind = 'block-text'; Extra = $null }
    )
    # A definition that is fine but is not the plain fixture: the provider hands over every entry in the order read, none added and none left out.
    $script:ExactDefinitionCase = @(
        @{ Case = 'the actions are in two blocks of permissions' }
        @{ Case = 'an action is listed twice' }
        @{ Case = 'the actions are in another order' }
        @{ Case = 'an explicit read of Microsoft.Authorization is among them' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    # The lease of the provider is a file of the artifacts folder of the context, so a context that is not given a folder gets one of its own under TestDrive, and never the
    # folder that every test of the program shares (a lease there would make a later test meet an earlier one).
    $script:CommonNewContext = (Get-Command -Name New-RestoreTestContext -CommandType Function).ScriptBlock
    function New-RestoreTestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
        [CmdletBinding()]
        param([string]$RunId, [string]$SubscriptionId, [string]$Region, [string]$SourceCellRg, [string]$TwinRg, [int]$TtlMinutes, [pscustomobject]$Restore, [string]$ArtifactsDir)
        $forward = @{} + $PSBoundParameters
        if (-not $forward.ContainsKey('ArtifactsDir')) { $forward['ArtifactsDir'] = Join-Path $TestDrive ('blob-artifacts-' + [guid]::NewGuid().ToString('N')) }
        & $script:CommonNewContext @forward
    }
    $script:RepoRoot = Get-RestoreTestRepoRoot
    # What this file may remove at the end: only what it loaded itself. CI runs every file of tests/unit in one process.
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState

    $lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    foreach ($name in @('ScanEngine.Common', 'AzureBackupRest', 'ForgeRunTag', 'RestoreProvider', 'RestorePreflight', 'RestoreRole')) {
        Import-Module (Join-Path $lib "$name.psm1") -ErrorAction Stop
    }
    $script:ProviderPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'azure-backup-blob.ps1'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'providers' 'azure-backup-blob'
    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:PrincipalId = '22222222-2222-2222-2222-222222222222'
    $script:VaultId = "/subscriptions/$script:Sub/resourceGroups/rg-bv-example/providers/Microsoft.DataProtection/backupVaults/bv-example"
    $script:InstanceId = "$script:VaultId/backupInstances/bi-example"
    $script:PointId = "$script:InstanceId/recoveryPoints/rp0001"
    $script:SourceAccountId = "/subscriptions/$script:Sub/resourceGroups/rg-src-example/providers/Microsoft.Storage/storageAccounts/stsrcexample"
    $script:RoleGuid = '33333333-3333-3333-3333-333333333333'
    $script:RoleName = 'Forge Backup Blob Restore Target'
    $script:TwinGroupId = "/subscriptions/$script:Sub/resourceGroups/rg-forge-dt-test"

    # The raw text of the body of a fixture, with the placeholders of the principal and of the role mapped to made-up GUIDs. The text is kept as text, so that a date stays text.
    function Get-BlobFixtureText {
        param([Parameter(Mandatory)][string]$Name)
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir "$Name.json")).Replace('<guid-principal>', $script:PrincipalId).Replace('<guid-role>', $script:RoleGuid)
        $document = [System.Text.Json.JsonDocument]::Parse($text)
        try { $document.RootElement.GetProperty('body').GetRawText() }
        finally { $document.Dispose() }
    }

    # The role definition that the fake az answers for the custom role by its name: the synthetic fixture (the role exists in no subscription), or the same
    # definition with its permissions blocks replaced (a block is @{ Action = ...; DataAction = ... }) or under another name. A test never takes what it expects from the provider:
    # the actions that it expects come from the text that was built here (Get-RoleActionOf).
    function Get-RoleDefinitionText {
        param([object[]]$Permission = $null, [string]$Name = $script:RoleName)
        $text = Get-BlobFixtureText 'role-custom-blob-restore-target'
        if ($null -eq $Permission -and [string]::Equals($Name, $script:RoleName, [System.StringComparison]::Ordinal)) { return $text }
        $document = ConvertFrom-Json -InputObject $text
        $document.value[0].properties.roleName = $Name
        if ($null -ne $Permission) {
            $document.value[0].properties.permissions = @($Permission | ForEach-Object {
                    $actions = $(if ($null -eq $_['Action']) { @() } else { @($_['Action']) })
                    $data = $(if ($null -eq $_['DataAction']) { @() } else { @($_['DataAction']) })
                    [pscustomobject]@{ actions = $actions; dataActions = $data; notActions = @(); notDataActions = @() }
                })
        }
        ConvertTo-Json -InputObject $document -Depth 20 -Compress
    }

    # The actions of the first role definition of a text, in the order of its blocks of permissions: what a test expects the provider to hand over.
    function Get-RoleActionOf {
        param([Parameter(Mandatory)][string]$Text)
        $document = ConvertFrom-Json -InputObject $Text
        foreach ($permission in @($document.value[0].properties.permissions)) { foreach ($action in @($permission.actions)) { $action } }
    }

    # The built-in role as recorded (18 actions, the star read of Microsoft.Authorization and the two lock actions among them) under the name of the custom role: what a custom
    # role that was made as a copy of the built-in one looks like.
    function Get-ObservedRoleAsCustomText {
        $observed = (Import-AzureBackupFixture -Module 'azure-backup-vm' -Name 'role-storage-account-backup-contributor' -AsText).Replace('<guid-1>', $script:Sub).Replace('<guid-6>', $script:RoleGuid)
        $document = ConvertFrom-Json -InputObject $observed
        $document.value[0].properties.roleName = $script:RoleName
        ConvertTo-Json -InputObject $document -Depth 20 -Compress
    }

    # The text of a definition of one case of $script:PrivilegedDefinitionCase: the 15 actions of the custom role plus what the case adds.
    function Get-PrivilegedDefinitionText {
        param([Parameter(Mandatory)][string]$Kind, [AllowNull()][string]$Extra)
        $base = @(Get-RoleActionOf -Text (Get-RoleDefinitionText))
        switch -CaseSensitive ($Kind) {
            'observed' { Get-ObservedRoleAsCustomText }
            'action' { Get-RoleDefinitionText -Permission @(@{ Action = (@($base) + $Extra) }) }
            'second-block' { Get-RoleDefinitionText -Permission @(@{ Action = $base }, @{ Action = @($Extra) }) }
            'data' { Get-RoleDefinitionText -Permission @(@{ Action = $base; DataAction = @($Extra) }) }
            'data-number' { Get-RoleDefinitionText -Permission @(@{ Action = $base; DataAction = @(5) }) }
            'not-text' { Get-RoleDefinitionText -Permission @(@{ Action = (@($base) + 5) }) }
            'block-text' {
                $document = ConvertFrom-Json -InputObject (Get-RoleDefinitionText)
                $document.value[0].properties.permissions = @('a text')
                ConvertTo-Json -InputObject $document -Depth 20 -Compress
            }
        }
    }

    # A fake az that answers the reads of an operational or a vaulted backup instance; a call that no route answers is a violation of the state.
    function New-BlobWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a fake az in memory and changes no state.')]
        param(
            [string]$Vault = 'vault-system-identity',
            [string]$Ranges = 'restorable-time-ranges',
            [string]$Point = ''
        )
        $az = New-AzRestState
        $route = [System.Collections.Generic.List[hashtable]]::new()
        $route.Add(@{ Method = 'GET'; Pattern = '/backupVaults/bv-example$'; Json = (Get-BlobFixtureText $Vault) })
        $route.Add(@{ Method = 'GET'; Pattern = '/backupVaults/bv-example/backupInstances$'; Json = (Get-BlobFixtureText 'backup-instance-list') })
        $route.Add(@{ Method = 'GET'; Pattern = '/backupInstances/bi-example$'; Json = (Get-BlobFixtureText 'backup-instance') })
        # an instance with no vaulted point (the operational backups of these tests): the provider lists the points of the instance when none is handed and finds none
        $route.Add(@{ Method = 'GET'; Pattern = '/backupInstances/bi-example/recoveryPoints$'; Json = '{"value":[]}' })
        $route.Add(@{ Method = 'POST'; Pattern = '/backupInstances/bi-example/findRestorableTimeRanges$'; Json = (Get-BlobFixtureText $Ranges) })
        $route.Add(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Json = (Get-RoleDefinitionText) })
        if ($Point.Length -gt 0) { $route.Add(@{ Method = 'GET'; Pattern = '/recoveryPoints/rp0001$'; Json = (Get-BlobFixtureText $Point) }) }
        # the target account of a run is read before it is made: it is not there until a test says so
        $route.Add(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/blb[a-z0-9]+$'; Fail = @{ Status = 404; Code = 'ResourceNotFound' } })
        [void](Set-AzRestRoutes -State $az -Route $route.ToArray())
        $az
    }

    function New-BlobOption {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a hashtable in memory and changes no state.')]
        param([hashtable]$Override = @{})
        $option = @{ vaultId = $script:VaultId; sourceStorageAccountId = $script:SourceAccountId; containers = @('container-a') }
        foreach ($key in $Override.Keys) {
            if ($null -eq $Override[$key]) { $option.Remove($key) }
            else { $option[$key] = $Override[$key] }
        }
        $option
    }

    # The provider runs as the framework runs it: a script that is called with the context and the options; the output is whatever it wrote.
    function Invoke-BlobProvider {
        param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Option = (New-BlobOption), [switch]$Preflight)
        if ($Preflight) { return @(& $script:ProviderPath -Context $Context -Options $Option -Preflight) }
        @(& $script:ProviderPath -Context $Context -Options $Option)
    }

    # The calls of the fake az that are not a read: a PUT, a PATCH, a DELETE and every POST that is not the read-only one of the ranges. The list is returned
    # whole (a unary comma): read its Count from the call and never wrap the call in @().
    function Get-NonReadCall {
        param([Parameter(Mandatory)][pscustomobject]$State)
        , @($State.Calls | Where-Object { $_.Method -cne 'GET' -and -not ($_.Method -ceq 'POST' -and $_.Path -match '/findRestorableTimeRanges$') })
    }

    function Get-CallBy {
        param([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Pattern)
        , @($State.Calls | Where-Object { $_.Method -ceq $Method -and $_.Path -match $Pattern })
    }

    # The check of an id, or $null.
    function Get-CheckOf {
        param([Parameter(Mandatory)][object]$Answer, [Parameter(Mandatory)][string]$Id)
        $match = @($Answer.checks | Where-Object { $_.id -ceq $Id })
        if ($match.Count -eq 0) { return $null }
        $match[0]
    }
}

AfterAll {
    Remove-Variable -Name BlobMockState -Scope Global -ErrorAction SilentlyContinue
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the provider script, as a script (the rules of every provider of the stage-module framework and the azure-backup-restore group)' {

    BeforeAll {
        $script:Text = [System.IO.File]::ReadAllText($script:ProviderPath)
        $tokens = $null
        $errors = $null
        $script:Tree = [System.Management.Automation.Language.Parser]::ParseInput($script:Text, [ref]$tokens, [ref]$errors)
        $script:ParseErrors = @($errors)
    }

    It 'exists and parses without an error' {
        Test-Path -LiteralPath $script:ProviderPath -PathType Leaf | Should -BeTrue
        $script:ParseErrors.Count | Should -Be 0
    }

    It 'takes the parameters of the entrypoint: a mandatory Context, an Options table and the switch Preflight' {
        $parameter = @($script:Tree.ParamBlock.Parameters)
        @($parameter | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Be @('Context', 'Options', 'Preflight')
        $context = $parameter | Where-Object { $_.Name.VariablePath.UserPath -ceq 'Context' }
        @($context.Attributes | Where-Object { $_.TypeName.Name -ceq 'Parameter' }).Count | Should -Be 1
        $context.StaticType.Name | Should -BeExactly 'PSObject'
        ($parameter | Where-Object { $_.Name.VariablePath.UserPath -ceq 'Options' }).StaticType.Name | Should -BeExactly 'Hashtable'
        ($parameter | Where-Object { $_.Name.VariablePath.UserPath -ceq 'Preflight' }).StaticType.Name | Should -BeExactly 'SwitchParameter'
    }

    It 'declares no SupportsShouldProcess and no WhatIf parameter (the helper has no WhatIf mode); its one -WhatIf is the explicit false on the call of the executor that removes what this call created' {
        $script:Text | Should -Not -Match 'SupportsShouldProcess'
        $ask = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member.Extent.Text -match '\A(?i:ShouldProcess|ShouldContinue)\z' }, $true))
        $ask.Count | Should -Be 0
        $declared = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.ParameterAst] -and $node.Name.VariablePath.UserPath -match '\A(?i:WhatIf|Confirm)\z' }, $true))
        $declared.Count | Should -Be 0
        $use = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandParameterAst] -and $node.ParameterName -match '\A(?i:WhatIf|Confirm)\z' }, $true))
        $use.Count | Should -Be 1
        $use[0].Parent.GetCommandName() | Should -BeExactly 'Invoke-RestoreCleanup'
        $use[0].Argument.Extent.Text | Should -BeExactly '$false'
        ([regex]::Matches($script:Text, '(?i)\bWhatIf\b')).Count | Should -Be 1
    }

    It 'imports the libraries at its top with a plain Import-Module of a path, never with -Force or -Global (the way the mock providers of the stage-module framework do)' {
        $import = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($node.GetCommandName(), 'Import-Module', [System.StringComparison]::OrdinalIgnoreCase) }, $true))
        $import.Count | Should -BeGreaterOrEqual 4
        foreach ($call in $import) {
            @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName }) | Should -Not -Contain 'Force'
            @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName }) | Should -Not -Contain 'Global'
            $call.Extent.Text | Should -Match "'(AzureBackupRest|AzureBackupRecoveryPoint|ForgeRunTag|RestoreProvider|RestorePreflight|RestoreRole|ScanEngine\.Common)\.psm1'"
        }
    }

    It 'writes no api-version value (the doors add it), no GUID, no removal verb, no Write-Host, no direct az, no web cmdlet and no non-ASCII character' {
        $script:Text | Should -Not -Match '(?i)api-version\s*[=:]'
        $script:Text | Should -Not -Match '[0-9]{4}-[0-9]{2}-[0-9]{2}'
        $script:Text | Should -Not -Match '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
        $script:Text | Should -Not -Match 'Write-Host'
        $script:Text | Should -Not -Match '(?i)\b(Invoke-RestMethod|Invoke-WebRequest|Invoke-CleanupDelete)\b'
        $script:Text | Should -Not -Match '(?m)^\s*&?\s*az\s'
        $script:Text | Should -Not -Match '[^\x00-\x7F]'
        $delete = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and [string]::Equals($node.Value, 'DELETE', [System.StringComparison]::OrdinalIgnoreCase) }, $true))
        $delete.Count | Should -Be 0
        $removal = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -match '(?i)^Remove-Az' }, $true))
        $removal.Count | Should -Be 0
    }

    It 'holds a try whose finally calls Invoke-RestoreCleanup (the generic suite checks it by AST)' {
        $try = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $node.Finally }, $true))
        $found = @($try | Where-Object {
                @($_.Finally.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($node.GetCommandName(), 'Invoke-RestoreCleanup', [System.StringComparison]::OrdinalIgnoreCase) }, $true)).Count -gt 0
            })
        $found.Count | Should -BeGreaterOrEqual 1
    }

    It 'reads its options with literal keys only, never passes the table whole, and reads exactly the declared names' -ForEach $script:OptionNameCase {
        $variable = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and [string]::Equals($node.VariablePath.UserPath, 'Options', [System.StringComparison]::OrdinalIgnoreCase) }, $true))
        $name = [System.Collections.Generic.List[string]]::new()
        foreach ($use in $variable) {
            $parent = $use.Parent
            if ($parent -is [System.Management.Automation.Language.ParameterAst]) { continue }
            if ($parent -is [System.Management.Automation.Language.IndexExpressionAst] -and [object]::ReferenceEquals($parent.Target, $use)) {
                $parent.Index | Should -BeOfType ([System.Management.Automation.Language.StringConstantExpressionAst])
                $name.Add([string]$parent.Index.Value)
                continue
            }
            throw "the table of options is used in another way than `$Options['name']: $($parent.Extent.Text)"
        }
        @($name | Sort-Object -Unique -CaseSensitive) | Should -Be $Names
    }

    It 'holds no hashtable or object literal with both a Twin key and a Restore key: a context is built by New-StageContext only' {
        $literal = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true))
        foreach ($table in $literal) {
            $key = @($table.KeyValuePairs | ForEach-Object { $_.Item1.Extent.Text.Trim("'", '"') })
            ($key -contains 'Twin' -and $key -contains 'Restore') | Should -BeFalse
        }
    }

    It 'keeps the actions that the custom role of the vault identity must hold in the one table of the actions, as pairs of the kind target; they are the 15 actions of the synthetic definition: explicit, no star, no write of Microsoft.Authorization (the role is written from them)' {
        $function = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Get-ActionTable' }, $true))
        $function.Count | Should -Be 1
        $table = @(& ([scriptblock]::Create($function[0].Extent.Text + "`nGet-ActionTable")))
        $role = @($table | Where-Object { $_.Scope -ceq 'target' } | ForEach-Object { $_.Action })
        $role.Count | Should -Be 15
        @($role | Sort-Object -Unique -CaseSensitive).Count | Should -Be 15
        @($role | Where-Object { $_.Contains('*') }).Count | Should -Be 0
        @($role | Where-Object { $_ -like 'Microsoft.Authorization/*' -and $_ -notlike '*/read' }).Count | Should -Be 0
        $fromDefinition = @(Get-RoleActionOf -Text (Get-RoleDefinitionText))
        (@($role | Sort-Object -CaseSensitive) -join '|') | Should -BeExactly (@($fromDefinition | Sort-Object -CaseSensitive) -join '|')
        @($table | ForEach-Object { $_.Scope } | Sort-Object -Unique -CaseSensitive) | Should -Be @('target', 'twin', 'vault')
    }

    It 'names the custom role once, in one constant block (the name that the descriptor identityRoles must agree with): Forge Backup Blob Restore Target' {
        $assignment = @($script:Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$roleName' }, $true))
        $assignment.Count | Should -Be 1
        $assignment[0].Right.Extent.Text | Should -BeExactly "'Forge Backup Blob Restore Target'"
    }
}

Describe 'the options' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
        $script:Az = New-BlobWorld
    }

    It 'answers unavailable(customer-config) and reads nothing when <Name>' -ForEach @(
        @{ Name = 'vaultId is missing'; Override = @{ vaultId = $null }; Reason = 'vault-id-missing' }
        @{ Name = 'vaultId is an empty text (an absent vault is $null or an empty text: one word, vault-id-missing, in the four providers)'; Override = @{ vaultId = '' }; Reason = 'vault-id-missing' }
        @{ Name = 'recoveryPoint has an empty text for its id (a named point that is not a point)'; Override = @{ recoveryPoint = @{ id = '' } }; Reason = 'recovery-point-not-of-vault' }
        @{ Name = 'recoveryPoint has a blank id, white space only (Blob refuses it like an empty text)'; Override = @{ recoveryPoint = @{ id = '   ' } }; Reason = 'recovery-point-not-of-vault' }
        @{ Name = 'vaultId is not an id'; Override = @{ vaultId = 'bv-example' }; Reason = 'vault-id-invalid' }
        @{ Name = 'vaultId is the id of a Recovery Services vault, which is not a Backup vault'; Override = @{ vaultId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-v/providers/Microsoft.RecoveryServices/vaults/rsv-example' }; Reason = 'vault-id-invalid' }
        @{ Name = 'vaultId is a list of one id (a table is no scalar)'; Override = @{ vaultId = @('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-bv-example/providers/Microsoft.DataProtection/backupVaults/bv-example') }; Reason = 'vault-id-invalid' }
        @{ Name = 'sourceStorageAccountId is missing'; Override = @{ sourceStorageAccountId = $null }; Reason = 'source-account-id-missing' }
        @{ Name = 'sourceStorageAccountId is not a storage account id'; Override = @{ sourceStorageAccountId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-src/providers/Microsoft.Compute/disks/d1' }; Reason = 'source-account-id-invalid' }
        @{ Name = 'sourceStorageAccountId is a list of one id'; Override = @{ sourceStorageAccountId = @('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-src-example/providers/Microsoft.Storage/storageAccounts/stsrcexample') }; Reason = 'source-account-id-invalid' }
    ) {
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override $Override) -Preflight
        $answer.Count | Should -Be 1
        $check = @($answer[0].checks)
        $check.Count | Should -Be 1
        $check[0].id | Should -BeExactly 'customer-config'
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -BeExactly $Reason
        $script:Az.Calls.Count | Should -Be 0
        $script:Az.Violations.Count | Should -Be 0
    }

    It 'refuses an empty text for the id of the recovery point also when the context holds a valid point, and reads nothing: the empty text is a named point and is never taken for an absent one' {
        $script:Context.Restore.RecoveryPoint = [pscustomobject]@{ id = $script:PointId }
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ recoveryPoint = @{ id = '' } }) -Preflight
        $check = @($answer[0].checks)
        $check.Count | Should -Be 1
        $check[0].id | Should -BeExactly 'customer-config'
        $check[0].reason | Should -BeExactly 'recovery-point-not-of-vault'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'creates nothing and writes no ref for an empty text for the id of the recovery point, in a real call as in the pre-flight' {
        $result = (Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ recoveryPoint = @{ id = '' } }))[0]
        $unavailable = @($result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' })
        @($unavailable | ForEach-Object { $_.id }) | Should -Be @('customer-config')
        $unavailable[0].reason | Should -BeExactly 'recovery-point-not-of-vault'
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        (Get-NonReadCall -State $script:Az).Count | Should -Be 0
        $script:Az.Calls.Count | Should -Be 0
        @($script:Context.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'does not refuse an id of the recovery point that is not a text as an empty one: it is read as no point, as before (only the empty text is refused as such)' {
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ recoveryPoint = @{ id = 5 } }) -Preflight
        Get-CheckOf -Answer $answer[0] -Id 'customer-config' | Should -BeNullOrEmpty
    }

    It '<Verdict> <Count> containers' -ForEach $script:ContainerLimitCase {
        $list = @(1..$Count | ForEach-Object { 'c' + $_.ToString('D3') })
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ containers = $list }) -Preflight
        $check = Get-CheckOf -Answer $answer[0] -Id 'customer-config'
        if ($Verdict -ceq 'refuses') {
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -BeExactly 'containers-limit'
            $script:Az.Calls.Count | Should -Be 0
        }
        else { $check | Should -BeNullOrEmpty }
    }

    It '<Verdict> <Count> prefixes' -ForEach $script:PrefixLimitCase {
        $list = @(1..$Count | ForEach-Object { 'p' + $_ })
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ prefixes = $list }) -Preflight
        $check = Get-CheckOf -Answer $answer[0] -Id 'customer-config'
        if ($Verdict -ceq 'refuses') {
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -BeExactly 'prefixes-limit'
            $script:Az.Calls.Count | Should -Be 0
        }
        else { $check | Should -BeNullOrEmpty }
    }

    It 'refuses a container named <Name> (<Because>) and reads nothing' -ForEach $script:BadContainerCase {
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ containers = @('container-a', $Name) }) -Preflight
        $check = Get-CheckOf -Answer $answer[0] -Id 'customer-config'
        $check.reason | Should -BeExactly 'container-name-invalid'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'accepts a container named <Name>' -ForEach $script:GoodContainerCase {
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ containers = @($Name) }) -Preflight
        Get-CheckOf -Answer $answer[0] -Id 'customer-config' | Should -BeNullOrEmpty
    }

    It 'takes a bare text as a list of one container, and refuses a nested list, a number and an empty name' -ForEach @(
        @{ Value = 'container-a'; Verdict = 'accepts' }
        @{ Value = @('container-a'); Verdict = 'accepts' }
        @{ Value = @('container-a', 'container-b'); Verdict = 'accepts' }
        @{ Value = @(, @('container-a', 'container-b')); Verdict = 'refuses' }
        @{ Value = 5; Verdict = 'refuses' }
        @{ Value = @('container-a', ''); Verdict = 'refuses' }
        @{ Value = @('container-a', $null); Verdict = 'refuses' }
        @{ Value = @{ name = 'container-a' }; Verdict = 'refuses' }
    ) {
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ containers = $Value }) -Preflight
        $check = Get-CheckOf -Answer $answer[0] -Id 'customer-config'
        if ($Verdict -ceq 'refuses') { $check.reason | Should -BeIn @('container-name-invalid', 'containers-invalid') }
        else { $check | Should -BeNullOrEmpty }
    }

    It 'refuses a prefix that holds a control character, is empty or is longer than 1,024 characters, and accepts one of 1,024' -ForEach @(
        @{ Value = @("a`nb"); Verdict = 'refuses' }
        @{ Value = @("a`tb"); Verdict = 'refuses' }
        @{ Value = @(''); Verdict = 'refuses' }
        @{ Value = @(('p' * 1025)); Verdict = 'refuses' }
        @{ Value = @(('p' * 1024)); Verdict = 'accepts' }
        @{ Value = @('folder/sub'); Verdict = 'accepts' }
        @{ Value = 'folder'; Verdict = 'accepts' }
        @{ Value = @(, @('a', 'b')); Verdict = 'refuses' }
    ) {
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ prefixes = $Value }) -Preflight
        $check = Get-CheckOf -Answer $answer[0] -Id 'customer-config'
        if ($Verdict -ceq 'refuses') { $check.reason | Should -BeIn @('prefix-invalid', 'prefixes-invalid') }
        else { $check | Should -BeNullOrEmpty }
    }

    It 'accepts the stagingProfile closed and shared-key and takes closed when the option is absent' -ForEach @(
        @{ Value = 'closed' }
        @{ Value = 'shared-key' }
        @{ Value = $null }
    ) {
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ stagingProfile = $Value }) -Preflight
        Get-CheckOf -Answer $answer[0] -Id 'customer-config' | Should -BeNullOrEmpty
    }

    It 'refuses the stagingProfile <Value> followed by <Suffix> (<Because>) and reads nothing: an unknown value is never sent' -ForEach $script:BadProfileCase {
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ stagingProfile = "$Value$Suffix" }) -Preflight
        $check = Get-CheckOf -Answer $answer[0] -Id 'customer-config'
        $check.reason | Should -BeExactly 'staging-profile-invalid'
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'checks the options before it reads anything, in the real run too: a refused option sends no call and returns the unavailable check with no recovery point and no timing' {
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ containers = @(1..101 | ForEach-Object { 'c' + $_.ToString('D3') }) })
        $answer.Count | Should -Be 1
        $result = $answer[0]
        (Get-CheckOf -Answer $result.preflight -Id 'customer-config').state | Should -BeExactly 'unavailable'
        $result.recoveryPoint | Should -BeNullOrEmpty
        foreach ($member in @('requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt')) { $result.$member | Should -BeNullOrEmpty }
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
        $script:Az.Calls.Count | Should -Be 0
    }
}

Describe 'an OPERATIONAL Blob backup: in-place-only, nothing created (documented only, no Blob instance was available to read)' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
        $script:Az = New-BlobWorld
    }

    It 'passes the pre-flight with no check (nothing is created, so nothing applies), after one read of the range, and writes nothing' {
        $answer = Invoke-BlobProvider -Context $script:Context -Preflight
        $answer.Count | Should -Be 1
        @($answer[0].checks).Count | Should -Be 0
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/findRestorableTimeRanges$').Count | Should -Be 1
        (Get-NonReadCall -State $script:Az).Count | Should -Be 0
        $script:Az.Violations.Count | Should -Be 0
    }

    It 'returns exactly one restore-provider-result result: the unavailable check in-place-only, no recovery point, no timing, no ref, and the range in one finding' {
        $answer = Invoke-BlobProvider -Context $script:Context
        $answer.Count | Should -Be 1
        $result = $answer[0]
        @($result.preflight.checks).Count | Should -Be 1
        $result.preflight.checks[0].id | Should -BeExactly 'in-place-only'
        $result.preflight.checks[0].state | Should -BeExactly 'unavailable'
        $result.preflight.checks[0].reason | Should -BeExactly 'in-place-only'
        $result.recoveryPoint | Should -BeNullOrEmpty
        foreach ($member in @('requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt')) { $result.$member | Should -BeNullOrEmpty }
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        @($result.findings).Count | Should -Be 1
        $finding = $result.findings[0]
        $finding.severity | Should -BeExactly 'info'
        $finding.category | Should -BeExactly 'recovery'
        $finding.title | Should -Match '2026-10-20'
        $finding.title | Should -Match '2026-11-10'
        $finding.title | Should -Match '2 restorable range'
        $finding.title | Should -Match 'in place'
        $finding.resourceRef | Should -BeExactly $script:InstanceId
    }

    It 'turns into a valid stage-module result with the coverage unavailable(in-place-only) and the finding unchanged (the stage-module framework conversion; the failure of the schema would throw)' {
        $result = (Invoke-BlobProvider -Context $script:Context)[0]
        $stage = ConvertTo-RestoreModuleResult -Result $result
        $stage.coverage.state | Should -BeExactly 'unavailable'
        $stage.coverage.reason | Should -BeExactly 'in-place-only'
        @($stage.findings).Count | Should -Be 1
        $stage.module.id | Should -BeExactly 'azure-backup-blob'
        $result.provider.kind | Should -BeExactly 'native'
    }

    It 'sends no restore request, no validate-restore, no write of any kind, and creates no target account (zero of each)' {
        [void](Invoke-BlobProvider -Context $script:Context)
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 0
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/validateRestore$').Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Method -in @('PUT', 'PATCH', 'DELETE') }).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Path -match 'Microsoft\.Storage' }).Count | Should -Be 0
        (Get-NonReadCall -State $script:Az).Count | Should -Be 0
        @((Get-AzureBackupCallLog).Entries | Where-Object { $_.action -ceq 'restore' }).Count | Should -Be 0
        @($script:Context.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'asks the ranges of the operational store for the last 364 days, ending now, as UTC instants, and sends nothing else in the body' {
        $before = [datetime]::UtcNow
        [void](Invoke-BlobProvider -Context $script:Context)
        $after = [datetime]::UtcNow
        $call = (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/findRestorableTimeRanges$')[0]
        $call.Path | Should -BeExactly "$script:InstanceId/findRestorableTimeRanges"
        $call.ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family DataProtection)
        @($call.Body.Keys | Sort-Object) | Should -Be @('endTime', 'sourceDataStoreType', 'startTime')
        $call.Body['sourceDataStoreType'] | Should -BeExactly 'OperationalStore'
        # The fake reads the file of the body the way ConvertFrom-Json does, which turns a date text into a date: a date has to be of the kind Utc, a text has to end in Z.
        $instant = @{}
        foreach ($name in @('startTime', 'endTime')) {
            $value = $call.Body[$name]
            if ($value -is [datetime]) {
                $value.Kind | Should -Be ([System.DateTimeKind]::Utc)
                $instant[$name] = $value
            }
            else {
                $value | Should -Match '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,7})?Z\z'
                $instant[$name] = [datetime]::Parse($value, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal)
            }
        }
        $end = $instant['endTime']
        $start = $instant['startTime']
        $end | Should -BeGreaterOrEqual $before.AddSeconds(-1)
        $end | Should -BeLessOrEqual $after.AddSeconds(1)
        ($end - $start).TotalDays | Should -BeGreaterThan 363.99
        ($end - $start).TotalDays | Should -BeLessThan 364.01
    }

    It 'sends the range request through the Backup door: method POST, family DataProtection, action restorable-time-ranges, and nothing else that is not a read' {
        [void](Invoke-BlobProvider -Context $script:Context)
        $log = (Get-AzureBackupCallLog).Entries
        @($log | Where-Object { $_.method -ceq 'POST' }).Count | Should -Be 1
        $post = @($log | Where-Object { $_.method -ceq 'POST' })[0]
        $post.family | Should -BeExactly 'DataProtection'
        $post.action | Should -BeExactly 'restorable-time-ranges'
        @($log | Where-Object { $_.method -cne 'GET' -and $_.method -cne 'POST' }).Count | Should -Be 0
    }

    It 'finds the instance by the source storage account of the option, ignoring letter case, and ignores the other instance of the vault' {
        $option = New-BlobOption -Override @{ sourceStorageAccountId = $script:SourceAccountId.ToUpperInvariant() }
        [void](Invoke-BlobProvider -Context $script:Context -Option $option)
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/backupInstances/bi-example/findRestorableTimeRanges$').Count | Should -Be 1
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/bi-other/').Count | Should -Be 0
    }

    It 'answers unavailable(customer-config) when the vault holds no instance of the source account, and when it holds two' -ForEach @(
        @{ Source = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-src-example/providers/Microsoft.Storage/storageAccounts/stnobackup'; Reason = 'backup-instance-not-found' }
    ) {
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ sourceStorageAccountId = $Source }) -Preflight
        $check = Get-CheckOf -Answer $answer[0] -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly $Reason
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/findRestorableTimeRanges$').Count | Should -Be 0
    }

    It 'answers unavailable(customer-config) with backup-instance-ambiguous when two instances name the source account' {
        $two = (Get-BlobFixtureText 'backup-instance-list').Replace('stother', 'stsrcexample')
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupVaults/bv-example/backupInstances$'; Json = $two }))
        $answer = Invoke-BlobProvider -Context $script:Context -Preflight
        (Get-CheckOf -Answer $answer[0] -Id 'customer-config').reason | Should -BeExactly 'backup-instance-ambiguous'
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/findRestorableTimeRanges$').Count | Should -Be 0
    }

    It 'follows the next page of the instance list (the query parameters of the link, no more) and stops after 10 pages with backup-instance-list-incomplete' {
        $vault = $script:VaultId
        $page = {
            param($Call)
            $number = 1
            if ($Call.UriParameter.ContainsKey('$skiptoken')) { $number = [int]($Call.UriParameter['$skiptoken'].Substring(1)) + 1 }
            [pscustomobject]@{ value = @(); nextLink = "https://management.azure.com$vault/backupInstances?api-version=2026-07-01&`$skiptoken=t$number" }
        }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupVaults/bv-example/backupInstances$'; Reply = $page }))
        $answer = Invoke-BlobProvider -Context $script:Context -Preflight
        (Get-CheckOf -Answer $answer[0] -Id 'customer-config').reason | Should -BeExactly 'backup-instance-list-incomplete'
        (Get-CallBy -State $script:Az -Method 'GET' -Pattern '/backupVaults/bv-example/backupInstances$').Count | Should -Be 10
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/findRestorableTimeRanges$').Count | Should -Be 0
    }

    It 'reads the next page when the instance is on it, with the token of the link decoded and the api-version of the link left out' {
        $vault = $script:VaultId
        $body = Get-BlobFixtureText 'backup-instance-list'
        $seen = [System.Collections.Generic.List[string]]::new()
        $reply = {
            param($Call)
            if (-not $Call.UriParameter.ContainsKey('$skiptoken')) { return [pscustomobject]@{ value = @(); nextLink = "https://management.azure.com$vault/backupInstances?api-version=2026-07-01&`$skiptoken=abc%3D" } }
            $seen.Add(([string]$Call.UriParameter['$skiptoken'] + '|' + ($Call.UriParameter.Keys -join ',')))
            ConvertFrom-Json -InputObject $body
        }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupVaults/bv-example/backupInstances$'; Reply = $reply }))
        $answer = Invoke-BlobProvider -Context $script:Context -Preflight
        @($answer[0].checks).Count | Should -Be 0
        $seen.Count | Should -Be 1
        $seen[0] | Should -BeExactly 'abc=|$skiptoken'
    }

    It 'stops with backup-instance-list-incomplete when the next link leads elsewhere, holds no token or repeats a parameter' -ForEach @(
        @{ Link = 'https://elsewhere.invalid/x?$skiptoken=1' }
        @{ Link = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-bv-example/providers/Microsoft.DataProtection/backupVaults/other/backupInstances?$skiptoken=1' }
        @{ Link = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-bv-example/providers/Microsoft.DataProtection/backupVaults/bv-example/backupInstances?api-version=2026-07-01' }
        @{ Link = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-bv-example/providers/Microsoft.DataProtection/backupVaults/bv-example/backupInstances?$skiptoken=1&$skiptoken=2' }
        @{ Link = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-bv-example/providers/Microsoft.DataProtection/backupVaults/bv-example/backupInstances?novalue' }
    ) {
        $link = $Link
        $reply = { [pscustomobject]@{ value = @(); nextLink = $link } }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupVaults/bv-example/backupInstances$'; Reply = $reply }))
        $answer = Invoke-BlobProvider -Context $script:Context -Preflight
        (Get-CheckOf -Answer $answer[0] -Id 'customer-config').reason | Should -BeExactly 'backup-instance-list-incomplete'
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/findRestorableTimeRanges$').Count | Should -Be 0
    }

    It 'answers unavailable(retention) when no vaulted point is handed over and the instance has no operational range: nothing to restore from, no finding of a range' {
        $script:Az = New-BlobWorld -Ranges 'restorable-time-ranges-empty'
        $answer = Invoke-BlobProvider -Context $script:Context -Preflight
        $check = Get-CheckOf -Answer $answer[0] -Id 'retention'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Not -BeNullOrEmpty
        $result = (Invoke-BlobProvider -Context $script:Context)[0]
        (Get-CheckOf -Answer $result.preflight -Id 'retention').state | Should -BeExactly 'unavailable'
        (Get-CheckOf -Answer $result.preflight -Id 'in-place-only') | Should -BeNullOrEmpty
        @($result.findings).Count | Should -Be 0
        (ConvertTo-RestoreModuleResult -Result $result).coverage.reason | Should -BeExactly 'retention'
    }

    It 'takes a handed recovery point that is OperationalStore only for no vaulted point: it reads the range and answers in-place-only' {
        $script:Az = New-BlobWorld -Point 'recovery-point-operational'
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $result = (Invoke-BlobProvider -Context $script:Context -Option $option)[0]
        $result.preflight.checks[0].id | Should -BeExactly 'in-place-only'
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/findRestorableTimeRanges$').Count | Should -Be 1
        (Get-NonReadCall -State $script:Az).Count | Should -Be 0
    }

    It 'answers unavailable(customer-config) when the handed recovery point is not a point of an instance of the vault' {
        $other = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-bv-other/providers/Microsoft.DataProtection/backupVaults/bv-other/backupInstances/bi-example/recoveryPoints/rp0001'
        $answer = Invoke-BlobProvider -Context $script:Context -Option (New-BlobOption -Override @{ recoveryPoint = @{ id = $other } }) -Preflight
        (Get-CheckOf -Answer $answer[0] -Id 'customer-config').reason | Should -BeExactly 'recovery-point-not-in-vault'
        $script:Az.Calls.Count | Should -Be 0
    }
}

Describe 'a VAULTED Blob backup, pre-flight (the shapes are synthetic, no Backup vault was available to read)' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
        $script:Az = New-BlobWorld -Point 'recovery-point-vaulted'
        # What the mocks of this file record lives in one global table (a mock body runs in another scope, where $script: is not the one of this file); AfterAll removes it.
        $global:BlobMockState = @{ Verdict = @{}; CoreInput = $null; CoreCalls = 0 }
        $script:Mock = $global:BlobMockState
        # The core checks are a seam: the stage-module framework reads a Recovery Services vault only, so the real private-endpoint and private-dns checks cannot pass for a Backup vault
        # (see the test of the real function below); here they answer from Verdict and the test reads what the provider asked.
        Mock Test-RestorePreflight {
            $state = $global:BlobMockState
            $state.CoreCalls = $state.CoreCalls + 1
            $state.CoreInput = $Checks
            [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $_.Id; state = $(if ($state.Verdict.ContainsKey($_.Id)) { 'unavailable' } else { 'pass' }); reason = $(if ($state.Verdict.ContainsKey($_.Id)) { $state.Verdict[$_.Id] } else { $null }) } }) }
        }
    }

    It 'asks the checks in their fixed order, passes them all for a vault with a system-assigned identity, and sends no write and no POST' {
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        $answer.Count | Should -Be 1
        (@($answer[0].checks) | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'vault-identity,role,private-endpoint,private-dns,retention'
        @($answer[0].checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
        @($answer[0].checks | Where-Object { $null -ne $_.reason }).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $script:Az.Violations.Count | Should -Be 0
        $script:Mock.CoreCalls | Should -Be 1
    }

    It 'gives the core checks the inputs that the stage-module framework reads: the role requirement at the vault and at the twin group, the Backup vault and the workload blob' {
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        [void](Invoke-BlobProvider -Context $script:Context -Option $option -Preflight)
        $entry = @($script:Mock.CoreInput)
        (@($entry | ForEach-Object { $_.Id }) -join ',') | Should -BeExactly 'role,private-endpoint,private-dns'
        $role = $entry[0]
        $requirement = @($role.Requirement)
        $requirement.Count | Should -Be 2
        $requirement[0].Scope | Should -BeExactly $script:VaultId
        $requirement[1].Scope | Should -BeExactly $script:TwinGroupId
        # The one table of the Azure actions of this provider, by the scope that each needs: the descriptor and the action-map rows are written from it.
        @($requirement[0].Action | Sort-Object) | Should -Be @(
            'Microsoft.DataProtection/backupVaults/backupInstances/findRestorableTimeRanges/action'
            'Microsoft.DataProtection/backupVaults/backupInstances/read'
            'Microsoft.DataProtection/backupVaults/backupInstances/recoveryPoints/read'
            'Microsoft.DataProtection/backupVaults/backupInstances/restore/action'
            'Microsoft.DataProtection/backupVaults/backupInstances/validateRestore/action'
            'Microsoft.DataProtection/backupVaults/backupJobs/read'
            'Microsoft.DataProtection/backupVaults/read'
        )
        @($requirement[1].Action | Sort-Object) | Should -Be @(
            'Microsoft.Authorization/roleAssignments/delete'
            'Microsoft.Authorization/roleAssignments/write'
            'Microsoft.Authorization/roleDefinitions/read'
            'Microsoft.Storage/storageAccounts/delete'
            'Microsoft.Storage/storageAccounts/read'
            'Microsoft.Storage/storageAccounts/write'
        )
        $entry[1].VaultId | Should -BeExactly $script:VaultId
        $entry[1].Workload | Should -BeExactly 'blob'
        $entry[2].VaultId | Should -BeExactly $script:VaultId
    }

    It 'takes the vault identity as unavailable(vault-identity) when <Name>, and never enables one' -ForEach @(
        @{ Name = 'the vault has only a user-assigned identity'; Vault = 'vault-user-assigned-only' }
        @{ Name = 'the vault has no identity member'; Vault = 'vault-no-identity' }
    ) {
        $script:Az = New-BlobWorld -Vault $Vault -Point 'recovery-point-vaulted'
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        $check = Get-CheckOf -Answer $answer[0] -Id 'vault-identity'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly 'system-identity-missing'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Path -match 'backupVaults/bv-example$' -and $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'reads the type of the identity word by word: <Type> is <Verdict>' -ForEach @(
        @{ Type = 'SystemAssigned'; Verdict = 'a system-assigned identity' }
        @{ Type = 'SystemAssigned,UserAssigned'; Verdict = 'a system-assigned identity' }
        @{ Type = 'UserAssigned, SystemAssigned'; Verdict = 'a system-assigned identity' }
        @{ Type = 'NotSystemAssigned'; Verdict = 'no system-assigned identity' }
        @{ Type = 'systemassigned'; Verdict = 'no system-assigned identity' }
        @{ Type = 'None'; Verdict = 'no system-assigned identity' }
        @{ Type = 'UserAssigned'; Verdict = 'no system-assigned identity' }
        @{ Type = ('System' + [char]0x200B + 'Assigned'); Verdict = 'no system-assigned identity' }
    ) {
        $text = (Get-BlobFixtureText 'vault-system-identity').Replace('"type": "SystemAssigned"', ('"type": "' + $Type + '"'))
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupVaults/bv-example$'; Json = $text }))
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        $check = Get-CheckOf -Answer $answer[0] -Id 'vault-identity'
        if ($Verdict -ceq 'a system-assigned identity') { $check.state | Should -BeExactly 'pass' }
        else { $check.state | Should -BeExactly 'unavailable' }
    }

    It 'takes a principal id that is not a GUID, or is missing, for no usable system-assigned identity' -ForEach @(
        @{ Principal = 'not-a-guid' }
        @{ Principal = '' }
        @{ Principal = '22222222-2222-2222-2222-22222222222' }
    ) {
        $text = (Get-BlobFixtureText 'vault-system-identity').Replace($script:PrincipalId, $Principal)
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupVaults/bv-example$'; Json = $text }))
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        (Get-CheckOf -Answer $answer[0] -Id 'vault-identity').state | Should -BeExactly 'unavailable'
    }

    It 'answers unavailable(<Id>) with the reason of the stage-module framework when that core check is unavailable, and still answers the other checks in order' -ForEach @(
        @{ Id = 'role'; Reason = 'action-not-granted' }
        @{ Id = 'private-endpoint'; Reason = 'no-private-endpoint' }
        @{ Id = 'private-dns'; Reason = 'zone-missing-blob' }
    ) {
        $script:Mock.Verdict[$Id] = $Reason
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        (@($answer[0].checks) | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'vault-identity,role,private-endpoint,private-dns,retention'
        $check = Get-CheckOf -Answer $answer[0] -Id $Id
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly $Reason
        @($answer[0].checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 1
    }

    It 'returns, in the real run, the pre-flight with the unavailable check, no recovery point, no timing, no ref and no write, and the coverage unavailable(<Id>)' -ForEach @(
        @{ Id = 'role'; Reason = 'action-not-granted' }
        @{ Id = 'private-endpoint'; Reason = 'no-private-endpoint' }
    ) {
        $script:Mock.Verdict[$Id] = $Reason
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option
        $answer.Count | Should -Be 1
        $result = $answer[0]
        (Get-CheckOf -Answer $result.preflight -Id $Id).state | Should -BeExactly 'unavailable'
        $result.recoveryPoint | Should -BeNullOrEmpty
        foreach ($member in @('requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt')) { $result.$member | Should -BeNullOrEmpty }
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        @($script:Context.Restore.CleanupRefs).Count | Should -Be 0
        (ConvertTo-RestoreModuleResult -Result $result).coverage.reason | Should -BeExactly $Id
    }

    It 'takes the recovery point from the context when the option holds none, and the option wins when both are given' {
        $other = "$script:InstanceId/recoveryPoints/rp0002"
        $script:Context.Restore.RecoveryPoint = [pscustomobject]@{ id = $script:PointId }
        $answer = Invoke-BlobProvider -Context $script:Context -Preflight
        (Get-CheckOf -Answer $answer[0] -Id 'retention').state | Should -BeExactly 'pass'
        (Get-CallBy -State $script:Az -Method 'GET' -Pattern '/recoveryPoints/rp0001$').Count | Should -Be 1
        $script:Az = New-BlobWorld -Point 'recovery-point-vaulted'
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/recoveryPoints/rp0002$'; Json = (Get-BlobFixtureText 'recovery-point-vaulted').Replace('rp0001', 'rp0002') }))
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $other } }
        [void](Invoke-BlobProvider -Context $script:Context -Option $option -Preflight)
        (Get-CallBy -State $script:Az -Method 'GET' -Pattern '/recoveryPoints/rp0002$').Count | Should -Be 1
        (Get-CallBy -State $script:Az -Method 'GET' -Pattern '/recoveryPoints/rp0001$').Count | Should -Be 0
    }

    It 'reads a recovery point option that is an object as well as a table, and reads a handed id as it is: selection, tierPreference and at choose a point only when none is handed' {
        $option = New-BlobOption -Override @{ recoveryPoint = [pscustomobject]@{ id = $script:PointId; selection = 'latest'; tierPreference = 'vault' } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        (Get-CheckOf -Answer $answer[0] -Id 'retention').state | Should -BeExactly 'pass'
        (Get-CallBy -State $script:Az -Method 'GET' -Pattern '/recoveryPoints/rp0001$').Count | Should -Be 1
    }

    It 'answers unavailable(retention) when the handed vaulted point is gone (404) and the instance has no operational range' {
        $script:Az = New-BlobWorld -Ranges 'restorable-time-ranges-empty'
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/recoveryPoints/rp0001$'; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }))
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        (Get-CheckOf -Answer $answer[0] -Id 'retention').state | Should -BeExactly 'unavailable'
        $script:Mock.CoreCalls | Should -Be 0
    }

    It 'lets another failure of the point read through: it is no proof that the point is gone' {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/recoveryPoints/rp0001$'; Fail = @{ Status = 500; Code = 'InternalServerError' } }))
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        { Invoke-BlobProvider -Context $script:Context -Option $option -Preflight } | Should -Throw
    }

    It 'takes the recovery point of the operational store only for no vaulted point, so the vaulted checks never run for it' {
        $script:Az = New-BlobWorld -Point 'recovery-point-operational'
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        @($answer[0].checks).Count | Should -Be 0
        $script:Mock.CoreCalls | Should -Be 0
    }

    It 'asks the permissions of the caller at the vault and at the twin group, nothing else of the identity, and creates nothing: the role of the vault identity is granted in the real run only' {
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        [void](Invoke-BlobProvider -Context $script:Context -Option $option -Preflight)
        @($script:Az.Calls | Where-Object { $_.Path -match 'roleAssignments' }).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Method -cin @('PUT', 'PATCH', 'DELETE') }).Count | Should -Be 0
    }
}

Describe 'the core checks of the stage-module framework against a Backup vault (a gap of the stage-module framework, found by this module: the real function reads a Recovery Services vault only)' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
        $script:Az = New-BlobWorld -Point 'recovery-point-vaulted'
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/permissions$'; Json = '{"value":[{"actions":["*"],"notActions":[]}]}' }))
    }

    It 'asks the real core checks of the stage-module framework for the network of a Backup vault and gets vault-id-invalid for both: a trip wire that watches the stage-module framework, to go with the change that lets the checks read a Backup vault (the provider reads the vault answer itself: see its Wiring tests)' {
        $answer = Test-RestorePreflight -Context $script:Context -Checks @(
            @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'blob' }
            @{ Id = 'private-dns'; VaultId = $script:VaultId }
        )
        (Get-CheckOf -Answer $answer -Id 'private-endpoint').reason | Should -BeExactly 'vault-id-invalid'
        (Get-CheckOf -Answer $answer -Id 'private-dns').reason | Should -BeExactly 'vault-id-invalid'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $script:Az.Violations.Count | Should -Be 0
    }

    It 'passes the role check for a caller who holds every action, and takes the network checks of a Backup vault that names no network setting for passed (the reader of AzureBackupRest)' {
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        (Get-CheckOf -Answer $answer[0] -Id 'vault-identity').state | Should -BeExactly 'pass'
        (Get-CheckOf -Answer $answer[0] -Id 'role').state | Should -BeExactly 'pass'
        (Get-CheckOf -Answer $answer[0] -Id 'private-endpoint').state | Should -BeExactly 'pass'
        (Get-CheckOf -Answer $answer[0] -Id 'private-dns').state | Should -BeExactly 'pass'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $script:Az.Violations.Count | Should -Be 0
    }

    It 'takes the role check for unavailable(action-not-granted) when the permissions of the caller at the vault lack the restore action' {
        $without = '{"value":[{"actions":["Microsoft.DataProtection/backupVaults/read"],"notActions":[]}]}'
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/backupVaults/bv-example/providers/Microsoft\.Authorization/permissions$'; Json = $without }))
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        $role = Get-CheckOf -Answer $answer[0] -Id 'role'
        $role.state | Should -BeExactly 'unavailable'
        $role.reason | Should -BeExactly 'action-not-granted'
    }

    It 'takes the role check for unavailable(<Reason>) when <Case>, and writes nothing (the four words of the one judge of AzureBackupRest, which Disk and VM say too)' -ForEach @(
        @{ Case = 'no role definition answers'; Reason = 'custom-role-missing' }
        @{ Case = 'a definition of another name answers'; Reason = 'custom-role-missing' }
        @{ Case = 'the custom role is defined twice'; Reason = 'custom-role-ambiguous' }
        @{ Case = 'the definition holds no action'; Reason = 'role-definition-invalid' }
        @{ Case = 'the definition holds data actions and no action'; Reason = 'role-definition-invalid' }
    ) {
        $text = switch ($Case) {
            'no role definition answers' { '{"value":[]}' }
            'a definition of another name answers' { Get-RoleDefinitionText -Name 'Storage Account Contributor' }
            'the custom role is defined twice' {
                $one = ConvertFrom-Json -InputObject (Get-RoleDefinitionText)
                ConvertTo-Json -InputObject ([pscustomobject]@{ value = @($one.value[0], $one.value[0]) }) -Depth 20 -Compress
            }
            'the definition holds no action' { Get-RoleDefinitionText -Permission @(@{ Action = @() }) }
            default { Get-RoleDefinitionText -Permission @(@{ DataAction = @('Microsoft.Storage/storageAccounts/blobServices/containers/blobs/read') }) }
        }
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Json = $text }))
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        $role = Get-CheckOf -Answer $answer[0] -Id 'role'
        $role.state | Should -BeExactly 'unavailable'
        $role.reason | Should -BeExactly $Reason
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'takes the role check for unavailable(role-definition-privileged) when the definition of the custom role holds <Case>: nothing is filtered and nothing is written' -ForEach $script:PrivilegedDefinitionCase {
        if ($Kind -ceq 'observed') { if (Skip-WhenNoRecording -Path (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'azure-backup-vm' 'role-storage-account-backup-contributor.json')) { return } }
        $text = Get-PrivilegedDefinitionText -Kind $Kind -Extra $Extra
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Json = $text }))
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        $role = Get-CheckOf -Answer $answer[0] -Id 'role'
        $role.state | Should -BeExactly 'unavailable'
        $role.reason | Should -BeExactly 'role-definition-privileged'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'takes the role check for unavailable(role-definition-invalid) when the definition of the custom role holds <Case>: the helper is never asked and nothing is written (the words of Disk)' -ForEach $script:InvalidDefinitionCase {
        if ($Kind -ceq 'observed') { if (Skip-WhenNoRecording -Path (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'azure-backup-vm' 'role-storage-account-backup-contributor.json')) { return } }
        $text = Get-PrivilegedDefinitionText -Kind $Kind -Extra $Extra
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Json = $text }))
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        $role = Get-CheckOf -Answer $answer[0] -Id 'role'
        $role.state | Should -BeExactly 'unavailable'
        $role.reason | Should -BeExactly 'role-definition-invalid'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'reads the role by its name with a $filter at the twin group, through the twin door, and nothing else of the role' {
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId } }
        [void](Invoke-BlobProvider -Context $script:Context -Option $option -Preflight)
        $read = (Get-CallBy -State $script:Az -Method 'GET' -Pattern 'roleDefinitions$')
        $read.Count | Should -Be 1
        $read[0].Path | Should -BeExactly "$script:TwinGroupId/providers/Microsoft.Authorization/roleDefinitions"
        $read[0].UriParameter['$filter'] | Should -BeExactly "roleName eq '$script:RoleName'"
        $read[0].ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family Authorization)
    }
}

Describe 'a VAULTED Blob restore (no Backup vault was available to read; nothing here says that a restore of Blob was validated live)' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
        $script:Az = New-BlobWorld -Point 'recovery-point-vaulted'
        # What the mocks record lives in one global table (a mock body runs in another scope); AfterAll removes it.
        $state = @{
            Verdict = @{}; CoreInput = $null; CoreCalls = 0
            Order = [System.Collections.Generic.List[string]]::new()
            RefsAtPut = $null
            Roles = [System.Collections.Generic.List[hashtable]]::new()
            Cleanup = [System.Collections.Generic.List[object]]::new()
            CleanupFails = $false
            Tags = [System.Collections.Generic.List[hashtable]]::new()
            Waits = [System.Collections.Generic.List[hashtable]]::new()
            ProbeLimit = 3
            Job = $null
            TimedOut = $false
        }
        $global:BlobMockState = $state
        $script:Mock = $state
        $job = ConvertFrom-Json -InputObject (Get-BlobFixtureText 'job-completed')
        $state.Job = [pscustomobject]@{ id = [string]$job.id; name = 'job0001'; operation = 'Restore'; status = 'Completed'; startTime = [datetime]::new(2026, 11, 10, 20, 1, 0, [System.DateTimeKind]::Utc); endTime = [datetime]::new(2026, 11, 10, 20, 9, 30, [System.DateTimeKind]::Utc); errorCode = $null }

        Mock Test-RestorePreflight {
            $state = $global:BlobMockState
            $state.CoreCalls = $state.CoreCalls + 1
            $state.CoreInput = $Checks
            [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $_.Id; state = $(if ($state.Verdict.ContainsKey($_.Id)) { 'unavailable' } else { 'pass' }); reason = $(if ($state.Verdict.ContainsKey($_.Id)) { $state.Verdict[$_.Id] } else { $null }) } }) }
        }
        Mock Get-ForgeRunTag {
            $state = $global:BlobMockState
            $state.Tags.Add(@{ RunId = $RunId; TtlMinutes = $TtlMinutes; Bound = @($PesterBoundParameters.Keys | Sort-Object) })
            @{ drillId = $RunId; 'forge-drill-id' = $RunId; 'forge-ttl-minutes' = [string]$TtlMinutes; 'forge-expires-utc' = '2026-11-11T04:00:00Z'; marker = "m$($state.Tags.Count)" }
        }
        Mock Invoke-WithRestoreRole {
            $state = $global:BlobMockState
            $state.Roles.Add(@{ PrincipalId = $PrincipalId; Scope = $Scope; RoleDefinition = $RoleDefinition; Budget = $PropagationBudgetSeconds; Probe = $Probe; DeadlineUtc = $DeadlineUtc; Context = $Context })
            $state.Order.Add('role-granted')
            try {
                $ready = $false
                for ($attempt = 0; $attempt -lt $state.ProbeLimit; $attempt++) {
                    try { $answer = @(& $Probe) }
                    catch { $answer = @($false) }
                    if ($answer.Count -eq 1 -and $answer[0] -is [bool] -and $answer[0]) { $ready = $true; break }
                }
                if (-not $ready) { return [pscustomobject]@{ State = 'unavailable'; Reason = 'role'; Detail = 'budget-exhausted'; Value = $null } }
                $items = @(& $ScriptBlock)
                [pscustomobject]@{ State = 'completed'; Reason = $null; Detail = $null; Value = $(if ($items.Count -eq 1) { $items[0] } else { $items }) }
            }
            finally { $state.Order.Add('role-revoked') }
        }
        Mock Invoke-RestoreCleanup {
            $state = $global:BlobMockState
            $state.Order.Add('cleanup')
            $state.Cleanup.Add(@{ Refs = @($CleanupRefs) })
            $entry = @($CleanupRefs | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'deleted' } })
            if ($state.CleanupFails) { return [pscustomobject]@{ removed = @(); failed = $entry; skipped = @(); wouldRemove = @() } }
            [pscustomobject]@{ removed = $entry; failed = @(); skipped = @(); wouldRemove = @() }
        }
        Mock Wait-AzureBackupJob {
            $state = $global:BlobMockState
            $state.Order.Add('wait')
            $state.Waits.Add(@{ VaultId = $VaultId; JobId = $JobId; TimeoutMinutes = $TimeoutMinutes })
            $job = $state.Job.PSObject.Copy()
            Add-Member -InputObject $job -NotePropertyName 'timedOut' -NotePropertyValue $state.TimedOut -PassThru
        }

        $ctx = $script:Context
        $accountText = Get-BlobFixtureText 'storage-account'
        $triggerText = Get-BlobFixtureText 'restore-trigger'
        $putReply = {
            $state.Order.Add('put-account')
            $state.RefsAtPut = @($ctx.Restore.CleanupRefs | ForEach-Object { $_.resourceId })
            ConvertFrom-Json -InputObject $accountText
        }.GetNewClosure()
        $validateReply = { $state.Order.Add('validate'); $null }.GetNewClosure()
        $restoreReply = { $state.Order.Add('restore'); ConvertFrom-Json -InputObject $triggerText }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'PUT'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/[a-z0-9]+$'; Reply = $putReply }
                @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/validateRestore$'; Reply = $validateReply }
                @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Reply = $restoreReply }
            ))
        $script:TargetName = New-RestoreResourceName -RunId $script:Context.RunId -Index 0 -Prefix 'blb' -Kind StorageAccount
        $script:TargetId = "$script:TwinGroupId/providers/Microsoft.Storage/storageAccounts/$script:TargetName"
        $script:Option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; containers = @('container-a', 'container-b') }
    }

    It 'records the storage-account ref BEFORE the account is created, and creates the account in the twin group, in the region of the vault, with a name from the run id' {
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $script:Mock.RefsAtPut | Should -Contain $script:TargetId
        $script:Mock.Order[0] | Should -BeExactly 'put-account'
        $put = (Get-CallBy -State $script:Az -Method 'PUT' -Pattern 'storageAccounts')
        $put.Count | Should -Be 1
        $put[0].Path | Should -BeExactly $script:TargetId
        $put[0].ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family Storage)
        $put[0].Body['location'] | Should -BeExactly 'westus'
        $script:TargetName.Length | Should -BeLessOrEqual 24
        $script:TargetName | Should -Match '\Ablb[0-9]{4}[a-z0-9]+\z'
        $ref = @($script:Context.Restore.CleanupRefs | Where-Object { $_.resourceId -ceq $script:TargetId })
        $ref.Count | Should -Be 1
        $ref[0].kind | Should -BeExactly 'storage-account'
        $ref[0].createdByRunId | Should -BeExactly $script:Context.RunId
        $result.provider.id | Should -BeExactly 'azure-backup-blob'
    }

    It 'passes the whole map of Get-ForgeRunTag into the account, asked with the run id and the TtlMinutes of the context, and never with -Now, -Role or -Lab' {
        [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option)
        $script:Mock.Tags.Count | Should -Be 1
        $script:Mock.Tags[0].RunId | Should -BeExactly $script:Context.RunId
        $script:Mock.Tags[0].TtlMinutes | Should -Be $script:Context.Extension.TtlMinutes
        $script:Mock.Tags[0].Bound | Should -Be @('RunId', 'TtlMinutes')
        $put = (Get-CallBy -State $script:Az -Method 'PUT' -Pattern 'storageAccounts')[0]
        @($put.Body['tags'].Keys | Sort-Object) | Should -Be @('drillId', 'forge-drill-id', 'forge-expires-utc', 'forge-ttl-minutes', 'marker')
        $put.Body['tags']['marker'] | Should -BeExactly 'm1'
        $put.Body['tags']['drillId'] | Should -BeExactly $script:Context.RunId
    }

    It 'maps the stagingProfile <Profile> to allowSharedKeyAccess <Shared> with the firewall closed to all but trusted services (the mapping that a drift must fail)' -ForEach @(
        @{ Profile = 'closed'; Shared = $false }
        @{ Profile = 'shared-key'; Shared = $true }
        @{ Profile = $null; Shared = $false }
    ) {
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; stagingProfile = $Profile }
        [void](Invoke-BlobProvider -Context $script:Context -Option $option)
        $body = (Get-CallBy -State $script:Az -Method 'PUT' -Pattern 'storageAccounts')[0].Body
        $body['kind'] | Should -BeExactly 'StorageV2'
        $body['sku']['name'] | Should -BeExactly 'Standard_LRS'
        $body['properties']['allowSharedKeyAccess'] | Should -Be $Shared
        $body['properties']['allowSharedKeyAccess'] | Should -BeOfType ([bool])
        $body['properties']['networkAcls']['defaultAction'] | Should -BeExactly 'Deny'
        $body['properties']['networkAcls']['bypass'] | Should -BeExactly 'AzureServices'
        $body['properties']['allowBlobPublicAccess'] | Should -BeFalse
        $body['properties']['supportsHttpsTrafficOnly'] | Should -BeTrue
        $body['properties']['minimumTlsVersion'] | Should -BeExactly 'TLS1_2'
    }

    It 'refuses the source account as the target, whatever its letter case, before it reads or writes anything' -ForEach @(
        @{ Case = 'the same id' }
        @{ Case = 'the id in capitals' }
        @{ Case = 'the id in lower case' }
    ) {
        $source = switch ($Case) { 'the id in capitals' { $script:TargetId.ToUpperInvariant() } 'the id in lower case' { $script:TargetId.ToLowerInvariant() } default { $script:TargetId } }
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; sourceStorageAccountId = $source }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        $check = Get-CheckOf -Answer $answer[0] -Id 'customer-config'
        $check.reason | Should -BeExactly 'target-is-source'
        $result = (Invoke-BlobProvider -Context $script:Context -Option $option)[0]
        (Get-CheckOf -Answer $result.preflight -Id 'customer-config').reason | Should -BeExactly 'target-is-source'
        $script:Az.Calls.Count | Should -Be 0
        @($script:Context.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'calls the role helper once: the principal of the vault identity, the scope of the target account, the custom role read by name and handed over EXACTLY as read (its id and its 15 actions in the order of the definition, nothing else), the budget of the option, a probe and a deadline' {
        [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option)
        $script:Mock.Roles.Count | Should -Be 1
        $call = $script:Mock.Roles[0]
        $call.PrincipalId | Should -BeExactly $script:PrincipalId
        $call.Scope | Should -BeExactly $script:TargetId
        @($call.RoleDefinition.Keys | Sort-Object -CaseSensitive) | Should -Be @('Actions', 'Id')
        $call.RoleDefinition.Id | Should -BeExactly "/subscriptions/$script:Sub/providers/Microsoft.Authorization/roleDefinitions/$script:RoleGuid"
        $expected = @(Get-RoleActionOf -Text (Get-RoleDefinitionText))
        $expected.Count | Should -Be 15
        $actions = @($call.RoleDefinition.Actions)
        $actions.Count | Should -Be 15
        ($actions -join '|') | Should -BeExactly ($expected -join '|')
        @($actions | Where-Object { $_.Contains('*') }).Count | Should -Be 0
        @($actions | Where-Object { $_ -like 'Microsoft.Authorization/*' -and $_ -notlike '*/read' }).Count | Should -Be 0
        $actions | Should -Contain 'Microsoft.Authorization/locks/read'
        $actions | Should -Contain 'Microsoft.Storage/storageAccounts/restoreBlobRanges/action'
        $actions | Should -Contain 'Microsoft.Storage/storageAccounts/blobServices/containers/write'
        $call.Budget | Should -Be 900
        $call.Probe | Should -BeOfType ([scriptblock])
        $call.DeadlineUtc | Should -BeOfType ([datetime])
        $call.DeadlineUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        ($call.DeadlineUtc - [datetime]::UtcNow).TotalMinutes | Should -BeGreaterThan 359
        ($call.DeadlineUtc - [datetime]::UtcNow).TotalMinutes | Should -BeLessOrEqual 360
        $call.Context.RunId | Should -BeExactly $script:Context.RunId
    }

    It 'hands the role helper the definition exactly as read when <Case>: every entry in the order read, none added, none left out, none merged' -ForEach $script:ExactDefinitionCase {
        $base = @(Get-RoleActionOf -Text (Get-RoleDefinitionText))
        $permission = switch ($Case) {
            'the actions are in two blocks of permissions' { @(@{ Action = $base[0..6] }, @{ Action = $base[7..14] }) }
            'an action is listed twice' { @(@{ Action = (@($base) + $base[3]) }) }
            'the actions are in another order' { $reverse = @($base); [array]::Reverse($reverse); @(@{ Action = $reverse }) }
            default { @(@{ Action = (@($base) + 'Microsoft.Authorization/roleAssignments/read') }) }
        }
        $text = Get-RoleDefinitionText -Permission $permission
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Json = $text }))
        $expected = @(Get-RoleActionOf -Text $text)
        [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option)
        $script:Mock.Roles.Count | Should -Be 1
        $actions = @($script:Mock.Roles[0].RoleDefinition.Actions)
        $actions.Count | Should -Be $expected.Count
        ($actions -join '|') | Should -BeExactly ($expected -join '|')
    }

    It 'refuses a definition of the custom role that holds <Case> at the first read of the real run: unavailable(role-definition-privileged), no account, no ref, no helper call, nothing written' -ForEach @(
        @{ Case = 'the built-in role as observed (18 actions, the star read of Microsoft.Authorization and the two lock actions among them)'; Kind = 'observed'; Extra = $null }
        @{ Case = 'a star'; Kind = 'action'; Extra = '*' }
        @{ Case = 'the write of locks'; Kind = 'action'; Extra = 'Microsoft.Authorization/locks/write' }
    ) {
        if ($Kind -ceq 'observed') { if (Skip-WhenNoRecording -Path (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'azure-backup-vm' 'role-storage-account-backup-contributor.json')) { return } }
        $text = Get-PrivilegedDefinitionText -Kind $Kind -Extra $Extra
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Json = $text }))
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        (Get-CheckOf -Answer $result.preflight -Id 'role').reason | Should -BeExactly 'role-definition-privileged'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        @($script:Context.Restore.CleanupRefs).Count | Should -Be 0
        $script:Mock.Roles.Count | Should -Be 0
        $script:Mock.Cleanup.Count | Should -Be 0
        $script:Mock.Tags.Count | Should -Be 0
    }

    It 'returns unavailable(role) with role-definition-privileged and writes nothing when the definition of the custom role turns privileged between the pre-flight and the call: it is read again before anything is created and never filtered' {
        $valid = Get-RoleDefinitionText
        $privileged = Get-PrivilegedDefinitionText -Kind 'action' -Extra 'Microsoft.Authorization/locks/write'
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Sequence = @((ConvertFrom-Json -InputObject $valid), (ConvertFrom-Json -InputObject $privileged)) }))
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        (Get-CheckOf -Answer $result.preflight -Id 'role').reason | Should -BeExactly 'role-definition-privileged'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        @($script:Context.Restore.CleanupRefs).Count | Should -Be 0
        $script:Mock.Roles.Count | Should -Be 0
        $script:Mock.Cleanup.Count | Should -Be 0
    }

    It 'returns unavailable(role) with custom-role-missing and creates nothing when the custom role is not defined, and never asks for the built-in role instead' {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Json = '{"value":[]}' }))
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        (Get-CheckOf -Answer $result.preflight -Id 'role').reason | Should -BeExactly 'custom-role-missing'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        @($script:Context.Restore.CleanupRefs).Count | Should -Be 0
        $script:Mock.Roles.Count | Should -Be 0
        $filter = @($script:Az.Calls | Where-Object { $_.Path -match 'roleDefinitions$' } | ForEach-Object { $_.UriParameter['$filter'] })
        $filter.Count | Should -BeGreaterThan 0
        @($filter | Sort-Object -Unique -CaseSensitive) | Should -Be @("roleName eq '$script:RoleName'")
    }

    It 'passes the propagation budget and the timeout of the options, and the earlier of the context deadline and now plus the timeout is the deadline' -ForEach @(
        @{ Budget = 120; Timeout = 10; ContextMinutes = $null; Expected = 10 }
        @{ Budget = 3600; Timeout = 360; ContextMinutes = 30; Expected = 30 }
        @{ Budget = 1; Timeout = 20; ContextMinutes = 600; Expected = 20 }
    ) {
        if ($null -ne $ContextMinutes) { Add-Member -InputObject $script:Context -NotePropertyName 'DeadlineUtc' -NotePropertyValue ([datetime]::UtcNow.AddMinutes($ContextMinutes)) -Force }
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; propagationBudgetSeconds = $Budget; timeoutMinutes = $Timeout }
        [void](Invoke-BlobProvider -Context $script:Context -Option $option)
        $call = $script:Mock.Roles[0]
        $call.Budget | Should -Be $Budget
        ($call.DeadlineUtc - [datetime]::UtcNow).TotalMinutes | Should -BeGreaterThan ($Expected - 1)
        ($call.DeadlineUtc - [datetime]::UtcNow).TotalMinutes | Should -BeLessOrEqual $Expected
    }

    It 'validates the restore before it restores, inside the role scope, and sends exactly one restore request' {
        [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option)
        ($script:Mock.Order -join ',') | Should -BeExactly 'put-account,role-granted,validate,restore,wait,role-revoked'
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 1
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/validateRestore$').Count | Should -Be 1
        $script:Mock.Cleanup.Count | Should -Be 0
    }

    It 'sends the restore request of a vaulted restore: VaultStore, FailIfExists, an item path criterion per container with the prefixes, the point, the target account and the system-assigned identity, and the validate body wraps the same request' {
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; containers = @('container-a', 'container-b'); prefixes = @('p1', 'folder/p2') }
        [void](Invoke-BlobProvider -Context $script:Context -Option $option)
        $restore = (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$')[0]
        $restore.Path | Should -BeExactly "$script:InstanceId/restore"
        $restore.ApiVersion | Should -BeExactly (Get-AzureBackupApiVersion -Family DataProtection)
        $body = $restore.Body
        $body['objectType'] | Should -BeExactly 'AzureBackupRecoveryPointBasedRestoreRequest'
        $body['sourceDataStoreType'] | Should -BeExactly 'VaultStore'
        $body['recoveryPointId'] | Should -BeExactly 'rp0001'
        $body['identityDetails']['useSystemAssignedIdentity'] | Should -BeTrue
        $target = $body['restoreTargetInfo']
        $target['recoveryOption'] | Should -BeExactly 'FailIfExists'
        $target['datasourceInfo']['resourceID'] | Should -BeExactly $script:TargetId
        $target['datasourceInfo']['resourceID'] | Should -Not -BeExactly $script:SourceAccountId
        $criteria = @($target['restoreCriteria'])
        $criteria.Count | Should -Be 2
        @($criteria | ForEach-Object { $_['itemPath'] }) | Should -Be @('container-a', 'container-b')
        foreach ($item in $criteria) {
            $item['objectType'] | Should -BeExactly 'ItemPathBasedRestoreCriteria'
            $item['isPathRelativeToBackupItem'] | Should -BeTrue
            @($item['subItemPathPrefix']) | Should -Be @('p1', 'folder/p2')
        }
        $validate = (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/validateRestore$')[0]
        @($validate.Body.Keys) | Should -Be @('restoreRequestObject')
        (ConvertTo-Json -InputObject $validate.Body['restoreRequestObject'] -Depth 10 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $body -Depth 10 -Compress)
    }

    It 'sends no prefix member when no prefix is given' {
        [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option)
        $body = (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$')[0].Body
        foreach ($item in @($body['restoreTargetInfo']['restoreCriteria'])) { $item.ContainsKey('subItemPathPrefix') | Should -BeFalse }
    }

    It 'writes only the account of the twin and the two POSTs of the vault: nothing toward the source account, the vault, the policy or an instance' {
        [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option)
        $write = @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' })
        @($write | ForEach-Object { '{0} {1}' -f $_.Method, ($_.Path -replace '/subscriptions/[^/]+/resourceGroups/', '<g>/') }) | Should -Be @(
            "PUT <g>/rg-forge-dt-test/providers/Microsoft.Storage/storageAccounts/$script:TargetName"
            'POST <g>/rg-bv-example/providers/Microsoft.DataProtection/backupVaults/bv-example/backupInstances/bi-example/validateRestore'
            'POST <g>/rg-bv-example/providers/Microsoft.DataProtection/backupVaults/bv-example/backupInstances/bi-example/restore'
        )
        @($script:Az.Calls | Where-Object { $_.Path -match 'stsrcexample' -and $_.Method -cne 'GET' }).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Path -match 'rg-src-example' }).Count | Should -Be 0
        $script:Az.Violations.Count | Should -Be 0
        @((Get-AzureBackupCallLog).Entries | Where-Object { $_.action -ceq 'restore' }).Count | Should -Be 1
    }

    It 'takes the job from the body of the trigger and waits for it in the vault with the time that is left' {
        [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option)
        $script:Mock.Waits.Count | Should -Be 1
        $script:Mock.Waits[0].VaultId | Should -BeExactly $script:VaultId
        $script:Mock.Waits[0].JobId | Should -BeExactly 'job0001'
        $script:Mock.Waits[0].TimeoutMinutes | Should -BeGreaterThan 359
        $script:Mock.Waits[0].TimeoutMinutes | Should -BeLessOrEqual 360
    }

    It 'finds the single restore job that started at or after the request when the trigger names none, and takes none or two for a failure' -ForEach @(
        @{ Count = 1; Verdict = 'finds' }
        @{ Count = 0; Verdict = 'fails' }
        @{ Count = 2; Verdict = 'fails' }
    ) {
        $local:vault = $script:VaultId
        $listing = {
            $now = [datetime]::UtcNow
            $jobs = 1..$Count | ForEach-Object { [pscustomobject]@{ id = "$vault/jobs/job000$_"; name = "job000$_"; properties = [pscustomobject]@{ operation = 'Restore'; status = 'InProgress'; startTime = $now.AddSeconds(30) } }; }
            [pscustomobject]@{ value = @($jobs) }
        }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Reply = ({ $null }.GetNewClosure()) }
                @{ Method = 'GET'; Pattern = '/backupVaults/bv-example/jobs$'; Reply = $listing }
            ))
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        if ($Verdict -ceq 'finds') {
            $script:Mock.Waits.Count | Should -Be 1
            $script:Mock.Waits[0].JobId | Should -BeExactly 'job0001'
            $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        }
        else {
            $script:Mock.Waits.Count | Should -Be 0
            $result.failure.reason | Should -BeExactly 'engine-error'
            $result.failure.detail | Should -Match 'job'
            $script:Mock.Cleanup.Count | Should -Be 1
        }
    }

    It 'reads the job of the request from <Case>' -ForEach @(
        @{ Case = 'the full id of a job of the vault in jobId'; Expected = 'job0001'; Listed = $false }
        @{ Case = 'properties.jobId'; Expected = 'job0001'; Listed = $false }
        @{ Case = 'the full id of a job of another vault (it is not a job of this one, so the listing answers)'; Expected = 'job0002'; Listed = $true }
        @{ Case = 'a text that is not a job name (the listing answers)'; Expected = 'job0002'; Listed = $true }
    ) {
        $local:vault = $script:VaultId
        $answer = switch -CaseSensitive -Wildcard ($Case) {
            'the full id of a job of the vault*' { [pscustomobject]@{ jobId = "$vault/jobs/job0001" } }
            'properties.jobId' { [pscustomobject]@{ properties = [pscustomobject]@{ jobId = 'job0001' } } }
            'the full id of a job of another vault*' { [pscustomobject]@{ jobId = "/subscriptions/$script:Sub/resourceGroups/rg-bv-example/providers/Microsoft.DataProtection/backupVaults/another/jobs/job0001" } }
            default { [pscustomobject]@{ jobId = '../job0001' } }
        }
        $reply = { $answer }.GetNewClosure()
        $listing = {
            [pscustomobject]@{ value = @([pscustomobject]@{ id = "$vault/jobs/job0002"; name = 'job0002'; properties = [pscustomobject]@{ operation = 'Restore'; status = 'InProgress'; startTime = [datetime]::UtcNow.AddSeconds(30) } }) }
        }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Reply = $reply }
                @{ Method = 'GET'; Pattern = '/backupVaults/bv-example/jobs$'; Reply = $listing }
            ))
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        $script:Mock.Waits.Count | Should -Be 1
        $script:Mock.Waits[0].JobId | Should -BeExactly $Expected
        (Get-CallBy -State $script:Az -Method 'GET' -Pattern '/backupVaults/bv-example/jobs$').Count | Should -Be $(if ($Listed) { 1 } else { 0 })
    }

    It 'returns the restored refs of a complete restore: the account and one blob-container per container, each with the point and the vault, for <Count> container(s)' -ForEach @(
        @{ Count = 1 }
        @{ Count = 2 }
        @{ Count = 3 }
    ) {
        $names = @(1..$Count | ForEach-Object { 'container-' + [char](96 + $_) })
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; containers = $names }
        $result = (Invoke-BlobProvider -Context $script:Context -Option $option)[0]
        $ref = @($result.restoredRefs)
        $ref.Count | Should -Be ($Count + 1)
        $ref[0].kind | Should -BeExactly 'storage-account'
        $ref[0].shape | Should -BeExactly 'files'
        $ref[0].resourceId | Should -BeExactly $script:TargetId
        $container = @($ref | Where-Object { $_.kind -ceq 'blob-container' })
        $container.Count | Should -Be $Count
        @($container | ForEach-Object { $_.container }) | Should -Be $names
        foreach ($entry in $ref) {
            $entry.restorePointId | Should -BeExactly $script:PointId
            $entry.sourceVaultId | Should -BeExactly $script:VaultId
            $entry.shape | Should -BeExactly 'files'
            $entry.resourceId | Should -BeExactly $script:TargetId
        }
        foreach ($entry in $container) { $entry.PSObject.Properties.Name | Should -Not -Contain 'prefix' }
    }

    It 'hands the account over in cleanupRefs, keeps its ref in the context, and does not call the executor for a complete restore (no temporary exists)' {
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        @($result.cleanupRefs).Count | Should -Be 1
        $result.cleanupRefs[0].kind | Should -BeExactly 'storage-account'
        $result.cleanupRefs[0].resourceId | Should -BeExactly $script:TargetId
        $result.cleanupRefs[0].createdByRunId | Should -BeExactly $script:Context.RunId
        @($script:Context.Restore.CleanupRefs | Where-Object { $_.resourceId -ceq $script:TargetId }).Count | Should -Be 1
        $script:Mock.Cleanup.Count | Should -Be 0
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
    }

    It 'reports the timings of the request and of the platform job, the data ready at the end of the job, and the vaulted recovery point' {
        $before = [datetime]::UtcNow.AddSeconds(-1)
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $after = [datetime]::UtcNow.AddSeconds(1)
        $requested = [datetime]::Parse($result.requestedAt, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal)
        $requested | Should -BeGreaterOrEqual $before
        $requested | Should -BeLessOrEqual $after
        $result.requestedAt | Should -Match '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z'
        $result.jobStartedAt | Should -BeExactly '2026-11-10T20:01:00Z'
        $result.jobCompletedAt | Should -BeExactly '2026-11-10T20:09:30Z'
        $result.dataReadyAt | Should -BeExactly '2026-11-10T20:09:30Z'
        $result.recoveryPoint.id | Should -BeExactly $script:PointId
        $result.recoveryPoint.tier | Should -BeExactly 'vault'
        $result.recoveryPoint.tierNative | Should -BeExactly 'VaultStore'
        $result.recoveryPoint.createdAt | Should -Match '\A2026-11-09T18:30:00(\.0+)?Z\z'
        $result.recoveryPoint.source | Should -BeExactly 'azure-backup'
        $result.provider.kind | Should -BeExactly 'native'
    }

    It 'is a valid restore-provider-result result, and the stage-module framework converts it to a valid stage-module result with complete coverage and canonical measurement names only' {
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $stage = ConvertTo-RestoreModuleResult -Result $result
        $stage.coverage.state | Should -BeExactly 'complete'
        $stage.module.id | Should -BeExactly 'azure-backup-blob'
        @($stage.measurements | ForEach-Object { $_.name } | Sort-Object) | Should -Be @('restore.data.ready', 'restore.job.completed', 'restore.job.duration', 'restore.job.started', 'restore.recoverypoint.age', 'restore.recoverypoint.created', 'restore.requested')
        @($result.findings).Count | Should -Be 0
        $result.PSObject.Properties.Name | Should -Not -Contain 'staging-storage'
    }

    It 'takes a job that ends CompletedWithWarnings for a complete restore with one medium finding of the category recovery' {
        $script:Mock.Job.status = 'CompletedWithWarnings'
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        @($result.restoredRefs).Count | Should -Be 3
        @($result.findings).Count | Should -Be 1
        $result.findings[0].severity | Should -BeExactly 'medium'
        $result.findings[0].category | Should -BeExactly 'recovery'
        (ConvertTo-RestoreModuleResult -Result $result).coverage.state | Should -BeExactly 'complete'
        $script:Mock.Cleanup.Count | Should -Be 0
    }

    It 'takes the recovery point from the context when the option holds none' {
        $script:Context.Restore.RecoveryPoint = [pscustomobject]@{ id = $script:PointId }
        $option = New-BlobOption -Override @{ containers = @('container-a') }
        $result = (Invoke-BlobProvider -Context $script:Context -Option $option)[0]
        $result.recoveryPoint.id | Should -BeExactly $script:PointId
        @($result.restoredRefs).Count | Should -Be 2
    }

    It 'answers unavailable(customer-config) with containers-required for a vaulted backup that names no container, and creates nothing' -ForEach @(
        @{ Containers = $null }
        @{ Containers = @() }
    ) {
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; containers = $Containers }
        $answer = Invoke-BlobProvider -Context $script:Context -Option $option -Preflight
        (Get-CheckOf -Answer $answer[0] -Id 'customer-config').reason | Should -BeExactly 'containers-required'
        $result = (Invoke-BlobProvider -Context $script:Context -Option $option)[0]
        (Get-CheckOf -Answer $result.preflight -Id 'customer-config').reason | Should -BeExactly 'containers-required'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $script:Mock.Roles.Count | Should -Be 0
    }

    It 'never reaches the role helper, the executor or the tag function in a pre-flight, and writes nothing' {
        [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option -Preflight)
        $script:Mock.Roles.Count | Should -Be 0
        $script:Mock.Cleanup.Count | Should -Be 0
        $script:Mock.Tags.Count | Should -Be 0
        $script:Mock.Order.Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'returns unavailable(role) and writes nothing when the role definition is gone between the pre-flight and the call: the role is read before anything is created' {
        $one = Get-RoleDefinitionText
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Sequence = @((ConvertFrom-Json -InputObject $one), [pscustomobject]@{ value = @() }) }))
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        (Get-CheckOf -Answer $result.preflight -Id 'role').reason | Should -BeExactly 'custom-role-missing'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        @($script:Context.Restore.CleanupRefs).Count | Should -Be 0
        $script:Mock.Roles.Count | Should -Be 0
    }
}

Describe 'a VAULTED Blob restore that does not complete: everything this call created is removed in finally, through the executor' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
        $script:Az = New-BlobWorld -Point 'recovery-point-vaulted'
        $state = @{
            Verdict = @{}; CoreInput = $null; CoreCalls = 0
            Order = [System.Collections.Generic.List[string]]::new()
            Roles = [System.Collections.Generic.List[hashtable]]::new()
            Cleanup = [System.Collections.Generic.List[object]]::new()
            CleanupFails = $false
            Waits = [System.Collections.Generic.List[hashtable]]::new()
            ProbeLimit = 2
            Job = $null
            TimedOut = $false
            ThrowAtRestore = $null
            NoJobId = $false
            Sleeps = [System.Collections.Generic.List[int]]::new()
        }
        $global:BlobMockState = $state
        $script:Mock = $state
        $state.Job = [pscustomobject]@{ id = 'x'; name = 'job0001'; operation = 'Restore'; status = 'Completed'; startTime = [datetime]::new(2026, 11, 10, 20, 1, 0, [System.DateTimeKind]::Utc); endTime = [datetime]::new(2026, 11, 10, 20, 9, 30, [System.DateTimeKind]::Utc); errorCode = $null }

        Mock Test-RestorePreflight {
            [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $_.Id; state = 'pass'; reason = $null } }) }
        }
        Mock Invoke-WithRestoreRole {
            $state = $global:BlobMockState
            $state.Roles.Add(@{ Scope = $Scope })
            $state.Order.Add('role-granted')
            try {
                $ready = $false
                for ($attempt = 0; $attempt -lt $state.ProbeLimit; $attempt++) {
                    try { $answer = @(& $Probe) }
                    catch { $answer = @($false) }
                    if ($answer.Count -eq 1 -and $answer[0] -is [bool] -and $answer[0]) { $ready = $true; break }
                }
                if (-not $ready) { return [pscustomobject]@{ State = 'unavailable'; Reason = 'role'; Detail = 'budget-exhausted'; Value = $null } }
                $items = @(& $ScriptBlock)
                [pscustomobject]@{ State = 'completed'; Reason = $null; Detail = $null; Value = $(if ($items.Count -eq 1) { $items[0] } else { $items }) }
            }
            finally { $state.Order.Add('role-revoked') }
        }
        Mock Invoke-RestoreCleanup {
            $state = $global:BlobMockState
            $state.Order.Add('cleanup')
            $state.Cleanup.Add(@{ Refs = @($CleanupRefs) })
            $entry = @($CleanupRefs | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'deleted' } })
            if ($state.CleanupFails) { return [pscustomobject]@{ removed = @(); failed = $entry; skipped = @(); wouldRemove = @() } }
            [pscustomobject]@{ removed = $entry; failed = @(); skipped = @(); wouldRemove = @() }
        }
        Mock Wait-AzureBackupJob {
            $state = $global:BlobMockState
            $state.Waits.Add(@{ JobId = $JobId })
            $job = $state.Job.PSObject.Copy()
            Add-Member -InputObject $job -NotePropertyName 'timedOut' -NotePropertyValue $state.TimedOut -PassThru
        }

        $ctx = $script:Context
        $accountText = Get-BlobFixtureText 'storage-account'
        $triggerText = Get-BlobFixtureText 'restore-trigger'
        $putReply = { $state.Order.Add('put-account'); ConvertFrom-Json -InputObject $accountText }.GetNewClosure()
        $validateReply = { $state.Order.Add('validate'); $null }.GetNewClosure()
        $restoreReply = {
            $state.Order.Add('restore')
            if ($null -ne $state.ThrowAtRestore) { & $state.ThrowAtRestore $ctx }
            if ($state.NoJobId) { return $null }
            ConvertFrom-Json -InputObject $triggerText
        }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'PUT'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/[a-z0-9]+$'; Reply = $putReply }
                @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/validateRestore$'; Reply = $validateReply }
                @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Reply = $restoreReply }
            ))
        $script:TargetName = New-RestoreResourceName -RunId $script:Context.RunId -Index 0 -Prefix 'blb' -Kind StorageAccount
        $script:TargetId = "$script:TwinGroupId/providers/Microsoft.Storage/storageAccounts/$script:TargetName"
        $script:Option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; containers = @('container-a') }
    }

    It 'turns a job that ends <Status> into the failure <Reason>, removes the account in finally with its own ref only, and revokes the role first' -ForEach @(
        @{ Status = 'Failed'; Reason = 'engine-error' }
        @{ Status = 'Cancelled'; Reason = 'engine-error' }
    ) {
        $script:Mock.Job.status = $Status
        $script:Mock.Job.errorCode = 'UserErrorExampleCode'
        $foreign = [pscustomobject]@{ kind = 'vm'; resourceId = "$script:TwinGroupId/providers/Microsoft.Compute/virtualMachines/vm-other"; createdByRunId = $script:Context.RunId }
        $script:Context.Restore.CleanupRefs = @($foreign)
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.failure.reason | Should -BeExactly $Reason
        $result.failure.detail | Should -Match $Status
        if ($Status -ceq 'Failed') { $result.failure.detail | Should -Match 'UserErrorExampleCode' }
        $result.failure.detail | Should -Not -Match 'message'
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
        $script:Mock.Cleanup.Count | Should -Be 1
        @($script:Mock.Cleanup[0].Refs).Count | Should -Be 1
        $script:Mock.Cleanup[0].Refs[0].resourceId | Should -BeExactly $script:TargetId
        $script:Mock.Cleanup[0].Refs[0].kind | Should -BeExactly 'storage-account'
        ($script:Mock.Order -join ',') | Should -BeExactly 'put-account,role-granted,validate,restore,role-revoked,cleanup'
        $result.recoveryPoint.id | Should -BeExactly $script:PointId
        $result.requestedAt | Should -Not -BeNullOrEmpty
        $result.dataReadyAt | Should -BeNullOrEmpty
        $result.jobCompletedAt | Should -Not -BeNullOrEmpty
        @($script:Context.Restore.CleanupRefs | Where-Object { $_.kind -ceq 'vm' }).Count | Should -Be 1
        (ConvertTo-RestoreModuleResult -Result $result).coverage.reason | Should -BeExactly $Reason
    }

    It 'turns a job that is still running at the deadline into the failure timeout, and does not cancel it' {
        $script:Mock.TimedOut = $true
        $script:Mock.Job.status = 'InProgress'
        $script:Mock.Job.endTime = $null
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.failure.reason | Should -BeExactly 'timeout'
        $script:Mock.Cleanup.Count | Should -Be 1
        @($script:Az.Calls | Where-Object { $_.Method -cin @('DELETE', 'PATCH') }).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Path -match 'cancel' }).Count | Should -Be 0
        $result.jobCompletedAt | Should -BeNullOrEmpty
    }

    It 'turns a role that never takes effect into the failure role, sends no restore request, and removes the account' {
        $script:Mock.ProbeLimit = 2
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'POST'; Pattern = '/backupInstances/bi-example/validateRestore$'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } }))
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.failure.reason | Should -BeExactly 'role'
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 0
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/validateRestore$').Count | Should -Be 2
        $script:Mock.Cleanup.Count | Should -Be 1
        $script:Mock.Cleanup[0].Refs[0].resourceId | Should -BeExactly $script:TargetId
        @($result.restoredRefs).Count | Should -Be 0
        $result.requestedAt | Should -BeNullOrEmpty
        ($script:Mock.Order -join ',') | Should -BeExactly 'put-account,role-granted,role-revoked,cleanup'
    }

    It 'lets the throttle of the restore request through, sends it once, and still removes the account in finally and revokes the role (a provider never catches AzureBackupThrottled)' {
        Mock Start-Sleep -ModuleName AzureBackupRest -MockWith { throw 'the throttle of the restore request must never be waited out' }
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Fail = @{ Status = 429; Code = 'TooManyRequests' } }))
        $thrown = $null
        try { [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option) }
        catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupThrottled'
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 1
        ($script:Mock.Order -join ',') | Should -BeExactly 'put-account,role-granted,validate,role-revoked,cleanup'
        $script:Mock.Cleanup[0].Refs[0].resourceId | Should -BeExactly $script:TargetId
    }

    It 'turns the deadline of the context, passed at the restore request, into the failure timeout (caught at the top level only) and removes the account' {
        Add-Member -InputObject $script:Context -NotePropertyName 'DeadlineUtc' -NotePropertyValue ([datetime]::UtcNow.AddMinutes(30)) -Force
        $script:Mock.ThrowAtRestore = { param($ctx) $ctx.DeadlineUtc = [datetime]::UtcNow.AddMinutes(-1) }
        $script:Mock.NoJobId = $true
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.failure.reason | Should -BeExactly 'timeout'
        $script:Mock.Cleanup.Count | Should -Be 1
        $script:Mock.Cleanup[0].Refs[0].resourceId | Should -BeExactly $script:TargetId
        ($script:Mock.Order -join ',') | Should -BeExactly 'put-account,role-granted,validate,restore,role-revoked,cleanup'
    }

    It 'turns a deadline that has passed before the first read into the failure timeout, with nothing created and no executor call' {
        Add-Member -InputObject $script:Context -NotePropertyName 'DeadlineUtc' -NotePropertyValue ([datetime]::UtcNow.AddMinutes(-1)) -Force
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.failure.reason | Should -BeExactly 'timeout'
        $script:Az.Calls.Count | Should -Be 0
        $script:Mock.Cleanup.Count | Should -Be 0
        @($script:Context.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'keeps the ref of an account that the executor could not remove in cleanupRefs, and says so in one high finding of the category recovery' {
        $script:Mock.Job.status = 'Failed'
        $script:Mock.CleanupFails = $true
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.failure.reason | Should -BeExactly 'engine-error'
        @($result.cleanupRefs).Count | Should -Be 1
        $result.cleanupRefs[0].resourceId | Should -BeExactly $script:TargetId
        @($result.findings).Count | Should -Be 1
        $result.findings[0].severity | Should -BeExactly 'high'
        $result.findings[0].category | Should -BeExactly 'recovery'
        (ConvertTo-RestoreModuleResult -Result $result).findings.Count | Should -Be 1
    }

    It 'reads the account until it is provisioned when the PUT does not say Succeeded (az rest does not wait for a long-running operation), sleeping between the reads' -ForEach @(
        @{ Put = 'reports Creating' }
        @{ Put = 'answers with no body' }
    ) {
        Mock Start-Sleep { $global:BlobMockState.Sleeps.Add([int]$Seconds) }
        $creating = [pscustomobject]@{ properties = [pscustomobject]@{ provisioningState = 'Creating' } }
        $putBody = $(if ($Put -ceq 'reports Creating') { $creating } else { $null })
        $putReply = { $putBody }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'PUT'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/[a-z0-9]+$'; Reply = $putReply }
                @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/[a-z0-9]+$'; Sequence = @($creating, $creating, [pscustomobject]@{ properties = [pscustomobject]@{ provisioningState = 'Succeeded' } }) }
            ))
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        # the first read is the one before the account is made (assertion changed from 2 reads to 3, the two waits are the same)
        (Get-CallBy -State $script:Az -Method 'GET' -Pattern 'storageAccounts/blb[a-z0-9]+$').Count | Should -Be 3
        $script:Mock.Sleeps.ToArray() | Should -Be @(5, 5)
        @($script:Mock.Roles).Count | Should -Be 1
        $script:Mock.Cleanup.Count | Should -Be 0
    }

    It 'turns an account that ends <Final> into the failure engine-error before any role is granted, and removes it' -ForEach @(
        @{ Final = 'Failed' }
        @{ Final = 'Canceled' }
    ) {
        Mock Start-Sleep { $global:BlobMockState.Sleeps.Add([int]$Seconds) }
        $answer = [pscustomobject]@{ properties = [pscustomobject]@{ provisioningState = $Final } }
        $putReply = { $answer }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'PUT'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/[a-z0-9]+$'; Reply = $putReply }))
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.failure.reason | Should -BeExactly 'engine-error'
        $script:Mock.Roles.Count | Should -Be 0
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/(restore|validateRestore)$').Count | Should -Be 0
        $script:Mock.Cleanup.Count | Should -Be 1
        $script:Mock.Cleanup[0].Refs[0].resourceId | Should -BeExactly $script:TargetId
        $script:Mock.Sleeps.Count | Should -Be 0
    }

    It 'turns an account that is not provisioned before the deadline into the failure timeout before any role is granted, and removes it' {
        Mock Start-Sleep { $global:BlobMockState.Sleeps.Add([int]$Seconds); [System.Threading.Thread]::Sleep(250) }
        $creating = [pscustomobject]@{ properties = [pscustomobject]@{ provisioningState = 'Creating' } }
        $putReply = { $creating }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'PUT'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/[a-z0-9]+$'; Reply = $putReply }
                @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/[a-z0-9]+$'; Sequence = @($creating) }
            ))
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; containers = @('container-a'); timeoutMinutes = 0.01 }
        $result = (Invoke-BlobProvider -Context $script:Context -Option $option)[0]
        $result.failure.reason | Should -BeExactly 'timeout'
        $script:Mock.Roles.Count | Should -Be 0
        $script:Mock.Cleanup.Count | Should -Be 1
    }

    It 'ends the call with the typed throttle, and not with the role failure, when the validate request is <Case> until the budget ends; the account is still removed' -ForEach @(
        @{ Case = 'throttled'; Status = 429; Code = 'TooManyRequests' }
        @{ Case = 'refused because the vault has another operation in progress'; Status = 409; Code = 'UserErrorBackupOperationInProgress' }
    ) {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'POST'; Pattern = '/backupInstances/bi-example/validateRestore$'; Fail = @{ Status = $Status; Code = $Code } }))
        $thrown = $null
        try { [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option) }
        catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupThrottled'
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/validateRestore$').Count | Should -Be 2
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 0
        ($script:Mock.Order -join ',') | Should -BeExactly 'put-account,role-granted,role-revoked,cleanup'
        $script:Mock.Cleanup[0].Refs[0].resourceId | Should -BeExactly $script:TargetId
    }

    It 'sends the restore request once and lets an error of the service through, without a second request, and still removes the account and revokes the role' {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Fail = @{ Status = 500; Code = 'InternalServerError' } }))
        $thrown = $null
        try { [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option) }
        catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 1
        ($script:Mock.Order -join ',') | Should -BeExactly 'put-account,role-granted,validate,role-revoked,cleanup'
        $script:Mock.Cleanup[0].Refs[0].resourceId | Should -BeExactly $script:TargetId
    }
}

Describe 'a second call of one run on a fresh context: the restore lease of the Blob provider' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
        $script:Az = New-BlobWorld -Point 'recovery-point-vaulted'
        $script:TargetName = New-RestoreResourceName -RunId $script:Context.RunId -Index 0 -Prefix 'blb' -Kind StorageAccount
        $script:TargetId = "$script:TwinGroupId/providers/Microsoft.Storage/storageAccounts/$script:TargetName"
        $state = @{
            Order = [System.Collections.Generic.List[string]]::new()
            Roles = [System.Collections.Generic.List[hashtable]]::new()
            Cleanup = [System.Collections.Generic.List[object]]::new()
            Waits = [System.Collections.Generic.List[hashtable]]::new()
            JobList = [System.Collections.Generic.List[object]]::new()
            ProbeLimit = 2
            Job = $null
            TimedOut = $false
            AccountExists = $false
            WaitFails = $false
            LeaseAtPost = $null
            Context = $script:Context
            TargetId = $script:TargetId
        }
        $global:BlobMockState = $state
        $script:Mock = $state
        $state.Job = [pscustomobject]@{ id = 'x'; name = 'job0001'; operation = 'Restore'; status = 'Completed'; startTime = [datetime]::new(2026, 11, 10, 20, 1, 0, [System.DateTimeKind]::Utc); endTime = [datetime]::new(2026, 11, 10, 20, 9, 30, [System.DateTimeKind]::Utc); errorCode = $null }

        Mock Test-RestorePreflight {
            [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $_.Id; state = 'pass'; reason = $null } }) }
        }
        Mock Invoke-WithRestoreRole {
            $state = $global:BlobMockState
            $state.Roles.Add(@{ Scope = $Scope })
            $state.Order.Add('role-granted')
            try {
                $ready = $false
                for ($attempt = 0; $attempt -lt $state.ProbeLimit; $attempt++) {
                    try { $answer = @(& $Probe) }
                    catch { $answer = @($false) }
                    if ($answer.Count -eq 1 -and $answer[0] -is [bool] -and $answer[0]) { $ready = $true; break }
                }
                if (-not $ready) { return [pscustomobject]@{ State = 'unavailable'; Reason = 'role'; Detail = 'budget-exhausted'; Value = $null } }
                $items = @(& $ScriptBlock)
                [pscustomobject]@{ State = 'completed'; Reason = $null; Detail = $null; Value = $(if ($items.Count -eq 1) { $items[0] } else { $items }) }
            }
            finally { $state.Order.Add('role-revoked') }
        }
        Mock Invoke-RestoreCleanup {
            $state = $global:BlobMockState
            $state.Order.Add('cleanup')
            $state.Cleanup.Add(@{ Refs = @($CleanupRefs) })
            $entry = @($CleanupRefs | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'deleted' } })
            # what the executor removes is gone for the next read
            $state.AccountExists = $false
            [pscustomobject]@{ removed = $entry; failed = @(); skipped = @(); wouldRemove = @() }
        }
        Mock Wait-AzureBackupJob {
            $state = $global:BlobMockState
            $state.Waits.Add(@{ JobId = $JobId; WaitOutThrottle = $WaitOutThrottle.IsPresent })
            if ($state.WaitFails) { throw [System.InvalidOperationException]::new('the read of the job failed') }
            $job = $state.Job.PSObject.Copy()
            Add-Member -InputObject $job -NotePropertyName 'timedOut' -NotePropertyValue $state.TimedOut -PassThru
        }

        $runId = $script:Context.RunId
        $accountText = Get-BlobFixtureText 'storage-account'
        $triggerText = Get-BlobFixtureText 'restore-trigger'
        $putReply = { $state.Order.Add('put-account'); $state.AccountExists = $true; ConvertFrom-Json -InputObject $accountText }.GetNewClosure()
        # the account that the first call made is there afterwards, with the tag of the run; before that the read answers nothing
        $accountReply = {
            if (-not $state.AccountExists) { return $null }
            $account = ConvertFrom-Json -InputObject $accountText
            Add-Member -InputObject $account -NotePropertyName 'tags' -NotePropertyValue ([pscustomobject]@{ drillId = $runId }) -Force
            $account
        }.GetNewClosure()
        $jobsReply = { [pscustomobject]@{ value = @($state.JobList) } }.GetNewClosure()
        $validateReply = { $state.Order.Add('validate'); $null }.GetNewClosure()
        $restoreReply = {
            $state.Order.Add('restore')
            $state.LeaseAtPost = Get-RestoreLease -Context $state.Context -Provider 'azure-backup-blob' -Key $state.TargetId
            ConvertFrom-Json -InputObject $triggerText
        }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'PUT'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/[a-z0-9]+$'; Reply = $putReply }
                @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/blb[a-z0-9]+$'; Reply = $accountReply }
                @{ Method = 'GET'; Pattern = '/backupVaults/bv-example/jobs$'; Reply = $jobsReply }
                @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/validateRestore$'; Reply = $validateReply }
                @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Reply = $restoreReply }
            ))
        $script:Option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; containers = @('container-a', 'container-b') }
    }

    AfterEach {
        Remove-Variable -Name BlobMockState -Scope Global -ErrorAction SilentlyContinue
    }

    BeforeAll {
        # A second call of the same run on the same fake: a new context (no refs) with the same run id and the same artifacts folder, or with none.
        function Start-BlobFreshCall {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It changes a fake in memory.')]
            param([switch]$WithoutFolder)
            $folder = $script:Context.ArtifactsDir
            if ([string]::IsNullOrEmpty($folder)) { $folder = Join-Path $TestDrive 'unused-artifacts' }
            $script:Context = New-RestoreTestContext -RunId $script:Context.RunId -ArtifactsDir $folder
            if ($WithoutFolder) { Add-Member -InputObject $script:Context -NotePropertyName 'ArtifactsDir' -NotePropertyValue '' -Force }
            $script:Mock.Context = $script:Context
        }

        function Get-BlobLease {
            Get-RestoreLease -Context $script:Context -Provider 'azure-backup-blob' -Key $script:TargetId
        }

        # What the service did when the request was taken and the call that sent it never learned of it: the target account is there and restore jobs of the vault started at the time given.
        function Start-ServiceRestoreOnly {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It changes a fake in memory.')]
            param([int]$Jobs = 1, [datetime]$Start = [datetime]::UtcNow)
            $script:Mock.AccountExists = $true
            for ($index = 0; $index -lt $Jobs; $index++) {
                $script:Mock.JobList.Add([pscustomobject]@{ id = "$script:VaultId/jobs/job000$($index + 1)"; name = "job000$($index + 1)"; properties = [pscustomobject]@{ operation = 'Restore'; operationCategory = 'Restore'; status = 'Completed'; startTime = $Start.ToString('o'); endTime = $Start.ToString('o') } })
            }
        }
    }

    Context 'after a complete first call, with the artifacts folder of the run' {

        It 'writes the lease just before the request (requested, with the vault and no job), and leaves it completed with the job and the instant that the result reports' {
            $first = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $first.PSObject.Properties.Name | Should -Not -Contain 'failure'
            $script:Mock.LeaseAtPost | Should -Not -BeNullOrEmpty
            $script:Mock.LeaseAtPost.State | Should -BeExactly 'requested'
            $script:Mock.LeaseAtPost.JobId | Should -BeNullOrEmpty
            $script:Mock.LeaseAtPost.VaultId | Should -BeExactly $script:VaultId
            $script:Mock.LeaseAtPost.Key | Should -BeExactly $script:TargetId
            $lease = Get-BlobLease
            $lease.State | Should -BeExactly 'completed'
            $lease.JobId | Should -BeExactly 'job0001'
            $lease.RequestedAt.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture) | Should -BeExactly $first.requestedAt
        }

        It 'sends no restore request, no validate request, no account PUT and no role on a second call, and hands over the refs and the restored resources of the first (I1, I3)' {
            $first = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $writesAfterFirst = @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count
            $rolesAfterFirst = $script:Mock.Roles.Count
            Start-BlobFreshCall
            $second = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $second.PSObject.Properties.Name | Should -Not -Contain 'failure'
            @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be $writesAfterFirst
            (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 1
            (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/validateRestore$').Count | Should -Be 1
            (Get-CallBy -State $script:Az -Method 'PUT' -Pattern 'storageAccounts/').Count | Should -Be 1
            $script:Mock.Roles.Count | Should -Be $rolesAfterFirst
            $second.requestedAt | Should -BeExactly $first.requestedAt
            @($second.cleanupRefs | ForEach-Object { '{0}|{1}' -f $_.kind, $_.resourceId }) | Should -Be @($first.cleanupRefs | ForEach-Object { '{0}|{1}' -f $_.kind, $_.resourceId })
            @($second.restoredRefs | ForEach-Object { '{0}|{1}|{2}' -f $_.kind, $_.resourceId, $(if ($null -ne $_.PSObject.Properties['container']) { $_.container } else { '' }) }) | Should -Be @($first.restoredRefs | ForEach-Object { '{0}|{1}|{2}' -f $_.kind, $_.resourceId, $(if ($null -ne $_.PSObject.Properties['container']) { $_.container } else { '' }) })
            $second.recoveryPoint.id | Should -BeExactly $first.recoveryPoint.id
            (Get-BlobLease).State | Should -BeExactly 'completed'
        }

        It 'removes nothing when a read of the second call fails (a failing call removes nothing that the first made), and the lease stays completed' {
            [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option)
            $cleanupAfterFirst = $script:Mock.Cleanup.Count
            Start-BlobFreshCall
            $script:Mock.WaitFails = $true
            $thrown = $null
            try { [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option) }
            catch { $thrown = $_ }
            $thrown | Should -Not -BeNullOrEmpty
            $script:Mock.Cleanup.Count | Should -Be $cleanupAfterFirst
            @($script:Az.Calls | Where-Object { $_.Method -ceq 'DELETE' }).Count | Should -Be 0
            (Get-BlobLease).State | Should -BeExactly 'completed'
        }
    }

    Context 'with no artifacts folder (the degraded path, as before the lease)' {

        It 'sends the restore request again for the same run on a fresh context, and the call completes' {
            Add-Member -InputObject $script:Context -NotePropertyName 'ArtifactsDir' -NotePropertyValue '' -Force
            [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option)
            Start-BlobFreshCall -WithoutFolder
            $second = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $second.PSObject.Properties.Name | Should -Not -Contain 'failure'
            (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 2
            Get-BlobLease | Should -BeNullOrEmpty
        }

        It 'removes nothing that the first call made when the second call fails: the account that it finds is adopted, handed over in cleanupRefs, and never removed' {
            Add-Member -InputObject $script:Context -NotePropertyName 'ArtifactsDir' -NotePropertyValue '' -Force
            [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option)
            $cleanupAfterFirst = $script:Mock.Cleanup.Count
            Start-BlobFreshCall -WithoutFolder
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } }))
            $thrown = $null
            try { [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option) }
            catch { $thrown = $_ }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            $script:Mock.Cleanup.Count | Should -Be $cleanupAfterFirst
            @($script:Az.Calls | Where-Object { $_.Method -ceq 'DELETE' }).Count | Should -Be 0
            $script:Mock.AccountExists | Should -BeTrue
        }

        It 'hands the adopted account over in cleanupRefs when the second call ends in a failure that the call returns' {
            Add-Member -InputObject $script:Context -NotePropertyName 'ArtifactsDir' -NotePropertyValue '' -Force
            [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option)
            Start-BlobFreshCall -WithoutFolder
            $script:Mock.Job.status = 'Failed'
            $script:Mock.Job.errorCode = 'UserErrorExampleCode'
            $second = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $second.failure.reason | Should -BeExactly 'engine-error'
            @($second.cleanupRefs | ForEach-Object { $_.resourceId }) | Should -Contain $script:TargetId
            $script:Mock.Cleanup.Count | Should -Be 0
        }
    }

    Context 'a lease that an earlier call left' {

        It 'requested, with the one restore job that started after the request: adopts the job, sends no request, no validate request, no account PUT and no role (the lease becomes completed)' {
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-blob' -Key $script:TargetId -State 'requested' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId)
            Start-ServiceRestoreOnly
            $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
            (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/(restore|validateRestore)$').Count | Should -Be 0
            (Get-CallBy -State $script:Az -Method 'PUT' -Pattern 'storageAccounts/').Count | Should -Be 0
            $script:Mock.Roles.Count | Should -Be 0
            @($script:Mock.Waits | ForEach-Object { $_.JobId }) | Should -Be @('job0001')
            @($script:Mock.Waits | Where-Object { $_.WaitOutThrottle }).Count | Should -Be 1 -Because 'a job that a lease names is waited for with the wait that waits a throttle out'
            (Get-BlobLease).State | Should -BeExactly 'completed'
        }

        It 'requested, with no job: sends no request and creates nothing, and ends as engine-error; the lease stays requested' {
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-blob' -Key $script:TargetId -State 'requested' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId)
            $script:Mock.AccountExists = $true
            $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $result.failure.reason | Should -BeExactly 'engine-error'
            @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
            $script:Mock.Cleanup.Count | Should -Be 0
            (Get-BlobLease).State | Should -BeExactly 'requested'
        }

        It 'requested, with two jobs that started after the request: adopts none, sends no request and creates nothing; the lease stays requested' {
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-blob' -Key $script:TargetId -State 'requested' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId)
            Start-ServiceRestoreOnly -Jobs 2
            $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $result.failure.reason | Should -BeExactly 'engine-error'
            @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
            (Get-BlobLease).State | Should -BeExactly 'requested'
        }

        It 'accepted: waits for the job of the lease, sends no request, no validate request, no account PUT and no role' {
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-blob' -Key $script:TargetId -State 'accepted' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId -JobId 'job0001')
            $script:Mock.AccountExists = $true
            $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
            @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
            $script:Mock.Roles.Count | Should -Be 0
            @($script:Mock.Waits | ForEach-Object { $_.JobId }) | Should -Be @('job0001')
            @($result.cleanupRefs | ForEach-Object { $_.resourceId }) | Should -Be @($script:TargetId)
            (Get-BlobLease).State | Should -BeExactly 'completed'
        }

        It 'abandoned: sends a new request' {
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-blob' -Key $script:TargetId -State 'abandoned' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId)
            $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
            (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 1
            (Get-BlobLease).State | Should -BeExactly 'completed'
        }

        It 'completed, when the account is gone: counts as abandoned and sends a new request' {
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-blob' -Key $script:TargetId -State 'completed' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId -JobId 'job0001')
            $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
            (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 1
        }

        It 'completed, when the account is there and carries no tag of the run: counts as abandoned and sends a new request' {
            [void](Set-RestoreLease -Context $script:Context -Provider 'azure-backup-blob' -Key $script:TargetId -State 'completed' -RequestedAt ([datetime]::UtcNow.AddSeconds(-5)) -VaultId $script:VaultId -JobId 'job0001')
            $untagged = [pscustomobject]@{ id = $script:TargetId; name = $script:TargetName; tags = [pscustomobject]@{}; properties = [pscustomobject]@{ provisioningState = 'Succeeded' } }
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/blb[a-z0-9]+$'; Body = $untagged }))
            $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
            (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 1
        }
    }

    Context 'a request that the service refused or that was lost' {

        It 'abandons the lease when the service refuses the request with <Status>, and a later call sends it again' -ForEach @(
            @{ Status = 403; Code = 'AuthorizationFailed' }
            @{ Status = 400; Code = 'BadRequest' }
            @{ Status = 429; Code = 'TooManyRequests' }
        ) {
            $refusal = New-AzRestRoute -Entry @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Fail = @{ Status = $Status; Code = $Code } }
            $script:Az.Routes.Insert(0, $refusal)
            $thrown = $null
            try { [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option) }
            catch { $thrown = $_ }
            $thrown | Should -Not -BeNullOrEmpty
            (Get-BlobLease).State | Should -BeExactly 'abandoned'
            [void]$script:Az.Routes.Remove($refusal)
            Start-BlobFreshCall
            $second = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $second.PSObject.Properties.Name | Should -Not -Contain 'failure'
            (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 2
        }

        It 'leaves the lease requested when the refusal proves nothing (<Status>), and a later call finds no job and sends no request' -ForEach @(
            @{ Status = 500; Code = 'InternalServerError' }
            @{ Status = 503; Code = 'ServiceUnavailable' }
            @{ Status = 408; Code = 'RequestTimeout' }
        ) {
            $refusal = New-AzRestRoute -Entry @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Fail = @{ Status = $Status; Code = $Code } }
            $script:Az.Routes.Insert(0, $refusal)
            $thrown = $null
            try { [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option) }
            catch { $thrown = $_ }
            $thrown | Should -Not -BeNullOrEmpty
            (Get-BlobLease).State | Should -BeExactly 'requested'
            [void]$script:Az.Routes.Remove($refusal)
            Start-BlobFreshCall
            $second = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $second.failure.reason | Should -BeExactly 'engine-error'
            (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 1
        }

        It 'never lets a lease that cannot be written replace the refusal of the request: the call raises the refusal and the lease stays requested' {
            $refusal = New-AzRestRoute -Entry @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } }
            $script:Az.Routes.Insert(0, $refusal)
            Mock Write-RestoreLeaseFile -ModuleName AzureBackupRest -MockWith { if ($Text -match '"state":\s*"abandoned"') { throw [System.IO.IOException]::new('held for a moment by a scanner') }; [System.IO.File]::WriteAllText($Path, $Text, [System.Text.Encoding]::ASCII) }
            $thrown = $null
            try { [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option) }
            catch { $thrown = $_ }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            (Get-BlobLease).State | Should -BeExactly 'requested'
        }
    }

    Context 'a call that ends without a complete restore, when it began the lease' {

        It 'abandons the lease when the job failed and the call removed the account: a retry may send the request again' {
            $script:Mock.Job.status = 'Failed'
            $script:Mock.Job.errorCode = 'UserErrorExampleCode'
            $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $result.failure.reason | Should -BeExactly 'engine-error'
            (Get-BlobLease).State | Should -BeExactly 'abandoned'
        }

        It 'keeps the lease accepted when the job was still running at the deadline: a later call resumes at it' {
            $script:Mock.TimedOut = $true
            $script:Mock.Job.status = 'InProgress'
            $script:Mock.Job.endTime = $null
            $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            $result.failure.reason | Should -BeExactly 'timeout'
            (Get-BlobLease).State | Should -BeExactly 'accepted'
            (Get-BlobLease).JobId | Should -BeExactly 'job0001'
        }
    }

    Context 'a throttle after the request was sent' {

        It 'asks the wait for the job to wait a throttle out' {
            [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option)
            @($script:Mock.Waits | Where-Object { $_.WaitOutThrottle }).Count | Should -Be 1
        }

        It 'waits out a throttled list of the jobs when the answer of the request names none, and sends the restore request once' {
            [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Reply = ({ $null }) }))
            # the job of this run starts after the request that the call is about to send
            $script:Mock.JobList.Add([pscustomobject]@{ id = "$script:VaultId/jobs/job0001"; name = 'job0001'; properties = [pscustomobject]@{ operation = 'Restore'; operationCategory = 'Restore'; status = 'Completed'; startTime = [datetime]::UtcNow.AddMinutes(5).ToString('o'); endTime = [datetime]::UtcNow.AddMinutes(6).ToString('o') } })
            $global:BlobThrottle = New-AzRestRoute -Entry @{ Method = 'GET'; Pattern = '/backupVaults/bv-example/jobs$'; Fail = @{ Status = 429; Code = 'TooManyRequests' } }
            $script:Az.Routes.Insert(0, $global:BlobThrottle)
            $script:Mock.Az = $script:Az
            Mock Start-Sleep -ModuleName AzureBackupRest -MockWith { [void]$global:BlobMockState.Az.Routes.Remove($global:BlobThrottle) }
            $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
            Remove-Variable -Name BlobThrottle -Scope Global -ErrorAction SilentlyContinue
            $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
            (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 1
            $global:BlobMockState.Waits.Count | Should -Be 1
        }
    }
}

Describe 'the role helper of the stage-module framework under a WhatIf preference' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
        $script:Az = New-BlobWorld -Point 'recovery-point-vaulted'
        # Under a WhatIf preference New-TemporaryFile makes no file, so the real wrapper could not even write the body of a request; the writer is mocked to a path that does not exist (the fake az then reads no body).
        $state = @{ Cleanup = [System.Collections.Generic.List[object]]::new(); Verdict = @{}; CoreInput = $null; CoreCalls = 0; NoFile = (Join-Path $TestDrive 'no-such-file.json') }
        $global:BlobMockState = $state
        $script:Mock = $state
        Mock Write-ScanAzTempFile -ModuleName ScanEngine.Common { $global:BlobMockState.NoFile }
        Mock Test-RestorePreflight { [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $_.Id; state = 'pass'; reason = $null } }) } }
        Mock Invoke-RestoreCleanup {
            $state = $global:BlobMockState
            $state.Cleanup.Add(@{ Refs = @($CleanupRefs); WhatIfBound = $PesterBoundParameters.ContainsKey('WhatIf'); WhatIfOn = [bool]$WhatIfPreference })
            [pscustomobject]@{ removed = @($CleanupRefs | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'deleted' } }); failed = @(); skipped = @(); wouldRemove = @() }
        }
        $accountText = Get-BlobFixtureText 'storage-account'
                $put = { ConvertFrom-Json -InputObject $accountText }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'PUT'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/[a-z0-9]+$'; Reply = $put }
                @{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; Json = (Get-RoleDefinitionText) }
            ))
        $script:Option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; containers = @('container-a') }
    }

    It 'makes the helper throw RestoreRoleInvalid before it writes the role assignment when a global WhatIf preference is set, and removes the account that was created before it, whatever the preference says' {
        $saved = $global:WhatIfPreference
        $global:WhatIfPreference = $true
        $thrown = $null
        try { [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option) }
        catch { $thrown = $_ }
        finally { $global:WhatIfPreference = $saved }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleInvalid'
        @($script:Az.Calls | Where-Object { $_.Path -match 'roleAssignments' }).Count | Should -Be 0
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 0
        (Get-CallBy -State $script:Az -Method 'PUT' -Pattern 'storageAccounts').Count | Should -Be 1
        $script:Mock.Cleanup.Count | Should -Be 1
        $script:Mock.Cleanup[0].Refs[0].kind | Should -BeExactly 'storage-account'
        $script:Mock.Cleanup[0].WhatIfBound | Should -BeTrue
        $script:Mock.Cleanup[0].WhatIfOn | Should -BeFalse
    }

    It 'keeps -Preflight away from the helper and from every write under a global WhatIf preference' {
        $saved = $global:WhatIfPreference
        $global:WhatIfPreference = $true
        try { $answer = Invoke-BlobProvider -Context $script:Context -Option $script:Option -Preflight }
        finally { $global:WhatIfPreference = $saved }
        @($answer[0].checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $script:Mock.Cleanup.Count | Should -Be 0
    }
}

Describe 'the real job helpers behind the provider' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
        $script:Az = New-BlobWorld -Point 'recovery-point-vaulted'
        $state = @{ Cleanup = [System.Collections.Generic.List[object]]::new(); Roles = [System.Collections.Generic.List[hashtable]]::new(); Verdict = @{}; CoreInput = $null; CoreCalls = 0 }
        $global:BlobMockState = $state
        $script:Mock = $state
        Mock Test-RestorePreflight { [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $_.Id; state = 'pass'; reason = $null } }) } }
        Mock Invoke-WithRestoreRole {
            try { $answer = @(& $Probe) }
            catch { $answer = @($false) }
            if ($answer.Count -ne 1 -or $answer[0] -isnot [bool] -or -not $answer[0]) { return [pscustomobject]@{ State = 'unavailable'; Reason = 'role'; Detail = 'x'; Value = $null } }
            $items = @(& $ScriptBlock)
            [pscustomobject]@{ State = 'completed'; Reason = $null; Detail = $null; Value = $(if ($items.Count -eq 1) { $items[0] } else { $items }) }
        }
        Mock Invoke-RestoreCleanup { $global:BlobMockState.Cleanup.Add(@{ Refs = @($CleanupRefs) }); [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() } }
        $accountText = Get-BlobFixtureText 'storage-account'
        $triggerText = Get-BlobFixtureText 'restore-trigger'
        $put = { ConvertFrom-Json -InputObject $accountText }.GetNewClosure()
        $trigger = { ConvertFrom-Json -InputObject $triggerText }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'PUT'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/[a-z0-9]+$'; Reply = $put }
                @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/validateRestore$'; Body = $null }
                @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Reply = $trigger }
                @{ Method = 'GET'; Pattern = '/backupVaults/bv-example/jobs/job0001$'; Json = (Get-BlobFixtureText 'job-completed') }
            ))
        $script:Option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; containers = @('container-a') }
    }

    It 'polls the job of the vault through the Backup door and reads its times in UTC, and the probe of the role wait is the validate-restore (a true answer when the call is accepted)' {
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        (Get-CallBy -State $script:Az -Method 'GET' -Pattern '/backupVaults/bv-example/jobs/job0001$').Count | Should -Be 1
        $result.jobStartedAt | Should -BeExactly '2026-11-10T20:01:00Z'
        $result.jobCompletedAt | Should -BeExactly '2026-11-10T20:09:30Z'
        (ConvertTo-RestoreModuleResult -Result $result).coverage.state | Should -BeExactly 'complete'
        $script:Az.Violations.Count | Should -Be 0
    }

    It 'treats a probe that the service refuses as not ready, and answers the boolean false, not an error' {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'POST'; Pattern = '/backupInstances/bi-example/validateRestore$'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } }))
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.failure.reason | Should -BeExactly 'role'
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 0
    }
}

Describe 'the whole flow over the fake az, with the real role helper of the stage-module framework and the real job helpers' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Context = New-RestoreTestContext
        $script:Az = New-BlobWorld -Point 'recovery-point-vaulted'
        $state = @{
            Order = [System.Collections.Generic.List[string]]::new()
            Cleanup = [System.Collections.Generic.List[object]]::new()
            Revoke = [System.Collections.Generic.List[object]]::new()
            RevokeFails = $false
            JobFails = $false
            Verdict = @{}; CoreInput = $null; CoreCalls = 0
        }
        $global:BlobMockState = $state
        $script:Mock = $state
        Mock Test-RestorePreflight { [pscustomobject]@{ checks = @($Checks | ForEach-Object { [pscustomobject]@{ id = $_.Id; state = 'pass'; reason = $null } }) } }
        # The executor is mocked twice: for the provider (the account) and for the role helper, which calls it from its own module (the role assignment).
        Mock Invoke-RestoreCleanup {
            $state = $global:BlobMockState
            $state.Order.Add('cleanup')
            $state.Cleanup.Add(@{ Refs = @($CleanupRefs) })
            [pscustomobject]@{ removed = @($CleanupRefs | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'deleted' } }); failed = @(); skipped = @(); wouldRemove = @() }
        }
        Mock Invoke-RestoreCleanup -ModuleName RestoreRole {
            $state = $global:BlobMockState
            $state.Order.Add('revoke')
            $state.Revoke.Add(@{ Refs = @($CleanupRefs) })
            $entry = @($CleanupRefs | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'deleted' } })
            if ($state.RevokeFails) { return [pscustomobject]@{ removed = @(); failed = $entry; skipped = @(); wouldRemove = @() } }
            [pscustomobject]@{ removed = $entry; failed = @(); skipped = @(); wouldRemove = @() }
        }
        Mock Start-Sleep -ModuleName RestoreRole { }
        $accountText = Get-BlobFixtureText 'storage-account'
        $triggerText = Get-BlobFixtureText 'restore-trigger'
        $completedText = Get-BlobFixtureText 'job-completed'
        $failedText = Get-BlobFixtureText 'job-failed'
        $order = $state.Order
        $putAccount = { $order.Add('put-account'); ConvertFrom-Json -InputObject $accountText }.GetNewClosure()
        $grant = { param($Call) $order.Add('grant'); [pscustomobject]@{ id = $Call.Path } }.GetNewClosure()
        $validate = { $order.Add('validate'); $null }.GetNewClosure()
        $restore = { $order.Add('restore'); ConvertFrom-Json -InputObject $triggerText }.GetNewClosure()
        $job = { $order.Add('job'); ConvertFrom-Json -InputObject $(if ($state.JobFails) { $failedText } else { $completedText }) }.GetNewClosure()
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'PUT'; Pattern = '/providers/Microsoft\.Storage/storageAccounts/[a-z0-9]+$'; Reply = $putAccount }
                @{ Method = 'PUT'; Pattern = '/providers/Microsoft\.Authorization/roleAssignments/[0-9a-fA-F-]+$'; Reply = $grant }
                @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/validateRestore$'; Reply = $validate }
                @{ Method = 'POST'; Pattern = '/backupInstances/bi-example/restore$'; Reply = $restore }
                @{ Method = 'GET'; Pattern = '/backupVaults/bv-example/jobs/job0001$'; Reply = $job }
            ))
        $script:TargetName = New-RestoreResourceName -RunId $script:Context.RunId -Index 0 -Prefix 'blb' -Kind StorageAccount
        $script:TargetId = "$script:TwinGroupId/providers/Microsoft.Storage/storageAccounts/$script:TargetName"
        $script:Option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; containers = @('container-a') }
    }

    It 'grants the role to the vault identity on the target account, validates, restores once, waits for the job, revokes the role, and leaves only the account (the order, the grant and the refs)' {
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.PSObject.Properties.Name | Should -Not -Contain 'failure'
        ($script:Mock.Order -join ',') | Should -BeExactly 'put-account,grant,validate,restore,job,revoke'
        $grant = @($script:Az.Calls | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/roleAssignments/' })
        $grant.Count | Should -Be 1
        $grant[0].Path | Should -Match ('\A' + [regex]::Escape($script:TargetId) + '/providers/Microsoft\.Authorization/roleAssignments/[0-9a-f-]{36}\z')
        $grant[0].Body['properties']['principalId'] | Should -BeExactly $script:PrincipalId
        $grant[0].Body['properties']['principalType'] | Should -BeExactly 'ServicePrincipal'
        $grant[0].Body['properties']['roleDefinitionId'] | Should -BeExactly "/subscriptions/$script:Sub/providers/Microsoft.Authorization/roleDefinitions/$script:RoleGuid"
        $script:Mock.Revoke.Count | Should -Be 1
        $script:Mock.Revoke[0].Refs[0].kind | Should -BeExactly 'role-assignment'
        $script:Mock.Cleanup.Count | Should -Be 0
        @($script:Context.Restore.CleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('storage-account')
        $script:Az.Violations.Count | Should -Be 0
        (ConvertTo-RestoreModuleResult -Result $result).coverage.state | Should -BeExactly 'complete'
    }

    It 'revokes the role before the provider removes the account when the job fails' {
        $script:Mock.JobFails = $true
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        $result.failure.reason | Should -BeExactly 'engine-error'
        ($script:Mock.Order -join ',') | Should -BeExactly 'put-account,grant,validate,restore,job,revoke,cleanup'
        $script:Mock.Cleanup[0].Refs[0].resourceId | Should -BeExactly $script:TargetId
        @($result.cleanupRefs).Count | Should -Be 0
    }

    It 'lets the error of a role that cannot be revoked through, keeps its ref for the cleanup at the end of the drill, and still removes the account' {
        $script:Mock.RevokeFails = $true
        $thrown = $null
        try { [void](Invoke-BlobProvider -Context $script:Context -Option $script:Option) }
        catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleRevokeError'
        ($script:Mock.Order -join ',') | Should -BeExactly 'put-account,grant,validate,restore,job,revoke,cleanup'
        @($script:Mock.Cleanup[0].Refs).Count | Should -Be 1
        $script:Mock.Cleanup[0].Refs[0].kind | Should -BeExactly 'storage-account'
        @($script:Context.Restore.CleanupRefs | Where-Object { $_.kind -ceq 'role-assignment' }).Count | Should -Be 1
    }

    It 'turns the budget of the real helper into the failure role when the vault keeps refusing the validate request, and sends no restore request' {
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'POST'; Pattern = '/backupInstances/bi-example/validateRestore$'; Fail = @{ Status = 403; Code = 'AuthorizationFailed' } }))
        $option = New-BlobOption -Override @{ recoveryPoint = @{ id = $script:PointId }; containers = @('container-a'); propagationBudgetSeconds = 1 }
        $result = (Invoke-BlobProvider -Context $script:Context -Option $option)[0]
        $result.failure.reason | Should -BeExactly 'role'
        (Get-CallBy -State $script:Az -Method 'POST' -Pattern '/restore$').Count | Should -Be 0
        ($script:Mock.Order -join ',') | Should -BeExactly 'put-account,grant,revoke,cleanup'
        $script:Mock.Cleanup[0].Refs[0].resourceId | Should -BeExactly $script:TargetId
    }

    It 'finds no problem in the 15 actions of the custom role with the real Get-RestoreRoleActionProblem, and wildcard-action and privileged-action in the 18 actions of the built-in role as observed (no double: the real module)' {
        $module = Get-Module -Name RestoreRole
        $module | Should -Not -BeNullOrEmpty
        $own = @(Get-RoleActionOf -Text (Get-RoleDefinitionText))
        if (Skip-WhenNoRecording -Path (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'azure-backup-vm' 'role-storage-account-backup-contributor.json')) { return }
        $observed = @(Get-RoleActionOf -Text (Get-ObservedRoleAsCustomText))
        $own.Count | Should -Be 15
        $observed.Count | Should -Be 18
        @(& $module { param($list) Get-RestoreRoleActionProblem -Action $list } $own).Count | Should -Be 0
        $code = @(& $module { param($list) Get-RestoreRoleActionProblem -Action $list } $observed)
        $code | Should -Contain 'wildcard-action'
        $code | Should -Contain 'privileged-action'
    }

    It 'takes the 15 actions of the custom role as read: the real Invoke-WithRestoreRole grants the role at the target account, runs the script block while it is held and revokes it' {
        $list = @(Get-RoleActionOf -Text (Get-RoleDefinitionText))
        $order = $script:Mock.Order
        $inside = { $order.Add('inside'); 'ran' }.GetNewClosure()
        $answer = Invoke-WithRestoreRole -PrincipalId $script:PrincipalId -Scope $script:TargetId -RoleDefinition @{ Id = "/subscriptions/$script:Sub/providers/Microsoft.Authorization/roleDefinitions/$script:RoleGuid"; Actions = $list } -Probe { $true } -Context $script:Context -ScriptBlock $inside
        $answer.State | Should -BeExactly 'completed'
        $answer.Value | Should -BeExactly 'ran'
        ($script:Mock.Order -join ',') | Should -BeExactly 'grant,inside,revoke'
    }

    It 'refuses with the real Invoke-WithRestoreRole a list that holds <Case>: RestoreRoleInvalid before anything is sent, and no ref is recorded (the helper judges the list it is told, so a provider never trims it)' -ForEach @(
        @{ Case = 'the write of locks'; Extra = 'Microsoft.Authorization/locks/write' }
        @{ Case = 'the delete of locks'; Extra = 'Microsoft.Authorization/locks/delete' }
        @{ Case = 'the star read of Microsoft.Authorization'; Extra = 'Microsoft.Authorization/*/read' }
    ) {
        $list = @(@(Get-RoleActionOf -Text (Get-RoleDefinitionText)) + $Extra)
        $thrown = $null
        try { [void](Invoke-WithRestoreRole -PrincipalId $script:PrincipalId -Scope $script:TargetId -RoleDefinition @{ Id = "/subscriptions/$script:Sub/providers/Microsoft.Authorization/roleDefinitions/$script:RoleGuid"; Actions = $list } -Probe { $true } -Context $script:Context -ScriptBlock { 'ran' }) }
        catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleInvalid'
        $script:Az.Calls.Count | Should -Be 0
        @($script:Context.Restore.CleanupRefs).Count | Should -Be 0
        $script:Mock.Order.Count | Should -Be 0
    }

    It 'never grants a role that the helper refuses: a definition of the custom role that holds <Case> ends in unavailable(role-definition-privileged) before the account is created, and no role assignment is written' -ForEach @(
        @{ Case = 'the built-in role as observed (18 actions, the star read of Microsoft.Authorization and the two lock actions among them)'; Kind = 'observed'; Extra = $null }
        @{ Case = 'the write of locks'; Kind = 'action'; Extra = 'Microsoft.Authorization/locks/write' }
    ) {
        if ($Kind -ceq 'observed') { if (Skip-WhenNoRecording -Path (Join-Path $script:RepoRoot 'tests' 'azure-backup-restore' 'fixtures' 'api' 'azure-backup-vm' 'role-storage-account-backup-contributor.json')) { return } }
        $text = Get-PrivilegedDefinitionText -Kind $Kind -Extra $Extra
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/providers/Microsoft\.Authorization/roleDefinitions$'; RequireParameter = '$filter'; Json = $text }))
        $result = (Invoke-BlobProvider -Context $script:Context -Option $script:Option)[0]
        (Get-CheckOf -Answer $result.preflight -Id 'role').reason | Should -BeExactly 'role-definition-privileged'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        @($script:Az.Calls | Where-Object { $_.Path -match 'roleAssignments' }).Count | Should -Be 0
        $script:Mock.Order.Count | Should -Be 0
        $script:Mock.Revoke.Count | Should -Be 0
        $script:Mock.Cleanup.Count | Should -Be 0
        @($script:Context.Restore.CleanupRefs).Count | Should -Be 0
    }
}
