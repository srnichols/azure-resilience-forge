#Requires -Version 7.4
#Requires -Modules Pester

# Forge Connect install and verify tests, part 2: the install plan and the approval gate. New-ConnectInstallPlan writes canonical JSON from a recommendation and the
# non-secret options; Get-ConnectPlanHash is the SHA-256 of its bytes; Invoke-ConnectInstall lists every step under -WhatIf and makes no call, and an apply needs the
# hash of the file. The tests are written from the public contract and data shapes, and nothing here
# reaches Azure or the machine: every effect of the module is a seam that ConnectInstall.Support.ps1 mocks, and a seam that a test did not script is recorded and
# fails the test. The plan files that are applied are written by the support file from the Shared Contract, not by the builder under test (the builder has its own
# tests, and a golden file that is written by hand). A secret-shaped sample is built at run time, never written as a literal.

BeforeDiscovery {
    $fixtureRoot = Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' 'fixtures' 'install'
    $refused = [System.IO.File]::ReadAllText((Join-Path $fixtureRoot 'recommendation' 'synthetic-recommendations-refused.json')) | ConvertFrom-Json -AsHashtable -Depth 20
    $script:RefusedRow = @($refused.Keys | Sort-Object | ForEach-Object { @{ CaseName = $_ } })
    $script:SecretOptionRow = @(
        'servicePrincipalSecret', 'clientSecret', 'password', 'token', 'accessToken', 'pin', 'securityPin', 'passphrase', 'registrationToken', 'credential'
        'vaultCredential', 'certificate', 'apiKey', 'SERVICEPRINCIPALSECRET', 'Passphrase'
    ) | ForEach-Object { @{ OptionName = $_ } }
    $script:SecretKindRow = @('jwt', 'sas', 'account-key' | ForEach-Object { @{ Kind = $_ } })
    $script:StepNeedRow = @(
        @{ StepId = 'arc-onboard'; Need = @('subscriptionId', 'tenantId', 'resourceGroup', 'location') }
        @{ StepId = 'arc-gateway-create'; Need = @('gatewayName', 'resourceGroup', 'location') }
        @{ StepId = 'arc-gateway-attach'; Need = @('gatewayName', 'resourceGroup', 'machineName') }
        @{ StepId = 'mars-install'; Need = @('installerPath', 'installerSigner') }
        @{ StepId = 'mars-register'; Need = @('keyVaultName', 'credentialSecretName', 'encryptionSecretName') }
        @{ StepId = 'mars-encrypt'; Need = @('keyVaultName', 'encryptionSecretName') }
    )
    $script:NoNeedRow = @('provider-register', 'connectivity-validate', 'mars-policy', 'mabs-protect', 'defender-review' | ForEach-Object { @{ StepId = $_ } })
    $contract = [System.IO.File]::ReadAllText((Join-Path $fixtureRoot 'step-contract.json')) | ConvertFrom-Json -AsHashtable -Depth 5
    $script:ContractRow = @($contract['steps'] | ForEach-Object {
            @{
                StepId     = $_['id']
                Kind       = $_['kind']
                RunsOn     = $_['runsOn']
                OtherKind  = $(if ($_['kind'] -ceq 'automated') { 'manual-guided' } else { 'automated' })
                OtherVenue = $(if ($_['runsOn'] -ceq 'host') { 'control' } else { 'host' })
            }
        })
    $script:BadHashRow = @('wrong', 'short', 'long', 'non-hex', 'trailing-lf', 'leading-space', 'trailing-space', 'kelvin-sign', 'fullwidth-digits', 'edited-plan', 'hash-of-another-file' | ForEach-Object { @{ Kind = $_ } })
    $script:NotCountedRow = @(
        @{ Case = 'pass'; State = 'pass'; Reason = '' }
        @{ Case = 'fail(registering)'; State = 'fail'; Reason = 'registering' }
        @{ Case = 'fail(unregistering)'; State = 'fail'; Reason = 'unregistering' }
        @{ Case = 'unavailable(role)'; State = 'unavailable'; Reason = 'role' }
        @{ Case = 'unavailable(not-registered), a pair that the report never gives'; State = 'unavailable'; Reason = 'not-registered' }
        @{ Case = 'fail(NotRegistered), the word of Azure and not of the report'; State = 'fail'; Reason = 'NotRegistered' }
        @{ Case = 'fail(Not-Registered), in another letter case'; State = 'fail'; Reason = 'Not-Registered' }
        @{ Case = 'FAIL(not-registered), in another letter case'; State = 'FAIL'; Reason = 'not-registered' }
    )
    $script:OtherIdRow = @(
        @{ IdCase = 'in another letter case'; Id = 'Provider-Microsoft-HybridCompute' }
        @{ IdCase = 'with the dot of the namespace'; Id = 'provider-microsoft.hybridcompute' }
        @{ IdCase = 'with a trailing space'; Id = 'provider-microsoft-hybridcompute ' }
        @{ IdCase = 'the id of a namespace that no step of the plan needs'; Id = 'provider-microsoft-recoveryservices' }
        @{ IdCase = 'the id of a probe'; Id = 'probe-arc' }
        @{ IdCase = 'the bare namespace'; Id = 'Microsoft.HybridCompute' }
    )
    $script:BadSubscriptionRow = @(
        @{ Case = 'no sign-in'; Kind = 'null' }
        @{ Case = 'an empty answer'; Kind = 'empty' }
        @{ Case = 'a text that is not a GUID'; Kind = 'text' }
        @{ Case = 'the all-zero GUID'; Kind = 'zero' }
        @{ Case = 'a GUID followed by a line feed'; Kind = 'lf' }
    )
}

BeforeAll {
    $script:SupportPath = Join-Path $PSScriptRoot 'ConnectInstall.Support.ps1'
    . $script:SupportPath
    $script:ReadFixture = { param([string]$Name) [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot $Name)) | ConvertFrom-Json -AsHashtable -Depth 20 }
    $script:Recommendation = & $script:ReadFixture 'recommendation/synthetic-recommendations.json'
    $script:Refused = & $script:ReadFixture 'recommendation/synthetic-recommendations-refused.json'

    function New-PlanDirectory {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        $directory = Join-Path $TestDrive ('out-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $directory
        $directory
    }

    # The recommendation of the golden file, and the options of it in an order that is not the canonical one.
    function Get-GoldenInput {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        $steps = @(
            @{ id = 'arc-gateway-create'; kind = 'automated'; runsOn = 'control'; why = 'x'; prerequisite = 'required endpoints are blocked and no gateway exists'; maturity = 'ga' }
            @{ id = 'mars-install'; kind = 'automated'; runsOn = 'host'; why = 'x'; prerequisite = 'a Windows host that is not Server Core'; maturity = 'ga' }
            @{ id = 'defender-review'; kind = 'manual-guided'; runsOn = 'control'; why = 'x'; prerequisite = 'Defender for Servers is not enabled'; maturity = 'ga' }
        )
        $options = [ordered]@{ gatewayName = 'gw-synthetic'; location = 'westus'; resourceGroup = 'rg-synthetic' }
        @{ Recommendation = @{ tier = 'A'; partnerRequired = $false; steps = $steps }; Options = $options }
    }

    function Get-HashVariant {
        param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Real, [Parameter(Mandatory)][string]$Edited, [Parameter(Mandatory)][string]$Other)
        switch ($Kind) {
            'wrong' { return ('a' * 64) }
            'short' { return $Real.Substring(0, 63) }
            'long' { return $Real + '0' }
            'non-hex' { return $Real.Substring(0, 63) + 'g' }
            'trailing-lf' { return $Real + "`n" }
            'leading-space' { return ' ' + $Real }
            'trailing-space' { return $Real + ' ' }
            'kelvin-sign' { return $Real.Substring(0, 63) + [char]0x212A }
            'fullwidth-digits' { return ([string][char]0xFF10) * 64 }
            'edited-plan' { return $Edited }
            default { return $Other }
        }
    }
}

