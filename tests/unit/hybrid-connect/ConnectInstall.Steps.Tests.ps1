#Requires -Version 7.4
#Requires -Modules Pester

# Forge Connect install and verify tests, part 3: how a run applies the steps of a plan, and the steps that make no secret handling of their own (the Arc steps, the
# connectivity check, the MARS installer and the manual steps). Every step runs its pre-check first and a satisfied step is skip-satisfied; a run stops at
# the first step that fails or is blocked; -RunsOn host or control runs only that side and reports the other steps deferred; arc-onboard signs in with a device code or
# the Azure CLI and refuses a service-principal secret; the gateway is created through the one Azure door, polled to a terminal state and attached by the recorded path;
# mars-install runs the installer only from the supplied path and only when its Authenticode signer is the signer that the plan carries.
# Every effect is a seam that ConnectInstall.Support.ps1 mocks; a seam that a test did not script is recorded and fails the test. Nothing here reaches Azure.

BeforeDiscovery {
    $script:AuthRow = @(
        @{ Method = 'device-code'; Flag = '--use-device-code' }
        @{ Method = 'azcli'; Flag = '--use-azcli' }
        @{ Method = ''; Flag = '--use-device-code' }
    )
    $script:SignerRow = @(
        @{ Case = 'a valid signature of another signer'; Status = 'Valid'; Subject = 'CN=Another Signer'; Thumbprint = ''; Signer = 'CN=Synthetic Signer' }
        @{ Case = 'a subject in another letter case'; Status = 'Valid'; Subject = 'cn=synthetic signer'; Thumbprint = ''; Signer = 'CN=Synthetic Signer' }
        @{ Case = 'a subject with a trailing space'; Status = 'Valid'; Subject = 'CN=Synthetic Signer '; Thumbprint = ''; Signer = 'CN=Synthetic Signer' }
        @{ Case = 'a subject with an invisible character'; Status = 'Valid'; Subject = ('CN=Synthetic' + [char]0x200B + ' Signer'); Thumbprint = ''; Signer = 'CN=Synthetic Signer' }
        @{ Case = 'an unsigned file'; Status = 'NotSigned'; Subject = ''; Thumbprint = ''; Signer = 'CN=Synthetic Signer' }
        @{ Case = 'a signature whose hash does not match, with the right subject'; Status = 'HashMismatch'; Subject = 'CN=Synthetic Signer'; Thumbprint = ''; Signer = 'CN=Synthetic Signer' }
        @{ Case = 'an untrusted signature with the right subject'; Status = 'NotTrusted'; Subject = 'CN=Synthetic Signer'; Thumbprint = ''; Signer = 'CN=Synthetic Signer' }
        @{ Case = 'an unknown error with the right subject'; Status = 'UnknownError'; Subject = 'CN=Synthetic Signer'; Thumbprint = ''; Signer = 'CN=Synthetic Signer' }
        @{ Case = 'a host that cannot check a signature'; Status = 'NotSupported'; Subject = ''; Thumbprint = ''; Signer = 'CN=Synthetic Signer' }
        @{ Case = 'a thumbprint that differs by one digit'; Status = 'Valid'; Subject = 'CN=x'; Thumbprint = ('AB' * 19) + 'AC'; Signer = ('AB' * 20) }
    )
    $script:TrustedRow = @(
        @{ Case = 'the subject of the signer'; Subject = 'CN=Synthetic Signer'; Thumbprint = ''; Signer = 'CN=Synthetic Signer' }
        @{ Case = 'the thumbprint of the signer in upper case'; Subject = 'CN=x'; Thumbprint = ('AB' * 20); Signer = ('AB' * 20) }
        @{ Case = 'the thumbprint of the signer given in lower case'; Subject = 'CN=x'; Thumbprint = ('AB' * 20); Signer = ('ab' * 20) }
    )
    $script:ManualRow = @(
        @{ StepId = 'provider-register' }
        @{ StepId = 'mabs-protect' }
    )
    $script:FailedGatewayRow = @(
        @{ Word = 'Failed' }
        @{ Word = 'Canceled' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ConnectInstall.Support.ps1')
}

AfterAll { Exit-InstallSupport }

Describe 'Invoke-ConnectInstall: a run' {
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
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', '))
    }

    It 'runs the steps in plan order and answers the plan, its hash, the mode, the side, the outcome and one row for each step' {
        $path = New-PlanFile -Step 'arc-onboard', 'connectivity-validate', 'mars-policy' -Option $script:Option
        Set-SeamAnswer 'Get-ConnectAgentShow' { [pscustomobject]@{ Available = $true; Status = 'Disconnected' } }
        Set-SeamAnswer 'Invoke-ConnectNative' { New-NativeResult }
        Set-SeamAnswer 'Get-ConnectAgentCheck' { [pscustomobject]@{ Available = $true; Total = 2; Unreachable = 0 } }
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -PolicyPresent $false }
        $answer = Get-RunAnswer (Invoke-Apply $path)
        $answer.planId | Should -BeExactly 'plan-20260101-0001'
        $answer.planSha256 | Should -BeExactly (Get-PlanHashOf $path)
        $answer.mode | Should -BeExactly 'apply'
        $answer.runsOn | Should -BeExactly 'all'
        $answer.stoppedAt | Should -BeExactly ''
        $answer.outcome | Should -BeExactly 'partial' -Because 'a manual step is pending'
        ($answer.steps | ForEach-Object { $_.id }) -join ',' | Should -BeExactly 'arc-onboard,connectivity-validate,mars-policy'
        ($answer.steps | ForEach-Object { $_.outcome }) -join ',' | Should -BeExactly 'done,done,manual-pending'
        ($answer.steps | ForEach-Object { $_.kind }) -join ',' | Should -BeExactly 'automated,automated,manual-guided'
        ($answer.steps | ForEach-Object { $_.runsOn }) -join ',' | Should -BeExactly 'host,host,host'
        ($answer.steps | ForEach-Object { $_.reason }) -join ',' | Should -BeExactly ',,manual-steps'
    }

    It 'is done when every step is done or skip-satisfied' {
        $path = New-PlanFile -Step 'arc-onboard', 'connectivity-validate', 'mars-policy' -Option $script:Option
        Set-SeamAnswer 'Get-ConnectAgentShow' { [pscustomobject]@{ Available = $true; Status = 'Connected' } }
        Set-SeamAnswer 'Get-ConnectAgentCheck' { [pscustomobject]@{ Available = $true; Total = 2; Unreachable = 0 } }
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState }
        $answer = Get-RunAnswer (Invoke-Apply $path)
        ($answer.steps | ForEach-Object { $_.outcome }) -join ',' | Should -BeExactly 'skip-satisfied,done,skip-satisfied'
        $answer.outcome | Should -BeExactly 'done'
    }

    It 'stops at the first step that fails: the later steps make no call, are not in the answer, and stoppedAt names the step' {
        $path = New-PlanFile -Step 'arc-onboard', 'connectivity-validate', 'mars-policy' -Option $script:Option
        Set-SeamAnswer 'Get-ConnectAgentShow' { [pscustomobject]@{ Available = $true; Status = 'Disconnected' } }
        Set-SeamAnswer 'Invoke-ConnectNative' { New-NativeResult -ExitCode 1 }
        $answer = Get-RunAnswer (Invoke-Apply $path)
        $answer.outcome | Should -BeExactly 'failed'
        $answer.stoppedAt | Should -BeExactly 'arc-onboard'
        @($answer.steps).Count | Should -Be 1
        (Get-InstallRow $answer 'arc-onboard').outcome | Should -BeExactly 'failed'
        @(Get-SeamCall 'Get-ConnectAgentCheck').Count | Should -Be 0
        @(Get-SeamCall 'Get-ConnectMarsState').Count | Should -Be 0
    }

    It 'stops at a step that the plan marks blocked, names it, and the steps after it make no call' {
        $path = New-PlanFile -Step 'connectivity-validate', 'mars-install', 'mars-policy' -Option $script:Option -Status @{ 'mars-install' = 'blocked' }
        Set-SeamAnswer 'Get-ConnectAgentCheck' { [pscustomobject]@{ Available = $true; Total = 1; Unreachable = 0 } }
        $answer = Get-RunAnswer (Invoke-Apply $path)
        $answer.outcome | Should -BeExactly 'blocked'
        $answer.stoppedAt | Should -BeExactly 'mars-install'
        ($answer.steps | ForEach-Object { $_.outcome }) -join ',' | Should -BeExactly 'done,blocked'
        (Get-InstallRow $answer 'mars-install').reason | Should -BeExactly 'customer-config'
        @(Get-SeamCall 'Get-ConnectMarsState').Count | Should -Be 0
        @(Get-SeamCall 'Get-ConnectInstallerSignature').Count | Should -Be 0
    }

    It 'blocks a step whose options are missing even when the plan says planned, and runs no pre-check of it' {
        $path = New-PlanFile -Step 'mars-install', 'mars-policy' -Option (Get-InstallOption -Remove @('installerSigner'))
        $answer = Get-RunAnswer (Invoke-Apply $path)
        $answer.outcome | Should -BeExactly 'blocked'
        $answer.stoppedAt | Should -BeExactly 'mars-install'
        (Get-InstallRow $answer 'mars-install').reason | Should -BeExactly 'customer-config'
        $script:Log.Count | Should -Be 0
    }

    It 'prints the instructions of a manual step on the information stream, ends it manual-pending and does not stop the run' {
        $path = New-PlanFile -Step 'mars-policy', 'arc-onboard' -Option $script:Option
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -PolicyPresent $false }
        Set-SeamAnswer 'Get-ConnectAgentShow' { [pscustomobject]@{ Available = $true; Status = 'Connected' } }
        $run = Invoke-Apply $path
        $answer = Get-RunAnswer $run
        ($answer.steps | ForEach-Object { $_.outcome }) -join ',' | Should -BeExactly 'manual-pending,skip-satisfied'
        $answer.outcome | Should -BeExactly 'partial'
        $answer.stoppedAt | Should -BeExactly ''
        ($run.Text -join "`n") | Should -Match 'mars-policy: do mars-policy'
    }

    It 'skips a step that the plan marks skip-satisfied without a call' {
        $path = New-PlanFile -Step 'arc-onboard', 'mars-policy' -Option $script:Option -Status @{ 'arc-onboard' = 'skip-satisfied' }
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState }
        $answer = Get-RunAnswer (Invoke-Apply $path)
        ($answer.steps | ForEach-Object { $_.outcome }) -join ',' | Should -BeExactly 'skip-satisfied,skip-satisfied'
        @(Get-SeamCall 'Get-ConnectAgentShow').Count | Should -Be 0
    }

    It 'with -RunsOn host runs the steps of the host and defers the steps of the control side without a call, and the other way round' {
        $path = New-PlanFile -Step 'arc-onboard', 'arc-gateway-create', 'mars-policy', 'defender-review' -Option $script:Option
        Set-SeamAnswer 'Get-ConnectAgentShow' { [pscustomobject]@{ Available = $true; Status = 'Connected' } }
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState }
        $hostRun = Get-RunAnswer (Invoke-Apply $path -RunsOn 'host')
        ($hostRun.steps | ForEach-Object { $_.outcome }) -join ',' | Should -BeExactly 'skip-satisfied,deferred,skip-satisfied,deferred'
        $hostRun.runsOn | Should -BeExactly 'host'
        $hostRun.outcome | Should -BeExactly 'partial' -Because 'half of the plan is deferred, so the run is not done'
        @(Get-SeamCall 'Get-ConnectGatewayState').Count | Should -Be 0
        @(Get-SeamCall 'Get-ConnectSignedInSubscription').Count | Should -Be 0
        @(Get-SeamCall 'Get-ConnectDefenderTier').Count | Should -Be 0
        Reset-InstallState
        Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
        Set-GatewayState -State @(New-GatewayState -Provisioning 'Succeeded')
        Set-SeamAnswer 'Get-ConnectDefenderTier' { 'Standard' }
        $controlRun = Get-RunAnswer (Invoke-Apply $path -RunsOn 'control')
        ($controlRun.steps | ForEach-Object { $_.outcome }) -join ',' | Should -BeExactly 'deferred,skip-satisfied,deferred,skip-satisfied'
        @(Get-SeamCall 'Get-ConnectAgentShow').Count | Should -Be 0
        @(Get-SeamCall 'Get-ConnectMarsState').Count | Should -Be 0
    }
}

