#Requires -Version 7.4
#Requires -Modules Pester

# src/scripts/dr-pipeline/stage-modules/restore/cleanup/disk.ps1, the cleanup handler of the kind disk, which only azure-backup-disk emits.
# What it guards: the file holds only functions and defines Test-DiskProvenance and Remove-DiskResource with the parameters Ref and Context (the stage-module framework rejects any
# other top-level statement as handler-invalid); the proof is Test-RunTagProvenance only (a tagged disk of this run is proven; an untagged disk, a disk of
# another run and an id of another resource type are not, and nothing is deleted); a missing disk is exists:false and skipped; a disk that a machine holds
# (managedBy) is skipped with the reason managed-by and never deleted; the one delete is Invoke-CleanupDelete (a fake ARM records exactly one DELETE for a
# removal, and the file holds no other delete call: no string constant equal to DELETE in any letter case, no Remove-Az command, no az, no web cmdlet); the
# api-version comes from Get-AzureBackupApiVersion -Family Disk, called inside a function after an import of AzureBackupRest.psm1 in the same function
# (no literal, no $script: variable, no top-level import), and the import works in a session in which only RestoreProvider is loaded.
# Every shape here is synthetic (no managed disk of a Backup vault was available to read). The fake ARM and its mock of az in the scope of
# ScanEngine.Common are the stage-module framework's (tests/stage-framework/provider-suite/FakeArm.ps1, read only); nothing here reaches Azure and every test writes only under $TestDrive.

