#Requires -Version 7.4
#Requires -Modules Pester

# Forge Connect install and verify tests, part 4: the steps that handle a secret (mars-register and mars-encrypt), the run of a plan whose steps are all satisfied, the
# gateway create-and-poll over the real Azure door, and what the module never does. The passphrase is generated and stored in Key Vault BEFORE the
# registration and is never printed; mars-register reads the credential secret from Key Vault into a directory that only the current user can read, calls the registration
# and deletes the file in finally (after success, after failure and after a throw); mars-register ends partial(manual-steps) until mars-encrypt is done; mars-encrypt is
# owner-operated and host-only: the passphrase is read from Key Vault into a secure string, the Security PIN is typed at a masked prompt, nothing is stored, and a session
# without an owner ends the step manual-pending; the PIN is never a parameter. Canaries (a vault credential, a passphrase and a PIN, each built at run time) go through
# the whole run, and none may appear in any stream, any answer, the transcript, the plan or any file that is left. Nothing here reaches Azure or the machine.

BeforeDiscovery {
    $script:AttributeRow = @(
        @{ Word = 'disabled'; Reason = 'passphrase' }
        @{ Word = 'no-access'; Reason = 'key-access' }
        @{ Word = 'error'; Reason = 'engine-error' }
    )
    $script:RestFailureRow = @(
        @{ Status = 403; Code = 'Forbidden'; Reason = 'key-access' }
        @{ Status = 404; Code = 'SecretNotFound'; Reason = 'customer-config' }
        @{ Status = 500; Code = 'InternalServerError'; Reason = 'engine-error' }
    )
    $script:EncryptFailureRow = @(
        @{ Status = 403; Code = 'Forbidden'; Reason = 'key-access' }
        @{ Status = 404; Code = 'SecretNotFound'; Reason = 'passphrase' }
        @{ Status = 500; Code = 'InternalServerError'; Reason = 'engine-error' }
    )
    $script:SecretFileFunction = @('WriteAllText', 'WriteAllBytes', 'Out-File', 'Set-Content', 'Add-Content', 'Export-Clixml', 'Tee-Object', 'Start-Transcript', 'ConvertFrom-SecureString', 'Write-Host') | ForEach-Object { @{ Token = $_ } }
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ConnectInstall.Support.ps1')
    $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
    $script:KeyVaultVersion = InModuleScope -ModuleName ConnectInstall -ScriptBlock { Get-ConnectApiVersion -Service keyvaultdata }

    function Get-UniqueRun {
        param([Parameter(Mandatory)][string]$Canary)
        [regex]::Match($Canary, '[0-9a-f]{20,}').Value
    }

    function Get-VaultUrl {
        param([Parameter(Mandatory)][string]$Secret, [string]$Suffix = '')
        'https://kv-synthetic.vault.azure.net/secrets/{0}{1}?api-version={2}' -f $Secret, $Suffix, $script:KeyVaultVersion
    }

    # The vault credential file is XML: a line feed, a carriage return and a character above ASCII prove that it is written verbatim, as UTF-8 without a byte order mark.
    function Get-CredentialText {
        "<VaultCredentials>`r`n  <Subject>synthetic $([char]0x00E9) credential</Subject>`n</VaultCredentials>"
    }
}

AfterAll { Exit-InstallSupport }

