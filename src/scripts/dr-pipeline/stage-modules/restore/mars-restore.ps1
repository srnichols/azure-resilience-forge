#Requires -Version 7.4

<#
.SYNOPSIS
    The mars-restore provider: restores files that the MARS agent backed up into a vault that the customer owns, through a restore host that the customer
    provides, into a staging container of the twin's storage account.

.DESCRIPTION
    Invoke-RestoreProvider runs this script twice: first with -Preflight, which answers { checks[] } and creates nothing, then for the restore, which answers one restore-provider result.
    The reads, the host transport and the shapes are MarsRestore.psm1. This script keeps the order of the work and owns the try and the finally:

      1. the run id, the options and the source vault are checked and the recovery point is chosen (reads only);
      2. the container metadata is what Get-ForgeRunTag and ConvertTo-ContainerMetadata return (this group holds no name and no mapping), and every key is
         checked with Assert-ContainerMetadataName before anything is written;
      3. the cleanup ref of the container is recorded BEFORE the creation call, so that a call that times out after it made the container is still cleaned;
      4. an azure-vm host gets its roles for the length of the call (Invoke-WithRestoreRole, revoked in finally) and runs the host script through the Run Command action;
         an operator host takes two calls with the same run id: the first creates the container and names the host command, the second adopts the container and reads
         options.hostResultPath;
      5. a call that completes keeps its container ref in cleanupRefs for the later stages and the end-of-drill cleanup; a call that does not complete returns a failure
         and its finally calls Invoke-RestoreCleanup for every ref that the call created.

    The staging folder on the restore host is never a cleanup ref: the host script removes it, or the operator does, and the provider reports it as a finding.
    This file holds no deletion of its own: the only deletes are the host script's Remove-ConnectStaging and the cleanup handler's Invoke-CleanupDelete.

.PARAMETER Context
    The restore context of the stage.

.PARAMETER Options
    spec.restore.options: sourceVaultId, sourceMachine, restoreHost, recoveryPoint, items, targetStorageAccountId, passphraseSecretUri, vaultCredentialPath, hostResultPath,
    timeoutMinutes.

.PARAMETER Preflight
    Answer { checks[] } and create nothing.
#>
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A command that is already visible (the executor's own session state, or a test that mocks it) is used as it is; only a missing one is imported, by an absolute path.
$libRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..' 'lib'))
foreach ($dependency in @(
        @{ Command = 'Invoke-ScanAzRest'; Module = 'ScanEngine.Common' }
        @{ Command = 'Resolve-MarsRestoreSource'; Module = 'MarsRestore' }
        @{ Command = 'Add-RestoreCleanupRef'; Module = 'RestoreProvider' }
        @{ Command = 'Invoke-WithRestoreRole'; Module = 'RestoreRole' }
        @{ Command = 'Get-ForgeRunTag'; Module = 'ForgeRunTag' }
        @{ Command = 'Get-ConnectProtectedResourceId'; Module = 'ConnectCommon' }
    )) {
    if ($null -eq (Get-Command -Name $dependency.Command -ErrorAction SilentlyContinue)) {
        Import-Module (Join-Path $libRoot ($dependency.Module + '.psm1')) -ErrorAction Stop
    }
}

$script:StorageRole = 'Storage Blob Data Contributor'
$script:SecretRole = 'Key Vault Secrets User'
$script:ContainerKind = 'connect-staging-container'
# The closed list of typed errors whose name may appear in a failure detail; anything else is named only as an unexpected error, so that a message never travels.
$script:KnownError = [string[]]@('ScanAzRestFailed', 'ScanAzRestRefused', 'ScanDeadlineExceeded', 'ProtectedResourceWriteError', 'ContainerMetadataNameInvalid', 'RestoreRoleRevokeError',
    'RestoreRoleInvalid', 'RestoreRolePrivileged', 'RestoreRoleScopeInvalid', 'MarsHostResultInvalid', 'ConnectConfigError', 'ConnectSecretError')

function New-MarsStop {
    <#
    .SYNOPSIS
        The error that ends a call on purpose: its TargetObject holds the failure reason (a token) and the bounded detail.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Detail)

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('The restore stopped.'), 'MarsRestoreStop', [System.Management.Automation.ErrorCategory]::InvalidOperation, [pscustomobject]@{ Reason = $Reason; Detail = $Detail })
}