BeforeDiscovery {
    $zeroWidth = [string][char]0x200B
    $softHyphen = [string][char]0x00AD
    $script:RunTagVariantCase = @(
        @{ Name = 'no drillId tag at all'; Tag = @{ other = 'x' }; Reason = 'not-tagged' }
        @{ Name = 'a drillId tag of another run'; Tag = @{ drillId = 'dr-20261105-ffffffff' }; Reason = 'tag-mismatch' }
        @{ Name = 'the run id in upper case'; Tag = @{ drillId = 'DR-20261105-0A1B2C3D' }; Reason = 'tag-mismatch' }
        @{ Name = 'the run id and a zero-width space (U+200B)'; Tag = @{ drillId = ('dr-20261105-0a1b2c3d' + $zeroWidth) }; Reason = 'tag-mismatch' }
        @{ Name = 'the run id with a soft hyphen (U+00AD) inside'; Tag = @{ drillId = ('dr-20261105-0a1b' + $softHyphen + '2c3d') }; Reason = 'tag-mismatch' }
        @{ Name = 'the run id and a trailing space'; Tag = @{ drillId = 'dr-20261105-0a1b2c3d ' }; Reason = 'tag-mismatch' }
        @{ Name = 'the tag name in another letter case'; Tag = @{ DRILLID = 'dr-20261105-0a1b2c3d' }; Reason = 'not-tagged' }
        @{ Name = 'an empty drillId'; Tag = @{ drillId = '' }; Reason = 'tag-mismatch' }
    )
    $script:WrongTypeCase = @(
        @{ Name = 'a virtual machine'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/vm-1' }
        @{ Name = 'a storage account'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Storage/storageAccounts/st1' }
        @{ Name = 'a snapshot'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/snapshots/snap-1' }
        @{ Name = 'a disk encryption set'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/diskEncryptionSets/des-1' }
        @{ Name = 'a type that only starts like disks'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disksX/d1' }
        @{ Name = 'a child of a disk'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/disks/d1/snapshots/s1' }
        @{ Name = 'a type of another provider that is named disks'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Other/disks/d1' }
        @{ Name = 'a disk type with a zero-width space inside'; Id = ('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/dis' + $zeroWidth + 'ks/d1') }
        @{ Name = 'a resource group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:HandlerRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup'
    $script:HandlerPath = Join-Path $script:HandlerRoot 'disk.ps1'
    # What this file may remove at the end: only what it loaded itself. CI runs every file of tests/unit in one process.
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:LibStateBefore = $null
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')
    $script:LibStateBefore = Get-FakeArmLibState

    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'AzureBackupRest.psm1') -ErrorAction Stop
    # The delete of the cleanup path polls the resource every 5 seconds until it reads not found: the module variable that its timing reads is shortened here.
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 30 } }

    $script:Context = New-RestoreTestContext
    $script:Run = $script:Context.RunId
    $script:DiskId = "/subscriptions/$($script:Context.Twin.SubscriptionId)/resourceGroups/$($script:Context.Twin.ResourceGroup)/providers/Microsoft.Compute/disks/rst-0000-0a1b2c3d"
    $script:DiskApiVersion = Get-AzureBackupApiVersion -Family Disk
    . $script:HandlerPath

    function New-DiskRef {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Id = $script:DiskId, [string]$RunId = $script:Run)
        [pscustomobject][ordered]@{ kind = 'disk'; resourceId = $Id; createdByRunId = $RunId }
    }

    function Get-DiskCall {
        param([string]$Method, [string]$Like)
        $calls = Get-FakeArmCall -Arm $script:Arm -Method $Method -Like $Like
        , $calls
    }

    # The disk as the service answers a read: top-level members such as managedBy are not modeled by the fake, so a read of the disk itself is a canned answer.
    function Add-DiskRead {
        param([string]$ManagedBy, [switch]$Empty, [int]$Times = [int]::MaxValue)
        $pattern = [regex]::Escape($script:DiskId) + '\?api-version='
        if ($Empty) { Add-FakeArmReply -Arm $script:Arm -Method GET -Pattern $pattern -Body 'null' -Times $Times }
        elseif ($PSBoundParameters.ContainsKey('ManagedBy')) { Add-FakeArmReply -Arm $script:Arm -Method GET -Pattern $pattern -Body (ConvertTo-Json -InputObject ([ordered]@{ id = $script:DiskId; name = 'rst-0000-0a1b2c3d'; managedBy = $ManagedBy }) -Compress) -Times $Times }
    }

    function Invoke-DiskCleanup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '', Justification = 'A helper of a test that forwards a switch.')]
        param([Parameter(Mandatory)][object[]]$Ref, [switch]$WhatIf)
        Push-Location $TestDrive
        try {
            # 60 seconds and not the 600 of the executor: a handler that deletes what it should keep ends the wait early and the test fails in a minute.
            if ($WhatIf) { Invoke-RestoreCleanup -CleanupRefs $Ref -Context $script:Context -BudgetSeconds 60 -WhatIf }
            else { Invoke-RestoreCleanup -CleanupRefs $Ref -Context $script:Context -BudgetSeconds 60 }
        }
        finally { Pop-Location }
    }

    function Get-HandlerAst {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:HandlerPath, [ref]$tokens, [ref]$errors)
        [pscustomobject]@{ Ast = $ast; Errors = @($errors); Tokens = $tokens }
    }
}

AfterAll {
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-FakeArmOwnModule -State $script:LibStateBefore
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the file cleanup/disk.ps1' {

    It 'parses, holds only function definitions and defines Test-DiskProvenance and Remove-DiskResource with the parameters Ref and Context' {
        $parsed = Get-HandlerAst
        $parsed.Errors.Count | Should -Be 0
        $ast = $parsed.Ast
        $ast.ParamBlock | Should -BeNullOrEmpty
        $ast.BeginBlock | Should -BeNullOrEmpty
        $ast.ProcessBlock | Should -BeNullOrEmpty
        @($ast.UsingStatements).Count | Should -Be 0
        $statements = @($ast.EndBlock.Statements)
        $statements.Count | Should -BeGreaterThan 1
        foreach ($statement in $statements) { $statement | Should -BeOfType [System.Management.Automation.Language.FunctionDefinitionAst] }
        $names = @($statements | ForEach-Object { $_.Name })
        $names | Should -Contain 'Test-DiskProvenance'
        $names | Should -Contain 'Remove-DiskResource'
        foreach ($name in @('Test-DiskProvenance', 'Remove-DiskResource')) {
            $function = $statements | Where-Object { $_.Name -ceq $name }
            @($function.Body.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Be @('Ref', 'Context')
            foreach ($parameter in $function.Body.ParamBlock.Parameters) { $parameter.StaticType.FullName | Should -BeExactly 'System.Management.Automation.PSObject' }
        }
    }

    It 'is loaded by the executor as a handler file (Test-RestoreCleanupHandlerFile accepts it)' {
        $accepted = & (Get-Module RestoreProvider) { param($Path) Test-RestoreCleanupHandlerFile -Path $Path -RemoveName 'Remove-DiskResource' -TestName 'Test-DiskProvenance' } $script:HandlerPath
        $accepted | Should -BeTrue
    }

    It 'is ASCII only' {
        [System.IO.File]::ReadAllText($script:HandlerPath) | Should -Not -Match '[^\x00-\x7F]'
    }

    It 'holds no $script: variable and no top-level variable (a dot-sourced file keeps none)' {
        $ast = (Get-HandlerAst).Ast
        $scriptScope = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -match '^(?i:script|global):' }, $true))
        $scriptScope.Count | Should -Be 0
        $ast.EndBlock.Statements.Count | Should -Be @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] }).Count
    }

    It 'has one delete path, Invoke-CleanupDelete: one call of it, no string constant equal to DELETE in any letter case, no Remove-Az command, no az and no web cmdlet' {
        $ast = (Get-HandlerAst).Ast
        $commands = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        @($commands | Where-Object { [string]::Equals($_, 'Invoke-CleanupDelete', [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -Be 1
        @($commands | Where-Object { $_ -match '^(?i)Remove-Az' }).Count | Should -Be 0
        @($commands | Where-Object { $_ -match '^(?i)(az|Invoke-RestMethod|Invoke-WebRequest|Invoke-ScanAzRest|Invoke-AzureBackupRest)$' }).Count | Should -Be 0
        $strings = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))
        foreach ($string in $strings) {
            [string]::Equals($string.Value, 'DELETE', [System.StringComparison]::OrdinalIgnoreCase) | Should -BeFalse -Because 'the verb is written only in Invoke-CleanupDelete'
        }
    }

    It 'reads the api-version through Get-AzureBackupApiVersion -Family Disk inside a function, and writes no api-version literal' {
        $ast = (Get-HandlerAst).Ast
        $strings = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))
        foreach ($string in $strings) {
            $string.Value | Should -Not -Match 'api-version'
            $string.Value | Should -Not -Match '\b[0-9]{4}-[0-9]{2}-[0-9]{2}\b'
        }
        $calls = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Get-AzureBackupApiVersion' }, $true))
        $calls.Count | Should -BeGreaterThan 0
        foreach ($call in $calls) {
            $parent = $call.Parent
            $inFunction = $false
            while ($null -ne $parent) { if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $inFunction = $true }; $parent = $parent.Parent }
            $inFunction | Should -BeTrue
            $family = @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $_.Value -ceq 'Disk' })
            $family.Count | Should -Be 1
        }
    }

    It 'imports AzureBackupRest.psm1 only inside a function body, by a path from PSScriptRoot, without -Force and without -Global' {
        $ast = (Get-HandlerAst).Ast
        $imports = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Import-Module' }, $true))
        $imports.Count | Should -BeGreaterThan 0
        foreach ($import in $imports) {
            $parent = $import.Parent
            $inFunction = $false
            while ($null -ne $parent) { if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $inFunction = $true }; $parent = $parent.Parent }
            $inFunction | Should -BeTrue
            $import.Extent.Text | Should -Match 'PSScriptRoot'
            $import.Extent.Text | Should -Match "'AzureBackupRest\.psm1'"
            $import.Extent.Text | Should -Match '-ErrorAction Stop'
            $import.Extent.Text | Should -Not -Match '-Force'
            $import.Extent.Text | Should -Not -Match '-Global'
        }
    }
}

