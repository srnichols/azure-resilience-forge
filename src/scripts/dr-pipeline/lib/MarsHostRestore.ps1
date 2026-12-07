#Requires -Version 5.1

<#
.SYNOPSIS
    Host-side half of mars-restore: restores files from a MARS recovery point into a staging folder on this Windows host, uploads them to a
    container of the twin's storage account with Microsoft Entra authentication, and removes its own staging folder.

.DESCRIPTION
    Windows PowerShell 5.1 subset: no ternary, null-coalescing or null-conditional operator and no pipeline chain. Three modes:

      Check    reads host facts only (Windows, not Server Core, the MARS agent, the recovery credential source) and changes nothing
      Restore  checks the host, acquires the recovery credential for an alternate machine and the passphrase on this host, restores with a non-overwriting recovery
               option into <StagingRoot>\<RunId>, uploads, counts, and removes the staging folder in finally
      Cleanup  removes <StagingRoot>\<RunId>: the documented manual script for a folder that a Restore could not remove

    The secrets never leave this host: the passphrase is read into a SecureString (from the secret URI with the identity of this host, or typed) and the recovery
    credential is an owner-supplied vault credential file used where it lies, or a PSCredential that the owner types. Neither is written, logged, sent as a
    parameter value or put on a command line. The result is one bounded JSON object without a secret: state, reason, recoveryPointTime, jobStartedAt, jobCompletedAt,
    uploadCompletedAt, fileCount, bytes, stagingPath, stagingRemoved and stagingRemaining.

    The only deletion code of this file is Remove-ConnectStaging. It trusts nothing its caller passes: the run id must match the shape that the drill driver
    generates, the root must be exactly the path that it names (fully qualified, no dot segment, no trailing separator, not a drive or share root, no reparse point),
    and it removes exactly <StagingRoot>\<RunId> without ever following a junction or symbolic link: a link is removed as itself with a non-recursive call. No recovery
    volume is mounted or left mounted, and no restore overwrites the original location. Restore and Cleanup run the whole guard, the reparse-point rules of
    Get-ConnectStagingLinkState included, before any file is made, written or removed: a root or a run folder that is a link ends the run first. Restore runs the
    link rules a second time right before it creates the folder, because the host facts and the passphrase take time.

.PARAMETER Mode
    Check, Restore or Cleanup.

.PARAMETER RunId
    The run id of the drill: dr-<yyyyMMdd>-<8 lower-case hex digits>, case-sensitive.

.PARAMETER StagingRoot
    The staging root; the default is the documented constant.

.PARAMETER Item
    Absolute source paths to restore (Restore).

.PARAMETER RecoveryPointTime
    The recovery point to restore, an ISO 8601 UTC time; empty means the newest (Restore).

.PARAMETER SourceMachine
    The machine whose backups are restored; a name other than this host makes it an alternate-machine recovery (Restore).

.PARAMETER StorageAccountName
    The twin's storage account (Restore).

.PARAMETER ContainerName
    The container that the provider created (Restore).

.PARAMETER SecretUri
    The Key Vault secret URI of the passphrase, read with the managed identity of this host; empty means that the owner types it (Restore).

.PARAMETER VaultFilePath
    A vault credential file that the owner placed on this host, for an alternate-machine recovery; only its path is used (Restore, Check).

.PARAMETER UseManagedIdentity
    Sign AzCopy in with the managed identity of this host (an Azure VM); without it AzCopy must already be signed in (Restore).
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidateSet('Check', 'Restore', 'Cleanup')]
    [string]$Mode,
    [string]$RunId,
    [string]$StagingRoot = 'C:\ProgramData\ForgeConnect\restore-staging',
    [string[]]$Item,
    [string]$RecoveryPointTime,
    [string]$SourceMachine,
    [string]$StorageAccountName,
    [string]$ContainerName,
    [string]$SecretUri,
    [string]$VaultFilePath,
    [switch]$UseManagedIdentity
)

