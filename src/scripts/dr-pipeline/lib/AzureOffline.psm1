#Requires -Version 7.4

<#
.SYNOPSIS
    Keeps a plan from reaching Azure when it has no real subscription, in two layers that fail closed.

.DESCRIPTION
    A plan script (Get-StagePlan.ps1, Get-ScanPlan.ps1) calls the -Preflight of every module that a profile switches on, and the preflight
    of a module may read Azure with the signed-in Azure CLI. With the placeholder subscription such a read can only find nothing, but it
    still reaches Azure Resource Manager with the identity of the user who is signed in. A plan that has no real subscription is therefore
    made offline:

    1. The switch. Enter-AzureOffline sets the environment variable FORGE_AZURE_OFFLINE to 1. Invoke-ScanAzRest of ScanEngine.Common, the wrapper of az rest that
       the modules call Azure through, reads that variable after it has checked its arguments (with a function of its own, because many tests copy
       ScanEngine.Common into a tree of their own and it must not import a new module), and when it is 1 the door throws the error
       of a CLI that is not signed in (ScanAzRestFailed, exit code 1, no status) without starting az. A module therefore reports what it
       reports on a machine that has no signed-in CLI, and the rows of a plan keep their reasons. The switch is an environment variable and
       not a variable of a module, so that a second copy of a module, or a child process, sees it too.
    2. The guard. Enter-AzureOffline also puts an az that refuses first on PATH and points AZURE_CONFIG_DIR at a new empty folder, so that a
       call to az that does not go through the door fails as well, and an az that is found by another way has no login to use.
       A function named az that a test defines in the session is not touched.

    Exit-AzureOffline restores the PATH, AZURE_CONFIG_DIR and FORGE_AZURE_OFFLINE that Enter-AzureOffline found and removes the folder it made.
    A caller pairs them in try and finally. Nested calls restore in the reverse order. Neither looks at -WhatIf, which a plan inherits when Invoke-DrDrill.ps1
    prints it under -WhatIf: the folder is made and removed with .NET, and not with a cmdlet that would do nothing then.

    Test-PlaceholderSubscription decides when a plan is offline: it is unless the subscription is a GUID other than the all-zero one, so an
    empty value, a value that is not a GUID and the all-zero GUID in any spelling are all placeholders. To let a plan read Azure, give it a real
    -SubscriptionId. This is not a sandbox: a module that reaches the network without az, and without the door, is not stopped here. A child process
    inherits the switch, the PATH and AZURE_CONFIG_DIR of the guard; a process that is started with an environment of its own does not.

    The module keeps no state, and is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:OfflineVariable = 'FORGE_AZURE_OFFLINE'
$script:ConfigVariable = 'AZURE_CONFIG_DIR'
$script:RefusalText = 'az is refused: this run is offline because its subscription is a placeholder. Give a real -SubscriptionId to let a plan read Azure.'

function Test-PlaceholderSubscription {
    <#
    .SYNOPSIS
        Whether a subscription id is a placeholder, so that a plan made with it is offline.

    .DESCRIPTION
        True for a value that is empty or blank, that is not a GUID, or that is the all-zero GUID in any spelling the GUID parser reads (with or
        without dashes, braces or spaces around). False only for any other GUID, in any letter case.

    .PARAMETER SubscriptionId
        The value that a plan was given, or its default.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$SubscriptionId)

    if ([string]::IsNullOrWhiteSpace($SubscriptionId)) { return $true }
    $parsed = [guid]::Empty
    if (-not [guid]::TryParse($SubscriptionId.Trim(), [ref]$parsed)) { return $true }
    $parsed -eq [guid]::Empty
}

function Set-EnvironmentValue {
    # An unset variable stays unset: PowerShell hands $null to a string parameter of a .NET method as '', which would leave a defined, empty variable behind, so [NullString] is passed.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It sets a variable of this process and nothing else.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [AllowNull()][object]$Value
    )

    if ($null -eq $Value) { [System.Environment]::SetEnvironmentVariable($Name, [NullString]::Value) }
    else { [System.Environment]::SetEnvironmentVariable($Name, [string]$Value) }
}

