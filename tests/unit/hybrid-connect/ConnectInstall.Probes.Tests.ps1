#Requires -Version 7.4
#Requires -Modules Pester

# Forge Connect install and verify tests, part 6: the small functions that the steps and the checks stand on. The Azure door and what it says (a Key Vault name that is checked
# once more before it becomes an address, the words that a failed call maps to, the versions of a secret read by attributes only, the secret read into a secure string, the
# gateway state), what azcmagent says (the documented members are one constant each and the synthetic fixtures exercise them), the native runner that never
# throws on an exit code, the signature of an installer, the machine state of the MARS agent, the private directory, the generated passphrase, the one masked prompt and the
# one wait. Nothing here reaches Azure or installs anything: the commands of the MARS agent are stubs in the scope of the module, the Azure door runs over the fake az.

BeforeDiscovery {
    $script:VaultNameRow = @(
        @{ Name = 'kv1'; Valid = $true }
        @{ Name = 'kv-synthetic'; Valid = $true }
        @{ Name = ('a' + ('b' * 22) + 'c'); Valid = $true }
        @{ Name = 'kv'; Valid = $false }
        @{ Name = ('a' + ('b' * 23) + 'c'); Valid = $false }
        @{ Name = '1kv'; Valid = $false }
        @{ Name = 'kv-'; Valid = $false }
        @{ Name = 'kv_x'; Valid = $false }
        @{ Name = 'kv.x'; Valid = $false }
        @{ Name = 'kv/../x'; Valid = $false }
        @{ Name = "kv-x`n"; Valid = $false }
        @{ Name = ('kv-' + [char]0x00E9 + 'x'); Valid = $false }
    )
    $script:SecretNameRow = @(
        @{ Name = 'a'; Valid = $true }
        @{ Name = 'mars-passphrase'; Valid = $true }
        @{ Name = ('a' * 127); Valid = $true }
        @{ Name = ('a' * 128); Valid = $false }
        @{ Name = 'a_b'; Valid = $false }
        @{ Name = 'a/b'; Valid = $false }
        @{ Name = 'a?b'; Valid = $false }
        @{ Name = 'a b'; Valid = $false }
        @{ Name = "a`n"; Valid = $false }
    )
    $script:FailureRow = @(
        @{ Status = 404; Code = 'ResourceNotFound'; Word = 'not-found' }
        @{ Status = 404; Code = 'Anything'; Word = 'not-found' }
        @{ Status = 400; Code = 'SecretNotFound'; Word = 'not-found' }
        @{ Status = 403; Code = 'Forbidden'; Word = 'no-access' }
        @{ Status = 401; Code = 'Unauthorized'; Word = 'no-access' }
        @{ Status = 500; Code = 'InternalServerError'; Word = 'error' }
        @{ Status = 409; Code = 'Conflict'; Word = 'error' }
        @{ Status = 429; Code = 'TooManyRequests'; Word = 'error' }
    )
    $script:ShowRow = @(
        @{ CaseName = 'showConnected'; Available = $true; Status = 'Connected' }
        @{ CaseName = 'showDisconnected'; Available = $true; Status = 'Disconnected' }
        @{ CaseName = 'showExpired'; Available = $true; Status = 'Expired' }
        @{ CaseName = 'showNoStatus'; Available = $false; Status = '' }
        @{ CaseName = 'showStatusIsNumber'; Available = $false; Status = '' }
        @{ CaseName = 'showNotJson'; Available = $false; Status = '' }
    )
    $script:CheckRow = @(
        @{ CaseName = 'checkAllReachable'; Available = $true; Total = 2; Unreachable = 0 }
        @{ CaseName = 'checkOneBlocked'; Available = $true; Total = 2; Unreachable = 1 }
        @{ CaseName = 'checkEmpty'; Available = $false; Total = 0; Unreachable = 0 }
        @{ CaseName = 'checkNoReachableMember'; Available = $false; Total = 0; Unreachable = 0 }
        @{ CaseName = 'checkNotJson'; Available = $false; Total = 0; Unreachable = 0 }
    )
    $script:TextRow = @(
        @{ Case = 'a quote and a backslash'; Text = 'CN="Synthetic" \ Signer' }
        @{ Case = 'a control character'; Text = ('a' + [char]1 + 'b' + [char]31 + 'c') }
        @{ Case = 'a line feed, a carriage return and a tab'; Text = "a`nb`rc`td" }
        @{ Case = 'a character above ASCII'; Text = ('caf' + [char]0x00E9) }
        @{ Case = 'a surrogate pair'; Text = ('x' + [char]0xD83D + [char]0xDE00 + 'y') }
        @{ Case = 'the last printable character and the first one beyond it'; Text = ('~' + [char]127) }
        @{ Case = 'nothing'; Text = '' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ConnectInstall.Support.ps1')
    $script:Fixture = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'agent' 'synthetic-agent.json')) | ConvertFrom-Json -AsHashtable
    $script:ModuleAst = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$null)
    $script:KeyVaultVersion = InModuleScope -ModuleName ConnectInstall -ScriptBlock { Get-ConnectApiVersion -Service keyvaultdata }

    function Invoke-InModule {
        param([Parameter(Mandatory)][scriptblock]$Script, [hashtable]$Parameters = @{})
        InModuleScope -ModuleName ConnectInstall -Parameters $Parameters -ScriptBlock $Script
    }

    function Get-FunctionText {
        param([Parameter(Mandatory)][string]$Name)
        foreach ($candidate in $script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
            if ($candidate.Name -ceq $Name) { return $candidate.Extent.Text }
        }
    }

    # A child pwsh that runs the text of one function of the module, so that a test can see how it answers in a process with no owner.
    function Invoke-ChildPwsh {
        param([Parameter(Mandatory)][string]$Command, [string[]]$Argument = @(), [switch]$RedirectInput)
        $info = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        foreach ($item in @('-NoProfile') + $Argument + @('-Command', $Command)) { [void]$info.ArgumentList.Add($item) }
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardInput = [bool]$RedirectInput
        $info.UseShellExecute = $false
        $process = [System.Diagnostics.Process]::Start($info)
        if ($RedirectInput) { $process.StandardInput.Close() }
        $text = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        $text.Trim()
    }
}

AfterAll { Exit-InstallSupport }

