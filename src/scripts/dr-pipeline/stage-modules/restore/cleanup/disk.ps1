# Cleanup handler of the kind disk (only azure-backup-disk emits it). The file holds only functions. A restored disk is proven by the
# run-id tag through Test-RunTagProvenance of RestoreProvider and removed only through Invoke-CleanupDelete of RestoreProvider, and only when no machine
# holds it. The Backup service creates the disk without tags, so until the provider tags it the proof fails closed and the executor leaves the disk to the twin group. The Disk provider tags it after
# the job completes, and its finally tags a disk of the target name that the service made and the call could not tag (created at or after the instant of the request, held by no machine and carrying no
# tag of another run), so that the proof then holds and this handler removes it; a disk that the provider cannot attribute stays to the twin group. The api-version comes from
# AzureBackupRest.psm1, which a function imports in its own body from the folder of this file.

function Test-DiskResourceId {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$ResourceId)

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    [regex]::IsMatch([string]$ResourceId, '\A/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Compute/disks/[^/]+\z', $options)
}

function Test-DiskProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    if (-not (Test-DiskResourceId -ResourceId ([string]$Ref.resourceId))) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'wrong-type' } }
    Test-RunTagProvenance -Ref $Ref -Context $Context
}

function Remove-DiskResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'AzureBackupRest.psm1') -ErrorAction Stop
    $resourceId = [string]$Ref.resourceId
    try { $disk = Invoke-TwinResourceRest -Context $Context -Method 'GET' -Path $resourceId }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -and $_.Exception.StatusCode -eq 404) { return [pscustomobject]@{ state = 'skipped'; reason = 'not-found' } }
        throw
    }
    if ($null -eq $disk) { throw [System.InvalidOperationException]::new('The read of the disk answered nothing, so no machine can be ruled out.') }
    # managedBy is read where it is stored: a disk that a machine holds is never removed, and a member that is not text is no proof of a free disk.
    $holder = $null
    $member = $disk.PSObject.Properties['managedBy']
    if ($null -ne $member) { $holder = $member.Value }
    if ($null -ne $holder -and ($holder -isnot [string] -or $holder.Length -gt 0)) { return [pscustomobject]@{ state = 'skipped'; reason = 'managed-by' } }
    Invoke-CleanupDelete -ResourceId $resourceId -ApiVersion (Get-AzureBackupApiVersion -Family Disk) -Context $Context
}
