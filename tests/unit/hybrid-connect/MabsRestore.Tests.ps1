#Requires -Version 7.4
#Requires -Modules Pester

# The mabs-restore provider (src/scripts/dr-pipeline/stage-modules/restore/mabs-restore.ps1).
#
# No documented scripted MABS restore is available, so the provider answers the
# pre-flight (mabs-version, restore-host, os) and a restore returns unavailable(customer-config) with the manual steps in a finding, and creates nothing. The real wrappers run
# (Invoke-ScanAzRest over the fake az of the kit, Get-MarsHostVm, New-ConnectCheck, ConvertTo-RestoreModuleResult, Invoke-RestoreProvider); the only other fake is a recorder in
# place of Invoke-RestoreCleanup. No host, no Azure, no network. Every id and message is ASCII.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'hybrid-connect' '_common.ps1')
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'mabs-restore.ps1'
    $script:ModuleNameBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitBefore = Get-ExitCodeState
    $script:AzBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
    function global:az { throw 'az was called by a test that must never call it' }

    # RestoreProvider loads first, followed by the wrapper module and then the mocks.
    Import-Module (Join-Path $script:LibDir 'ForgeRunTag.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -Force -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'StageOrchestrator.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'ConnectCommon.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'MarsRestore.psm1') -ErrorAction Stop
    $script:Surface = Register-ContainerMetadataSurface

    $script:Sub = '11111111-1111-1111-1111-111111111111'
    $script:Run = 'dr-20261110-0a1b2c3d'
    $script:TwinRg = 'rg-forge-conn-twin'
    $script:SourceRg = 'rg-cell-source'
    $script:HostId = "/subscriptions/$($script:Sub)/resourceGroups/rg-mabs-host/providers/Microsoft.Compute/virtualMachines/vm-mabs-01"
    $script:Canary = 'CANARY-' + [guid]::NewGuid().ToString('N')
    $script:Tag = Get-ForgeRunTag -RunId $script:Run -TtlMinutes 120 -Now ([datetime]::new(2026, 11, 10, 18, 0, 0, [System.DateTimeKind]::Utc))
    $script:Mapped = ConvertTo-ContainerMetadata -RunTag $script:Tag

    function New-Ctx {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([pscustomobject]$Manifest = $null)
        $vnet = "/subscriptions/$($script:Sub)/resourcegroups/$($script:TwinRg)/providers/microsoft.network/virtualnetworks/vnet-twin"
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $vnet } } }
        $arguments = @{
            Stage = 'restore'; RunId = $script:Run; SubscriptionId = $script:Sub; Region = 'westus'; SourceCellRg = $script:SourceRg; TwinRg = $script:TwinRg; CellType = 'validation-twin'
            ArtifactsDir = (Join-Path ([System.IO.Path]::GetTempPath()) 'forge-hybrid-connect-never-created'); Stage1Result = $stage1; Extension = @{ TtlMinutes = 120 }
        }
        if ($null -ne $Manifest) { $arguments['Manifest'] = $Manifest }
        New-StageContext @arguments
    }

    function New-Option {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Override = @{}, [string[]]$Remove = @())
        $option = @{ mabsVersion = '4.0.1234.0'; restoreHost = @{ kind = 'azure-vm'; resourceId = $script:HostId }; sourceOs = 'windows' }
        foreach ($name in $Override.Keys) { $option[$name] = $Override[$name] }
        foreach ($name in $Remove) { $option.Remove($name) }
        $option
    }

    function New-VmBody {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$OsType = 'Windows', [string]$State = 'PowerState/running', [string]$OsName = 'Windows Server 2022 Datacenter')
        $view = @{ statuses = @(@{ code = 'ProvisioningState/succeeded' }, @{ code = $State }) }
        if ($OsName.Length -gt 0) { $view['osName'] = $OsName }
        @{ properties = @{ storageProfile = @{ osDisk = @{ osType = $OsType } }; instanceView = $view } }
    }

    function Initialize-Case {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable[]]$Override = @())
        $script:Az = New-ConnectMock -Route (@($Override) + @(@{ Method = 'GET'; PathPattern = 'virtualMachines/vm-mabs-01\?api-version'; Body = (New-VmBody) }))
        $script:CleanupCall = [System.Collections.Generic.List[object]]::new()
        $script:CleanupBound = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RestoreCleanup {
            $script:CleanupCall.Add(@($CleanupRefs))
            # The parameters that the call did not pass have no variable under strict mode, so the spy reads the bound ones.
            $script:CleanupBound.Add([pscustomobject]@{
                    Confirm = $(if ($PesterBoundParameters.ContainsKey('Confirm')) { [bool]$PesterBoundParameters['Confirm'] } else { $null })
                    WhatIf  = $(if ($PesterBoundParameters.ContainsKey('WhatIf')) { [bool]$PesterBoundParameters['WhatIf'] } else { $null })
                })
            [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() }
        }
    }

    # Dot-sourced inside this function: the provider then runs in this scope and a $script: variable of this file means the same thing to it and to the fake az.
    function Invoke-Provider {
        param([pscustomobject]$Context = (New-Ctx), [hashtable]$Option = (New-Option), [switch]$Preflight)
        $providerArgument = @{ Context = $Context; Options = $Option }
        if ($Preflight) { $providerArgument['Preflight'] = $true }
        . $script:ProviderPath @providerArgument
    }
}