Describe 'the Key Vault address' {
    It 'is built from a vault name and a secret name that pass the rules again, as the address of the vault, the path of the secret, the suffix and the api-version constant' {
        $url = Invoke-InModule -Parameters @{ Vault = 'kv-synthetic'; Secret = 'mars-passphrase' } -Script { Get-ConnectKeyVaultUri -VaultName $Vault -SecretName $Secret }
        $url | Should -BeExactly ('https://kv-synthetic.vault.azure.net/secrets/mars-passphrase?api-version=' + $script:KeyVaultVersion)
        $versions = Invoke-InModule -Parameters @{ Vault = 'kv-synthetic'; Secret = 'mars-passphrase' } -Script { Get-ConnectKeyVaultUri -VaultName $Vault -SecretName $Secret -Suffix '/versions' }
        $versions | Should -BeExactly ('https://kv-synthetic.vault.azure.net/secrets/mars-passphrase/versions?api-version=' + $script:KeyVaultVersion)
    }

    It 'takes the vault name <Name> as valid: <Valid>' -ForEach $script:VaultNameRow {
        $failure = Get-Failure { Invoke-InModule -Parameters @{ Vault = $Name } -Script { Get-ConnectKeyVaultUri -VaultName $Vault -SecretName 'a-secret' } }
        if ($Valid) { $failure | Should -BeNullOrEmpty }
        else { $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError' }
    }

    It 'takes the secret name <Name> as valid: <Valid>' -ForEach $script:SecretNameRow {
        $failure = Get-Failure { Invoke-InModule -Parameters @{ Secret = $Name } -Script { Get-ConnectKeyVaultUri -VaultName 'kv-synthetic' -SecretName $Secret } }
        if ($Valid) { $failure | Should -BeNullOrEmpty }
        else { $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError' }
    }
}

Describe 'the words of a failed Azure call' {
    BeforeAll {
        Register-InstallSeam
        $script:Rest = New-InstallRest
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
    }

    It 'says <Word> for the real error of status <Status> and code <Code>' -ForEach $script:FailureRow {
        $record = Get-Failure { Invoke-RestFailure -Status $Status -Code $Code }
        $record.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        Invoke-InModule -Parameters @{ Record = $record } -Script { Get-ConnectRestFailure -ErrorRecord $Record } | Should -BeExactly $Word
    }

    It 'says error for an error that did not come from the Azure door, and never reads a message' {
        $record = Get-Failure { throw 'a plain error that says 404 and Forbidden' }
        Invoke-InModule -Parameters @{ Record = $record } -Script { Get-ConnectRestFailure -ErrorRecord $Record } | Should -BeExactly 'error'
    }

    It 'maps the word of a failed call of Key Vault to key-access, to the given word for a secret that is not there, and to engine-error' {
        foreach ($case in @(@{ Status = 403; Code = 'Forbidden'; Reason = 'key-access' }, @{ Status = 404; Code = 'SecretNotFound'; Reason = 'the-given-word' }, @{ Status = 500; Code = 'x'; Reason = 'engine-error' })) {
            $record = Get-Failure { Invoke-RestFailure -Status $case.Status -Code $case.Code }
            Invoke-InModule -Parameters @{ Record = $record } -Script { Get-ConnectVaultReason -ErrorRecord $Record -NotFound 'the-given-word' } | Should -BeExactly $case.Reason
        }
    }
}

Describe 'the probes of Key Vault, of the gateway and of Defender over the real Azure door' {
    BeforeAll {
        Register-InstallSeam -Real 'Get-ConnectGatewayState', 'Get-ConnectSecretAttribute', 'Get-ConnectKeyVaultSecretText', 'Invoke-ConnectKeyVaultSecretPut', 'Get-ConnectDefenderTier'
        $script:Rest = New-InstallRest
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        New-World
        $script:State = @{ Context = $null }
    }

    AfterEach { @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', ')) }

    It 'says present, disabled, absent, no-access or error for the versions of a secret, and the answer is a word and never a value' {
        $canary = New-ConnectCanary -Kind 'account-key'
        $unique = [regex]::Match($canary, '[0-9a-f]{20,}').Value
        $case = @(
            @{ Body = @{ value = @(@{ value = $canary; attributes = @{ enabled = $true } }) }; Word = 'present' }
            @{ Body = @{ value = @(@{ value = $canary; attributes = @{ enabled = $false } }, @{ attributes = @{ enabled = $true } }) }; Word = 'present' }
            @{ Body = @{ value = @(@{ value = $canary; attributes = @{ enabled = $false } }) }; Word = 'disabled' }
            @{ Body = @{ value = @(@{ attributes = @{ enabled = 'true' } }) }; Word = 'disabled' }
            @{ Body = @{ value = @(@{ attributes = @{ enabled = $false } }); nextLink = 'https://example.invalid/page2' }; Word = 'error' }
            @{ Body = @{ value = @() }; Word = 'absent' }
            @{ Body = @{}; Word = 'absent' }
        )
        foreach ($entry in $case) {
            Reset-InstallRest -Mock $script:Rest
            Add-InstallRoute -Mock $script:Rest -PathPattern 'secrets/mars-passphrase/versions' -Body $entry.Body
            $word = Invoke-InModule -Parameters @{ State = $script:State } -Script { Get-ConnectSecretAttribute -State $State -VaultName 'kv-synthetic' -SecretName 'mars-passphrase' }
            $word | Should -BeExactly $entry.Word
            $word | Should -Not -Match $unique
        }
        foreach ($case in @(@{ Status = 404; Code = 'SecretNotFound'; Word = 'absent' }, @{ Status = 403; Code = 'Forbidden'; Word = 'no-access' }, @{ Status = 500; Code = 'x'; Word = 'error' })) {
            Reset-InstallRest -Mock $script:Rest
            Add-InstallRoute -Mock $script:Rest -PathPattern 'secrets/mars-passphrase/versions' -Status $case.Status -Code $case.Code
            Invoke-InModule -Parameters @{ State = $script:State } -Script { Get-ConnectSecretAttribute -State $State -VaultName 'kv-synthetic' -SecretName 'mars-passphrase' } | Should -BeExactly $case.Word
        }
    }

    It 'lets the error of a missing sign-in through the probe of the versions, and does not call it a missing secret' {
        Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $null }
        $failure = Get-Failure { Invoke-InModule -Parameters @{ State = $script:State } -Script { Get-ConnectSecretAttribute -State $State -VaultName 'kv-synthetic' -SecretName 'mars-passphrase' } }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
    }

    It 'reads the value of a secret into a secure string with one GET of the plain address, and says so when there is no value' {
        $text = 'synthetic secret value'
        Add-InstallRoute -Mock $script:Rest -PathPattern 'secrets/vault-credential' -Body @{ value = $text }
        $secure = Invoke-InModule -Parameters @{ State = $script:State } -Script { Get-ConnectKeyVaultSecretText -State $State -VaultName 'kv-synthetic' -SecretName 'vault-credential' }
        $secure | Should -BeOfType [System.Security.SecureString]
        ConvertFrom-SecureTestText -Secure $secure | Should -BeExactly $text
        $call = @(Get-ConnectMockCall -Mock $script:Rest)
        $call.Count | Should -Be 1
        $call[0].Method | Should -BeExactly 'GET'
        $call[0].Url | Should -BeExactly ('https://kv-synthetic.vault.azure.net/secrets/vault-credential?api-version=' + $script:KeyVaultVersion)
        foreach ($body in @(@{ value = '' }, @{ value = 7 }, @{ value = $null }, @{})) {
            Reset-InstallRest -Mock $script:Rest
            Add-InstallRoute -Mock $script:Rest -PathPattern 'secrets/vault-credential' -Body $body
            $failure = Get-Failure { Invoke-InModule -Parameters @{ State = $script:State } -Script { Get-ConnectKeyVaultSecretText -State $State -VaultName 'kv-synthetic' -SecretName 'vault-credential' } }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        }
    }

    It 'writes a secret with one PUT whose body holds the member value and nothing else' {
        Add-InstallRoute -Mock $script:Rest -Method 'PUT' -PathPattern 'secrets/mars-passphrase' -Body @{}
        $secure = ConvertTo-SecureTestText -Text 'synthetic "quoted" value'
        Invoke-InModule -Parameters @{ State = $script:State; Secure = $secure } -Script { Invoke-ConnectKeyVaultSecretPut -State $State -VaultName 'kv-synthetic' -SecretName 'mars-passphrase' -Value $Secure }
        $call = @(Get-ConnectMockCall -Mock $script:Rest)
        $call.Count | Should -Be 1
        $call[0].Method | Should -BeExactly 'PUT'
        $call[0].Resource | Should -BeExactly 'https://vault.azure.net'
        $body = $call[0].Body | ConvertFrom-Json -AsHashtable
        ($body.Keys -join ',') | Should -BeExactly 'value'
        $body['value'] | Should -BeExactly 'synthetic "quoted" value'
    }

    It 'sends the body of the PUT from a private temp folder, deletes the folder and gives the temp variables back' {
        $temp = Enter-InstallTemp
        try {
            Add-InstallRoute -Mock $script:Rest -Method 'PUT' -PathPattern 'secrets/mars-passphrase' -Body @{}
            $secure = ConvertTo-SecureTestText -Text 'synthetic value of a passphrase'
            Invoke-InModule -Parameters @{ State = $script:State; Secure = $secure } -Script { Invoke-ConnectKeyVaultSecretPut -State $State -VaultName 'kv-synthetic' -SecretName 'mars-passphrase' -Value $Secure }
            $path = @(Get-ConnectMockCall -Mock $script:Rest -Method 'PUT')[0].BodyPath
            $path | Should -Not -BeNullOrEmpty -Because 'the wrapper wrote the body to a file'
            $folder = Split-Path -Parent $path
            (Split-Path -Leaf $folder) | Should -MatchExactly '^forge-connect-[0-9a-f]{32}$'
            (Split-Path -Parent $folder) | Should -BeExactly $temp
            Test-Path -LiteralPath $folder | Should -BeFalse -Because 'the private folder is deleted in finally'
            @(Get-LiveFile -Directory $temp) | Should -HaveCount 0
            foreach ($variable in 'TMP', 'TEMP', 'TMPDIR') { [System.Environment]::GetEnvironmentVariable($variable) | Should -BeExactly $temp -Because "$variable is given back" }
        }
        finally { Exit-InstallTemp }
    }

    It 'deletes the private folder and gives the temp variables back when the PUT fails, and the error holds no value' {
        $temp = Enter-InstallTemp
        try {
            Add-InstallRoute -Mock $script:Rest -Method 'PUT' -PathPattern 'secrets/mars-passphrase' -Status 500 -Code 'InternalServerError'
            $secure = ConvertTo-SecureTestText -Text 'synthetic value of a passphrase'
            $failure = Get-Failure { Invoke-InModule -Parameters @{ State = $script:State; Secure = $secure } -Script { Invoke-ConnectKeyVaultSecretPut -State $State -VaultName 'kv-synthetic' -SecretName 'mars-passphrase' -Value $Secure } }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            $failure.Exception.Message | Should -Not -Match 'synthetic value of a passphrase'
            $path = @(Get-ConnectMockCall -Mock $script:Rest -Method 'PUT')[0].BodyPath
            (Split-Path -Leaf (Split-Path -Parent $path)) | Should -MatchExactly '^forge-connect-[0-9a-f]{32}$'
            Test-Path -LiteralPath (Split-Path -Parent $path) | Should -BeFalse -Because 'the private folder that held the body of the failed call is deleted'
            @(Get-LiveFile -Directory $temp) | Should -HaveCount 0
            foreach ($variable in 'TMP', 'TEMP', 'TMPDIR') { [System.Environment]::GetEnvironmentVariable($variable) | Should -BeExactly $temp -Because "$variable is given back" }
        }
        finally { Exit-InstallTemp }
    }

    It 'points TMP, TEMP and TMPDIR at one private folder that exists while the PUT runs, not at the temp folder of the caller' {
        $temp = Enter-InstallTemp
        try {
            $record = Join-Path $TestDrive ('seen-' + [guid]::NewGuid().ToString('N') + '.txt')
            Mock -ModuleName ConnectInstall Invoke-ConnectRest ({ [System.IO.File]::WriteAllText($record, (@($env:TMP, $env:TEMP, $env:TMPDIR, [System.IO.Directory]::Exists($env:TMP)) -join "`n")) }.GetNewClosure())
            $secure = ConvertTo-SecureTestText -Text 'synthetic value of a passphrase'
            Invoke-InModule -Parameters @{ State = $script:State; Secure = $secure } -Script { Invoke-ConnectKeyVaultSecretPut -State $State -VaultName 'kv-synthetic' -SecretName 'mars-passphrase' -Value $Secure }
            $seen = [System.IO.File]::ReadAllText($record).Split("`n")
            $seen | Should -HaveCount 4
            $seen[0] | Should -Not -BeExactly $temp
            (Split-Path -Leaf $seen[0]) | Should -MatchExactly '^forge-connect-[0-9a-f]{32}$'
            $seen[1] | Should -BeExactly $seen[0]
            $seen[2] | Should -BeExactly $seen[0]
            $seen[3] | Should -BeExactly 'True'
            Test-Path -LiteralPath $seen[0] | Should -BeFalse
        }
        finally { Exit-InstallTemp }
    }

    It 'deletes a file that the call left in its private folder, with the folder' {
        $temp = Enter-InstallTemp
        try {
            $record = Join-Path $TestDrive ('left-' + [guid]::NewGuid().ToString('N') + '.txt')
            Mock -ModuleName ConnectInstall Invoke-ConnectRest ({ [System.IO.File]::WriteAllText((Join-Path $env:TMP 'left-behind.tmp'), 'synthetic'); [System.IO.File]::WriteAllText($record, $env:TMP) }.GetNewClosure())
            $secure = ConvertTo-SecureTestText -Text 'synthetic value of a passphrase'
            Invoke-InModule -Parameters @{ State = $script:State; Secure = $secure } -Script { Invoke-ConnectKeyVaultSecretPut -State $State -VaultName 'kv-synthetic' -SecretName 'mars-passphrase' -Value $Secure }
            Test-Path -LiteralPath ([System.IO.File]::ReadAllText($record)) | Should -BeFalse -Because 'the private folder is deleted with the file that was left in it'
            @(Get-LiveFile -Directory $temp) | Should -HaveCount 0
        }
        finally { Exit-InstallTemp }
    }

    It 'refuses the method <Verb> at the one Azure door before any call; the door is GET and PUT' -ForEach @(
        @{ Verb = 'POST' }
        @{ Verb = 'PATCH' }
        @{ Verb = 'DELETE' }
    ) {
        $failure = Get-Failure { Invoke-InModule -Parameters @{ State = $script:State; Word = $Verb } -Script { Invoke-ConnectRest -State $State -Uri '/subscriptions/x/providers/y?api-version=2024-01-01' -Method $Word } }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -Match '^ParameterArgumentValidationError'
        @(Get-ConnectMockCall -Mock $script:Rest) | Should -HaveCount 0
    }

    It 'reads a gateway into { Exists, Provisioning, Id }: Succeeded, a missing state, not found, refused and failing' {
        $id = $script:GatewayId
        $case = @(
            @{ Route = @{ Body = @{ properties = @{ provisioningState = 'Succeeded' } } }; Exists = $true; Provisioning = 'Succeeded' }
            @{ Route = @{ Body = @{ properties = @{} } }; Exists = $true; Provisioning = '' }
            @{ Route = @{ Body = @{ properties = @{ provisioningState = 7 } } }; Exists = $true; Provisioning = '' }
            @{ Route = @{ Body = @{} }; Exists = $true; Provisioning = '' }
            @{ Route = @{ Status = 404; Code = 'ResourceNotFound' }; Exists = $false; Provisioning = '' }
            @{ Route = @{ Status = 403; Code = 'AuthorizationFailed' }; Exists = $false; Provisioning = 'no-access' }
            @{ Route = @{ Status = 500; Code = 'InternalServerError' }; Exists = $false; Provisioning = 'error' }
        )
        foreach ($entry in $case) {
            Reset-InstallRest -Mock $script:Rest
            $route = $entry.Route
            Add-InstallRoute -Mock $script:Rest -PathPattern 'gateways/gw-synthetic' @route
            $state = Invoke-InModule -Parameters @{ State = $script:State; Option = $script:Option } -Script { Get-ConnectGatewayState -State $State -Option $Option }
            $state.Exists | Should -Be $entry.Exists
            $state.Provisioning | Should -BeExactly $entry.Provisioning
            $state.Id | Should -BeExactly $id
        }
    }

    It 'builds the address of a gateway and of a machine in the subscription of the context, and of nothing else' {
        $url = Invoke-InModule -Parameters @{ State = $script:State } -Script {
            (Get-ConnectGatewayUri -State $State -ResourceGroup 'rg-a' -Collection gateways -Name 'gw-a'), (Get-ConnectGatewayUri -State $State -ResourceGroup 'rg-a' -Collection machines -Name 'host-a')
        }
        $url[0] | Should -BeExactly ('/subscriptions/{0}/resourceGroups/rg-a/providers/Microsoft.HybridCompute/gateways/gw-a' -f $script:Sub)
        $url[1] | Should -BeExactly ('/subscriptions/{0}/resourceGroups/rg-a/providers/Microsoft.HybridCompute/machines/host-a' -f $script:Sub)
        (Get-Failure { Invoke-InModule -Parameters @{ State = $script:State } -Script { Get-ConnectGatewayUri -State $State -ResourceGroup 'rg-a' -Collection vaults -Name 'x' } }) | Should -Not -BeNullOrEmpty
    }

    It 'reads the pricing tier of Defender for Servers as a word: the tier, the empty text, or no-access, and lets a missing sign-in through' {
        foreach ($case in @(@{ Body = @{ properties = @{ pricingTier = 'Standard' } }; Word = 'Standard' }, @{ Body = @{ properties = @{ pricingTier = 'Free' } }; Word = 'Free' }, @{ Body = @{ properties = @{} }; Word = '' }, @{ Body = @{ properties = @{ pricingTier = 3 } }; Word = '' }, @{ Body = @{}; Word = '' }, @{ Status = 403; Code = 'AuthorizationFailed'; Word = 'no-access' }, @{ Status = 500; Code = 'x'; Word = '' })) {
            Reset-InstallRest -Mock $script:Rest
            if ($case.ContainsKey('Status')) { Add-InstallRoute -Mock $script:Rest -PathPattern 'pricings/VirtualMachines' -Status $case.Status -Code $case.Code }
            else { Add-InstallRoute -Mock $script:Rest -PathPattern 'pricings/VirtualMachines' -Body $case.Body }
            Invoke-InModule -Parameters @{ State = $script:State } -Script { Get-ConnectDefenderTier -State $State } | Should -BeExactly $case.Word
        }
        Reset-InstallState
        Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $null }
        (Get-Failure { Invoke-InModule -Parameters @{ State = @{ Context = $null } } -Script { Get-ConnectDefenderTier -State $State } }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
    }
}