Describe 'arc-onboard' {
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
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', '))
    }

    It 'is skip-satisfied for a machine that the agent shows as Connected, and runs nothing' {
        $path = New-PlanFile -Step 'arc-onboard' -Option $script:Option
        Set-SeamAnswer 'Get-ConnectAgentShow' { [pscustomobject]@{ Available = $true; Status = 'Connected' } }
        $answer = Get-RunAnswer (Invoke-Apply $path)
        (Get-InstallRow $answer 'arc-onboard').outcome | Should -BeExactly 'skip-satisfied'
        @(Get-SeamCall 'Invoke-ConnectNative').Count | Should -Be 0
        @(Get-SeamCall 'Get-ConnectSignedInSubscription').Count | Should -Be 0 -Because 'the host signs in by itself and the step never reads the sign-in of az'
    }

    It 'connects with exactly the arguments of the contract and <Flag> when the method is <Method>, interactively, and never passes a secret' -ForEach $script:AuthRow {
        $option = Get-InstallOption
        if ($Method.Length -eq 0) { $option.Remove('authMethod') } else { $option['authMethod'] = $Method }
        $path = New-PlanFile -Step 'arc-onboard' -Option $option
        Set-SeamAnswer 'Get-ConnectAgentShow' { [pscustomobject]@{ Available = $true; Status = 'Disconnected' } }
        Set-SeamAnswer 'Invoke-ConnectNative' { New-NativeResult }
        $answer = Get-RunAnswer (Invoke-Apply $path)
        (Get-InstallRow $answer 'arc-onboard').outcome | Should -BeExactly 'done'
        $call = @(Get-SeamCall 'Invoke-ConnectNative')
        $call.Count | Should -Be 1
        $call[0].Bound.FilePath | Should -BeExactly 'azcmagent'
        $call[0].Bound.Interactive | Should -BeTrue -Because 'a device code has to be read by the operator'
        $expected = @('connect', '--subscription-id', $option.subscriptionId, '--resource-group', $option.resourceGroup, '--tenant-id', $option.tenantId, '--location', $option.location, $Flag)
        ($call[0].Bound.Argument -join ' ') | Should -BeExactly ($expected -join ' ')
        ($call[0].Bound.Argument -join ' ') | Should -Not -Match '(?i)secret|token|password|principal|private-key|credential'
    }

    It 'runs azcmagent connect for a machine that shows <Status>, and not for one that shows exactly Connected' -ForEach @(
        @{ Status = 'Disconnected' }, @{ Status = 'Expired' }, @{ Status = 'connected' }, @{ Status = 'Connected ' }
    ) {
        $path = New-PlanFile -Step 'arc-onboard' -Option $script:Option
        $shown = [pscustomobject]@{ Available = $true; Status = $Status }
        Set-SeamAnswer 'Get-ConnectAgentShow' ({ $shown }.GetNewClosure())
        Set-SeamAnswer 'Invoke-ConnectNative' { New-NativeResult }
        $answer = Get-RunAnswer (Invoke-Apply $path)
        (Get-InstallRow $answer 'arc-onboard').outcome | Should -BeExactly 'done'
        @(Get-SeamCall 'Invoke-ConnectNative').Count | Should -Be 1
    }

    It 'treats a status that it cannot read as not connected, and fails with engine-error when azcmagent is missing or exits with an error' {
        $path = New-PlanFile -Step 'arc-onboard', 'connectivity-validate' -Option $script:Option
        foreach ($result in @((New-NativeResult -Missing), (New-NativeResult -ExitCode 1), (New-NativeResult -ExitCode 255))) {
            Reset-InstallState
            Set-SeamAnswer 'Get-ConnectAgentShow' { [pscustomobject]@{ Available = $false; Status = '' } }
            Set-SeamAnswer 'Invoke-ConnectNative' ({ $result }.GetNewClosure())
            $answer = Get-RunAnswer (Invoke-Apply $path)
            $answer.outcome | Should -BeExactly 'failed'
            $answer.stoppedAt | Should -BeExactly 'arc-onboard'
            (Get-InstallRow $answer 'arc-onboard').reason | Should -BeExactly 'engine-error'
            @(Get-SeamCall 'Get-ConnectAgentCheck').Count | Should -Be 0
        }
    }

    It 'refuses a plan that carries a service-principal secret before any call, and never asks for the sign-in of az' {
        $option = Get-InstallOption
        $option['servicePrincipalSecret'] = New-ConnectCanary -Kind 'account-key'
        $path = New-PlanFile -Step 'arc-onboard' -Option $option
        $run = Invoke-InstallCapture { Invoke-ConnectInstall -PlanPath $path -ApprovedPlanSha256 (Get-PlanHashOf $path) -Confirm:$false }
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectSecretError'
        $script:Log.Count | Should -Be 0
    }
}

