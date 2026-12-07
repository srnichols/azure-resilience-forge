#Requires -Version 7.4
#Requires -Modules Pester

# The Forge Connect install package and its manifest schema. Every effect is mocked: the Key Vault calls go through
# the real Invoke-ScanAzRest over the fake az of the kit, and the machine (the certificate store, the Az modules, the sign-in) is a set of small functions of the module that a test replaces.
#   - New-ForgeConnectPackage: expiry 1 to 72 (pins 0, 1, 72, 73, -1), the plan copied byte for byte, the closed list of host files, a manifest with the hash and the size of each file, the credential from a file
#     into the body of one PUT with attributes.exp (never a parameter value, a log line, a result or a file of the package), one live version per secret name, the private folder and the temp folder of the
#     wrapper, a package that does not complete is taken apart and its secret version disabled.
#   - Test-ForgeConnectPackage: schema, hashes, no secret, not expired, the secret version enabled and not expired (the value is never read), key-access unavailable.
#   - Revoke-ForgeConnectToken: enabled false and exp now on every enabled version, idempotent, nothing deleted.
#   - Test-ConnectVaultCredentialReadiness and -GenerateVaultCredential: one test for each unmet item, the certificate removed by its thumbprint after success, a failed download and a throw, the PFX only in the
#     argument of the mocked cmdlet, no certificate file, a path with -CredentialFilePath that calls no certificate cmdlet, and nothing written when the machine is not ready.
#   - Canary: the credential canary reaches only the request body of the PUT; the PFX canary only the argument of the mocked credential cmdlet.
# Nothing reaches Azure. The synthetic credential is UTF-8 text (the real one is XML text).

BeforeDiscovery {
    # The builds of PowerShell 7.4 ship without System.Formats.Asn1, so a CertificateRequest cannot be constructed on that runtime: the one test that makes a real certificate skips there.
    $script:CanCreateCertificate = $false
    $probeKey = [System.Security.Cryptography.RSA]::Create(2048)
    try {
        $null = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=forge-connect-probe', $probeKey, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $script:CanCreateCertificate = $true
    }
    catch {
        $script:CanCreateCertificate = $false
    }
    finally {
        $probeKey.Dispose()
    }
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')
    # What the file loads, the exit code, the temp variables and the preferences are put back in AfterAll: CI runs every file of tests/unit in one Pester process.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitCodeBefore = Get-ExitCodeState
    $script:TempBefore = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
    $script:PreferenceBefore = @{ Verbose = $global:VerbosePreference; Debug = $global:DebugPreference; Information = $global:InformationPreference }
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive

    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:LibDir 'ConnectPackage.psm1'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'connect-package-manifest.schema.json'
    $script:PlanFixture = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'chain' 'plan.json'
    foreach ($module in 'ScanEngine.Common', 'StageModule.Common', 'StageProfile', 'StageOrchestrator', 'ConnectCommon') { Import-Module (Join-Path $script:LibDir "$module.psm1") -ErrorAction Stop }
    Import-Module $script:ModulePath -ErrorAction Stop

    $script:Vault = 'kv-example'
    $script:Secret = 'vault-credential'
    $script:Thumbprint = 'A1B2C3D4E5F60718293A4B5C6D7E8F9012345678'
    $script:Sub = '11111111-1111-1111-1111-111111111111'
    $script:VaultId = "/subscriptions/$($script:Sub)/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault-example"
    # The credential is text: XML shaped, with a unique run of hex digits in it. The PFX is another canary. Both are built at run time.
    $script:CredentialCanary = New-ConnectCanary -Kind account-key
    $script:CredentialRun = [regex]::Match($script:CredentialCanary, '[0-9a-f]{20,}').Value
    $script:CredentialText = '<VaultCredentials>' + $script:CredentialCanary + '</VaultCredentials>'
    $script:PfxCanary = New-ConnectCanary -Kind jwt
    $script:PfxRun = [regex]::Match($script:PfxCanary, '[0-9a-f]{20,}').Value
    $script:CredentialFile = Join-Path $TestDrive 'vault.credentials'
    [System.IO.File]::WriteAllText($script:CredentialFile, $script:CredentialText, [System.Text.UTF8Encoding]::new($false))

    function Get-SecretUri {
        param([string]$Hex = ('a' * 32))
        'https://{0}.vault.azure.net/secrets/{1}/{2}' -f $script:Vault, $script:Secret, $Hex
    }

    function Get-UnixNow {
        param([double]$Hours = 0)
        [DateTimeOffset]::UtcNow.AddHours($Hours).ToUnixTimeSeconds()
    }

    # A secret version as the versions list shows it.
    function New-VersionEntry {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Hex = ('a' * 32), [bool]$Enabled = $true, [long]$Exp = (Get-UnixNow -Hours 5))
        @{ id = (Get-SecretUri -Hex $Hex); attributes = @{ enabled = $Enabled; exp = $Exp } }
    }

    # The routes of the fake Key Vault: the versions list (Status and Code make it fail), the PUT that echoes the value like the service does, and the PATCH.
    function Add-VersionsRoute {
        param([Parameter(Mandatory)]$Mock, [object[]]$Version = @(), [int]$Status = 0, [string]$Code = '', [string]$NextLink = '', [string]$Pattern = '/secrets/vault-credential/versions\?api-version=')
        if ($Status -gt 0) { Add-ConnectMockRoute -Mock $Mock -PathPattern $Pattern -Status $Status -Code $Code; return }
        $body = @{ value = @($Version) }
        if ($NextLink.Length -gt 0) { $body['nextLink'] = $NextLink }
        Add-ConnectMockRoute -Mock $Mock -PathPattern $Pattern -Body $body
    }

    function Add-PutRoute {
        param([Parameter(Mandatory)]$Mock, [string]$Id = (Get-SecretUri -Hex ('b' * 32)), [int]$Status = 0, [string]$Code = '')
        $pattern = '/secrets/vault-credential\?api-version='
        if ($Status -gt 0) { Add-ConnectMockRoute -Mock $Mock -Method PUT -PathPattern $pattern -Status $Status -Code $Code; return }
        Add-ConnectMockRoute -Mock $Mock -Method PUT -PathPattern $pattern -Body @{ id = $Id; value = $script:CredentialText; attributes = @{ enabled = $true; exp = (Get-UnixNow -Hours 72); created = (Get-UnixNow) } }
    }

    function Add-PatchRoute {
        param([Parameter(Mandatory)]$Mock)
        Add-ConnectMockRoute -Mock $Mock -Method PATCH -PathPattern '/secrets/vault-credential/[0-9a-fA-F]{32}\?api-version=' -Body @{ attributes = @{ enabled = $false } }
    }

    # Runs a script block with every stream merged and says what came out: { Result, Failure, Text } (the text of every record of every stream and the success objects as JSON).
    function Invoke-Capture {
        param([Parameter(Mandatory)][scriptblock]$Script)
        $global:VerbosePreference = 'Continue'
        $global:DebugPreference = 'Continue'
        $global:InformationPreference = 'Continue'
        $merged = @()
        $failure = $null
        try { $merged = @(& $Script *>&1) }
        catch { $failure = $_ }
        finally {
            $global:VerbosePreference = $script:PreferenceBefore.Verbose
            $global:DebugPreference = $script:PreferenceBefore.Debug
            $global:InformationPreference = $script:PreferenceBefore.Information
        }
        $result = [System.Collections.Generic.List[object]]::new()
        $text = [System.Collections.Generic.List[string]]::new()
        foreach ($item in $merged) {
            if ($item -is [System.Management.Automation.ErrorRecord]) { $text.Add(($item | Out-String)) }
            elseif ($item -is [System.Management.Automation.WarningRecord] -or $item -is [System.Management.Automation.VerboseRecord] -or $item -is [System.Management.Automation.DebugRecord]) { $text.Add([string]$item.Message) }
            elseif ($item -is [System.Management.Automation.InformationRecord]) { $text.Add([string]$item.MessageData) }
            else { $result.Add($item); $text.Add((ConvertTo-Json -InputObject $item -Depth 8 -Compress)) }
        }
        if ($null -ne $failure) { $text.Add(($failure | Out-String)); $text.Add([string]$failure.Exception.Message) }
        [pscustomobject]@{ Result = $result.ToArray(); Failure = $failure; Text = [string[]]$text.ToArray() }
    }

    # One build with the defaults of the tests; Argument overrides or adds parameters, Remove drops some.
    function Invoke-Build {
        param([hashtable]$Argument = @{}, [string[]]$Remove = @())
        $arguments = @{ OutDir = $script:Out; PlanPath = $script:PlanFixture; KeyVaultName = $script:Vault; SecretName = $script:Secret; CredentialFilePath = $script:CredentialFile; Confirm = $false }
        foreach ($key in $Argument.Keys) { $arguments[$key] = $Argument[$key] }
        foreach ($key in $Remove) { $arguments.Remove($key) }
        Invoke-Capture { New-ForgeConnectPackage @arguments }
    }

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    function Get-RecordedPut {
        @(Get-ConnectMockCall -Mock $script:Mock -Method PUT)
    }

    # Every file under the folders that a call could have written to, as text (the credential and the PFX must be in none of them).
    function Get-AllFileText {
        param([Parameter(Mandatory)][string[]]$Root)
        foreach ($folder in $Root) {
            if (-not (Test-Path -LiteralPath $folder)) { continue }
            foreach ($file in @(Get-ChildItem -LiteralPath $folder -Recurse -File -Force -ErrorAction SilentlyContinue)) { [System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes($file.FullName)) }
        }
    }

    # The private folders of this group under the temp folder (a call deletes its own; none may be left).
    function Get-ForgeTempFolder {
        @(Get-ChildItem -LiteralPath ([System.IO.Path]::GetTempPath()) -Directory -Filter 'forge-connect-*' -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
    }

    function Set-ReadyWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        Mock -ModuleName ConnectPackage Test-ConnectCertificateStore -MockWith { $true }
        Mock -ModuleName ConnectPackage Test-ConnectCommandPresent -MockWith { $true }
        Mock -ModuleName ConnectPackage Get-ConnectModuleVersion -MockWith { [version]'2.7.0' }
        Mock -ModuleName ConnectPackage Get-ConnectAzContextSubscription -MockWith { '11111111-1111-1111-1111-111111111111' }
        Mock -ModuleName ConnectPackage Get-ConnectVaultRoleName -MockWith { [string[]]@('Backup Contributor') }
        $script:SavedPfx = [System.Collections.Generic.List[string]]::new()
        $script:Removed = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName ConnectPackage Add-ConnectEphemeralCertificate -MockWith { [pscustomobject]@{ Thumbprint = $script:Thumbprint } }
        Mock -ModuleName ConnectPackage Export-ConnectCertificatePfx -MockWith { $script:PfxCanary }
        Mock -ModuleName ConnectPackage Save-ConnectVaultCredentialFile -MockWith {
            $script:SavedPfx.Add($Certificate)
            $path = Join-Path $Directory 'vault.credentials'
            [System.IO.File]::WriteAllText($path, $script:CredentialText, [System.Text.UTF8Encoding]::new($false))
            $path
        }
        Mock -ModuleName ConnectPackage Clear-ConnectEphemeralCertificate -MockWith { $script:Removed.Add($Thumbprint) }
    }
}

AfterAll {
    foreach ($name in @('TMP', 'TEMP', 'TMPDIR')) {
        if ($null -eq $script:TempBefore[$name]) { Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:$name" -Value $script:TempBefore[$name] }
    }
    Restore-ExitCodeState -State $script:ExitCodeBefore
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModulesBefore -Root $script:RepoRoot
}

Describe 'ConnectPackage.psm1 as a module' {

    It 'exports the four functions of the plan and nothing else' {
        $module = Get-Module -Name ConnectPackage
        (@($module.ExportedFunctions.Keys | Sort-Object) -join ',') | Should -BeExactly 'New-ForgeConnectPackage,Revoke-ForgeConnectToken,Test-ConnectVaultCredentialReadiness,Test-ForgeConnectPackage'
        @($module.ExportedCmdlets.Keys).Count | Should -Be 0
        @($module.ExportedVariables.Keys).Count | Should -Be 0
        @($module.ExportedAliases.Keys).Count | Should -Be 0
    }

    It 'has the parameters of the plan: <Function>: <Parameters>' -ForEach @(
        @{ Function = 'New-ForgeConnectPackage'; Parameters = 'CredentialFilePath,ExpiresInHours,GenerateVaultCredential,KeyVaultName,OutDir,PlanPath,SecretName,VaultId' }
        @{ Function = 'Test-ForgeConnectPackage'; Parameters = 'Path' }
        @{ Function = 'Revoke-ForgeConnectToken'; Parameters = 'KeyVaultName,SecretName' }
        @{ Function = 'Test-ConnectVaultCredentialReadiness'; Parameters = 'VaultId' }
    ) {
        $command = Get-Command -Name $Function -Module ConnectPackage
        $common = [System.Management.Automation.Cmdlet]::CommonParameters + [System.Management.Automation.Cmdlet]::OptionalCommonParameters
        (@($command.Parameters.Keys | Where-Object { $_ -cnotin $common } | Sort-Object) -join ',') | Should -BeExactly $Parameters
    }

    It 'asks for a confirmation of the High level before it writes: New and Revoke support ShouldProcess at ConfirmImpact High, and New has the two parameter sets that cannot be mixed' {
        foreach ($name in 'New-ForgeConnectPackage', 'Revoke-ForgeConnectToken') {
            $attribute = @((Get-Command -Name $name -Module ConnectPackage).ScriptBlock.Attributes | Where-Object { $_ -is [System.Management.Automation.CmdletBindingAttribute] })[0]
            $attribute.SupportsShouldProcess | Should -BeTrue
            $attribute.ConfirmImpact | Should -Be ([System.Management.Automation.ConfirmImpact]::High)
        }
        $sets = @((Get-Command -Name New-ForgeConnectPackage -Module ConnectPackage).ParameterSets | ForEach-Object { $_.Name } | Sort-Object)
        ($sets -join ',') | Should -BeExactly 'File,Generate'
        { New-ForgeConnectPackage -OutDir (Join-Path $TestDrive 'x') -PlanPath $script:PlanFixture -KeyVaultName $script:Vault -SecretName $script:Secret -CredentialFilePath $script:CredentialFile -GenerateVaultCredential -VaultId $script:VaultId -Confirm:$false } | Should -Throw
    }

    It 'sends no DELETE and holds no deletion verb of a secret: the one REST door allows GET, PUT and PATCH only' {
        $command = Get-Command -Name Invoke-ConnectPackageRest -Module ConnectPackage -ErrorAction SilentlyContinue
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Not -Match "-Method\s+'?DELETE"
        $text | Should -Match "ValidateSet\('GET', 'PUT', 'PATCH', IgnoreCase = \`$false\)"
        $null -eq $command | Should -BeTrue -Because 'the door is private'
    }

    It 'limits the life of the ephemeral certificate to 1 to 48 hours in the function that creates it, as well as in the value that the module passes' {
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$null)
        $function = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Add-ConnectEphemeralCertificate' }, $true))
        $function | Should -HaveCount 1
        $parameter = @($function[0].Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'Hours' })
        $parameter | Should -HaveCount 1
        $range = @($parameter[0].Attributes | Where-Object { $_.TypeName.Name -ceq 'ValidateRange' })
        $range | Should -HaveCount 1
        (@($range[0].PositionalArguments | ForEach-Object { $_.Extent.Text }) -join ',') | Should -BeExactly '1,48'
        (& (Get-Module -Name ConnectPackage) { $script:CertificateHours }) | Should -Be 48
    }
}

