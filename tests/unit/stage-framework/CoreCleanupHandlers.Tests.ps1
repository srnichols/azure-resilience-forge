#Requires -Version 7.4
#Requires -Modules Pester

# the four core cleanup handlers that several groups share (role-assignment, storage-account, private-endpoint,
# private-dns-zone), run through the real Invoke-RestoreCleanup from an unrelated working directory over the fake ARM of
# tests/stage-framework/provider-suite/FakeArm.ps1 and Pester's Mock of the native az in the scope of ScanEngine.Common.
#
# The first Describes of this file are the first cases of the import-order rule of these tests. A lib module that a test has imported is visible to every scope and hides a handler
# that has no import of its own, so these Describes run in a child pwsh that has no lib module (CI runs every file of tests/unit in one process, in
# which other files keep their libs loaded and removing one would orphan the modules that hold it): RestoreProvider is imported there, the executor
# runs a handler under the offline guard, and the child shows that a command of the lib of the handler resolves in the scope of RestoreProvider after
# the call and did not before. The executor and the functions of RestoreProvider import a lib only for their own use and only
# into the scope of one function, so nothing they do makes a missing import of a handler invisible. A stand-in lib proves the same rule for the folder
# of the handler ($PSScriptRoot of a function of a dot-sourced file) without az.
#
# Every id, tag and message is ASCII. Nothing here reaches Azure.