Describe 'arc-gateway-create' {
    BeforeAll {
        Register-InstallSeam
        $script:Rest = New-InstallRest
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
        New-World
        $script:Path = New-PlanFile -Step 'arc-gateway-create', 'mars-policy' -Option $script:Option
        Set-SeamAnswer 'Wait-ConnectPoll' { }
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState }
        Add-InstallRoute -Mock $script:Rest -Method PUT -PathPattern 'gateways/gw-synthetic' -Body @{}
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', '))
    }

    It 'is skip-satisfied for a gateway that exists and has Succeeded, and writes nothing' {
        Set-GatewayState -State @(New-GatewayState -Provisioning 'Succeeded')
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'arc-gateway-create').outcome | Should -BeExactly 'skip-satisfied'
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
        @(Get-SeamCall 'Wait-ConnectPoll').Count | Should -Be 0
    }

    It 'creates the gateway with one PUT of the documented body to its address, then polls with a pause until Succeeded' {
        Set-GatewayState -State @((New-GatewayState -Exists $false), (New-GatewayState -Provisioning 'Creating'), (New-GatewayState -Provisioning 'Creating'), (New-GatewayState -Provisioning 'Succeeded'))
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'arc-gateway-create').outcome | Should -BeExactly 'done'
        $put = @(Get-ConnectMockCall -Mock $script:Rest -Method 'PUT')
        $put.Count | Should -Be 1
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 1
        $put[0].Url | Should -BeExactly ($script:GatewayId + '?api-version=' + (Get-ConnectApiVersion -Service 'hybridcompute'))
        $put[0].Resource | Should -BeExactly ''
        $body = $put[0].Body | ConvertFrom-Json -AsHashtable
        $body['location'] | Should -BeExactly $script:Option.location
        $body['properties']['gatewayType'] | Should -BeExactly 'Public'
        @($body['properties']['allowedFeatures']) | Should -Be @('*')
        @($body.Keys | Sort-Object) -join ',' | Should -BeExactly 'location,properties'
        $wait = @(Get-SeamCall 'Wait-ConnectPoll')
        $wait.Count | Should -Be 2
        foreach ($call in $wait) { $call.Bound.Second | Should -Be 10 }
    }

    It 'does not create a gateway that exists and is still Creating, and polls it to the end' {
        Set-GatewayState -State @((New-GatewayState -Provisioning 'Creating'), (New-GatewayState -Provisioning 'Creating'), (New-GatewayState -Provisioning 'Succeeded'))
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'arc-gateway-create').outcome | Should -BeExactly 'done'
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
    }

    It 'fails with provisioning-failed for a gateway that is <Word> before the step, and writes nothing' -ForEach $script:FailedGatewayRow {
        Set-GatewayState -State @(New-GatewayState -Provisioning $Word)
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'arc-gateway-create').reason | Should -BeExactly 'provisioning-failed'
        $answer.stoppedAt | Should -BeExactly 'arc-gateway-create'
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
    }

    It 'fails with provisioning-failed when the polls end in <Word>, and stops the run' -ForEach $script:FailedGatewayRow {
        Set-GatewayState -State @((New-GatewayState -Exists $false), (New-GatewayState -Provisioning 'Creating'), (New-GatewayState -Provisioning $Word))
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'arc-gateway-create').reason | Should -BeExactly 'provisioning-failed'
        $answer.outcome | Should -BeExactly 'failed'
        @($answer.steps).Count | Should -Be 1
    }

    It 'gives up after 36 reads of 10 seconds, with the reason timeout' {
        Set-GatewayState -State @((New-GatewayState -Exists $false), (New-GatewayState -Provisioning 'Creating'))
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'arc-gateway-create').reason | Should -BeExactly 'timeout'
        $wait = @(Get-SeamCall 'Wait-ConnectPoll')
        $wait.Count | Should -Be 36
        @($wait | Where-Object { $_.Bound.Second -ne 10 }).Count | Should -Be 0
        @(Get-SeamCall 'Get-ConnectGatewayState').Count | Should -Be 37 -Because 'one read before the PUT and 36 polls'
    }

    It 'fails with role for a read that Azure refuses and with engine-error for a read that fails, and writes nothing' {
        foreach ($case in @(@{ Word = 'no-access'; Reason = 'role' }, @{ Word = 'error'; Reason = 'engine-error' })) {
            Reset-InstallState
            Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
            Set-GatewayState -State @(New-GatewayState -Exists $false -Provisioning $case.Word)
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            (Get-InstallRow $answer 'arc-gateway-create').reason | Should -BeExactly $case.Reason
            @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
        }
    }

    It 'fails with role when the PUT is refused with 403, and with engine-error when it fails with 500, and does not poll' {
        foreach ($case in @(@{ Status = 403; Code = 'AuthorizationFailed'; Reason = 'role' }, @{ Status = 500; Code = 'InternalServerError'; Reason = 'engine-error' })) {
            Reset-InstallState
            Reset-InstallRest -Mock $script:Rest
            Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
            Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState }
            Add-InstallRoute -Mock $script:Rest -Method PUT -PathPattern 'gateways/gw-synthetic' -Status $case.Status -Code $case.Code
            Set-GatewayState -State @(New-GatewayState -Exists $false)
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            (Get-InstallRow $answer 'arc-gateway-create').reason | Should -BeExactly $case.Reason
            @(Get-SeamCall 'Get-ConnectGatewayState').Count | Should -Be 1
            @(Get-SeamCall 'Wait-ConnectPoll').Count | Should -Be 0
        }
    }

    It 'blocks the step when the gateway name is not set, and reads nothing' {
        $path = New-PlanFile -Step 'arc-gateway-create' -Option (Get-InstallOption -Remove @('gatewayName'))
        $answer = Get-RunAnswer (Invoke-Apply $path)
        (Get-InstallRow $answer 'arc-gateway-create').outcome | Should -BeExactly 'blocked'
        $script:Log.Count | Should -Be 0
    }
}

