#Requires -Version 7.4
#Requires -Modules Pester

# RestoreWarmShell.psm1 reads its two lists (the VMs of the twin group and the compute SKUs of the region) through the shared pager of
# AzureBackupRest.psm1 and no longer holds a pager of its own. The tests of RestoreWarmShell.Tests.ps1 stay as they were; this file pins what the replacement
# changed or must keep: the two old functions are gone, both reads name the twin door and a page limit of their own, the SKU list sends its region filter on the first page only,
# and a list that never ends is the typed AzureBackupListIncomplete (an InvalidOperationException inside, which is what a caller catches). Nothing reaches Azure.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The helpers of the test build objects and routes in memory.')]
param()

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'RestoreWarmShell.psm1'
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:ExitCodeBefore = Get-TestExitCodeState
    foreach ($name in @('ScanEngine.Common', 'AzureBackupRest', 'StageModule.Common', 'RestoreWarmShell')) { Import-Module (Join-Path $script:LibDir "$name.psm1") -ErrorAction Stop }
    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:Context = New-RestoreTestContext
    $tokens = $null
    $errors = $null
    $script:Ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    function Get-PagerCall {
        # The calls of Get-RestPagedItem in the module, each with the text of its arguments.
        @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Get-RestPagedItem' }, $true))
    }

    function Get-ParameterText {
        param([Parameter(Mandatory)][System.Management.Automation.Language.CommandAst]$Command, [Parameter(Mandatory)][string]$Name)
        $elements = @($Command.CommandElements)
        for ($index = 0; $index -lt $elements.Count - 1; $index++) {
            $element = $elements[$index]
            if ($element -is [System.Management.Automation.Language.CommandParameterAst] -and $element.ParameterName -ceq $Name) { return $elements[$index + 1].Extent.Text }
        }
        $null
    }
}

AfterAll {
    Restore-TestExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-TestModuleSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'RestoreWarmShell reads its lists through the shared pager.' {

    BeforeEach {
        Clear-AzureBackupCallLog
        $script:Az = New-AzRestState
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = '*'; Pattern = '.*'; Fail = @{ Status = 404; Code = 'ResourceNotFound' } }))
    }

    It 'defines neither of the two pager functions any more' {
        $names = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        $names | Should -Not -Contain 'Get-WarmShellListItem'
        $names | Should -Not -Contain 'Get-WarmShellNextParameter'
    }

    It 'reads two lists, each through the twin door with a page limit of its own: five pages of VMs and 20 pages of SKUs' {
        $call = @(Get-PagerCall)
        $call.Count | Should -Be 2
        foreach ($one in $call) { Get-ParameterText -Command $one -Name 'Door' | Should -BeIn @("'Twin'", '"Twin"') }
        $limits = @($call | ForEach-Object { Get-ParameterText -Command $_ -Name 'MaxPage' } | Sort-Object)
        $limits | Should -Be @('$script:MaxSkuPages', '$script:MaxVmPages')
        $script:ModuleLines = [System.IO.File]::ReadAllLines($script:ModulePath)
        @($script:ModuleLines | Where-Object { $_ -cmatch '^\$script:MaxVmPages = 5$' }).Count | Should -Be 1
        @($script:ModuleLines | Where-Object { $_ -cmatch '^\$script:MaxSkuPages = 20$' }).Count | Should -Be 1
    }

    It 'sends the region filter with the first page of the SKU list and reads at most 20 pages of it' {
        $path = "/subscriptions/$script:Sub/providers/Microsoft.Compute/skus"
        $link = "https://management.azure.com$path`?api-version=2026-04-01&`$skiptoken=zzz"
        [void](Set-AzRestRoutes -State $script:Az -Route @(@{ Method = 'GET'; Pattern = '/skus$'; Body = @{ value = @(); nextLink = $link } }))
        $failure = Get-Failure {
            & (Get-Module RestoreWarmShell) {
                param($Context)
                $cache = [pscustomobject]@{ Loaded = $false; Entry = @() }
                Get-WarmShellSku -Context $Context -Cache $cache -Region 'westus' -Size 'Standard_D2s_v3'
            } $script:Context
        }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'AzureBackupListIncomplete'
        $failure.Exception | Should -BeOfType ([System.InvalidOperationException])
        $script:Az.Calls.Count | Should -Be 20
        $script:Az.Calls[0].UriParameter['$filter'] | Should -BeExactly "location eq 'westus'"
        $script:Az.Calls[1].UriParameter.ContainsKey('$filter') | Should -BeFalse
        $script:Az.Calls[1].UriParameter['$skiptoken'] | Should -BeExactly 'zzz'
    }

    It 'reads no SKU list for a region that is not letters and digits (it goes into a filter)' {
        $answer = & (Get-Module RestoreWarmShell) {
            param($Context)
            $cache = [pscustomobject]@{ Loaded = $false; Entry = @() }
            Get-WarmShellSku -Context $Context -Cache $cache -Region "west'us" -Size 'Standard_D2s_v3'
        } $script:Context
        $answer | Should -BeNullOrEmpty
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'finds the entry of a size on the second page of the SKU list' {
        $path = "/subscriptions/$script:Sub/providers/Microsoft.Compute/skus"
        $link = "https://management.azure.com$path`?api-version=2026-04-01&`$skiptoken=zzz"
        [void](Set-AzRestRoutes -State $script:Az -Route @(
                @{ Method = 'GET'; Pattern = '/skus$'; RequireParameter = '$skiptoken'; Body = @{ value = @(@{ resourceType = 'virtualMachines'; name = 'Standard_D2s_v3'; family = 'standardDSv3Family' }) } }
                @{ Method = 'GET'; Pattern = '/skus$'; Body = @{ value = @(@{ resourceType = 'disks'; name = 'Premium_LRS' }); nextLink = $link } }
            ))
        $entry = & (Get-Module RestoreWarmShell) {
            param($Context)
            $cache = [pscustomobject]@{ Loaded = $false; Entry = @() }
            Get-WarmShellSku -Context $Context -Cache $cache -Region 'westus' -Size 'Standard_D2s_v3'
        } $script:Context
        $entry.family | Should -BeExactly 'standardDSv3Family'
        $script:Az.Calls.Count | Should -Be 2
    }
}