$script:RunIdPattern = '^dr-[0-9]{8}-[0-9a-f]{8}\z'
$script:MaxRemaining = 1000
$script:CredentialMaxAgeDays = 10
# The api-version of the Key Vault data plane (Learn lists 2025-07-01 for Get Secret) and the identity endpoint's version are kept together here.
$script:KeyVaultApiVersion = '2025-07-01'
$script:IdentityApiVersion = '2018-02-01'
$script:ReasonToken = '^[a-z][a-z0-9-]{0,63}\z'

function New-ConnectStagingRefusal {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Reason)

    $exception = New-Object System.InvalidOperationException -ArgumentList ('staging-path-refused: ' + $Reason)
    New-Object System.Management.Automation.ErrorRecord -ArgumentList $exception, 'staging-path-refused', ([System.Management.Automation.ErrorCategory]::InvalidArgument), $null
}

function Get-ConnectStagingFolderOrReason {
    <#
    .SYNOPSIS
        The string-level rules of the guard: { Folder, Reason }. Reason is empty when the folder is exactly <StagingRoot>\<RunId>.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()][string]$StagingRoot,
        [AllowNull()][AllowEmptyString()][string]$RunId
    )

    $refuse = { param($why) New-Object psobject -Property @{ Folder = $null; Reason = $why } }
    # -cmatch and \z: -match ignores case, and $ would accept a trailing newline.
    if ([string]::IsNullOrEmpty($RunId) -or $RunId -cnotmatch $script:RunIdPattern) { return (& $refuse 'run-id-shape') }
    if ([string]::IsNullOrEmpty($StagingRoot)) { return (& $refuse 'root-empty') }
    if ($StagingRoot.StartsWith('\\?\') -or $StagingRoot.StartsWith('\\.\')) { return (& $refuse 'device-path') }
    if ($StagingRoot.EndsWith('\') -or $StagingRoot.EndsWith('/')) { return (& $refuse 'trailing-separator') }
    try {
        $full = [System.IO.Path]::GetFullPath($StagingRoot)
        $pathRoot = [System.IO.Path]::GetPathRoot($StagingRoot)
        $folder = $StagingRoot + '\' + $RunId
        $fullFolder = [System.IO.Path]::GetFullPath($folder)
    }
    catch { return (& $refuse 'path-unresolvable') }
    # GetFullPath returns an absolute, normalized path, so "unchanged" also proves "fully qualified" and "no dot segment".
    if ($full -cne $StagingRoot) { return (& $refuse 'root-not-normalized') }
    if ($pathRoot.TrimEnd('\') -ceq $StagingRoot) { return (& $refuse 'drive-or-share-root') }
    if ($fullFolder -cne $folder) { return (& $refuse 'folder-not-exact') }
    New-Object psobject -Property @{ Folder = $folder; Reason = '' }
}

function Get-ConnectStagingFolder {
    <#
    .SYNOPSIS
        <StagingRoot>\<RunId>, or a terminating error whose message starts staging-path-refused before any file operation.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][AllowEmptyString()][string]$StagingRoot,
        [AllowNull()][AllowEmptyString()][string]$RunId
    )

    $verdict = Get-ConnectStagingFolderOrReason -StagingRoot $StagingRoot -RunId $RunId
    if ($verdict.Reason.Length -gt 0) { throw (New-ConnectStagingRefusal -Reason $verdict.Reason) }
    $verdict.Folder
}

function Test-ConnectReparsePoint {
    <#
    .SYNOPSIS
        $true when the path itself has the ReparsePoint attribute (GetAttributes reads the link and never follows it), $false when it has not, $null when it is not there.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    try { $attributes = [System.IO.File]::GetAttributes($Path) }
    catch [System.IO.FileNotFoundException] { return $null }
    catch [System.IO.DirectoryNotFoundException] { return $null }
    (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
}

function Get-ConnectStagingLinkState {
    <#
    .SYNOPSIS
        The reparse-point rules of the guard: { rootLink, folderLink }, each $true, $false or $null (the path is not there), or a terminating error whose message starts
        staging-path-refused when the root or the folder is a junction or a symbolic link, or when the link state of either cannot be read. It creates, changes and removes nothing.

    .DESCRIPTION
        The one place of these rules. Restore calls it first, before it creates the staging folder, and the remover calls it first, before it walks the tree (so Cleanup runs it at
        its start too): a root or a run folder that is a link ends the run before any file is made, written or removed through it. The root is read first, and the folder only when
        the root is not a link.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$StagingRoot,
        [Parameter(Mandatory = $true)][string]$Folder
    )

    try {
        $rootLink = Test-ConnectReparsePoint -Path $StagingRoot
        $folderLink = $null
        if ($rootLink -ne $true) { $folderLink = Test-ConnectReparsePoint -Path $Folder }
    }
    catch { throw (New-ConnectStagingRefusal -Reason 'path-unresolvable') }
    if ($rootLink -eq $true) { throw (New-ConnectStagingRefusal -Reason 'root-is-reparse-point') }
    if ($folderLink -eq $true) { throw (New-ConnectStagingRefusal -Reason 'folder-is-reparse-point') }
    New-Object psobject -Property @{ rootLink = $rootLink; folderLink = $folderLink }
}

function Get-ConnectStagingListing {
    <#
    .SYNOPSIS
        The listing of the tree under the folder: the one place of the remover that lists it. Get-ChildItem -Recurse -Force lists a junction or a symbolic link and, on the
        builds that were measured, does not descend into it; the remover does not rely on that (see Get-ConnectStagingWorkList).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Folder)

    @(Get-ChildItem -LiteralPath $Folder -Recurse -Force -ErrorAction SilentlyContinue)
}

function Get-ConnectStagingWorkList {
    <#
    .SYNOPSIS
        The paths that the remover handles, deepest first, from a listing of the tree: every entry whose path lies under a listed reparse point is dropped, so the target
        of a link is never touched, even on a build whose listing descends into a link. Pure: it reads nothing from the disk.
    #>
    [CmdletBinding()]
    param([AllowNull()][object[]]$Listing)

    $linkPath = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($Listing | Where-Object { $null -ne $_ })) {
        if (($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { $linkPath.Add($entry.FullName) }
    }
    $work = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($Listing | Where-Object { $null -ne $_ })) {
        $underLink = $false
        foreach ($link in $linkPath) {
            if ($entry.FullName.StartsWith($link + '\', [System.StringComparison]::OrdinalIgnoreCase)) { $underLink = $true }
        }
        if (-not $underLink) { $work.Add($entry.FullName) }
    }
    , @($work | Sort-Object -Property @{ Expression = { $_.Split('\').Count }; Descending = $true })
}

function Test-ConnectBelowLink {
    <#
    .SYNOPSIS
        Whether a directory between the folder and the path has become a reparse point since the listing was made: then the path resolves through a link and is left alone.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Folder
    )

    $parent = [System.IO.Path]::GetDirectoryName($Path)
    while (-not [string]::IsNullOrEmpty($parent) -and $parent.Length -gt $Folder.Length) {
        if ((Test-ConnectReparsePoint -Path $parent) -eq $true) { return $true }
        $parent = [System.IO.Path]::GetDirectoryName($parent)
    }
    $false
}

function Remove-ConnectStaging {
    <#
    .SYNOPSIS
        The one deletion code of this file: removes exactly <StagingRoot>\<RunId>, entry by entry, and never follows a reparse point.

    .DESCRIPTION
        Guard first, before any file operation: a run id or a root that fails it, a reparse point on the folder or on the root (Get-ConnectStagingLinkState, the same rules that Restore
        runs before it creates the folder), and any exception while a path is resolved are refused with a terminating error whose message starts staging-path-refused. A folder
        that is not there counts as removed. The walk lists the
        tree with Get-ChildItem -Recurse -Force (the one place where a recursive argument appears), drops every entry whose path lies under a listed reparse point
        (so a link's target is never touched, even on a build that descends into a link), and handles the rest deepest first, reading the attributes of each entry again
        right before it is removed. A reparse point, to a directory or a file, dangling or looping, is removed as itself with the non-recursive [System.IO.Directory]::Delete($path)
        or [System.IO.File]::Delete($path). A plain file (read-only cleared first) goes with [System.IO.File]::Delete, a plain directory, once empty, with
        [System.IO.Directory]::Delete($path, $false), and the folder last. An error on one entry is counted and the pass goes on. Under -WhatIf the guard and the walk run and
        nothing is deleted. Returns { stagingPath, stagingRemoved, stagingRemaining, errors }: removed is true only when the folder no longer exists; remaining counts the
        entries still under it (at most 1000, at least 1 while the folder exists).
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [AllowNull()][AllowEmptyString()][string]$StagingRoot,
        [AllowNull()][AllowEmptyString()][string]$RunId
    )

    $folder = Get-ConnectStagingFolder -StagingRoot $StagingRoot -RunId $RunId
    $link = Get-ConnectStagingLinkState -StagingRoot $StagingRoot -Folder $folder
    if ($null -eq $link.rootLink -or $null -eq $link.folderLink) {
        return (New-Object psobject -Property @{ stagingPath = $folder; stagingRemoved = $true; stagingRemaining = 0; errors = 0 })
    }

    $listing = Get-ConnectStagingListing -Folder $folder
    $ordered = Get-ConnectStagingWorkList -Listing $listing

    $errors = 0
    foreach ($path in $ordered) {
        try {
            try { $attributes = [System.IO.File]::GetAttributes($path) }
            catch [System.IO.FileNotFoundException] { continue }
            catch [System.IO.DirectoryNotFoundException] { continue }
            if (Test-ConnectBelowLink -Path $path -Folder $folder) { $errors = $errors + 1; continue }
            if (-not $PSCmdlet.ShouldProcess($path, 'Remove the staging entry')) { continue }
            if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                if (($attributes -band [System.IO.FileAttributes]::Directory) -ne 0) { [System.IO.Directory]::Delete($path) }
                else { [System.IO.File]::Delete($path) }
            }
            elseif (($attributes -band [System.IO.FileAttributes]::Directory) -ne 0) {
                [System.IO.File]::SetAttributes($path, [System.IO.FileAttributes]::Directory)
                [System.IO.Directory]::Delete($path, $false)
            }
            else {
                [System.IO.File]::SetAttributes($path, [System.IO.FileAttributes]::Normal)
                [System.IO.File]::Delete($path)
            }
        }
        catch { $errors = $errors + 1 }
    }

    $remaining = 0
    try {
        $current = Test-ConnectReparsePoint -Path $folder
        if ($current -eq $true) { throw (New-ConnectStagingRefusal -Reason 'folder-is-reparse-point') }
        if ($null -ne $current -and $PSCmdlet.ShouldProcess($folder, 'Remove the staging folder')) {
            [System.IO.File]::SetAttributes($folder, [System.IO.FileAttributes]::Directory)
            [System.IO.Directory]::Delete($folder, $false)
        }
    }
    catch { $errors = $errors + 1 }
    $present = $null -ne (Test-ConnectReparsePoint -Path $folder)
    if ($present) {
        $left = @(Get-ConnectStagingListing -Folder $folder).Count
        $remaining = [Math]::Min([Math]::Max($left, 1), $script:MaxRemaining)
    }
    New-Object psobject -Property @{ stagingPath = $folder; stagingRemoved = (-not $present); stagingRemaining = $remaining; errors = $errors }
}

function Get-ConnectIsoUtc {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Time)

    if ($null -eq $Time) { return $null }
    ([datetime]$Time).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function New-ConnectHostResult {
    <#
    .SYNOPSIS
        The bounded, secret-free host result. Only these members, only tokens and numbers and the staging path.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Mode,
        [Parameter(Mandatory = $true)][string]$State,
        [string]$Reason = '',
        [string]$StagingPath
    )

    [ordered]@{
        mode              = $Mode
        state             = $State
        reason            = $Reason
        recoveryPointTime = $null
        jobStartedAt      = $null
        jobCompletedAt    = $null
        uploadCompletedAt = $null
        fileCount         = $null
        bytes             = $null
        stagingPath       = $StagingPath
        stagingRemoved    = $null
        stagingRemaining  = $null
    }
}

function Get-ConnectHostFact {
    <#
    .SYNOPSIS
        Read-only facts of this host: Windows, Server Core, the MARS agent. unverified: the agent is found by the module MSOnlineBackup and the service OBEngine
        (Learn names both for the agent and for MABS but does not say whether OBEngine is a registered or a display name).
    #>
    [CmdletBinding()]
    param()

    $windows = ($env:OS -eq 'Windows_NT')
    $serverCore = $false
    $agentVersion = $null
    $agentPresent = $false
    if ($windows) {
        try {
            $installation = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name InstallationType -ErrorAction Stop).InstallationType
            $serverCore = ([string]::Equals($installation, 'Server Core', [System.StringComparison]::OrdinalIgnoreCase))
        }
        catch { $serverCore = $false }
        $module = Get-Module -ListAvailable -Name MSOnlineBackup | Select-Object -First 1
        if ($null -ne $module) { $agentPresent = $true; $agentVersion = $module.Version.ToString() }
    }
    New-Object psobject -Property @{ windows = $windows; serverCore = $serverCore; agentPresent = $agentPresent; agentVersion = $agentVersion }
}

function Get-ConnectCredentialSource {
    <#
    .SYNOPSIS
        Which recovery credential source this host has: a vault credential file that exists, is readable and is not older than 10 days, an interactive session in which the
        owner can type a PSCredential, or none. It reports presence only and never reads the content of the file.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$VaultFilePath)

    $source = 'none'
    $ageDays = $null
    if (-not [string]::IsNullOrEmpty($VaultFilePath) -and [System.IO.File]::Exists($VaultFilePath)) {
        $info = New-Object System.IO.FileInfo -ArgumentList $VaultFilePath
        $ageDays = [int][Math]::Floor(([datetime]::UtcNow - $info.LastWriteTimeUtc).TotalDays)
        if ($ageDays -le $script:CredentialMaxAgeDays) { $source = 'file' }
    }
    if ($source -eq 'none' -and [System.Environment]::UserInteractive) { $source = 'interactive' }
    New-Object psobject -Property @{ source = $source; fileAgeDays = $ageDays }
}

function Get-ConnectPassphrase {
    <#
    .SYNOPSIS
        The passphrase as a SecureString: read from the secret URI with the managed identity of this host, or typed by the owner when no URI is given. It is never written.
    #>
    [CmdletBinding()]
    [OutputType([System.Security.SecureString])]
    param([AllowNull()][AllowEmptyString()][string]$SecretUri)

    if ([string]::IsNullOrEmpty($SecretUri)) { return (Read-Host -AsSecureString -Prompt 'MARS passphrase') }
    $tokenUri = 'http://169.254.169.254/metadata/identity/oauth2/token?api-version=' + $script:IdentityApiVersion + '&resource=https%3A%2F%2Fvault.azure.net'
    $answer = Invoke-RestMethod -Method Get -Uri $tokenUri -Headers @{ Metadata = 'true' } -TimeoutSec 20
    $secret = Invoke-RestMethod -Method Get -Uri ($SecretUri + '?api-version=' + $script:KeyVaultApiVersion) -Headers @{ Authorization = ('Bearer ' + $answer.access_token) } -TimeoutSec 30
    $secure = New-Object System.Security.SecureString
    foreach ($character in ([string]$secret.value).ToCharArray()) { $secure.AppendChar($character) }
    $secure.MakeReadOnly()
    $secure
}

function Test-ConnectRecoveryMounted {
    <#
    .SYNOPSIS
        Whether a MARS recovery volume is mounted on this host. unverified: no Learn page names a cmdlet or a marker for the mounted recovery volume of an Instant
        Restore, so this answers from the volumes that carry the agent's recovery label.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()

    $mounted = @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.FileSystemLabel -like 'Microsoft Azure Backup*' })
    $mounted.Count -gt 0
}

function Invoke-ConnectRecovery {
    <#
    .SYNOPSIS
        Restores the items of one recovery point into the staging folder with a non-overwriting recovery option and Start-OBRecovery. Never mounts a recovery volume and
        never restores to the original location. unverified: the parameter set of Start-OBRecovery, the PointInTime member of a recovery point and which object the
        credential of an alternate-machine recovery is.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string[]]$Item,
        [AllowNull()][AllowEmptyString()][string]$RecoveryPointTime,
        [Parameter(Mandatory = $true)][string]$Destination,
        [Parameter(Mandatory = $true)][System.Security.SecureString]$Passphrase,
        [AllowNull()][AllowEmptyString()][string]$VaultFilePath,
        [switch]$Alternate
    )

    Import-Module MSOnlineBackup -ErrorAction Stop
    $server = $null
    if ($Alternate -and -not [string]::IsNullOrEmpty($VaultFilePath)) { $server = Get-OBAlternateBackupServer -VaultCredentials $VaultFilePath }
    $source = $(if ($null -ne $server) { Get-OBRecoverableSource -Server $server } else { Get-OBRecoverableSource })
    $firstSource = @($source)[0]
    $points = @(Get-OBRecoverableItem -Source $firstSource | Sort-Object -Property PointInTime -Descending)
    if ($points.Count -eq 0) { throw 'recovery-point-not-found' }
    $point = $points[0]
    if (-not [string]::IsNullOrEmpty($RecoveryPointTime)) {
        $wanted = [datetime]::Parse($RecoveryPointTime, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
        $match = @($points | Where-Object { ([datetime]$_.PointInTime).ToUniversalTime() -eq $wanted })
        if ($match.Count -eq 0) { throw 'recovery-point-not-found' }
        $point = $match[0]
    }
    $started = [datetime]::UtcNow
    $contents = @(Get-OBRecoverableItem -RecoverableItem $point)
    foreach ($path in $Item) {
        $candidate = @($contents | Where-Object { $_.ItemNameFriendly -like ($path + '*') })
        if ($candidate.Count -eq 0) { throw 'recovery-item-not-found' }
        $option = New-OBRecoveryOption -DestinationPath $Destination -OverwriteType Skip
        $null = Start-OBRecovery -RecoverableItem $candidate[0] -RecoveryOption $option -EncryptionPassphrase $Passphrase
    }
    New-Object psobject -Property @{ startedAt = $started; completedAt = [datetime]::UtcNow }
}