Describe 'arc-gateway-attach' {
    BeforeAll {
        Register-InstallSeam
        $script:Rest = New-InstallRest
        $script:Member = InModuleScope -ModuleName ConnectInstall -ScriptBlock { $script:MachineGatewayMember }
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
        New-World
        $script:Path = New-PlanFile -Step 'arc-gateway-attach' -Option $script:Option
        $script:MachineUri = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.HybridCompute/machines/{2}?api-version={3}' -f $script:Sub, $script:Option.resourceGroup, $script:Option.machineName, (Get-ConnectApiVersion -Service 'hybridcompute')
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', '))
    }

    It 'reads the machine at its address and is skip-satisfied when it already names the gateway, whatever the letter case of the id' {
        Set-GatewayState -State @(New-GatewayState -Provisioning 'Succeeded')
        Add-InstallRoute -Mock $script:Rest -PathPattern 'machines/host-synthetic' -Body @{ properties = @{ $script:Member = $script:GatewayId.ToUpperInvariant() } }
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'arc-gateway-attach').outcome | Should -BeExactly 'skip-satisfied'
        $call = @(Get-ConnectMockCall -Mock $script:Rest)
        $call.Count | Should -Be 1
        $call[0].Method | Should -BeExactly 'GET'
        $call[0].Url | Should -BeExactly $script:MachineUri
        @(Get-SeamCall 'Invoke-ConnectNative').Count | Should -Be 0
    }

    It 'attaches a machine that names no gateway or another one with az arcgateway settings update, with exactly the documented arguments, and is done' {
        foreach ($properties in @(@{}, @{ $script:Member = ($script:GatewayId + '-other') })) {
            Reset-InstallState
            Reset-InstallRest -Mock $script:Rest
            Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
            Set-GatewayState -State @(New-GatewayState -Provisioning 'Succeeded')
            Add-InstallRoute -Mock $script:Rest -PathPattern 'machines/host-synthetic' -Body @{ properties = $properties }
            Set-SeamAnswer 'Invoke-ConnectNative' { New-NativeResult }
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            (Get-InstallRow $answer 'arc-gateway-attach').outcome | Should -BeExactly 'done'
            $call = @(Get-SeamCall 'Invoke-ConnectNative')
            $call.Count | Should -Be 1
            $call[0].Bound.FilePath | Should -BeExactly 'az'
            $call[0].Bound.ContainsKey('Interactive') | Should -BeFalse -Because 'the output of az is read by the module and not shown'
            $expected = @('arcgateway', 'settings', 'update', '--resource-group', $script:Option.resourceGroup, '--subscription', $script:Sub, '--base-provider', 'Microsoft.HybridCompute', '--base-resource-type', 'machines', '--base-resource-name', $script:Option.machineName, '--gateway-resource-id', $script:GatewayId)
            ($call[0].Bound.Argument -join ' ') | Should -BeExactly ($expected -join ' ')
            Assert-NoWriteCall -Mock $script:Rest
        }
    }

    It 'fails with engine-error when az cannot update the setting, whether it is missing or exits with an error' {
        foreach ($result in @((New-NativeResult -Missing), (New-NativeResult -ExitCode 2))) {
            Reset-InstallState
            Reset-InstallRest -Mock $script:Rest
            Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
            Set-GatewayState -State @(New-GatewayState -Provisioning 'Succeeded')
            Add-InstallRoute -Mock $script:Rest -PathPattern 'machines/host-synthetic' -Body @{ properties = @{} }
            Set-SeamAnswer 'Invoke-ConnectNative' ({ $result }.GetNewClosure())
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            (Get-InstallRow $answer 'arc-gateway-attach').reason | Should -BeExactly 'engine-error'
        }
    }

    It 'fails with gateway-missing, gateway-not-ready, role or engine-error when the gateway is not usable, and reads no machine' {
        $case = @(
            @{ State = (New-GatewayState -Exists $false); Reason = 'gateway-missing' }
            @{ State = (New-GatewayState -Provisioning 'Creating'); Reason = 'gateway-not-ready' }
            @{ State = (New-GatewayState -Provisioning 'Failed'); Reason = 'gateway-not-ready' }
            @{ State = (New-GatewayState -Exists $false -Provisioning 'no-access'); Reason = 'role' }
            @{ State = (New-GatewayState -Exists $false -Provisioning 'error'); Reason = 'engine-error' }
        )
        foreach ($entry in $case) {
            Reset-InstallState
            Reset-InstallRest -Mock $script:Rest
            Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
            Set-GatewayState -State @($entry.State)
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            (Get-InstallRow $answer 'arc-gateway-attach').reason | Should -BeExactly $entry.Reason
            @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
        }
    }

    It 'fails with not-connected when the machine is not there, role when Azure refuses the read and engine-error otherwise, and runs no command' {
        foreach ($case in @(@{ Status = 404; Code = 'ResourceNotFound'; Reason = 'not-connected' }, @{ Status = 403; Code = 'AuthorizationFailed'; Reason = 'role' }, @{ Status = 503; Code = 'ServiceUnavailable'; Reason = 'engine-error' })) {
            Reset-InstallState
            Reset-InstallRest -Mock $script:Rest
            Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
            Set-GatewayState -State @(New-GatewayState -Provisioning 'Succeeded')
            Add-InstallRoute -Mock $script:Rest -PathPattern 'machines/host-synthetic' -Status $case.Status -Code $case.Code
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            (Get-InstallRow $answer 'arc-gateway-attach').reason | Should -BeExactly $case.Reason
            @(Get-SeamCall 'Invoke-ConnectNative').Count | Should -Be 0
        }
    }
}