Describe 'mars-register' {
    BeforeAll {
        Register-InstallSeam
        $script:Rest = New-InstallRest
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
        New-World
        $script:Path = New-PlanFile -Step 'mars-register' -Option $script:Option
        $script:Passphrase = ConvertTo-SecureTestText -Text 'synthetic passphrase of the test'
        $script:CredentialText = Get-CredentialText
        $script:CredentialObject = $null
        $script:Attribute = 'absent'
        $script:Registration = $null
        $script:RegistrationFails = $false
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -Installed $true -Registered $false -EncryptionDone $false }
        Set-SeamAnswer 'Get-ConnectSecretAttribute' { $script:Attribute }
        Set-SeamAnswer 'Get-ConnectGeneratedPassphrase' { $script:Passphrase }
        Set-SeamAnswer 'Invoke-ConnectKeyVaultSecretPut' { }
        Set-SeamAnswer 'Get-ConnectKeyVaultSecretText' {
            $script:CredentialObject = ConvertTo-SecureTestText -Text $script:CredentialText
            $script:CredentialObject
        }
        Set-SeamAnswer 'Invoke-ConnectMarsRegistration' {
            param($Bound)
            $file = $Bound.FilePath
            $script:Registration = [pscustomobject]@{
                File      = $file
                Directory = (Split-Path -Parent $file)
                Exists    = (Test-Path -LiteralPath $file)
                Bytes     = [System.IO.File]::ReadAllBytes($file)
                Listing   = @(Get-ChildItem -LiteralPath (Split-Path -Parent $file) -Force | ForEach-Object { $_.Name })
            }
            if ($script:RegistrationFails) { throw 'the registration failed' }
        }
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', '))
    }

    It 'stores the passphrase in Key Vault first, then reads the credential, then registers, in that order and in no other' {
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        $order = @('Get-ConnectSecretAttribute', 'Get-ConnectGeneratedPassphrase', 'Invoke-ConnectKeyVaultSecretPut', 'Get-ConnectKeyVaultSecretText', 'Invoke-ConnectMarsRegistration')
        $index = @($order | ForEach-Object { $script:Log.IndexOf($_) })
        @($index | Where-Object { $_ -lt 0 }).Count | Should -Be 0 -Because 'every one of the five calls was made'
        for ($step = 1; $step -lt $index.Count; $step++) { $index[$step] | Should -BeGreaterThan $index[$step - 1] -Because "$($order[$step]) comes after $($order[$step - 1])" }
        @(Get-SeamCall 'Invoke-ConnectKeyVaultSecretPut').Count | Should -Be 1
        $answer.outcome | Should -BeExactly 'partial'
    }

    It 'puts the generated passphrase, as the secure string that was generated, into the secret that the plan names, in the vault that the plan names' {
        $null = Get-RunAnswer (Invoke-Apply $script:Path)
        $put = @(Get-SeamCall 'Invoke-ConnectKeyVaultSecretPut')[0]
        $put.Bound.VaultName | Should -BeExactly 'kv-synthetic'
        $put.Bound.SecretName | Should -BeExactly 'mars-passphrase'
        [object]::ReferenceEquals($put.Bound.Value, $script:Passphrase) | Should -BeTrue
        $put.Bound.Value | Should -BeOfType [System.Security.SecureString]
        $read = @(Get-SeamCall 'Get-ConnectKeyVaultSecretText')[0]
        $read.Bound.VaultName | Should -BeExactly 'kv-synthetic'
        $read.Bound.SecretName | Should -BeExactly 'vault-credential'
    }

    It 'registers with a file that holds the credential verbatim as UTF-8 without a byte order mark, alone in a new directory of the temp folder, and ends partial with manual-steps' {
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        $row = Get-InstallRow $answer 'mars-register'
        $row.outcome | Should -BeExactly 'partial'
        $row.reason | Should -BeExactly 'manual-steps'
        $answer.outcome | Should -BeExactly 'partial'
        $answer.stoppedAt | Should -BeExactly ''
        $seen = $script:Registration
        $seen.Exists | Should -BeTrue
        $seen.Bytes | Should -Be ([System.Text.UTF8Encoding]::new($false).GetBytes($script:CredentialText))
        $seen.Listing -join ',' | Should -BeExactly 'vault.credentials' -Because 'the file is alone in its directory'
        (Split-Path -Parent $seen.Directory) | Should -BeExactly ([System.IO.Path]::GetFullPath($script:Temp).TrimEnd([System.IO.Path]::DirectorySeparatorChar))
        (Split-Path -Leaf $seen.Directory) | Should -MatchExactly '^forge-connect-[0-9a-f]{32}$'
    }

    It 'deletes the file and its directory after a success, and releases both secure strings' {
        $null = Get-RunAnswer (Invoke-Apply $script:Path)
        Test-Path -LiteralPath $script:Registration.File | Should -BeFalse
        Test-Path -LiteralPath $script:Registration.Directory | Should -BeFalse
        @(Get-LiveFile -Directory $script:Temp).Count | Should -Be 0
        @(Get-ChildItem -LiteralPath $script:Temp -Force).Count | Should -Be 0
        Test-SecureStringDisposed $script:Passphrase | Should -BeTrue
        Test-SecureStringDisposed $script:CredentialObject | Should -BeTrue
    }

    It 'deletes the file and its directory when the registration throws, ends failed with engine-error, stops the run, and never prints the message' {
        $script:RegistrationFails = $true
        $run = Invoke-Apply $script:Path
        $answer = Get-RunAnswer $run
        $row = Get-InstallRow $answer 'mars-register'
        $row.outcome | Should -BeExactly 'failed'
        $row.reason | Should -BeExactly 'engine-error'
        $answer.outcome | Should -BeExactly 'failed'
        $answer.stoppedAt | Should -BeExactly 'mars-register'
        $script:Registration.Exists | Should -BeTrue -Because 'the file was there when the registration ran'
        Test-Path -LiteralPath $script:Registration.File | Should -BeFalse
        Test-Path -LiteralPath $script:Registration.Directory | Should -BeFalse
        Test-SecureStringDisposed $script:CredentialObject | Should -BeTrue
        ($run.Text -join "`n") | Should -Not -Match 'the registration failed'
    }

    It 'does not generate or store a passphrase that is already in the vault, and registers' {
        $script:Attribute = 'present'
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        @(Get-SeamCall 'Get-ConnectGeneratedPassphrase').Count | Should -Be 0
        @(Get-SeamCall 'Invoke-ConnectKeyVaultSecretPut').Count | Should -Be 0
        (Get-InstallRow $answer 'mars-register').outcome | Should -BeExactly 'partial'
        @(Get-SeamCall 'Invoke-ConnectMarsRegistration').Count | Should -Be 1
    }

    It 'fails with <Reason> when the passphrase secret is <Word>, and neither stores, reads nor registers anything' -ForEach $script:AttributeRow {
        $script:Attribute = $Word
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'mars-register').reason | Should -BeExactly $Reason
        $answer.stoppedAt | Should -BeExactly 'mars-register'
        foreach ($seam in @('Get-ConnectGeneratedPassphrase', 'Invoke-ConnectKeyVaultSecretPut', 'Get-ConnectKeyVaultSecretText', 'Invoke-ConnectMarsRegistration')) { @(Get-SeamCall $seam).Count | Should -Be 0 -Because $seam }
        @(Get-ChildItem -LiteralPath $script:Temp -Force).Count | Should -Be 0
    }

    It 'fails with <Reason> when storing the passphrase ends with status <Status>, and does not read the credential or register' -ForEach $script:RestFailureRow {
        Set-SeamAnswer 'Invoke-ConnectKeyVaultSecretPut' { Invoke-RestFailure -Status $Status -Code $Code }
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'mars-register').reason | Should -BeExactly $Reason
        @(Get-SeamCall 'Get-ConnectKeyVaultSecretText').Count | Should -Be 0
        @(Get-SeamCall 'Invoke-ConnectMarsRegistration').Count | Should -Be 0
        Test-SecureStringDisposed $script:Passphrase | Should -BeTrue -Because 'the passphrase is released even when it could not be stored'
    }

    It 'fails with <Reason> when reading the credential ends with status <Status>, does not register, and leaves no directory' -ForEach $script:RestFailureRow {
        Set-SeamAnswer 'Get-ConnectKeyVaultSecretText' { Invoke-RestFailure -Status $Status -Code $Code }
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'mars-register').reason | Should -BeExactly $Reason
        @(Get-SeamCall 'Invoke-ConnectMarsRegistration').Count | Should -Be 0
        @(Get-ChildItem -LiteralPath $script:Temp -Force).Count | Should -Be 0
    }

    It 'fails with not-installed, and engine-error when the state cannot be read, and runs nothing else' {
        foreach ($case in @(@{ State = (Get-MarsState -Installed $false -Registered $null); Reason = 'not-installed' }, @{ State = (Get-MarsState -Installed $null -Registered $null); Reason = 'engine-error' }, @{ State = (Get-MarsState -Installed $true -Registered $null); Reason = 'engine-error' })) {
            Reset-InstallState
            $state = $case.State
            Set-SeamAnswer 'Get-ConnectMarsState' ({ $state }.GetNewClosure())
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            (Get-InstallRow $answer 'mars-register').reason | Should -BeExactly $case.Reason
            @($script:Log | Where-Object { $_ -cne 'Get-ConnectMarsState' -and $_ -cne 'Get-ConnectSignedInSubscription' }).Count | Should -Be 0
        }
    }

    It 'is skip-satisfied for a machine that is registered and whose encryption is done, and partial with manual-steps when the encryption is not done or cannot be read' {
        foreach ($case in @(@{ Encrypted = $true; Outcome = 'skip-satisfied'; Reason = '' }, @{ Encrypted = $false; Outcome = 'partial'; Reason = 'manual-steps' }, @{ Encrypted = $null; Outcome = 'partial'; Reason = 'manual-steps' })) {
            Reset-InstallState
            $state = Get-MarsState -Registered $true -EncryptionDone $case.Encrypted
            Set-SeamAnswer 'Get-ConnectMarsState' ({ $state }.GetNewClosure())
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            $row = Get-InstallRow $answer 'mars-register'
            $row.outcome | Should -BeExactly $case.Outcome
            $row.reason | Should -BeExactly $case.Reason
            @($script:Log | Where-Object { $_ -cne 'Get-ConnectMarsState' }).Count | Should -Be 0 -Because 'a registered machine is neither read from Key Vault nor registered again'
        }
    }

    It 'turns the partial row into done when mars-encrypt is done later in the same run, and leaves it partial when mars-encrypt is only pending or is not in the plan' {
        $path = New-PlanFile -Step 'mars-register', 'mars-encrypt' -Option $script:Option
        $script:MarsRegistered = $false
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -Installed $true -Registered $script:MarsRegistered -EncryptionDone $false }
        Set-SeamAnswer 'Invoke-ConnectMarsRegistration' { $script:MarsRegistered = $true }
        Set-SeamAnswer 'Test-ConnectOwnerPresent' { $true }
        Set-SeamAnswer 'Read-ConnectOwnerEntry' { ConvertTo-SecureTestText -Text 'synthetic pin' }
        Set-SeamAnswer 'Invoke-ConnectMarsEncryption' { }
        $done = Get-RunAnswer (Invoke-Apply $path)
        ($done.steps | ForEach-Object { $_.outcome }) -join ',' | Should -BeExactly 'done,done'
        $done.outcome | Should -BeExactly 'done'
        Reset-InstallState
        $script:MarsRegistered = $false
        Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -Installed $true -Registered $script:MarsRegistered -EncryptionDone $false }
        Set-SeamAnswer 'Get-ConnectSecretAttribute' { 'present' }
        Set-SeamAnswer 'Get-ConnectKeyVaultSecretText' { ConvertTo-SecureTestText -Text 'synthetic credential' }
        Set-SeamAnswer 'Invoke-ConnectMarsRegistration' { $script:MarsRegistered = $true }
        Set-SeamAnswer 'Test-ConnectOwnerPresent' { $false }
        $pending = Get-RunAnswer (Invoke-Apply $path)
        ($pending.steps | ForEach-Object { $_.outcome }) -join ',' | Should -BeExactly 'partial,manual-pending'
        $pending.outcome | Should -BeExactly 'partial'
    }
}