Describe 'New-ForgeConnectPackage: the arguments that are refused before anything is written' {

    BeforeEach {
        $script:SavedExit = Get-ExitCodeState
        $script:Mock = New-ConnectMock
        $script:Out = Join-Path $TestDrive ('pkg-' + [guid]::NewGuid().ToString('N'))
        Mock -ModuleName ConnectPackage Get-ConnectPackageSubscription -MockWith { '22222222-2222-2222-2222-222222222222' }
        Mock -ModuleName StageOrchestrator Resolve-TwinContext -MockWith { [pscustomobject]@{ VnetId = $null } }
        Add-VersionsRoute -Mock $script:Mock
        Add-PutRoute -Mock $script:Mock
    }

    AfterEach {
        Restore-ExitCodeState -State $script:SavedExit
    }

    It 'refuses an expiry of <Hours> hours with ConnectConfigError, calls nothing and leaves no package' -ForEach @(
        @{ Hours = 0 }
        @{ Hours = 73 }
        @{ Hours = -1 }
        @{ Hours = 1000 }
    ) {
        $run = Invoke-Build -Argument @{ ExpiresInHours = $Hours }
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        @($script:Mock.Calls).Count | Should -Be 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'accepts an expiry of <Hours> hours and sets exp of the secret that far ahead' -ForEach @(
        @{ Hours = 1 }
        @{ Hours = 72 }
    ) {
        Add-VersionsRoute -Mock $script:Mock
        $before = Get-UnixNow
        $run = Invoke-Build -Argument @{ ExpiresInHours = $Hours }
        $run.Failure | Should -BeNullOrEmpty -Because ([string]$run.Failure)
        $body = (Get-RecordedPut)[0].Body | ConvertFrom-Json
        $body.attributes.exp | Should -BeGreaterOrEqual ($before + $Hours * 3600)
        $body.attributes.exp | Should -BeLessOrEqual ((Get-UnixNow) + $Hours * 3600)
        $manifest = Get-Content -LiteralPath (Join-Path $script:Out 'package-manifest.json') -Raw | ConvertFrom-Json
        ([datetime]::Parse($manifest.expiresAt).ToUniversalTime() - [datetime]::Parse($manifest.createdAt).ToUniversalTime()).TotalHours | Should -BeLessOrEqual ($Hours + 0.01)
    }

    It 'refuses <Case> with <Id>, calls nothing and leaves no package' -ForEach @(
        @{ Case = 'a vault name that is not one'; Id = 'ConnectConfigError'; Argument = @{ KeyVaultName = 'k' } }
        @{ Case = 'a vault name with a dot'; Id = 'ConnectConfigError'; Argument = @{ KeyVaultName = 'kv.example' } }
        @{ Case = 'a secret name with a slash'; Id = 'ConnectConfigError'; Argument = @{ SecretName = 'a/b' } }
        @{ Case = 'an empty secret name'; Id = 'ConnectConfigError'; Argument = @{ SecretName = '' } }
        @{ Case = 'a plan that does not exist'; Id = 'ConnectConfigError'; Argument = @{ PlanPath = 'C:\no\such\plan.json' } }
        @{ Case = 'a credential file that does not exist'; Id = 'ConnectConfigError'; Argument = @{ CredentialFilePath = 'C:\no\such\credential.txt' } }
        @{ Case = 'an empty folder name'; Id = 'ConnectConfigError'; Argument = @{ OutDir = '' } }
    ) {
        $run = Invoke-Build -Argument $Argument
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly $Id
        @($script:Mock.Calls).Count | Should -Be 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'refuses a package folder that exists, a package path that is a file, and one whose parent does not, and never merges' {
        $null = New-Item -ItemType Directory -Path $script:Out
        $before = @(Get-ChildItem -LiteralPath $script:Out -Force).Count
        (Invoke-Build).Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        @(Get-ChildItem -LiteralPath $script:Out -Force).Count | Should -Be $before
        $file = Join-Path $TestDrive 'a-file-and-not-a-folder'
        [System.IO.File]::WriteAllText($file, 'unchanged')
        (Invoke-Build -Argument @{ OutDir = $file }).Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        [System.IO.File]::ReadAllText($file) | Should -BeExactly 'unchanged'
        (Invoke-Build -Argument @{ OutDir = (Join-Path $TestDrive 'no-parent' 'pkg') }).Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        @($script:Mock.Calls).Count | Should -Be 0
    }

    It 'refuses a plan that holds a secret with ConnectSecretError before anything else, and the error names no value' {
        $plan = Get-Content -LiteralPath $script:PlanFixture -Raw | ConvertFrom-Json -AsHashtable
        $plan['options']['installerSigner'] = $script:PfxCanary
        $file = Join-Path $TestDrive 'secret-plan.json'
        [System.IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $plan -Depth 10), [System.Text.UTF8Encoding]::new($false))
        $run = Invoke-Build -Argument @{ PlanPath = $file }
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectSecretError'
        ($run.Text -join "`n") | Should -Not -Match ([regex]::Escape($script:PfxRun))
        @($script:Mock.Calls).Count | Should -Be 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'refuses a plan that is <Case>' -ForEach @(
        @{ Case = 'not JSON'; Text = 'not json at all' }
        @{ Case = 'not an object'; Text = '[1, 2]' }
        @{ Case = 'valid JSON that the plan schema refuses'; Text = '{"schemaVersion":"1.0.0","planId":"x","tier":"B","steps":[]}' }
    ) {
        $file = Join-Path $TestDrive ('bad-plan-' + [guid]::NewGuid().ToString('N') + '.json')
        [System.IO.File]::WriteAllText($file, $Text, [System.Text.UTF8Encoding]::new($false))
        (Invoke-Build -Argument @{ PlanPath = $file }).Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        @($script:Mock.Calls).Count | Should -Be 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'refuses a credential file that is <Case>, calls nothing and leaves no package' -ForEach @(
        @{ Case = 'empty'; Bytes = [byte[]]@() }
        @{ Case = 'white space only'; Bytes = [byte[]](32, 10, 13, 32) }
        @{ Case = 'not UTF-8'; Bytes = [byte[]](0xC3, 0x28, 0xA0, 0xA1, 0x41) }
        @{ Case = 'one byte over 25 KiB'; Bytes = [byte[]](@(60) + @(32) * 25599 + @(62)) }
    ) {
        $file = Join-Path $TestDrive ('credential-' + [guid]::NewGuid().ToString('N') + '.txt')
        [System.IO.File]::WriteAllBytes($file, $Bytes)
        (Invoke-Build -Argument @{ CredentialFilePath = $file }).Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        @($script:Mock.Calls).Count | Should -Be 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'takes a credential file of exactly 25 KiB, padded with spaces, and one that starts with a byte order mark, and puts the text without the mark' {
        $padded = Join-Path $TestDrive 'padded.txt'
        $text = '<VaultCredentials>' + $script:CredentialCanary + '</VaultCredentials>'
        [System.IO.File]::WriteAllText($padded, $text.PadRight(25600, ' '), [System.Text.UTF8Encoding]::new($false))
        (Invoke-Build -Argument @{ CredentialFilePath = $padded }).Failure | Should -BeNullOrEmpty
        $marked = Join-Path $TestDrive 'marked.txt'
        [System.IO.File]::WriteAllText($marked, $text, [System.Text.UTF8Encoding]::new($true))
        $script:Out = Join-Path $TestDrive ('pkg-' + [guid]::NewGuid().ToString('N'))
        (Invoke-Build -Argument @{ CredentialFilePath = $marked }).Failure | Should -BeNullOrEmpty
        $value = ((Get-RecordedPut)[1].Body | ConvertFrom-Json).value
        $value | Should -BeExactly $text
        $value.StartsWith([string][char]0xFEFF, [System.StringComparison]::Ordinal) | Should -BeFalse
    }
}

Describe 'New-ForgeConnectPackage: a package that is built' {

    BeforeEach {
        $script:SavedExit = Get-ExitCodeState
        $script:Mock = New-ConnectMock
        $script:Out = Join-Path $TestDrive ('pkg-' + [guid]::NewGuid().ToString('N'))
        Mock -ModuleName ConnectPackage Get-ConnectPackageSubscription -MockWith { '22222222-2222-2222-2222-222222222222' }
        Mock -ModuleName StageOrchestrator Resolve-TwinContext -MockWith { [pscustomobject]@{ VnetId = $null } }
        Add-VersionsRoute -Mock $script:Mock
        Add-PutRoute -Mock $script:Mock
        $script:TempBeforeCall = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
    }

    AfterEach {
        Restore-ExitCodeState -State $script:SavedExit
    }

    It 'builds the package: the plan, the 15 files of the closed list, the README and a manifest that validates, with the hash and the size of each file' {
        $run = Invoke-Build
        $run.Failure | Should -BeNullOrEmpty -Because ([string]$run.Failure)
        $result = @($run.Result)[0]
        $result.packagePath | Should -BeExactly ([System.IO.Path]::GetFullPath($script:Out))
        $manifestText = [System.IO.File]::ReadAllText((Join-Path $script:Out 'package-manifest.json'))
        Test-Json -Json $manifestText -SchemaFile $script:SchemaPath | Should -BeTrue
        $manifest = $manifestText | ConvertFrom-Json
        $manifest.packageId | Should -Match '^pkg-[0-9]{14}-[0-9a-f]{4}$'
        @($manifest.files).Count | Should -Be 17
        $manifest.PSObject.Properties.Name | Should -Not -Contain 'schemaVersion'
        foreach ($file in @($manifest.files)) {
            $bytes = [System.IO.File]::ReadAllBytes((Join-Path $script:Out ($file.path -replace '/', [System.IO.Path]::DirectorySeparatorChar)))
            $bytes.Length | Should -Be $file.size
            [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant() | Should -BeExactly $file.sha256
        }
        (@($manifest.files | ForEach-Object { $_.path }) -join ',') | Should -Match '^README\.md,install-plan\.json,src/scripts/Get-ForgeHostDiscovery\.ps1,src/scripts/Install-ForgeConnect\.ps1,src/scripts/dr-pipeline/lib/ConnectCommon\.psm1'
        @(Get-ChildItem -LiteralPath $script:Out -Recurse -File).Count | Should -Be 18
        $manifest.credentialRef.secretUri | Should -BeExactly (Get-SecretUri -Hex ('b' * 32))
        $manifest.credentialRef.expiresAt | Should -BeExactly $manifest.expiresAt
        $result.fileCount | Should -Be 18
    }

    It 'copies the plan byte for byte, so that the hash that was approved is the hash of the copy' {
        (Invoke-Build).Failure | Should -BeNullOrEmpty
        (Get-FileHash -LiteralPath (Join-Path $script:Out 'install-plan.json') -Algorithm SHA256).Hash | Should -BeExactly (Get-FileHash -LiteralPath $script:PlanFixture -Algorithm SHA256).Hash
    }

    It 'writes a README that is free of secret shapes and has no angle bracket, and that names the secret version, the check and the revoke' {
        (Invoke-Build).Failure | Should -BeNullOrEmpty
        $readme = [System.IO.File]::ReadAllText((Join-Path $script:Out 'README.md'))
        (Test-ConnectSecretFree -InputObject $readme).clean | Should -BeTrue
        $readme.IndexOfAny([char[]]'<>') | Should -Be -1 -Because 'the XML-run rule of the scanner takes the text after an angle bracket for a credential blob'
        $readme | Should -Match ([regex]::Escape((Get-SecretUri -Hex ('b' * 32))))
        $readme | Should -Match 'Test-ForgeConnectPackage -Path PACKAGE_FOLDER'
        $readme | Should -Match 'Revoke-ForgeConnectToken -KeyVaultName kv-example -SecretName vault-credential'
    }

    It 'copies each file of the closed list from the source tree byte for byte and mirrors src, so that every relative path of the code resolves' {
        (Invoke-Build).Failure | Should -BeNullOrEmpty
        $manifest = Get-Content -LiteralPath (Join-Path $script:Out 'package-manifest.json') -Raw | ConvertFrom-Json
        foreach ($file in @($manifest.files | Where-Object { $_.path -like 'src/*' })) {
            $source = Join-Path $script:RepoRoot ($file.path -replace '/', [System.IO.Path]::DirectorySeparatorChar)
            (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant() | Should -BeExactly $file.sha256
        }
        Test-Path -LiteralPath (Join-Path $script:Out 'src' 'scripts' 'dr-pipeline' 'schema' 'connect-install-plan.schema.json') | Should -BeTrue
    }

    It 'puts the credential into the body of one PUT, with attributes.exp, and into nothing else of the package' {
        $run = Invoke-Build
        $put = @(Get-RecordedPut)
        $put | Should -HaveCount 1
        $put[0].Url | Should -Match '^https://kv-example\.vault\.azure\.net/secrets/vault-credential\?api-version='
        $put[0].Resource | Should -BeExactly 'https://vault.azure.net'
        $body = $put[0].Body | ConvertFrom-Json
        $body.value | Should -BeExactly $script:CredentialText
        $body.attributes.exp | Should -BeGreaterThan (Get-UnixNow -Hours 71)
        @(Get-ConnectMockCall -Mock $script:Mock | Where-Object { $_.Method -cnotin @('GET', 'PUT') }) | Should -HaveCount 0
        Assert-NoUnmatchedCall -Mock $script:Mock
        $all = @(Get-AllFileText -Root @($script:Out))
        ($all -join "`n").Contains($script:CredentialRun) | Should -BeFalse
        ($run.Text -join "`n").Contains($script:CredentialRun) | Should -BeFalse -Because 'the result, the streams and the errors never hold the credential, though the PUT answer echoes it'
        $run.Failure | Should -BeNullOrEmpty
    }

    It 'reduces the answer of the PUT to the versioned id: the result has the id and the time, never the value, and the answer that echoed the value is not returned' {
        $result = @((Invoke-Build).Result)[0]
        (ConvertTo-Json -InputObject $result -Depth 8) | Should -Not -Match ([regex]::Escape($script:CredentialRun))
        (@($result.PSObject.Properties.Name) -join ',') | Should -BeExactly 'packageId,packagePath,manifestPath,expiresAt,credentialRef,fileCount'
        $result.credentialRef.secretUri | Should -Match '^https://kv-example\.vault\.azure\.net/secrets/vault-credential/[0-9a-f]{32}$'
    }

    It 'writes the request body of the wrapper into the private folder, deletes it with the folder and gives the temp variables back' {
        (Invoke-Build).Failure | Should -BeNullOrEmpty
        $path = (Get-RecordedPut)[0].BodyPath
        $path | Should -Not -BeNullOrEmpty
        (Split-Path -Leaf (Split-Path -Parent $path)) | Should -Match '^forge-connect-[0-9a-f]{32}$'
        Test-Path -LiteralPath (Split-Path -Parent $path) | Should -BeFalse -Because 'the private folder is deleted in finally'
        foreach ($name in 'TMP', 'TEMP', 'TMPDIR') { [string][System.Environment]::GetEnvironmentVariable($name) | Should -BeExactly ([string]$script:TempBeforeCall[$name]) }
    }

    It 'refuses a secret name that has an enabled version that has not expired, and writes nothing' {
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('c' * 32)))
        Add-PutRoute -Mock $script:Mock
        $run = Invoke-Build
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $run.Failure.Exception.Message | Should -Match 'Revoke-ForgeConnectToken'
        @(Get-RecordedPut) | Should -HaveCount 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'takes a secret name whose versions are <Case>' -ForEach @(
        @{ Case = 'disabled'; Enabled = $false; Hours = 5 }
        @{ Case = 'enabled but expired'; Enabled = $true; Hours = -5 }
    ) {
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('c' * 32) -Enabled $Enabled -Exp (Get-UnixNow -Hours $Hours)))
        Add-PutRoute -Mock $script:Mock
        (Invoke-Build).Failure | Should -BeNullOrEmpty
        @(Get-RecordedPut) | Should -HaveCount 1
    }

    It 'refuses when the versions of the secret cannot be read, because a live credential cannot be ruled out, and writes nothing' {
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock -Status 403 -Code Forbidden
        Add-PutRoute -Mock $script:Mock
        $run = Invoke-Build
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        @(Get-RecordedPut) | Should -HaveCount 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'refuses when the list of versions is longer than 20 pages, because a live credential on a later page cannot be ruled out, and writes nothing' {
        $script:Mock.Routes.Clear()
        Add-ConnectMockRoute -Mock $script:Mock -PathPattern '/secrets/vault-credential/versions\?api-version=' -Body @{ value = @((New-VersionEntry -Hex ('c' * 32) -Enabled $false)); nextLink = 'https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&$skiptoken=more' }
        Add-PutRoute -Mock $script:Mock
        $run = Invoke-Build
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        @(Get-ConnectMockCall -Mock $script:Mock -Method GET).Count | Should -Be 20
        @(Get-RecordedPut) | Should -HaveCount 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'follows the second page of the versions and refuses when an enabled version is on it' {
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('d' * 32) -Enabled $true -Exp (Get-UnixNow -Hours 5))) -Pattern 'skiptoken=page2'
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('c' * 32) -Enabled $false)) -NextLink ('https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&$skiptoken=page2')
        Add-PutRoute -Mock $script:Mock
        (Invoke-Build).Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        @(Get-ConnectMockCall -Mock $script:Mock -Method GET).Count | Should -Be 2
        @(Get-RecordedPut) | Should -HaveCount 0
    }

    It 'refuses a credential that is part of a file of the package, and writes nothing to Key Vault: the check is made before the PUT' {
        $line = @([System.IO.File]::ReadAllLines((Join-Path $script:LibDir 'ConnectCommon.psm1')) | Where-Object { $_.Trim().Length -gt 60 })[0].Trim()
        $file = Join-Path $TestDrive 'looks-like-code.txt'
        [System.IO.File]::WriteAllText($file, $line, [System.Text.UTF8Encoding]::new($false))
        $run = Invoke-Build -Argument @{ CredentialFilePath = $file }
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectSecretError'
        @(Get-RecordedPut) | Should -HaveCount 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'searches the files of the package for a credential of 16 characters and does not search for a shorter one' {
        $short = Join-Path $TestDrive 'credential-of-15.txt'
        $long = Join-Path $TestDrive 'credential-of-16.txt'
        [System.IO.File]::WriteAllText($short, '[CmdletBinding(', [System.Text.UTF8Encoding]::new($false))
        [System.IO.File]::WriteAllText($long, '[CmdletBinding()', [System.Text.UTF8Encoding]::new($false))
        (Invoke-Build -Argument @{ CredentialFilePath = $long }).Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectSecretError'
        @(Get-RecordedPut) | Should -HaveCount 0
        $run = Invoke-Build -Argument @{ CredentialFilePath = $short }
        $run.Failure | Should -BeNullOrEmpty -Because ([string]$run.Failure)
        @(Get-RecordedPut) | Should -HaveCount 1
    }

    It 'takes the package apart and disables the secret version when a file of the package has the shape of a secret after the PUT (ConnectSecretError)' {
        Add-PatchRoute -Mock $script:Mock
        $script:RealSecretFree = Get-Command -Name Test-ConnectSecretFree -Module ConnectCommon
        Mock -ModuleName ConnectPackage Test-ConnectSecretFree -MockWith {
            if ($InputObject -is [string]) { [pscustomobject]@{ clean = $false; findings = @() } }
            else { & $script:RealSecretFree -InputObject $InputObject }
        }
        $run = Invoke-Build
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectSecretError'
        Test-Path -LiteralPath $script:Out | Should -BeFalse -Because 'the failed package is deleted'
        $patch = @(Get-ConnectMockCall -Mock $script:Mock -Method PATCH)
        $patch | Should -HaveCount 1
        $patch[0].Url | Should -Match ('/secrets/vault-credential/' + ('b' * 32) + '\?api-version=')
        $body = $patch[0].Body | ConvertFrom-Json
        $body.attributes.enabled | Should -BeFalse
        foreach ($name in 'TMP', 'TEMP', 'TMPDIR') { [string][System.Environment]::GetEnvironmentVariable($name) | Should -BeExactly ([string]$script:TempBeforeCall[$name]) }
    }

    It 'leaves no package and no private folder when the PUT fails, and the error carries no value' {
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock
        Add-PutRoute -Mock $script:Mock -Status 500 -Code InternalServerError
        $run = Invoke-Build
        $run.Failure | Should -Not -BeNullOrEmpty
        ($run.Text -join "`n").Contains($script:CredentialRun) | Should -BeFalse
        Test-Path -LiteralPath $script:Out | Should -BeFalse
        $path = (Get-RecordedPut)[0].BodyPath
        Test-Path -LiteralPath (Split-Path -Parent $path) | Should -BeFalse -Because 'the private folder that held the body file of the failed call is deleted'
        foreach ($name in 'TMP', 'TEMP', 'TMPDIR') { [string][System.Environment]::GetEnvironmentVariable($name) | Should -BeExactly ([string]$script:TempBeforeCall[$name]) }
    }

    It 'refuses an answer of the PUT that has no versioned id, takes the package apart and finds that no version was recorded to disable' {
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock
        Add-PutRoute -Mock $script:Mock -Id 'https://kv-example.vault.azure.net/secrets/vault-credential'
        $run = Invoke-Build
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $run.Failure.Exception.Message | Should -Match 'versioned id'
        Test-Path -LiteralPath $script:Out | Should -BeFalse
        @(Get-ConnectMockCall -Mock $script:Mock -Method PATCH) | Should -HaveCount 0 -Because 'a version with no usable id cannot be disabled'
    }

    It 'writes nothing and calls nothing under -WhatIf, and takes no confirmation with -Confirm:$false only' {
        $arguments = @{ OutDir = $script:Out; PlanPath = $script:PlanFixture; KeyVaultName = $script:Vault; SecretName = $script:Secret; CredentialFilePath = $script:CredentialFile; WhatIf = $true }
        $run = Invoke-Capture { New-ForgeConnectPackage @arguments }
        $run.Failure | Should -BeNullOrEmpty
        @($run.Result) | Should -HaveCount 0
        @($script:Mock.Calls).Count | Should -Be 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'leaves the credential file of the owner where it is, and its text as it was' {
        $before = (Get-FileHash -LiteralPath $script:CredentialFile).Hash
        (Invoke-Build).Failure | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:CredentialFile | Should -BeTrue
        (Get-FileHash -LiteralPath $script:CredentialFile).Hash | Should -BeExactly $before
    }
}

Describe 'Test-ForgeConnectPackage' {

    BeforeEach {
        $script:SavedExit = Get-ExitCodeState
        $script:Mock = New-ConnectMock
        $script:Out = Join-Path $TestDrive ('pkg-' + [guid]::NewGuid().ToString('N'))
        Mock -ModuleName ConnectPackage Get-ConnectPackageSubscription -MockWith { '22222222-2222-2222-2222-222222222222' }
        Mock -ModuleName StageOrchestrator Resolve-TwinContext -MockWith { [pscustomobject]@{ VnetId = $null } }
        Add-VersionsRoute -Mock $script:Mock
        Add-PutRoute -Mock $script:Mock
        (Invoke-Build).Failure | Should -BeNullOrEmpty
        $script:Mock.Routes.Clear()
        $script:Mock.Calls.Clear()
        $builtManifest = Get-Content -LiteralPath (Join-Path $script:Out 'package-manifest.json') -Raw | ConvertFrom-Json
        $builtExpiry = [DateTimeOffset](([datetime]$builtManifest.expiresAt).ToUniversalTime())
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('b' * 32) -Enabled $true -Exp $builtExpiry.ToUnixTimeSeconds()))
    }

    AfterEach {
        Restore-ExitCodeState -State $script:SavedExit
    }

    It 'passes a package that was just built: five checks, each pass, and the answer has the package id and the overall word' {
        $answer = Test-ForgeConnectPackage -Path $script:Out
        (@($answer.checks | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'manifest-schema,file-hashes,secret-free,not-expired,credential-secret'
        (@($answer.checks | ForEach-Object { $_.state } | Sort-Object -Unique) -join ',') | Should -BeExactly 'pass'
        $answer.overall | Should -BeExactly 'pass'
        $answer.packageId | Should -Match '^pkg-[0-9]{14}-[0-9a-f]{4}$'
    }

    It 'reads the list of versions only, never the value of the secret: one GET of the versions and nothing else' {
        $null = Test-ForgeConnectPackage -Path $script:Out
        $calls = @(Get-ConnectMockCall -Mock $script:Mock)
        $calls | Should -HaveCount 1
        $calls[0].Method | Should -BeExactly 'GET'
        $calls[0].Url | Should -Match '/secrets/vault-credential/versions\?api-version='
        $calls[0].Resource | Should -BeExactly 'https://vault.azure.net'
    }

    It 'fails file-hashes for a file that was changed, one that is missing and one that is not listed' {
        [System.IO.File]::AppendAllText((Join-Path $script:Out 'install-plan.json'), ' ')
        [System.IO.File]::Delete((Join-Path $script:Out 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanJson.psm1'))
        [System.IO.File]::WriteAllText((Join-Path $script:Out 'extra.txt'), 'x')
        $answer = Test-ForgeConnectPackage -Path $script:Out
        $check = @($answer.checks | Where-Object { $_.id -ceq 'file-hashes' })[0]
        $check.state | Should -BeExactly 'fail'
        $check.reason | Should -Match 'changed: install-plan\.json'
        $check.reason | Should -Match 'missing: src/scripts/dr-pipeline/lib/ScanJson\.psm1'
        $check.reason | Should -Match 'unlisted: extra\.txt'
        $answer.overall | Should -BeExactly 'fail'
    }

    It 'fails file-hashes when a required file is replaced by another valid manifest entry' {
        $manifestFile = Join-Path $script:Out 'package-manifest.json'
        $manifest = Get-Content -LiteralPath $manifestFile -Raw | ConvertFrom-Json -AsHashtable
        $relative = 'src/scripts/dr-pipeline/lib/ScanJson.psm1'
        $extra = 'src/scripts/dr-pipeline/lib/Extra.psm1'
        $manifest['files'] = @($manifest['files'] | Where-Object { [string]$_['path'] -cne $relative })
        $oldPath = [System.IO.Path]::Combine($script:Out, ($relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)))
        [System.IO.File]::Delete($oldPath)
        $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes('# synthetic package member')
        $extraPath = [System.IO.Path]::Combine($script:Out, ($extra.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)))
        [System.IO.File]::WriteAllBytes($extraPath, $bytes)
        $manifest['files'] += [ordered]@{
            path   = $extra
            sha256 = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
            size   = $bytes.Length
        }
        [System.IO.File]::WriteAllText($manifestFile, (ConvertTo-Json -InputObject $manifest -Depth 6), [System.Text.UTF8Encoding]::new($false))

        $answer = Test-ForgeConnectPackage -Path $script:Out
        $check = @($answer.checks | Where-Object { $_.id -ceq 'file-hashes' })[0]
        $check.state | Should -BeExactly 'fail'
        $check.reason | Should -Match 'missing manifest entry: src/scripts/dr-pipeline/lib/ScanJson\.psm1'
        $check.reason | Should -Match 'unexpected manifest entry: src/scripts/dr-pipeline/lib/Extra\.psm1'
        $answer.overall | Should -BeExactly 'fail'
    }

    It 'fails secret-free for a README that holds a secret shape, and never prints the value' {
        [System.IO.File]::AppendAllText((Join-Path $script:Out 'README.md'), "`n" + $script:PfxCanary + "`n")
        $answer = Test-ForgeConnectPackage -Path $script:Out
        $check = @($answer.checks | Where-Object { $_.id -ceq 'secret-free' })[0]
        $check.state | Should -BeExactly 'fail'
        (ConvertTo-Json -InputObject $answer -Depth 6) | Should -Not -Match ([regex]::Escape($script:PfxRun))
    }

    It 'fails not-expired for a manifest whose time has passed' {
        $file = Join-Path $script:Out 'package-manifest.json'
        $manifest = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
        $manifest['createdAt'] = '2020-01-01T00:00:00Z'
        $manifest['expiresAt'] = '2020-01-02T00:00:00Z'
        $manifest['credentialRef']['expiresAt'] = '2020-01-02T00:00:00Z'
        [System.IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $manifest -Depth 6), [System.Text.UTF8Encoding]::new($false))
        $answer = Test-ForgeConnectPackage -Path $script:Out
        @($answer.checks | Where-Object { $_.id -ceq 'not-expired' })[0].state | Should -BeExactly 'fail'
        $answer.overall | Should -BeExactly 'fail'
    }

    It 'reports <Case> as manifest-schema failure instead of throwing' -ForEach @(
        @{
            Case = 'a timestamp that has a schema-shaped but impossible calendar value'
            Mutate = { param($manifest) $manifest['createdAt'] = '2026-99-99T99:99:99Z' }
        }
        @{
            Case = 'an expiry lifetime of zero hours'
            Mutate = {
                param($manifest)
                $manifest['createdAt'] = $manifest['expiresAt']
            }
        }
        @{
            Case = 'an expiry lifetime above 72 hours'
            Mutate = {
                param($manifest)
                $expires = [DateTimeOffset](([datetime]$manifest['expiresAt']).ToUniversalTime())
                $manifest['createdAt'] = $expires.AddHours(-73).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
            }
        }
        @{
            Case = 'a credential expiry that differs from the package expiry'
            Mutate = {
                param($manifest)
                $expires = [DateTimeOffset](([datetime]$manifest['expiresAt']).ToUniversalTime())
                $manifest['credentialRef']['expiresAt'] = $expires.AddHours(-1).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
            }
        }
    ) {
        $file = Join-Path $script:Out 'package-manifest.json'
        $manifest = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
        & $Mutate $manifest
        [System.IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $manifest -Depth 6), [System.Text.UTF8Encoding]::new($false))

        $failure = $null
        $answer = $null
        try { $answer = Test-ForgeConnectPackage -Path $script:Out }
        catch { $failure = $_ }
        $failure | Should -BeNullOrEmpty
        @($answer.checks | Where-Object { $_.id -ceq 'manifest-schema' })[0].state | Should -BeExactly 'fail'
        $answer.overall | Should -BeExactly 'fail'
    }

    It 'fails manifest-schema for a manifest with a member that the schema does not know, and leaves the other checks that need it unavailable' {
        $file = Join-Path $script:Out 'package-manifest.json'
        $manifest = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable
        $manifest['schemaVersion'] = '1.0.0'
        [System.IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $manifest -Depth 6), [System.Text.UTF8Encoding]::new($false))
        $answer = Test-ForgeConnectPackage -Path $script:Out
        @($answer.checks | Where-Object { $_.id -ceq 'manifest-schema' })[0].state | Should -BeExactly 'fail'
        (@($answer.checks | Where-Object { $_.id -cin @('file-hashes', 'not-expired', 'credential-secret') } | ForEach-Object { $_.state } | Sort-Object -Unique) -join ',') | Should -BeExactly 'unavailable'
        $answer.overall | Should -BeExactly 'fail'
        $answer.packageId | Should -BeExactly ''
    }

    It 'fails manifest-schema with the reason that the manifest is missing when the folder has none, and leaves the three checks that need it unavailable' {
        [System.IO.File]::Delete((Join-Path $script:Out 'package-manifest.json'))
        $answer = Test-ForgeConnectPackage -Path $script:Out
        $check = @($answer.checks | Where-Object { $_.id -ceq 'manifest-schema' })[0]
        $check.state | Should -BeExactly 'fail'
        $check.reason | Should -BeExactly 'the manifest is missing'
        (@($answer.checks | Where-Object { $_.id -cin @('file-hashes', 'not-expired', 'credential-secret') } | ForEach-Object { '{0}:{1}' -f $_.state, $_.reason } | Sort-Object -Unique) -join ',') | Should -BeExactly 'unavailable:manifest-invalid'
        $answer.overall | Should -BeExactly 'fail'
        @(Get-ConnectMockCall -Mock $script:Mock) | Should -HaveCount 0
    }

    It 'fails credential-secret for a version that is <Case>' -ForEach @(
        @{ Case = 'disabled'; Reason = 'credential-disabled'; Version = @{ Enabled = $false; Hours = 70 } }
        @{ Case = 'expired'; Reason = 'credential-expired'; Version = @{ Enabled = $true; Hours = -1 } }
    ) {
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('b' * 32) -Enabled $Version.Enabled -Exp (Get-UnixNow -Hours $Version.Hours)))
        $answer = Test-ForgeConnectPackage -Path $script:Out
        $check = @($answer.checks | Where-Object { $_.id -ceq 'credential-secret' })[0]
        $check.state | Should -BeExactly 'fail'
        $check.reason | Should -BeExactly $Reason
        $answer.overall | Should -BeExactly 'fail'
    }

    It 'fails credential-secret when the enabled secret expiry differs from the package expiry' {
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('b' * 32) -Enabled $true -Exp (Get-UnixNow -Hours 70)))
        $answer = Test-ForgeConnectPackage -Path $script:Out
        $check = @($answer.checks | Where-Object { $_.id -ceq 'credential-secret' })[0]
        $check.state | Should -BeExactly 'fail'
        $check.reason | Should -BeExactly 'credential-expiry-mismatch'
        $answer.overall | Should -BeExactly 'fail'
    }

    It 'fails credential-secret when the version of the manifest is not in the list or the secret is gone' {
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('c' * 32)))
        @((Test-ForgeConnectPackage -Path $script:Out).checks | Where-Object { $_.id -ceq 'credential-secret' })[0].reason | Should -BeExactly 'credential-missing'
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock -Status 404 -Code SecretNotFound
        @((Test-ForgeConnectPackage -Path $script:Out).checks | Where-Object { $_.id -ceq 'credential-secret' })[0].reason | Should -BeExactly 'credential-missing'
    }

    It 'says unavailable(<Reason>) when the secret cannot be read for <Case>, and the overall word is incomplete' -ForEach @(
        @{ Case = 'a refusal of access'; Status = 403; Code = 'Forbidden'; Reason = 'key-access' }
        @{ Case = 'a service error'; Status = 500; Code = 'InternalServerError'; Reason = 'engine-error' }
    ) {
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock -Status $Status -Code $Code
        $answer = Test-ForgeConnectPackage -Path $script:Out
        $check = @($answer.checks | Where-Object { $_.id -ceq 'credential-secret' })[0]
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly $Reason
        $answer.overall | Should -BeExactly 'incomplete'
    }

    It 'refuses a path that is not a folder with ConnectConfigError' {
        (Get-Failure { Test-ForgeConnectPackage -Path (Join-Path $TestDrive 'no-such-package') }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        (Get-Failure { Test-ForgeConnectPackage -Path '' }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
    }
}

Describe 'Revoke-ForgeConnectToken' {

    BeforeEach {
        $script:SavedExit = Get-ExitCodeState
        $script:Mock = New-ConnectMock
        Mock -ModuleName ConnectPackage Get-ConnectPackageSubscription -MockWith { '22222222-2222-2222-2222-222222222222' }
        Mock -ModuleName StageOrchestrator Resolve-TwinContext -MockWith { [pscustomobject]@{ VnetId = $null } }
    }

    AfterEach {
        Restore-ExitCodeState -State $script:SavedExit
    }

    It 'disables every enabled version and sets exp to now, and says revoked with the number' {
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('a' * 32)), (New-VersionEntry -Hex ('b' * 32)), (New-VersionEntry -Hex ('c' * 32) -Enabled $false))
        Add-PatchRoute -Mock $script:Mock
        $before = Get-UnixNow
        $answer = Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName $script:Secret -Confirm:$false
        $answer.state | Should -BeExactly 'revoked'
        $answer.versionsRevoked | Should -Be 2
        $answer.secretName | Should -BeExactly $script:Secret
        $patch = @(Get-ConnectMockCall -Mock $script:Mock -Method PATCH)
        $patch | Should -HaveCount 2
        foreach ($call in $patch) {
            $body = $call.Body | ConvertFrom-Json
            $body.attributes.enabled | Should -BeFalse
            $body.attributes.exp | Should -BeGreaterOrEqual $before
            $body.attributes.exp | Should -BeLessOrEqual ((Get-UnixNow) + 1)
        }
        (@($patch | ForEach-Object { ($_.Url -split '/')[5] -replace '\?.*$', '' }) -join ',') | Should -BeExactly (('a' * 32) + ',' + ('b' * 32))
    }

    It 'says already-revoked and sends no PATCH when no version is enabled: a second run changes nothing' {
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('a' * 32) -Enabled $false), (New-VersionEntry -Hex ('b' * 32) -Enabled $false))
        $answer = Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName $script:Secret -Confirm:$false
        $answer.state | Should -BeExactly 'already-revoked'
        $answer.versionsRevoked | Should -Be 0
        @(Get-ConnectMockCall -Mock $script:Mock -Method PATCH) | Should -HaveCount 0
    }

    It 'says absent when the secret is not there, and sends no PATCH' {
        Add-VersionsRoute -Mock $script:Mock -Status 404 -Code SecretNotFound
        $answer = Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName $script:Secret -Confirm:$false
        $answer.state | Should -BeExactly 'absent'
        $answer.versionsRevoked | Should -Be 0
        @(Get-ConnectMockCall -Mock $script:Mock -Method PATCH) | Should -HaveCount 0
    }

    It 'follows the pages of the versions and revokes the enabled version on the second page' {
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('d' * 32))) -Pattern 'skiptoken=page2'
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('c' * 32) -Enabled $false)) -NextLink ('https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&$skiptoken=page2')
        Add-PatchRoute -Mock $script:Mock
        $answer = Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName $script:Secret -Confirm:$false
        $answer.state | Should -BeExactly 'revoked'
        $answer.versionsRevoked | Should -Be 1
        @(Get-ConnectMockCall -Mock $script:Mock -Method PATCH)[0].Url | Should -Match ('/' + ('d' * 32) + '\?api-version=')
    }

    It 'says unavailable when the versions cannot be read in full, and revokes what was read' {
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('a' * 32))) -NextLink 'https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01'
        Add-PatchRoute -Mock $script:Mock
        $answer = Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName $script:Secret -Confirm:$false
        $answer.state | Should -BeExactly 'unavailable'
        $answer.versionsRevoked | Should -Be 1
        @(Get-ConnectMockCall -Mock $script:Mock -Method PATCH) | Should -HaveCount 1
        $script:Mock.Routes.Clear()
        $script:Mock.Calls.Clear()
        Add-VersionsRoute -Mock $script:Mock -Status 403 -Code Forbidden
        (Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName $script:Secret -Confirm:$false).state | Should -BeExactly 'unavailable'
        @(Get-ConnectMockCall -Mock $script:Mock -Method PATCH) | Should -HaveCount 0
    }

    It 'takes an empty nextLink as the end of the list, not as a link that cannot be followed' {
        Add-ConnectMockRoute -Mock $script:Mock -PathPattern '/secrets/vault-credential/versions\?api-version=' -Body @{ value = @((New-VersionEntry -Hex ('a' * 32))); nextLink = '' }
        Add-PatchRoute -Mock $script:Mock
        $answer = Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName $script:Secret -Confirm:$false
        $answer.state | Should -BeExactly 'revoked'
        $answer.versionsRevoked | Should -Be 1
    }

    It 'reads at most 20 pages of a list that never ends: 20 GETs and the answer unavailable' {
        Add-ConnectMockRoute -Mock $script:Mock -PathPattern '/secrets/vault-credential/versions\?api-version=' -Body @{ value = @((New-VersionEntry -Hex ('a' * 32) -Enabled $false)); nextLink = 'https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&$skiptoken=more' }
        $answer = Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName $script:Secret -Confirm:$false
        $answer.state | Should -BeExactly 'unavailable'
        @(Get-ConnectMockCall -Mock $script:Mock -Method GET).Count | Should -Be 20
        @(Get-ConnectMockCall -Mock $script:Mock -Method PATCH) | Should -HaveCount 0
    }

    It 'says absent for the service code SecretNotFound under another status than 404, and unavailable for any other failure' {
        Add-VersionsRoute -Mock $script:Mock -Status 400 -Code SecretNotFound
        (Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName $script:Secret -Confirm:$false).state | Should -BeExactly 'absent'
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock -Status 400 -Code BadParameter
        (Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName $script:Secret -Confirm:$false).state | Should -BeExactly 'unavailable'
    }

    It 'counts a version as enabled only when enabled is the boolean true: the text false and the number 0 are not enabled, and no PATCH is sent for them' {
        Add-ConnectMockRoute -Mock $script:Mock -PathPattern '/secrets/vault-credential/versions\?api-version=' -Body @{ value = @(
                @{ id = (Get-SecretUri -Hex ('a' * 32)); attributes = @{ enabled = 'false'; exp = (Get-UnixNow -Hours 5) } }
                @{ id = (Get-SecretUri -Hex ('b' * 32)); attributes = @{ enabled = 0; exp = (Get-UnixNow -Hours 5) } }
            )
        }
        $answer = Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName $script:Secret -Confirm:$false
        $answer.state | Should -BeExactly 'already-revoked'
        @(Get-ConnectMockCall -Mock $script:Mock -Method PATCH) | Should -HaveCount 0
    }

    It 'sends only GET and PATCH: nothing is deleted' {
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('a' * 32)))
        Add-PatchRoute -Mock $script:Mock
        $null = Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName $script:Secret -Confirm:$false
        (@(Get-ConnectMockCall -Mock $script:Mock | ForEach-Object { $_.Method } | Sort-Object -Unique) -join ',') | Should -BeExactly 'GET,PATCH'
    }

    It 'calls nothing under -WhatIf, and refuses a name that is not a vault or a secret name with ConnectConfigError' {
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('a' * 32)))
        @(Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName $script:Secret -WhatIf) | Should -HaveCount 0
        @($script:Mock.Calls).Count | Should -Be 0
        (Get-Failure { Revoke-ForgeConnectToken -KeyVaultName 'k' -SecretName $script:Secret -Confirm:$false }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        (Get-Failure { Revoke-ForgeConnectToken -KeyVaultName $script:Vault -SecretName 'a/b' -Confirm:$false }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        @($script:Mock.Calls).Count | Should -Be 0
    }
}

