#Requires -Version 7.4

# Shared helpers of the offline unit tests of the stage-module framework. Dot-source this file; it is not a module. It defines functions only: nothing
# else runs when it is loaded and it changes no environment variable.
#
#   Enter-OfflineEnvironment    the offline guard: a temporary Azure configuration folder with no sign-in, an empty kubeconfig, and no Azure, Resource Manager, Terraform or
#                               GitHub token variable, for a test that could reach a service by accident; Exit-OfflineEnvironment puts everything back
#   Invoke-OfflineHarness       runs a script in a child pwsh inside that guard, with az replaced by a stub that records every call and refuses all but az bicep and az version
#   Get-ExportedSurface         the exports of a module and, for each function, its parameters with the eight members that the pinned surface holds
#   Assert-ExportedSurface      compares that surface with a pinned fixture and fails when one differs
#   Assert-NoForbiddenPatterns  the pattern scan that the tests run over the scripts and modules they guard: Write-Host in a library function, an empty
#                               catch block, a token handed to a log or a file, Test-Json in a file without #Requires -Version 7.4, and the rules for the
#                               mocks of a test file.

Set-StrictMode -Version Latest

function Test-OfflineVariableName {
    <#
    .SYNOPSIS
        Whether the guard clears an environment variable: every Azure, Resource Manager and Terraform variable but the two the guard
        sets itself, and the four GitHub token variables. The match ignores letter case on every platform.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Name)

    foreach ($kept in @('AZURE_CONFIG_DIR', 'AZURE_CORE_COLLECT_TELEMETRY')) {
        if ([string]::Equals($Name, $kept, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    foreach ($prefix in @('AZURE_', 'ARM_', 'TF_')) {
        if ($Name.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    foreach ($exact in @('GITHUB_TOKEN', 'GH_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN')) {
        if ([string]::Equals($Name, $exact, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

function Get-OfflineSourceConfigDir {
    <#
    .SYNOPSIS
        The configuration directory that az uses now: the one that AZURE_CONFIG_DIR names, else .azure in the user's home.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $configured = [System.Environment]::GetEnvironmentVariable('AZURE_CONFIG_DIR')
    if (-not [string]::IsNullOrWhiteSpace($configured)) { return $configured }
    $first = if ($IsWindows) { 'USERPROFILE' } else { 'HOME' }
    $second = if ($IsWindows) { 'HOME' } else { 'USERPROFILE' }
    $homeFolder = [System.Environment]::GetEnvironmentVariable($first)
    if ([string]::IsNullOrWhiteSpace($homeFolder)) { $homeFolder = [System.Environment]::GetEnvironmentVariable($second) }
    if ([string]::IsNullOrWhiteSpace($homeFolder)) { $homeFolder = [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::UserProfile) }
    Join-Path $homeFolder '.azure'
}

function Restore-OfflineVariable {
    <#
    .SYNOPSIS
        Puts back the saved value of each variable; a variable that was not set is removed, not left empty.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Saved)

    foreach ($name in @($Saved.Keys)) {
        $value = $Saved[$name]
        # [NullString]::Value removes the variable; PowerShell turns a plain $null into an empty string and leaves it defined.
        if ($null -eq $value) { [System.Environment]::SetEnvironmentVariable([string]$name, [NullString]::Value) }
        else { [System.Environment]::SetEnvironmentVariable([string]$name, [string]$value) }
    }
}

function Invoke-OfflineRootCleanup {
    <#
    .SYNOPSIS
        Deletes a temporary root of the guard. A path whose last segment is not forge-offline-<32 hex digits> is never deleted, and a
        failure is a warning: the callers run in finally and must not throw. It takes no -WhatIf on purpose.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Root)

    if (-not (Test-Path -LiteralPath $Root)) { return }
    $leaf = [System.IO.Path]::GetFileName($Root.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar))
    if ($leaf -cnotmatch '\Aforge-offline-[0-9a-f]{32}\z') {
        Write-Warning 'The offline root was not deleted: its name is not the one that Enter-OfflineEnvironment gives.'
        return
    }
    try { Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction Stop }
    catch { Write-Warning ('The offline root {0} was not deleted ({1}); delete it by hand.' -f $Root, $_.Exception.GetType().Name) }
}

function Enter-OfflineEnvironment {
    <#
    .SYNOPSIS
        The offline guard: makes this process unable to reach an Azure account, a Terraform backend, GitHub or a cluster by accident.

    .DESCRIPTION
        Creates a temporary root forge-offline-<guid> under the system temp path and, inside it, a configuration
        directory for az that holds a copy of the bin/ folder of the current one (the one AZURE_CONFIG_DIR names, else .azure in the
        user's home; Bicep lives there, so az bicep keeps working) and no profile or token cache, and an empty KUBECONFIG file.
        It then clears every variable that starts with AZURE_, ARM_ or TF_ (except the two it sets) and GITHUB_TOKEN, GH_TOKEN,
        GH_ENTERPRISE_TOKEN and GITHUB_ENTERPRISE_TOKEN, points AZURE_CONFIG_DIR and KUBECONFIG at the new paths and sets
        AZURE_CORE_COLLECT_TELEMETRY to false. A call that no mock matches therefore finds no sign-in.

        The function takes no parameter and no -WhatIf (it has no SupportsShouldProcess): a preference variable of the caller cannot turn
        it into a no-op, and it sets them off for itself. The steps that can fail (the files) come first; the variables change only
        afterwards, so a failure leaves the process as it was: what was changed is put back, the root is deleted and the error is thrown.
        It writes nothing to the working tree.

    .OUTPUTS
        The state: Root, ConfigDir, KubeConfig, Saved (the previous value of every variable it touched, $null for one that was not
        set) and Exited. Pass it to Exit-OfflineEnvironment in a finally block.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $WhatIfPreference = $false
    $ConfirmPreference = 'None'
    $ErrorActionPreference = 'Stop'

    $saved = [ordered]@{}
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('forge-offline-' + [guid]::NewGuid().ToString('N'))
    $configDir = Join-Path $root 'azure-config'
    $kubeConfig = Join-Path $root 'kubeconfig'
    try {
        $null = New-Item -ItemType Directory -Path $configDir -Force
        $sourceBin = Join-Path (Get-OfflineSourceConfigDir) 'bin'
        if (Test-Path -LiteralPath $sourceBin -PathType Container) {
            Copy-Item -LiteralPath $sourceBin -Destination (Join-Path $configDir 'bin') -Recurse -Force
        }
        $null = New-Item -ItemType File -Path $kubeConfig

        $cleared = @([System.Environment]::GetEnvironmentVariables().Keys | ForEach-Object { [string]$_ } | Where-Object { Test-OfflineVariableName -Name $_ })
        foreach ($name in @($cleared) + @('AZURE_CONFIG_DIR', 'KUBECONFIG', 'AZURE_CORE_COLLECT_TELEMETRY')) {
            $saved[$name] = [System.Environment]::GetEnvironmentVariable($name)
        }
        foreach ($name in $cleared) { [System.Environment]::SetEnvironmentVariable($name, [NullString]::Value) }
        [System.Environment]::SetEnvironmentVariable('AZURE_CONFIG_DIR', $configDir)
        [System.Environment]::SetEnvironmentVariable('KUBECONFIG', $kubeConfig)
        [System.Environment]::SetEnvironmentVariable('AZURE_CORE_COLLECT_TELEMETRY', 'false')
    }
    catch {
        Restore-OfflineVariable -Saved $saved
        Invoke-OfflineRootCleanup -Root $root
        throw
    }

    [pscustomobject]@{ Root = $root; ConfigDir = $configDir; KubeConfig = $kubeConfig; Saved = $saved; Exited = $false }
}

function Exit-OfflineEnvironment {
    <#
    .SYNOPSIS
        Leaves the offline guard: restores every variable that Enter-OfflineEnvironment changed and deletes the temporary root.

    .DESCRIPTION
        Meant for a finally block, so it never throws, whatever the state holds or the caller set (the whole body is guarded and a
        failure is a Write-Warning, never an empty catch): a state it cannot read is a warning, and a root that cannot be deleted (a file
        in use) is a warning after the variables were restored. A variable that was not set before is removed, not left empty. It is
        idempotent: a second call with the same state restores nothing again (it only tries once more to delete a root that is still
        there). It has no -WhatIf, so a preference of the caller cannot stop the clean-up. Two nested guards leave in reverse order,
        because each state holds the values its own Enter saw.

    .PARAMETER State
        What Enter-OfflineEnvironment returned.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    $WhatIfPreference = $false
    $ConfirmPreference = 'None'
    $ErrorActionPreference = 'Stop'
    try {
        foreach ($member in @('Root', 'Saved')) {
            if ($null -eq $State.PSObject.Properties[$member]) {
                Write-Warning "Exit-OfflineEnvironment found no $member in the state, so it restored nothing."
                return
            }
        }
        $exited = $State.PSObject.Properties['Exited']
        if ($null -eq $exited -or -not [bool]$exited.Value) {
            Restore-OfflineVariable -Saved $State.Saved
            if ($null -ne $exited) { $exited.Value = $true }
        }
        Invoke-OfflineRootCleanup -Root ([string]$State.Root)
    }
    catch {
        Write-Warning ('Exit-OfflineEnvironment did not finish ({0}); check the environment of this process.' -f $_.Exception.GetType().Name)
    }
}

function Write-OfflineAzShim {
    <#
    .SYNOPSIS
        Writes the recording az stub into a folder: it logs every call, hands az bicep and az version to the real CLI and refuses
        everything else with exit code 99. The real CLI and the log come from two variables of the child process.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Directory)

    $null = New-Item -ItemType Directory -Path $Directory -Force
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    if ($IsWindows) {
        $lines = @(
            '@echo off'
            'setlocal'
            '>>"%FORGE_OFFLINE_AZ_LOG%" echo az %*'
            'if /i "%~1"=="bicep" goto passthrough'
            'if /i "%~1"=="version" goto passthrough'
            'echo az is refused inside the offline harness 1>&2'
            'exit /b 99'
            ':passthrough'
            'if not defined FORGE_OFFLINE_REAL_AZ ('
            '  echo the offline harness knows no real az 1>&2'
            '  exit /b 99'
            ')'
            'call "%FORGE_OFFLINE_REAL_AZ%" %*'
            'exit /b %ERRORLEVEL%'
        )
        [System.IO.File]::WriteAllText((Join-Path $Directory 'az.cmd'), (($lines -join "`r`n") + "`r`n"), $utf8)
        return
    }
    $lines = @(
        '#!/bin/sh'
        'printf ''az %s\n'' "$*" >> "$FORGE_OFFLINE_AZ_LOG"'
        'case "$1" in'
        '  bicep|version)'
        '    if [ -n "$FORGE_OFFLINE_REAL_AZ" ]; then exec "$FORGE_OFFLINE_REAL_AZ" "$@"; fi'
        '    echo "the offline harness knows no real az" >&2'
        '    exit 99'
        '    ;;'
        'esac'
        'echo "az is refused inside the offline harness" >&2'
        'exit 99'
    )
    $path = Join-Path $Directory 'az'
    [System.IO.File]::WriteAllText($path, (($lines -join "`n") + "`n"), $utf8)
    [System.IO.File]::SetUnixFileMode($path, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, GroupExecute, OtherRead, OtherExecute')
}

function Split-OfflineOutput {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return [string[]]@() }
    $lines = @($Text -split '\r?\n')
    if ($lines.Count -gt 0 -and $lines[$lines.Count - 1].Length -eq 0) { $lines = @($lines | Select-Object -SkipLast 1) }
    [string[]]$lines
}

function Invoke-OfflineHarness {
    <#
    .SYNOPSIS
        Runs a harness script in a child pwsh inside the offline guard, with az replaced by a recording stub.

    .DESCRIPTION
        The guard is Enter-OfflineEnvironment, called for this process so that the child inherits it (the redirected configuration
        directory, an empty cluster configuration file, no credential variables, telemetry off), and Exit-OfflineEnvironment in finally: this
        function holds no second implementation of it. The child is started with -NoProfile -NonInteractive -File, the arguments as
        separate tokens, and a folder with the stub az first on its PATH: the stub logs every call, passes az bicep and az version
        to the real CLI (-RealAzPath, else the first az on the PATH) and refuses everything else with exit code 99. A child that
        outlives -TimeoutSeconds is killed with its processes and the call throws; the guard is left either way.

    .PARAMETER Script
        The script to run; it must exist (checked before the guard is entered).

    .PARAMETER ScriptArgument
        The arguments of the script, for example -Base and a commit.

    .PARAMETER WorkingDirectory
        The working directory of the child; the current one by default.

    .PARAMETER RealAzPath
        The az that az bicep and az version reach; the first az on the PATH of this process when it is not given.

    .PARAMETER TimeoutSeconds
        How long the child may run.

    .OUTPUTS
        ExitCode, Output (the standard output of the child, one string per line), ErrorOutput (its standard error, kept apart because
        a caller parses Output) and AzCalls (one string per az call that the stub saw, in order).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Script,
        [string[]]$ScriptArgument = @(),
        [string]$WorkingDirectory = (Get-Location).Path,
        [string]$RealAzPath,
        [ValidateRange(1, 86400)][int]$TimeoutSeconds = 3600
    )

    if (-not (Test-Path -LiteralPath $Script -PathType Leaf)) { throw [System.IO.FileNotFoundException]::new('The harness script does not exist.', $Script) }
    $scriptPath = (Resolve-Path -LiteralPath $Script).Path
    $realAz = $RealAzPath
    if ([string]::IsNullOrWhiteSpace($realAz)) {
        $found = Get-Command -Name 'az' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $found) { $realAz = $found.Source }
    }

    $guard = Enter-OfflineEnvironment
    try {
        $shimDirectory = Join-Path $guard.Root 'az-shim'
        $logPath = Join-Path $guard.Root 'az-calls.log'
        Write-OfflineAzShim -Directory $shimDirectory
        [System.IO.File]::WriteAllText($logPath, '')

        $start = [System.Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')))
        foreach ($argument in @('-NoProfile', '-NonInteractive', '-File', $scriptPath) + @($ScriptArgument)) { $start.ArgumentList.Add($argument) }
        $start.WorkingDirectory = $WorkingDirectory
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $start.Environment['PATH'] = $shimDirectory + [System.IO.Path]::PathSeparator + $start.Environment['PATH']
        $start.Environment['FORGE_OFFLINE_AZ_LOG'] = $logPath
        if (-not [string]::IsNullOrWhiteSpace($realAz)) { $start.Environment['FORGE_OFFLINE_REAL_AZ'] = $realAz }

        $process = [System.Diagnostics.Process]::new()
        $process.StartInfo = $start
        try {
            if (-not $process.Start()) { throw [System.InvalidOperationException]::new('The harness child process did not start.') }
            $process.StandardInput.Close()
            $standardOutput = $process.StandardOutput.ReadToEndAsync()
            $standardError = $process.StandardError.ReadToEndAsync()
            if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
                $process.Kill($true)
                $null = $process.WaitForExit(10000)
                throw [System.TimeoutException]::new("The harness script did not finish within $TimeoutSeconds seconds and was stopped.")
            }
            $process.WaitForExit()
            if (-not ($standardOutput.Wait(30000) -and $standardError.Wait(30000))) { throw [System.TimeoutException]::new('The output of the harness script did not close.') }
            $exitCode = $process.ExitCode
            $output = [string[]]@(Split-OfflineOutput -Text $standardOutput.GetAwaiter().GetResult())
            $errorOutput = [string[]]@(Split-OfflineOutput -Text $standardError.GetAwaiter().GetResult())
        }
        finally { $process.Dispose() }

        $azCalls = [string[]]@(Get-Content -LiteralPath $logPath | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
        [pscustomobject]@{ ExitCode = $exitCode; Output = $output; ErrorOutput = $errorOutput; AzCalls = $azCalls }
    }
    finally { Exit-OfflineEnvironment -State $guard }
}

function ConvertTo-SurfaceValue {
    <#
    .SYNOPSIS
        The value of one named attribute argument: true for a bare switch, the constant when it is one, else the text as written.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Management.Automation.Language.NamedAttributeArgumentAst]$Argument)

    if ($Argument.ExpressionOmitted) { return $true }
    try { $value = $Argument.Argument.SafeGetValue() }
    catch { return $Argument.Argument.Extent.Text }
    if ($value -is [bool] -or $value -is [string]) { return $value }
    [string]$value
}

function Get-SurfaceAttributeName {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.Language.AttributeAst]$Attribute)

    $name = $Attribute.TypeName.Name
    if ($name.EndsWith('Attribute', [System.StringComparison]::OrdinalIgnoreCase) -and $name.Length -gt 'Attribute'.Length) { $name = $name.Substring(0, $name.Length - 'Attribute'.Length) }
    $name
}