function ConvertTo-MarsFailure {
    <#
    .SYNOPSIS
        The failure { reason, detail } of an error. The detail never holds the message of an error: a stop carries its own fixed text and any other error is named by its type.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if ($ErrorRecord.FullyQualifiedErrorId -ceq 'MarsRestoreStop' -and $ErrorRecord.TargetObject -is [pscustomobject]) {
        return [pscustomobject][ordered]@{ reason = [string]$ErrorRecord.TargetObject.Reason; detail = (ConvertTo-ConnectBoundedText -Text ([string]$ErrorRecord.TargetObject.Detail) -MaxChars 600) }
    }
    $typeName = $ErrorRecord.Exception.GetType().Name
    $name = $(if ($script:KnownError -ccontains $typeName) { $typeName } elseif ($script:KnownError -ccontains $ErrorRecord.FullyQualifiedErrorId) { $ErrorRecord.FullyQualifiedErrorId } else { 'unexpected-error' })
    $reason = switch -CaseSensitive ($name) {
        'ScanDeadlineExceeded' { 'timeout' }
        'ProtectedResourceWriteError' { 'target-group' }
        { $_ -cin @('RestoreRoleRevokeError', 'RestoreRoleInvalid', 'RestoreRolePrivileged', 'RestoreRoleScopeInvalid') } { 'role' }
        default { 'engine-error' }
    }
    $status = ''
    if ($name -ceq 'ScanAzRestFailed' -and $null -ne $ErrorRecord.Exception.PSObject.Properties['StatusCode']) { $status = ' (status {0})' -f ([string]$ErrorRecord.Exception.StatusCode -creplace '[^0-9a-z]', '') }
    [pscustomobject][ordered]@{ reason = $reason; detail = (ConvertTo-ConnectBoundedText -Text ('The call stopped on {0}{1}.' -f $name, $status) -MaxChars 300) }
}

function Get-ContextTtl {
    <#
    .SYNOPSIS
        The TTL in minutes recorded on the context (Context.Extension.TtlMinutes), or a stop when the context holds none.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $extension = $Context.PSObject.Properties['Extension']
    $ttl = $(if ($null -ne $extension -and $null -ne $extension.Value -and $null -ne $extension.Value.PSObject.Properties['TtlMinutes']) { $extension.Value.TtlMinutes } else { $null })
    if ($ttl -isnot [int] -or $ttl -lt 1) { throw (New-MarsStop -Reason 'engine-error' -Detail 'The context holds no TTL for the run tags.') }
    $ttl
}

function Get-ContextRef {
    <#
    .SYNOPSIS
        The cleanup refs that the context holds now (nothing when it holds none).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $restore = $Context.PSObject.Properties['Restore']
    if ($null -eq $restore -or $null -eq $restore.Value -or $null -eq $restore.Value.PSObject.Properties['CleanupRefs']) { return }
    $restore.Value.CleanupRefs | Where-Object { $null -ne $_ }
}

function Test-StagingContainerOwned {
    <#
    .SYNOPSIS
        Whether an existing container carries this run's id in its metadata, under the keys that the expected metadata of the run holds the run id for.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Container, [Parameter(Mandatory)][hashtable]$Expected, [Parameter(Mandatory)][string]$RunId)

    $properties = $(if ($null -ne $Container) { $Container.PSObject.Properties['properties'] } else { $null })
    $actual = $(if ($null -ne $properties -and $null -ne $properties.Value) { $properties.Value.PSObject.Properties['metadata'] } else { $null })
    if ($null -eq $actual -or $null -eq $actual.Value) { return $false }
    $matched = 0
    foreach ($key in @($Expected.Keys)) {
        if (-not [string]::Equals([string]$Expected[$key], $RunId, [System.StringComparison]::Ordinal)) { continue }
        $member = $actual.Value.PSObject.Properties[[string]$key]
        if ($null -eq $member -or -not [string]::Equals([string]$member.Value, $RunId, [System.StringComparison]::Ordinal)) { return $false }
        $matched++
    }
    $matched -gt 0
}

# ---- pre-flight ----