Describe 'what azcmagent says' {
    BeforeAll { Register-InstallSeam -Real 'Get-ConnectAgentShow', 'Get-ConnectAgentCheck' }

    BeforeEach { Reset-InstallState }

    AfterEach { @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', ')) }

    It 'reads azcmagent show -j of the case <CaseName> as Available <Available> and Status ''<Status>''' -ForEach $script:ShowRow {
        $result = New-NativeResult -Output @($script:Fixture[$CaseName])
        Set-SeamAnswer 'Invoke-ConnectNative' ({ $result }.GetNewClosure())
        $show = Invoke-InModule -Script { Get-ConnectAgentShow }
        $show.Available | Should -Be $Available
        $show.Status | Should -BeExactly $Status
        $call = @(Get-SeamCall 'Invoke-ConnectNative')
        $call.Count | Should -Be 1
        $call[0].Bound.FilePath | Should -BeExactly 'azcmagent'
        ($call[0].Bound.Argument -join ' ') | Should -BeExactly 'show -j'
    }

    It 'reads the lines of a JSON document that azcmagent wrote on several lines' {
        $result = New-NativeResult -Output @('{', '  "status": "Connected",', '  "lastHeartbeat": "2026-11-10T08:00:00Z"', '}')
        Set-SeamAnswer 'Invoke-ConnectNative' ({ $result }.GetNewClosure())
        (Invoke-InModule -Script { Get-ConnectAgentShow }).Status | Should -BeExactly 'Connected'
    }

    It 'is not Available when azcmagent is missing, exits with an error or says nothing' {
        foreach ($result in @((New-NativeResult -Missing), (New-NativeResult -ExitCode 1 -Output @($script:Fixture['showConnected'])), (New-NativeResult -Output @()), (New-NativeResult -Output @('')))) {
            Reset-InstallState
            Set-SeamAnswer 'Invoke-ConnectNative' ({ $result }.GetNewClosure())
            (Invoke-InModule -Script { Get-ConnectAgentShow }).Available | Should -BeFalse
        }
    }

    It 'counts the endpoints of azcmagent check --json of the case <CaseName>: Available <Available>, <Total> in all, <Unreachable> not reachable' -ForEach $script:CheckRow {
        $result = New-NativeResult -Output @($script:Fixture[$CaseName])
        Set-SeamAnswer 'Invoke-ConnectNative' ({ $result }.GetNewClosure())
        $check = Invoke-InModule -Script { Get-ConnectAgentCheck }
        $check.Available | Should -Be $Available
        $check.Total | Should -Be $Total
        $check.Unreachable | Should -Be $Unreachable
        $call = @(Get-SeamCall 'Invoke-ConnectNative')
        $call[0].Bound.FilePath | Should -BeExactly 'azcmagent'
        ($call[0].Bound.Argument -join ' ') | Should -BeExactly 'check --json'
    }

    It 'reads the list of endpoints from a document that wraps it, and takes an exit code of 0 or 1 as an answer and any other as none' {
        $wrapped = '{"endpoints":[{"reachable":true},{"reachable":false},{"reachable":false}]}'
        foreach ($case in @(@{ Code = 0; Available = $true }, @{ Code = 1; Available = $true }, @{ Code = 2; Available = $false }, @{ Code = 255; Available = $false })) {
            Reset-InstallState
            $result = New-NativeResult -ExitCode $case.Code -Output @($wrapped)
            Set-SeamAnswer 'Invoke-ConnectNative' ({ $result }.GetNewClosure())
            $check = Invoke-InModule -Script { Get-ConnectAgentCheck }
            $check.Available | Should -Be $case.Available
            if ($case.Available) { $check.Total | Should -Be 3; $check.Unreachable | Should -Be 2 }
        }
    }

    It 'does not count an endpoint whose reachable member is not true or false' {
        $result = New-NativeResult -Output @('[{"reachable":"yes"},{"reachable":1},{"reachable":true}]')
        Set-SeamAnswer 'Invoke-ConnectNative' ({ $result }.GetNewClosure())
        $check = Invoke-InModule -Script { Get-ConnectAgentCheck }
        $check.Total | Should -Be 1
        $check.Unreachable | Should -Be 0
    }
}