Describe 'Test-ConnectVaultCredentialReadiness' {

    BeforeEach {
        $script:SavedExit = Get-ExitCodeState
        $script:Mock = New-ConnectMock
        Set-ReadyWorld
    }

    AfterEach {
        Restore-ExitCodeState -State $script:SavedExit
    }

    It 'returns nothing for a machine that is ready, and changes nothing: no certificate, no credential, no REST call' {
        @(Test-ConnectVaultCredentialReadiness -VaultId $script:VaultId) | Should -HaveCount 0
        Should -Invoke -CommandName Add-ConnectEphemeralCertificate -ModuleName ConnectPackage -Times 0 -Exactly
        Should -Invoke -CommandName Save-ConnectVaultCredentialFile -ModuleName ConnectPackage -Times 0 -Exactly
        Should -Invoke -CommandName Clear-ConnectEphemeralCertificate -ModuleName ConnectPackage -Times 0 -Exactly
        @($script:Mock.Calls).Count | Should -Be 0
    }

    It 'names <Item> when <Case>, and only that item' -ForEach @(
        @{ Item = 'certificate-store'; Case = 'the host has no store that opens'; Seam = 'Test-ConnectCertificateStore'; Answer = $false }
        @{ Item = 'new-selfsignedcertificate'; Case = 'the cmdlet is missing'; Seam = 'Test-ConnectCommandPresent'; Answer = $false }
        @{ Item = 'az-recoveryservices-version'; Case = 'the module is older than 2.7.0'; Seam = 'Get-ConnectModuleVersion'; Answer = [version]'2.6.9' }
        @{ Item = 'az-recoveryservices-version'; Case = 'the module is not installed'; Seam = 'Get-ConnectModuleVersion'; Answer = '' }
        @{ Item = 'az-context'; Case = 'the Az context is on another subscription'; Seam = 'Get-ConnectAzContextSubscription'; Answer = '33333333-3333-3333-3333-333333333333' }
        @{ Item = 'az-context'; Case = 'there is no Az context'; Seam = 'Get-ConnectAzContextSubscription'; Answer = '' }
        @{ Item = 'vault-role'; Case = 'the account holds no role that can register a certificate'; Seam = 'Get-ConnectVaultRoleName'; Answer = [string[]]@('Reader', 'Backup Reader') }
    ) {
        $script:MockAnswer = $Answer
        Mock -ModuleName ConnectPackage $Seam -MockWith { if ($script:MockAnswer -is [string] -and $script:MockAnswer.Length -eq 0) { $null } else { $script:MockAnswer } }
        (@(Test-ConnectVaultCredentialReadiness -VaultId $script:VaultId) -join ',') | Should -BeExactly $Item
    }

    It 'takes the version 2.7.0 and a later one, and the role Contributor or Owner as well as Backup Contributor' {
        foreach ($version in '2.7.0', '2.7.1', '3.0.0') {
            $script:VersionAnswer = [version]$version
            Mock -ModuleName ConnectPackage Get-ConnectModuleVersion -MockWith { $script:VersionAnswer }
            @(Test-ConnectVaultCredentialReadiness -VaultId $script:VaultId) | Should -HaveCount 0
        }
        foreach ($role in 'Contributor', 'Owner') {
            $script:RoleAnswer = [string[]]@($role)
            Mock -ModuleName ConnectPackage Get-ConnectVaultRoleName -MockWith { $script:RoleAnswer }
            @(Test-ConnectVaultCredentialReadiness -VaultId $script:VaultId) | Should -HaveCount 0
        }
    }

    It 'counts a probe that throws as unmet, and names all that are unmet in the order of the list' {
        Mock -ModuleName ConnectPackage Test-ConnectCertificateStore -MockWith { throw 'no' }
        Mock -ModuleName ConnectPackage Get-ConnectAzContextSubscription -MockWith { throw 'no' }
        Mock -ModuleName ConnectPackage Get-ConnectVaultRoleName -MockWith { throw 'no' }
        (@(Test-ConnectVaultCredentialReadiness -VaultId $script:VaultId) -join ',') | Should -BeExactly 'certificate-store,az-context,vault-role'
    }

    It 'counts a probe that throws as unmet for each of the five probes, and names all five in the order of the list' {
        foreach ($probe in 'Test-ConnectCertificateStore', 'Test-ConnectCommandPresent', 'Get-ConnectModuleVersion', 'Get-ConnectAzContextSubscription', 'Get-ConnectVaultRoleName') {
            Mock -ModuleName ConnectPackage $probe -MockWith { throw 'no' }
        }
        (@(Test-ConnectVaultCredentialReadiness -VaultId $script:VaultId) -join ',') | Should -BeExactly 'certificate-store,new-selfsignedcertificate,az-recoveryservices-version,az-context,vault-role'
    }

    It 'refuses a vault id that is not the id of a Recovery Services vault with ConnectConfigError' -ForEach @(
        @{ Id = '' }
        @{ Id = 'vault-example' }
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.Compute/virtualMachines/vm' }
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.RecoveryServices/vaults/vault-example/backupJobs' }
    ) {
        (Get-Failure { Test-ConnectVaultCredentialReadiness -VaultId $Id }).FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
    }
}