if ($Preflight) {
    try {
        $source = Resolve-MarsRestoreSource -Context $Context -Options $Options
        if (-not $source.Ok) { return [pscustomobject]@{ checks = @(New-ConnectCheck -Id $source.Reason -State 'unavailable' -Reason $source.Detail) } }
        $protectedId = @((Get-ConnectProtectedResourceId -Context $Context -SourceVaultId $source.SourceVaultId).ResourceId)
        return (Test-MarsRestorePrerequisite -Context $Context -Source $source -ProtectedId $protectedId)
    }
    catch {
        return [pscustomobject]@{ checks = @(New-ConnectCheck -Id 'engine-error' -State 'unavailable' -Reason 'engine-error') }
    }
}

# ---- the restore ----

$requestedAt = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
$known = [System.Collections.Generic.HashSet[string]]::new([string[]]@(Get-ContextRef -Context $Context | ForEach-Object { [string]$_.resourceId }), [System.StringComparer]::OrdinalIgnoreCase)
$completed = $false
$failure = $null
$source = $null
$point = $null
$restored = $null
$hostResult = $null
# One object, not a variable: the script block that runs the host sets it from inside a role helper, whatever scope that block runs in.
$progress = [pscustomobject]@{ HostCalled = $false }
$cleanupFailed = $false
$containerRef = $null
$mineRef = @()
$findings = [System.Collections.Generic.List[object]]::new()
try {
    if ($Context.RunId -cnotmatch '^dr-[0-9]{8}-[0-9a-f]{8}\z') { throw (New-MarsStop -Reason 'engine-error' -Detail 'The run id is not the shape of a drill run id.') }
    $source = Resolve-MarsRestoreSource -Context $Context -Options $Options
    if (-not $source.Ok) { throw (New-MarsStop -Reason $source.Reason -Detail $source.Detail) }
    $protectedId = @((Get-ConnectProtectedResourceId -Context $Context -SourceVaultId $source.SourceVaultId).ResourceId)
    $ttl = Get-ContextTtl -Context $Context
    $isVm = $source.HostKind -ceq 'azure-vm'
    $operatorSecond = -not $isVm -and -not [string]::IsNullOrEmpty($source.HostResultPath)
    $machine = $(if (-not [string]::IsNullOrEmpty($source.SourceMachine)) { $source.SourceMachine } elseif ($isVm) { ($source.HostResourceId -split '/')[-1] } else { $null })

    $pointAnswer = Get-MarsRecoveryPoint -Context $Context -SourceVaultId $source.SourceVaultId -SourceMachine $machine -At $source.RecoveryPointAt
    if (-not $pointAnswer.Ok) { throw (New-MarsStop -Reason $pointAnswer.Reason -Detail $pointAnswer.Detail) }
    $point = $pointAnswer.RecoveryPoint

    # The file of a second operator call is read first: a file that cannot be used creates nothing.
    if ($operatorSecond) {
        $hostResult = Read-MarsHostResultFile -Path $source.HostResultPath
        $progress.HostCalled = $true
    }

    $containerName = 'restore-' + $Context.RunId
    $containerId = '{0}/blobServices/default/containers/{1}' -f $source.TargetAccountId, $containerName
    Assert-NotProtectedResource -ResourceId $containerId -ProtectedId $protectedId -Method 'PUT'
    $tag = Get-ForgeRunTag -RunId $Context.RunId -TtlMinutes $ttl
    $metadata = ConvertTo-ContainerMetadata -RunTag $tag
    foreach ($key in @($metadata.Keys)) { $null = Assert-ContainerMetadataName -Name $key }

    $existing = Get-MarsStagingContainer -Context $Context -ContainerId $containerId
    if ($null -ne $existing -and -not (Test-StagingContainerOwned -Container $existing -Expected $metadata -RunId $Context.RunId)) {
        throw (New-MarsStop -Reason 'engine-error' -Detail 'A container of the staging name exists and does not belong to this run.')
    }
    if ($operatorSecond -and $null -eq $existing) { throw (New-MarsStop -Reason 'engine-error' -Detail 'The staging container of the first call is not there.') }
    $containerRef = @(Get-ContextRef -Context $Context | Where-Object { $_.kind -ceq $script:ContainerKind -and [string]::Equals([string]$_.resourceId, $containerId, [System.StringComparison]::OrdinalIgnoreCase) }) | Select-Object -First 1
    if ($null -eq $containerRef) { $containerRef = Add-RestoreCleanupRef -Context $Context -Kind $script:ContainerKind -ResourceId $containerId }
    if ($null -eq $existing) {
        $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $containerId, (Get-ConnectApiVersion -Service 'storage')) -Method PUT -Body ([ordered]@{ properties = [ordered]@{ metadata = $metadata; publicAccess = 'None' } })
    }

    $argument = @{
        RunId              = $Context.RunId
        RecoveryPointTime  = $point.createdAt
        SourceMachine      = $source.SourceMachine
        StorageAccountName = $source.TargetAccountName
        ContainerName      = $containerName
        SecretUri          = $source.PassphraseSecretUri
        VaultFilePath      = $source.VaultFilePath
        Item               = $source.Item
        UseManagedIdentity = $isVm
    }
    if (-not $isVm -and -not $operatorSecond) {
        $command = ConvertTo-MarsHostCommandLine -Mode 'Restore' -Argument $argument
        $findings.Add((New-MarsFinding -Id 'operator-step-required' -Severity 'info' -Title 'The restore host step is waiting for the operator: the host asks for the recovery credential (an alternate machine) and the passphrase' -ResourceRef $source.HostResourceId `
                -Remediation ('Run on the restore host: {0}  If you stop before it finishes, remove the host staging folder with: MarsHostRestore.ps1 -Mode Cleanup -RunId {1}' -f $command, $Context.RunId)))
    }
    elseif ($isVm) {
        $blobRole = Get-MarsRoleDefinitionId -Context $Context -SubscriptionId $source.TargetAccountSub -Name $script:StorageRole
        if ($null -eq $blobRole) { throw (New-MarsStop -Reason 'role' -Detail 'The built-in role that lets the host write to the container was not found.') }
        $keyScope = $null
        if (-not [string]::IsNullOrEmpty($source.PassphraseSecretUri)) {
            $keyScope = Get-MarsSecretScope -Context $Context -SecretUri $source.PassphraseSecretUri
            $keyRole = Get-MarsRoleDefinitionId -Context $Context -SubscriptionId $source.TargetAccountSub -Name $script:SecretRole
            if ($null -eq $keyScope -or $null -eq $keyRole) { throw (New-MarsStop -Reason 'key-access' -Detail 'The scope of the passphrase secret, or the role that reads it, was not found.') }
            # The role assignment at the secret's scope is a write toward that scope, so it is checked like the container PUT and the Run Command call, before any role is held.
            Assert-NotProtectedResource -ResourceId $keyScope -ProtectedId $protectedId -Method 'PUT'
        }
        # The role takes effect in the data plane after the control plane says so; the probe cannot see that, so the host run itself is the test of the role.
        $probe = { $true }
        $runHost = {
            $progress.HostCalled = $true
            Invoke-ConnectHostScript -Context $Context -HostKind 'azure-vm' -HostResourceId $source.HostResourceId -Mode 'Restore' -Argument $argument -ProtectedId $protectedId
        }
        $step = $runHost
        if ($null -ne $keyScope) {
            $step = { Invoke-WithRestoreRole -PrincipalId $source.HostPrincipalId -Scope $keyScope -RoleDefinition $keyRole -Probe $probe -Context $Context -ScriptBlock $runHost }
        }
        $layer = Invoke-WithRestoreRole -PrincipalId $source.HostPrincipalId -Scope $containerId -RoleDefinition $blobRole -Probe $probe -Context $Context -ScriptBlock $step
        if ($null -ne $keyScope -and $layer.State -ceq 'completed') { $layer = $layer.Value }
        if ($layer.State -cne 'completed') {
            $layerReason = $(if ([string]$layer.Reason -cin @('role', 'timeout')) { [string]$layer.Reason } else { 'role' })
            throw (New-MarsStop -Reason $layerReason -Detail 'The role that lets the host write could not be held for the call.')
        }
        $hostResult = $layer.Value
    }

    if ($null -ne $hostResult) {
        if ($hostResult.mode -cne 'Restore') { throw (New-MarsStop -Reason 'engine-error' -Detail 'The host result is not the result of a Restore run.') }
        if ($hostResult.state -cne 'completed') {
            $hostReason = [string]$hostResult.reason
            if ($hostResult.state -ceq 'unavailable') {
                $mapped = $(if ($hostReason -cin @('restore-host', 'credential-unavailable', 'os')) { $hostReason } else { 'restore-host' })
                throw (New-MarsStop -Reason $mapped -Detail ('The host could not restore: {0}.' -f $mapped))
            }
            throw (New-MarsStop -Reason 'engine-error' -Detail ('The host restore ended in state {0} with reason {1}.' -f $hostResult.state, $(if ($hostReason.Length -gt 0) { $hostReason } else { 'none' })))
        }
        $restored = [pscustomobject][ordered]@{
            kind           = 'blob-container'
            shape          = 'files'
            resourceId     = $source.TargetAccountId
            container      = $containerName
            restorePointId = $point.id
            sourceVaultId  = $source.SourceVaultId
        }
    }

    $candidate = New-MarsRestoreResult -RecoveryPoint $point -RestoredRef $restored -CleanupRef @() -HostResult $hostResult -RequestedAt $requestedAt -Finding $findings.ToArray() -Failure $null
    if (-not (Test-ConnectSecretFree -InputObject $candidate).clean) {
        $point = $null
        throw (New-MarsStop -Reason 'engine-error' -Detail 'The result held something that looks like a secret and was dropped.')
    }
    $completed = $true
}
catch {
    $failure = ConvertTo-MarsFailure -ErrorRecord $_
    if ($_.Exception.GetType().Name -ceq 'RestoreRoleRevokeError') {
        $findings.Add((New-MarsFinding -Id 'role-revoke-failed' -Severity 'high' -Title 'A temporary role assignment of this call could not be revoked' -ResourceRef ([string]$_.Exception.ResourceId) `
                -Remediation 'Remove the role assignment of this run from the resource; the cleanup of the drill retries it.'))
    }
    $restored = $null
}
finally {
    $mineRef = @(Get-ContextRef -Context $Context | Where-Object { -not $known.Contains([string]$_.resourceId) })
    if ($null -ne $containerRef -and @($mineRef | Where-Object { [object]::ReferenceEquals($_, $containerRef) }).Count -eq 0) { $mineRef = @($containerRef) + $mineRef }
    if (-not $completed -and $mineRef.Count -gt 0) {
        try { $null = Invoke-RestoreCleanup -CleanupRefs $mineRef -Context $Context -WhatIf:$false -Confirm:$false }
        catch { $cleanupFailed = $true }
    }
}