Describe 'mars-register over the real Azure door' {
    BeforeAll {
        Register-InstallSeam -Real 'Get-ConnectSecretAttribute', 'Get-ConnectKeyVaultSecretText', 'Invoke-ConnectKeyVaultSecretPut'
        $script:Rest = New-InstallRest
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
        New-World
        $script:Path = New-PlanFile -Step 'mars-register' -Option $script:Option
        $script:Passphrase = ConvertTo-SecureTestText -Text 'synthetic passphrase of the test'
        $script:CredentialText = Get-CredentialText
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -Installed $true -Registered $false -EncryptionDone $false }
        Set-SeamAnswer 'Get-ConnectGeneratedPassphrase' { $script:Passphrase }
        Set-SeamAnswer 'Invoke-ConnectMarsRegistration' { }
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'secrets/vault-credential' -Body @{ value = $script:CredentialText }
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', '))
    }

    It 'asks the versions of the secret and never its value, writes the secret with one PUT, and reads the credential, each with the Key Vault resource' {
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'secrets/mars-passphrase/versions' -Status 404 -Code 'SecretNotFound' -First
        Add-InstallRoute -Mock $script:Rest -Method 'PUT' -PathPattern 'secrets/mars-passphrase' -Body @{}
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'mars-register').outcome | Should -BeExactly 'partial'
        $call = @(Get-ConnectMockCall -Mock $script:Rest)
        $call.Count | Should -Be 3
        ($call | ForEach-Object { $_.Method }) -join ',' | Should -BeExactly 'GET,PUT,GET'
        $call[0].Url | Should -BeExactly (Get-VaultUrl -Secret 'mars-passphrase' -Suffix '/versions')
        $call[1].Url | Should -BeExactly (Get-VaultUrl -Secret 'mars-passphrase')
        $call[2].Url | Should -BeExactly (Get-VaultUrl -Secret 'vault-credential')
        foreach ($entry in $call) { $entry.Resource | Should -BeExactly 'https://vault.azure.net' }
        $body = $call[1].Body | ConvertFrom-Json -AsHashtable
        ($body.Keys -join ',') | Should -BeExactly 'value'
        $body['value'] | Should -BeExactly 'synthetic passphrase of the test'
    }

    It 'does not write a secret that has an enabled version, on the first page or alone, and registers' {
        $first = @{ value = @(@{ attributes = @{ enabled = $false } }, @{ attributes = @{ enabled = $true } }); nextLink = 'https://example.invalid/page2' }
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'secrets/mars-passphrase/versions' -Body $first -First
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'mars-register').outcome | Should -BeExactly 'partial'
        @(Get-ConnectMockCall -Mock $script:Rest -Method 'PUT').Count | Should -Be 0
        @(Get-SeamCall 'Get-ConnectGeneratedPassphrase').Count | Should -Be 0
    }

    It 'fails with passphrase for a secret whose versions are all disabled, and with engine-error when a later page could hide an enabled one, and writes nothing' {
        $case = @(
            @{ Body = @{ value = @(@{ attributes = @{ enabled = $false } }) }; Reason = 'passphrase' }
            @{ Body = @{ value = @(@{ attributes = @{ enabled = $false } }); nextLink = 'https://example.invalid/page2' }; Reason = 'engine-error' }
            @{ Body = @{ value = @(@{ attributes = @{} }) }; Reason = 'passphrase' }
        )
        foreach ($entry in $case) {
            Reset-InstallState
            Reset-InstallRest -Mock $script:Rest
            Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
            Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -Installed $true -Registered $false -EncryptionDone $false }
            Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'secrets/mars-passphrase/versions' -Body $entry.Body
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            (Get-InstallRow $answer 'mars-register').reason | Should -BeExactly $entry.Reason
            Assert-NoWriteCall -Mock $script:Rest
        }
    }

    It 'treats an empty list of versions as no secret, writes it, and refuses to read the versions with status 403 as key-access' {
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'secrets/mars-passphrase/versions' -Body @{ value = @() } -First
        Add-InstallRoute -Mock $script:Rest -Method 'PUT' -PathPattern 'secrets/mars-passphrase' -Body @{}
        $null = Get-RunAnswer (Invoke-Apply $script:Path)
        @(Get-ConnectMockCall -Mock $script:Rest -Method 'PUT').Count | Should -Be 1
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -Installed $true -Registered $false -EncryptionDone $false }
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'secrets/mars-passphrase/versions' -Status 403 -Code 'Forbidden'
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'mars-register').reason | Should -BeExactly 'key-access'
        Assert-NoWriteCall -Mock $script:Rest
    }

    It 'fails with customer-config when the credential secret has no value, and does not register' {
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'secrets/mars-passphrase/versions' -Body @{ value = @(@{ attributes = @{ enabled = $true } }) } -First
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'secrets/vault-credential' -Body @{ value = '' } -First
        $run = Invoke-Apply $script:Path
        $answer = Get-RunAnswer $run
        (Get-InstallRow $answer 'mars-register').reason | Should -BeExactly 'customer-config'
        @(Get-SeamCall 'Invoke-ConnectMarsRegistration').Count | Should -Be 0
        @(Get-ChildItem -LiteralPath $script:Temp -Force).Count | Should -Be 0
        ($run.Text -join "`n") | Should -Match 'has no value'
    }
}