Describe 'connectivity-validate' {
    BeforeAll { Register-InstallSeam }

    BeforeEach {
        Reset-InstallState
        New-World
        $script:Path = New-PlanFile -Step 'connectivity-validate', 'mars-policy' -Option $script:Option
    }

    AfterEach { @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', ')) }

    It 'is done when every endpoint is reachable, and always runs the check, because a check has nothing to skip' {
        Set-SeamAnswer 'Get-ConnectAgentCheck' { [pscustomobject]@{ Available = $true; Total = 7; Unreachable = 0 } }
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState }
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'connectivity-validate').outcome | Should -BeExactly 'done'
        @(Get-SeamCall 'Get-ConnectAgentCheck').Count | Should -Be 1
    }

    It 'fails with endpoint-unreachable when one endpoint is not reachable, and stops the run' {
        Set-SeamAnswer 'Get-ConnectAgentCheck' { [pscustomobject]@{ Available = $true; Total = 7; Unreachable = 1 } }
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'connectivity-validate').reason | Should -BeExactly 'endpoint-unreachable'
        $answer.stoppedAt | Should -BeExactly 'connectivity-validate'
    }

    It 'fails with engine-error when the check cannot be read, and never takes that for success' {
        Set-SeamAnswer 'Get-ConnectAgentCheck' { [pscustomobject]@{ Available = $false; Total = 0; Unreachable = 0 } }
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'connectivity-validate').outcome | Should -BeExactly 'failed'
        (Get-InstallRow $answer 'connectivity-validate').reason | Should -BeExactly 'engine-error'
    }
}

