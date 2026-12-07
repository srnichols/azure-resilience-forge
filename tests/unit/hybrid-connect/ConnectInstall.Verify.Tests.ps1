#Requires -Version 7.4
#Requires -Modules Pester

# Forge Connect install and verify tests, part 5: Test-ConnectInstall returns a ConnectVerificationReport whose checks (arc-connected,
# arc-gateway, endpoints, mars-installed, mars-registered, passphrase-secret by attributes only, mars-policy, defender-state) come from New-ConnectCheck; mars-registered is
# pass only when the machine is registered AND the encryption setup is provably done, and is unavailable(manual-steps) while that owner-operated step is pending or cannot be
# read; a probe that cannot run is unavailable(<reason>), never pass; overall is fail, else incomplete (no applicable check, or any unavailable check other than manual-steps),
# else partial (a manual-steps check), else pass. The verification is read only. Every probe is a seam that ConnectInstall.Support.ps1 mocks.

BeforeDiscovery {
    $script:CheckId = @('arc-connected', 'arc-gateway', 'endpoints', 'mars-installed', 'mars-registered', 'passphrase-secret', 'mars-policy', 'defender-state')
    # What each check reads, by case word: the check, the steps of the plan that make it apply, the case, and the state and the reason that it must give.
    $script:CaseRow = @(
        @{ Check = 'arc-connected'; Steps = @('arc-onboard'); Case = 'connected'; State = 'pass'; Reason = '' }
        @{ Check = 'arc-connected'; Steps = @('arc-onboard'); Case = 'disconnected'; State = 'fail'; Reason = 'not-connected' }
        @{ Check = 'arc-connected'; Steps = @('arc-onboard'); Case = 'unavailable'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'arc-connected'; Steps = @('arc-onboard'); Case = 'throws'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'endpoints'; Steps = @('connectivity-validate'); Case = 'ok'; State = 'pass'; Reason = '' }
        @{ Check = 'endpoints'; Steps = @('connectivity-validate'); Case = 'blocked'; State = 'fail'; Reason = 'endpoint-unreachable' }
        @{ Check = 'endpoints'; Steps = @('connectivity-validate'); Case = 'unavailable'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'endpoints'; Steps = @('connectivity-validate'); Case = 'throws'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'arc-gateway'; Steps = @('arc-gateway-create'); Case = 'succeeded'; State = 'pass'; Reason = '' }
        @{ Check = 'arc-gateway'; Steps = @('arc-gateway-attach'); Case = 'succeeded'; State = 'pass'; Reason = '' }
        @{ Check = 'arc-gateway'; Steps = @('arc-gateway-create'); Case = 'missing'; State = 'fail'; Reason = 'gateway-missing' }
        @{ Check = 'arc-gateway'; Steps = @('arc-gateway-create'); Case = 'failed'; State = 'fail'; Reason = 'gateway-failed' }
        @{ Check = 'arc-gateway'; Steps = @('arc-gateway-create'); Case = 'canceled'; State = 'fail'; Reason = 'gateway-failed' }
        @{ Check = 'arc-gateway'; Steps = @('arc-gateway-create'); Case = 'creating'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'arc-gateway'; Steps = @('arc-gateway-create'); Case = 'no-access'; State = 'unavailable'; Reason = 'role' }
        @{ Check = 'arc-gateway'; Steps = @('arc-gateway-create'); Case = 'error'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'arc-gateway'; Steps = @('arc-gateway-create'); Case = 'throws'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'mars-installed'; Steps = @('mars-install'); Case = 'installed'; State = 'pass'; Reason = '' }
        @{ Check = 'mars-installed'; Steps = @('mars-install'); Case = 'missing'; State = 'fail'; Reason = 'not-installed' }
        @{ Check = 'mars-installed'; Steps = @('mars-install'); Case = 'unknown'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'mars-installed'; Steps = @('mars-install'); Case = 'throws'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'mars-registered'; Steps = @('mars-register'); Case = 'encrypted'; State = 'pass'; Reason = '' }
        @{ Check = 'mars-registered'; Steps = @('mars-encrypt'); Case = 'encrypted'; State = 'pass'; Reason = '' }
        @{ Check = 'mars-registered'; Steps = @('mars-register'); Case = 'registered'; State = 'unavailable'; Reason = 'manual-steps' }
        @{ Check = 'mars-registered'; Steps = @('mars-register'); Case = 'registered-unknown'; State = 'unavailable'; Reason = 'manual-steps' }
        @{ Check = 'mars-registered'; Steps = @('mars-register'); Case = 'unregistered'; State = 'fail'; Reason = 'not-registered' }
        @{ Check = 'mars-registered'; Steps = @('mars-register'); Case = 'unknown'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'mars-registered'; Steps = @('mars-register'); Case = 'throws'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'passphrase-secret'; Steps = @('mars-register'); Case = 'present'; State = 'pass'; Reason = '' }
        @{ Check = 'passphrase-secret'; Steps = @('mars-register'); Case = 'absent'; State = 'fail'; Reason = 'passphrase' }
        @{ Check = 'passphrase-secret'; Steps = @('mars-register'); Case = 'disabled'; State = 'fail'; Reason = 'passphrase' }
        @{ Check = 'passphrase-secret'; Steps = @('mars-register'); Case = 'no-access'; State = 'unavailable'; Reason = 'key-access' }
        @{ Check = 'passphrase-secret'; Steps = @('mars-register'); Case = 'error'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'passphrase-secret'; Steps = @('mars-register'); Case = 'throws'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'mars-policy'; Steps = @('mars-policy'); Case = 'present'; State = 'pass'; Reason = '' }
        @{ Check = 'mars-policy'; Steps = @('mars-policy'); Case = 'absent'; State = 'unavailable'; Reason = 'manual-steps' }
        @{ Check = 'mars-policy'; Steps = @('mars-policy'); Case = 'unknown'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'defender-state'; Steps = @('defender-review'); Case = 'standard'; State = 'pass'; Reason = '' }
        @{ Check = 'defender-state'; Steps = @('defender-review'); Case = 'free'; State = 'unavailable'; Reason = 'manual-steps' }
        @{ Check = 'defender-state'; Steps = @('defender-review'); Case = 'no-access'; State = 'unavailable'; Reason = 'role' }
        @{ Check = 'defender-state'; Steps = @('defender-review'); Case = 'unknown'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'defender-state'; Steps = @('defender-review'); Case = 'standard-lower'; State = 'unavailable'; Reason = 'engine-error' }
        @{ Check = 'defender-state'; Steps = @('defender-review'); Case = 'throws'; State = 'unavailable'; Reason = 'engine-error' }
    )
    # Which checks a step of the plan makes apply.
    $script:StepRow = @(
        @{ StepId = 'provider-register'; Applies = @() }
        @{ StepId = 'arc-onboard'; Applies = @('arc-connected') }
        @{ StepId = 'arc-gateway-create'; Applies = @('arc-connected', 'arc-gateway') }
        @{ StepId = 'arc-gateway-attach'; Applies = @('arc-connected', 'arc-gateway') }
        @{ StepId = 'connectivity-validate'; Applies = @('arc-connected', 'endpoints') }
        @{ StepId = 'mars-install'; Applies = @('mars-installed') }
        @{ StepId = 'mars-register'; Applies = @('mars-registered', 'passphrase-secret') }
        @{ StepId = 'mars-encrypt'; Applies = @('mars-registered', 'passphrase-secret') }
        @{ StepId = 'mars-policy'; Applies = @('mars-policy') }
        @{ StepId = 'mabs-protect'; Applies = @() }
        @{ StepId = 'defender-review'; Applies = @('defender-state') }
    )
    # The worlds whose overall is known: the case words per check, the steps in the plan, and the word that the contract gives.
    $script:OverallRow = @(
        @{ Name = 'every check passes'; Steps = @('arc-onboard', 'connectivity-validate', 'arc-gateway-create', 'mars-install', 'mars-register', 'mars-policy', 'defender-review'); Case = @{}; Overall = 'pass' }
        @{ Name = 'one check fails and the rest pass'; Steps = @('arc-onboard', 'mars-install'); Case = @{ 'mars-installed' = 'missing' }; Overall = 'fail' }
        @{ Name = 'a failure and an unavailable check that is not manual'; Steps = @('arc-onboard', 'mars-install'); Case = @{ 'mars-installed' = 'missing'; 'arc-connected' = 'unavailable' }; Overall = 'fail' }
        @{ Name = 'a failure and a pending manual step'; Steps = @('mars-install', 'mars-policy'); Case = @{ 'mars-installed' = 'missing'; 'mars-policy' = 'absent' }; Overall = 'fail' }
        @{ Name = 'only a pending manual step is unavailable'; Steps = @('mars-install', 'mars-register', 'mars-policy'); Case = @{ 'mars-registered' = 'registered' }; Overall = 'partial' }
        @{ Name = 'two pending manual steps'; Steps = @('mars-policy', 'defender-review'); Case = @{ 'mars-policy' = 'absent'; 'defender-state' = 'free' }; Overall = 'partial' }
        @{ Name = 'a pending manual step and an unavailable check that is not manual'; Steps = @('mars-policy', 'arc-onboard'); Case = @{ 'mars-policy' = 'absent'; 'arc-connected' = 'unavailable' }; Overall = 'incomplete' }
        @{ Name = 'one unavailable check that is not manual and the rest pass'; Steps = @('arc-onboard', 'mars-install'); Case = @{ 'arc-connected' = 'unavailable' }; Overall = 'incomplete' }
        @{ Name = 'no check applies'; Steps = @('mabs-protect', 'provider-register'); Case = @{}; Overall = 'incomplete' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ConnectInstall.Support.ps1')
    $script:CheckId = @('arc-connected', 'arc-gateway', 'endpoints', 'mars-installed', 'mars-registered', 'passphrase-secret', 'mars-policy', 'defender-state')

    # The public report contract says what overall is; this is that rule, independent of the module.
    function Get-ExpectedOverall {
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check)
        $state = @($Check | ForEach-Object { $_.state })
        if ($state -ccontains 'fail') { return 'fail' }
        if (@($state | Where-Object { $_ -cne 'not-applicable' }).Count -eq 0) { return 'incomplete' }
        if (@($Check | Where-Object { $_.state -ceq 'unavailable' -and $_.reason -cne 'manual-steps' }).Count -gt 0) { return 'incomplete' }
        if (@($Check | Where-Object { $_.state -ceq 'unavailable' }).Count -gt 0) { return 'partial' }
        'pass'
    }

    function Get-Check {
        param([Parameter(Mandatory)][object]$Report, [Parameter(Mandatory)][string]$Id)
        @($Report.checks | Where-Object { $_.id -ceq $Id })[0]
    }

    # Scripts every probe as the case word of its check; the words of the checks that a test does not name are the passing ones.
    function Set-VerifyWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([hashtable]$Case = @{})
        $world = @{ 'arc-connected' = 'connected'; 'endpoints' = 'ok'; 'arc-gateway' = 'succeeded'; 'mars-installed' = 'installed'; 'mars-registered' = 'encrypted'; 'passphrase-secret' = 'present'; 'mars-policy' = 'present'; 'defender-state' = 'standard' }
        foreach ($key in $Case.Keys) { $world[$key] = $Case[$key] }
        $script:World = $world
        Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
        Set-SeamAnswer 'Get-ConnectAgentShow' {
            switch -CaseSensitive ($script:World['arc-connected']) {
                'connected' { [pscustomobject]@{ Available = $true; Status = 'Connected' } }
                'disconnected' { [pscustomobject]@{ Available = $true; Status = 'Disconnected' } }
                'unavailable' { [pscustomobject]@{ Available = $false; Status = '' } }
                default { throw 'the probe failed' }
            }
        }
        Set-SeamAnswer 'Get-ConnectAgentCheck' {
            switch -CaseSensitive ($script:World['endpoints']) {
                'ok' { [pscustomobject]@{ Available = $true; Total = 7; Unreachable = 0 } }
                'blocked' { [pscustomobject]@{ Available = $true; Total = 7; Unreachable = 2 } }
                'unavailable' { [pscustomobject]@{ Available = $false; Total = 0; Unreachable = 0 } }
                default { throw 'the probe failed' }
            }
        }
        Set-SeamAnswer 'Get-ConnectGatewayState' {
            switch -CaseSensitive ($script:World['arc-gateway']) {
                'succeeded' { [pscustomobject]@{ Exists = $true; Provisioning = 'Succeeded'; Id = $script:GatewayId } }
                'missing' { [pscustomobject]@{ Exists = $false; Provisioning = ''; Id = $script:GatewayId } }
                'failed' { [pscustomobject]@{ Exists = $true; Provisioning = 'Failed'; Id = $script:GatewayId } }
                'canceled' { [pscustomobject]@{ Exists = $true; Provisioning = 'Canceled'; Id = $script:GatewayId } }
                'creating' { [pscustomobject]@{ Exists = $true; Provisioning = 'Creating'; Id = $script:GatewayId } }
                'no-access' { [pscustomobject]@{ Exists = $false; Provisioning = 'no-access'; Id = $script:GatewayId } }
                'error' { [pscustomobject]@{ Exists = $false; Provisioning = 'error'; Id = $script:GatewayId } }
                default { throw 'the probe failed' }
            }
        }
        Set-SeamAnswer 'Get-ConnectSecretAttribute' {
            $word = $script:World['passphrase-secret']
            if ($word -ceq 'throws') { throw 'the probe failed' }
            $word
        }
        Set-SeamAnswer 'Get-ConnectDefenderTier' {
            switch -CaseSensitive ($script:World['defender-state']) {
                'standard' { 'Standard' }
                'standard-lower' { 'standard' }
                'free' { 'Free' }
                'no-access' { 'no-access' }
                'unknown' { '' }
                default { throw 'the probe failed' }
            }
        }
        Set-SeamAnswer 'Get-ConnectMarsState' {
            if ($script:World['mars-installed'] -ceq 'throws' -or $script:World['mars-registered'] -ceq 'throws' -or $script:World['mars-policy'] -ceq 'throws') { throw 'the probe failed' }
            $installed = switch -CaseSensitive ($script:World['mars-installed']) { 'installed' { $true } 'missing' { $false } default { $null } }
            $registered = $null
            $encrypted = $null
            switch -CaseSensitive ($script:World['mars-registered']) {
                'encrypted' { $registered = $true; $encrypted = $true }
                'registered' { $registered = $true; $encrypted = $false }
                'registered-unknown' { $registered = $true; $encrypted = $null }
                'unregistered' { $registered = $false; $encrypted = $false }
                default { }
            }
            $policy = switch -CaseSensitive ($script:World['mars-policy']) { 'present' { $true } 'absent' { $false } default { $null } }
            Get-MarsState -Installed $installed -Registered $registered -EncryptionDone $encrypted -PolicyPresent $policy
        }
    }

    function Invoke-Verify {
        param([Parameter(Mandatory)][string]$Path)
        $arguments = @{ PlanPath = $Path }
        Get-RunAnswer (Invoke-InstallCapture { Test-ConnectInstall @arguments })
    }
}