function Send-ConnectStaging {
    <#
    .SYNOPSIS
        Uploads the staging folder to the container with AzCopy and Microsoft Entra authentication: no SAS and no account key, ever.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Folder,
        [Parameter(Mandatory = $true)][string]$Account,
        [Parameter(Mandatory = $true)][string]$Container,
        [switch]$UseManagedIdentity
    )

    if ($UseManagedIdentity -and [string]::IsNullOrEmpty($env:AZCOPY_AUTO_LOGIN_TYPE)) { $env:AZCOPY_AUTO_LOGIN_TYPE = 'MSI' }
    $target = 'https://' + $Account + '.blob.core.windows.net/' + $Container
    & azcopy copy ($Folder + '\*') $target --recursive --output-level essential
    if ($LASTEXITCODE -ne 0) { throw 'upload-failed' }
}

function Get-ConnectStagingStat {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Folder)

    $files = @(Get-ChildItem -LiteralPath $Folder -Recurse -Force -File -ErrorAction SilentlyContinue | Where-Object { ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0 })
    $bytes = 0
    foreach ($file in $files) { $bytes = $bytes + $file.Length }
    New-Object psobject -Property @{ count = $files.Count; bytes = [long]$bytes }
}

function Get-ConnectFailureReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory = $true)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    # Only a message that is itself one of the fixed tokens of this file is kept; anything else is a generic failure, never the text of an error.
    $message = [string]$ErrorRecord.Exception.Message
    if ($message -cmatch $script:ReasonToken) { return $message }
    'restore-failed'
}