Describe 'mars-install' {
    BeforeAll { Register-InstallSeam }

    BeforeEach {
        Reset-InstallState
        New-World
        $script:Installer = New-InstallerFile
        $script:Option = Get-InstallOption -InstallerPath $script:Installer
        $script:Path = New-PlanFile -Step 'mars-install', 'mars-policy' -Option $script:Option
    }

    AfterEach { @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', ')) }

    It 'is skip-satisfied when the agent is installed, and checks no signature and runs nothing' {
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState }
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'mars-install').outcome | Should -BeExactly 'skip-satisfied'
        @(Get-SeamCall 'Get-ConnectInstallerSignature').Count | Should -Be 0
        @(Get-SeamCall 'Invoke-ConnectNative').Count | Should -Be 0
    }

    It 'fails with unsupported-host on a host that cannot run the agent, and with engine-error when it cannot tell' {
        foreach ($case in @(@{ State = (Get-MarsState -Supported $false -Installed $null); Reason = 'unsupported-host' }, @{ State = (Get-MarsState -Supported $null -Installed $null); Reason = 'engine-error' }, @{ State = (Get-MarsState -Supported $true -Installed $null); Reason = 'engine-error' })) {
            Reset-InstallState
            $state = $case.State
            Set-SeamAnswer 'Get-ConnectMarsState' ({ $state }.GetNewClosure())
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            (Get-InstallRow $answer 'mars-install').reason | Should -BeExactly $case.Reason
            @(Get-SeamCall 'Get-ConnectInstallerSignature').Count | Should -Be 0
            @(Get-SeamCall 'Invoke-ConnectNative').Count | Should -Be 0
        }
    }

    It 'runs the installer from the supplied path with /q, not interactively, when the signature is valid and is <Case>' -ForEach $script:TrustedRow {
        $option = Get-InstallOption -InstallerPath $script:Installer -Overwrite @{ installerSigner = $Signer }
        $path = New-PlanFile -Step 'mars-install' -Option $option
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -Installed $false }
        $signed = [pscustomobject]@{ Status = 'Valid'; Subject = $Subject; Thumbprint = $Thumbprint }
        Set-SeamAnswer 'Get-ConnectInstallerSignature' ({ $signed }.GetNewClosure())
        Set-SeamAnswer 'Invoke-ConnectNative' { New-NativeResult }
        $answer = Get-RunAnswer (Invoke-Apply $path)
        (Get-InstallRow $answer 'mars-install').outcome | Should -BeExactly 'done'
        $signature = @(Get-SeamCall 'Get-ConnectInstallerSignature')
        $signature.Count | Should -Be 1
        $signature[0].Bound.Path | Should -BeExactly $script:Installer
        $native = @(Get-SeamCall 'Invoke-ConnectNative')
        $native.Count | Should -Be 1
        $native[0].Bound.FilePath | Should -BeExactly $script:Installer
        ($native[0].Bound.Argument -join ' ') | Should -BeExactly '/q'
        $native[0].Bound.ContainsKey('Interactive') | Should -BeFalse -Because 'the installer runs silently and its output is read by the module'
    }

    It 'refuses <Case> with customer-config, runs nothing, says so to the owner and stops the run' -ForEach $script:SignerRow {
        $option = Get-InstallOption -InstallerPath $script:Installer -Overwrite @{ installerSigner = $Signer }
        $path = New-PlanFile -Step 'mars-install', 'mars-policy' -Option $option
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -Installed $false }
        $signed = [pscustomobject]@{ Status = $Status; Subject = $Subject; Thumbprint = $Thumbprint }
        Set-SeamAnswer 'Get-ConnectInstallerSignature' ({ $signed }.GetNewClosure())
        $run = Invoke-Apply $path
        $answer = Get-RunAnswer $run
        (Get-InstallRow $answer 'mars-install').outcome | Should -BeExactly 'failed'
        (Get-InstallRow $answer 'mars-install').reason | Should -BeExactly 'customer-config'
        $answer.stoppedAt | Should -BeExactly 'mars-install'
        @(Get-SeamCall 'Invoke-ConnectNative').Count | Should -Be 0 -Because 'an installer that is not trusted is never run'
        ($run.Text -join "`n") | Should -Match 'unsigned or is not signed by the signer'
    }

    It 'fails with customer-config when the installer path is not a file, and asks for no signature' {
        $option = Get-InstallOption -InstallerPath (Join-Path $TestDrive 'missing-installer.exe')
        $path = New-PlanFile -Step 'mars-install' -Option $option
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -Installed $false }
        $answer = Get-RunAnswer (Invoke-Apply $path)
        (Get-InstallRow $answer 'mars-install').reason | Should -BeExactly 'customer-config'
        @(Get-SeamCall 'Get-ConnectInstallerSignature').Count | Should -Be 0
    }

    It 'fails with engine-error when the installer is missing or exits with an error' {
        foreach ($result in @((New-NativeResult -Missing), (New-NativeResult -ExitCode 1603))) {
            Reset-InstallState
            Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -Installed $false }
            Set-SeamAnswer 'Get-ConnectInstallerSignature' { [pscustomobject]@{ Status = 'Valid'; Subject = 'CN=Synthetic Signer'; Thumbprint = '' } }
            Set-SeamAnswer 'Invoke-ConnectNative' ({ $result }.GetNewClosure())
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            (Get-InstallRow $answer 'mars-install').reason | Should -BeExactly 'engine-error'
        }
    }

    It 'is blocked, and runs nothing, when the plan carries no signer' {
        $path = New-PlanFile -Step 'mars-install' -Option (Get-InstallOption -InstallerPath $script:Installer -Remove @('installerSigner'))
        $answer = Get-RunAnswer (Invoke-Apply $path)
        (Get-InstallRow $answer 'mars-install').outcome | Should -BeExactly 'blocked'
        $script:Log.Count | Should -Be 0
    }
}