Describe 'Test-DiskProvenance' {

    BeforeEach {
        $script:Arm = New-FakeArm
        Install-FakeArm -Arm $script:Arm
    }

    AfterEach {
        $script:Arm.Violations.Count | Should -Be 0 -Because 'the fake throws on a call it does not model and records it'
    }

    It 'proves a disk that carries the tag drillId of this run, reads the tags API of the disk once and deletes nothing' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = $script:Run })
        $answer = Test-DiskProvenance -Ref (New-DiskRef) -Context $script:Context
        $answer.exists | Should -BeTrue
        $answer.proven | Should -BeTrue
        $answer.reason | Should -BeNullOrEmpty
        $calls = Get-DiskCall
        $calls.Count | Should -Be 1
        $calls[0].Method | Should -BeExactly 'GET'
        $calls[0].Path | Should -BeExactly "$script:DiskId/providers/Microsoft.Resources/tags/default"
    }

    It 'does not prove a disk that carries <Name>' -ForEach $script:RunTagVariantCase {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag $Tag)
        $answer = Test-DiskProvenance -Ref (New-DiskRef) -Context $script:Context
        $answer.exists | Should -BeTrue
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly $Reason
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 0
    }

    It 'does not prove a disk that has no tags member at all' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId)
        $answer = Test-DiskProvenance -Ref (New-DiskRef) -Context $script:Context
        $answer.exists | Should -BeTrue
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly 'not-tagged'
    }

    It 'says exists:false with the reason not-found for a disk that is not there' {
        $answer = Test-DiskProvenance -Ref (New-DiskRef) -Context $script:Context
        $answer.exists | Should -BeFalse
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly 'not-found'
    }

    It 'does not prove an id of <Name>, even when it carries the tag of the run, and reads nothing' -ForEach $script:WrongTypeCase {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $Id -Tag @{ drillId = $script:Run })
        $answer = Test-DiskProvenance -Ref (New-DiskRef -Id $Id) -Context $script:Context
        $answer.exists | Should -BeTrue
        $answer.proven | Should -BeFalse
        $answer.reason | Should -BeExactly 'wrong-type'
        (Get-DiskCall).Count | Should -Be 0
    }

    It 'accepts the type of a disk in another letter case, as Azure compares ids' {
        $id = $script:DiskId -replace 'Microsoft\.Compute/disks', 'microsoft.compute/DISKS'
        [void](Add-FakeArmResource -Arm $script:Arm -Id $id -Tag @{ drillId = $script:Run })
        (Test-DiskProvenance -Ref (New-DiskRef -Id $id) -Context $script:Context).proven | Should -BeTrue
    }

    It 'answers the pinned envelope and nothing else: exists and proven as booleans, and a reason that is a token or empty' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = $script:Run })
        $answer = Test-DiskProvenance -Ref (New-DiskRef) -Context $script:Context
        @($answer.PSObject.Properties.Name | Sort-Object) | Should -Be @('exists', 'proven', 'reason')
        $answer.exists | Should -BeOfType [bool]
        $answer.proven | Should -BeOfType [bool]
    }

    It 'throws and never returns a failure of the read that it cannot judge (the executor reports handler-error)' {
        Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern 'providers/Microsoft.Resources/tags/default' -Status 403 -Code 'AuthorizationFailed'
        { Test-DiskProvenance -Ref (New-DiskRef) -Context $script:Context } | Should -Throw
    }
}