function Write-RefusingAz {
    # An az that prints the refusal and exits 1: az.cmd on Windows, a shell script elsewhere.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It writes a file in a folder that Enter-AzureOffline has just made.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Folder)

    $utf8 = [System.Text.UTF8Encoding]::new($false)
    if ($IsWindows) {
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($Folder, 'az.cmd'), "@echo off`r`necho $($script:RefusalText) 1>&2`r`nexit /b 1`r`n", $utf8)
    }
    else {
        $path = [System.IO.Path]::Combine($Folder, 'az')
        [System.IO.File]::WriteAllText($path, "#!/bin/sh`necho `"$($script:RefusalText)`" >&2`nexit 1`n", $utf8)
        [System.IO.File]::SetUnixFileMode($path, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute, GroupRead, GroupExecute, OtherRead, OtherExecute')
    }
}

function Clear-AzureOfflineFolder {
    # Removes the folder that Enter-AzureOffline made. A plan runs under -WhatIf too (Invoke-DrDrill.ps1 prints it then), and a cmdlet would inherit that and do nothing, so .NET does it.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    if (-not [System.IO.Directory]::Exists($Path)) { return }
    try { [System.IO.Directory]::Delete($Path, $true) }
    catch { Write-Verbose "The folder '$Path' of the offline guard could not be removed: $($_.Exception.Message)" }
}

function Enter-AzureOffline {
    <#
    .SYNOPSIS
        Makes this process offline for Azure: the switch of the door, an az that refuses, and an empty configuration folder for az.

    .DESCRIPTION
        Makes a folder under the temporary folder, writes the refusing az in it, and then, with nothing left that can fail, sets FORGE_AZURE_OFFLINE
        to 1, puts the folder first on PATH and points AZURE_CONFIG_DIR at an empty folder inside it. When the folder cannot be made or written it
        throws and changes nothing: a plan that cannot be made offline is not made.

    .OUTPUTS
        The state to give to Exit-AzureOffline.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $root = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), 'forge-azure-offline-' + [guid]::NewGuid().ToString('N'))
    $binFolder = [System.IO.Path]::Combine($root, 'bin')
    $configFolder = [System.IO.Path]::Combine($root, 'config')
    try {
        $null = [System.IO.Directory]::CreateDirectory($binFolder)
        $null = [System.IO.Directory]::CreateDirectory($configFolder)
        Write-RefusingAz -Folder $binFolder
    }
    catch {
        Clear-AzureOfflineFolder -Path $root
        throw
    }

    $state = [pscustomobject][ordered]@{
        Root         = $root
        PathValue    = [System.Environment]::GetEnvironmentVariable('PATH')
        ConfigValue  = [System.Environment]::GetEnvironmentVariable($script:ConfigVariable)
        OfflineValue = [System.Environment]::GetEnvironmentVariable($script:OfflineVariable)
    }
    Set-EnvironmentValue -Name $script:OfflineVariable -Value '1'
    Set-EnvironmentValue -Name $script:ConfigVariable -Value $configFolder
    Set-EnvironmentValue -Name 'PATH' -Value ($binFolder + [System.IO.Path]::PathSeparator + $state.PathValue)
    $state
}

function Exit-AzureOffline {
    <#
    .SYNOPSIS
        Restores what Enter-AzureOffline found and removes its folder. It can be called again with the same state without harm.

    .PARAMETER State
        What Enter-AzureOffline returned.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    Set-EnvironmentValue -Name 'PATH' -Value $State.PathValue
    Set-EnvironmentValue -Name $script:ConfigVariable -Value $State.ConfigValue
    Set-EnvironmentValue -Name $script:OfflineVariable -Value $State.OfflineValue
    Clear-AzureOfflineFolder -Path $State.Root
}

Export-ModuleMember -Function Test-PlaceholderSubscription, Enter-AzureOffline, Exit-AzureOffline