BeforeDiscovery {
    $zeroWidth = [string][char]0x200B
    $softHyphen = [string][char]0x00AD
    $script:OwnImportCases = @(
        @{ Kind = 'role-assignment'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Authorization/roleAssignments/aaaaaaaa-0000-0000-0000-000000000001' }
        @{ Kind = 'private-dns-zone'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net' }
    )
    $script:HandlerFileCases = @(
        @{ Kind = 'role-assignment'; Pascal = 'RoleAssignment'; ApiVersion = '2022-04-01' }
        @{ Kind = 'storage-account'; Pascal = 'StorageAccount'; ApiVersion = '2026-09-01' }
        @{ Kind = 'private-endpoint'; Pascal = 'PrivateEndpoint'; ApiVersion = '2026-01-01' }
        @{ Kind = 'private-dns-zone'; Pascal = 'PrivateDnsZone'; ApiVersion = '2018-09-01' }
    )
    $script:TaggedKindCases = @(
        @{ Kind = 'storage-account'; Type = 'Microsoft.Storage/storageAccounts'; Name = 'sttwin1'; ApiVersion = '2026-09-01' }
        @{ Kind = 'private-endpoint'; Type = 'Microsoft.Network/privateEndpoints'; Name = 'pe-twin-1'; ApiVersion = '2026-01-01' }
        @{ Kind = 'private-dns-zone'; Type = 'Microsoft.Network/privateDnsZones'; Name = 'privatelink.blob.core.windows.net'; ApiVersion = '2018-09-01' }
    )
    $script:DescriptionVariantCases = @(
        @{ Name = 'no description'; Description = '' }
        @{ Name = 'a description of another run'; Description = 'drillId=dr-20261022-ffffffff' }
        @{ Name = 'the run id in upper case'; Description = 'drillId=DR-20261022-0A1B2C3D' }
        @{ Name = 'the name in upper case'; Description = 'DRILLID=dr-20261022-0a1b2c3d' }
        @{ Name = 'a trailing space'; Description = 'drillId=dr-20261022-0a1b2c3d ' }
        @{ Name = 'a trailing line feed'; Description = "drillId=dr-20261022-0a1b2c3d`n" }
        @{ Name = 'a leading space'; Description = ' drillId=dr-20261022-0a1b2c3d' }
        @{ Name = 'text after the run id'; Description = 'drillId=dr-20261022-0a1b2c3d; owner=someone' }
        @{ Name = 'text before the run id'; Description = 'created for drillId=dr-20261022-0a1b2c3d' }
        @{ Name = 'a zero-width space (U+200B)'; Description = ('drillId=dr-20261022-0a1b2c3d' + $zeroWidth) }
        @{ Name = 'a soft hyphen (U+00AD)'; Description = ('drillId=dr-20261022-0a1b' + $softHyphen + '2c3d') }
        @{ Name = 'a spaced equals sign'; Description = 'drillId = dr-20261022-0a1b2c3d' }
        @{ Name = 'only the run id'; Description = 'dr-20261022-0a1b2c3d' }
        @{ Name = 'a list that holds the right description'; Description = @('drillId=dr-20261022-0a1b2c3d') }
        @{ Name = 'an empty list'; Description = @() }
        @{ Name = 'a list of two descriptions that are both right'; Description = @('drillId=dr-20261022-0a1b2c3d', 'drillId=dr-20261022-0a1b2c3d') }
        @{ Name = 'a list that holds a list that holds the right description'; Description = @(, @('drillId=dr-20261022-0a1b2c3d')) }
        @{ Name = 'a number'; Description = 12345 }
        @{ Name = 'the boolean true'; Description = $true }
    )
    $script:BadRunIdCases = @(
        @{ Name = 'an empty run id'; RunId = '' }
        @{ Name = 'an upper-case run id'; RunId = 'DR-20261022-0A1B2C3D' }
        @{ Name = 'a run id with a line feed'; RunId = "dr-20261022-0a1b2c3d`n" }
        @{ Name = 'a run id with a space'; RunId = 'dr 20261022' }
        @{ Name = 'a run id of 41 characters'; RunId = ('a' * 41) }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderModule = Join-Path $script:LibDir 'RestoreProvider.psm1'
    $script:ScanModule = Join-Path $script:LibDir 'ScanEngine.Common.psm1'
    $script:CoreRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup'
    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:Run = 'dr-20261022-0a1b2c3d'
    $script:OtherRun = 'dr-20261022-ffffffff'

    # CI runs every file of tests/unit in one Pester process: a lib module that another file loaded stays loaded, and this file removes only what it loaded itself.
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')
    $script:LibStateBefore = Get-FakeArmLibState

    function New-TestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        [pscustomobject]@{
            Stage          = 'cleanup'
            RunId          = $script:Run
            SubscriptionId = $script:Sub
            Region         = 'westus'
            SourceCellRg   = 'rg-bcdr-cell-k1'
            TwinRg         = 'rg-twin'
            Twin           = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = 'rg-twin'; Region = 'westus'; VnetId = $null }
            Restore        = [pscustomobject]@{ Provider = $null; RecoveryPoint = $null; Timings = [pscustomobject]@{}; RestoredRefs = @(); CleanupRefs = @() }
            Manifest       = $null
            DeadlineUtc    = $null
        }
    }

    function New-Ref {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Id, [string]$RunId = $script:Run)
        [pscustomobject][ordered]@{ kind = $Kind; resourceId = $Id; createdByRunId = $RunId }
    }

    function Get-ResourceId {
        param([Parameter(Mandatory)][string]$Type, [Parameter(Mandatory)][string]$Name, [string]$Group = 'rg-twin', [string]$Sub = $script:Sub)
        "/subscriptions/$Sub/resourceGroups/$Group/providers/$Type/$Name"
    }

    # The first cases of the import-order rule need a session in which no lib module is loaded at all (a loaded lib is visible to every scope and hides a handler that has
    # no import of its own). CI runs every file of tests/unit in one process in which other files keep their libs loaded, and removing a lib that another
    # module holds orphans that module, so these cases run in a child pwsh. The child gets the context and the two refs as JSON and writes its counts as JSON.
    $script:FirstCaseChildScript = @'
param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$InputPath, [Parameter(Mandatory)][string]$OutputPath)
$ErrorActionPreference = 'Stop'
$result = [ordered]@{ Error = ''; NoHandlerBefore = -1; NoHandlerFailed = -1; NoHandlerReason = ''; NoHandlerAfter = -1; HandlerBefore = -1; Removed = -1; Failed = -1; RemovedKind = ''; Violations = -1; HandlerAfter = -1 }
try {
    $in = Get-Content -LiteralPath $InputPath -Raw | ConvertFrom-Json
    . (Join-Path $RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')
    $arm = New-FakeArm
    [System.AppContext]::SetData('FirstCaseArm', $arm)
    [System.AppContext]::SetData('FirstCaseHandle', (Get-Command -Name Invoke-FakeArmRequest -CommandType Function).ScriptBlock)
    function global:az { & ([System.AppContext]::GetData('FirstCaseHandle')) ([System.AppContext]::GetData('FirstCaseArm')) @($args | ForEach-Object { "$_" }) }
    Import-Module (Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'RestoreProvider.psm1') -ErrorAction Stop
    $module = Get-Module -Name RestoreProvider
    $result.NoHandlerBefore = & $module { @(Get-Command -Name Invoke-ScanAzRest, Get-ScanCleanupContext, Assert-NotSourceCellRg, ConvertTo-ScanRedactedMessage -ErrorAction SilentlyContinue).Count }
    $outcome = Invoke-RestoreCleanup -CleanupRefs @($in.NoHandlerRef) -Context $in.Context
    $result.NoHandlerFailed = @($outcome.failed).Count
    $result.NoHandlerReason = $(if (@($outcome.failed).Count -gt 0) { [string]$outcome.failed[0].reason } else { '' })
    $result.NoHandlerAfter = & $module { @(Get-Command -Name Invoke-ScanAzRest, Get-ScanCleanupContext, Assert-NotSourceCellRg, ConvertTo-ScanRedactedMessage -ErrorAction SilentlyContinue).Count }
    $result.HandlerBefore = & $module { @(Get-Command -Name Invoke-ScanAzRest -ErrorAction SilentlyContinue).Count }
    $null = Add-FakeArmResource -Arm $arm -Id $in.Id -Tag @{ drillId = $in.Run } -Property @{ description = "drillId=$($in.Run)" }
    $outcome = Invoke-RestoreCleanup -CleanupRefs @($in.HandlerRef) -Context $in.Context
    $result.Removed = @($outcome.removed).Count
    $result.Failed = @($outcome.failed).Count
    $result.RemovedKind = $(if (@($outcome.removed).Count -gt 0) { [string]$outcome.removed[0].kind } else { '' })
    $result.Violations = @($arm.Violations).Count
    $result.HandlerAfter = & $module { @(Get-Command -Name Invoke-ScanAzRest -ErrorAction SilentlyContinue).Count }
}
catch { $result.Error = [string]$_.Exception.Message }
[System.IO.File]::WriteAllText($OutputPath, (ConvertTo-Json -InputObject $result), [System.Text.UTF8Encoding]::new($false))
'@

    function Invoke-FirstCaseChild {
        param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Id)
        $work = Join-Path $TestDrive ('first-case-' + $Kind)
        $null = New-Item -ItemType Directory -Path $work -Force
        $childPath = Join-Path $work 'child.ps1'
        $inputPath = Join-Path $work 'input.json'
        $outputPath = Join-Path $work 'output.json'
        [System.IO.File]::WriteAllText($childPath, $script:FirstCaseChildScript, [System.Text.UTF8Encoding]::new($false))
        $payload = [ordered]@{ Context = (New-TestContext); NoHandlerRef = (New-Ref -Kind 'no-such-kind' -Id $Id); HandlerRef = (New-Ref -Kind $Kind -Id $Id); Id = $Id; Run = $script:Run }
        [System.IO.File]::WriteAllText($inputPath, (ConvertTo-Json -InputObject $payload -Depth 6), [System.Text.UTF8Encoding]::new($false))
        $exitCode = Get-FakeArmExitCode
        Push-Location $work
        try { $text = (& (Get-Process -Id $PID).Path -NoProfile -File $childPath -RepoRoot $script:RepoRoot -InputPath $inputPath -OutputPath $outputPath 2>&1 | Out-String) }
        finally { Pop-Location; Restore-FakeArmExitCode -State $exitCode }
        if (-not (Test-Path -LiteralPath $outputPath)) { return [pscustomobject]@{ Error = "the child wrote no result: $text" } }
        Get-Content -LiteralPath $outputPath -Raw | ConvertFrom-Json
    }
}