function Get-ExportedSurface {
    <#
    .SYNOPSIS
        The surface of a function as its parameter block declares it, for Assert-ExportedSurface.

    .DESCRIPTION
        Reads the function's script block, so what it returns is what is written and not what a call would accept. Returns an ordered
        dictionary with two members. cmdletBinding holds the options of [CmdletBinding()] (SupportsShouldProcess, PositionalBinding, ...)
        by name, ordered, a bare option as true. parameters holds one record per parameter in declaration order, a parameter of an inline
        list included: name; type as written (string, pscustomobject, Nullable[datetime], string[]; none when there is none);
        mandatory (true when any [Parameter()] attribute says Mandatory); default as written (none when there is none); validateSet (the
        values, in order); validatePattern (the pattern text, empty when there is no attribute); validatePatternOptions (the Options
        value as written, IgnoreCase when the attribute gives none, the attribute's own default, and empty when there is no
        attribute); allow (AllowNull, AllowEmptyString and AllowEmptyCollection, those present, ordered).

    .PARAMETER Name
        A function that is defined in this session, a module function included.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$Name)

    $command = Get-Command -Name $Name -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $command) { throw [System.ArgumentException]::new("'$Name' is not a function that is defined here.", 'Name') }

    $tree = $command.ScriptBlock.Ast
    $paramBlock = $null
    $inline = @()
    if ($tree -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
        $paramBlock = $tree.Body.ParamBlock
        if ($null -ne $tree.Parameters) { $inline = @($tree.Parameters) }
    }
    else { $paramBlock = $tree.ParamBlock }

    $binding = [ordered]@{}
    $declared = @()
    if ($null -ne $paramBlock) {
        $declared = @($paramBlock.Parameters)
        $attribute = @($paramBlock.Attributes | Where-Object { (Get-SurfaceAttributeName -Attribute $_) -ieq 'CmdletBinding' }) | Select-Object -First 1
        if ($null -ne $attribute) {
            foreach ($argument in @($attribute.NamedArguments | Sort-Object -Property ArgumentName)) {
                $binding[$argument.ArgumentName] = ConvertTo-SurfaceValue -Argument $argument
            }
        }
    }

    $records = [System.Collections.Generic.List[object]]::new()
    foreach ($parameter in @($declared) + @($inline)) {
        $typeName = @($parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.Language.TypeConstraintAst] } | ForEach-Object { $_.TypeName.Name })
        $mandatory = $false
        $validateSet = [System.Collections.Generic.List[string]]::new()
        $pattern = ''
        $options = ''
        $allow = [System.Collections.Generic.List[string]]::new()
        foreach ($attribute in @($parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.Language.AttributeAst] })) {
            switch -Regex (Get-SurfaceAttributeName -Attribute $attribute) {
                '^Parameter$' {
                    foreach ($argument in @($attribute.NamedArguments | Where-Object { $_.ArgumentName -ieq 'Mandatory' })) {
                        if ((ConvertTo-SurfaceValue -Argument $argument) -eq $true) { $mandatory = $true }
                    }
                }
                '^ValidateSet$' {
                    foreach ($argument in @($attribute.PositionalArguments)) {
                        try { foreach ($value in @($argument.SafeGetValue())) { $validateSet.Add([string]$value) } }
                        catch { $validateSet.Add($argument.Extent.Text) }
                    }
                }
                '^ValidatePattern$' {
                    $first = @($attribute.PositionalArguments) | Select-Object -First 1
                    if ($null -ne $first) {
                        try { $pattern = [string]$first.SafeGetValue() }
                        catch { $pattern = $first.Extent.Text }
                    }
                    $options = 'IgnoreCase'
                    foreach ($argument in @($attribute.NamedArguments | Where-Object { $_.ArgumentName -ieq 'Options' })) {
                        $options = ([string](ConvertTo-SurfaceValue -Argument $argument)) -replace '^\[System\.Text\.RegularExpressions\.RegexOptions\]::', ''
                    }
                }
                '^Allow(?:Null|EmptyString|EmptyCollection)$' { $allow.Add((Get-SurfaceAttributeName -Attribute $attribute)) }
            }
        }
        $records.Add([ordered]@{
                name                   = $parameter.Name.VariablePath.UserPath
                type                   = $(if ($typeName.Count -gt 0) { $typeName -join ',' } else { 'none' })
                mandatory              = $mandatory
                default                = $(if ($null -ne $parameter.DefaultValue) { $parameter.DefaultValue.Extent.Text } else { 'none' })
                validateSet            = [string[]]$validateSet.ToArray()
                validatePattern        = $pattern
                validatePatternOptions = $options
                allow                  = [string[]]@($allow | Sort-Object -Unique -CaseSensitive)
            })
    }

    [ordered]@{ cmdletBinding = $binding; parameters = $records.ToArray() }
}

