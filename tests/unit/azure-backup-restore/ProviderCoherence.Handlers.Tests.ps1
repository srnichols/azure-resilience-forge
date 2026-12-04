#Requires -Version 7.4
#Requires -Modules Pester

# The part of ProviderCoherence that is about the cleanup handlers (a part file of ProviderCoherence.Tests.ps1). The tests of the handlers guard each
# handler alone (functions only, one removal through Invoke-CleanupDelete, no removal verb, no Remove-Az command). This file guards what no single handler can: every kind of cleanup ref that
# one of the four providers records, or that the role helper records for a provider, has a handler file in the folder of the executor that the REAL rule of the stage-module framework accepts (functions only,
# both functions of the kind with the parameters Ref and Context, under the names that the stage-module framework derives from the kind), and every handler that this group wrote is reachable, because a provider
# records its kind. The scan reads syntax trees and has a proof on made-up text; nothing is run and nothing reaches Azure.

param()

BeforeDiscovery {
    $script:ProviderFile = @(
        @{ File = 'azure-backup-vm.ps1' }
        @{ File = 'azure-backup-disk.ps1' }
        @{ File = 'azure-backup-files.ps1' }
        @{ File = 'azure-backup-blob.ps1' }
    )
    # The four handlers that this group wrote, and the provider that records each kind.
    $script:GroupHandler = @(
        @{ Kind = 'vm'; File = 'azure-backup-vm.ps1' }
        @{ Kind = 'network-interface'; File = 'azure-backup-vm.ps1' }
        @{ Kind = 'restored-disk-set'; File = 'azure-backup-vm.ps1' }
        @{ Kind = 'disk'; File = 'azure-backup-disk.ps1' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore'
    $script:CleanupDir = Join-Path $script:ProviderDir 'cleanup'
    # What this file may remove at the end: only what it loaded itself. CI runs every file of tests/unit in one process.
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -ErrorAction Stop

    function Get-AstOfText {
        param([Parameter(Mandatory)][string]$Text)
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
        if ($errors.Count -gt 0) { throw 'The text does not parse.' }
        $ast
    }

    function Get-AstOfFile {
        param([Parameter(Mandatory)][string]$Path)
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
        if ($errors.Count -gt 0) { throw "The script '$Path' does not parse." }
        $ast
    }

    # The kinds that a script records: every call of Add-RestoreCleanupRef, or of Use-VmRef (the VM provider's own wrapper of it), that carries a -Kind. A constant comes back as its text and any
    # other expression as $null, so that a kind which is not a constant is seen and not silently skipped.
    function Get-RefKindCall {
        param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Ast)
        $command = @('Add-RestoreCleanupRef', 'Use-VmRef')
        foreach ($call in @($Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
            if ($command -cnotcontains $call.GetCommandName()) { continue }
            $element = @($call.CommandElements)
            for ($index = 0; $index -lt $element.Count; $index++) {
                if ($element[$index] -isnot [System.Management.Automation.Language.CommandParameterAst] -or $element[$index].ParameterName -cne 'Kind') { continue }
                $value = $null
                if ($null -ne $element[$index].Argument) { $value = $element[$index].Argument }
                elseif ($index + 1 -lt $element.Count) { $value = $element[$index + 1] }
                $parent = $call.Parent
                while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $parent = $parent.Parent }
                [pscustomobject]@{ Command = $call.GetCommandName(); Function = $(if ($null -ne $parent) { $parent.Name } else { '' }); Kind = $(if ($value -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $value.Value } else { $null }) }
            }
        }
    }

    # The text that the role helper uses as the kind of its assignment: the one constant of the module that names it.
    function Get-RoleAssignmentKind {
        $ast = Get-AstOfFile -Path (Join-Path $script:LibDir 'RestoreRole.psm1')
        $assignment = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$script:RoleAssignmentKind' }, $true))
        if ($assignment.Count -ne 1) { throw "RestoreRole.psm1 assigns the kind of its role assignment $($assignment.Count) times." }
        ($assignment[0].Right.Find({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true)).Value
    }

    # The kinds that the providers can record, with the provider that records each: the constants of the calls of the four scripts, and the kind of the role helper for a provider that calls it.
    function Get-EmittedKind {
        $found = [System.Collections.Generic.List[object]]::new()
        foreach ($file in @('azure-backup-vm.ps1', 'azure-backup-disk.ps1', 'azure-backup-files.ps1', 'azure-backup-blob.ps1')) {
            $ast = Get-AstOfFile -Path (Join-Path $script:ProviderDir $file)
            foreach ($call in @(Get-RefKindCall -Ast $ast)) { $found.Add([pscustomobject]@{ File = $file; Kind = $call.Kind }) }
            if (@($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-WithRestoreRole' }, $true)).Count -gt 0) {
                $found.Add([pscustomobject]@{ File = $file; Kind = (Get-RoleAssignmentKind) })
            }
        }
        @($found)
    }

    # Whether the handler file of a kind is one that the executor of the stage-module framework loads: the REAL rule and the REAL derivation of the names, called in the scope of the module that owns them.
    function Test-HandlerFileAccepted {
        param([Parameter(Mandatory)][string]$Kind)
        $path = Join-Path $script:CleanupDir "$Kind.ps1"
        if (-not [System.IO.File]::Exists($path)) { return $false }
        & (Get-Module RestoreProvider) {
            param($Path, $Kind)
            $pascal = ConvertTo-RestorePascalName -Kind $Kind
            Test-RestoreCleanupHandlerFile -Path $Path -RemoveName "Remove-${pascal}Resource" -TestName "Test-${pascal}Provenance"
        } $path $Kind
    }
}

AfterAll {
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'every kind of cleanup ref that a provider can record has a handler that the executor accepts' {

    It 'finds the kinds that a script records, its own wrapper included, and sees a kind that is not a constant (the proof of the scan on made-up text)' {
        $ast = Get-AstOfText -Text @'
function Use-Wrapper { param($Kind, $Id) Add-RestoreCleanupRef -Context $c -Kind $Kind -ResourceId $Id }
Add-RestoreCleanupRef -Context $c -Kind 'storage-account' -ResourceId $a
Add-RestoreCleanupRef -Context $c -Kind:'disk' -ResourceId $b
[void](Use-VmRef -Kind 'network-interface' -ResourceId $d)
Add-RestoreCleanupRef -Context $c -ResourceId $e
Get-Something -Kind 'not-a-ref'
'@
        $call = @(Get-RefKindCall -Ast $ast)
        $call.Count | Should -Be 4
        @($call | ForEach-Object { $_.Kind } | Where-Object { $null -ne $_ } | Sort-Object) | Should -Be @('disk', 'network-interface', 'storage-account')
        @($call | Where-Object { $null -eq $_.Kind }).Count | Should -Be 1 -Because 'the wrapper passes its parameter and the scan says that it is not a constant'
        @($call | Where-Object { $null -eq $_.Kind })[0].Function | Should -BeExactly 'Use-Wrapper'
    }

    It 'records only constant kinds in <File>, except where the VM provider passes the kind of its wrapper Use-VmRef on to Add-RestoreCleanupRef' -ForEach $script:ProviderFile {
        $ast = Get-AstOfFile -Path (Join-Path $script:ProviderDir $File)
        $variable = @(Get-RefKindCall -Ast $ast | Where-Object { $null -eq $_.Kind })
        if ($File -ceq 'azure-backup-vm.ps1') {
            $variable.Count | Should -BeGreaterThan 0
            @($variable | Where-Object { $_.Function -cne 'Use-VmRef' }).Count | Should -Be 0 -Because 'a kind that is not a constant is passed only by the wrapper, whose callers all give a constant'
        }
        else { $variable.Count | Should -Be 0 }
    }

    It 'gives every kind that the four providers record a handler file that the real rule of the stage-module framework accepts' {
        $kind = @(Get-EmittedKind | ForEach-Object { $_.Kind } | Where-Object { $null -ne $_ } | Sort-Object -Unique)
        $kind.Count | Should -BeGreaterThan 4
        foreach ($one in $kind) { (Test-HandlerFileAccepted -Kind $one) | Should -BeTrue -Because "no handler that the executor accepts for the kind $one" }
    }

    It 'sees the kinds that the group wrote handlers for, and the two of the stage-module framework that its providers use: <Kind>' -ForEach @(
        @{ Kind = 'vm' }, @{ Kind = 'network-interface' }, @{ Kind = 'restored-disk-set' }, @{ Kind = 'disk' }, @{ Kind = 'storage-account' }, @{ Kind = 'role-assignment' }
    ) {
        @(Get-EmittedKind | ForEach-Object { $_.Kind }) | Should -Contain $Kind
    }

    It 'has the handler of the kind <Kind> reachable from a provider: <File> records it' -ForEach $script:GroupHandler {
        @(Get-EmittedKind | Where-Object { $_.File -ceq $File } | ForEach-Object { $_.Kind }) | Should -Contain $Kind
        (Test-HandlerFileAccepted -Kind $Kind) | Should -BeTrue
    }

    It 'refuses a handler file that the executor would not load: a missing file, a statement outside a function, a function without the parameter Context, a kind with no second function (the proof on made-up files)' {
        $folder = Join-Path $TestDrive 'handlers'
        [void](New-Item -ItemType Directory -Path $folder -Force)
        $case = [ordered]@{
            'foo'    = "function Remove-FooResource { param(`$Ref, `$Context) }`nfunction Test-FooProvenance { param(`$Ref, `$Context) }`n"
            'stmt'   = "function Remove-StmtResource { param(`$Ref, `$Context) }`nfunction Test-StmtProvenance { param(`$Ref, `$Context) }`n`$x = 1`n"
            'noctx'  = "function Remove-NoctxResource { param(`$Ref) }`nfunction Test-NoctxProvenance { param(`$Ref, `$Context) }`n"
            'single' = "function Remove-SingleResource { param(`$Ref, `$Context) }`n"
        }
        $verdict = @{}
        foreach ($name in $case.Keys) {
            $path = Join-Path $folder "$name.ps1"
            [System.IO.File]::WriteAllText($path, [string]$case[$name])
            $verdict[$name] = & (Get-Module RestoreProvider) {
                param($Path, $Kind)
                $pascal = ConvertTo-RestorePascalName -Kind $Kind
                Test-RestoreCleanupHandlerFile -Path $Path -RemoveName "Remove-${pascal}Resource" -TestName "Test-${pascal}Provenance"
            } $path $name
        }
        $verdict['foo'] | Should -BeTrue
        $verdict['stmt'] | Should -BeFalse
        $verdict['noctx'] | Should -BeFalse
        $verdict['single'] | Should -BeFalse
    }
}