AfterAll {
    Remove-FakeArmOwnModule -State $script:LibStateBefore
}

Describe 'the handler <Kind> imports the lib it needs by itself (the first case of the import-order rule)' -ForEach $script:OwnImportCases {

    BeforeAll {
        $script:FirstCase = Invoke-FirstCaseChild -Kind $Kind -Id $Id
    }

    It 'leaves no command of a lib in the scope of RestoreProvider after an executor call that reaches no handler' {
        $script:FirstCase.Error | Should -BeNullOrEmpty
        $script:FirstCase.NoHandlerBefore | Should -Be 0
        $script:FirstCase.NoHandlerFailed | Should -Be 1
        $script:FirstCase.NoHandlerReason | Should -BeExactly 'no-handler'
        $script:FirstCase.NoHandlerAfter | Should -Be 0
    }

    It 'resolves a command of the lib of the handler in the scope of RestoreProvider after the call, and did not before' {
        $script:FirstCase.Error | Should -BeNullOrEmpty
        $script:FirstCase.HandlerBefore | Should -Be 0
        $script:FirstCase.Failed | Should -Be 0
        $script:FirstCase.Removed | Should -Be 1
        $script:FirstCase.RemovedKind | Should -BeExactly $Kind
        $script:FirstCase.Violations | Should -Be 0
        $script:FirstCase.HandlerAfter | Should -Be 1
    }
}