# The staging folder on the host is reported, never a ref: whenever a host call was made or a host result was adopted.
if ($progress.HostCalled) {
    $removed = $null -ne $hostResult -and $hostResult.stagingRemoved -eq $true -and $hostResult.stagingRemaining -eq 0
    $report = New-MarsHostStagingReport -HostResourceId $source.HostResourceId -RunId $Context.RunId -StagingPath $(if ($null -ne $hostResult) { $hostResult.stagingPath } else { $null }) -Removed:$removed
    $findings.Add((New-MarsFinding -Id 'host-staging' -Severity 'info' -Title ('Staging folder {0} for run {1}' -f $report.path, $report.runId) -ResourceRef $report.host -Remediation $report.removal))
    if (-not $removed) {
        $remaining = $(if ($null -ne $hostResult -and $null -ne $hostResult.stagingRemaining) { '{0} entries remain in the staging folder' -f $hostResult.stagingRemaining } else { 'the host did not confirm that the staging folder is gone' })
        $findings.Add((New-MarsFinding -Id 'staging-not-removed' -Severity 'high' -Title ('Host staging data may remain: {0}' -f $remaining) -ResourceRef $report.host -Remediation ('Run on that host: MarsHostRestore.ps1 -Mode Cleanup -RunId {0}' -f $report.runId)))
    }
    if ($null -ne $failure) { $failure.detail = ConvertTo-ConnectBoundedText -Text ('{0} Host staging: {1} on {2}; {3}' -f $failure.detail, $report.path, $report.host, $report.removal) -MaxChars 900 }
}
if ($cleanupFailed) {
    $findings.Add((New-MarsFinding -Id 'cleanup-failed' -Severity 'high' -Title 'The cleanup of an incomplete call failed; its refs are in cleanupRefs' -Remediation 'The cleanup of the drill removes them.'))
}

New-MarsRestoreResult -RecoveryPoint $point -RestoredRef $restored -CleanupRef $mineRef -HostResult $hostResult -RequestedAt $requestedAt -Finding $findings.ToArray() -Failure $failure