function Get-SurfaceMember {
    <#
    .SYNOPSIS
        A member of a dictionary or an object by name, or $null when it has none (a JSON round trip turns a dictionary into an object).
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function Get-SurfaceMemberName {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$InputObject)

    if ($null -eq $InputObject) { return [string[]]@() }
    if ($InputObject -is [System.Collections.IDictionary]) { return [string[]]@($InputObject.Keys | ForEach-Object { [string]$_ }) }
    [string[]]@($InputObject.PSObject.Properties | ForEach-Object { $_.Name })
}

function Format-SurfaceValue {
    <#
    .SYNOPSIS
        A value as one short line for a message and for a comparison: a list joined with a bar, a boolean in lower case.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return '' }
    if ($Value -is [bool]) { return $Value.ToString().ToLowerInvariant() }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) { return (@($Value | ForEach-Object { Format-SurfaceValue -Value $_ }) -join '|') }
    $text = [string]$Value
    if ($text.Length -gt 80) { $text = $text.Substring(0, 80) + '...' }
    $text
}

function Assert-ExportedSurface {
    <#
    .SYNOPSIS
        Fails when the surface of a function is not the expected one.

    .DESCRIPTION
        Compares Get-ExportedSurface with the expected surface and throws once, with one line for every difference: an extra, a missing,
        a renamed or a reordered parameter, a retyped one, a flipped mandatory flag, a changed default, ValidateSet, ValidatePattern
        (text and Options) or Allow attribute, and a changed CmdletBinding option. Only the cmdletBinding and parameters members of the
        expected entry count, so an entry of a fixture may carry other members such as the module name. Every parameter record of the
        expected entry must hold all eight members that Get-ExportedSurface writes. The expected surface may be the output of
        Get-ExportedSurface or what ConvertFrom-Json made of it.

    .PARAMETER Name
        The function to read.

    .PARAMETER Expected
        The surface it must have.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][object]$Expected
    )

    $actual = Get-ExportedSurface -Name $Name
    $difference = [System.Collections.Generic.List[string]]::new()

    $expectedBinding = Get-SurfaceMember -InputObject $Expected -Name 'cmdletBinding'
    $optionName = @(@(Get-SurfaceMemberName -InputObject $expectedBinding) + @(Get-SurfaceMemberName -InputObject $actual.cmdletBinding) | Sort-Object -Unique)
    foreach ($option in $optionName) {
        $wanted = Get-SurfaceMember -InputObject $expectedBinding -Name $option
        $found = Get-SurfaceMember -InputObject $actual.cmdletBinding -Name $option
        $wantedText = if ($null -eq $wanted -and $option -notin @(Get-SurfaceMemberName -InputObject $expectedBinding)) { '(absent)' } else { Format-SurfaceValue -Value $wanted }
        $foundText = if ($null -eq $found -and $option -notin @(Get-SurfaceMemberName -InputObject $actual.cmdletBinding)) { '(absent)' } else { Format-SurfaceValue -Value $found }
        if ($wantedText -cne $foundText) { $difference.Add("CmdletBinding option '$option' differs (expected $wantedText, found $foundText)") }
    }

    $expectedRaw = Get-SurfaceMember -InputObject $Expected -Name 'parameters'
    $expectedParameter = @()
    if ($null -ne $expectedRaw) { $expectedParameter = @($expectedRaw) }
    $foundParameter = @($actual.parameters)
    if ($expectedParameter.Count -ne $foundParameter.Count) {
        $difference.Add(('the number of parameters differs (expected {0}: {1}; found {2}: {3})' -f $expectedParameter.Count, ((@($expectedParameter | ForEach-Object { Get-SurfaceMember -InputObject $_ -Name 'name' })) -join ', '), $foundParameter.Count, ((@($foundParameter | ForEach-Object { $_.name })) -join ', ')))
    }
    $members = @('type', 'mandatory', 'default', 'validateSet', 'validatePattern', 'validatePatternOptions', 'allow')
    for ($index = 0; $index -lt [math]::Min($expectedParameter.Count, $foundParameter.Count); $index++) {
        $wantedRecord = $expectedParameter[$index]
        $foundRecord = $foundParameter[$index]
        $position = $index + 1
        $wantedName = [string](Get-SurfaceMember -InputObject $wantedRecord -Name 'name')
        if ($wantedName -cne $foundRecord.name) {
            $difference.Add("parameter $position`: the name differs (expected '$wantedName', found '$($foundRecord.name)')")
            continue
        }
        foreach ($member in $members) {
            $names = Get-SurfaceMemberName -InputObject $wantedRecord
            if ($member -notin $names) {
                $difference.Add("parameter '$wantedName': the expected entry has no member '$member'")
                continue
            }
            $wanted = Get-SurfaceMember -InputObject $wantedRecord -Name $member
            $found = $foundRecord[$member]
            if ($member -ceq 'allow') {
                $wanted = @(@($wanted) | Sort-Object -Unique -CaseSensitive)
            }
            $wantedText = Format-SurfaceValue -Value $wanted
            $foundText = Format-SurfaceValue -Value $found
            if ($wantedText -cne $foundText) { $difference.Add("parameter '$wantedName' (position $position): $member differs (expected '$wantedText', found '$foundText')") }
        }
    }

    if ($difference.Count -gt 0) {
        throw [System.InvalidOperationException]::new("The surface of '$Name' is not the expected one:`n  " + ($difference -join "`n  "))
    }
}