Describe 'a handler imports a module from the folder of its own file' {

    BeforeAll {
        Remove-FakeArmOwnModule -State $script:LibStateBefore
        Import-Module $script:ProviderModule -Force -ErrorAction Stop
        $script:Stand = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Stand 'lib'), (Join-Path $script:Stand 'handlers') -Force
        [System.IO.File]::WriteAllText((Join-Path $script:Stand 'lib' 'StandIn.psm1'), "function Get-StandInProbe { 'probe-ok' }`nExport-ModuleMember -Function Get-StandInProbe`n", [System.Text.UTF8Encoding]::new($false))
        $handler = @'
function Test-ProbeProvenance {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Ref, [Parameter(Mandatory)][pscustomobject]$Context)
    Import-Module -Name (Join-Path $PSScriptRoot '..' 'lib' 'StandIn.psm1') -ErrorAction Stop
    [pscustomobject]@{ exists = $false; proven = $false; reason = (Get-StandInProbe) }
}
function Remove-ProbeResource {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Ref, [Parameter(Mandatory)][pscustomobject]$Context)
    [pscustomobject]@{ state = 'removed'; reason = 'removed' }
}
'@
        [System.IO.File]::WriteAllText((Join-Path $script:Stand 'handlers' 'probe.ps1'), $handler, [System.Text.UTF8Encoding]::new($false))
    }

    AfterAll {
        Remove-Module StandIn -Force -ErrorAction SilentlyContinue
        Remove-FakeArmOwnModule -State $script:LibStateBefore
    }

    It 'finds the module through the folder of the handler file, imports it into the scope of RestoreProvider, and the executor did not' {
        InModuleScope RestoreProvider { @(Get-Command -Name Get-StandInProbe -ErrorAction SilentlyContinue).Count } | Should -Be 0
        $id = Get-ResourceId -Type 'Microsoft.Storage/storageAccounts' -Name 'x'
        Push-Location $TestDrive
        try { $outcome = Invoke-RestoreCleanup -CleanupRefs @((New-Ref -Kind 'probe' -Id $id)) -Context (New-TestContext) -HandlerRoot (Join-Path $script:Stand 'handlers') }
        finally { Pop-Location }
        $outcome.skipped.Count | Should -Be 1
        $outcome.skipped[0].reason | Should -BeExactly 'probe-ok'
        InModuleScope RestoreProvider { @(Get-Command -Name Get-StandInProbe -ErrorAction SilentlyContinue).Count } | Should -Be 1
    }
}