Describe 'Remove-DiskResource' {

    BeforeEach {
        $script:Arm = New-FakeArm
        Install-FakeArm -Arm $script:Arm
    }

    AfterEach {
        $script:Arm.Violations.Count | Should -Be 0 -Because 'the fake throws on a call it does not model and records it'
    }

    It 'removes a disk that no machine holds with exactly one DELETE, at the api-version of the Disk family, and reads it back as gone' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = $script:Run })
        $answer = Remove-DiskResource -Ref (New-DiskRef) -Context $script:Context
        $answer.state | Should -BeExactly 'removed'
        $answer.reason | Should -BeExactly 'deleted'
        @($answer.PSObject.Properties.Name | Sort-Object) | Should -Be @('reason', 'state')
        $deletes = Get-DiskCall -Method 'DELETE'
        $deletes.Count | Should -Be 1
        $deletes[0].Path | Should -BeExactly $script:DiskId
        $deletes[0].ApiVersion | Should -BeExactly "api-version=$script:DiskApiVersion"
        $script:DiskApiVersion | Should -Match '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
        Test-FakeArmResource -Arm $script:Arm -Id $script:DiskId | Should -BeFalse
    }

    It 'skips a disk that a machine holds, with the reason managed-by, and sends no DELETE' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = $script:Run })
        Add-DiskRead -ManagedBy '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/vm-1'
        $answer = Remove-DiskResource -Ref (New-DiskRef) -Context $script:Context
        $answer.state | Should -BeExactly 'skipped'
        $answer.reason | Should -BeExactly 'managed-by'
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 0
        Test-FakeArmResource -Arm $script:Arm -Id $script:DiskId | Should -BeTrue
    }

    It 'takes an empty managedBy for a disk that no machine holds' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = $script:Run })
        # the canned read answers the first read only: the polls that follow the delete go to the model, which has no managedBy
        Add-DiskRead -ManagedBy '' -Times 1
        (Remove-DiskResource -Ref (New-DiskRef) -Context $script:Context).state | Should -BeExactly 'removed'
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 1
    }

    It 'skips a disk whose managedBy is not text, because a member that is not text rules no machine out' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = $script:Run })
        Add-FakeArmReply -Arm $script:Arm -Method GET -Pattern ([regex]::Escape($script:DiskId) + '\?api-version=') -Body '{"id":"x","managedBy":{"id":"y"}}'
        $answer = Remove-DiskResource -Ref (New-DiskRef) -Context $script:Context
        $answer.state | Should -BeExactly 'skipped'
        $answer.reason | Should -BeExactly 'managed-by'
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 0
    }

    It 'takes a managedBy of null for a disk that no machine holds' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = $script:Run })
        Add-FakeArmReply -Arm $script:Arm -Method GET -Pattern ([regex]::Escape($script:DiskId) + '\?api-version=') -Body '{"id":"x","managedBy":null}' -Times 1
        (Remove-DiskResource -Ref (New-DiskRef) -Context $script:Context).state | Should -BeExactly 'removed'
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 1
    }

    It 'is skipped as not-found, with no DELETE, when the disk is gone at the read' {
        $answer = Remove-DiskResource -Ref (New-DiskRef) -Context $script:Context
        $answer.state | Should -BeExactly 'skipped'
        $answer.reason | Should -BeExactly 'not-found'
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 0
    }

    It 'sends no DELETE and throws when the answer of the read is empty, because managedBy cannot be judged' {
        Add-DiskRead -Empty
        { Remove-DiskResource -Ref (New-DiskRef) -Context $script:Context } | Should -Throw
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 0
    }

    It 'sends no DELETE and throws when the read is refused' {
        Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern ([regex]::Escape($script:DiskId) + '\?api-version=') -Status 403 -Code 'AuthorizationFailed'
        { Remove-DiskResource -Ref (New-DiskRef) -Context $script:Context } | Should -Throw
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 0
    }
}