Describe 'the native runner' {
    It 'answers the lines that a command wrote, its exit code and that it was found, and takes its error output as lines too' {
        $pwsh = (Get-Process -Id $PID).Path
        $result = Invoke-InModule -Parameters @{ Pwsh = $pwsh } -Script { Invoke-ConnectNative -FilePath $Pwsh -Argument @('-NoProfile', '-NonInteractive', '-Command', '[Console]::Out.WriteLine("one"); [Console]::Error.WriteLine("two"); exit 3') }
        $result.Missing | Should -BeFalse
        $result.ExitCode | Should -Be 3
        ($result.Output -join ',') | Should -Match 'one'
        ($result.Output -join ',') | Should -Match 'two'
    }

    It 'does not throw on an exit code, whatever the preferences of the caller say' {
        $pwsh = (Get-Process -Id $PID).Path
        $before = @{ Native = $global:PSNativeCommandUseErrorActionPreference; Action = $global:ErrorActionPreference }
        try {
            $global:PSNativeCommandUseErrorActionPreference = $true
            $global:ErrorActionPreference = 'Stop'
            $result = Invoke-InModule -Parameters @{ Pwsh = $pwsh } -Script { Invoke-ConnectNative -FilePath $Pwsh -Argument @('-NoProfile', '-NonInteractive', '-Command', 'exit 5') }
        }
        finally {
            $global:PSNativeCommandUseErrorActionPreference = $before.Native
            $global:ErrorActionPreference = $before.Action
        }
        $result.ExitCode | Should -Be 5
    }

    It 'answers Missing for a command that is not there, and runs nothing' {
        $result = Invoke-InModule -Script { Invoke-ConnectNative -FilePath 'forge-connect-no-such-command' -Argument @('x') }
        $result.Missing | Should -BeTrue
        $result.ExitCode | Should -Be -1
        @($result.Output).Count | Should -Be 0
    }

    It 'with -Interactive shows the output and keeps none of it, and still answers the exit code' {
        $pwsh = (Get-Process -Id $PID).Path
        $result = Invoke-InModule -Parameters @{ Pwsh = $pwsh } -Script { Invoke-ConnectNative -FilePath $Pwsh -Argument @('-NoProfile', '-NonInteractive', '-Command', 'exit 4') -Interactive }
        $result.ExitCode | Should -Be 4
        @($result.Output).Count | Should -Be 0
        $result.Missing | Should -BeFalse
    }
}