Describe 'the core handler files' {

    It 'define Remove-<Pascal>Resource and Test-<Pascal>Provenance with the parameters Ref and Context, and only functions, for <Kind>' -ForEach $script:HandlerFileCases {
        $path = Join-Path $script:CoreRoot "$Kind.ps1"
        Test-Path -LiteralPath $path | Should -BeTrue
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
        @($errors).Count | Should -Be 0
        $ast.ParamBlock | Should -BeNullOrEmpty
        $ast.BeginBlock | Should -BeNullOrEmpty
        $ast.ProcessBlock | Should -BeNullOrEmpty
        @($ast.UsingStatements).Count | Should -Be 0
        $statements = @($ast.EndBlock.Statements)
        $statements.Count | Should -BeGreaterThan 1
        foreach ($statement in $statements) { $statement | Should -BeOfType [System.Management.Automation.Language.FunctionDefinitionAst] }
        $names = @($statements | ForEach-Object { $_.Name })
        $names | Should -Contain "Remove-${Pascal}Resource"
        $names | Should -Contain "Test-${Pascal}Provenance"
        foreach ($name in @("Remove-${Pascal}Resource", "Test-${Pascal}Provenance")) {
            $function = $statements | Where-Object { $_.Name -ceq $name }
            $parameterNames = @($function.Body.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
            $parameterNames | Should -Be @('Ref', 'Context')
            foreach ($parameter in $function.Body.ParamBlock.Parameters) {
                $parameter.StaticType.FullName | Should -BeExactly 'System.Management.Automation.PSObject'
                $parameter.Attributes.Where({ $_.TypeName.Name -eq 'Parameter' }).NamedArguments.ArgumentName | Should -Contain 'Mandatory'
            }
        }
    }

    It 'name the api-version once, as a named constant, and import a lib only inside a function by a path from PSScriptRoot, without -Force and without -Global, for <Kind>' -ForEach $script:HandlerFileCases {
        $text = Get-Content -LiteralPath (Join-Path $script:CoreRoot "$Kind.ps1") -Raw
        [regex]::Matches($text, [regex]::Escape($ApiVersion)).Count | Should -Be 1
        $text | Should -Match "function Get-${Pascal}ApiVersion"
        foreach ($match in [regex]::Matches($text, 'Import-Module[^\r\n]*')) {
            $match.Value | Should -Match '-Name \(Join-Path \$PSScriptRoot '
            $match.Value | Should -Not -Match '-Force'
            $match.Value | Should -Not -Match '-Global'
            $match.Value | Should -Match '-ErrorAction Stop'
        }
        $text | Should -Not -Match '[^\x00-\x7F]'
    }

    It 'are the four kinds that the framework owns, and the only other files in the folder are the handlers that the other groups of the program own' {
        $script:CoreHandler = @('private-dns-zone.ps1', 'private-endpoint.ps1', 'role-assignment.ps1', 'storage-account.ps1')
        # One list for every group that adds a handler (the list is made once, so that no group has to edit this test of the stage-module framework):
        # The azure-backup-restore group vm, network-interface, restored-disk-set, disk; the data-service-restore group sql-server, sql-database, sql-vm-database, postgres-server, mysql-server, cosmos-account, aks-cluster;
        # The replication-restore group asr-test-failover, asr-test-migration; the hybrid-connect group connect-staging-container; the oss-data-protection group aks-cluster-object, aks-namespace, blob-container; the twin-fidelity group twin-stack.
        $script:OtherGroupHandler = @(
            'aks-cluster-object.ps1', 'aks-cluster.ps1', 'aks-namespace.ps1', 'asr-test-failover.ps1', 'asr-test-migration.ps1', 'blob-container.ps1',
            'connect-staging-container.ps1', 'cosmos-account.ps1', 'disk.ps1', 'mysql-server.ps1', 'network-interface.ps1', 'postgres-server.ps1',
            'restored-disk-set.ps1', 'sql-database.ps1', 'sql-server.ps1', 'sql-vm-database.ps1', 'twin-stack.ps1', 'vm.ps1'
        )
        $files = @(Get-ChildItem -LiteralPath $script:CoreRoot -File | ForEach-Object { $_.Name } | Sort-Object)
        foreach ($name in $script:CoreHandler) { $files | Should -Contain $name -Because "the core handler $name is missing" }
        $stray = @($files | Where-Object { $_ -cnotin $script:CoreHandler -and $_ -cnotin $script:OtherGroupHandler })
        $stray | Should -BeNullOrEmpty -Because "these files are neither a core handler nor a handler that another group owns: $($stray -join ', ')"
    }
}

Describe 'the core handlers through the real executor' {

    BeforeAll {
        # The import order: RestoreProvider (-Force is allowed here), then the lib without -Force, then the mock of az in BeforeEach, then the first call.
        # What the block changes in the global scope (the function az and the exit code that the fake sets) is taken here and given back in its AfterAll.
        $script:AzFunctionBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
        function global:az { throw 'az was called by a test that must never call it' }
        Import-Module $script:ProviderModule -Force -ErrorAction Stop
        Import-Module $script:ScanModule -ErrorAction Stop
        & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } }
        . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')
        $script:ExitCodeBefore = Get-FakeArmExitCode
        . (Join-Path $script:CoreRoot 'role-assignment.ps1')

        function Invoke-CoreCleanup {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '', Justification = 'A helper of a test that forwards a switch.')]
            param([Parameter(Mandatory)][object[]]$Ref, [pscustomobject]$Context = (New-TestContext), [switch]$WhatIf)
            Push-Location $TestDrive
            try {
                if ($WhatIf) { Invoke-RestoreCleanup -CleanupRefs $Ref -Context $Context -WhatIf }
                else { Invoke-RestoreCleanup -CleanupRefs $Ref -Context $Context }
            }
            finally { Pop-Location }
        }

        function Get-Calls {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
            param([string]$Method, [string]$Like)
            $calls = Get-FakeArmCall -Arm $script:Arm -Method $Method -Like $Like
            , $calls
        }
    }

    AfterAll {
        Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
        if ($null -ne $script:AzFunctionBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzFunctionBefore)`n}")) }
        Restore-FakeArmExitCode -State $script:ExitCodeBefore
        Remove-FakeArmOwnModule -State $script:LibStateBefore
    }

    BeforeEach {
        $script:Arm = New-FakeArm
        Install-FakeArm -Arm $script:Arm
    }

    AfterEach {
        $script:Arm.Violations.Count | Should -Be 0 -Because 'the fake throws on a call it does not model and records it'
    }

    Context 'role-assignment' {

        BeforeEach {
            $script:RoleId = Get-ResourceId -Type 'Microsoft.Authorization/roleAssignments' -Name 'aaaaaaaa-0000-0000-0000-000000000001'
        }

        It 'builds the description as exactly drillId= followed by the run id, in the one place that string is made' {
            Get-RoleAssignmentDescription -RunId $script:Run | Should -BeExactly "drillId=$($script:Run)"
            Get-RoleAssignmentDescription -RunId 'spike-run-20261020' | Should -BeExactly 'drillId=spike-run-20261020'
        }

        It 'refuses <Name> as a run id for the description, with a binding error' -ForEach $script:BadRunIdCases {
            { Get-RoleAssignmentDescription -RunId $RunId } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
        }

        It 'proves an assignment by its description alone, then removes it through the one delete path at the api-version 2022-04-01' {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:RoleId -Property @{ description = (Get-RoleAssignmentDescription -RunId $script:Run); principalId = 'p1' }
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind 'role-assignment' -Id $script:RoleId)
            $outcome.removed.Count | Should -Be 1
            Test-FakeArmResource -Arm $script:Arm -Id $script:RoleId | Should -BeFalse
            $calls = Get-Calls
            foreach ($call in $calls) { $call.ApiVersion | Should -BeExactly 'api-version=2022-04-01' }
            $deletes = Get-Calls -Method 'DELETE'
            $deletes.Count | Should -Be 1
            $deletes[0].Path | Should -BeExactly $script:RoleId
            (Get-Calls -Like 'providers/Microsoft.Resources/tags').Count | Should -Be 0 -Because 'an assignment carries no tag, so the tags API is never the proof'
        }

        It 'refuses an assignment whose description is <Name>, and nothing is deleted' -ForEach $script:DescriptionVariantCases {
            $property = @{}
            $property['description'] = $Description
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:RoleId -Property $property
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind 'role-assignment' -Id $script:RoleId)
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            $outcome.removed.Count | Should -Be 0
            (Get-Calls -Method 'DELETE').Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $script:RoleId | Should -BeTrue
        }

        It 'refuses an assignment that has no description property at all' {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:RoleId -Property @{ principalId = 'p1' }
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind 'role-assignment' -Id $script:RoleId)
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            (Get-Calls -Method 'DELETE').Count | Should -Be 0
        }

        It 'does not take a tag for a proof: an assignment tagged for the run with another description is kept' {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:RoleId -Tag @{ drillId = $script:Run } -Property @{ description = 'something else' }
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind 'role-assignment' -Id $script:RoleId)
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            (Get-Calls -Method 'DELETE').Count | Should -Be 0
        }

        It 'is skipped as not-found when the assignment is already gone' {
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind 'role-assignment' -Id $script:RoleId)
            $outcome.skipped.Count | Should -Be 1
            $outcome.skipped[0].reason | Should -BeExactly 'not-found'
            (Get-Calls -Method 'DELETE').Count | Should -Be 0
        }

        It 'refuses a ref of this kind whose id is not a role assignment, even with the right description' {
            $storage = Get-ResourceId -Type 'Microsoft.Storage/storageAccounts' -Name 'sttwin1'
            $null = Add-FakeArmResource -Arm $script:Arm -Id $storage -Property @{ description = (Get-RoleAssignmentDescription -RunId $script:Run) }
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind 'role-assignment' -Id $storage)
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            $outcome.failed[0].detail | Should -BeExactly 'wrong-type'
            (Get-Calls -Method 'DELETE').Count | Should -Be 0
        }

        It 'handles an assignment at subscription scope as it handles one at group scope' {
            $id = "/subscriptions/$($script:Sub)/providers/Microsoft.Authorization/roleAssignments/aaaaaaaa-0000-0000-0000-000000000002"
            $null = Add-FakeArmResource -Arm $script:Arm -Id $id -Property @{ description = (Get-RoleAssignmentDescription -RunId $script:Run) }
            (Invoke-CoreCleanup -Ref @(New-Ref -Kind 'role-assignment' -Id $id)).removed.Count | Should -Be 1
        }

        It 'reads the description of the run of the context and not the one of the ref' {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:RoleId -Property @{ description = (Get-RoleAssignmentDescription -RunId $script:OtherRun) }
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind 'role-assignment' -Id $script:RoleId -RunId $script:OtherRun)
            $outcome.failed[0].reason | Should -BeExactly 'run-id-mismatch'
            (Get-Calls).Count | Should -Be 0
        }
    }

    Context 'the kinds that prove by the run-id tag: <Kind>' -ForEach $script:TaggedKindCases {

        BeforeEach {
            $script:ResourceId = Get-ResourceId -Type $Type -Name $Name
        }

        It 'removes a resource tagged for the run, reading and deleting at the api-version <ApiVersion>' {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ResourceId -Tag @{ drillId = $script:Run }
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind $Kind -Id $script:ResourceId)
            $outcome.removed.Count | Should -Be 1
            $outcome.removed[0].kind | Should -BeExactly $Kind
            Test-FakeArmResource -Arm $script:Arm -Id $script:ResourceId | Should -BeFalse
            $deletes = Get-Calls -Method 'DELETE'
            $deletes.Count | Should -Be 1
            $deletes[0].ApiVersion | Should -BeExactly "api-version=$ApiVersion"
            $deletes[0].Path | Should -BeExactly $script:ResourceId
        }

        It 'keeps a resource with no run-id tag, and one tagged for another run, and deletes nothing' {
            $untagged = Get-ResourceId -Type $Type -Name 'zzuntagged1'
            $other = Get-ResourceId -Type $Type -Name 'zzother1'
            $null = Add-FakeArmResource -Arm $script:Arm -Id $untagged
            $null = Add-FakeArmResource -Arm $script:Arm -Id $other -Tag @{ drillId = $script:OtherRun }
            $outcome = Invoke-CoreCleanup -Ref @((New-Ref -Kind $Kind -Id $untagged), (New-Ref -Kind $Kind -Id $other))
            $outcome.failed.Count | Should -Be 2
            foreach ($entry in $outcome.failed) { $entry.reason | Should -BeExactly 'not-proven' }
            (Get-Calls -Method 'DELETE').Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $untagged | Should -BeTrue
            Test-FakeArmResource -Arm $script:Arm -Id $other | Should -BeTrue
        }

        It 'refuses a ref of this kind whose id is another type of resource, even when it is tagged for the run' {
            $wrong = Get-ResourceId -Type 'Microsoft.KeyVault/vaults' -Name 'kvtwin1'
            $null = Add-FakeArmResource -Arm $script:Arm -Id $wrong -Tag @{ drillId = $script:Run }
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind $Kind -Id $wrong)
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            $outcome.failed[0].detail | Should -BeExactly 'wrong-type'
            (Get-Calls -Method 'DELETE').Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $wrong | Should -BeTrue
        }

        It 'is skipped as not-found when the resource is gone' {
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind $Kind -Id $script:ResourceId)
            $outcome.skipped[0].reason | Should -BeExactly 'not-found'
        }

        It 'lists a proven resource in wouldRemove and deletes nothing under -WhatIf' {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ResourceId -Tag @{ drillId = $script:Run }
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind $Kind -Id $script:ResourceId) -WhatIf
            $outcome.wouldRemove.Count | Should -Be 1
            $outcome.removed.Count | Should -Be 0
            (Get-Calls -Method 'DELETE').Count | Should -Be 0
        }
    }

    Context 'private-dns-zone, which holds virtual network links' {

        BeforeEach {
            $script:ZoneId = Get-ResourceId -Type 'Microsoft.Network/privateDnsZones' -Name 'privatelink.blob.core.windows.net'
            $script:Arm.ParentConflict.Add('privateDnsZones/[^/]+$')
            $script:Link1 = "$($script:ZoneId)/virtualNetworkLinks/link-one"
            $script:Link2 = "$($script:ZoneId)/virtualNetworkLinks/link-two"
        }

        It 'deletes every link, waiting for each, before the zone, at the api-version 2018-09-01' {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ZoneId -Tag @{ drillId = $script:Run }
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:Link1 -DeleteLagReads 2
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:Link2 -DeleteLagReads 2
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind 'private-dns-zone' -Id $script:ZoneId)
            $outcome.removed.Count | Should -Be 1
            $outcome.failed.Count | Should -Be 0
            $deletes = Get-Calls -Method 'DELETE'
            $deletes.Count | Should -Be 3
            @($deletes | ForEach-Object { $_.Path }) | Should -Be @($script:Link1, $script:Link2, $script:ZoneId)
            foreach ($call in (Get-Calls)) { if ($call.Path -notlike '*/tags/default') { $call.ApiVersion | Should -BeExactly 'api-version=2018-09-01' } }
            $order = @($script:Arm.Log | ForEach-Object { '{0} {1}' -f $_.Method, $_.Path })
            $zoneDelete = $order.IndexOf("DELETE $($script:ZoneId)")
            foreach ($link in @($script:Link1, $script:Link2)) {
                $lastLinkRead = $order.LastIndexOf("GET $link")
                $lastLinkRead | Should -BeLessThan $zoneDelete -Because 'a link is read until it is gone before the zone is deleted'
            }
            Test-FakeArmResource -Arm $script:Arm -Id $script:ZoneId | Should -BeFalse
        }

        It 'deletes a zone that has no link, with no link delete' {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ZoneId -Tag @{ drillId = $script:Run }
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind 'private-dns-zone' -Id $script:ZoneId)
            $outcome.removed.Count | Should -Be 1
            (Get-Calls -Method 'DELETE').Count | Should -Be 1
        }

        It 'touches nothing when the zone is not proven: no link is listed and no DELETE is sent' {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ZoneId
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:Link1
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind 'private-dns-zone' -Id $script:ZoneId)
            $outcome.failed[0].reason | Should -BeExactly 'not-proven'
            (Get-Calls -Method 'DELETE').Count | Should -Be 0
            (Get-Calls -Like 'virtualNetworkLinks').Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $script:Link1 | Should -BeTrue
        }

        It 'touches nothing when its Remove function is called directly for a zone that is not proven' {
            . (Join-Path $script:CoreRoot 'private-dns-zone.ps1')
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ZoneId -Tag @{ drillId = $script:OtherRun }
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:Link1
            { Remove-PrivateDnsZoneResource -Ref (New-Ref -Kind 'private-dns-zone' -Id $script:ZoneId) -Context (New-TestContext) } | Should -Throw -ExceptionType ([System.InvalidOperationException])
            (Get-Calls -Method 'DELETE').Count | Should -Be 0
            (Get-Calls -Like 'virtualNetworkLinks').Count | Should -Be 0
        }

        It 'does not delete the zone when a link cannot be deleted, and reports the refusal of the service' {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ZoneId -Tag @{ drillId = $script:Run }
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:Link1
            Add-FakeArmFault -Arm $script:Arm -Method 'DELETE' -Pattern 'link-one' -Status 403 -Code 'AuthorizationFailed'
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind 'private-dns-zone' -Id $script:ZoneId)
            $outcome.failed[0].reason | Should -BeExactly 'authorization-failed'
            @((Get-Calls -Method 'DELETE') | Where-Object { $_.Path -ceq $script:ZoneId }).Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $script:ZoneId | Should -BeTrue
        }

        It 'would be refused by the service if the zone were deleted first, which is why the order matters' {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ZoneId -Tag @{ drillId = $script:Run }
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:Link1
            $thrown = try { Invoke-CleanupDelete -ResourceId $script:ZoneId -ApiVersion '2018-09-01' -Context (New-TestContext); $null } catch { $_ }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'CleanupDeleteFailed'
            $thrown.Exception.StatusCode | Should -Be 409
        }

        It 'refuses a link that the service lists outside the zone, and deletes nothing' {
            $null = Add-FakeArmResource -Arm $script:Arm -Id $script:ZoneId -Tag @{ drillId = $script:Run }
            $evil = (Get-ResourceId -Type 'Microsoft.Network/privateDnsZones' -Name 'other.example.test') + '/virtualNetworkLinks/evil'
            $null = Add-FakeArmResource -Arm $script:Arm -Id $evil
            $reply = '{"value":[{"id":"' + $evil + '"}]}'
            Add-FakeArmReply -Arm $script:Arm -Method 'GET' -Pattern 'privatelink.blob.core.windows.net/virtualNetworkLinks\?' -Body $reply
            $outcome = Invoke-CoreCleanup -Ref @(New-Ref -Kind 'private-dns-zone' -Id $script:ZoneId)
            $outcome.failed.Count | Should -Be 1
            $outcome.failed[0].reason | Should -BeExactly 'handler-error'
            (Get-Calls -Method 'DELETE').Count | Should -Be 0
            Test-FakeArmResource -Arm $script:Arm -Id $evil | Should -BeTrue
        }
    }
}
