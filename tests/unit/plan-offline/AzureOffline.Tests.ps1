#Requires -Version 7.4
#Requires -Modules Pester

# AzureOffline.psm1 and the door of the modules while a process is offline: which subscription is a placeholder, what Enter-AzureOffline puts in the environment and what
# Exit-AzureOffline gives back, and what Invoke-ScanAzRest of ScanEngine.Common does when the switch is on. Nothing here reaches Azure: az is a function of this process that
# records the calls it gets, or the refusing az of the guard, which prints one line and exits 1.

BeforeAll {
    $script:LibRoot = Join-Path (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..' '..' '..')).Path 'src' 'scripts' 'dr-pipeline' 'lib'
    # No -Force: the modules are loaded once for every test file of the run.
    Import-Module (Join-Path $script:LibRoot 'AzureOffline.psm1')
    Import-Module (Join-Path $script:LibRoot 'ScanEngine.Common.psm1')

    function Get-EnvironmentSnapshot {
        [pscustomobject]@{
            Path    = [System.Environment]::GetEnvironmentVariable('PATH')
            Config  = [System.Environment]::GetEnvironmentVariable('AZURE_CONFIG_DIR')
            Offline = [System.Environment]::GetEnvironmentVariable('FORGE_AZURE_OFFLINE')
            Temp    = @('TMP', 'TEMP', 'TMPDIR' | ForEach-Object { , @($_, [System.Environment]::GetEnvironmentVariable($_)) })
        }
    }

    function Set-OrRemoveEnvironmentValue {
        # A $null removes the variable: PowerShell hands $null to a string parameter of a .NET method as '', which would leave a defined, empty variable behind.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It sets a variable of this process and nothing else.')]
        param([Parameter(Mandatory)][string]$Name, [AllowNull()][object]$Value)
        if ($null -eq $Value) { [System.Environment]::SetEnvironmentVariable($Name, [NullString]::Value) }
        else { [System.Environment]::SetEnvironmentVariable($Name, [string]$Value) }
    }

    function Restore-EnvironmentSnapshot {
        param([Parameter(Mandatory)][pscustomobject]$Snapshot)
        Set-OrRemoveEnvironmentValue -Name 'PATH' -Value $Snapshot.Path
        Set-OrRemoveEnvironmentValue -Name 'AZURE_CONFIG_DIR' -Value $Snapshot.Config
        Set-OrRemoveEnvironmentValue -Name 'FORGE_AZURE_OFFLINE' -Value $Snapshot.Offline
        foreach ($pair in $Snapshot.Temp) { Set-OrRemoveEnvironmentValue -Name $pair[0] -Value $pair[1] }
    }

    function Get-AzShimName { if ($IsWindows) { 'az.cmd' } else { 'az' } }
}

Describe 'Test-PlaceholderSubscription: a plan is offline unless its subscription is a real GUID' {
    It 'says a placeholder for <Label>' -ForEach @(
        @{ Label = 'nothing'; Value = $null }
        @{ Label = 'an empty string'; Value = '' }
        @{ Label = 'blanks'; Value = '   ' }
        @{ Label = 'the all-zero GUID'; Value = '00000000-0000-0000-0000-000000000000' }
        @{ Label = 'the all-zero GUID with blanks around it'; Value = ' 00000000-0000-0000-0000-000000000000 ' }
        @{ Label = 'the all-zero GUID in braces'; Value = '{00000000-0000-0000-0000-000000000000}' }
        @{ Label = 'the all-zero GUID in parentheses'; Value = '(00000000-0000-0000-0000-000000000000)' }
        @{ Label = 'the all-zero GUID without dashes'; Value = '00000000000000000000000000000000' }
        @{ Label = 'a name that is not a GUID'; Value = 'sub-1' }
        @{ Label = 'a number'; Value = '12345' }
        @{ Label = 'a GUID with a letter that is not a hex digit'; Value = '1111111g-1111-1111-1111-111111111111' }
        @{ Label = 'a GUID that is one digit short'; Value = '11111111-1111-1111-1111-11111111111' }
    ) {
        Test-PlaceholderSubscription -SubscriptionId $Value | Should -BeTrue
    }

    It 'says a real subscription for <Label>, so that the plan keeps the way to ask for a read' -ForEach @(
        @{ Label = 'a GUID that is not all zero'; Value = '00000000-0000-0000-0000-000000000003' }
        @{ Label = 'a GUID in lower case'; Value = 'abcdef01-2345-6789-abcd-ef0123456789' }
        @{ Label = 'the same GUID in upper case'; Value = 'ABCDEF01-2345-6789-ABCD-EF0123456789' }
        @{ Label = 'a GUID with blanks around it'; Value = ' abcdef01-2345-6789-abcd-ef0123456789 ' }
        @{ Label = 'a GUID in braces'; Value = '{abcdef01-2345-6789-abcd-ef0123456789}' }
        @{ Label = 'a GUID without dashes'; Value = 'abcdef0123456789abcdef0123456789' }
        @{ Label = 'a GUID that differs from the zero one in the last digit'; Value = '00000000-0000-0000-0000-000000000001' }
    ) {
        Test-PlaceholderSubscription -SubscriptionId $Value | Should -BeFalse
    }
}

Describe 'Enter-AzureOffline and Exit-AzureOffline' {
    BeforeEach { $script:Before = Get-EnvironmentSnapshot }
    # A test that fails half way must not leave the next one offline.
    AfterEach { Restore-EnvironmentSnapshot -Snapshot $script:Before }

    It 'puts a refusing az first on the PATH, a new empty folder in AZURE_CONFIG_DIR and the switch in the environment, and gives all of it back' {
        $state = Enter-AzureOffline
        try {
            $env:FORGE_AZURE_OFFLINE | Should -BeExactly '1'
            $shimFolder = @($env:PATH -split [System.IO.Path]::PathSeparator)[0]
            Test-Path -LiteralPath (Join-Path $shimFolder (Get-AzShimName)) -PathType Leaf | Should -BeTrue
            @(Get-Command -Name az -CommandType Application -All)[0].Source | Should -BeExactly (Join-Path $shimFolder (Get-AzShimName))
            Test-Path -LiteralPath $env:AZURE_CONFIG_DIR -PathType Container | Should -BeTrue
            @(Get-ChildItem -LiteralPath $env:AZURE_CONFIG_DIR -Force) | Should -HaveCount 0
            (Split-Path -Parent $env:AZURE_CONFIG_DIR) | Should -BeExactly (Split-Path -Parent $shimFolder)
            $global:LASTEXITCODE = 0
            $said = (@(& az account get-access-token 2>&1) | ForEach-Object { "$_" }) -join ' '
            $LASTEXITCODE | Should -Be 1
            $said | Should -Match 'az is refused'
        }
        finally { Exit-AzureOffline -State $state }

        $after = Get-EnvironmentSnapshot
        $after.Path | Should -BeExactly $script:Before.Path
        ([string]$after.Config) | Should -BeExactly ([string]$script:Before.Config)
        ([string]$after.Offline) | Should -BeExactly ([string]$script:Before.Offline)
        Test-Path -LiteralPath $state.Root | Should -BeFalse
    }

    It 'gives back a value of AZURE_CONFIG_DIR that was set, and leaves one that was not set unset' {
        $env:AZURE_CONFIG_DIR = Join-Path $TestDrive 'a-login-of-the-user'
        $state = Enter-AzureOffline
        try { $env:AZURE_CONFIG_DIR | Should -Not -BeExactly (Join-Path $TestDrive 'a-login-of-the-user') }
        finally { Exit-AzureOffline -State $state }
        $env:AZURE_CONFIG_DIR | Should -BeExactly (Join-Path $TestDrive 'a-login-of-the-user')

        Remove-Item -LiteralPath 'Env:\AZURE_CONFIG_DIR'
        $state = Enter-AzureOffline
        try { Test-Path -LiteralPath 'Env:\AZURE_CONFIG_DIR' | Should -BeTrue }
        finally { Exit-AzureOffline -State $state }
        Test-Path -LiteralPath 'Env:\AZURE_CONFIG_DIR' | Should -BeFalse
        Test-Path -LiteralPath 'Env:\FORGE_AZURE_OFFLINE' | Should -Be ($null -ne $script:Before.Offline)
    }

    It 'restores in the reverse order when calls are nested, and a second exit does no harm' {
        $outer = Enter-AzureOffline
        $outerPath = $env:PATH
        $outerConfig = $env:AZURE_CONFIG_DIR
        $inner = Enter-AzureOffline
        $env:AZURE_CONFIG_DIR | Should -Not -BeExactly $outerConfig
        Exit-AzureOffline -State $inner
        $env:PATH | Should -BeExactly $outerPath
        $env:AZURE_CONFIG_DIR | Should -BeExactly $outerConfig
        $env:FORGE_AZURE_OFFLINE | Should -BeExactly '1'
        Test-Path -LiteralPath $outer.Root | Should -BeTrue
        Exit-AzureOffline -State $outer
        Exit-AzureOffline -State $outer
        $env:PATH | Should -BeExactly $script:Before.Path
        ([string]$env:FORGE_AZURE_OFFLINE) | Should -BeExactly ([string]$script:Before.Offline)
        Test-Path -LiteralPath $outer.Root | Should -BeFalse
    }

    It 'throws and changes nothing when the guard cannot be written, so that a plan that cannot be made offline is not made' {
        $notAFolder = Join-Path $TestDrive 'not-a-folder'
        [System.IO.File]::WriteAllText($notAFolder, 'a file stands where the temporary folder should be')
        foreach ($name in 'TMP', 'TEMP', 'TMPDIR') { [System.Environment]::SetEnvironmentVariable($name, $notAFolder) }
        { Enter-AzureOffline } | Should -Throw
        $during = Get-EnvironmentSnapshot
        Restore-EnvironmentSnapshot -Snapshot $script:Before
        $during.Path | Should -BeExactly $script:Before.Path
        ([string]$during.Config) | Should -BeExactly ([string]$script:Before.Config)
        ([string]$during.Offline) | Should -BeExactly ([string]$script:Before.Offline)
    }

    It 'removes the folder that it made when it fails after the folder exists, so that a guard that cannot be made leaves nothing behind' -Skip:$IsWindows {
        # A user who is not root cannot make a child in a directory that was made under a umask without the write bit. Under that umask Directory.CreateDirectory makes the folder of the guard
        # and then fails at its first child, which provokes the failure after the folder exists without a mock. Windows has no umask, so the test is skipped there.
        $pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $temp = Join-Path $TestDrive 'umask-temp'
        $null = New-Item -ItemType Directory -Path $temp
        $childPath = Join-Path $TestDrive 'umask-child.ps1'
        $factsPath = Join-Path $TestDrive 'umask-facts.json'
        $childLines = @(
            '$ErrorActionPreference = ''Stop'''
            ('Import-Module ''{0}''' -f (Join-Path $script:LibRoot 'AzureOffline.psm1'))
            '$threw = $false'
            'try { $null = Enter-AzureOffline } catch { $threw = $true }'
            ('[System.IO.File]::WriteAllText(''{0}'', ([ordered]@{{ threw = $threw; offline = [string]$env:FORGE_AZURE_OFFLINE }} | ConvertTo-Json -Compress), [System.Text.UTF8Encoding]::new($false))' -f $factsPath)
        )
        [System.IO.File]::WriteAllText($childPath, ($childLines -join "`n"), [System.Text.UTF8Encoding]::new($false))
        $savedTemp = [System.Environment]::GetEnvironmentVariable('TMPDIR')
        [System.Environment]::SetEnvironmentVariable('TMPDIR', $temp)
        try { $said = @(& /bin/sh -c 'umask 0222; exec "$0" "$@"' $pwsh -NoProfile -NonInteractive -File $childPath 2>&1) | ForEach-Object { "$_" } }
        finally { [System.Environment]::SetEnvironmentVariable('TMPDIR', $(if ($null -eq $savedTemp) { [NullString]::Value } else { $savedTemp })) }
        $LASTEXITCODE | Should -Be 0 -Because ($said -join "`n")
        $facts = [System.IO.File]::ReadAllText($factsPath) | ConvertFrom-Json
        if (-not $facts.threw) {
            Set-ItResult -Skipped -Because 'the user can make a child in a directory that has no write bit (root), so the failure cannot be provoked this way'
            return
        }
        $facts.offline | Should -BeExactly '' -Because 'a guard that could not be made does not set the switch'
        @(Get-ChildItem -LiteralPath $temp -Filter 'forge-azure-offline-*' -Force) | Should -HaveCount 0 -Because 'the folder that was made before the failure is removed'
    }

    It 'is inherited by a child pwsh (the switch, the empty configuration folder, the refusing az and the refusal of the door) and not by a process that is started with the environment of before the guard' {
        $pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $probe = '[string]$env:FORGE_AZURE_OFFLINE; [string]$env:AZURE_CONFIG_DIR; [string]@(Get-Command -Name az -CommandType Application -All -ErrorAction SilentlyContinue)[0].Source'
        $doorUri = '/subscriptions/00000000-0000-0000-0000-000000000003?api-version=2021-04-01'
        $door = "Import-Module '$(Join-Path $script:LibRoot 'ScanEngine.Common.psm1')'; try { `$null = Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri '$doorUri'; 'answered' } catch { `$_.FullyQualifiedErrorId + ' ' + `$_.Exception.ExitCode }"
        $state = Enter-AzureOffline
        try {
            $inherited = @(& $pwsh -NoProfile -NonInteractive -Command $probe)
            $inheritedDoor = @(& $pwsh -NoProfile -NonInteractive -Command $door)
            $guardConfig = $env:AZURE_CONFIG_DIR

            # The environment of before the guard, as a process that does not inherit the one of this process would have it. This child only looks: it never calls az.
            $info = [System.Diagnostics.ProcessStartInfo]::new($pwsh)
            foreach ($argument in '-NoProfile', '-NonInteractive', '-Command', $probe) { $info.ArgumentList.Add($argument) }
            $info.UseShellExecute = $false
            $info.RedirectStandardOutput = $true
            $info.Environment['PATH'] = $script:Before.Path
            if ($null -eq $script:Before.Config) { $null = $info.Environment.Remove('AZURE_CONFIG_DIR') } else { $info.Environment['AZURE_CONFIG_DIR'] = $script:Before.Config }
            if ($null -eq $script:Before.Offline) { $null = $info.Environment.Remove('FORGE_AZURE_OFFLINE') } else { $info.Environment['FORGE_AZURE_OFFLINE'] = $script:Before.Offline }
            $process = [System.Diagnostics.Process]::Start($info)
            $clean = @($process.StandardOutput.ReadToEnd() -split "`r?`n" | Select-Object -First 3)
            $process.WaitForExit()
        }
        finally { Exit-AzureOffline -State $state }

        $inherited[0] | Should -BeExactly '1'
        $inherited[1] | Should -BeExactly $guardConfig
        $inherited[2] | Should -BeLike ($state.Root + '*')
        $inheritedDoor | Should -Contain 'ScanAzRestFailed 1'
        $clean[0] | Should -BeExactly ([string]$script:Before.Offline)
        $clean[1] | Should -BeExactly ([string]$script:Before.Config)
        $clean[2] | Should -Not -BeLike ($state.Root + '*')
    }

    It 'does not look at -WhatIf, which a plan inherits when Invoke-DrDrill.ps1 prints it under -WhatIf: the folder is made and removed and the environment is set and restored' {
        # A $WhatIfPreference that is set inside an It does not reach the cmdlets of a module function under Pester, so it cannot fail for a guard that made its folders with New-Item.
        # Set at the top of a script that a child process runs, it does reach them, as the -WhatIf of Invoke-DrDrill.ps1 does for a plan.
        $pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        $childPath = Join-Path $TestDrive 'whatif-child.ps1'
        $factsPath = Join-Path $TestDrive 'whatif-facts.json'
        $azFile = Get-AzShimName
        $childLines = @(
            '$ErrorActionPreference = ''Stop'''
            ('Import-Module ''{0}''' -f (Join-Path $script:LibRoot 'AzureOffline.psm1'))
            '$pathBefore = $env:PATH'
            '$WhatIfPreference = $true'
            '$state = Enter-AzureOffline'
            'try {'
            '    $inside = [ordered]@{'
            '        root = (Test-Path -LiteralPath $state.Root -PathType Container)'
            '        offline = [string]$env:FORGE_AZURE_OFFLINE'
            ('        az = (Test-Path -LiteralPath (Join-Path (Join-Path $state.Root ''bin'') ''{0}'') -PathType Leaf)' -f $azFile)
            '        config = (Test-Path -LiteralPath $env:AZURE_CONFIG_DIR -PathType Container)'
            '    }'
            '}'
            'finally { Exit-AzureOffline -State $state }'
            ('[System.IO.File]::WriteAllText(''{0}'', ([ordered]@{{ inside = $inside; rootGone = -not (Test-Path -LiteralPath $state.Root); pathBack = ($env:PATH -ceq $pathBefore); offlineAfter = [string]$env:FORGE_AZURE_OFFLINE }} | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))' -f $factsPath)
        )
        [System.IO.File]::WriteAllText($childPath, ($childLines -join "`n"), [System.Text.UTF8Encoding]::new($false))
        $said = @(& $pwsh -NoProfile -NonInteractive -File $childPath 2>&1) | ForEach-Object { "$_" }
        $LASTEXITCODE | Should -Be 0 -Because ($said -join "`n")
        $facts = [System.IO.File]::ReadAllText($factsPath) | ConvertFrom-Json
        $facts.inside.root | Should -BeTrue -Because 'the folder is made although -WhatIf is on'
        $facts.inside.offline | Should -BeExactly '1'
        $facts.inside.az | Should -BeTrue
        $facts.inside.config | Should -BeTrue
        $facts.rootGone | Should -BeTrue
        $facts.pathBack | Should -BeTrue
        $facts.offlineAfter | Should -BeExactly ''
    }
}

Describe 'Invoke-ScanAzRest while the process is offline' {
    BeforeEach {
        $script:Before = Get-EnvironmentSnapshot
        $script:DoorLog = Join-Path $TestDrive ('door-' + [guid]::NewGuid().ToString('N') + '.log')
        $env:OFFLINE_TEST_AZ_LOG = $script:DoorLog
        # The stand-in logs the arguments it got to the file that the variable names, answers with JSON and succeeds.
        function global:az { Add-Content -LiteralPath $env:OFFLINE_TEST_AZ_LOG -Value (@($args) -join ' '); $global:LASTEXITCODE = 0; '{"value": 7}' }
        $script:Context = [pscustomobject]@{}
        $script:Uri = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-door?api-version=2021-04-01'
    }
    AfterEach {
        Remove-Item -LiteralPath 'Function:\az' -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath 'Env:\OFFLINE_TEST_AZ_LOG' -ErrorAction SilentlyContinue
        Restore-EnvironmentSnapshot -Snapshot $script:Before
    }

    It 'reaches az when the process is not offline (the stand-in proves that a call that is not refused is made)' {
        $answer = Invoke-ScanAzRest -Context $script:Context -Uri $script:Uri
        $answer.value | Should -Be 7
        @(Get-Content -LiteralPath $script:DoorLog) | Should -HaveCount 1
        @(Get-Content -LiteralPath $script:DoorLog)[0] | Should -Match '^rest --method get --url /subscriptions/'
    }

    It 'reaches az when the switch holds anything but 1 (<Value>), so that only the guard turns the door off' -ForEach @(
        @{ Value = '0' }
        @{ Value = 'true' }
        @{ Value = 'yes' }
    ) {
        $env:FORGE_AZURE_OFFLINE = $Value
        $answer = Invoke-ScanAzRest -Context $script:Context -Uri $script:Uri
        $answer.value | Should -Be 7
        @(Get-Content -LiteralPath $script:DoorLog) | Should -HaveCount 1
    }

    It 'throws the error of a CLI that is not signed in and starts nothing when the switch is on, for any context, method and body' -ForEach @(
        @{ Method = 'GET'; WithBody = $false }
        @{ Method = 'POST'; WithBody = $true }
        @{ Method = 'DELETE'; WithBody = $false }
    ) {
        $env:FORGE_AZURE_OFFLINE = '1'
        $arguments = @{ Context = $script:Context; Uri = $script:Uri; Method = $Method }
        if ($WithBody) { $arguments['Body'] = @{ subscriptions = @('00000000-0000-0000-0000-000000000003') } }
        $caught = $null
        try { $null = Invoke-ScanAzRest @arguments } catch { $caught = $_ }
        $caught | Should -Not -BeNullOrEmpty
        $caught.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        $caught.Exception.GetType().Name | Should -BeExactly 'ScanAzRestFailed'
        $caught.Exception.ExitCode | Should -Be 1
        $caught.Exception.StatusCode | Should -BeNullOrEmpty
        $caught.Exception.ServiceErrorCode | Should -BeNullOrEmpty
        @($caught.Exception.InnerErrorCodes) | Should -HaveCount 0
        $caught.Exception.Message | Should -BeExactly "az rest $Method failed: exit code 1, status unknown, service code none."
        Test-Path -LiteralPath $script:DoorLog | Should -BeFalse -Because 'the door refuses before it starts az'
    }

    It 'gives the same error as a CLI that is not signed in gives (exit code 1 and nothing the service said)' {
        function global:az { $global:LASTEXITCODE = 1; "ERROR: Please run 'az login' to setup account." }
        $caught = $null
        try { $null = Invoke-ScanAzRest -Context $script:Context -Uri $script:Uri } catch { $caught = $_ }
        $signedOut = $caught
        $signedOut.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        $env:FORGE_AZURE_OFFLINE = '1'
        $caught = $null
        try { $null = Invoke-ScanAzRest -Context $script:Context -Uri $script:Uri } catch { $caught = $_ }
        $caught.Exception.Message | Should -BeExactly $signedOut.Exception.Message
        $caught.Exception.ExitCode | Should -Be $signedOut.Exception.ExitCode
        $caught.Exception.StatusCode | Should -Be $signedOut.Exception.StatusCode
        $caught.FullyQualifiedErrorId | Should -BeExactly $signedOut.FullyQualifiedErrorId
    }

    It 'checks the arguments and the deadline first, so that a malformed call is still refused as malformed and a late one as late' {
        $env:FORGE_AZURE_OFFLINE = '1'
        $caught = $null
        try { $null = Invoke-ScanAzRest -Context $script:Context -Uri '/subscriptions/x?a=1&b=2' } catch { $caught = $_ }
        $caught.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestRefused'
        $late = [pscustomobject]@{ DeadlineUtc = [datetime]::UtcNow.AddMinutes(-1) }
        $caught = $null
        try { $null = Invoke-ScanAzRest -Context $late -Uri $script:Uri } catch { $caught = $_ }
        $caught.FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        Test-Path -LiteralPath $script:DoorLog | Should -BeFalse
    }

    It 'is offline for a call made while the guard is entered, and reaches az again after Exit-AzureOffline' {
        $state = Enter-AzureOffline
        try {
            { Invoke-ScanAzRest -Context $script:Context -Uri $script:Uri } | Should -Throw -ErrorId 'ScanAzRestFailed'
            Test-Path -LiteralPath $script:DoorLog | Should -BeFalse
        }
        finally { Exit-AzureOffline -State $state }
        $null = Invoke-ScanAzRest -Context $script:Context -Uri $script:Uri
        @(Get-Content -LiteralPath $script:DoorLog) | Should -HaveCount 1
    }
}