function Invoke-ConnectHostCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RunId,
        [Parameter(Mandatory = $true)][string]$StagingRoot,
        [AllowNull()][AllowEmptyString()][string]$VaultFilePath
    )

    $folder = Get-ConnectStagingFolder -StagingRoot $StagingRoot -RunId $RunId
    $fact = Get-ConnectHostFact
    $credential = Get-ConnectCredentialSource -VaultFilePath $VaultFilePath
    $result = New-ConnectHostResult -Mode 'Check' -State 'ok' -StagingPath $folder
    $reason = ''
    if (-not $fact.windows) { $reason = 'os' }
    elseif ($fact.serverCore -or -not $fact.agentPresent) { $reason = 'restore-host' }
    if ($reason.Length -gt 0) { $result['state'] = 'unavailable'; $result['reason'] = $reason }
    $result['windows'] = [bool]$fact.windows
    $result['serverCore'] = [bool]$fact.serverCore
    $result['agentPresent'] = [bool]$fact.agentPresent
    $result['agentVersion'] = $fact.agentVersion
    $result['credentialSource'] = $credential.source
    $result['credentialFileAgeDays'] = $credential.fileAgeDays
    $result
}

function Invoke-ConnectHostCleanup {
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$RunId,
        [Parameter(Mandatory = $true)][string]$StagingRoot
    )

    $removal = Remove-ConnectStaging -StagingRoot $StagingRoot -RunId $RunId
    $state = $(if ($removal.stagingRemoved) { 'completed' } else { 'failed' })
    $result = New-ConnectHostResult -Mode 'Cleanup' -State $state -Reason $(if ($removal.stagingRemoved) { '' } else { 'staging-not-removed' }) -StagingPath $removal.stagingPath
    $result['stagingRemoved'] = [bool]$removal.stagingRemoved
    $result['stagingRemaining'] = [int]$removal.stagingRemaining
    $result
}