Describe 'mars-encrypt' {
    BeforeAll {
        Register-InstallSeam
        $script:Rest = New-InstallRest
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
        New-World
        $script:Path = New-PlanFile -Step 'mars-encrypt' -Option $script:Option
        $script:Passphrase = ConvertTo-SecureTestText -Text 'synthetic passphrase of the test'
        $script:Pin = ConvertTo-SecureTestText -Text 'synthetic pin'
        $script:Material = $null
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -Installed $true -Registered $true -EncryptionDone $false }
        Set-SeamAnswer 'Test-ConnectOwnerPresent' { $true }
        Set-SeamAnswer 'Get-ConnectKeyVaultSecretText' { $script:Passphrase }
        Set-SeamAnswer 'Read-ConnectOwnerEntry' { $script:Pin }
        Set-SeamAnswer 'Invoke-ConnectMarsEncryption' {
            param($Bound)
            $script:Material = [pscustomobject]@{
                Keys       = @($Bound.Material.Keys | Sort-Object)
                Passphrase = $Bound.Material['Passphrase']
                Pin        = $Bound.Material['Pin']
                Text       = ConvertFrom-SecureTestText -Secure $Bound.Material['Passphrase']
                PinText    = ConvertFrom-SecureTestText -Secure $Bound.Material['Pin']
                Uri        = $Bound.KeyVaultUri
            }
        }
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', '))
    }

    It 'reads the passphrase of the plan from Key Vault, asks the owner for the PIN at a masked prompt, and hands both as secure strings with the vault address, and is done' {
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'mars-encrypt').outcome | Should -BeExactly 'done'
        $answer.outcome | Should -BeExactly 'done'
        $read = @(Get-SeamCall 'Get-ConnectKeyVaultSecretText')
        $read.Count | Should -Be 1
        $read[0].Bound.VaultName | Should -BeExactly 'kv-synthetic'
        $read[0].Bound.SecretName | Should -BeExactly 'mars-passphrase'
        $prompt = @(Get-SeamCall 'Read-ConnectOwnerEntry')
        $prompt.Count | Should -Be 1
        $prompt[0].Bound.Prompt | Should -Match 'Security PIN'
        $script:Log.IndexOf('Get-ConnectKeyVaultSecretText') | Should -BeLessThan $script:Log.IndexOf('Read-ConnectOwnerEntry')
        $script:Log.IndexOf('Read-ConnectOwnerEntry') | Should -BeLessThan $script:Log.IndexOf('Invoke-ConnectMarsEncryption')
        ($script:Material.Keys -join ',') | Should -BeExactly 'Passphrase,Pin'
        $script:Material.Passphrase | Should -BeOfType [System.Security.SecureString]
        $script:Material.Pin | Should -BeOfType [System.Security.SecureString]
        $script:Material.Text | Should -BeExactly 'synthetic passphrase of the test'
        $script:Material.PinText | Should -BeExactly 'synthetic pin'
        $script:Material.Uri | Should -BeExactly 'https://kv-synthetic.vault.azure.net/'
    }

    It 'releases the passphrase and the PIN after the call, and keeps nothing' {
        $null = Get-RunAnswer (Invoke-Apply $script:Path)
        Test-SecureStringDisposed $script:Passphrase | Should -BeTrue
        Test-SecureStringDisposed $script:Pin | Should -BeTrue
        @(Get-ChildItem -LiteralPath $script:Temp -Force).Count | Should -Be 0
        @(Get-ConnectMockCall -Mock $script:Rest).Count | Should -Be 0
    }

    It 'releases both secure strings when the encryption throws, ends failed with engine-error and never prints the message' {
        Set-SeamAnswer 'Invoke-ConnectMarsEncryption' { throw 'the encryption failed' }
        $run = Invoke-Apply $script:Path
        $answer = Get-RunAnswer $run
        (Get-InstallRow $answer 'mars-encrypt').reason | Should -BeExactly 'engine-error'
        $answer.stoppedAt | Should -BeExactly 'mars-encrypt'
        Test-SecureStringDisposed $script:Passphrase | Should -BeTrue
        Test-SecureStringDisposed $script:Pin | Should -BeTrue
        ($run.Text -join "`n") | Should -Not -Match 'the encryption failed'
    }

    It 'hands an empty PIN on, because a vault that does not ask for one is not an error' {
        $script:Pin = ConvertTo-SecureTestText -Text ''
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'mars-encrypt').outcome | Should -BeExactly 'done'
        $script:Material.PinText | Should -BeExactly ''
    }

    It 'ends manual-pending with the portal instructions when no owner is at the host, and reads, asks and calls nothing' {
        Set-SeamAnswer 'Test-ConnectOwnerPresent' { $false }
        $run = Invoke-Apply $script:Path
        $answer = Get-RunAnswer $run
        $row = Get-InstallRow $answer 'mars-encrypt'
        $row.outcome | Should -BeExactly 'manual-pending'
        $row.reason | Should -BeExactly 'manual-steps'
        $answer.outcome | Should -BeExactly 'partial'
        $answer.stoppedAt | Should -BeExactly ''
        ($run.Text -join "`n") | Should -Match 'Settings, Properties, Security PIN, Generate'
        foreach ($seam in @('Get-ConnectKeyVaultSecretText', 'Read-ConnectOwnerEntry', 'Invoke-ConnectMarsEncryption')) { @(Get-SeamCall $seam).Count | Should -Be 0 -Because $seam }
    }

    It 'is skip-satisfied when the encryption is already done, and asks nobody' {
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -Installed $true -Registered $true -EncryptionDone $true }
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'mars-encrypt').outcome | Should -BeExactly 'skip-satisfied'
        @(Get-SeamCall 'Test-ConnectOwnerPresent').Count | Should -Be 0
    }

    It 'fails with not-registered for a machine that is not registered, and with engine-error when that cannot be read, before it asks anybody' {
        foreach ($case in @(@{ Registered = $false; Reason = 'not-registered' }, @{ Registered = $null; Reason = 'engine-error' })) {
            Reset-InstallState
            Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
            $state = Get-MarsState -Installed $true -Registered $case.Registered -EncryptionDone $false
            Set-SeamAnswer 'Get-ConnectMarsState' ({ $state }.GetNewClosure())
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            (Get-InstallRow $answer 'mars-encrypt').reason | Should -BeExactly $case.Reason
            @(Get-SeamCall 'Test-ConnectOwnerPresent').Count | Should -Be 0
        }
    }

    It 'fails with <Reason> when the passphrase cannot be read (status <Status>), and never asks for the PIN' -ForEach $script:EncryptFailureRow {
        Set-SeamAnswer 'Get-ConnectKeyVaultSecretText' { Invoke-RestFailure -Status $Status -Code $Code }
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'mars-encrypt').reason | Should -BeExactly $Reason
        @(Get-SeamCall 'Read-ConnectOwnerEntry').Count | Should -Be 0
        @(Get-SeamCall 'Invoke-ConnectMarsEncryption').Count | Should -Be 0
    }
}