function Get-MockCallInfo {
    <#
    .SYNOPSIS
        What one Pester Mock call names: the command, the module, whether it has a -ParameterFilter and its body.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Management.Automation.Language.CommandAst]$Command)

    $known = @('CommandName', 'MockWith', 'Verifiable', 'ParameterFilter', 'ModuleName', 'RemoveParameterType', 'RemoveParameterValidation')
    $switches = @('Verifiable', 'RemoveParameterType', 'RemoveParameterValidation')
    $info = @{ Command = ''; Module = ''; Filtered = $false; Body = $null }
    $position = 0
    $pending = $null
    foreach ($element in @($Command.CommandElements | Select-Object -Skip 1)) {
        if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
            $candidate = @($known | Where-Object { $_.StartsWith($element.ParameterName, [System.StringComparison]::OrdinalIgnoreCase) })
            $resolved = if ($candidate.Count -eq 1) { $candidate[0] } else { $null }
            if ($resolved -ceq 'ParameterFilter') { $info.Filtered = $true }
            if ($null -ne $element.Argument) {
                if ($resolved -ceq 'ModuleName') { $info.Module = $element.Argument.Extent.Text.Trim('''"') }
                if ($resolved -ceq 'CommandName') { $info.Command = $element.Argument.Extent.Text.Trim('''"') }
                if ($resolved -ceq 'MockWith') { $info.Body = $element.Argument }
            }
            elseif ($null -ne $resolved -and $resolved -cnotin $switches) { $pending = $resolved }
            continue
        }
        $text = $element.Extent.Text.Trim('''"')
        if ($null -ne $pending) {
            if ($pending -ceq 'ModuleName') { $info.Module = $text }
            elseif ($pending -ceq 'CommandName') { $info.Command = $text }
            elseif ($pending -ceq 'MockWith') { $info.Body = $element }
            $pending = $null
            continue
        }
        if ($position -eq 0) { $info.Command = $text }
        elseif ($position -eq 1) { $info.Body = $element }
        $position++
    }
    $info
}

function Test-AstInFinally {
    <#
    .SYNOPSIS
        Whether a node lies inside the finally block of a try statement.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Node)

    for ($parent = $Node.Parent; $null -ne $parent; $parent = $parent.Parent) {
        if ($parent -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $parent.Finally -and
            $parent.Finally.Extent.StartOffset -le $Node.Extent.StartOffset -and $Node.Extent.EndOffset -le $parent.Finally.Extent.EndOffset) { return $true }
    }
    $false
}

function Get-ForbiddenPatternFinding {
    <#
    .SYNOPSIS
        The forbidden patterns of one PowerShell file, as {Line, Rule} records. The rule names the pattern and never quotes the file.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param([Parameter(Mandatory)][string]$Path)

    $parseErrors = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$parseErrors)
    if (@($parseErrors).Count -gt 0) { throw [System.FormatException]::new("The file does not parse and cannot be scanned: $Path") }

    $findings = [System.Collections.Generic.List[object]]::new()
    $fileName = [System.IO.Path]::GetFileName($Path)
    $commands = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
    $named = { param([string]$Name) @($commands | Where-Object { [string]::Equals($_.GetCommandName(), $Name, [System.StringComparison]::OrdinalIgnoreCase) }) }

    foreach ($command in (& $named 'Write-Host')) {
        $inFunction = $false
        for ($parent = $command.Parent; $null -ne $parent; $parent = $parent.Parent) {
            if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $inFunction = $true; break }
        }
        if ($inFunction -or $Path.EndsWith('.psm1', [System.StringComparison]::OrdinalIgnoreCase)) {
            $findings.Add([pscustomobject]@{ Line = $command.Extent.StartLineNumber; Rule = 'Write-Host in a library function' })
        }
    }

    foreach ($clause in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] }, $true))) {
        if ($clause.Body.Statements.Count -eq 0) { $findings.Add([pscustomobject]@{ Line = $clause.Extent.StartLineNumber; Rule = 'empty catch block' }) }
    }

    $logging = @('Write-Host', 'Write-Output', 'Write-Verbose', 'Write-Debug', 'Write-Information', 'Write-Warning', 'Write-Error', 'Out-File', 'Add-Content', 'Set-Content', 'Tee-Object', 'Out-Host')
    foreach ($command in $commands) {
        $commandName = $command.GetCommandName()
        if ($null -eq $commandName -or $commandName -inotin $logging) { continue }
        $leaks = $false
        foreach ($element in @($command.CommandElements | Select-Object -Skip 1)) {
            foreach ($variable in @($element.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] }, $true))) {
                if ($variable.VariablePath.UserPath -match '(?i)token|bearer|secret|password|apikey|accesskey') { $leaks = $true }
            }
            foreach ($string in @($element.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))) {
                if ($string.Value -match '(?i)authorization:|\bbearer\s') { $leaks = $true }
            }
        }
        if ($leaks) { $findings.Add([pscustomobject]@{ Line = $command.Extent.StartLineNumber; Rule = "token written by $commandName (a log, an output or a file must never hold a token)" }) }
    }

    $requires = $tree.ScriptRequirements
    $floor = if ($null -ne $requires -and $null -ne $requires.RequiredPSVersion) { $requires.RequiredPSVersion } else { $null }
    foreach ($command in (& $named 'Test-Json')) {
        if ($null -eq $floor -or $floor -lt [version]'7.4') {
            $findings.Add([pscustomobject]@{ Line = $command.Extent.StartLineNumber; Rule = 'Test-Json in a file without #Requires -Version 7.4' })
        }
    }

    if ($fileName -imatch '\.Tests\.ps1\z' -or $Path -imatch 'provider-?suite') {
        foreach ($forbidden in @('Assert-MockCalled', 'Assert-VerifiableMock')) {
            foreach ($command in (& $named $forbidden)) { $findings.Add([pscustomobject]@{ Line = $command.Extent.StartLineNumber; Rule = "$forbidden (use Should -Invoke)" }) }
        }
        $mocks = @((& $named 'Mock') | ForEach-Object { [pscustomobject]@{ Ast = $_; Info = (Get-MockCallInfo -Command $_) } })
        foreach ($mock in @($mocks | Where-Object { $_.Info.Filtered })) {
            $safeDefault = @($mocks | Where-Object {
                    -not $_.Info.Filtered -and
                    [string]::Equals($_.Info.Command, $mock.Info.Command, [System.StringComparison]::OrdinalIgnoreCase) -and
                    [string]::Equals($_.Info.Module, $mock.Info.Module, [System.StringComparison]::OrdinalIgnoreCase) -and
                    $null -ne $_.Info.Body -and
                    @($_.Info.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.ThrowStatementAst] }, $true)).Count -gt 0
                })
            if ($safeDefault.Count -eq 0) {
                $findings.Add([pscustomobject]@{ Line = $mock.Ast.Extent.StartLineNumber; Rule = 'filtered Mock with no default Mock of the same command whose body throws' })
            }
        }
    }

    $findings.ToArray()
}

function Assert-NoForbiddenPatterns {
    <#
    .SYNOPSIS
        The pattern scan of every harness: fails when a PowerShell file holds a forbidden pattern.

    .DESCRIPTION
        Reads the syntax tree of each *.ps1 and *.psm1 file (a folder is searched recursively) and flags: Write-Host in a function of a
        script and anywhere in a module; an empty catch block; a token, bearer, secret, password or key variable, or an Authorization:
        or Bearer text, handed to a logging or file-writing command; a Test-Json call in a file without #Requires -Version 7.4; in every
        *.Tests.ps1 file and the provider suite, Assert-MockCalled and Assert-VerifiableMock, and a Mock with -ParameterFilter that has
        no default Mock of the same command (and module) whose body throws. It throws once with every finding as file:line and the rule, and never
        the text of the line. A path that does not exist, or a file that does not parse, is an error too.

    .PARAMETER Path
        Files and folders to scan.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Path)

    $files = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $Path) {
        if (-not (Test-Path -LiteralPath $entry)) { throw [System.IO.FileNotFoundException]::new('The path to scan does not exist.', $entry) }
        $item = Get-Item -LiteralPath $entry
        if ($item.PSIsContainer) {
            foreach ($file in @(Get-ChildItem -LiteralPath $item.FullName -Recurse -File | Where-Object { $_.Extension -in @('.ps1', '.psm1') } | Sort-Object -Property FullName)) { $files.Add($file.FullName) }
        }
        else { $files.Add($item.FullName) }
    }

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $files) {
        foreach ($finding in @(Get-ForbiddenPatternFinding -Path $file)) { $lines.Add(('{0}:{1}: {2}' -f $file, $finding.Line, $finding.Rule)) }
    }
    if ($lines.Count -gt 0) {
        throw [System.InvalidOperationException]::new("Forbidden patterns were found ($($lines.Count)):`n  " + ($lines -join "`n  "))
    }
}