Describe 'the sign-in of the Azure CLI' {
    BeforeAll {
        function Write-AzStub {
            param([Parameter(Mandatory)][string]$Output, [int]$Code = 0)
            if ($IsWindows) { [System.IO.File]::WriteAllText((Join-Path $script:StubDirectory 'az.cmd'), "@echo off`r`necho $Output`r`nexit /b $Code`r`n") }
            else {
                $script = Join-Path $script:StubDirectory 'az'
                [System.IO.File]::WriteAllText($script, "#!/bin/sh`necho '$Output'`nexit $Code`n")
                [System.IO.File]::SetUnixFileMode($script, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
            }
            $env:PATH = $script:StubDirectory + [System.IO.Path]::PathSeparator + $script:PathBefore
        }
    }

    BeforeEach {
        $script:StubDirectory = Join-Path $TestDrive ('az-stub-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:StubDirectory
        $script:PathBefore = $env:PATH
    }

    AfterEach { $env:PATH = $script:PathBefore }

    It 'is the id that az account show --query id -o tsv answers, trimmed, and $null for no answer, an error or the guard of the offline run' {
        $id = [guid]::NewGuid().ToString()
        Write-AzStub -Output $id
        Invoke-InModule -Script { Get-ConnectSignedInSubscription } | Should -BeExactly $id
        Write-AzStub -Output $id -Code 1
        Invoke-InModule -Script { Get-ConnectSignedInSubscription } | Should -BeNullOrEmpty
        $env:PATH = $script:PathBefore
        Invoke-InModule -Script { Get-ConnectSignedInSubscription } | Should -BeNullOrEmpty -Because 'the shim of the offline guard exits with an error'
    }
}

Describe 'the Authenticode signature of an installer' {
    It 'is NotSigned with no signer for a file that nobody signed, on a host that can check it, and NotSupported where it cannot' {
        $path = New-InstallerFile
        $signature = Invoke-InModule -Parameters @{ Path = $path } -Script { Get-ConnectInstallerSignature -Path $Path }
        $signature.Subject | Should -BeExactly ''
        $signature.Thumbprint | Should -BeExactly ''
        if ($IsWindows) { $signature.Status | Should -Not -BeExactly 'Valid' } else { $signature.Status | Should -BeExactly 'NotSupported' }
    }

    It 'maps the status, the subject and the thumbprint of the signer certificate (a stand-in command is defined for the length of the test where the host has none)' {
        $created = $false
        if ($null -eq (Get-Command -Name 'Get-AuthenticodeSignature' -ErrorAction SilentlyContinue)) {
            function global:Get-AuthenticodeSignature {
                param([string]$LiteralPath)
                $null = $LiteralPath
            }
            $created = $true
        }
        try {
            Mock -ModuleName ConnectInstall Get-AuthenticodeSignature -MockWith { [pscustomobject]@{ Status = 'Valid'; SignerCertificate = [pscustomobject]@{ Subject = 'CN=Synthetic Signer'; Thumbprint = ('AB' * 20) } } }
            $signature = Invoke-InModule -Parameters @{ Path = (New-InstallerFile) } -Script { Get-ConnectInstallerSignature -Path $Path }
        }
        finally { if ($created) { Remove-Item -LiteralPath 'Function:\Get-AuthenticodeSignature' -ErrorAction SilentlyContinue } }
        $signature.Status | Should -BeExactly 'Valid'
        $signature.Subject | Should -BeExactly 'CN=Synthetic Signer'
        $signature.Thumbprint | Should -BeExactly ('AB' * 20)
    }

    It 'asks the host whether it is Windows, and answers what the host is' {
        Invoke-InModule -Script { Test-ConnectWindowsHost } | Should -Be $IsWindows
    }
}

Describe 'the state of the MARS agent' {
    BeforeAll {
        $script:EncryptionMember = Invoke-InModule -Script { $script:MarsEncryptionMember }
        $script:RegistryPath = Invoke-InModule -Script { $script:MarsRegistryPath }
        $script:VersionPath = Invoke-InModule -Script { $script:WindowsVersionRegistryPath }
    }

    Context 'on a host that the test makes Windows or not' {
        BeforeAll {
            # Get-Service exists on Windows only: where the host has none, a stand-in lets Pester mock it.
            $script:ServiceStandIn = $false
            if ($null -eq (Get-Command -Name 'Get-Service' -ErrorAction SilentlyContinue)) {
                function global:Get-Service {
                    param([string]$Name)
                    $null = $Name
                }
                $script:ServiceStandIn = $true
            }
            Mock -ModuleName ConnectInstall Test-ConnectWindowsHost -MockWith { & $script:WindowsAnswer }
            Mock -ModuleName ConnectInstall Import-Module -MockWith { & $script:ImportAnswer }
            Mock -ModuleName ConnectInstall Get-Service -MockWith { & $script:ServiceAnswer }
            Mock -ModuleName ConnectInstall Get-ItemProperty -MockWith {
                if ($LiteralPath -ceq $script:VersionPath) { & $script:VersionAnswer }
                elseif ($LiteralPath -ceq $script:RegistryPath) { & $script:RegistryAnswer }
                else { throw 'a path that the module has no reason to read' }
            }
            function global:Get-OBMachineSetting { $setting = [pscustomobject]@{ Other = 1 }; if ($script:TestEncrypted) { $setting | Add-Member -NotePropertyName $script:EncryptionMember -NotePropertyValue 'set' }; $setting }
            function global:Get-OBPolicy { if ($script:TestPolicy) { [pscustomobject]@{ Name = 'p' } } }
        }

        AfterAll {
            Remove-Item -LiteralPath 'Function:\Get-OBMachineSetting', 'Function:\Get-OBPolicy' -ErrorAction SilentlyContinue
            if ($script:ServiceStandIn) { Remove-Item -LiteralPath 'Function:\Get-Service' -ErrorAction SilentlyContinue }
        }

        BeforeEach {
            $script:WindowsAnswer = { $true }
            $script:ImportAnswer = { throw 'no MSOnlineBackup here' }
            $script:ServiceAnswer = { [pscustomobject]@{ Name = 'OBEngine' } }
            $script:VersionAnswer = { [pscustomobject]@{ InstallationType = 'Server' } }
            $script:RegistryAnswer = { [pscustomobject]@{ ResourceId = 'synthetic vault' } }
            $script:TestEncrypted = $false
            $script:TestPolicy = $false
        }

        It 'is Supported false, and nothing else known, on a host that is not Windows, and reads nothing of it' {
            $script:WindowsAnswer = { $false }
            $script:ServiceAnswer = { throw 'a host that is not Windows has no service to ask' }
            $script:VersionAnswer = { throw 'a host that is not Windows has no registry to read' }
            $state = Invoke-InModule -Script { Get-ConnectMarsState }
            $state.Supported | Should -BeFalse
            foreach ($name in @('Installed', 'Registered', 'EncryptionDone', 'PolicyPresent')) { $state.$name | Should -BeNullOrEmpty -Because $name }
        }

        It 'is Supported true for an installation type of <Type>, false for Server Core, and the comparison is as written' -ForEach @(
            @{ Type = 'Server'; Supported = $true }, @{ Type = 'Client'; Supported = $true }, @{ Type = 'Server Core'; Supported = $false }, @{ Type = 'server core'; Supported = $true }
        ) {
            $script:VersionAnswer = { [pscustomobject]@{ InstallationType = $Type } }
            (Invoke-InModule -Script { Get-ConnectMarsState }).Supported | Should -Be $Supported
        }

        It 'is Supported unknown when the installation type cannot be read' {
            $script:VersionAnswer = { throw 'no registry' }
            (Invoke-InModule -Script { Get-ConnectMarsState }).Supported | Should -BeNullOrEmpty
        }

        It 'is Installed false and the rest unknown when there is no service of the agent' {
            $script:ServiceAnswer = { throw [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('no such service'), 'NoServiceFoundForGivenName,Microsoft.PowerShell.Commands.GetServiceCommand', [System.Management.Automation.ErrorCategory]::ObjectNotFound, 'OBEngine') }
            $state = Invoke-InModule -Script { Get-ConnectMarsState }
            $state.Installed | Should -BeFalse
            $state.Registered | Should -BeNullOrEmpty
            $state.EncryptionDone | Should -BeNullOrEmpty
            $state.PolicyPresent | Should -BeNullOrEmpty
        }

        It 'is Installed unknown when the service cannot be asked' {
            $script:ServiceAnswer = { throw 'access denied' }
            (Invoke-InModule -Script { Get-ConnectMarsState }).Installed | Should -BeNullOrEmpty
        }

        It 'reads the registration: true for a value, false for an empty value, a key or a value that is not there, unknown for any other failure' {
            (Invoke-InModule -Script { Get-ConnectMarsState }).Registered | Should -BeTrue
            $script:RegistryAnswer = { [pscustomobject]@{ ResourceId = '' } }
            (Invoke-InModule -Script { Get-ConnectMarsState }).Registered | Should -BeFalse
            $script:RegistryAnswer = { throw [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('no such key'), 'PathNotFound,Microsoft.PowerShell.Commands.GetItemPropertyCommand', [System.Management.Automation.ErrorCategory]::ObjectNotFound, 'key') }
            (Invoke-InModule -Script { Get-ConnectMarsState }).Registered | Should -BeFalse
            $script:RegistryAnswer = { throw [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('no such value'), 'System.Management.Automation.PSArgumentException,Microsoft.PowerShell.Commands.GetItemPropertyCommand', [System.Management.Automation.ErrorCategory]::InvalidArgument, 'value') }
            (Invoke-InModule -Script { Get-ConnectMarsState }).Registered | Should -BeFalse
            $script:RegistryAnswer = { throw 'access denied' }
            (Invoke-InModule -Script { Get-ConnectMarsState }).Registered | Should -BeNullOrEmpty
        }

        It 'is unknown for the encryption and the policy when the module of the agent cannot be loaded' {
            $state = Invoke-InModule -Script { Get-ConnectMarsState }
            $state.EncryptionDone | Should -BeNullOrEmpty
            $state.PolicyPresent | Should -BeNullOrEmpty
        }

        It 'reads the encryption and the policy from the cmdlets of the agent: true when the setting has the member and a policy is there, false when not' {
            $script:ImportAnswer = { }
            $script:TestEncrypted = $true
            $script:TestPolicy = $true
            $yes = Invoke-InModule -Script { Get-ConnectMarsState }
            $yes.EncryptionDone | Should -BeTrue
            $yes.PolicyPresent | Should -BeTrue
            $script:TestEncrypted = $false
            $script:TestPolicy = $false
            $no = Invoke-InModule -Script { Get-ConnectMarsState }
            $no.EncryptionDone | Should -BeFalse
            $no.PolicyPresent | Should -BeFalse
        }
    }
}

Describe 'the commands of the MARS agent' {
    BeforeAll {
        Mock -ModuleName ConnectInstall Import-Module -MockWith { }
        function global:Start-OBRegistration {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', '')]
            [CmdletBinding(SupportsShouldProcess)]
            param([string]$VaultCredentials)
            if ($PSCmdlet.ShouldProcess('synthetic vault', 'register')) {
                $script:TestRegistration = [pscustomobject]@{ File = $VaultCredentials; ConfirmOff = [bool]($PSBoundParameters.ContainsKey('Confirm') -and -not $PSBoundParameters['Confirm'].IsPresent) }
            }
        }
        function global:Set-OBMachineSetting {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', '')]
            [CmdletBinding(SupportsShouldProcess)]
            param([object]$EncryptionPassphrase, [string]$KeyVaultUri, [string]$SecurityPin)
            $names = @($PSBoundParameters.Keys | Where-Object { $_ -cne 'Confirm' } | Sort-Object)
            if ($PSCmdlet.ShouldProcess('synthetic machine', 'set the encryption')) {
                $script:TestSetting = [pscustomobject]@{ Names = $names; Passphrase = $EncryptionPassphrase; Uri = $KeyVaultUri; Pin = $SecurityPin; ConfirmOff = [bool]($PSBoundParameters.ContainsKey('Confirm') -and -not $PSBoundParameters['Confirm'].IsPresent) }
            }
        }
    }

    AfterAll { Remove-Item -LiteralPath 'Function:\Start-OBRegistration', 'Function:\Set-OBMachineSetting' -ErrorAction SilentlyContinue }

    It 'registers with the file that it is given, and with nothing else' {
        Invoke-InModule -Script { Invoke-ConnectMarsRegistration -FilePath 'C:\synthetic\vault.credentials' }
        $script:TestRegistration.File | Should -BeExactly 'C:\synthetic\vault.credentials'
        $script:TestRegistration.ConfirmOff | Should -BeTrue -Because 'the cmdlet of the agent must not ask a question of its own'
    }

    It 'sets the encryption with the passphrase as the secure string that it was given, the vault address, and the PIN as text only when there is one' {
        $passphrase = ConvertTo-SecureTestText -Text 'synthetic passphrase'
        $pin = ConvertTo-SecureTestText -Text 'synthetic pin'
        Invoke-InModule -Parameters @{ P = $passphrase; N = $pin } -Script { Invoke-ConnectMarsEncryption -Material @{ Passphrase = $P; Pin = $N } -KeyVaultUri 'https://kv-synthetic.vault.azure.net/' }
        $with = $script:TestSetting
        ($with.Names -join ',') | Should -BeExactly 'EncryptionPassphrase,KeyVaultUri,SecurityPin'
        [object]::ReferenceEquals($with.Passphrase, $passphrase) | Should -BeTrue
        $with.Uri | Should -BeExactly 'https://kv-synthetic.vault.azure.net/'
        $with.Pin | Should -BeExactly 'synthetic pin'
        $with.ConfirmOff | Should -BeTrue -Because 'the cmdlet of the agent must not ask a question of its own'
        $empty = ConvertTo-SecureTestText -Text ''
        Invoke-InModule -Parameters @{ P = $passphrase; N = $empty } -Script { Invoke-ConnectMarsEncryption -Material @{ Passphrase = $P; Pin = $N } -KeyVaultUri 'https://kv-synthetic.vault.azure.net/' }
        ($script:TestSetting.Names -join ',') | Should -BeExactly 'EncryptionPassphrase,KeyVaultUri'
        Invoke-InModule -Parameters @{ P = $passphrase } -Script { Invoke-ConnectMarsEncryption -Material @{ Passphrase = $P } -KeyVaultUri 'https://kv-synthetic.vault.azure.net/' }
        ($script:TestSetting.Names -join ',') | Should -BeExactly 'EncryptionPassphrase,KeyVaultUri'
    }
}

Describe 'the private directory, the passphrase, the prompt and the wait' {
    BeforeEach { $script:Temp = Enter-InstallTemp }

    AfterEach { Exit-InstallTemp }

    It 'creates a new directory with an unguessable name under the temp folder that only the current user can use' {
        $first = Invoke-InModule -Script { Initialize-ConnectPrivateDirectory }
        $second = Invoke-InModule -Script { Initialize-ConnectPrivateDirectory }
        $first | Should -Not -BeExactly $second
        foreach ($path in @($first, $second)) {
            Test-Path -LiteralPath $path -PathType Container | Should -BeTrue
            (Split-Path -Leaf $path) | Should -MatchExactly '^forge-connect-[0-9a-f]{32}$'
            (Split-Path -Parent $path) | Should -BeExactly ([System.IO.Path]::GetFullPath($script:Temp).TrimEnd([System.IO.Path]::DirectorySeparatorChar))
        }
        if ($IsWindows) {
            $acl = [System.IO.FileSystemAclExtensions]::GetAccessControl([System.IO.DirectoryInfo]::new($first))
            $acl.AreAccessRulesProtected | Should -BeTrue -Because 'no rule is inherited'
            $rule = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
            $rule.Count | Should -Be 1
            $rule[0].IdentityReference.Value | Should -BeExactly ([System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
            $rule[0].AccessControlType | Should -BeExactly 'Allow'
            ([int]$rule[0].FileSystemRights -band 0x1F01FF) | Should -Be 0x1F01FF -Because 'full control'
        }
        else {
            [System.IO.File]::GetUnixFileMode($first) | Should -Be ([System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
        }
        foreach ($path in @($first, $second)) { [System.IO.Directory]::Delete($path, $false) }
    }

    It 'generates 32 characters of printable ASCII from the cryptographic generator as a read-only secure string, and never the same twice' {
        $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $alphabet = Invoke-InModule -Script { $script:PassphraseAlphabet }
        for ($index = 0; $index -lt 25; $index++) {
            $secure = Invoke-InModule -Script { Get-ConnectGeneratedPassphrase }
            $secure | Should -BeOfType [System.Security.SecureString]
            $secure.IsReadOnly() | Should -BeTrue
            $secure.Length | Should -Be 32
            $text = ConvertFrom-SecureTestText -Secure $secure
            foreach ($character in $text.ToCharArray()) { $alphabet.Contains([string]$character) | Should -BeTrue -Because 'every character is in the alphabet of the module' }
            [void]$seen.Add($text)
            $secure.Dispose()
        }
        $seen.Count | Should -Be 25
        @($alphabet.ToCharArray() | Where-Object { [int]$_ -lt 33 -or [int]$_ -gt 126 }).Count | Should -Be 0 -Because 'Learn: ASCII, at most 127 characters, and no space'
        $alphabet.Length | Should -BeGreaterThan 40
    }

    It 'builds a secure string character by character, reads it back, and refuses nothing that it is given' {
        $text = 'a "quoted" value with ' + [char]0x00E9 + ' and a tab' + "`t"
        $secure = Invoke-InModule -Parameters @{ Text = $text } -Script { ConvertTo-ConnectSecureText -Text $Text }
        $secure.IsReadOnly() | Should -BeTrue
        (Invoke-InModule -Parameters @{ Secure = $secure } -Script { ConvertFrom-ConnectSecureText -Secure $Secure }) | Should -BeExactly $text
    }

    It 'asks the owner for one masked entry: Read-Host with -AsSecureString, and no other command that reads' {
        $text = Get-FunctionText -Name 'Read-ConnectOwnerEntry'
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
        $command = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $command.Count | Should -Be 1
        $command[0].GetCommandName() | Should -BeExactly 'Read-Host'
        @($command[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName }) | Should -Contain 'AsSecureString'
        (Get-Command -Name Read-Host).Parameters.ContainsKey('AsSecureString') | Should -BeTrue
    }

    It 'says that no owner is present in a process that was started with -NonInteractive, and in one whose input is redirected' {
        $definition = Get-FunctionText -Name 'Test-ConnectOwnerPresent'
        $command = $definition + '; Test-ConnectOwnerPresent'
        Invoke-ChildPwsh -Command $command -Argument @('-NonInteractive') | Should -BeExactly 'False'
        Invoke-ChildPwsh -Command $command -RedirectInput | Should -BeExactly 'False'
    }

    It 'prints the instructions of a manual step on the information stream only' {
        $step = [pscustomobject]@{ id = 'mars-policy'; whatIf = 'Configure the policy.' }
        $captured = @(Invoke-InModule -Parameters @{ Step = $step } -Script { Write-ConnectInstruction -Step $Step } 6>&1 5>&1 4>&1 3>&1 2>&1)
        @($captured | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] }).Count | Should -Be 0
        @($captured).Count | Should -Be 1
        [string]$captured[0].MessageData | Should -BeExactly 'mars-policy: Configure the policy.'
    }

    It 'waits for a number of seconds from 0 to 600, and refuses any other without waiting' {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        Invoke-InModule -Script { Wait-ConnectPoll -Second 0 }
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 1
        foreach ($bad in @(-1, 601)) { (Get-Failure { Invoke-InModule -Parameters @{ Second = $bad } -Script { Wait-ConnectPoll -Second $Second } }) | Should -Not -BeNullOrEmpty -Because "$bad seconds" }
    }

    It 'writes a JSON string of the case <Case> that is printable ASCII and reads back as the text that it was given' -ForEach $script:TextRow {
        $json = Invoke-InModule -Parameters @{ Text = $Text } -Script { ConvertTo-ConnectJsonString -Text $Text }
        $json | Should -MatchExactly '^"[ -~]*"$'
        [string]($json | ConvertFrom-Json) | Should -BeExactly $Text
    }
}