AfterAll { Exit-InstallSupport }

Describe 'Test-ConnectInstall: the checks' {
    BeforeAll {
        Register-InstallSeam
        $script:Rest = New-InstallRest
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
        New-World
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a probe was reached that the test did not script: ' + ($script:Unscripted -join ', '))
    }

    It 'gives the state <State> and the reason ''<Reason>'' to <Check> in the case <Case>, whatever the other checks say' -ForEach $script:CaseRow {
        $path = New-PlanFile -Step $Steps -Option $script:Option
        Set-VerifyWorld -Case @{ $Check = $Case }
        $report = Invoke-Verify $path
        $check = Get-Check $report $Check
        $check.state | Should -BeExactly $State
        $check.reason | Should -BeExactly $Reason
        $check.reason | Should -BeOfType [string] -Because 'a reason is a text, never null'
    }

    It 'applies exactly the checks that the step <StepId> makes apply, marks the others not-applicable with not-in-plan, and probes only what applies' -ForEach $script:StepRow {
        $path = New-PlanFile -Step $StepId -Option $script:Option
        Set-VerifyWorld
        $report = Invoke-Verify $path
        ($report.checks | ForEach-Object { $_.id }) -join ',' | Should -BeExactly ($script:CheckId -join ',')
        foreach ($check in $report.checks) {
            if ($check.id -cin $Applies) { $check.state | Should -Not -BeExactly 'not-applicable' -Because $check.id }
            else {
                $check.state | Should -BeExactly 'not-applicable' -Because $check.id
                $check.reason | Should -BeExactly 'not-in-plan'
            }
        }
        $probe = @{ 'arc-connected' = 'Get-ConnectAgentShow'; 'endpoints' = 'Get-ConnectAgentCheck'; 'arc-gateway' = 'Get-ConnectGatewayState'; 'passphrase-secret' = 'Get-ConnectSecretAttribute'; 'defender-state' = 'Get-ConnectDefenderTier' }
        foreach ($id in $probe.Keys) { if ($id -cnotin $Applies) { @(Get-SeamCall $probe[$id]).Count | Should -Be 0 -Because "$id is not in the plan, so its probe is not run" } }
        if (@($Applies | Where-Object { $_ -cin @('mars-installed', 'mars-registered', 'mars-policy') }).Count -eq 0) { @(Get-SeamCall 'Get-ConnectMarsState').Count | Should -Be 0 }
    }

    It 'reads the state of the MARS agent once for the three checks that need it' {
        $path = New-PlanFile -Step 'mars-install', 'mars-register', 'mars-policy' -Option $script:Option
        Set-VerifyWorld
        $null = Invoke-Verify $path
        @(Get-SeamCall 'Get-ConnectMarsState').Count | Should -Be 1
    }

    It 'gives overall <Overall> for the world <Name>, which is what the contract says of the checks that came out' -ForEach $script:OverallRow {
        $path = New-PlanFile -Step $Steps -Option $script:Option
        Set-VerifyWorld -Case $Case
        $report = Invoke-Verify $path
        $report.overall | Should -BeExactly $Overall
        $report.overall | Should -BeExactly (Get-ExpectedOverall -Check $report.checks)
    }

    It 'is incomplete, never pass, when no check applies' {
        $path = New-PlanFile -Step 'mabs-protect' -Option $script:Option
        Set-VerifyWorld
        $report = Invoke-Verify $path
        $report.overall | Should -BeExactly 'incomplete'
        @($report.checks | Where-Object { $_.state -ceq 'pass' }).Count | Should -Be 0
        $script:Log.Count | Should -Be 0 -Because 'a plan with nothing to verify probes nothing'
    }

    It 'answers exactly planId, checks and overall, and a check of exactly id, state and reason, and validates against the schema' {
        $path = New-PlanFile -Step 'arc-onboard', 'mars-register' -Option $script:Option -PlanId 'plan-20260101-0007'
        Set-VerifyWorld -Case @{ 'mars-registered' = 'registered' }
        $report = Invoke-Verify $path
        ($report.PSObject.Properties.Name -join ',') | Should -BeExactly 'planId,checks,overall'
        $report.planId | Should -BeExactly 'plan-20260101-0007'
        @($report.checks).Count | Should -Be 8
        foreach ($check in $report.checks) { ($check.PSObject.Properties.Name -join ',') | Should -BeExactly 'id,state,reason' }
        (Test-Json -Json (ConvertTo-Json -InputObject $report -Depth 6 -Compress) -SchemaFile $script:ReportSchemaPath) | Should -BeTrue
        $report.overall | Should -BeExactly 'partial'
        (Get-Check $report 'mars-registered').reason | Should -BeExactly 'manual-steps' -Because 'the reason of partial is carried by the check, with no member of its own'
    }

    It 'turns a probe that throws into unavailable(engine-error), and a configuration error into unavailable(customer-config), and never into pass or an exception' {
        $path = New-PlanFile -Step 'arc-onboard' -Option $script:Option
        Set-VerifyWorld
        Set-SeamAnswer 'Get-ConnectAgentShow' { throw 'the probe failed' }
        $report = Invoke-Verify $path
        (Get-Check $report 'arc-connected').state | Should -BeExactly 'unavailable'
        (Get-Check $report 'arc-connected').reason | Should -BeExactly 'engine-error'
        Reset-InstallState
        Set-VerifyWorld
        Set-SeamAnswer 'Get-ConnectAgentShow' { throw (InModuleScope -ModuleName ConnectInstall -ScriptBlock { Get-ConnectErrorRecord -Id 'ConnectConfigError' -Message 'fixed text' }) }
        $report = Invoke-Verify $path
        (Get-Check $report 'arc-connected').reason | Should -BeExactly 'customer-config'
        $report.overall | Should -BeExactly 'incomplete'
    }

    It 'is unavailable(customer-config) for the checks that need an option that the plan does not carry, and probes nothing for them' {
        $gateway = New-PlanFile -Step 'arc-gateway-create' -Option (Get-InstallOption -Remove @('gatewayName'))
        $vault = New-PlanFile -Step 'mars-register' -Option (Get-InstallOption -Remove @('keyVaultName'))
        $secret = New-PlanFile -Step 'mars-register' -Option (Get-InstallOption -Remove @('encryptionSecretName'))
        Set-VerifyWorld
        (Get-Check (Invoke-Verify $gateway) 'arc-gateway').reason | Should -BeExactly 'customer-config'
        (Get-Check (Invoke-Verify $vault) 'passphrase-secret').reason | Should -BeExactly 'customer-config'
        (Get-Check (Invoke-Verify $secret) 'passphrase-secret').reason | Should -BeExactly 'customer-config'
        @(Get-SeamCall 'Get-ConnectGatewayState').Count | Should -Be 0
        @(Get-SeamCall 'Get-ConnectSecretAttribute').Count | Should -Be 0
    }

    It 'refuses a plan that is not an existing file, that holds a secret or that breaks the schema, before any probe' {
        (Get-Failure { Test-ConnectInstall -PlanPath '' }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        (Get-Failure { Test-ConnectInstall -PlanPath (Join-Path $TestDrive 'missing.json') }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $option = Get-InstallOption
        $option['clientSecret'] = New-ConnectCanary -Kind 'account-key'
        (Get-Failure { Test-ConnectInstall -PlanPath (New-PlanFile -Step 'arc-onboard' -Option $option) }).FullyQualifiedErrorId | Should -BeExactly 'ConnectSecretError'
        (Get-Failure { Test-ConnectInstall -PlanPath (New-PlanFile -Step 'mars-policy', 'mars-policy') }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $script:Log.Count | Should -Be 0
    }

    It 'needs no hash and no approval, because it changes nothing' {
        $path = New-PlanFile -Step 'arc-onboard' -Option $script:Option
        Set-VerifyWorld
        (Get-Command -Name Test-ConnectInstall).Parameters.Keys | Should -Not -Contain 'ApprovedPlanSha256'
        (Invoke-Verify $path).overall | Should -BeExactly 'pass'
    }
}

Describe 'Test-ConnectInstall: over the real Azure door' {
    BeforeAll {
        Register-InstallSeam -Real 'Get-ConnectGatewayState', 'Get-ConnectSecretAttribute', 'Get-ConnectDefenderTier'
        $script:Rest = New-InstallRest
        $script:KeyVaultVersion = InModuleScope -ModuleName ConnectInstall -ScriptBlock { Get-ConnectApiVersion -Service keyvaultdata }
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
        New-World
        $script:Path = New-PlanFile -Step 'arc-gateway-create', 'mars-register', 'defender-review' -Option $script:Option
        Set-VerifyWorld
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState }
        Add-InstallRoute -Mock $script:Rest -PathPattern 'gateways/gw-synthetic' -Body @{ properties = @{ provisioningState = 'Succeeded' } }
        Add-InstallRoute -Mock $script:Rest -PathPattern 'pricings/VirtualMachines' -Body @{ properties = @{ pricingTier = 'Standard' } }
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a probe was reached that the test did not script: ' + ($script:Unscripted -join ', '))
    }

    It 'reads the passphrase secret by its versions only, never its value, and builds the context once for the three checks that need Azure' {
        $canary = New-ConnectCanary -Kind 'jwt'
        $unique = [regex]::Match($canary, '[0-9a-f]{20,}').Value
        Add-InstallRoute -Mock $script:Rest -PathPattern 'secrets/mars-passphrase/versions' -Body @{ value = @(@{ id = 'https://kv-synthetic.vault.azure.net/secrets/mars-passphrase/version1'; value = $canary; attributes = @{ enabled = $true } }) }
        $run = Invoke-InstallCapture { Test-ConnectInstall -PlanPath $script:Path }
        $report = Get-RunAnswer $run
        $report.overall | Should -BeExactly 'pass'
        $call = @(Get-ConnectMockCall -Mock $script:Rest)
        $call.Count | Should -Be 3
        $vault = @($call | Where-Object { $_.Url -like 'https://kv-synthetic.vault.azure.net/*' })
        $vault.Count | Should -Be 1
        $vault[0].Method | Should -BeExactly 'GET'
        $vault[0].Url | Should -BeExactly ('https://kv-synthetic.vault.azure.net/secrets/mars-passphrase/versions?api-version=' + $script:KeyVaultVersion)
        $vault[0].Resource | Should -BeExactly 'https://vault.azure.net'
        Assert-NoWriteCall -Mock $script:Rest
        ($run.Text -join "`n") | Should -Not -Match $unique
        @($script:Log | Where-Object { $_ -ceq 'Resolve-TwinContext' }).Count | Should -Be 1
        @(Get-SeamCall 'Get-ConnectSignedInSubscription').Count | Should -Be 1
    }

    It 'is unavailable(customer-config) for the three checks when there is no sign-in, builds no context, and still answers the others' {
        Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $null }
        $report = Invoke-Verify $script:Path
        foreach ($id in @('arc-gateway', 'passphrase-secret', 'defender-state')) {
            (Get-Check $report $id).state | Should -BeExactly 'unavailable' -Because $id
            (Get-Check $report $id).reason | Should -BeExactly 'customer-config' -Because $id
        }
        (Get-Check $report 'mars-registered').state | Should -BeExactly 'pass'
        $report.overall | Should -BeExactly 'incomplete'
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
        @($script:Log | Where-Object { $_ -ceq 'Resolve-TwinContext' }).Count | Should -Be 0
    }

    It 'maps a refusal by Azure to role or key-access and a failure to engine-error, and writes nothing' {
        Reset-InstallRest -Mock $script:Rest
        Add-InstallRoute -Mock $script:Rest -PathPattern 'gateways/gw-synthetic' -Status 403 -Code 'AuthorizationFailed'
        Add-InstallRoute -Mock $script:Rest -PathPattern 'pricings/VirtualMachines' -Status 403 -Code 'AuthorizationFailed'
        Add-InstallRoute -Mock $script:Rest -PathPattern 'secrets/mars-passphrase/versions' -Status 403 -Code 'Forbidden'
        $report = Invoke-Verify $script:Path
        (Get-Check $report 'arc-gateway').reason | Should -BeExactly 'role'
        (Get-Check $report 'defender-state').reason | Should -BeExactly 'role'
        (Get-Check $report 'passphrase-secret').reason | Should -BeExactly 'key-access'
        Reset-InstallRest -Mock $script:Rest
        Add-InstallRoute -Mock $script:Rest -PathPattern 'gateways/gw-synthetic' -Status 500 -Code 'InternalServerError'
        Add-InstallRoute -Mock $script:Rest -PathPattern 'pricings/VirtualMachines' -Status 500 -Code 'InternalServerError'
        Add-InstallRoute -Mock $script:Rest -PathPattern 'secrets/mars-passphrase/versions' -Status 500 -Code 'InternalServerError'
        $report = Invoke-Verify $script:Path
        foreach ($id in @('arc-gateway', 'defender-state', 'passphrase-secret')) { (Get-Check $report $id).reason | Should -BeExactly 'engine-error' -Because $id }
        Assert-NoWriteCall -Mock $script:Rest
    }

    It 'reads the gateway from its own address and does not take a gateway of the wrong state for a pass' {
        Add-InstallRoute -Mock $script:Rest -PathPattern 'secrets/mars-passphrase/versions' -Body @{ value = @(@{ attributes = @{ enabled = $true } }) }
        Reset-InstallRest -Mock $script:Rest
        Add-InstallRoute -Mock $script:Rest -PathPattern 'secrets/mars-passphrase/versions' -Body @{ value = @(@{ attributes = @{ enabled = $true } }) }
        Add-InstallRoute -Mock $script:Rest -PathPattern 'pricings/VirtualMachines' -Body @{ properties = @{ pricingTier = 'Standard' } }
        Add-InstallRoute -Mock $script:Rest -PathPattern 'gateways/gw-synthetic' -Body @{ properties = @{ provisioningState = 'Creating' } }
        $report = Invoke-Verify $script:Path
        (Get-Check $report 'arc-gateway').state | Should -BeExactly 'unavailable'
        (Get-Check $report 'arc-gateway').reason | Should -BeExactly 'engine-error'
        $gatewayCall = @(Get-ConnectMockCall -Mock $script:Rest | Where-Object { $_.Url -like '*/gateways/*' })
        $gatewayCall.Count | Should -Be 1
        $gatewayCall[0].Url | Should -BeExactly ('/subscriptions/{0}/resourceGroups/rg-synthetic/providers/Microsoft.HybridCompute/gateways/gw-synthetic?api-version={1}' -f $script:Sub, (Get-ConnectApiVersion -Service 'hybridcompute'))
    }
}