Describe 'the handler through the real executor Invoke-RestoreCleanup' {

    BeforeEach {
        $script:Arm = New-FakeArm
        Install-FakeArm -Arm $script:Arm
    }

    AfterEach {
        $script:Arm.Violations.Count | Should -Be 0 -Because 'the fake throws on a call it does not model and records it'
    }

    It 'removes a tagged disk of this run with one DELETE and reads the tags API before it' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = $script:Run })
        $outcome = Invoke-DiskCleanup -Ref @(New-DiskRef)
        $outcome.removed.Count | Should -Be 1
        $outcome.failed.Count | Should -Be 0
        $outcome.removed[0].kind | Should -BeExactly 'disk'
        $deletes = Get-DiskCall -Method 'DELETE'
        $deletes.Count | Should -Be 1
        $calls = Get-DiskCall
        $calls[0].Path | Should -BeExactly "$script:DiskId/providers/Microsoft.Resources/tags/default"
        $calls[0].Index | Should -BeLessThan $deletes[0].Index
        Test-FakeArmResource -Arm $script:Arm -Id $script:DiskId | Should -BeFalse
    }

    It 'fails an untagged disk as not-proven and deletes nothing: the disk is untagged until the provider tags it' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId)
        $outcome = Invoke-DiskCleanup -Ref @(New-DiskRef)
        $outcome.failed.Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        $outcome.failed[0].detail | Should -BeExactly 'not-tagged'
        $outcome.removed.Count | Should -Be 0
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 0
        Test-FakeArmResource -Arm $script:Arm -Id $script:DiskId | Should -BeTrue
    }

    It 'fails a disk of another run as not-proven and deletes nothing' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = 'dr-20261105-ffffffff' })
        $outcome = Invoke-DiskCleanup -Ref @(New-DiskRef)
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        $outcome.failed[0].detail | Should -BeExactly 'tag-mismatch'
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 0
    }

    It 'fails a ref of this kind that names a storage account as not-proven (wrong-type) and reads nothing' {
        $storage = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Storage/storageAccounts/st1'
        [void](Add-FakeArmResource -Arm $script:Arm -Id $storage -Tag @{ drillId = $script:Run })
        $outcome = Invoke-DiskCleanup -Ref @(New-DiskRef -Id $storage)
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        $outcome.failed[0].detail | Should -BeExactly 'wrong-type'
        (Get-DiskCall).Count | Should -Be 0
    }

    It 'skips a missing disk as not-found with no DELETE, and a second call after a removal skips as well' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = $script:Run })
        (Invoke-DiskCleanup -Ref @(New-DiskRef)).removed.Count | Should -Be 1
        $again = Invoke-DiskCleanup -Ref @(New-DiskRef)
        $again.skipped.Count | Should -Be 1
        $again.skipped[0].reason | Should -BeExactly 'not-found'
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 1
    }

    It 'skips a disk that a machine holds with a reason that names the member, and deletes nothing' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = $script:Run })
        Add-DiskRead -ManagedBy '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/vm-1'
        $outcome = Invoke-DiskCleanup -Ref @(New-DiskRef)
        $outcome.skipped.Count | Should -Be 1
        $outcome.skipped[0].reason | Should -BeExactly 'managed-by'
        $outcome.removed.Count | Should -Be 0
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 0
    }

    It 'deletes nothing under -WhatIf and lists the proven disk in wouldRemove' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = $script:Run })
        $outcome = Invoke-DiskCleanup -Ref @(New-DiskRef) -WhatIf
        $outcome.removed.Count | Should -Be 0
        $outcome.wouldRemove.Count | Should -Be 1
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 0
        Test-FakeArmResource -Arm $script:Arm -Id $script:DiskId | Should -BeTrue
    }

    It 'reports a refused delete as failed with the closed reason authorization-failed, and the disk stays' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = $script:Run })
        Add-FakeArmFault -Arm $script:Arm -Method DELETE -Pattern ([regex]::Escape($script:DiskId)) -Status 403 -Code 'AuthorizationFailed'
        $outcome = Invoke-DiskCleanup -Ref @(New-DiskRef)
        $outcome.failed.Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'authorization-failed'
        Test-FakeArmResource -Arm $script:Arm -Id $script:DiskId | Should -BeTrue
    }

    It 'reports a read of the disk that is refused as handler-error and sends no DELETE' {
        [void](Add-FakeArmResource -Arm $script:Arm -Id $script:DiskId -Tag @{ drillId = $script:Run })
        Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern ([regex]::Escape($script:DiskId) + '\?api-version=') -Status 403 -Code 'AuthorizationFailed'
        $outcome = Invoke-DiskCleanup -Ref @(New-DiskRef)
        $outcome.failed.Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'handler-error'
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 0
    }

    It 'sends one DELETE for each of two disks of the run and none for the disk that a machine holds' {
        $second = $script:DiskId -replace 'rst-0000', 'rst-0001'
        $third = $script:DiskId -replace 'rst-0000', 'rst-0002'
        foreach ($id in @($script:DiskId, $second, $third)) { [void](Add-FakeArmResource -Arm $script:Arm -Id $id -Tag @{ drillId = $script:Run }) }
        Add-FakeArmReply -Arm $script:Arm -Method GET -Pattern ([regex]::Escape($third) + '\?api-version=') -Body (ConvertTo-Json -InputObject ([ordered]@{ id = $third; managedBy = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-forge-dt-test/providers/Microsoft.Compute/virtualMachines/vm-1' }) -Compress)
        $outcome = Invoke-DiskCleanup -Ref @((New-DiskRef), (New-DiskRef -Id $second), (New-DiskRef -Id $third))
        $outcome.removed.Count | Should -Be 2
        $outcome.skipped.Count | Should -Be 1
        (Get-DiskCall -Method 'DELETE').Count | Should -Be 2
    }
}

Describe 'the handler in a session in which only RestoreProvider is loaded' {

    BeforeAll {
        # A lib that is loaded anywhere is visible to every scope and hides a handler that has no import of its own, and CI runs every file of tests/unit in
        # one process in which other files keep their libs loaded, so the case runs in a child pwsh that has no lib module: it imports RestoreProvider only,
        # puts a function az in front of the native command (the fake ARM answers it) and runs the real executor from another working directory.
        $script:ChildScript = @'
param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$InputPath, [Parameter(Mandatory)][string]$OutputPath)
$ErrorActionPreference = 'Stop'
$result = [ordered]@{ Error = ''; Before = -1; Removed = -1; Failed = -1; RemovedKind = ''; Violations = -1; Deletes = -1; After = -1 }
try {
    $in = Get-Content -LiteralPath $InputPath -Raw | ConvertFrom-Json
    . (Join-Path $RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')
    $arm = New-FakeArm
    [System.AppContext]::SetData('DiskCaseArm', $arm)
    [System.AppContext]::SetData('DiskCaseHandle', (Get-Command -Name Invoke-FakeArmRequest -CommandType Function).ScriptBlock)
    function global:az { & ([System.AppContext]::GetData('DiskCaseHandle')) ([System.AppContext]::GetData('DiskCaseArm')) @($args | ForEach-Object { "$_" }) }
    Import-Module (Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'RestoreProvider.psm1') -ErrorAction Stop
    $module = Get-Module -Name RestoreProvider
    $result.Before = & $module { @(Get-Command -Name Get-AzureBackupApiVersion, Invoke-TwinResourceRest -ErrorAction SilentlyContinue).Count }
    [void](Add-FakeArmResource -Arm $arm -Id $in.Id -Tag @{ drillId = $in.Run })
    $outcome = Invoke-RestoreCleanup -CleanupRefs @($in.Ref) -Context $in.Context
    $result.Removed = @($outcome.removed).Count
    $result.Failed = @($outcome.failed).Count
    $result.RemovedKind = $(if (@($outcome.removed).Count -gt 0) { [string]$outcome.removed[0].kind } else { '' })
    $result.Violations = @($arm.Violations).Count
    $result.Deletes = @($arm.Log | Where-Object { $_.Method -ceq 'DELETE' }).Count
    $result.After = & $module { @(Get-Command -Name Get-AzureBackupApiVersion, Invoke-TwinResourceRest -ErrorAction SilentlyContinue).Count }
}
catch { $result.Error = [string]$_.Exception.Message }
[System.IO.File]::WriteAllText($OutputPath, (ConvertTo-Json -InputObject $result), [System.Text.UTF8Encoding]::new($false))
'@
        $work = Join-Path $TestDrive 'child-session'
        [void](New-Item -ItemType Directory -Path $work -Force)
        $childPath = Join-Path $work 'child.ps1'
        $inputPath = Join-Path $work 'input.json'
        $outputPath = Join-Path $work 'output.json'
        [System.IO.File]::WriteAllText($childPath, $script:ChildScript, [System.Text.UTF8Encoding]::new($false))
        $payload = [ordered]@{ Context = $script:Context; Ref = (New-DiskRef); Id = $script:DiskId; Run = $script:Run }
        [System.IO.File]::WriteAllText($inputPath, (ConvertTo-Json -InputObject $payload -Depth 8), [System.Text.UTF8Encoding]::new($false))
        $exitCode = Get-TestExitCodeState
        Push-Location $work
        try { $script:ChildText = (& (Get-Process -Id $PID).Path -NoProfile -File $childPath -RepoRoot $script:RepoRoot -InputPath $inputPath -OutputPath $outputPath 2>&1 | Out-String) }
        finally { Pop-Location; Restore-TestExitCodeState -State $exitCode }
        $script:ChildResult = $null
        if (Test-Path -LiteralPath $outputPath) { $script:ChildResult = Get-Content -LiteralPath $outputPath -Raw | ConvertFrom-Json }
    }

    It 'ran and wrote a result' {
        $script:ChildResult | Should -Not -BeNullOrEmpty -Because "the child wrote no result: $script:ChildText"
        $script:ChildResult.Error | Should -BeNullOrEmpty
    }

    It 'resolves the commands of AzureBackupRest in the scope of RestoreProvider after the executor ran the handler, and did not before' {
        $script:ChildResult.Error | Should -BeNullOrEmpty
        $script:ChildResult.Before | Should -Be 0
        $script:ChildResult.After | Should -BeGreaterThan 0
    }

    It 'removes the tagged disk with one DELETE and no failure, over the lib that the handler imported itself' {
        $script:ChildResult.Error | Should -BeNullOrEmpty
        $script:ChildResult.Removed | Should -Be 1
        $script:ChildResult.RemovedKind | Should -BeExactly 'disk'
        $script:ChildResult.Failed | Should -Be 0
        $script:ChildResult.Deletes | Should -Be 1
        $script:ChildResult.Violations | Should -Be 0
    }
}
