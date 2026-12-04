#Requires -Version 7.4
#Requires -Modules Pester

# what the four restore providers share where they wire the selection of a recovery point, the eligibility and the target. The providers keep
# four copies of the choice, the list, the facts and the refusal map on purpose (no shared library), so this file reads the four scripts side by side and pins the knowledge that
# the copies must hold alike: the three functions that every provider calls, the pager, the words of the reasons, the manifest that is read and never written, and the facts that are
# never given. It reads the text and the syntax tree of the scripts and runs none of them. The descriptors and the roles are checked in ProviderCoherence.Descriptors.Tests.ps1.

param()

BeforeDiscovery {
    $script:ProviderCase = @(
        @{ Provider = 'vm'; File = 'azure-backup-vm.ps1'; Prefix = 'Vm' }
        @{ Provider = 'disk'; File = 'azure-backup-disk.ps1'; Prefix = 'Disk' }
        @{ Provider = 'files'; File = 'azure-backup-files.ps1'; Prefix = 'Files' }
        @{ Provider = 'blob'; File = 'azure-backup-blob.ps1'; Prefix = 'Blob' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:Folder = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore'

    function Get-ProviderAst {
        param([Parameter(Mandatory)][string]$File)
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:Folder $File), [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        $ast
    }

    function Get-CommandName {
        param([Parameter(Mandatory)]$Ast)
        @($Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
    }

    function Get-StringValue {
        param([Parameter(Mandatory)]$Ast)
        @($Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
    }
}

Describe 'the providers wire the selection, the eligibility and the target alike' {

    It 'imports AzureBackupRecoveryPoint.psm1 plainly, by a path from the folder of the libraries, in <Provider>' -ForEach $script:ProviderCase {
        $ast = Get-ProviderAst -File $File
        $import = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Import-Module' -and $node.Extent.Text -match 'AzureBackupRecoveryPoint\.psm1' }, $true))
        $import.Count | Should -Be 1
        $import[0].Extent.Text | Should -Match 'Join-Path \$libDir'
        $import[0].Extent.Text | Should -Not -Match '-Force|-Global'
    }

    It 'calls the target, the selection and the eligibility, each from one place, in <Provider>' -ForEach $script:ProviderCase {
        $name = Get-CommandName -Ast (Get-ProviderAst -File $File)
        @($name | Where-Object { $_ -ceq 'Select-AzureBackupRecoveryPoint' }).Count | Should -Be 1
        @($name | Where-Object { $_ -ceq 'Test-AzureBackupRestoreEligibility' }).Count | Should -Be 1
        @($name | Where-Object { $_ -ceq 'Get-AzureBackupRestoreTarget' }).Count | Should -BeGreaterOrEqual 1
    }

    It 'lists the points from the one function Get-<Prefix>PointList, through the shared pager of the Backup door, and normalizes them, in <Provider>' -ForEach $script:ProviderCase {
        $ast = Get-ProviderAst -File $File
        $list = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq "Get-$($Prefix)PointList" }, $true))
        $list.Count | Should -Be 1
        $name = Get-CommandName -Ast $list[0]
        @($name | Where-Object { $_ -ceq 'Get-RestPagedItem' }).Count | Should -Be 1
        @($name | Where-Object { $_ -ceq 'ConvertTo-RestoreRecoveryPoint' }).Count | Should -Be 1
        $list[0].Extent.Text | Should -Match "-Door 'Backup'"
        $list[0].Extent.Text | Should -Match "AzureBackupListIncomplete"
        # no provider keeps a pager of its own for the points
        @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Get-RestPagedItem' }, $true)).Count | Should -BeGreaterOrEqual 1
    }

    It 'passes the clock of its own call as Now and no clock as At, in <Provider>' -ForEach $script:ProviderCase {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:Folder $File))
        $text | Should -Match 'Now = \[datetime\]::UtcNow'
        $text | Should -Not -Match 'Now = \$null'
    }

    It 'reads the portable preference only as Manifest.spec.restore.recoveryPoint and never writes through it, in <Provider>' -ForEach $script:ProviderCase {
        $ast = Get-ProviderAst -File $File
        $string = Get-StringValue -Ast $ast
        foreach ($word in 'Manifest', 'spec', 'restore', 'recoveryPoint') { $string | Should -Contain $word }
        # no assignment to a member of the manifest (the text of an assignment whose left side names the Manifest)
        @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -isnot [System.Management.Automation.Language.VariableExpressionAst] -and $node.Left.Extent.Text -match 'Manifest' }, $true)).Count | Should -Be 0
    }

    It 'words the two reasons of a choice that is not valid the same, in <Provider>' -ForEach $script:ProviderCase {
        $string = Get-StringValue -Ast (Get-ProviderAst -File $File)
        $string | Should -Contain 'recovery-point-preference-invalid'
        $string | Should -Contain 'recovery-point-at-invalid'
    }

    It 'maps the refusals of the eligibility to the checks by the prefix of the id of the finding, with the same words, in <Provider>' -ForEach $script:ProviderCase {
        $string = Get-StringValue -Ast (Get-ProviderAst -File $File)
        $string | Should -Contain 'retention-'
        $string | Should -Contain 'region-'
        $string | Should -Contain 'csr-constraint'
        $string | Should -Contain 'subnet-unresolved'
    }

    It 'never gives the facts that nobody can read (the paired region, an Ultra Disk, identity-based restore), so that a cross-region request fails closed, in <Provider>' -ForEach $script:ProviderCase {
        $string = Get-StringValue -Ast (Get-ProviderAst -File $File)
        foreach ($word in 'pairedRegion', 'hasUltraDisk', 'identityBasedRestore') { $string | Should -Not -Contain $word }
    }

    It 'reads the tenants only for a target in another subscription, in <Provider>' -ForEach $script:ProviderCase {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:Folder $File))
        $text | Should -Match 'isolated -ne \$true'
        $text | Should -Match 'sourceTenantId'
        $text | Should -Match 'targetTenantId'
    }
}

Describe 'the providers that restore into the vault region say so, and the providers that make no network ignore its target' {

    It 'asks the eligibility about the region of the vault, in Files and Blob, which make the target account there' {
        foreach ($file in 'azure-backup-files.ps1', 'azure-backup-blob.ps1') {
            [System.IO.File]::ReadAllText((Join-Path $script:Folder $file)) | Should -Match '\.region = '
        }
    }

    It 'takes the missing network of the target for no refusal, in Disk, Files and Blob, which make none' {
        foreach ($file in 'azure-backup-disk.ps1', 'azure-backup-files.ps1', 'azure-backup-blob.ps1') {
            [System.IO.File]::ReadAllText((Join-Path $script:Folder $file)) | Should -Match "-cne 'target-vnet'"
        }
    }

    It 'asks the vault tier for a vaulted Blob backup whatever the preference, and the target of the other three for the preference of the choice' {
        [System.IO.File]::ReadAllText((Join-Path $script:Folder 'azure-backup-blob.ps1')) | Should -Match "tierPreference = 'vault-only'"
        foreach ($file in 'azure-backup-vm.ps1', 'azure-backup-disk.ps1', 'azure-backup-files.ps1') {
            [System.IO.File]::ReadAllText((Join-Path $script:Folder $file)) | Should -Match "'vault-only' } else \{ 'snapshot-first' \}"
        }
    }
}