Describe 'New-ForgeConnectPackage -GenerateVaultCredential' {

    BeforeEach {
        $script:SavedExit = Get-ExitCodeState
        $script:Mock = New-ConnectMock
        $script:Out = Join-Path $TestDrive ('pkg-' + [guid]::NewGuid().ToString('N'))
        Mock -ModuleName ConnectPackage Get-ConnectPackageSubscription -MockWith { '22222222-2222-2222-2222-222222222222' }
        Mock -ModuleName StageOrchestrator Resolve-TwinContext -MockWith { [pscustomobject]@{ VnetId = $null } }
        Set-ReadyWorld
        Add-VersionsRoute -Mock $script:Mock
        Add-PutRoute -Mock $script:Mock
        $script:TempBeforeCall = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
    }

    AfterEach {
        Restore-ExitCodeState -State $script:SavedExit
    }

    It 'generates the credential for a ready machine: the PUT carries the credential, the package is built, and the certificate is removed once by its exact thumbprint' {
        $run = Invoke-Build -Argument @{ GenerateVaultCredential = $true; VaultId = $script:VaultId } -Remove @('CredentialFilePath')
        $run.Failure | Should -BeNullOrEmpty -Because ([string]$run.Failure)
        (Get-RecordedPut)[0].Body | Should -Match ([regex]::Escape($script:CredentialRun))
        Test-Path -LiteralPath (Join-Path $script:Out 'package-manifest.json') | Should -BeTrue
        @($script:Removed) | Should -HaveCount 1
        $script:Removed[0] | Should -BeExactly $script:Thumbprint
        Should -Invoke -CommandName Add-ConnectEphemeralCertificate -ModuleName ConnectPackage -Times 1 -Exactly -ParameterFilter { $Hours -le 48 }
    }

    It 'passes the PFX only as the argument of the credential cmdlet, and the PFX is in no file, no result and no stream' {
        $run = Invoke-Build -Argument @{ GenerateVaultCredential = $true; VaultId = $script:VaultId } -Remove @('CredentialFilePath')
        $run.Failure | Should -BeNullOrEmpty
        @($script:SavedPfx) | Should -HaveCount 1
        $script:SavedPfx[0] | Should -BeExactly $script:PfxCanary
        $found = @(Get-AllFileText -Root (@($script:Out, $TestDrive.ToString()) + @(Get-ForgeTempFolder)) | Where-Object { $_.Contains($script:PfxRun) })
        $found | Should -HaveCount 0
        ($run.Text -join "`n").Contains($script:PfxRun) | Should -BeFalse
        (@(Get-ConnectMockCall -Mock $script:Mock | ForEach-Object { $_.Url + $_.Body }) -join "`n").Contains($script:PfxRun) | Should -BeFalse
    }

    It 'writes no certificate file: no .pfx, .cer, .pem, .key or .p12 file exists under the package, the test drive or a private folder of the temp folder' {
        (Invoke-Build -Argument @{ GenerateVaultCredential = $true; VaultId = $script:VaultId } -Remove @('CredentialFilePath')).Failure | Should -BeNullOrEmpty
        foreach ($root in (@($script:Out, $TestDrive.ToString()) + @(Get-ForgeTempFolder))) {
            @(Get-ChildItem -LiteralPath $root -Recurse -File -Force -ErrorAction SilentlyContinue | Where-Object { $_.Extension -cin @('.pfx', '.cer', '.pem', '.key', '.p12') }) | Should -HaveCount 0
        }
        @(Get-ForgeTempFolder) | Should -HaveCount 0 -Because 'the private folder of the call is deleted'
    }

    It 'removes the certificate by its thumbprint after a failed download, and writes nothing to Key Vault and leaves no package' {
        Mock -ModuleName ConnectPackage Save-ConnectVaultCredentialFile -MockWith { throw 'the download failed' }
        $run = Invoke-Build -Argument @{ GenerateVaultCredential = $true; VaultId = $script:VaultId } -Remove @('CredentialFilePath')
        $run.Failure | Should -Not -BeNullOrEmpty
        @($script:Removed) | Should -HaveCount 1
        $script:Removed[0] | Should -BeExactly $script:Thumbprint
        @(Get-RecordedPut) | Should -HaveCount 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'removes the certificate by its thumbprint after the export of the PFX threw' {
        Mock -ModuleName ConnectPackage Export-ConnectCertificatePfx -MockWith { throw 'the export failed' }
        (Invoke-Build -Argument @{ GenerateVaultCredential = $true; VaultId = $script:VaultId } -Remove @('CredentialFilePath')).Failure | Should -Not -BeNullOrEmpty
        @($script:Removed) | Should -HaveCount 1
        @(Get-RecordedPut) | Should -HaveCount 0
    }

    It 'removes no certificate that was never created: a failed creation leaves nothing to remove' {
        Mock -ModuleName ConnectPackage Add-ConnectEphemeralCertificate -MockWith { throw 'no certificate' }
        (Invoke-Build -Argument @{ GenerateVaultCredential = $true; VaultId = $script:VaultId } -Remove @('CredentialFilePath')).Failure | Should -Not -BeNullOrEmpty
        @($script:Removed) | Should -HaveCount 0
        Should -Invoke -CommandName Clear-ConnectEphemeralCertificate -ModuleName ConnectPackage -Times 0 -Exactly
    }

    It 'has the certificate gone already when the PUT fails later: it was removed before any call to Key Vault, so a failed PUT leaves it out of the store too' {
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock
        Add-PutRoute -Mock $script:Mock -Status 500 -Code InternalServerError
        (Invoke-Build -Argument @{ GenerateVaultCredential = $true; VaultId = $script:VaultId } -Remove @('CredentialFilePath')).Failure | Should -Not -BeNullOrEmpty
        @($script:Removed) | Should -HaveCount 1
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'fails closed when the machine is not ready for <Item> and no credential file is given: ConnectConfigError names the item and the alternative, and nothing is created, called or written' -ForEach @(
        @{ Item = 'certificate-store'; Seam = 'Test-ConnectCertificateStore'; Answer = $false }
        @{ Item = 'new-selfsignedcertificate'; Seam = 'Test-ConnectCommandPresent'; Answer = $false }
        @{ Item = 'az-recoveryservices-version'; Seam = 'Get-ConnectModuleVersion'; Answer = [version]'2.6.0' }
        @{ Item = 'az-context'; Seam = 'Get-ConnectAzContextSubscription'; Answer = '33333333-3333-3333-3333-333333333333' }
        @{ Item = 'vault-role'; Seam = 'Get-ConnectVaultRoleName'; Answer = [string[]]@('Reader') }
    ) {
        $script:MockAnswer = $Answer
        Mock -ModuleName ConnectPackage $Seam -MockWith { $script:MockAnswer }
        $run = Invoke-Build -Argument @{ GenerateVaultCredential = $true; VaultId = $script:VaultId } -Remove @('CredentialFilePath')
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $run.Failure.Exception.Message | Should -Match ([regex]::Escape($Item))
        $run.Failure.Exception.Message | Should -Match '-CredentialFilePath'
        Should -Invoke -CommandName Add-ConnectEphemeralCertificate -ModuleName ConnectPackage -Times 0 -Exactly
        Should -Invoke -CommandName Save-ConnectVaultCredentialFile -ModuleName ConnectPackage -Times 0 -Exactly
        Should -Invoke -CommandName Clear-ConnectEphemeralCertificate -ModuleName ConnectPackage -Times 0 -Exactly
        @($script:Mock.Calls).Count | Should -Be 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'calls no certificate and no vault-credential cmdlet with -CredentialFilePath, even on a ready machine' {
        (Invoke-Build).Failure | Should -BeNullOrEmpty
        Should -Invoke -CommandName Add-ConnectEphemeralCertificate -ModuleName ConnectPackage -Times 0 -Exactly
        Should -Invoke -CommandName Export-ConnectCertificatePfx -ModuleName ConnectPackage -Times 0 -Exactly
        Should -Invoke -CommandName Save-ConnectVaultCredentialFile -ModuleName ConnectPackage -Times 0 -Exactly
        Should -Invoke -CommandName Clear-ConnectEphemeralCertificate -ModuleName ConnectPackage -Times 0 -Exactly
        Should -Invoke -CommandName Test-ConnectCertificateStore -ModuleName ConnectPackage -Times 0 -Exactly
    }

    It 'calls nothing under -WhatIf on the generating path: no readiness probe, no certificate, no REST call' {
        $run = Invoke-Capture { New-ForgeConnectPackage -OutDir $script:Out -PlanPath $script:PlanFixture -KeyVaultName $script:Vault -SecretName $script:Secret -GenerateVaultCredential -VaultId $script:VaultId -WhatIf }
        $run.Failure | Should -BeNullOrEmpty
        Should -Invoke -CommandName Add-ConnectEphemeralCertificate -ModuleName ConnectPackage -Times 0 -Exactly
        Should -Invoke -CommandName Test-ConnectCertificateStore -ModuleName ConnectPackage -Times 0 -Exactly
        @($script:Mock.Calls).Count | Should -Be 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'refuses a vault id that is not the id of a Recovery Services vault before the confirmation: -WhatIf refuses it too, and nothing is probed or called' {
        $arguments = @{ OutDir = $script:Out; PlanPath = $script:PlanFixture; KeyVaultName = $script:Vault; SecretName = $script:Secret; GenerateVaultCredential = $true; VaultId = '/subscriptions/not-a-guid/providers/Microsoft.RecoveryServices/vaults/vault-example'; WhatIf = $true }
        $run = Invoke-Capture { New-ForgeConnectPackage @arguments }
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        Should -Invoke -CommandName Test-ConnectCertificateStore -ModuleName ConnectPackage -Times 0 -Exactly
        @($script:Mock.Calls).Count | Should -Be 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'refuses a credential file that the cmdlet put outside the folder that was given for it' {
        Mock -ModuleName ConnectPackage Save-ConnectVaultCredentialFile -MockWith { $script:CredentialFile }
        $run = Invoke-Build -Argument @{ GenerateVaultCredential = $true; VaultId = $script:VaultId } -Remove @('CredentialFilePath')
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        @($script:Removed) | Should -HaveCount 1
        Test-Path -LiteralPath $script:CredentialFile | Should -BeTrue -Because 'a file outside the private folder is never deleted'
        @(Get-RecordedPut) | Should -HaveCount 0
    }

    It 'deletes the generated credential file and its folder after success' {
        (Invoke-Build -Argument @{ GenerateVaultCredential = $true; VaultId = $script:VaultId } -Remove @('CredentialFilePath')).Failure | Should -BeNullOrEmpty
        $path = (Get-RecordedPut)[0].BodyPath
        Test-Path -LiteralPath (Split-Path -Parent $path) | Should -BeFalse
        foreach ($name in 'TMP', 'TEMP', 'TMPDIR') { [string][System.Environment]::GetEnvironmentVariable($name) | Should -BeExactly ([string]$script:TempBeforeCall[$name]) }
    }
}

Describe 'the closure of the package: what a host needs' {

    It 'lists exactly the modules that the scripts import, transitively, the two scripts, the host script of the restore and the schemas that the two entry modules read' {
        $src = Join-Path $script:RepoRoot 'src' 'scripts'
        $need = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
        $queue = [System.Collections.Generic.Queue[string]]::new()
        foreach ($entry in 'Install-ForgeConnect.ps1', 'Get-ForgeHostDiscovery.ps1') {
            foreach ($line in @([System.IO.File]::ReadAllLines((Join-Path $src $entry)) | Where-Object { $_ -match 'Import-Module' })) { foreach ($m in [regex]::Matches($line, "'([A-Za-z0-9.]+\.psm1)'")) { $queue.Enqueue($m.Groups[1].Value) } }
        }
        while ($queue.Count -gt 0) {
            $name = $queue.Dequeue()
            if (-not $need.Add($name)) { continue }
            foreach ($line in @([System.IO.File]::ReadAllLines((Join-Path $script:LibDir $name)) | Where-Object { $_ -match '^\s*Import-Module \(Join-Path \$PSScriptRoot' })) { foreach ($m in [regex]::Matches($line, "'([A-Za-z0-9.]+\.psm1)'")) { $queue.Enqueue($m.Groups[1].Value) } }
        }
        $schema = foreach ($name in 'ConnectInstall.psm1', 'ConnectDiscovery.psm1') {
            foreach ($m in [regex]::Matches([System.IO.File]::ReadAllText((Join-Path $script:LibDir $name)), "'\.\.' 'schema' '([A-Za-z0-9.-]+\.json)'")) { $m.Groups[1].Value }
        }
        $expected = @($need | ForEach-Object { 'scripts/dr-pipeline/lib/' + $_ }) + @($schema | Sort-Object -Unique | ForEach-Object { 'scripts/dr-pipeline/schema/' + $_ }) + @('scripts/Install-ForgeConnect.ps1', 'scripts/Get-ForgeHostDiscovery.ps1', 'scripts/dr-pipeline/lib/MarsHostRestore.ps1')
        $built = Invoke-Capture { InModuleScope -ModuleName ConnectPackage { $script:PackageFile } }
        (@($built.Result | Sort-Object) -join ',') | Should -BeExactly ((@($expected | Sort-Object) -join ','))
    }

    It 'runs from a copy: the entry modules import from the package folder, the plan builder and the report check read their schemas there' {
        $mock = New-ConnectMock
        $script:Out = Join-Path $TestDrive ('pkg-' + [guid]::NewGuid().ToString('N'))
        Mock -ModuleName ConnectPackage Get-ConnectPackageSubscription -MockWith { '22222222-2222-2222-2222-222222222222' }
        Mock -ModuleName StageOrchestrator Resolve-TwinContext -MockWith { [pscustomobject]@{ VnetId = $null } }
        Add-VersionsRoute -Mock $mock
        Add-PutRoute -Mock $mock
        $script:Mock = $mock
        (Invoke-Build).Failure | Should -BeNullOrEmpty
        $lib = Join-Path $script:Out 'src' 'scripts' 'dr-pipeline' 'lib'
        $recommendation = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'chain' 'recommendation.json'
        $report = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'chain' 'report.json'
        $probe = Join-Path $TestDrive 'smoke.ps1'
        $lines = @(
            '$ErrorActionPreference = ''Stop'''
            "Import-Module '$(Join-Path $lib 'ConnectInstall.psm1')'"
            "Import-Module '$(Join-Path $lib 'ConnectDiscovery.psm1')'"
            "`$plan = New-ConnectInstallPlan -Recommendation (Get-Content -LiteralPath '$recommendation' -Raw | ConvertFrom-Json -AsHashtable) -Options @{ resourceGroup = 'rg-connect'; location = 'westus' } -PlanPath (Join-Path '$TestDrive' 'smoke-plan.json') -PlanId 'smoke-plan'"
            "`$check = Test-ConnectDiscoveryReport -Report (Get-Content -LiteralPath '$report' -Raw | ConvertFrom-Json)"
            'Write-Output (''plan:'' + (@($plan.steps).Count) + '' report:'' + $check.valid)'
        )
        [System.IO.File]::WriteAllText($probe, ($lines -join "`n"), [System.Text.UTF8Encoding]::new($false))
        $output = @(& (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $probe 2>&1 | ForEach-Object { [string]$_ })
        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
        ($output -join "`n") | Should -Match 'plan:3 report:True'
    }
}

Describe 'the manifest schema: every constraint refuses a made-up manifest that breaks it, and a manifest on the edge of the constraint is accepted (proof of the schema)' {

    BeforeAll {
        function New-EdgeManifest {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param()
            $files = @(
                [ordered]@{ path = 'scripts/Install-ForgeConnect.ps1'; sha256 = ('a' * 64); size = 100 }
            ) + @(
                1..16 | ForEach-Object { [ordered]@{ path = "file-$_.txt"; sha256 = ('b' * 64); size = $_ } }
            )
            [ordered]@{
                packageId     = 'pkg-20261110120000-0a1b'
                createdAt     = '2026-11-10T12:00:00Z'
                expiresAt     = '2026-11-12T12:00:00Z'
                files         = $files
                credentialRef = [ordered]@{ secretUri = ('https://kv-example.vault.azure.net/secrets/vault-credential/' + ('0123456789abcdef' * 2)); expiresAt = '2026-11-12T12:00:00Z' }
            }
        }

        function Test-ManifestSchema {
            param([Parameter(Mandatory)][System.Collections.IDictionary]$Manifest)
            [bool](Test-Json -Json (ConvertTo-Json -InputObject $Manifest -Depth 10) -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue)
        }
    }

    It 'accepts the manifest that every case below starts from' {
        (Test-ManifestSchema -Manifest (New-EdgeManifest)) | Should -BeTrue
    }

    It 'names itself by the address of its public file, is a draft 2020-12 schema and is closed at the top' {
        $schema = [System.IO.File]::ReadAllText($script:SchemaPath) | ConvertFrom-Json -AsHashtable
        $schema['$id'] | Should -BeExactly ('https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/scripts/dr-pipeline/schema/' + [System.IO.Path]::GetFileName($script:SchemaPath))
        $schema['$schema'] | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
        $schema['additionalProperties'] | Should -BeFalse
    }

    It 'refuses <Case>' -ForEach @(
        @{ Case = 'a manifest with no packageId'; Mutate = { param($m) $m.Remove('packageId') } }
        @{ Case = 'a manifest with no createdAt'; Mutate = { param($m) $m.Remove('createdAt') } }
        @{ Case = 'a manifest with no expiresAt'; Mutate = { param($m) $m.Remove('expiresAt') } }
        @{ Case = 'a manifest with no files'; Mutate = { param($m) $m.Remove('files') } }
        @{ Case = 'a manifest with no credentialRef'; Mutate = { param($m) $m.Remove('credentialRef') } }
        @{ Case = 'a file with no path'; Mutate = { param($m) $m.files[0].Remove('path') } }
        @{ Case = 'a file with no sha256'; Mutate = { param($m) $m.files[0].Remove('sha256') } }
        @{ Case = 'a file with no size'; Mutate = { param($m) $m.files[0].Remove('size') } }
        @{ Case = 'a credential reference with no secretUri'; Mutate = { param($m) $m.credentialRef.Remove('secretUri') } }
        @{ Case = 'a credential reference with no expiresAt'; Mutate = { param($m) $m.credentialRef.Remove('expiresAt') } }
        @{ Case = 'a member that the manifest does not know'; Mutate = { param($m) $m['schemaVersion'] = '1.0.0' } }
        @{ Case = 'a member that a file does not know'; Mutate = { param($m) $m.files[0]['mode'] = '755' } }
        @{ Case = 'a member of the credential reference that could hold the credential'; Mutate = { param($m) $m.credentialRef['value'] = 'x' } }
        @{ Case = 'a package id with three hex digits'; Mutate = { param($m) $m['packageId'] = 'pkg-20261110120000-0a1' } }
        @{ Case = 'a package id with five hex digits'; Mutate = { param($m) $m['packageId'] = 'pkg-20261110120000-0a1b2' } }
        @{ Case = 'a package id with thirteen digits'; Mutate = { param($m) $m['packageId'] = 'pkg-2026111012000-0a1b' } }
        @{ Case = 'a package id with capital hex digits'; Mutate = { param($m) $m['packageId'] = 'pkg-20261110120000-0A1B' } }
        @{ Case = 'a package id with a line feed at the end'; Mutate = { param($m) $m['packageId'] = "pkg-20261110120000-0a1b`n" } }
        @{ Case = 'a build time with an offset'; Mutate = { param($m) $m['createdAt'] = '2026-11-10T12:00:00+00:00' } }
        @{ Case = 'a build time with a fraction of a second'; Mutate = { param($m) $m['createdAt'] = '2026-11-10T12:00:00.5Z' } }
        @{ Case = 'a build time with a small z'; Mutate = { param($m) $m['createdAt'] = '2026-11-10T12:00:00z' } }
        @{ Case = 'an expiry with a line feed at the end'; Mutate = { param($m) $m['expiresAt'] = "2026-11-12T12:00:00Z`n" } }
        @{ Case = 'a credential expiry with an offset'; Mutate = { param($m) $m.credentialRef['expiresAt'] = '2026-11-12T12:00:00-08:00' } }
        @{ Case = 'a list of no file'; Mutate = { param($m) $m['files'] = @() } }
        @{ Case = 'a list of sixteen files'; Mutate = { param($m) $m['files'] = @($m.files | Select-Object -SkipLast 1) } }
        @{ Case = 'a list of eighteen files'; Mutate = { param($m) $m['files'] = @($m.files) + @([ordered]@{ path = 'file-extra.txt'; sha256 = ('b' * 64); size = 1 }) } }
        @{ Case = 'the same file twice'; Mutate = { param($m) $m['files'] = @($m.files[0], [ordered]@{ path = 'scripts/Install-ForgeConnect.ps1'; sha256 = ('a' * 64); size = 100 }) } }
        @{ Case = 'a path of two hundred and one characters'; Mutate = { param($m) $m.files[0]['path'] = ('a' * 201) } }
        @{ Case = 'a path that starts with a dot'; Mutate = { param($m) $m.files[0]['path'] = '.hidden/x.ps1' } }
        @{ Case = 'a path with a dot-dot segment'; Mutate = { param($m) $m.files[0]['path'] = 'scripts/../x.ps1' } }
        @{ Case = 'a path with a backslash'; Mutate = { param($m) $m.files[0]['path'] = 'scripts\x.ps1' } }
        @{ Case = 'an absolute path'; Mutate = { param($m) $m.files[0]['path'] = '/etc/x.ps1' } }
        @{ Case = 'a path that ends with a slash'; Mutate = { param($m) $m.files[0]['path'] = 'scripts/' } }
        @{ Case = 'a path with an empty segment'; Mutate = { param($m) $m.files[0]['path'] = 'scripts//x.ps1' } }
        @{ Case = 'a path with a line feed at the end'; Mutate = { param($m) $m.files[0]['path'] = "scripts/x.ps1`n" } }
        @{ Case = 'a digest of sixty-three hex digits'; Mutate = { param($m) $m.files[0]['sha256'] = ('a' * 63) } }
        @{ Case = 'a digest of sixty-five hex digits'; Mutate = { param($m) $m.files[0]['sha256'] = ('a' * 65) } }
        @{ Case = 'a digest in capital letters'; Mutate = { param($m) $m.files[0]['sha256'] = ('A' * 64) } }
        @{ Case = 'a size below zero'; Mutate = { param($m) $m.files[0]['size'] = -1 } }
        @{ Case = 'a size above the limit by one byte'; Mutate = { param($m) $m.files[0]['size'] = 10485761 } }
        @{ Case = 'a size that is not a whole number'; Mutate = { param($m) $m.files[0]['size'] = 1.5 } }
        @{ Case = 'a size that is a text'; Mutate = { param($m) $m.files[0]['size'] = '5' } }
        @{ Case = 'a secret id with thirty-one hex digits'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://kv-example.vault.azure.net/secrets/vault-credential/' + ('a' * 31)) } }
        @{ Case = 'a secret id with thirty-three hex digits'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://kv-example.vault.azure.net/secrets/vault-credential/' + ('a' * 33)) } }
        @{ Case = 'a secret id with no version'; Mutate = { param($m) $m.credentialRef['secretUri'] = 'https://kv-example.vault.azure.net/secrets/vault-credential' } }
        @{ Case = 'a secret name of one hundred and twenty-eight characters'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://kv-example.vault.azure.net/secrets/' + ('n' * 128) + '/' + ('a' * 32)) } }
        @{ Case = 'a secret name with an underscore'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://kv-example.vault.azure.net/secrets/vault_credential/' + ('a' * 32)) } }
        @{ Case = 'a vault in another cloud'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://kv-example.vault.azure.cn/secrets/vault-credential/' + ('a' * 32)) } }
        @{ Case = 'a vault name of two characters'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://kv.vault.azure.net/secrets/vault-credential/' + ('a' * 32)) } }
        @{ Case = 'a vault name of twenty-five characters'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://k' + ('v' * 24) + '.vault.azure.net/secrets/vault-credential/' + ('a' * 32)) } }
        @{ Case = 'a vault name that ends with a dash'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://kv-example-.vault.azure.net/secrets/vault-credential/' + ('a' * 32)) } }
        @{ Case = 'a vault name that starts with a digit'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://1kv-example.vault.azure.net/secrets/vault-credential/' + ('a' * 32)) } }
        @{ Case = 'a secret id with a line feed at the end'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://kv-example.vault.azure.net/secrets/vault-credential/' + ('a' * 32) + "`n") } }
    ) {
        $manifest = New-EdgeManifest
        & $Mutate $manifest
        (Test-ManifestSchema -Manifest $manifest) | Should -BeFalse
    }

    It 'accepts <Case>' -ForEach @(
        @{ Case = 'a list of exactly seventeen files'; Mutate = { param($m) $m.files = @($m.files) } }
        @{ Case = 'a path of two hundred characters'; Mutate = { param($m) $m.files[0]['path'] = ('a' * 200) } }
        @{ Case = 'a nested path with dots, dashes and underscores inside its names'; Mutate = { param($m) $m.files[0]['path'] = 'scripts/dr-pipeline/lib/Connect.Common-1_x.psm1' } }
        @{ Case = 'a size of zero'; Mutate = { param($m) $m.files[0]['size'] = 0 } }
        @{ Case = 'a size at the limit of ten mebibytes'; Mutate = { param($m) $m.files[0]['size'] = 10485760 } }
        @{ Case = 'a secret name of one hundred and twenty-seven characters'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://kv-example.vault.azure.net/secrets/' + ('n' * 127) + '/' + ('a' * 32)) } }
        @{ Case = 'a vault name of three characters'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://kv1.vault.azure.net/secrets/vault-credential/' + ('a' * 32)) } }
        @{ Case = 'a vault name of twenty-four characters'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://k' + ('v' * 23) + '.vault.azure.net/secrets/vault-credential/' + ('a' * 32)) } }
        @{ Case = 'a secret version in capital hex digits'; Mutate = { param($m) $m.credentialRef['secretUri'] = ('https://kv-example.vault.azure.net/secrets/vault-credential/' + ('A' * 32)) } }
    ) {
        $manifest = New-EdgeManifest
        & $Mutate $manifest
        (Test-ManifestSchema -Manifest $manifest) | Should -BeTrue
    }
}

Describe 'ConnectPackage.psm1: the small readers and seams that no other Describe reads (found by the coverage run of the final matrix)' {

    It 'reads one member of a dictionary or of an object by name, and gives nothing for no object or an absent member: <Case>' -ForEach @(
        @{ Case = 'no object'; Kind = 'null'; Member = 'a'; Want = 'none' }
        @{ Case = 'a dictionary that has the key'; Kind = 'dictionary'; Member = 'a'; Want = 'one' }
        @{ Case = 'a dictionary that lacks the key'; Kind = 'dictionary'; Member = 'b'; Want = 'none' }
        @{ Case = 'an object that has the property'; Kind = 'object'; Member = 'a'; Want = 'one' }
        @{ Case = 'an object that lacks the property'; Kind = 'object'; Member = 'b'; Want = 'none' }
    ) {
        $subject = switch ($Kind) { 'dictionary' { @{ a = 'one' } } 'object' { [pscustomobject]@{ a = 'one' } } default { $null } }
        $answer = & (Get-Module -Name ConnectPackage) { param($s, $n) Get-ConnectPackageMember -InputObject $s -Name $n } $subject $Member
        if ($Want -ceq 'none') { $null -eq $answer | Should -BeTrue -Because 'nothing is $null, not an empty value' } else { $answer | Should -BeExactly $Want }
    }

    It 'gives the items of a list member one at a time: none for no value, one for a text and one for a dictionary, and each item of an array' {
        $module = Get-Module -Name ConnectPackage
        @(& $module { Get-ConnectPackageList -Value $null }) | Should -HaveCount 0
        $single = @(& $module { Get-ConnectPackageList -Value 'x' })
        $single | Should -HaveCount 1
        $single[0] | Should -BeExactly 'x'
        $dictionary = @(& $module { Get-ConnectPackageList -Value @{ a = 1 } })
        $dictionary | Should -HaveCount 1
        $dictionary[0] | Should -BeOfType [System.Collections.IDictionary]
        (@(& $module { Get-ConnectPackageList -Value @('a', 'b') }) -join ',') | Should -BeExactly 'a,b'
    }

    It 'names a failed call by its status and its service code, and an error that is not a REST failure as error: <Case>' -ForEach @(
        @{ Case = 'a 404'; Id = 'ScanAzRestFailed'; Status = 404; Code = ''; Want = 'not-found' }
        @{ Case = 'the code SecretNotFound with another status'; Id = 'ScanAzRestFailed'; Status = 400; Code = 'SecretNotFound'; Want = 'not-found' }
        @{ Case = 'a 401'; Id = 'ScanAzRestFailed'; Status = 401; Code = ''; Want = 'no-access' }
        @{ Case = 'a 403'; Id = 'ScanAzRestFailed'; Status = 403; Code = 'Forbidden'; Want = 'no-access' }
        @{ Case = 'a 500'; Id = 'ScanAzRestFailed'; Status = 500; Code = 'InternalServerError'; Want = 'error' }
        @{ Case = 'a 404 that another kind of error carries'; Id = 'SomethingElse'; Status = 404; Code = 'SecretNotFound'; Want = 'error' }
        @{ Case = 'a code that only looks like SecretNotFound'; Id = 'ScanAzRestFailed'; Status = 400; Code = 'secretnotfound'; Want = 'error' }
    ) {
        $exception = [System.Exception]::new('failed')
        $exception | Add-Member -NotePropertyName StatusCode -NotePropertyValue $Status
        $exception | Add-Member -NotePropertyName ServiceErrorCode -NotePropertyValue $Code
        $record = [System.Management.Automation.ErrorRecord]::new($exception, $Id, [System.Management.Automation.ErrorCategory]::NotSpecified, $null)
        (& (Get-Module -Name ConnectPackage) { param($r) Get-ConnectPackageFailure -ErrorRecord $r } $record) | Should -BeExactly $Want
    }

    It 'follows a next link only when it is an https address with well formed parameters, and keeps the parameters that it should: <Case>' -ForEach @(
        @{ Case = 'text that is not an address'; Link = 'not an address'; Want = 'none' }
        @{ Case = 'an empty link'; Link = ''; Want = 'none' }
        @{ Case = 'an http address'; Link = 'http://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&$skiptoken=a'; Want = 'none' }
        @{ Case = 'a file address'; Link = 'file:///tmp/versions?api-version=2025-07-01&$skiptoken=a'; Want = 'none' }
        @{ Case = 'an address with no parameter'; Link = 'https://kv-example.vault.azure.net/secrets/vault-credential/versions'; Want = 'none' }
        @{ Case = 'an address with the api-version only'; Link = 'https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01'; Want = 'none' }
        @{ Case = 'a parameter with no equals sign'; Link = 'https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&skiptoken'; Want = 'none' }
        @{ Case = 'a parameter that starts with the equals sign'; Link = 'https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&=a'; Want = 'none' }
        @{ Case = 'a name with a space'; Link = 'https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&bad%20name=a'; Want = 'none' }
        @{ Case = 'a name of 65 characters'; Link = ('https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&' + ('n' * 65) + '=a'); Want = 'none' }
        @{ Case = 'a value of 2001 characters'; Link = ('https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&$skiptoken=' + ('v' * 2001)); Want = 'none' }
        @{ Case = 'a skip token'; Link = 'https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&$skiptoken=abc'; Want = '$skiptoken=abc' }
        @{ Case = 'a value in percent encoding'; Link = 'https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&$skiptoken=a%2Fb%3D'; Want = '$skiptoken=a/b=' }
        @{ Case = 'a name of 64 characters and a value of 2000'; Link = ('https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&' + ('n' * 64) + '=' + ('v' * 2000)); Want = (('n' * 64) + '=' + ('v' * 2000)) }
        @{ Case = 'the api-version in capital letters, which is dropped'; Link = 'https://kv-example.vault.azure.net/secrets/vault-credential/versions?API-VERSION=1&x=1'; Want = 'x=1' }
        @{ Case = 'two parameters, given in the order of their names'; Link = 'https://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&b=2&a=1'; Want = 'a=1;b=2' }
    ) {
        $answer = & (Get-Module -Name ConnectPackage) { param($l) Get-ConnectPackageNextQuery -Link $l } $Link
        if ($Want -ceq 'none') { $null -eq $answer | Should -BeTrue -Because 'a link that cannot be followed gives $null, not an empty set of parameters (which would be followed)' }
        else { (@($answer.Keys | Sort-Object | ForEach-Object { '{0}={1}' -f $_, $answer[$_] }) -join ';') | Should -BeExactly $Want }
    }

    It 'answers whether a command is present on this machine' {
        $module = Get-Module -Name ConnectPackage
        (& $module { Test-ConnectCommandPresent -Name 'Get-Command' }) | Should -BeTrue
        (& $module { Test-ConnectCommandPresent -Name 'No-Such-Command-Forge-Connect' }) | Should -BeFalse
    }

    It 'answers the newest installed version of a module, and nothing for a module that is not installed' {
        $module = Get-Module -Name ConnectPackage
        (& $module { Get-ConnectModuleVersion -Name 'Microsoft.PowerShell.Utility' }) | Should -BeOfType [version]
        $null -eq (& $module { Get-ConnectModuleVersion -Name 'No.Such.Module.Forge.Connect' }) | Should -BeTrue
    }

    It 'answers an empty text for the subscription of the Azure CLI when there is no az command on this machine' {
        Mock -ModuleName ConnectPackage Get-Command -MockWith { $null }
        (& (Get-Module -Name ConnectPackage) { Get-ConnectPackageSubscription }) | Should -BeExactly ''
    }

    It 'asks the certificate for its PKCS#12 form with the private key, once, and answers those bytes as one base64 text' {
        $asked = [System.Collections.Generic.List[object]]::new()
        $certificate = [pscustomobject]@{ Asked = $asked }
        $certificate | Add-Member -MemberType ScriptMethod -Name Export -Value {
            param($ContentType)
            $this.Asked.Add($ContentType)
            if ($ContentType -eq [System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx) { , [byte[]]@(0x30, 0x03, 0x02, 0x01, 0x03) } else { , [byte[]]@(0x30, 0x01, 0x00) }
        }
        $exported = & (Get-Module -Name ConnectPackage) { param($c) Export-ConnectCertificatePfx -Certificate $c } $certificate
        $exported | Should -BeOfType [string]
        $exported | Should -BeExactly 'MAMCAQM='
        $asked.Count | Should -Be 1
        $asked[0] | Should -Be ([System.Security.Cryptography.X509Certificates.X509ContentType]::Pfx)
    }

    It 'exports a real certificate with its private key as a base64 PFX held in memory: a PKCS#12 structure of version 3, not the bare certificate' -Skip:(-not $script:CanCreateCertificate) {
        $key = [System.Security.Cryptography.RSA]::Create(2048)
        $certificate = $null
        try {
            $request = [System.Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=forge-connect-test', $key, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $certificate = $request.CreateSelfSigned([System.DateTimeOffset]::UtcNow.AddHours(-1), [System.DateTimeOffset]::UtcNow.AddHours(1))
            $exported = & (Get-Module -Name ConnectPackage) { param($c) Export-ConnectCertificatePfx -Certificate $c } $certificate
        }
        finally {
            if ($null -ne $certificate) { $certificate.Dispose() }
            $key.Dispose()
        }
        $exported | Should -Match '\A[A-Za-z0-9+/]+={0,2}\z'
        $bytes = [System.Convert]::FromBase64String($exported)
        $bytes[0] | Should -Be 0x30
        $lengthBytes = if (($bytes[1] -band 0x80) -ne 0) { $bytes[1] -band 0x7F } else { 0 }
        $offset = 2 + $lengthBytes
        ($bytes[$offset..($offset + 2)] -join ',') | Should -BeExactly '2,1,3'
        $bytes.Length | Should -BeGreaterThan 1000 -Because 'the private key is in it'
    }

    It 'refuses a thumbprint that is not 40 hex digits before it opens a certificate store: <Case>' -ForEach @(
        @{ Case = 'letters that are not hex digits'; Value = ('Z' * 40) }
        @{ Case = '39 hex digits'; Value = ('A' * 39) }
        @{ Case = '41 hex digits'; Value = ('A' * 41) }
        @{ Case = '40 hex digits and a space'; Value = (('A' * 39) + ' ') }
        @{ Case = '40 hex digits and a line feed'; Value = (('A' * 40) + "`n") }
        @{ Case = 'a name instead of a thumbprint'; Value = 'forge-connect-vault-credential' }
    ) {
        $failure = Get-Failure { & (Get-Module -Name ConnectPackage) { param($t) Clear-ConnectEphemeralCertificate -Thumbprint $t } $Value }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $failure.Exception.Message | Should -Match '40 hex digits'
    }
}

Describe 'Remove-ConnectBuildLeftover: what a build deletes, in what order, and what it reports when a deletion fails' {

    BeforeAll {
        # One call of the private function with the lists that a build keeps; the answer is the words of what it could not delete.
        function Invoke-Leftover {
            param([string]$GeneratedFile = '', [string]$Directory = '', [bool]$Completed = $true, [string[]]$CreatedFile = @(), [string[]]$CreatedDirectory = @())
            $files = [System.Collections.Generic.List[string]]::new()
            foreach ($path in $CreatedFile) { $files.Add($path) }
            $directories = [System.Collections.Generic.List[string]]::new()
            foreach ($path in $CreatedDirectory) { $directories.Add($path) }
            @(& (Get-Module -Name ConnectPackage) { param($g, $d, $c, $f, $r) Remove-ConnectBuildLeftover -GeneratedFile $g -Directory $d -Completed $c -CreatedFile $f -CreatedDirectory $r } $GeneratedFile $Directory $Completed $files $directories)
        }

        # A private folder with a credential file, a stray file and a hidden one, and a package folder with a nested folder, a file in each.
        function Get-LeftoverWorld {
            $root = Join-Path $TestDrive ('leftover-' + [guid]::NewGuid().ToString('N'))
            $world = @{ Root = $root; Private = (Join-Path $root 'private'); Package = (Join-Path $root 'pkg'); Nested = (Join-Path $root 'pkg' 'src') }
            foreach ($folder in @($world.Private, $world.Package, $world.Nested)) { $null = New-Item -ItemType Directory -Path $folder -Force }
            $world['Generated'] = Join-Path $world.Private 'vault.credentials'
            $world['Stray'] = Join-Path $world.Private 'body.tmp'
            $world['Hidden'] = Join-Path $world.Private '.hidden'
            $world['PackageFile'] = Join-Path $world.Package 'install-plan.json'
            $world['NestedFile'] = Join-Path $world.Nested 'file.txt'
            foreach ($key in 'Generated', 'Stray', 'Hidden', 'PackageFile', 'NestedFile') { [System.IO.File]::WriteAllText($world[$key], 'x') }
            if ($IsWindows) { [System.IO.File]::SetAttributes($world.Hidden, [System.IO.FileAttributes]::Hidden) }
            $world
        }
    }

    It 'deletes the credential file, every file of the private folder (a hidden one too) and the folder, and keeps the package of a build that completed' {
        $world = Get-LeftoverWorld
        $left = Invoke-Leftover -GeneratedFile $world.Generated -Directory $world.Private -Completed $true -CreatedFile @($world.PackageFile, $world.NestedFile) -CreatedDirectory @($world.Package, $world.Nested)
        @($left) | Should -HaveCount 0
        Test-Path -LiteralPath $world.Private | Should -BeFalse
        Test-Path -LiteralPath $world.PackageFile | Should -BeTrue
        Test-Path -LiteralPath $world.NestedFile | Should -BeTrue
    }

    It 'takes the package of a build that did not complete apart, its files first and its deepest folder first, and reports nothing' {
        $world = Get-LeftoverWorld
        $left = Invoke-Leftover -Directory $world.Private -Completed $false -CreatedFile @($world.PackageFile, $world.NestedFile) -CreatedDirectory @($world.Package, $world.Nested)
        @($left) | Should -HaveCount 0
        Test-Path -LiteralPath $world.Private | Should -BeFalse
        Test-Path -LiteralPath $world.Package | Should -BeFalse
    }

    It 'reports a private folder that holds a folder, deletes the files around it and never goes into it' {
        $world = Get-LeftoverWorld
        $inner = Join-Path $world.Private 'sub'
        $null = New-Item -ItemType Directory -Path $inner
        [System.IO.File]::WriteAllText((Join-Path $inner 'inner.txt'), 'x')
        $left = Invoke-Leftover -GeneratedFile $world.Generated -Directory $world.Private
        (@($left) -join ',') | Should -BeExactly 'private folder'
        Test-Path -LiteralPath $world.Generated | Should -BeFalse
        Test-Path -LiteralPath $world.Stray | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $inner 'inner.txt') | Should -BeTrue
    }

    It 'reports a package folder that holds a file that the build did not write, and leaves that file' {
        $world = Get-LeftoverWorld
        $extra = Join-Path $world.Package 'not-mine.txt'
        [System.IO.File]::WriteAllText($extra, 'x')
        $left = Invoke-Leftover -Completed $false -CreatedFile @($world.PackageFile, $world.NestedFile) -CreatedDirectory @($world.Package, $world.Nested)
        (@($left) -join ',') | Should -BeExactly 'package folder'
        Test-Path -LiteralPath $extra | Should -BeTrue
        Test-Path -LiteralPath $world.Nested | Should -BeFalse
        Test-Path -LiteralPath $world.PackageFile | Should -BeFalse
    }

    It 'does nothing for no path, and for paths that are not there' {
        $world = Get-LeftoverWorld
        @(Invoke-Leftover) | Should -HaveCount 0
        $left = Invoke-Leftover -GeneratedFile (Join-Path $world.Root 'absent.txt') -Directory (Join-Path $world.Root 'absent-folder') -Completed $false -CreatedFile @((Join-Path $world.Root 'absent-file.txt')) -CreatedDirectory @((Join-Path $world.Root 'absent-dir'))
        @($left) | Should -HaveCount 0
        Test-Path -LiteralPath $world.Private | Should -BeTrue
    }

    It 'reports a <Case> that it could not delete, by its word, and goes on to the rest' -Skip:(-not $IsWindows) -ForEach @(
        @{ Case = 'credential file'; Word = 'credential file'; Held = 'Generated' }
        @{ Case = 'file of the private folder'; Word = 'private folder file'; Held = 'Stray' }
        @{ Case = 'file of a package that did not complete'; Word = 'package file'; Held = 'PackageFile' }
    ) {
        $world = Get-LeftoverWorld
        $handle = [System.IO.File]::Open($world[$Held], [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
        try { $left = Invoke-Leftover -GeneratedFile $world.Generated -Directory $world.Private -Completed $false -CreatedFile @($world.PackageFile, $world.NestedFile) -CreatedDirectory @($world.Package, $world.Nested) }
        finally { $handle.Dispose() }
        @($left) | Should -Contain $Word
        Test-Path -LiteralPath $world[$Held] | Should -BeTrue
        Test-Path -LiteralPath $world.NestedFile | Should -BeFalse -Because 'the other files are deleted although one could not be'
    }
}

Describe 'New-ForgeConnectPackage: the refusals and the compensations that no other Describe reaches (found by the coverage run of the final matrix)' {

    BeforeEach {
        $script:SavedExit = Get-ExitCodeState
        $script:Mock = New-ConnectMock
        $script:Out = Join-Path $TestDrive ('pkg-' + [guid]::NewGuid().ToString('N'))
        Mock -ModuleName ConnectPackage Get-ConnectPackageSubscription -MockWith { '22222222-2222-2222-2222-222222222222' }
        Mock -ModuleName StageOrchestrator Resolve-TwinContext -MockWith { [pscustomobject]@{ VnetId = $null } }
        Add-VersionsRoute -Mock $script:Mock
        Add-PutRoute -Mock $script:Mock
        $script:TempBeforeCall = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
    }

    AfterEach {
        Restore-ExitCodeState -State $script:SavedExit
    }

    It 'refuses a plan of one byte more than its limit of 256 KB, and takes a plan of exactly the limit' {
        $module = Get-Module -Name ConnectPackage
        $saved = & $module { $script:MaxPlanBytes }
        $saved | Should -Be 262144
        $plan = [System.IO.File]::ReadAllBytes($script:PlanFixture)
        $over = Join-Path $TestDrive 'plan-over.json'
        [System.IO.File]::WriteAllBytes($over, [byte[]]($plan + [byte]32))
        try {
            & $module { param($limit) $script:MaxPlanBytes = $limit } $plan.Length
            $refused = Invoke-Build -Argument @{ PlanPath = $over }
            $refusedOut = $script:Out
            $script:Out = Join-Path $TestDrive ('pkg-' + [guid]::NewGuid().ToString('N'))
            $taken = Invoke-Build
        }
        finally { & $module { param($limit) $script:MaxPlanBytes = $limit } $saved }
        $refused.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $refused.Failure.Exception.Message | Should -Match '256 KB'
        Test-Path -LiteralPath $refusedOut | Should -BeFalse
        @(Get-RecordedPut) | Should -HaveCount 1 -Because 'only the build of the plan that is within the limit reached Key Vault'
        $taken.Failure | Should -BeNullOrEmpty -Because ([string]$taken.Failure)
    }

    It 'refuses a plan that is not UTF-8 text, and says so, before it reads the text as JSON' {
        $file = Join-Path $TestDrive 'plan-not-utf8.json'
        [System.IO.File]::WriteAllBytes($file, [byte[]](0x7B, 0x22, 0xC3, 0x28, 0x22, 0x3A, 0x31, 0x7D))
        $run = Invoke-Build -Argument @{ PlanPath = $file }
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $run.Failure.Exception.Message | Should -Match 'not UTF-8'
        @($script:Mock.Calls).Count | Should -Be 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'refuses a build whose Azure CLI sign-in gives <Case>, before any request, and leaves no package and no private folder' -ForEach @(
        @{ Case = 'no subscription'; Answer = '' }
        @{ Case = 'text that is not a subscription id'; Answer = 'not-a-guid' }
        @{ Case = 'the empty subscription id'; Answer = '00000000-0000-0000-0000-000000000000' }
        @{ Case = 'an id with a line feed at its end'; Answer = "11111111-1111-1111-1111-111111111111`n" }
        @{ Case = 'an answer that is not text'; Answer = 'none' }
        @{ Case = 'a guid object and not text'; Answer = 'object' }
    ) {
        $script:SubscriptionAnswer = $Answer
        Mock -ModuleName ConnectPackage Get-ConnectPackageSubscription -MockWith { switch -CaseSensitive ($script:SubscriptionAnswer) { 'none' { $null } 'object' { [guid]'22222222-2222-2222-2222-222222222222' } default { $script:SubscriptionAnswer } } }
        $before = @(Get-ForgeTempFolder)
        $run = Invoke-Build
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $run.Failure.Exception.Message | Should -Match 'az login'
        @($script:Mock.Calls).Count | Should -Be 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
        @(Get-ForgeTempFolder | Where-Object { $_ -cnotin $before }) | Should -HaveCount 0
    }

    It 'refuses a build when the list of versions has a next link that cannot be followed, because a live credential cannot be ruled out, and writes nothing to Key Vault' {
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock -Version @((New-VersionEntry -Hex ('c' * 32) -Enabled $false)) -NextLink 'http://kv-example.vault.azure.net/secrets/vault-credential/versions?api-version=2025-07-01&$skiptoken=more'
        Add-PutRoute -Mock $script:Mock
        $run = Invoke-Build
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        @(Get-ConnectMockCall -Mock $script:Mock -Method GET).Count | Should -Be 1
        @(Get-RecordedPut) | Should -HaveCount 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'takes an enabled version with <Case> as a live credential, because it has no end, and writes nothing' -ForEach @(
        @{ Case = 'no exp'; Shape = 'absent' }
        @{ Case = 'an exp that is a text'; Shape = 'text' }
        @{ Case = 'an exp that is a fraction'; Shape = 'fraction' }
    ) {
        $attributes = @{ enabled = $true }
        if ($Shape -ceq 'text') { $attributes['exp'] = 'soon' }
        if ($Shape -ceq 'fraction') { $attributes['exp'] = 1.5 }
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock -Version @(@{ id = (Get-SecretUri -Hex ('c' * 32)); attributes = $attributes })
        Add-PutRoute -Mock $script:Mock
        $run = Invoke-Build
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $run.Failure.Exception.Message | Should -Match 'Revoke-ForgeConnectToken'
        @(Get-RecordedPut) | Should -HaveCount 0
        Test-Path -LiteralPath $script:Out | Should -BeFalse
    }

    It 'takes a disabled version that has no exp as no credential at all' {
        $script:Mock.Routes.Clear()
        Add-VersionsRoute -Mock $script:Mock -Version @(@{ id = (Get-SecretUri -Hex ('c' * 32)); attributes = @{ enabled = $false } })
        Add-PutRoute -Mock $script:Mock
        (Invoke-Build).Failure | Should -BeNullOrEmpty
        @(Get-RecordedPut) | Should -HaveCount 1
    }

    It 'takes the package apart and writes nothing to Key Vault when a file of the closed list is missing from the source tree' {
        $module = Get-Module -Name ConnectPackage
        $savedRoot = & $module { $script:SourceRoot }
        $empty = Join-Path $TestDrive ('empty-source-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $empty
        $before = @(Get-ForgeTempFolder)
        try {
            & $module { param($root) $script:SourceRoot = $root } $empty
            $run = Invoke-Build
        }
        finally { & $module { param($root) $script:SourceRoot = $root } $savedRoot }
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $run.Failure.Exception.Message | Should -Match 'missing from the source tree'
        Test-Path -LiteralPath $script:Out | Should -BeFalse -Because 'the plan that was written first goes with the folder'
        @(Get-RecordedPut) | Should -HaveCount 0
        @(Get-ForgeTempFolder | Where-Object { $_ -cnotin $before }) | Should -HaveCount 0
    }

    It 'takes the package apart and disables the secret version when the manifest that it wrote does not validate against its schema' {
        Add-PatchRoute -Mock $script:Mock
        $module = Get-Module -Name ConnectPackage
        $savedSchema = & $module { $script:ManifestSchemaPath }
        $refusing = Join-Path $TestDrive 'refuses-every-manifest.schema.json'
        [System.IO.File]::WriteAllText($refusing, '{ "type": "string" }', [System.Text.UTF8Encoding]::new($false))
        try {
            & $module { param($file) $script:ManifestSchemaPath = $file } $refusing
            $run = Invoke-Build
        }
        finally { & $module { param($file) $script:ManifestSchemaPath = $file } $savedSchema }
        $run.Failure.FullyQualifiedErrorId | Should -BeExactly 'ConnectConfigError'
        $run.Failure.Exception.Message | Should -Match 'does not validate against its schema'
        Test-Path -LiteralPath $script:Out | Should -BeFalse
        @(Get-RecordedPut) | Should -HaveCount 1
        $patch = @(Get-ConnectMockCall -Mock $script:Mock -Method PATCH)
        $patch | Should -HaveCount 1
        $patch[0].Url | Should -Match ('/secrets/vault-credential/' + ('b' * 32) + '\?api-version=')
        ($patch[0].Body | ConvertFrom-Json).attributes.enabled | Should -BeFalse
        foreach ($name in 'TMP', 'TEMP', 'TMPDIR') { [string][System.Environment]::GetEnvironmentVariable($name) | Should -BeExactly ([string]$script:TempBeforeCall[$name]) }
    }

    It 'warns once, with the words sorted and each once, when a deletion could not be made, and the build still ends as it did' {
        $script:RealLeftover = & (Get-Module -Name ConnectPackage) { Get-Command -Name Remove-ConnectBuildLeftover }
        Mock -ModuleName ConnectPackage Remove-ConnectBuildLeftover -MockWith {
            $null = & $script:RealLeftover -GeneratedFile $GeneratedFile -Directory $Directory -Completed $Completed -CreatedFile $CreatedFile -CreatedDirectory $CreatedDirectory
            [string[]]@('private folder', 'credential file', 'private folder')
        }
        $run = Invoke-Build
        $run.Failure | Should -BeNullOrEmpty -Because ([string]$run.Failure)
        @($run.Text | Where-Object { $_ -ceq 'The call left behind: credential file, private folder.' }) | Should -HaveCount 1
    }
}