function Invoke-ConnectHostRestore {
    <#
    .SYNOPSIS
        The Restore mode. The guard runs first, in every case, the link rules included (Get-ConnectStagingLinkState): a root or a run folder that is a junction or a symbolic link
        ends the run with staging-path-refused before the host facts are read and before anything is created, so nothing is written through a link. The link rules run a second time
        right before the staging folder is created (the host facts and the passphrase take time), and a refusal of either is a terminating error and never a result. Nothing is
        created before the host facts and the credential have been checked.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$RunId,
        [Parameter(Mandatory = $true)][string]$StagingRoot,
        [string[]]$Item,
        [AllowNull()][AllowEmptyString()][string]$RecoveryPointTime,
        [AllowNull()][AllowEmptyString()][string]$SourceMachine,
        [AllowNull()][AllowEmptyString()][string]$StorageAccountName,
        [AllowNull()][AllowEmptyString()][string]$ContainerName,
        [AllowNull()][AllowEmptyString()][string]$SecretUri,
        [AllowNull()][AllowEmptyString()][string]$VaultFilePath,
        [switch]$UseManagedIdentity
    )

    $folder = Get-ConnectStagingFolder -StagingRoot $StagingRoot -RunId $RunId
    $null = Get-ConnectStagingLinkState -StagingRoot $StagingRoot -Folder $folder
    $result = New-ConnectHostResult -Mode 'Restore' -State 'failed' -Reason 'restore-failed' -StagingPath $folder
    $result['recoveryPointTime'] = $RecoveryPointTime
    if ($WhatIfPreference) {
        $result['state'] = 'whatif'
        $result['reason'] = 'whatif'
        return $result
    }
    $created = $false
    try {
        $fact = Get-ConnectHostFact
        if (-not $fact.windows -or $fact.serverCore -or -not $fact.agentPresent) { $result['state'] = 'unavailable'; $result['reason'] = 'restore-host'; return $result }
        $alternate = (-not [string]::IsNullOrEmpty($SourceMachine) -and -not [string]::Equals($SourceMachine, $env:COMPUTERNAME, [System.StringComparison]::OrdinalIgnoreCase))
        if ($alternate) {
            $credential = Get-ConnectCredentialSource -VaultFilePath $VaultFilePath
            if ($credential.source -eq 'none') { $result['state'] = 'unavailable'; $result['reason'] = 'credential-unavailable'; return $result }
        }
        if (Test-ConnectRecoveryMounted) { $result['reason'] = 'recovery-mounted'; return $result }
        if ($null -eq $Item -or $Item.Count -eq 0 -or [string]::IsNullOrEmpty($StorageAccountName) -or [string]::IsNullOrEmpty($ContainerName)) { $result['reason'] = 'restore-options'; return $result }
        $passphrase = Get-ConnectPassphrase -SecretUri $SecretUri
        # The host facts and the passphrase take time: the link rules run again right before the folder is made, so a root or a folder that became a link meanwhile ends the run.
        $null = Get-ConnectStagingLinkState -StagingRoot $StagingRoot -Folder $folder
        $null = [System.IO.Directory]::CreateDirectory($folder)
        $created = $true
        $job = Invoke-ConnectRecovery -Item $Item -RecoveryPointTime $RecoveryPointTime -Destination $folder -Passphrase $passphrase -VaultFilePath $VaultFilePath -Alternate:$alternate
        $result['jobStartedAt'] = Get-ConnectIsoUtc -Time $job.startedAt
        $result['jobCompletedAt'] = Get-ConnectIsoUtc -Time $job.completedAt
        Send-ConnectStaging -Folder $folder -Account $StorageAccountName -Container $ContainerName -UseManagedIdentity:$UseManagedIdentity
        $result['uploadCompletedAt'] = Get-ConnectIsoUtc -Time ([datetime]::UtcNow)
        $stat = Get-ConnectStagingStat -Folder $folder
        $result['fileCount'] = [int]$stat.count
        $result['bytes'] = [long]$stat.bytes
        $result['state'] = 'completed'
        $result['reason'] = ''
    }
    catch {
        # A refusal of the guard is never turned into a result: it ends the run, and nothing was created before it.
        if ($_.FullyQualifiedErrorId -ceq 'staging-path-refused') { throw }
        $result['state'] = 'failed'
        $result['reason'] = Get-ConnectFailureReason -ErrorRecord $_
    }
    finally {
        $result['stagingRemoved'] = $false
        $result['stagingRemaining'] = $null
        if ($created) {
            try {
                $removal = Remove-ConnectStaging -StagingRoot $StagingRoot -RunId $RunId
                $result['stagingRemoved'] = [bool]$removal.stagingRemoved
                $result['stagingRemaining'] = [int]$removal.stagingRemaining
            }
            catch { $result['stagingRemoved'] = $false }
        }
        else {
            $result['stagingRemoved'] = $true
            $result['stagingRemaining'] = 0
        }
    }
    $result
}

if ($MyInvocation.InvocationName -ceq '.') { return }

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrEmpty($Mode)) { throw (New-ConnectStagingRefusal -Reason 'mode-missing') }
$output = $null
switch ($Mode) {
    'Check' { $output = Invoke-ConnectHostCheck -RunId $RunId -StagingRoot $StagingRoot -VaultFilePath $VaultFilePath }
    'Cleanup' { $output = Invoke-ConnectHostCleanup -RunId $RunId -StagingRoot $StagingRoot }
    'Restore' {
        $output = Invoke-ConnectHostRestore -RunId $RunId -StagingRoot $StagingRoot -Item $Item -RecoveryPointTime $RecoveryPointTime -SourceMachine $SourceMachine `
            -StorageAccountName $StorageAccountName -ContainerName $ContainerName -SecretUri $SecretUri -VaultFilePath $VaultFilePath -UseManagedIdentity:$UseManagedIdentity
    }
}
Write-Output (ConvertTo-Json -InputObject $output -Compress)