AfterAll { Exit-InstallSupport }

Describe 'New-ConnectInstallPlan' {
    BeforeAll {
        Register-InstallSeam
        $script:Rest = New-ConnectMock
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Out = New-PlanDirectory
        $script:Path = Join-Path $script:Out 'plan.json'
    }

    AfterEach {
        @($script:Unscripted).Count | Should -Be 0 -Because ('the builder reached a seam: ' + ($script:Unscripted -join ', '))
        @($script:Log).Count | Should -Be 0 -Because 'a plan is built from its inputs alone: no seam, no sign-in, no context'
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
    }

    Context 'the file' {
        It 'is canonical: ASCII, LF line ends, no byte order mark, one final line feed and an indent of two spaces' {
            $golden = Get-GoldenInput
            $null = New-ConnectInstallPlan -Recommendation $golden.Recommendation -Options $golden.Options -PlanPath $script:Path -PlanId 'plan-20260101-0001'
            $bytes = [System.IO.File]::ReadAllBytes($script:Path)
            $bytes.Count | Should -BeGreaterThan 100
            ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse -Because 'there is no byte order mark'
            ($bytes -contains 13) | Should -BeFalse -Because 'line ends are LF'
            @($bytes | Where-Object { ($_ -lt 32 -and $_ -ne 10) -or $_ -gt 126 }).Count | Should -Be 0 -Because 'the file is printable ASCII and line feeds'
            $bytes[$bytes.Count - 1] | Should -Be 10
            $bytes[$bytes.Count - 2] | Should -Not -Be 10 -Because 'exactly one final line feed'
            $lines = [System.Text.Encoding]::ASCII.GetString($bytes).TrimEnd("`n").Split("`n")
            foreach ($line in $lines) { ($line.Length - $line.TrimStart(' ').Length) % 2 | Should -Be 0 -Because "the indent of '$($line.Trim())' is a multiple of two" }
            (Test-Json -Json ([System.IO.File]::ReadAllText($script:Path)) -SchemaFile $script:PlanSchemaPath) | Should -BeTrue
        }

        It 'is the golden file, which is written by hand from the contract (compared after the line ends of the working tree are normalised)' {
            $golden = Get-GoldenInput
            $null = New-ConnectInstallPlan -Recommendation $golden.Recommendation -Options $golden.Options -PlanPath $script:Path -PlanId 'plan-20260101-0001'
            $expected = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'plan' 'golden-canonical.json')).Replace("`r`n", "`n")
            [System.IO.File]::ReadAllText($script:Path) | Should -BeExactly $expected
        }

        It 'writes the keys in the order of the contract, whatever the order of the options that it was given' {
            $golden = Get-GoldenInput
            $reversed = [ordered]@{ resourceGroup = 'rg-synthetic'; location = 'westus'; gatewayName = 'gw-synthetic' }
            $null = New-ConnectInstallPlan -Recommendation $golden.Recommendation -Options $golden.Options -PlanPath $script:Path -PlanId 'plan-20260101-0001'
            $second = Join-Path $script:Out 'second.json'
            $null = New-ConnectInstallPlan -Recommendation $golden.Recommendation -Options $reversed -PlanPath $second -PlanId 'plan-20260101-0001'
            Get-PlanHashOf $script:Path | Should -BeExactly (Get-PlanHashOf $second)
            $top = @([System.IO.File]::ReadAllText($script:Path).Split("`n") | Where-Object { $_ -cmatch '^  "[A-Za-z]+":' } | ForEach-Object { ($_ -split '"')[1] })
            ($top -join ',') | Should -BeExactly 'schemaVersion,planId,tier,options,steps'
            $stepKey = @([System.IO.File]::ReadAllText($script:Path).Split("`n") | Where-Object { $_ -cmatch '^      "[A-Za-z]+":' } | ForEach-Object { ($_ -split '"')[1] } | Select-Object -First 6)
            ($stepKey -join ',') | Should -BeExactly 'id,kind,runsOn,precondition,status,whatIf'
        }

        It 'orders the options as the contract lists them, which is not the alphabet' {
            $option = Get-InstallOption
            $null = New-ConnectInstallPlan -Recommendation $script:Recommendation['windows-host-with-gateway'] -Options $option -PlanPath $script:Path
            $name = @([System.IO.File]::ReadAllText($script:Path).Split("`n") | Where-Object { $_ -cmatch '^    "[A-Za-z]+": "' } | ForEach-Object { ($_ -split '"')[1] } | Select-Object -First 12)
            ($name -join ',') | Should -BeExactly 'authMethod,subscriptionId,tenantId,resourceGroup,location,gatewayName,machineName,keyVaultName,credentialSecretName,encryptionSecretName,installerPath,installerSigner'
        }

        It 'is the same bytes for the same inputs, and a plan that has no option has no options member' {
            $first = Join-Path $script:Out 'a.json'
            $second = Join-Path $script:Out 'b.json'
            $null = New-ConnectInstallPlan -Recommendation $script:Recommendation['arc-only'] -PlanPath $first -PlanId 'plan-20260101-0002'
            $null = New-ConnectInstallPlan -Recommendation $script:Recommendation['arc-only'] -PlanPath $second -PlanId 'plan-20260101-0002'
            Get-PlanHashOf $first | Should -BeExactly (Get-PlanHashOf $second)
            [System.IO.File]::ReadAllText($first) | Should -Not -Match '"options"'
        }

        It 'answers the path, the id, the hash of the file, the step ids in order and the blocked ones' {
            $golden = Get-GoldenInput
            $answer = New-ConnectInstallPlan -Recommendation $golden.Recommendation -Options $golden.Options -PlanPath $script:Path -PlanId 'plan-20260101-0001'
            $answer.planPath | Should -BeExactly ([System.IO.Path]::GetFullPath($script:Path))
            $answer.planId | Should -BeExactly 'plan-20260101-0001'
            $answer.sha256 | Should -BeExactly (Get-PlanHashOf $script:Path)
            ($answer.steps -join ',') | Should -BeExactly 'arc-gateway-create,mars-install,defender-review'
            ($answer.blocked -join ',') | Should -BeExactly 'mars-install'
        }

        It 'never replaces a plan that exists: the second call is refused and the file keeps its bytes' {
            $null = New-ConnectInstallPlan -Recommendation $script:Recommendation['arc-only'] -PlanPath $script:Path
            $before = [System.IO.File]::ReadAllBytes($script:Path)
            $failure = Get-Failure { New-ConnectInstallPlan -Recommendation $script:Recommendation['arc-only'] -PlanPath $script:Path -PlanId 'plan-20260101-0009' }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
            [System.IO.File]::ReadAllBytes($script:Path) | Should -Be $before
        }

        It 'refuses a folder that does not exist, an empty path and a path that is a folder, and writes nothing' {
            foreach ($bad in @((Join-Path $script:Out 'missing' 'plan.json'), '', $script:Out)) {
                $failure = Get-Failure { New-ConnectInstallPlan -Recommendation $script:Recommendation['arc-only'] -PlanPath $bad }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
            }
            @(Get-LiveFile -Directory $script:Out).Count | Should -Be 0
        }

        It 'writes no file under -WhatIf and answers the hash that the real call gives for the same inputs' {
            $golden = Get-GoldenInput
            $preview = New-ConnectInstallPlan -Recommendation $golden.Recommendation -Options $golden.Options -PlanPath $script:Path -PlanId 'plan-20260101-0001' -WhatIf
            Test-Path -LiteralPath $script:Path | Should -BeFalse
            $real = New-ConnectInstallPlan -Recommendation $golden.Recommendation -Options $golden.Options -PlanPath $script:Path -PlanId 'plan-20260101-0001'
            $preview.sha256 | Should -BeExactly $real.sha256
        }

        It 'gives a plan id of the form plan-DATE-NNNN when none is given, and refuses an id that is not a token' {
            $before = [datetime]::UtcNow.ToString('yyyyMMdd')
            $answer = New-ConnectInstallPlan -Recommendation $script:Recommendation['arc-only'] -PlanPath $script:Path
            $after = [datetime]::UtcNow.ToString('yyyyMMdd')
            $answer.planId | Should -Match '^plan-\d{8}-\d{4}$'
            $date = $answer.planId.Substring(5, 8)
            ($date -ceq $before -or $date -ceq $after) | Should -BeTrue
            foreach ($bad in @('My Plan', 'PLAN-1', "plan-1`n", ('p' * 65), '-plan')) {
                $failure = Get-Failure { New-ConnectInstallPlan -Recommendation $script:Recommendation['arc-only'] -PlanPath (Join-Path $script:Out 'x.json') -PlanId $bad }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError' -Because "the id of $($bad.Length) characters"
            }
        }

        It 'bounds a long prerequisite to 300 characters and keeps a secret out of it, wherever the secret lies' {
            $canary = New-ConnectCanary -Kind 'jwt'
            $unique = [regex]::Match($canary, '[0-9a-f]{20,}').Value
            $recommendation = @{ tier = 'A'; partnerRequired = $false; steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host'; why = $canary; prerequisite = ('see ' + $canary + ' and ' + ('long ' * 100)); maturity = 'ga' }) }
            $null = New-ConnectInstallPlan -Recommendation $recommendation -PlanPath $script:Path
            $text = [System.IO.File]::ReadAllText($script:Path)
            $text | Should -Not -Match $unique
            (Test-Json -Json $text -SchemaFile $script:PlanSchemaPath) | Should -BeTrue
            ($text | ConvertFrom-Json -AsHashtable)['steps'][0]['precondition'].Length | Should -BeLessOrEqual 300
        }

        It 'never reads or echoes a partner key of the recommendation' {
            $canary = New-ConnectCanary -Kind 'account-key'
            $unique = [regex]::Match($canary, '[0-9a-f]{20,}').Value
            $recommendation = @{ tier = 'A'; partnerRequired = $false; partnerKey = $canary; partnerDetected = $true; steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host'; why = 'x'; prerequisite = 'p'; maturity = 'ga'; partner = $canary }) }
            $null = New-ConnectInstallPlan -Recommendation $recommendation -PlanPath $script:Path
            $text = [System.IO.File]::ReadAllText($script:Path)
            $text | Should -Not -Match $unique
            $text | Should -Not -Match '(?i)partner'
        }
    }

    Context 'the recommendation' {
        It 'builds a plan from the case <CaseName> of the refused fixtures: refuses it with ConnectConfigError and writes nothing' -ForEach $script:RefusedRow {
            $failure = Get-Failure { New-ConnectInstallPlan -Recommendation $script:Refused[$CaseName] -Options (Get-InstallOption) -PlanPath $script:Path }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
            Test-Path -LiteralPath $script:Path | Should -BeFalse
        }

        It 'refuses a recommendation without a step, one that is null and one with a step that is not an object' {
            foreach ($recommendation in @($script:Recommendation['no-steps'], $null, @{ tier = 'A'; partnerRequired = $false; steps = @('arc-onboard') })) {
                $failure = Get-Failure { New-ConnectInstallPlan -Recommendation $recommendation -PlanPath $script:Path }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
            }
            Test-Path -LiteralPath $script:Path | Should -BeFalse
        }

        It 'refuses a step whose venue is neither control nor host, and one whose id is not a string' {
            foreach ($step in @(
                    @{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'cloud'; maturity = 'ga' }
                    @{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'HOST'; maturity = 'ga' }
                    @{ id = 7; kind = 'automated'; runsOn = 'host'; maturity = 'ga' }
                    @{ id = 'arc-onboard'; kind = 'automated'; maturity = 'ga' })) {
                $failure = Get-Failure { New-ConnectInstallPlan -Recommendation @{ tier = 'A'; partnerRequired = $false; steps = @($step) } -PlanPath $script:Path }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
            }
        }

        It 'refuses a tier that is a lower case a' {
            $lower = @{ tier = 'a'; partnerRequired = $false; steps = $script:Recommendation['arc-only'].steps }
            (Get-Failure { New-ConnectInstallPlan -Recommendation $lower -PlanPath $script:Path }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
            Test-Path -LiteralPath $script:Path | Should -BeFalse
        }

        It 'writes the step <StepId> as <Kind> on <RunsOn>, the words that the recommendation engine fixes for the id' -ForEach $script:ContractRow {
            $step = @{ id = $StepId; kind = $Kind; runsOn = $RunsOn; maturity = 'ga' }
            $null = New-ConnectInstallPlan -Recommendation @{ tier = 'A'; partnerRequired = $false; steps = @($step) } -PlanPath $script:Path
            $written = @(([System.IO.File]::ReadAllText($script:Path) | ConvertFrom-Json -AsHashtable)['steps'])
            $written.Count | Should -Be 1
            $written[0]['id'] | Should -BeExactly $StepId
            $written[0]['kind'] | Should -BeExactly $Kind
            $written[0]['runsOn'] | Should -BeExactly $RunsOn
        }

        It 'refuses the step <StepId> on <OtherVenue>, and as <OtherKind>, which are not the words that the recommendation engine fixes for the id, and writes nothing' -ForEach $script:ContractRow {
            foreach ($case in @(@{ Kind = $Kind; RunsOn = $OtherVenue }, @{ Kind = $OtherKind; RunsOn = $RunsOn })) {
                $step = @{ id = $StepId; kind = $case.Kind; runsOn = $case.RunsOn; maturity = 'ga' }
                $failure = Get-Failure { New-ConnectInstallPlan -Recommendation @{ tier = 'A'; partnerRequired = $false; steps = @($step) } -PlanPath $script:Path }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError' -Because "$StepId as $($case.Kind) on $($case.RunsOn)"
            }
            Test-Path -LiteralPath $script:Path | Should -BeFalse
        }

        It 'keeps the steps of the recommendation in its order' {
            $null = New-ConnectInstallPlan -Recommendation $script:Recommendation['windows-host-with-gateway'] -PlanPath $script:Path
            $document = [System.IO.File]::ReadAllText($script:Path) | ConvertFrom-Json -AsHashtable
            ($document['steps'] | ForEach-Object { $_['id'] }) -join ',' | Should -BeExactly 'arc-onboard,arc-gateway-create,arc-gateway-attach,connectivity-validate,mars-install,mars-register,mars-encrypt,mars-policy,mabs-protect,defender-review'
        }
    }

    Context 'the options' {
        It 'refuses an option that the plan does not know with ConnectConfigError, and wrong case is not a known name' {
            foreach ($name in @('region', 'AuthMethod', 'machine', 'vaultName', 'notRegisteredProvider', 'DiscoveryChecks')) {
                $failure = Get-Failure { New-ConnectInstallPlan -Recommendation $script:Recommendation['arc-only'] -Options @{ $name = 'x' } -PlanPath $script:Path }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError' -Because "the option $name"
            }
            Test-Path -LiteralPath $script:Path | Should -BeFalse
        }

        It 'refuses the option <OptionName> as a secret: ConnectSecretError, and the error never holds the value' -ForEach $script:SecretOptionRow {
            $canary = New-ConnectCanary -Kind 'jwt'
            $unique = [regex]::Match($canary, '[0-9a-f]{20,}').Value
            $failure = Get-Failure { New-ConnectInstallPlan -Recommendation $script:Recommendation['arc-only'] -Options @{ $OptionName = $canary } -PlanPath $script:Path }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectSecretError'
            ($failure | Out-String) | Should -Not -Match $unique
            Test-Path -LiteralPath $script:Path | Should -BeFalse
        }

        It 'refuses a <Kind> shaped value in a known option as ConnectSecretError' -ForEach $script:SecretKindRow {
            $canary = New-ConnectCanary -Kind $Kind
            $unique = [regex]::Match($canary, '[0-9a-f]{20,}').Value
            foreach ($name in @('installerSigner', 'installerPath')) {
                $failure = Get-Failure { New-ConnectInstallPlan -Recommendation $script:Recommendation['arc-only'] -Options @{ $name = $canary } -PlanPath $script:Path }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectSecretError' -Because "the option $name"
                ($failure | Out-String) | Should -Not -Match $unique
            }
            Test-Path -LiteralPath $script:Path | Should -BeFalse
        }

        It 'refuses an option that does not fit its pattern with ConnectConfigError' {
            $bad = @(
                @{ subscriptionId = 'not-a-guid' }, @{ tenantId = ([guid]::NewGuid().ToString() + "`n") }, @{ authMethod = 'service-principal' }, @{ authMethod = 'Device-Code' }
                @{ resourceGroup = '..' }, @{ location = 'West US' }, @{ gatewayName = '-gw' }, @{ keyVaultName = 'kv' }, @{ keyVaultName = 'kv-ends-with-dash-' }
                @{ credentialSecretName = 'a_b' }, @{ encryptionSecretName = ('a' * 128) }, @{ installerSigner = ('CN=Sign' + [char]0x00E9) }, @{ installerSigner = ('CN=Sign' + [char]0x200B) }
            )
            foreach ($option in $bad) {
                $failure = Get-Failure { New-ConnectInstallPlan -Recommendation $script:Recommendation['arc-only'] -Options $option -PlanPath $script:Path }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError' -Because ("the option " + ($option.Keys -join ''))
            }
            Test-Path -LiteralPath $script:Path | Should -BeFalse
        }

        It 'treats an option whose value is null as not set' {
            $null = New-ConnectInstallPlan -Recommendation $script:Recommendation['arc-only'] -Options @{ resourceGroup = $null; location = 'westus' } -PlanPath $script:Path
            $document = [System.IO.File]::ReadAllText($script:Path) | ConvertFrom-Json -AsHashtable
            ($document['options'].Keys -join ',') | Should -BeExactly 'location'
        }
    }

    Context 'a step whose options are not set' {
        It 'writes <StepId> blocked with the reason customer-config and the names that are missing, and lists it in the answer' -ForEach $script:StepNeedRow {
            $steps = @(@{ id = $StepId; kind = $script:StepContract[$StepId].Kind; runsOn = $script:StepContract[$StepId].RunsOn; maturity = 'ga' })
            $answer = New-ConnectInstallPlan -Recommendation @{ tier = 'A'; partnerRequired = $false; steps = $steps } -PlanPath $script:Path
            $document = [System.IO.File]::ReadAllText($script:Path) | ConvertFrom-Json -AsHashtable
            $document['steps'][0]['status'] | Should -BeExactly 'blocked'
            $document['steps'][0]['precondition'] | Should -BeExactly ('blocked: customer-config: not set: ' + ($Need -join ', '))
            ($answer.blocked -join ',') | Should -BeExactly $StepId
        }

        It 'writes <StepId> planned when every option that it needs is set, and blocked when any one of them is not' -ForEach $script:StepNeedRow {
            $steps = @(@{ id = $StepId; kind = $script:StepContract[$StepId].Kind; runsOn = $script:StepContract[$StepId].RunsOn; maturity = 'ga' })
            $recommendation = @{ tier = 'A'; partnerRequired = $false; steps = $steps }
            $all = Get-InstallOption
            $answer = New-ConnectInstallPlan -Recommendation $recommendation -Options $all -PlanPath $script:Path
            @($answer.blocked).Count | Should -Be 0
            foreach ($name in $Need) {
                $partial = Get-InstallOption -Remove @($name)
                $path = Join-Path $script:Out ("without-$name.json")
                $result = New-ConnectInstallPlan -Recommendation $recommendation -Options $partial -PlanPath $path
                ($result.blocked -join ',') | Should -BeExactly $StepId -Because "the option $name is missing"
                ([System.IO.File]::ReadAllText($path) | ConvertFrom-Json -AsHashtable)['steps'][0]['precondition'] | Should -BeExactly "blocked: customer-config: not set: $name"
            }
        }

        It 'never blocks the step <StepId>, which needs no option' -ForEach $script:NoNeedRow {
            $steps = @(@{ id = $StepId; kind = $script:StepContract[$StepId].Kind; runsOn = $script:StepContract[$StepId].RunsOn; maturity = 'ga' })
            $answer = New-ConnectInstallPlan -Recommendation @{ tier = 'A'; partnerRequired = $false; steps = $steps } -PlanPath $script:Path
            @($answer.blocked).Count | Should -Be 0
        }
    }

    Context 'the provider registrations' {
        BeforeEach {
            $script:ArcOnly = @{ tier = 'A'; partnerRequired = $false; steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host'; maturity = 'ga' }) }
            $script:NotRegistered = @{ id = 'provider-microsoft-hybridcompute'; state = 'fail'; reason = 'not-registered' }
        }

        It 'puts one manual step in front of the steps that need a namespace whose provider check is fail(not-registered), names the namespace in its whatIf, and writes none of the checks' {
            $answer = New-ConnectInstallPlan -Recommendation $script:ArcOnly -Options @{ discoveryChecks = @($script:NotRegistered) } -PlanPath $script:Path
            ($answer.steps -join ',') | Should -BeExactly 'provider-register,arc-onboard'
            $document = [System.IO.File]::ReadAllText($script:Path) | ConvertFrom-Json -AsHashtable
            $document.ContainsKey('options') | Should -BeFalse -Because 'the checks are read and never written to the plan'
            $step = $document['steps'][0]
            $step['kind'] | Should -BeExactly 'manual-guided'
            $step['runsOn'] | Should -BeExactly 'control'
            $step['status'] | Should -BeExactly 'planned'
            $step['whatIf'] | Should -Match 'Microsoft\.HybridCompute'
            $step['precondition'] | Should -BeExactly 'not-registered: Microsoft.HybridCompute'
        }

        It 'reads the connectivity.checks[] of a discovery report as they come from JSON, and takes only the provider checks that are fail(not-registered)' {
            $json = '[{"id":"endpoint-gateway-set","state":"pass","reason":""},{"id":"probe-arc","state":"unavailable","reason":"timeout"},{"id":"provider-microsoft-hybridcompute","state":"pass","reason":""},{"id":"provider-microsoft-recoveryservices","state":"fail","reason":"not-registered"},{"id":"provider-microsoft-scvmm","state":"fail","reason":"not-registered"},{"id":"network-vpn","state":"not-applicable","reason":"none-found"}]'
            $recommendation = @{ tier = 'A'; partnerRequired = $false; steps = @(@{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host'; maturity = 'ga' }, @{ id = 'mars-install'; kind = 'automated'; runsOn = 'host'; maturity = 'ga' }) }
            $null = New-ConnectInstallPlan -Recommendation $recommendation -Options @{ discoveryChecks = ($json | ConvertFrom-Json) } -PlanPath $script:Path
            $step = ([System.IO.File]::ReadAllText($script:Path) | ConvertFrom-Json -AsHashtable)['steps'][0]
            $step['id'] | Should -BeExactly 'provider-register'
            $step['precondition'] | Should -BeExactly 'not-registered: Microsoft.RecoveryServices'
            $step['whatIf'] | Should -Match 'Register Microsoft\.RecoveryServices in the subscription'
        }

        It 'adds no step when the provider check of the needed namespace is <Case>' -ForEach $script:NotCountedRow {
            $check = @{ id = 'provider-microsoft-hybridcompute'; state = $State; reason = $Reason }
            $answer = New-ConnectInstallPlan -Recommendation $script:ArcOnly -Options @{ discoveryChecks = @($check) } -PlanPath $script:Path
            ($answer.steps -join ',') | Should -BeExactly 'arc-onboard'
        }

        It 'compares the id as it is written, so that an id <IdCase> adds no step' -ForEach $script:OtherIdRow {
            $check = @{ id = $Id; state = 'fail'; reason = 'not-registered' }
            $answer = New-ConnectInstallPlan -Recommendation $script:ArcOnly -Options @{ discoveryChecks = @($check) } -PlanPath $script:Path
            ($answer.steps -join ',') | Should -BeExactly 'arc-onboard'
        }

        It 'adds nothing when no step of the plan needs the namespace' {
            $policy = @{ tier = 'A'; partnerRequired = $false; steps = @(@{ id = 'mars-policy'; kind = 'manual-guided'; runsOn = 'host'; maturity = 'ga' }) }
            $answer = New-ConnectInstallPlan -Recommendation $policy -Options @{ discoveryChecks = @($script:NotRegistered) } -PlanPath $script:Path
            ($answer.steps -join ',') | Should -BeExactly 'mars-policy'
        }

        It 'ignores what is not a check (a string, a number, null, a dictionary and an object without members), and a list that is one text' {
            foreach ($list in @(@('provider-microsoft-hybridcompute', 7, $null, @{}, [pscustomobject]@{}), 'provider-microsoft-hybridcompute', 7, $null)) {
                $answer = New-ConnectInstallPlan -Recommendation $script:ArcOnly -Options @{ discoveryChecks = $list } -PlanPath (Join-Path $script:Out ([guid]::NewGuid().ToString('N') + '.json'))
                ($answer.steps -join ',') | Should -BeExactly 'arc-onboard'
            }
        }

        It 'lists every namespace that a step needs once, in order, for a list of checks that holds more than the plan needs' {
            $recommendation = @{ tier = 'A'; partnerRequired = $false; steps = @(
                    @{ id = 'mars-policy'; kind = 'manual-guided'; runsOn = 'host'; maturity = 'ga' }
                    @{ id = 'defender-review'; kind = 'manual-guided'; runsOn = 'control'; maturity = 'ga' }
                    @{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host'; maturity = 'ga' }) }
            $checks = @(
                @{ id = 'provider-microsoft-security'; state = 'fail'; reason = 'not-registered' }
                @{ id = 'provider-microsoft-hybridcompute'; state = 'fail'; reason = 'not-registered' }
                @{ id = 'provider-microsoft-recoveryservices'; state = 'fail'; reason = 'not-registered' }
                @{ id = 'provider-microsoft-security'; state = 'fail'; reason = 'not-registered' }
                @{ id = 'provider-microsoft-storagesync'; state = 'fail'; reason = 'not-registered' }
                @{ id = 'provider-microsoft-scvmm'; state = 'fail'; reason = 'not-registered' }
                @{ id = 'provider-microsoft-network'; state = 'fail'; reason = 'registering' })
            $null = New-ConnectInstallPlan -Recommendation $recommendation -Options @{ discoveryChecks = $checks } -PlanPath $script:Path
            $step = ([System.IO.File]::ReadAllText($script:Path) | ConvertFrom-Json -AsHashtable)['steps'][0]
            $step['precondition'] | Should -BeExactly 'not-registered: Microsoft.HybridCompute, Microsoft.RecoveryServices, Microsoft.Security'
            $step['whatIf'] | Should -Match 'Microsoft\.HybridCompute, Microsoft\.RecoveryServices, Microsoft\.Security in the subscription'
        }

        It 'does not add the step twice when the recommendation already lists it' {
            $recommendation = @{ tier = 'A'; partnerRequired = $false; steps = @(
                    @{ id = 'arc-onboard'; kind = 'automated'; runsOn = 'host'; maturity = 'ga' }
                    @{ id = 'provider-register'; kind = 'manual-guided'; runsOn = 'control'; maturity = 'ga' }) }
            $answer = New-ConnectInstallPlan -Recommendation $recommendation -Options @{ discoveryChecks = @($script:NotRegistered) } -PlanPath $script:Path
            @($answer.steps | Where-Object { $_ -ceq 'provider-register' }).Count | Should -Be 1
        }

        It 'refuses a provider step that is automated or on the host, because the registration is the owner''s' {
            foreach ($step in @(@{ id = 'provider-register'; kind = 'automated'; runsOn = 'control'; maturity = 'ga' }, @{ id = 'provider-register'; kind = 'manual-guided'; runsOn = 'host'; maturity = 'ga' })) {
                (Get-Failure { New-ConnectInstallPlan -Recommendation @{ tier = 'A'; partnerRequired = $false; steps = @($step) } -PlanPath $script:Path }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
            }
        }
    }
}

Describe 'Get-ConnectPlanHash' {
    BeforeAll { Register-InstallSeam }

    BeforeEach {
        Reset-InstallState
        $script:Path = New-PlanFile -Step 'arc-onboard', 'mars-policy' -Option (Get-InstallOption)
    }

    It 'is the lower case SHA-256 of the bytes of the file, the value that an independent hash gives' {
        $hash = Get-ConnectPlanHash -PlanPath $script:Path
        $hash | Should -MatchExactly '^[0-9a-f]{64}$'
        $hash | Should -BeExactly (Get-PlanHashOf $script:Path)
        $hash | Should -BeExactly ([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.IO.File]::ReadAllBytes($script:Path))).ToLowerInvariant())
    }

    It 'changes with one byte of the file, with a line end and with a final line feed' {
        $original = Get-ConnectPlanHash -PlanPath $script:Path
        $text = [System.IO.File]::ReadAllText($script:Path)
        $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        [void]$seen.Add($original)
        foreach ($variant in @($text.Replace('planned', 'blocked'), $text.Replace("`r`n", "`n"), $text.Replace("`n", "`r`n"), ($text.TrimEnd() + "`n"), ($text + ' '))) {
            $copy = Join-Path (Split-Path -Parent $script:Path) ([guid]::NewGuid().ToString('N') + '.json')
            [System.IO.File]::WriteAllBytes($copy, [System.Text.UTF8Encoding]::new($false).GetBytes($variant))
            [void]$seen.Add((Get-ConnectPlanHash -PlanPath $copy))
        }
        $seen.Count | Should -BeGreaterOrEqual 5 -Because 'the hash is of the bytes, so each change of the bytes is a new hash'
    }

    It 'refuses a path that is empty, missing or a folder with ConnectConfigError' {
        foreach ($bad in @('', ' ', (Join-Path $TestDrive 'missing.json'), $TestDrive)) {
            (Get-Failure { Get-ConnectPlanHash -PlanPath $bad }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        }
    }
}

Describe 'Invoke-ConnectInstall: the plan that it reads' {
    BeforeAll {
        Register-InstallSeam
        $script:Rest = New-ConnectMock
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached: ' + ($script:Unscripted -join ', '))
        @($script:Log).Count | Should -Be 0 -Because 'a plan that is refused is refused before any step, any sign-in and any context'
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
    }

    It 'refuses a path that is empty, missing or a folder with ConnectConfigError, even with the right hash' {
        foreach ($bad in @('', (Join-Path $TestDrive 'missing.json'), $TestDrive)) {
            (Get-Failure { Invoke-ConnectInstall -PlanPath $bad -ApprovedPlanSha256 ('a' * 64) -Confirm:$false }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        }
    }

    It 'refuses a file of 256 KB plus one byte and reads one of exactly 256 KB' {
        $path = New-PlanFile -Step 'mars-policy'
        $text = [System.IO.File]::ReadAllText($path)
        $limit = 262144
        $exact = Join-Path (Split-Path -Parent $path) 'exact.json'
        [System.IO.File]::WriteAllText($exact, $text.PadRight($limit, ' '), [System.Text.UTF8Encoding]::new($false))
        ([System.IO.FileInfo]::new($exact)).Length | Should -Be $limit
        (Invoke-ConnectInstall -PlanPath $exact -WhatIf).mode | Should -BeExactly 'whatif'
        $over = Join-Path (Split-Path -Parent $path) 'over.json'
        [System.IO.File]::WriteAllText($over, $text.PadRight($limit + 1, ' '), [System.Text.UTF8Encoding]::new($false))
        (Get-Failure { Invoke-ConnectInstall -PlanPath $over -WhatIf }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
    }

    It 'refuses a file that is not UTF-8, not JSON, not an object or not a plan with ConnectConfigError' {
        $directory = Join-Path $TestDrive ('bad-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $directory
        $case = [ordered]@{
            'not-utf8' = [byte[]](0x7B, 0xFF, 0xFE, 0x7D)
            'not-json' = [System.Text.Encoding]::ASCII.GetBytes('this is not json')
            'an-array' = [System.Text.Encoding]::ASCII.GetBytes('[1,2]')
            'a-null'   = [System.Text.Encoding]::ASCII.GetBytes('null')
            'empty'    = [byte[]]@()
            'no-steps' = [System.Text.Encoding]::ASCII.GetBytes('{"schemaVersion":"1.0.0","planId":"plan-1","tier":"A","steps":[]}')
            'tier-b'   = [System.Text.Encoding]::ASCII.GetBytes('{"schemaVersion":"1.0.0","planId":"plan-1","tier":"B","steps":[{"id":"mars-policy","kind":"manual-guided","runsOn":"host","precondition":"p","status":"planned","whatIf":"w"}]}')
            'extra'    = [System.Text.Encoding]::ASCII.GetBytes('{"schemaVersion":"1.0.0","planId":"plan-1","tier":"A","note":"x","steps":[{"id":"mars-policy","kind":"manual-guided","runsOn":"host","precondition":"p","status":"planned","whatIf":"w"}]}')
        }
        foreach ($name in $case.Keys) {
            $path = Join-Path $directory "$name.json"
            [System.IO.File]::WriteAllBytes($path, [byte[]]$case[$name])
            (Get-Failure { Invoke-ConnectInstall -PlanPath $path -WhatIf }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError' -Because "the file $name"
        }
    }

    It 'refuses a plan that names a step twice with ConnectConfigError' {
        $path = New-PlanFile -Step 'mars-policy', 'mars-policy'
        (Get-Failure { Invoke-ConnectInstall -PlanPath $path -WhatIf }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
    }

    It 'refuses a plan whose step has the wrong kind or venue for its id, and a status that is the word of an outcome' {
        $path = New-PlanFile -Step 'mars-encrypt' -Venue @{ 'mars-encrypt' = 'control' }
        (Get-Failure { Invoke-ConnectInstall -PlanPath $path -WhatIf }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $path = New-PlanFile -Step 'mars-policy' -Status @{ 'mars-policy' = 'manual-pending' }
        (Get-Failure { Invoke-ConnectInstall -PlanPath $path -WhatIf }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
    }

    It 'refuses a plan that holds the secret member <OptionName> with ConnectSecretError, before the hash is looked at, and never repeats its value' -ForEach $script:SecretOptionRow {
        $canary = New-ConnectCanary -Kind 'account-key'
        $unique = [regex]::Match($canary, '[0-9a-f]{20,}').Value
        $option = Get-InstallOption
        $option[$OptionName] = $canary
        $path = New-PlanFile -Step 'arc-onboard' -Option $option
        $failure = Get-Failure { Invoke-ConnectInstall -PlanPath $path -ApprovedPlanSha256 (Get-PlanHashOf $path) -Confirm:$false }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectSecretError'
        ($failure | Out-String) | Should -Not -Match $unique
    }

    It 'refuses a plan whose text holds a <Kind> shaped secret with ConnectSecretError' -ForEach $script:SecretKindRow {
        $canary = New-ConnectCanary -Kind $Kind
        $unique = [regex]::Match($canary, '[0-9a-f]{20,}').Value
        $path = New-PlanFile -Step 'mars-policy'
        $document = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json -AsHashtable
        $document['steps'][0]['whatIf'] = $canary
        [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $document -Depth 10), [System.Text.UTF8Encoding]::new($false))
        $failure = Get-Failure { Invoke-ConnectInstall -PlanPath $path -WhatIf }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectSecretError'
        ($failure | Out-String) | Should -Not -Match $unique
    }
}

Describe 'Invoke-ConnectInstall: the approval gate' {
    BeforeAll {
        Register-InstallSeam
        $script:Rest = New-ConnectMock
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
        $script:Path = New-PlanFile -Step 'arc-onboard', 'arc-gateway-create', 'mars-policy' -Option (Get-InstallOption)
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached: ' + ($script:Unscripted -join ', '))
    }

    It 'declares ShouldProcess with a confirm impact of High, so that an apply asks unless it is told not to' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$null)
        $function = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-ConnectInstall' }, $true)
        $binding = $function.Body.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -ceq 'CmdletBinding' }
        $named = @{}
        foreach ($argument in $binding.NamedArguments) { $named[$argument.ArgumentName] = $argument.Argument.Extent.Text }
        $named.ContainsKey('SupportsShouldProcess') | Should -BeTrue
        $named['ConfirmImpact'] | Should -BeExactly "'High'"
        (Get-Command -Name Invoke-ConnectInstall).Parameters.ContainsKey('WhatIf') | Should -BeTrue
        (Get-Command -Name Invoke-ConnectInstall).Parameters.ContainsKey('Confirm') | Should -BeTrue
    }

    It 'refuses an apply that has no approved hash with ConnectApprovalError, before any step, sign-in, context or call' {
        $failure = Get-Failure { Invoke-ConnectInstall -PlanPath $script:Path -Confirm:$false }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectApprovalError'
        $failure.Exception.Message | Should -Match 'ApprovedPlanSha256'
        @($script:Log).Count | Should -Be 0
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
    }

    It 'refuses an apply whose approved hash is empty, as it refuses one that is absent' {
        (Get-Failure { Invoke-ConnectInstall -PlanPath $script:Path -ApprovedPlanSha256 '' -Confirm:$false }).FullyQualifiedErrorId | Should -BeExactly 'ConnectApprovalError'
        @($script:Log).Count | Should -Be 0
    }

    It 'refuses the hash variant <Kind> with ConnectApprovalError, before any step, sign-in, context or call, and never repeats a hash' -ForEach $script:BadHashRow {
        $real = Get-PlanHashOf $script:Path
        $edited = New-PlanFile -Step 'arc-onboard', 'arc-gateway-create', 'mars-policy' -Option (Get-InstallOption) -PlanId 'plan-20260101-0002'
        $hash = Get-HashVariant -Kind $Kind -Real $real -Edited (Get-PlanHashOf $edited) -Other (Get-PlanHashOf (New-PlanFile -Step 'mabs-protect'))
        $failure = Get-Failure { Invoke-ConnectInstall -PlanPath $script:Path -ApprovedPlanSha256 $hash -Confirm:$false }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectApprovalError'
        ($failure | Out-String) | Should -Not -Match $real
        @($script:Log).Count | Should -Be 0
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
    }

    It 'refuses the hash of the plan as it was reviewed once one byte of the file has changed' {
        $reviewed = Get-PlanHashOf $script:Path
        $text = [System.IO.File]::ReadAllText($script:Path)
        [System.IO.File]::WriteAllText($script:Path, $text.Replace('"status": "planned"', '"status": "blocked"').Replace('"status":"planned"', '"status":"blocked"'), [System.Text.UTF8Encoding]::new($false))
        (Get-PlanHashOf $script:Path) | Should -Not -BeExactly $reviewed
        (Get-Failure { Invoke-ConnectInstall -PlanPath $script:Path -ApprovedPlanSha256 $reviewed -Confirm:$false }).FullyQualifiedErrorId | Should -BeExactly 'ConnectApprovalError'
        @($script:Log).Count | Should -Be 0
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
    }

    It 'checks a hash that is given under -WhatIf too, and lists no step when it is wrong' {
        $failure = Get-Failure { Invoke-ConnectInstall -PlanPath $script:Path -ApprovedPlanSha256 ('a' * 64) -WhatIf }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectApprovalError'
        @($script:Log).Count | Should -Be 0
    }

    It 'accepts the hash in lower case and in upper case, and a plan with no approval is applied by no one' {
        Set-SeamAnswer 'Get-ConnectAgentShow' { [pscustomobject]@{ Available = $true; Status = 'Connected' } }
        Set-SeamAnswer 'Get-ConnectGatewayState' { [pscustomobject]@{ Exists = $true; Provisioning = 'Succeeded'; Id = '/subscriptions/x' } }
        Set-SeamAnswer 'Get-ConnectMarsState' { [pscustomobject]@{ Supported = $true; Installed = $true; Registered = $true; EncryptionDone = $true; PolicyPresent = $true } }
        Set-SeamAnswer 'Get-ConnectSignedInSubscription' { [guid]::NewGuid().ToString() }
        $real = Get-PlanHashOf $script:Path
        foreach ($hash in @($real, $real.ToUpperInvariant())) {
            $run = Invoke-InstallCapture { Invoke-ConnectInstall -PlanPath $script:Path -ApprovedPlanSha256 $hash -Confirm:$false }
            $run.Failure | Should -BeNullOrEmpty
            $run.Result[0].mode | Should -BeExactly 'apply'
            $run.Result[0].planSha256 | Should -BeExactly $real
        }
    }
}

Describe 'Invoke-ConnectInstall: -WhatIf' {
    BeforeAll {
        Register-InstallSeam
        $script:Rest = New-ConnectMock
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
        $script:Steps = @('provider-register', 'arc-onboard', 'arc-gateway-create', 'arc-gateway-attach', 'connectivity-validate', 'mars-install', 'mars-register', 'mars-encrypt', 'mars-policy', 'mabs-protect', 'defender-review')
        $script:Path = New-PlanFile -Step $script:Steps -Option (Get-InstallOption)
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached: ' + ($script:Unscripted -join ', '))
        @($script:Log).Count | Should -Be 0 -Because 'WhatIf calls no seam, asks for no sign-in and builds no context'
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
    }

    It 'lists every step in plan order, each as whatif, and answers the hash of the file, with no hash given' {
        $run = Invoke-InstallCapture { Invoke-ConnectInstall -PlanPath $script:Path -WhatIf }
        $run.Failure | Should -BeNullOrEmpty
        $answer = $run.Result[0]
        $answer.mode | Should -BeExactly 'whatif'
        $answer.outcome | Should -BeExactly 'whatif'
        $answer.stoppedAt | Should -BeExactly ''
        $answer.planId | Should -BeExactly 'plan-20260101-0001'
        $answer.planSha256 | Should -BeExactly (Get-PlanHashOf $script:Path)
        ($answer.steps | ForEach-Object { $_.id }) -join ',' | Should -BeExactly ($script:Steps -join ',')
        @($answer.steps | Where-Object { $_.outcome -cne 'whatif' }).Count | Should -Be 0
    }

    It 'gives the same answer with the right hash, and makes no call and no file' {
        $before = @(Get-LiveFile -Directory $script:Temp).Count
        $hash = Get-PlanHashOf $script:Path
        $run = Invoke-InstallCapture { Invoke-ConnectInstall -PlanPath $script:Path -ApprovedPlanSha256 $hash -WhatIf }
        $run.Result[0].mode | Should -BeExactly 'whatif'
        @(Get-LiveFile -Directory $script:Temp).Count | Should -Be $before
    }

    It 'lists the steps of the other side as deferred when -RunsOn says one side' {
        $host_ = Invoke-InstallCapture { Invoke-ConnectInstall -PlanPath $script:Path -RunsOn host -WhatIf }
        $control = Invoke-InstallCapture { Invoke-ConnectInstall -PlanPath $script:Path -RunsOn control -WhatIf }
        $document = [System.IO.File]::ReadAllText($script:Path) | ConvertFrom-Json -AsHashtable
        foreach ($step in $document['steps']) {
            $hostRow = Get-InstallRow $host_.Result[0] $step['id']
            $controlRow = Get-InstallRow $control.Result[0] $step['id']
            if ($step['runsOn'] -ceq 'host') { $hostRow.outcome | Should -BeExactly 'whatif'; $controlRow.outcome | Should -BeExactly 'deferred' }
            else { $hostRow.outcome | Should -BeExactly 'deferred'; $controlRow.outcome | Should -BeExactly 'whatif' }
        }
    }

    It 'refuses a -RunsOn that is not control, host or all, in this case and in no other' {
        foreach ($bad in @('Host', 'CONTROL', 'both', '')) {
            (Get-Failure { Invoke-ConnectInstall -PlanPath $script:Path -RunsOn $bad -WhatIf }) | Should -Not -BeNullOrEmpty -Because "-RunsOn '$bad'"
        }
        foreach ($good in @('control', 'host', 'all')) { (Invoke-ConnectInstall -PlanPath $script:Path -RunsOn $good -WhatIf).runsOn | Should -BeExactly $good }
    }
}

Describe 'the context of the Azure calls' {
    BeforeAll {
        Register-InstallSeam -Real 'Get-ConnectGatewayState'
        $script:Rest = New-ConnectMock
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
        $script:Sub = [guid]::NewGuid().ToString()
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached: ' + ($script:Unscripted -join ', '))
    }

    It 'is New-StageContext with the values of the standalone recipe and the subscription of the sign-in, built at the first call and not again' {
        Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub.ToUpperInvariant() }
        $state = @{ Context = $null }
        $context = InModuleScope -ModuleName ConnectInstall -Parameters @{ State = $state } -ScriptBlock { Get-ConnectStepContext -State $State }
        $context.Stage | Should -BeExactly 'protect'
        $context.RunId | Should -MatchExactly '^connect-\d{14}$'
        $context.SubscriptionId | Should -BeExactly $script:Sub.ToLowerInvariant() -Because 'New-StageContext stores the subscription in lower case'
        $context.Region | Should -BeExactly 'global'
        $context.SourceCellRg | Should -BeExactly 'connect-scope'
        $context.TwinRg | Should -BeExactly 'connect-no-twin'
        $context.CellType | Should -BeExactly 'validation-twin'
        $context.ArtifactsDir | Should -Not -BeNullOrEmpty
        $context.ArtifactsDir.StartsWith([System.IO.Path]::GetFullPath($script:Temp), [System.StringComparison]::OrdinalIgnoreCase) | Should -BeTrue
        Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse -Because 'the artifacts folder is never created'
        $again = InModuleScope -ModuleName ConnectInstall -Parameters @{ State = $state } -ScriptBlock { Get-ConnectStepContext -State $State }
        [object]::ReferenceEquals($again, $context) | Should -BeTrue
        @(Get-SeamCall 'Get-ConnectSignedInSubscription').Count | Should -Be 1
        @($script:Log | Where-Object { $_ -ceq 'Resolve-TwinContext' }).Count | Should -Be 1
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
    }

    It 'is ConnectConfigError that names SubscriptionId for <Case>, and no context is built' -ForEach $script:BadSubscriptionRow {
        $answer = switch ($Kind) { 'null' { $null } 'empty' { '' } 'text' { 'not-a-guid' } 'zero' { [guid]::Empty.ToString() } default { $script:Sub + "`n" } }
        Set-SeamAnswer 'Get-ConnectSignedInSubscription' ({ $answer }.GetNewClosure())
        $state = @{ Context = $null }
        $failure = Get-Failure { InModuleScope -ModuleName ConnectInstall -Parameters @{ State = $state } -ScriptBlock { Get-ConnectStepContext -State $State } }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $failure.Exception.Message | Should -Match 'SubscriptionId'
        $state['Context'] | Should -BeNullOrEmpty
        @($script:Log | Where-Object { $_ -ceq 'Resolve-TwinContext' }).Count | Should -Be 0
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
    }

    It 'is not built by a plan whose steps make no Azure call, not even to look at the sign-in' {
        $path = New-PlanFile -Step 'arc-onboard', 'connectivity-validate', 'mars-policy' -Option (Get-InstallOption)
        Set-SeamAnswer 'Get-ConnectAgentShow' { [pscustomobject]@{ Available = $true; Status = 'Connected' } }
        Set-SeamAnswer 'Get-ConnectAgentCheck' { [pscustomobject]@{ Available = $true; Total = 2; Unreachable = 0 } }
        Set-SeamAnswer 'Get-ConnectMarsState' { [pscustomobject]@{ Supported = $true; Installed = $true; Registered = $true; EncryptionDone = $true; PolicyPresent = $true } }
        $run = Invoke-InstallCapture { Invoke-ConnectInstall -PlanPath $path -ApprovedPlanSha256 (Get-PlanHashOf $path) -Confirm:$false }
        $run.Failure | Should -BeNullOrEmpty
        @(Get-SeamCall 'Get-ConnectSignedInSubscription').Count | Should -Be 0
        @($script:Log | Where-Object { $_ -ceq 'Resolve-TwinContext' }).Count | Should -Be 0
    }

    It 'fails the step that needs it when there is no sign-in, names SubscriptionId to the owner, makes no call and stops the run there' {
        $path = New-PlanFile -Step 'arc-gateway-create', 'mars-policy' -Option (Get-InstallOption)
        Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $null }
        $run = Invoke-InstallCapture { Invoke-ConnectInstall -PlanPath $path -ApprovedPlanSha256 (Get-PlanHashOf $path) -Confirm:$false }
        $run.Failure | Should -BeNullOrEmpty
        $answer = $run.Result[0]
        $answer.outcome | Should -BeExactly 'failed'
        $answer.stoppedAt | Should -BeExactly 'arc-gateway-create'
        (Get-InstallRow $answer 'arc-gateway-create').reason | Should -BeExactly 'customer-config'
        @($answer.steps).Count | Should -Be 1
        ($run.Text -join "`n") | Should -Match 'SubscriptionId'
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
        @($script:Log | Where-Object { $_ -ceq 'Resolve-TwinContext' }).Count | Should -Be 0
    }
}