Describe 'a run in which every step is already satisfied' {
    BeforeAll {
        Register-InstallSeam -Real 'Get-ConnectGatewayState', 'Get-ConnectDefenderTier', 'Get-ConnectSecretAttribute', 'Get-ConnectKeyVaultSecretText', 'Invoke-ConnectKeyVaultSecretPut'
        $script:Rest = New-InstallRest
        $script:Member = InModuleScope -ModuleName ConnectInstall -ScriptBlock { $script:MachineGatewayMember }
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
        New-World
        $script:Steps = @('arc-onboard', 'arc-gateway-create', 'arc-gateway-attach', 'connectivity-validate', 'mars-install', 'mars-register', 'mars-encrypt', 'mars-policy', 'defender-review')
        $script:Path = New-PlanFile -Step $script:Steps -Option $script:Option
        Set-SeamAnswer 'Get-ConnectAgentShow' { [pscustomobject]@{ Available = $true; Status = 'Connected' } }
        Set-SeamAnswer 'Get-ConnectAgentCheck' { [pscustomobject]@{ Available = $true; Total = 7; Unreachable = 0 } }
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState }
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'gateways/gw-synthetic' -Body @{ properties = @{ provisioningState = 'Succeeded' } }
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'machines/host-synthetic' -Body @{ properties = @{ $script:Member = $script:GatewayId.ToLowerInvariant() } }
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'pricings/VirtualMachines' -Body @{ properties = @{ pricingTier = 'Standard' } }
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', '))
    }

    It 'changes nothing: every step that can be skipped is skip-satisfied, the connectivity check is done, and no write, install, connect, registration or prompt happens' {
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        ($answer.steps | ForEach-Object { $_.outcome }) -join ',' | Should -BeExactly 'skip-satisfied,skip-satisfied,skip-satisfied,done,skip-satisfied,skip-satisfied,skip-satisfied,skip-satisfied,skip-satisfied'
        $answer.outcome | Should -BeExactly 'done'
        Assert-NoWriteCall -Mock $script:Rest
        Assert-NoUnmatchedCall -Mock $script:Rest
        foreach ($seam in @('Invoke-ConnectNative', 'Invoke-ConnectMarsRegistration', 'Invoke-ConnectMarsEncryption', 'Read-ConnectOwnerEntry', 'Wait-ConnectPoll', 'Get-ConnectInstallerSignature', 'Get-ConnectGeneratedPassphrase')) { @(Get-SeamCall $seam).Count | Should -Be 0 -Because $seam }
        @(Get-ChildItem -LiteralPath $script:Temp -Force).Count | Should -Be 0
    }

    It 'reads exactly the gateway, the machine and the Defender plan, each with the api-version of the shared constants, which is the call set of the RBAC row' {
        $null = Get-RunAnswer (Invoke-Apply $script:Path)
        $url = @(Get-ConnectMockCall -Mock $script:Rest | ForEach-Object { $_.Url } | Sort-Object -Unique)
        $hybrid = Get-ConnectApiVersion -Service 'hybridcompute'
        $expected = @(
            ('/subscriptions/{0}/resourceGroups/rg-synthetic/providers/Microsoft.HybridCompute/gateways/gw-synthetic?api-version={1}' -f $script:Sub, $hybrid)
            ('/subscriptions/{0}/resourceGroups/rg-synthetic/providers/Microsoft.HybridCompute/machines/host-synthetic?api-version={1}' -f $script:Sub, $hybrid)
            ('/subscriptions/{0}/providers/Microsoft.Security/pricings/VirtualMachines?api-version={1}' -f $script:Sub, (Get-ConnectApiVersion -Service 'defenderpricing'))
        )
        ($url -join "`n") | Should -BeExactly (($expected | Sort-Object) -join "`n")
    }

    It 'gives the same rows when it is run again, and still writes nothing' {
        $first = Get-RunAnswer (Invoke-Apply $script:Path)
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        New-World
        Set-SeamAnswer 'Get-ConnectAgentShow' { [pscustomobject]@{ Available = $true; Status = 'Connected' } }
        Set-SeamAnswer 'Get-ConnectAgentCheck' { [pscustomobject]@{ Available = $true; Total = 7; Unreachable = 0 } }
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState }
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'gateways/gw-synthetic' -Body @{ properties = @{ provisioningState = 'Succeeded' } }
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'machines/host-synthetic' -Body @{ properties = @{ $script:Member = $script:GatewayId } }
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'pricings/VirtualMachines' -Body @{ properties = @{ pricingTier = 'Standard' } }
        $second = Get-RunAnswer (Invoke-Apply $script:Path)
        ($second.steps | ForEach-Object { $_.outcome }) -join ',' | Should -BeExactly (($first.steps | ForEach-Object { $_.outcome }) -join ',')
        Assert-NoWriteCall -Mock $script:Rest
    }
}