AfterAll {
    Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
    if ($null -ne $script:AzBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzBefore)`n}")) }
    Restore-ExitCodeState -State $script:ExitBefore
    Remove-ModuleLoadedSince -Before $script:ModuleNameBefore
}

Describe 'the pre-flight: mabs-version, restore-host and os, only reads' {

    BeforeEach { Initialize-Case }

    It 'answers exactly one object with the three checks in order, all passing, for MABS v4 on Windows Server 2022' {
        $answer = @(Invoke-Provider -Preflight)
        $answer | Should -HaveCount 1
        @($answer[0].PSObject.Properties.Name) | Should -Be @('checks')
        @($answer[0].checks | ForEach-Object { $_.id }) | Should -Be @('mabs-version', 'restore-host', 'os')
        @($answer[0].checks | Where-Object { $_.state -cne 'pass' }) | Should -HaveCount 0
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
    }

    It 'says unavailable(mabs-version) below v4 and passes v4 and later: <Version>' -ForEach @(
        @{ Version = '3.0.9999.0'; Pass = $false }
        @{ Version = '2.0'; Pass = $false }
        @{ Version = '3.99'; Pass = $false }
        @{ Version = '4.0'; Pass = $true }
        @{ Version = '4.0.1234.0'; Pass = $true }
        @{ Version = '5.1.2.3'; Pass = $true }
    ) {
        $check = (Invoke-Provider -Preflight -Option (New-Option -Override @{ mabsVersion = $Version })).checks | Where-Object { $_.id -ceq 'mabs-version' }
        $check.state | Should -BeExactly $(if ($Pass) { 'pass' } else { 'unavailable' })
    }

    It 'says unavailable(customer-config) with one check when an option is missing or malformed: <Name>' -ForEach @(
        @{ Name = 'no version'; Override = @{}; Remove = @('mabsVersion') }
        @{ Name = 'a version that is not a version'; Override = @{ mabsVersion = 'four' }; Remove = @() }
        @{ Name = 'a bare major number'; Override = @{ mabsVersion = '4' }; Remove = @() }
        @{ Name = 'no host'; Override = @{}; Remove = @('restoreHost') }
        @{ Name = 'a host of an unknown kind'; Override = @{ restoreHost = @{ kind = 'laptop'; resourceId = 'x' } }; Remove = @() }
        @{ Name = 'no operating system'; Override = @{}; Remove = @('sourceOs') }
    ) {
        $answer = Invoke-Provider -Preflight -Option (New-Option -Override $Override -Remove $Remove)
        $answer.checks | Should -HaveCount 1
        $answer.checks[0].id | Should -BeExactly 'customer-config'
        $answer.checks[0].state | Should -BeExactly 'unavailable'
        @($script:Az.Calls) | Should -HaveCount 0
    }

    It 'says unavailable(restore-host) for a host that is <Name>, and passes Windows Server 2019 and 2022' -ForEach @(
        @{ Name = 'Windows Server 2016'; Body = (@{ OsName = 'Windows Server 2016 Datacenter' }); Pass = $false }
        @{ Name = 'not running'; Body = (@{ State = 'PowerState/deallocated' }); Pass = $false }
        @{ Name = 'Linux'; Body = (@{ OsType = 'Linux'; OsName = 'Ubuntu 22.04' }); Pass = $false }
        @{ Name = 'a machine with no operating system name'; Body = (@{ OsName = '' }); Pass = $false }
        @{ Name = 'a name where 2022 is part of a longer number'; Body = (@{ OsName = 'Windows Server 20225 Preview' }); Pass = $false }
        @{ Name = 'a name where 2019 follows another digit'; Body = (@{ OsName = 'Windows Server 12019 Preview' }); Pass = $false }
        @{ Name = 'Windows Server 2019'; Body = (@{ OsName = 'Windows Server 2019 Standard' }); Pass = $true }
        @{ Name = 'Windows Server 2022'; Body = (@{ OsName = 'Windows Server 2022 Datacenter' }); Pass = $true }
    ) {
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = 'virtualMachines/vm-mabs-01\?api-version'; Body = (New-VmBody @Body) })
        $check = (Invoke-Provider -Preflight).checks | Where-Object { $_.id -ceq 'restore-host' }
        $check.state | Should -BeExactly $(if ($Pass) { 'pass' } else { 'unavailable' })
    }

    It 'says unavailable(restore-host) when the host cannot be read, and for an id that is not a virtual machine' {
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = 'virtualMachines'; Status = 500; Code = 'InternalServerError' })
        ((Invoke-Provider -Preflight).checks | Where-Object { $_.id -ceq 'restore-host' }).state | Should -BeExactly 'unavailable'
        Initialize-Case
        $option = New-Option -Override @{ restoreHost = @{ kind = 'azure-vm'; resourceId = '/subscriptions/x/resourceGroups/y' } }
        ((Invoke-Provider -Preflight -Option $option).checks | Where-Object { $_.id -ceq 'restore-host' }).state | Should -BeExactly 'unavailable'
        @($script:Az.Calls) | Should -HaveCount 0
    }

    It 'reads the restore host from a plain object as well as from a table' {
        $option = New-Option -Override @{ restoreHost = [pscustomobject]@{ kind = 'operator'; resourceId = 'ops-workstation-7' } }
        $check = (Invoke-Provider -Preflight -Option $option).checks | Where-Object { $_.id -ceq 'restore-host' }
        $check.state | Should -BeExactly 'pass'
        $check.reason | Should -BeExactly 'not-applicable'
    }

    It 'takes an operator host as a pass with the reason not-applicable and makes no call' {
        $option = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = 'ops-mabs-server' } }
        $check = (Invoke-Provider -Preflight -Option $option).checks | Where-Object { $_.id -ceq 'restore-host' }
        $check.state | Should -BeExactly 'pass'
        $check.reason | Should -BeExactly 'not-applicable'
        @($script:Az.Calls) | Should -HaveCount 0
    }

    It 'says unavailable(os) for a Linux guest (whole-VM only) and for a source outside the matrix, and passes Windows' -ForEach @(
        @{ Os = 'linux'; Pass = $false; Reason = 'linux-whole-vm-only' }
        @{ Os = 'solaris'; Pass = $false; Reason = 'outside-matrix' }
        @{ Os = 'Windows'; Pass = $false; Reason = 'outside-matrix' }
        @{ Os = 'windows'; Pass = $true; Reason = '' }
    ) {
        $check = (Invoke-Provider -Preflight -Option (New-Option -Override @{ sourceOs = $Os })).checks | Where-Object { $_.id -ceq 'os' }
        $check.state | Should -BeExactly $(if ($Pass) { 'pass' } else { 'unavailable' })
        if (-not $Pass) { $check.reason | Should -BeExactly $Reason }
    }

    It 'answers one engine-error check and never throws when the pre-flight itself fails' {
        $result = Invoke-Provider -Preflight -Option @{ mabsVersion = '4.0'; restoreHost = 'not-a-table'; sourceOs = 'windows' }
        $result.checks | Should -HaveCount 1
        $result.checks[0].state | Should -BeExactly 'unavailable'
    }
}

Describe 'a restore: unavailable, with the manual steps in a finding, and nothing created' {

    BeforeEach { Initialize-Case }

    It 'returns the failure customer-config, the two findings, no recovery point, no ref and no write, and calls no cleanup' {
        $context = New-Ctx
        $result = Invoke-Provider -Context $context
        $result.provider.id | Should -BeExactly 'mabs-restore'
        $result.provider.kind | Should -BeExactly 'native'
        $result.failure.reason | Should -BeExactly 'customer-config'
        $result.failure.detail | Should -Match 'mabs-manual-steps'
        $result.recoveryPoint | Should -BeNullOrEmpty
        $result.restoredRefs | Should -HaveCount 0
        $result.cleanupRefs | Should -HaveCount 0
        $result.measurements | Should -HaveCount 0
        @($result.findings | ForEach-Object { $_.id }) | Should -Be @('mabs-restore-optional', 'mabs-manual-steps')
        $optional = $result.findings | Where-Object { $_.id -ceq 'mabs-restore-optional' }
        $optional.severity | Should -BeExactly 'info'
        $optional.category | Should -BeExactly 'recovery'
        $optional.title | Should -Match 'MABS\)? v4'
        $optional.title | Should -Match 'Windows Server 2022 or 2019'
        ($result.findings | Where-Object { $_.id -ceq 'mabs-manual-steps' }).remediation | Should -Match 'Restore-DPMRecoverableItem'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }) | Should -HaveCount 0
        @($context.Restore.CleanupRefs) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
        { ConvertTo-RestoreModuleResult -Result $result -Mode gate -Required $false } | Should -Not -Throw
        (ConvertTo-RestoreModuleResult -Result $result -Mode gate -Required $false).coverage.reason | Should -BeExactly 'customer-config'
        (Test-ConnectSecretFree -InputObject $result).clean | Should -BeTrue
    }

    It 'carries the finding mabs-restore-optional on every result and the first unavailable check as the failure: <Name>' -ForEach @(
        @{ Name = 'a version below v4'; Override = @{ mabsVersion = '3.0' }; Reason = 'mabs-version'; NoRequestTime = $true }
        @{ Name = 'a Linux guest'; Override = @{ sourceOs = 'linux' }; Reason = 'os'; NoRequestTime = $true }
        @{ Name = 'a missing option'; Override = @{ mabsVersion = 'x' }; Reason = 'customer-config'; NoRequestTime = $false }
    ) {
        $result = Invoke-Provider -Option (New-Option -Override $Override)
        $result.failure.reason | Should -BeExactly $Reason
        if ($NoRequestTime) { $result.requestedAt | Should -BeNullOrEmpty } else { $result.requestedAt | Should -Match '^2[0-9]{3}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$' }
        @($result.findings | ForEach-Object { $_.id }) | Should -Contain 'mabs-restore-optional'
        @($result.findings | ForEach-Object { $_.id }) | Should -Not -Contain 'mabs-manual-steps'
        @($script:Az.Calls | Where-Object { $_.Method -cne 'GET' }) | Should -HaveCount 0
        $script:CleanupCall | Should -HaveCount 0
        (ConvertTo-RestoreModuleResult -Result $result -Mode gate -Required $false).coverage.reason | Should -BeExactly $Reason
    }

    It 'takes the check of a host that is not a restore host as the failure restore-host' {
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = 'virtualMachines'; Body = (New-VmBody -OsName 'Windows Server 2016 Datacenter') })
        $result = Invoke-Provider
        $result.failure.reason | Should -BeExactly 'restore-host'
        $result.preflight.checks | Should -HaveCount 3
    }

    It 'never repeats the value of an option' {
        $option = New-Option -Override @{ mabsVersion = "$($script:Canary)!"; restoreHost = @{ kind = 'operator'; resourceId = "$($script:Canary)-host" } }
        $result = Invoke-Provider -Option $option
        (ConvertTo-Json -InputObject $result -Depth 8 -Compress) | Should -Not -Match 'CANARY'
        $good = New-Option -Override @{ restoreHost = @{ kind = 'operator'; resourceId = "$($script:Canary)-host" } }
        (ConvertTo-Json -InputObject (Invoke-Provider -Option $good) -Depth 8 -Compress) | Should -Not -Match 'CANARY'
        (ConvertTo-Json -InputObject (Invoke-Provider -Preflight -Option $good) -Depth 8 -Compress) | Should -Not -Match 'CANARY'
    }

    It 'never calls the cleanup executor, not even for a ref that the context already held' {
        $context = New-Ctx
        $null = Add-RestoreCleanupRef -Context $context -Kind 'connect-staging-container' -ResourceId "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)/providers/Microsoft.Storage/storageAccounts/sttwin01/blobServices/default/containers/other"
        $result = Invoke-Provider -Context $context
        $script:CleanupCall | Should -HaveCount 0
        $result.cleanupRefs | Should -HaveCount 0
    }

    It 'passes -Confirm:$false and -WhatIf:$false to the executor when its finally cleans a ref that the call itself made: a prompt that nobody can answer would leave the ref in place' {
        $context = New-Ctx
        $script:MadeRef = "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)/providers/Microsoft.Storage/storageAccounts/sttwin01/blobServices/default/containers/made-during-the-call"
        Mock Get-MarsHostVm {
            $null = Add-RestoreCleanupRef -Context $Context -Kind 'connect-staging-container' -ResourceId $script:MadeRef
            [pscustomobject]@{ OsType = 'Windows'; Running = $true; OsName = 'Windows Server 2022 Datacenter' }
        }
        $null = Invoke-Provider -Context $context
        $script:CleanupCall | Should -HaveCount 1
        $script:CleanupBound | Should -HaveCount 1
        $script:CleanupBound[0].Confirm | Should -BeOfType ([bool]) -Because 'the call did not say -Confirm at all'
        $script:CleanupBound[0].Confirm | Should -BeFalse
        $script:CleanupBound[0].WhatIf | Should -BeOfType ([bool])
        $script:CleanupBound[0].WhatIf | Should -BeFalse
    }

    It 'takes a result builder that is told the provider id and refuses a provider id that is not a token' {
        $result = New-MarsRestoreResult -RecoveryPoint $null -RestoredRef $null -CleanupRef @() -HostResult $null -RequestedAt '2026-11-10T18:00:00Z' -ProviderId 'mabs-restore'
        $result.provider.id | Should -BeExactly 'mabs-restore'
        (New-MarsRestoreResult -RecoveryPoint $null -RestoredRef $null -CleanupRef @() -HostResult $null -RequestedAt $null).provider.id | Should -BeExactly 'mars-restore'
        { New-MarsRestoreResult -RecoveryPoint $null -RestoredRef $null -CleanupRef @() -HostResult $null -RequestedAt $null -ProviderId 'Not A Token' } | Should -Throw
    }
}

Describe 'Get-MarsHostVm: the facts of an Azure VM host from one GET' {

    BeforeEach { Initialize-Case }

    It 'answers the operating system type, the power state and the operating system name' {
        $facts = Get-MarsHostVm -Context (New-Ctx) -HostResourceId $script:HostId
        $facts.OsType | Should -BeExactly 'Windows'
        $facts.Running | Should -BeTrue
        $facts.OsName | Should -BeExactly 'Windows Server 2022 Datacenter'
        @($script:Az.Calls) | Should -HaveCount 1
        $script:Az.Calls[0].Method | Should -BeExactly 'GET'
        $script:Az.Calls[0].UriParameter.Keys | Should -Contain '$expand'
    }

    It 'raises a read that fails and an id that is not a virtual machine, before any call' {
        { Get-MarsHostVm -Context (New-Ctx) -HostResourceId '/subscriptions/x/resourceGroups/y' } | Should -Throw -ErrorId 'ConnectConfigError'
        @($script:Az.Calls) | Should -HaveCount 0
        Initialize-Case -Override @(@{ Method = 'GET'; PathPattern = 'virtualMachines'; Status = 403; Code = 'AuthorizationFailed' })
        { Get-MarsHostVm -Context (New-Ctx) -HostResourceId $script:HostId } | Should -Throw -ErrorId 'ScanAzRestFailed'
    }
}

Describe 'the executor runs the provider: Invoke-RestoreProvider with its own scope, pre-flight first' {

    BeforeEach {
        $script:Plan = [pscustomobject]@{ chosen = 'mabs-restore'; chosenKind = 'native'; skipped = @() }
        $script:OperatorOption = @{ mabsVersion = '4.0.1234.0'; restoreHost = @{ kind = 'operator'; resourceId = 'ops-mabs-server' }; sourceOs = 'windows' }
    }

    It 'raises RestoreProviderError with the failure customer-config and the findings, and creates nothing' {
        $manifest = [pscustomobject]@{ spec = [pscustomobject]@{ restore = [pscustomobject]@{ options = $script:OperatorOption } } }
        $context = New-Ctx -Manifest $manifest
        $caught = $null
        try { $null = Invoke-RestoreProvider -Plan $script:Plan -Context $context }
        catch { $caught = $_ }
        $caught | Should -Not -BeNullOrEmpty
        $caught.FullyQualifiedErrorId | Should -Be 'RestoreProviderError'
        $caught.Exception.Reason | Should -BeExactly 'customer-config'
        @($caught.Exception.Result.findings | ForEach-Object { $_.id }) | Should -Contain 'mabs-restore-optional'
        @($caught.Exception.Result.cleanupRefs) | Should -HaveCount 0
        @($context.Restore.CleanupRefs) | Should -HaveCount 0
    }

    It 'returns a result of an unavailable pre-flight when the version is below v4' {
        $option = @{} + $script:OperatorOption
        $option['mabsVersion'] = '3.0'
        $manifest = [pscustomobject]@{ spec = [pscustomobject]@{ restore = [pscustomobject]@{ options = $option } } }
        $result = Invoke-RestoreProvider -Plan $script:Plan -Context (New-Ctx -Manifest $manifest)
        ($result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' }).id | Should -BeExactly 'mabs-version'
        (ConvertTo-RestoreModuleResult -Result $result -Mode gate -Required $false).coverage.reason | Should -BeExactly 'mabs-version'
        @($result.cleanupRefs) | Should -HaveCount 0
    }
}

Describe 'the source of the provider and its descriptor' {

    BeforeAll {
        $script:ProviderText = [System.IO.File]::ReadAllText($script:ProviderPath)
        $script:ProviderAst = [System.Management.Automation.Language.Parser]::ParseInput($script:ProviderText, [ref]$null, [ref]$null)
        $script:Descriptor = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'restore' 'mabs-restore.json') -Raw | ConvertFrom-Json
    }

    BeforeEach { Initialize-Case }

    It 'has no deletion of any kind, no write verb, no ref call and no metadata name' {
        $script:ProviderText | Should -Not -Match '(?i)Remove-Item|\bdelete\b|Invoke-RestMethod|Invoke-WebRequest|-Method\b|Add-RestoreCleanupRef'
        $script:ProviderText | Should -Not -Match "(?<![A-Za-z'])DELETE(?![A-Za-z])"
        foreach ($name in @($script:Mapped.Keys) + @($script:Tag.Keys)) { $script:ProviderText.Contains([string]$name) | Should -BeFalse -Because "the provider must not spell $name" }
    }

    It 'has the three parameters of a provider and the try and finally of mars-restore' {
        @($script:ProviderAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Be @('Context', 'Options', 'Preflight')
        $try = @($script:ProviderAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $n.Finally }, $true))
        $try | Should -Not -HaveCount 0
        $inFinally = @($try | ForEach-Object { $_.Finally.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Invoke-RestoreCleanup' }, $true) })
        $inFinally | Should -Not -HaveCount 0
    }

    It 'holds no GUID-shaped literal' {
        @([regex]::Matches($script:ProviderText, '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}') | Where-Object { $_.Value -cne '00000000-0000-0000-0000-000000000000' }) | Should -HaveCount 0
    }

    It 'has a descriptor that is optional, ga, disabled in every CELL type and covers every id and reason that the provider returns' {
        $script:Descriptor.id | Should -BeExactly 'mabs-restore'
        $script:Descriptor.maturity | Should -BeExactly 'ga'
        $script:Descriptor.stage | Should -BeExactly 'restore'
        $script:Descriptor.class | Should -BeExactly 'restore-provider'
        $script:Descriptor.displayName | Should -Match 'optional'
        $script:Descriptor.implementation.script | Should -BeExactly 'mabs-restore.ps1'
        Test-Path -LiteralPath (Join-Path (Split-Path -Parent $script:ProviderPath) $script:Descriptor.implementation.script) | Should -BeTrue
        @($script:Descriptor.defaults.byCellType.PSObject.Properties | Where-Object { $_.Value.enabled -or $_.Value.required }) | Should -HaveCount 0
        $ids = @($script:Descriptor.prerequisites | ForEach-Object { $_.id })
        foreach ($id in @('mabs-version', 'restore-host', 'os', 'customer-config')) { $ids | Should -Contain $id }
        $answers = @(Invoke-Provider -Preflight) + @(Invoke-Provider -Preflight -Option (New-Option -Remove 'sourceOs')) + @(Invoke-Provider -Preflight -Option (New-Option -Override @{ sourceOs = 'linux'; mabsVersion = '3.0' }))
        foreach ($check in @($answers | ForEach-Object { $_.checks })) { $ids | Should -Contain $check.id }
        @($script:Descriptor.options.schema.properties.PSObject.Properties.Name | Sort-Object) | Should -Be @('mabsVersion', 'restoreHost', 'sourceOs')
        @($script:Descriptor.identityRoles | ForEach-Object { $_.name }) | Should -Contain 'Reader'
    }
}
