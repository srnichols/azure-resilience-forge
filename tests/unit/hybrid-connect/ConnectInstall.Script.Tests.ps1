#Requires -Version 7.4
#Requires -Modules Pester

# Public contract of Install-ForgeConnect.ps1: the operator script exposes only a reviewed install plan,
# never a private compatibility/configuration scaffold. Binding is checked from its own CmdletBinding and
# parameter block; child-process checks keep plan preview, approval, apply and verification behind local
# recorders so no host or Azure command can run.

BeforeDiscovery {
    $script:BindingRow = @(
        @{ Name = 'PlanPath alone'; Call = 'Probe -PlanPath $file' }
        @{ Name = 'PlanPath with a lower-case approved hash'; Call = 'Probe -PlanPath $file -ApprovedPlanSha256 $hashLower' }
        @{ Name = 'PlanPath with an upper-case approved hash'; Call = 'Probe -PlanPath $file -ApprovedPlanSha256 $hashUpper' }
        @{ Name = 'PlanPath with a mixed-case approved hash'; Call = 'Probe -PlanPath $file -ApprovedPlanSha256 $hashMixed' }
        @{ Name = 'PlanPath with VerifyOnly'; Call = 'Probe -PlanPath $file -VerifyOnly' }
        @{ Name = 'PlanPath with RunsOn host'; Call = 'Probe -PlanPath $file -RunsOn host' }
        @{ Name = 'PlanPath with RunsOn control'; Call = 'Probe -PlanPath $file -RunsOn control' }
        @{ Name = 'PlanPath with RunsOn all'; Call = 'Probe -PlanPath $file -RunsOn all' }
    )
    $script:RefusedBindingRow = @(
        @{ Name = 'no argument'; Call = 'Probe'; Pattern = 'PlanPath' }
        @{ Name = 'VerifyOnly without a plan'; Call = 'Probe -VerifyOnly'; Pattern = 'PlanPath' }
        @{ Name = 'RunsOn without a plan'; Call = 'Probe -RunsOn host'; Pattern = 'PlanPath' }
        @{ Name = 'a missing plan file'; Call = 'Probe -PlanPath $missing'; Pattern = 'PlanPath' }
        @{ Name = 'a hash of 63 hex characters'; Call = 'Probe -PlanPath $file -ApprovedPlanSha256 $hash63'; Pattern = 'ApprovedPlanSha256' }
        @{ Name = 'a hash of 65 hex characters'; Call = 'Probe -PlanPath $file -ApprovedPlanSha256 $hash65'; Pattern = 'ApprovedPlanSha256' }
        @{ Name = 'a hash with a non-hex character'; Call = 'Probe -PlanPath $file -ApprovedPlanSha256 $hashNonHex'; Pattern = 'ApprovedPlanSha256' }
        @{ Name = 'a hash with a line feed'; Call = 'Probe -PlanPath $file -ApprovedPlanSha256 $hashLf'; Pattern = 'ApprovedPlanSha256' }
        @{ Name = 'a hash with a carriage return and a line feed'; Call = 'Probe -PlanPath $file -ApprovedPlanSha256 $hashCrLf'; Pattern = 'ApprovedPlanSha256' }
        @{ Name = 'a hash with a trailing space'; Call = 'Probe -PlanPath $file -ApprovedPlanSha256 $hashSpace'; Pattern = 'ApprovedPlanSha256' }
        @{ Name = 'a hash with a leading space'; Call = 'Probe -PlanPath $file -ApprovedPlanSha256 $hashLeading'; Pattern = 'ApprovedPlanSha256' }
        @{ Name = 'a hash with full-width digits'; Call = 'Probe -PlanPath $file -ApprovedPlanSha256 $hashFullWidth'; Pattern = 'ApprovedPlanSha256' }
        @{ Name = 'a hash with the Kelvin sign'; Call = 'Probe -PlanPath $file -ApprovedPlanSha256 $hashKelvin'; Pattern = 'ApprovedPlanSha256' }
        @{ Name = 'an empty hash'; Call = 'Probe -PlanPath $file -ApprovedPlanSha256 ""'; Pattern = 'ApprovedPlanSha256' }
        @{ Name = 'RunsOn in another letter case'; Call = 'Probe -PlanPath $file -RunsOn Host'; Pattern = 'RunsOn' }
        @{ Name = 'an unknown RunsOn value'; Call = 'Probe -PlanPath $file -RunsOn both'; Pattern = 'RunsOn' }
    )
    $script:RemovedParameterRow = @('ConfigPath', 'Tier', 'SkipDiscovery', 'Rollback', 'ConfigToken', 'ReportPath') | ForEach-Object { @{ Name = $_ } }
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ConnectInstall.Support.ps1')
    $script:ScriptPath = Join-Path $script:RepoRoot 'src' 'scripts' 'Install-ForgeConnect.ps1'
    $script:ScriptText = [System.IO.File]::ReadAllText($script:ScriptPath).Replace("`r`n", "`n")
    $script:ScriptAst = [System.Management.Automation.Language.Parser]::ParseInput($script:ScriptText, [ref]$null, [ref]$null)

    $binding = ($script:ScriptAst.ParamBlock.Attributes | ForEach-Object { $_.Extent.Text }) -join [Environment]::NewLine
    $script:ProbeText = "function Probe { $binding`n$($script:ScriptAst.ParamBlock.Extent.Text)`n [pscustomobject]@{ Set = `$PSCmdlet.ParameterSetName; RunsOn = `$RunsOn } }"

    function Invoke-Probe {
        param([Parameter(Mandatory)][string]$Call, [Parameter(Mandatory)][hashtable]$Variable)
        $shell = [powershell]::Create()
        $failure = $null
        $output = @()
        try {
            foreach ($name in $Variable.Keys) { $shell.Runspace.SessionStateProxy.SetVariable($name, $Variable[$name]) }
            $null = $shell.AddScript($script:ProbeText + "`n" + $Call)
            try { $output = @($shell.Invoke()) }
            catch { $failure = $_.Exception.GetBaseException().Message }
            if ($null -eq $failure -and $shell.HadErrors) { $failure = ($shell.Streams.Error | ForEach-Object { $_.Exception.Message }) -join ' | ' }
        }
        finally { $shell.Dispose() }
        [pscustomobject]@{ Output = $output; Failure = $failure }
    }

    function Get-ProbeVariable {
        $good = '0123456789abcdef' * 4
        $file = Join-Path $TestDrive 'probe-file.json'
        if (-not (Test-Path -LiteralPath $file)) { [System.IO.File]::WriteAllText($file, '{}') }
        @{
            file          = $file
            missing       = (Join-Path $TestDrive 'no-such-file.json')
            hashLower     = $good
            hashUpper     = $good.ToUpperInvariant()
            hashMixed     = ('0123456789ABCdef' * 4)
            hash63        = $good.Substring(0, 63)
            hash65        = $good + '0'
            hashNonHex    = $good.Substring(0, 63) + 'g'
            hashLf        = $good + "`n"
            hashCrLf      = $good + "`r`n"
            hashSpace     = $good + ' '
            hashLeading   = ' ' + $good
            hashFullWidth = ([string][char]0xFF10) * 64
            hashKelvin    = $good.Substring(0, 63) + [char]0x212A
        }
    }

    function Initialize-ChildWorld {
        $root = Join-Path $TestDrive ('child-' + [guid]::NewGuid().ToString('N'))
        $modules = Join-Path $root 'modules'
        $record = Join-Path $root 'record'
        $null = New-Item -ItemType Directory -Path $modules, $record
        foreach ($name in @('Az.Accounts', 'Az.ConnectedMachine')) {
            $folder = Join-Path $modules $name
            $null = New-Item -ItemType Directory -Path $folder
            [System.IO.File]::WriteAllText((Join-Path $folder "$name.psm1"), '')
            [System.IO.File]::WriteAllText((Join-Path $folder "$name.psd1"), "@{ RootModule = '$name.psm1'; ModuleVersion = '1.0.0'; GUID = '$([guid]::NewGuid())'; PowerShellVersion = '7.4' }")
        }
        $log = Join-Path $root 'calls.txt'
        foreach ($tool in @('az', 'azcmagent')) {
            if ($IsWindows) { [System.IO.File]::WriteAllText((Join-Path $record "$tool.cmd"), "@echo off`r`necho $tool %* >> `"$log`"`r`nexit /b 0`r`n") }
            else {
                $toolPath = Join-Path $record $tool
                [System.IO.File]::WriteAllText($toolPath, "#!/bin/sh`necho `"$tool `$*`" >> '$log'`nexit 0`n")
                [System.IO.File]::SetUnixFileMode($toolPath, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
            }
        }
        [pscustomobject]@{ Root = $root; Modules = $modules; Record = $record; Log = $log }
    }

    function Invoke-ScriptChild {
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Command)
        $info = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        foreach ($item in @('-NoProfile', '-NonInteractive', '-Command', $Command)) { [void]$info.ArgumentList.Add($item) }
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.RedirectStandardInput = $true
        $info.UseShellExecute = $false
        $info.WorkingDirectory = $TestDrive
        $info.Environment['PSModulePath'] = $World.Modules
        $info.Environment['PATH'] = $World.Record + [System.IO.Path]::PathSeparator + $env:PATH
        $process = [System.Diagnostics.Process]::Start($info)
        $process.StandardInput.Close()
        $out = $process.StandardOutput.ReadToEndAsync()
        $err = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(120000)) { $process.Kill($true); throw 'the child did not finish in 120 seconds' }
        [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $out.GetAwaiter().GetResult(); Error = $err.GetAwaiter().GetResult() }
    }

    function Get-RecordedCall {
        param([Parameter(Mandatory)][pscustomobject]$World)
        if (Test-Path -LiteralPath $World.Log) { @([System.IO.File]::ReadAllLines($World.Log) | Where-Object { $_.Length -gt 0 }) } else { @() }
    }
}

AfterAll { Exit-InstallSupport }

Describe 'Install-ForgeConnect.ps1: plan-only binding contract' {
    It 'binds <Name> to the Plan set' -ForEach $script:BindingRow {
        $result = Invoke-Probe -Call $Call -Variable (Get-ProbeVariable)
        $result.Failure | Should -BeNullOrEmpty
        @($result.Output).Count | Should -Be 1
        $result.Output[0].Set | Should -BeExactly 'Plan'
    }

    It 'refuses <Name> at binding, naming the relevant value' -ForEach $script:RefusedBindingRow {
        $result = Invoke-Probe -Call $Call -Variable (Get-ProbeVariable)
        $result.Failure | Should -Not -BeNullOrEmpty
        $result.Failure | Should -Match $Pattern
        @($result.Output).Count | Should -Be 0
    }

    It 'has Plan as the default set, with exactly the four plan parameters' {
        . ([scriptblock]::Create($script:ProbeText))
        $command = Get-Command -Name Probe
        $command.DefaultParameterSet | Should -BeExactly 'Plan'
        $common = @([System.Management.Automation.Cmdlet]::CommonParameters) + @([System.Management.Automation.Cmdlet]::OptionalCommonParameters)
        $names = @($command.Parameters.Keys | Where-Object { $_ -notin $common } | Sort-Object)
        ($names -join ',') | Should -BeExactly 'ApprovedPlanSha256,PlanPath,RunsOn,VerifyOnly'
        $command.Parameters['PlanPath'].ParameterSets['Plan'].IsMandatory | Should -BeTrue
        foreach ($name in @('ApprovedPlanSha256', 'VerifyOnly', 'RunsOn')) { $command.Parameters[$name].ParameterSets['Plan'].IsMandatory | Should -BeFalse -Because $name }
    }

    It 'has no removed compatibility parameter <Name>' -ForEach $script:RemovedParameterRow {
        $script:ScriptAst.ParamBlock.Parameters.Name.VariablePath.UserPath | Should -Not -Contain $Name
        $script:ScriptText | Should -Not -Match ("(?i)\\$$Name\\b")
        $result = Invoke-Probe -Call ("Probe -PlanPath `$file -$Name value") -Variable (Get-ProbeVariable)
        $result.Failure | Should -Not -BeNullOrEmpty
    }

    It 'validates the approved hash with 64 hexadecimal characters and validates RunsOn ordinally' {
        . ([scriptblock]::Create($script:ProbeText))
        $command = Get-Command -Name Probe
        $pattern = @($command.Parameters['ApprovedPlanSha256'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidatePatternAttribute] })
        $pattern.Count | Should -Be 1
        $pattern[0].RegexPattern | Should -BeExactly '^[0-9a-fA-F]{64}\z'
        $pattern[0].Options | Should -Be ([System.Text.RegularExpressions.RegexOptions]::None)
        $set = @($command.Parameters['RunsOn'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] })
        $set.Count | Should -Be 1
        ($set[0].ValidValues -join ',') | Should -BeExactly 'control,host,all'
        $set[0].IgnoreCase | Should -BeFalse
    }
}

Describe 'Install-ForgeConnect.ps1: reviewed-plan surface' {
    It 'keeps the public product plan vocabulary in its help and parameters' {
        foreach ($term in @('PlanPath', 'ApprovedPlanSha256', 'VerifyOnly', 'RunsOn', '-WhatIf')) { $script:ScriptText | Should -Match ([regex]::Escape($term)) }
        $script:ScriptText | Should -Match '(?i)operator-time action'
        $script:ScriptText | Should -Match '(?i)not a stage module'
        $script:ScriptText | Should -Match '(?i)runs none of them'
        $script:ScriptText | Should -Match '(?is)live host installation and verification have not been\s+validated'
    }

    It 'has no compatibility or secret/configuration-token scaffold' {
        $legacyDiscovery = 'Get-Forge' + 'Discovery'
        foreach ($term in @($legacyDiscovery, 'ConfigPath', 'ConfigToken', 'controlPlaneUrl', 'customerId', 'registrationToken', 'ParameterSetName = ''Legacy''', 'Tier AB')) {
            $script:ScriptText | Should -Not -Match ([regex]::Escape($term))
        }
        foreach ($publisher in @('Litware', 'Tailspin', 'Proseware', 'Wingtip', 'Fabrikam')) { $script:ScriptText | Should -Not -Match $publisher }
    }

    It 'declares the plan-mode function once after strict mode, with a mandatory PlanPath and high-impact ShouldProcess' {
        $function = @($script:ScriptAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-ForgeConnectPlanMode' }, $true))
        $function.Count | Should -Be 1
        $strict = @($script:ScriptAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Set-StrictMode' }, $true))
        $strict.Count | Should -BeGreaterThan 0
        $function[0].Extent.StartOffset | Should -BeGreaterThan $strict[0].Extent.EndOffset
        $bindingAttribute = @($function[0].Body.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -ceq 'CmdletBinding' })
        $bindingAttribute.Count | Should -Be 1
        $bindingAttribute[0].NamedArguments.ArgumentName | Should -Contain 'SupportsShouldProcess'
        $planPath = @($function[0].Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'PlanPath' })
        $planPath.Count | Should -Be 1
        ($planPath[0].Attributes | Where-Object { $_.TypeName.Name -ceq 'Parameter' }).Extent.Text | Should -BeExactly '[Parameter(Mandatory)]'
    }

    It 'imports ConnectInstall from the script folder and invokes the plan function once' {
        $imports = @($script:ScriptAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Import-Module' }, $true))
        $imports.Count | Should -Be 1
        $imports[0].Extent.Text | Should -Match 'PSScriptRoot'
        $imports[0].Extent.Text | Should -Match 'ConnectInstall\.psm1'
        @($script:ScriptAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-ForgeConnectPlanMode' }, $true)).Count | Should -Be 1
    }

    It 'accepts no secret parameter or command-line secret value' {
        $names = @($script:ScriptAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.ParameterAst] }, $true) | ForEach-Object { $_.Name.VariablePath.UserPath })
        foreach ($name in $names) { $name | Should -Not -Match '(?i)^(pin|securitypin|passphrase|password|secret|token|accesstoken|credential|certificate|privatekey|apikey|clientsecret)$' }
        $script:ScriptText | Should -Not -Match '(?i)(password|passphrase|apiKey|registrationToken)\s*=\s*[''"]'
        @($script:ScriptAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Write-Host' }, $true)).Count | Should -Be 0
    }
}

Describe 'Install-ForgeConnect.ps1: child-process plan behavior' {
    BeforeAll {
        $script:World = Initialize-ChildWorld
        $option = Get-InstallOption
        $script:PlanFile = New-PlanFile -Step 'arc-onboard', 'arc-gateway-create', 'mars-install', 'mars-policy', 'defender-review' -Option $option
        $script:Hash = Get-PlanHashOf $script:PlanFile
        $script:QuietPlan = New-PlanFile -Step 'mabs-protect', 'provider-register' -Option $option
        $script:QuietHash = Get-PlanHashOf $script:QuietPlan
        $script:Quote = { param([string]$Text) "'" + $Text.Replace("'", "''") + "'" }
    }

    It 'lists every step under -WhatIf, exits zero and calls neither az nor azcmagent' {
        $plan = & $script:Quote $script:PlanFile
        $run = Invoke-ScriptChild -World $script:World -Command ("& " + (& $script:Quote $script:ScriptPath) + " -PlanPath $plan -WhatIf")
        $run.ExitCode | Should -Be 0 -Because $run.Error
        foreach ($id in @('arc-onboard', 'arc-gateway-create', 'mars-install', 'mars-policy', 'defender-review')) { $run.Output | Should -Match ('target "' + [regex]::Escape($id) + '"') }
        $run.Output | Should -Match 'Apply the reviewed install plan'
        @(Get-RecordedCall -World $script:World).Count | Should -Be 0
    }

    It 'accepts its own hash under -WhatIf and refuses a wrong hash before any step' {
        $plan = & $script:Quote $script:PlanFile
        $good = Invoke-ScriptChild -World $script:World -Command ("& " + (& $script:Quote $script:ScriptPath) + " -PlanPath $plan -ApprovedPlanSha256 $script:Hash -WhatIf")
        $good.ExitCode | Should -Be 0 -Because $good.Error
        $wrong = Invoke-ScriptChild -World $script:World -Command ("try { & " + (& $script:Quote $script:ScriptPath) + " -PlanPath $plan -ApprovedPlanSha256 " + ('a' * 64) + " -WhatIf } catch { [Console]::Out.WriteLine('ERRORID=' + `$_.FullyQualifiedErrorId); exit 7 }")
        $wrong.ExitCode | Should -Be 7
        $wrong.Output | Should -Match 'ERRORID=ConnectApprovalError'
        foreach ($id in @('arc-onboard', 'arc-gateway-create', 'mars-install', 'mars-policy', 'defender-review')) { $wrong.Output | Should -Not -Match ('target "' + [regex]::Escape($id) + '"') }
        @(Get-RecordedCall -World $script:World).Count | Should -Be 0
    }

    It 'refuses apply without an approved hash before any call' {
        $plan = & $script:Quote $script:PlanFile
        $run = Invoke-ScriptChild -World $script:World -Command ("try { & " + (& $script:Quote $script:ScriptPath) + " -PlanPath $plan } catch { [Console]::Out.WriteLine('ERRORID=' + `$_.FullyQualifiedErrorId); exit 7 }")
        $run.ExitCode | Should -Be 7
        $run.Output | Should -Match 'ERRORID=ConnectApprovalError'
        @(Get-RecordedCall -World $script:World).Count | Should -Be 0
    }

    It 'stops for confirmation before applying a reviewed plan in a noninteractive child' {
        $plan = & $script:Quote $script:QuietPlan
        $run = Invoke-ScriptChild -World $script:World -Command ("try { & " + (& $script:Quote $script:ScriptPath) + " -PlanPath $plan -ApprovedPlanSha256 $script:QuietHash | ConvertTo-Json -Depth 6 -Compress } catch { [Console]::Out.WriteLine('ERRORID=' + `$_.FullyQualifiedErrorId); exit 7 }")
        $run.ExitCode | Should -Be 7
        $run.Output | Should -Not -Match 'ConnectApprovalError'
        $run.Output | Should -Not -Match 'manual-pending'
        @(Get-RecordedCall -World $script:World).Count | Should -Be 0
    }

    It 'applies two manual steps against their hash when confirmation is disabled and makes no call' {
        $plan = & $script:Quote $script:QuietPlan
        $run = Invoke-ScriptChild -World $script:World -Command ("& " + (& $script:Quote $script:ScriptPath) + " -PlanPath $plan -ApprovedPlanSha256 $script:QuietHash -Confirm:`$false | ConvertTo-Json -Depth 6 -Compress")
        $run.ExitCode | Should -Be 0 -Because $run.Error
        $json = @($run.Output -split "\r?\n" | Where-Object { $_.StartsWith('{') } | Select-Object -Last 1)
        $json.Count | Should -Be 1
        $result = $json[0] | ConvertFrom-Json
        $result.mode | Should -BeExactly 'apply'
        $result.outcome | Should -BeExactly 'partial'
        $result.planSha256 | Should -Be $script:QuietHash
        (@($result.steps | ForEach-Object { $_.outcome }) -join ',') | Should -BeExactly 'manual-pending,manual-pending'
        @(Get-RecordedCall -World $script:World).Count | Should -Be 0
    }

    It 'verifies a plan of manual steps as incomplete and makes no call' {
        $plan = & $script:Quote $script:QuietPlan
        $run = Invoke-ScriptChild -World $script:World -Command ("& " + (& $script:Quote $script:ScriptPath) + " -PlanPath $plan -VerifyOnly | ConvertTo-Json -Depth 6 -Compress")
        $run.ExitCode | Should -Be 0 -Because $run.Error
        $report = $run.Output | ConvertFrom-Json
        $report.overall | Should -BeExactly 'incomplete'
        @($report.checks).Count | Should -Be 8
        @($report.checks | Where-Object { $_.state -cne 'not-applicable' }).Count | Should -Be 0
        @(Get-RecordedCall -World $script:World).Count | Should -Be 0
    }

    It 'refuses a removed compatibility parameter in a child and makes no call' {
        $plan = & $script:Quote $script:PlanFile
        $run = Invoke-ScriptChild -World $script:World -Command ("try { & " + (& $script:Quote $script:ScriptPath) + " -PlanPath $plan -ConfigPath $plan -WhatIf; exit 0 } catch { [Console]::Out.WriteLine('PARAMETER_REFUSED=' + `$_.Exception.Message); exit 7 }")
        $run.ExitCode | Should -Be 7
        $run.Output | Should -Match 'PARAMETER_REFUSED=.*ConfigPath'
        @(Get-RecordedCall -World $script:World).Count | Should -Be 0
    }
}