Describe 'arc-gateway-create over the real Azure door' {
    BeforeAll {
        Register-InstallSeam -Real 'Get-ConnectGatewayState'
        $script:Rest = New-InstallRest
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
        New-World
        $script:Path = New-PlanFile -Step 'arc-gateway-create' -Option $script:Option
        Set-SeamAnswer 'Wait-ConnectPoll' { }
        $script:Url = '/subscriptions/{0}/resourceGroups/rg-synthetic/providers/Microsoft.HybridCompute/gateways/gw-synthetic?api-version={1}' -f $script:Sub, (Get-ConnectApiVersion -Service 'hybridcompute')
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', '))
    }

    It 'reads, writes once and reads again until the gateway shows Succeeded: GET 404, PUT, GET Creating, GET Creating, GET Succeeded' {
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'gateways/gw-synthetic' -Status 404 -Code 'ResourceNotFound'
        Add-InstallRoute -Mock $script:Rest -Method 'PUT' -PathPattern 'gateways/gw-synthetic' -Body @{}
        $script:Phase = [pscustomobject]@{ Put = $false; Reads = 0 }
        $script:Rest.OnCall = {
            param($State)
            $last = $State.Calls[$State.Calls.Count - 1]
            if ($last.Method -ceq 'PUT') {
                $script:Phase.Put = $true
                Add-InstallRoute -Mock $State -First -Method 'GET' -PathPattern 'gateways/gw-synthetic' -Body @{ properties = @{ provisioningState = 'Creating' } }
            }
            elseif ($script:Phase.Put) {
                $script:Phase.Reads++
                if ($script:Phase.Reads -eq 2) { Add-InstallRoute -Mock $State -First -Method 'GET' -PathPattern 'gateways/gw-synthetic' -Body @{ properties = @{ provisioningState = 'Succeeded' } } }
            }
        }
        $answer = Get-RunAnswer (Invoke-Apply $script:Path)
        (Get-InstallRow $answer 'arc-gateway-create').outcome | Should -BeExactly 'done'
        $call = @(Get-ConnectMockCall -Mock $script:Rest)
        ($call | ForEach-Object { $_.Method }) -join ',' | Should -BeExactly 'GET,PUT,GET,GET,GET'
        foreach ($entry in $call) { $entry.Url | Should -BeExactly $script:Url }
        @(Get-SeamCall 'Wait-ConnectPoll').Count | Should -Be 2
    }

    It 'is skip-satisfied when the real read shows Succeeded, and fails with provisioning-failed when it shows Failed, writing nothing either way' {
        foreach ($case in @(@{ State = 'Succeeded'; Outcome = 'skip-satisfied'; Reason = '' }, @{ State = 'Failed'; Outcome = 'failed'; Reason = 'provisioning-failed' })) {
            Reset-InstallState
            Reset-InstallRest -Mock $script:Rest
            Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
            Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'gateways/gw-synthetic' -Body @{ properties = @{ provisioningState = $case.State } }
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            $row = Get-InstallRow $answer 'arc-gateway-create'
            $row.outcome | Should -BeExactly $case.Outcome
            $row.reason | Should -BeExactly $case.Reason
            Assert-NoWriteCall -Mock $script:Rest
        }
    }

    It 'maps a refused read to role and a failing read to engine-error, and writes nothing' {
        foreach ($case in @(@{ Status = 403; Code = 'AuthorizationFailed'; Reason = 'role' }, @{ Status = 401; Code = 'Unauthorized'; Reason = 'role' }, @{ Status = 500; Code = 'InternalServerError'; Reason = 'engine-error' })) {
            Reset-InstallState
            Reset-InstallRest -Mock $script:Rest
            Set-SeamAnswer 'Get-ConnectSignedInSubscription' { $script:Sub }
            Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'gateways/gw-synthetic' -Status $case.Status -Code $case.Code
            $answer = Get-RunAnswer (Invoke-Apply $script:Path)
            (Get-InstallRow $answer 'arc-gateway-create').reason | Should -BeExactly $case.Reason
            Assert-NoWriteCall -Mock $script:Rest
        }
    }
}