Describe 'the manual steps' {
    BeforeAll {
        Register-InstallSeam
        $script:Rest = New-InstallRest
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        New-World
    }

    AfterEach { @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', ')) }

    It 'prints the instructions of <StepId> and ends it manual-pending with the reason manual-steps, without any call' -ForEach $script:ManualRow {
        $path = New-PlanFile -Step $StepId -Option $script:Option
        $run = Invoke-Apply $path
        $answer = Get-RunAnswer $run
        (Get-InstallRow $answer $StepId).outcome | Should -BeExactly 'manual-pending'
        (Get-InstallRow $answer $StepId).reason | Should -BeExactly 'manual-steps'
        ($run.Text -join "`n") | Should -Match "${StepId}: do ${StepId}"
        $script:Log.Count | Should -Be 0
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
    }

    It 'is skip-satisfied for mars-policy when the policy is there, and manual-pending when it is not or cannot be read' {
        $path = New-PlanFile -Step 'mars-policy' -Option $script:Option
        foreach ($case in @(@{ Policy = $true; Outcome = 'skip-satisfied' }, @{ Policy = $false; Outcome = 'manual-pending' }, @{ Policy = $null; Outcome = 'manual-pending' })) {
            Reset-InstallState
            $marsState = Get-MarsState -PolicyPresent $case.Policy
            Set-SeamAnswer 'Get-ConnectMarsState' ({ $marsState }.GetNewClosure())
            $answer = Get-RunAnswer (Invoke-Apply $path)
            (Get-InstallRow $answer 'mars-policy').outcome | Should -BeExactly $case.Outcome
        }
    }

    It 'is skip-satisfied for defender-review when the plan is Standard, and manual-pending for anything else, and enables nothing' {
        $path = New-PlanFile -Step 'defender-review' -Option $script:Option
        foreach ($case in @(@{ Tier = 'Standard'; Outcome = 'skip-satisfied' }, @{ Tier = 'Free'; Outcome = 'manual-pending' }, @{ Tier = ''; Outcome = 'manual-pending' }, @{ Tier = 'no-access'; Outcome = 'manual-pending' }, @{ Tier = 'standard'; Outcome = 'manual-pending' })) {
            Reset-InstallState
            Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
            $tier = $case.Tier
            Set-SeamAnswer 'Get-ConnectDefenderTier' ({ $tier }.GetNewClosure())
            $answer = Get-RunAnswer (Invoke-Apply $path)
            (Get-InstallRow $answer 'defender-review').outcome | Should -BeExactly $case.Outcome
        }
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
    }
}