Describe 'no secret leaves a run (the canary tests)' {
    BeforeAll {
        Register-InstallSeam -Real 'Get-ConnectSecretAttribute', 'Get-ConnectKeyVaultSecretText', 'Invoke-ConnectKeyVaultSecretPut'
        $script:Rest = New-InstallRest
    }

    BeforeEach {
        Reset-InstallState
        Reset-InstallRest -Mock $script:Rest
        $script:Temp = Enter-InstallTemp
        New-World
        $script:Path = New-PlanFile -Step 'mars-register', 'mars-encrypt' -Option $script:Option
        $script:CredentialCanary = New-ConnectCanary -Kind 'account-key'
        $script:PassphraseCanary = New-ConnectCanary -Kind 'jwt'
        $script:PinCanary = New-ConnectCanary -Kind 'sas'
        $script:Unique = @((Get-UniqueRun $script:CredentialCanary), (Get-UniqueRun $script:PassphraseCanary), (Get-UniqueRun $script:PinCanary))
        $script:MarsRegistered = $false
        $script:Seen = [pscustomobject]@{ File = $null; Passphrase = $null; Pin = $null }
        $script:RegistrationFails = $false
        Set-SeamAnswer 'Get-ConnectMarsState' { Get-MarsState -Installed $true -Registered $script:MarsRegistered -EncryptionDone $false }
        Set-SeamAnswer 'Get-ConnectGeneratedPassphrase' { ConvertTo-SecureTestText -Text $script:PassphraseCanary }
        Set-SeamAnswer 'Test-ConnectOwnerPresent' { $true }
        Set-SeamAnswer 'Read-ConnectOwnerEntry' { ConvertTo-SecureTestText -Text $script:PinCanary }
        Set-SeamAnswer 'Invoke-ConnectMarsRegistration' {
            param($Bound)
            $script:Seen.File = [System.IO.File]::ReadAllText($Bound.FilePath)
            $script:MarsRegistered = $true
            if ($script:RegistrationFails) { throw ('the registration failed with ' + $script:CredentialCanary) }
        }
        Set-SeamAnswer 'Invoke-ConnectMarsEncryption' {
            param($Bound)
            $script:Seen.Passphrase = ConvertFrom-SecureTestText -Secure $Bound.Material['Passphrase']
            $script:Seen.Pin = ConvertFrom-SecureTestText -Secure $Bound.Material['Pin']
        }
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'secrets/mars-passphrase/versions' -Status 404 -Code 'SecretNotFound'
        Add-InstallRoute -Mock $script:Rest -Method 'PUT' -PathPattern 'secrets/mars-passphrase' -Body @{}
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'secrets/vault-credential' -Body @{ value = $script:CredentialCanary }
        Add-InstallRoute -Mock $script:Rest -Method 'GET' -PathPattern 'secrets/mars-passphrase\?' -Body @{ value = $script:PassphraseCanary }
    }

    AfterEach {
        Exit-InstallTemp
        @($script:Unscripted).Count | Should -Be 0 -Because ('a seam was reached that the test did not script: ' + ($script:Unscripted -join ', '))
    }

    It 'shows each canary only on the channel that needs it, and nowhere in the streams, the answer, the transcript, the plan or a file that is left' {
        $transcript = Join-Path $TestDrive 'transcript.txt'
        $started = $false
        try { $null = Start-Transcript -Path $transcript -Force; $started = $true } catch { $started = $false }
        try { $run = Invoke-Apply $script:Path }
        finally { if ($started) { $null = Stop-Transcript } }
        $answer = Get-RunAnswer $run
        ($answer.steps | ForEach-Object { $_.outcome }) -join ',' | Should -BeExactly 'done,done' -Because 'the encryption was done in the same run, which makes the registration done'
        # the three channels that need a secret, as positive controls: without them an empty search proves nothing
        $script:Seen.File | Should -BeExactly $script:CredentialCanary
        $script:Seen.Passphrase | Should -BeExactly $script:PassphraseCanary
        $script:Seen.Pin | Should -BeExactly $script:PinCanary
        $put = @(Get-ConnectMockCall -Mock $script:Rest -Method 'PUT')
        $put.Count | Should -Be 1
        $put[0].Body | Should -Match $script:Unique[1]
        # everywhere else
        $haystack = [System.Collections.Generic.List[string]]::new()
        $haystack.Add(($run.Text -join "`n"))
        $haystack.Add(($answer | ConvertTo-Json -Depth 8))
        $haystack.Add(($script:Log -join "`n"))
        if ($started) { $haystack.Add([System.IO.File]::ReadAllText($transcript)) }
        foreach ($file in @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File -Force | Where-Object { $_.FullName -cne $transcript })) { $haystack.Add([System.Text.Encoding]::Latin1.GetString([System.IO.File]::ReadAllBytes($file.FullName))) }
        foreach ($unique in $script:Unique) {
            foreach ($text in $haystack) { $text | Should -Not -Match $unique }
        }
        @(Get-ChildItem -LiteralPath $script:Temp -Force).Count | Should -Be 0 -Because 'no temporary file or directory is left'
        (Test-ConnectSecretFree -InputObject $answer).clean | Should -BeTrue
    }

    It 'shows no canary when the registration fails with a message that holds one, and says engine-error and no more' {
        $script:RegistrationFails = $true
        $run = Invoke-Apply $script:Path
        $answer = Get-RunAnswer $run
        (Get-InstallRow $answer 'mars-register').reason | Should -BeExactly 'engine-error'
        foreach ($unique in $script:Unique) {
            ($run.Text -join "`n") | Should -Not -Match $unique
            ($answer | ConvertTo-Json -Depth 8) | Should -Not -Match $unique
        }
        @(Get-ChildItem -LiteralPath $script:Temp -Force).Count | Should -Be 0
    }
}

Describe 'what the module never does' {
    BeforeAll {
        $script:ModuleAst = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$null)
        $script:SecretName = '(?i)^(pin|securitypin|passphrase|password|pass|pwd|secret|token|accesstoken|credential|certificate|privatekey|apikey|sharedkey|clientsecret)$'
    }

    It 'exports exactly four functions' {
        (Get-Module -Name ConnectInstall).ExportedFunctions.Keys | Sort-Object | Should -Be @('Get-ConnectPlanHash', 'Invoke-ConnectInstall', 'New-ConnectInstallPlan', 'Test-ConnectInstall')
    }

    It 'gives the four functions exactly the parameters of the contract (no PIN, no passphrase, no secret)' {
        $common = @([System.Management.Automation.PSCmdlet]::CommonParameters) + @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
        $table = [ordered]@{
            'New-ConnectInstallPlan' = 'Options,PlanId,PlanPath,Recommendation'
            'Get-ConnectPlanHash'    = 'PlanPath'
            'Invoke-ConnectInstall'  = 'ApprovedPlanSha256,PlanPath,RunsOn'
            'Test-ConnectInstall'    = 'PlanPath'
        }
        foreach ($name in $table.Keys) {
            $parameter = @((Get-Command -Name $name).Parameters.Keys | Where-Object { $_ -cnotin $common } | Sort-Object)
            ($parameter -join ',') | Should -BeExactly $table[$name] -Because $name
        }
    }

    It 'has no parameter named like a PIN, a passphrase or another secret, in any function of the module, and the pattern finds the names that it is meant to find' {
        foreach ($name in @('Pin', 'SecurityPin', 'Passphrase', 'Password', 'Token', 'ClientSecret', 'Credential')) { $name | Should -Match $script:SecretName -Because "the control $name" }
        $parameter = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.ParameterAst] }, $true))
        $parameter.Count | Should -BeGreaterThan 40
        foreach ($entry in $parameter) {
            $entry.Name.VariablePath.UserPath | Should -Not -Match $script:SecretName
            $entry.Name.VariablePath.UserPath | Should -Not -Match '(?i)pin$|passphrase|password'
        }
    }

    It 'writes a file in two places only, the plan and the vault credential file, and deletes in two places, the files and folders that it made: the credential file with its folder, and the private folder of the passphrase PUT' {
        ([regex]::Matches($script:ModuleText, 'WriteAllBytes')).Count | Should -Be 1
        ([regex]::Matches($script:ModuleText, 'WriteAllText')).Count | Should -Be 1
        ([regex]::Matches($script:ModuleText, '\[System\.IO\.File\]::Delete')).Count | Should -Be 2
        ([regex]::Matches($script:ModuleText, '\[System\.IO\.Directory\]::Delete')).Count | Should -Be 2
        ([regex]::Matches($script:ModuleText, '(?i)Remove-Item|Remove-Variable')).Count | Should -Be 0
    }

    It 'never calls <Token>' -ForEach $script:SecretFileFunction {
        $code = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -or $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true) | ForEach-Object { $_.Extent.Text })
        $hit = @($code | Where-Object { $_ -match [regex]::Escape($Token) })
        if ($Token -ceq 'WriteAllText' -or $Token -ceq 'WriteAllBytes') { $hit.Count | Should -Be 1 }
        else { $hit.Count | Should -Be 0 }
    }

    It 'holds no Azure CLI or REST write outside the three writes that it owns: the gateway PUT, the secret PUT and the az arcgateway update, and asks az for nothing but the sign-in' {
        ([regex]::Matches($script:ModuleText, '-Method (PUT|POST|PATCH|DELETE)')).Count | Should -Be 2 -Because 'the gateway and the passphrase secret'
        ([regex]::Matches($script:ModuleText, "'arcgateway'")).Count | Should -Be 1
        $azCommand = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'az' }, $true))
        $azCommand.Count | Should -Be 1
        $azCommand[0].Extent.Text | Should -Match '^& az account show --query id -o tsv'
    }
}
