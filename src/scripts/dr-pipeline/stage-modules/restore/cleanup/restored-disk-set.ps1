# Cleanup handler of the kind restored-disk-set (only azure-backup-vm emits it). The file holds only functions. The Backup service names the
# disks of a VM restore itself, so the ref is for the twin group: its resourceId is the group id and its proof holds requestedAt (a UTC instant that the
# provider read before the restore request), vaultId and, once the job is known, jobId. With no jobId nothing is proven and nothing is removed. The VM provider writes the jobId into the proof as soon as
# the job is known: from the answer of the request, else by listing the restore jobs of the vault that started at or after requestedAt and name the VM (exactly one is taken), in the call, in the
# finally of a call that ends before it knows the job and in a call that finds the lease of an earlier request; with no such job, or with more than one, nothing is proven
# and the disks stay in the twin group until its TTL removes them. With a jobId the handler removes, one by one through Invoke-CleanupDelete of
# RestoreProvider, only the disks that Get-AzureBackupRestoredDisk of AzureBackupRest finds: those that the output of the job lists or that carry this
# run's tag, and that were created at or after requestedAt. A disk that a machine still holds is never removed. The module is imported in the body of the
# function that needs it.

function Get-RestoredDiskSetProofValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][string]$Name
    )

    foreach ($property in $Ref.PSObject.Properties) {
        if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { return $property.Value }
    }
    $null
}

function ConvertTo-RestoredDiskSetInstant {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        return $Value.ToUniversalTime()
    }
    if ($Value -isnot [string]) { return $null }
    $shape = '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,7})?(?:Z|[+-][0-9]{2}:[0-9]{2})\z'
    if (-not [regex]::IsMatch($Value, $shape, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
    $parsed = [datetimeoffset]::MinValue
    $formats = [string[]]@('yyyy-MM-ddTHH:mm:ssK', 'yyyy-MM-ddTHH:mm:ss.FFFFFFFK')
    if ([datetimeoffset]::TryParseExact($Value, $formats, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $parsed.UtcDateTime }
    $null
}

function Test-RestoredDiskSetTwinGroup {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    $twin = $Context.PSObject.Properties['Twin']
    if ($null -eq $twin -or $null -eq $twin.Value) { return $false }
    $subscription = $twin.Value.PSObject.Properties['SubscriptionId']
    $group = $twin.Value.PSObject.Properties['ResourceGroup']
    if ($null -eq $subscription -or $null -eq $group -or $subscription.Value -isnot [string] -or $group.Value -isnot [string]) { return $false }
    $expected = '/subscriptions/{0}/resourceGroups/{1}' -f $subscription.Value, $group.Value
    [string]::Equals([string]$Ref.resourceId, $expected, [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-RestoredDiskSetProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    $jobId = Get-RestoredDiskSetProofValue -Ref $Ref -Name 'jobId'
    if ($jobId -isnot [string] -or [string]::IsNullOrWhiteSpace($jobId)) { return [pscustomobject]@{ exists = $false; proven = $false; reason = 'no-job-id' } }
    $requestedAt = ConvertTo-RestoredDiskSetInstant -Value (Get-RestoredDiskSetProofValue -Ref $Ref -Name 'requestedAt')
    $vaultId = Get-RestoredDiskSetProofValue -Ref $Ref -Name 'vaultId'
    if ($null -eq $requestedAt -or $vaultId -isnot [string] -or [string]::IsNullOrWhiteSpace($vaultId)) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'proof-invalid' } }
    if (-not (Test-RestoredDiskSetTwinGroup -Ref $Ref -Context $Context)) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'wrong-scope' } }
    [pscustomobject]@{ exists = $true; proven = $true; reason = $null }
}

function Remove-RestoredDiskSetResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' 'lib' 'AzureBackupRest.psm1') -ErrorAction Stop
    $jobId = Get-RestoredDiskSetProofValue -Ref $Ref -Name 'jobId'
    if ($jobId -isnot [string] -or [string]::IsNullOrWhiteSpace($jobId)) { return [pscustomobject]@{ state = 'skipped'; reason = 'no-job-id' } }
    $requestedAt = ConvertTo-RestoredDiskSetInstant -Value (Get-RestoredDiskSetProofValue -Ref $Ref -Name 'requestedAt')
    $vaultId = Get-RestoredDiskSetProofValue -Ref $Ref -Name 'vaultId'
    if ($null -eq $requestedAt -or $vaultId -isnot [string] -or [string]::IsNullOrWhiteSpace($vaultId)) {
        throw [System.InvalidOperationException]::new('The scope-level ref carries no usable requestedAt or vaultId, so nothing was removed.')
    }
    if (-not (Test-RestoredDiskSetTwinGroup -Ref $Ref -Context $Context)) { return [pscustomobject]@{ state = 'skipped'; reason = 'wrong-scope' } }

    $disk = @(Get-AzureBackupRestoredDisk -Context $Context -VaultId $vaultId -JobId $jobId -RequestedAt $requestedAt)
    $apiVersion = Get-AzureBackupApiVersion -Family 'Disk'
    $attached = 0
    $removed = 0
    foreach ($item in $disk) {
        if ($null -ne $item.managedBy) {
            $attached++
            continue
        }
        $answer = Invoke-CleanupDelete -ResourceId ([string]$item.id) -ApiVersion $apiVersion -Context $Context
        if ([string]::Equals([string]$answer.state, 'removed', [System.StringComparison]::Ordinal)) { $removed++ }
    }
    if ($attached -gt 0 -and $removed -gt 0) {
        throw [System.InvalidOperationException]::new('Some restored disks are still held by a machine and the others were removed, so the ref stays for another attempt.')
    }
    if ($attached -gt 0) { return [pscustomobject]@{ state = 'skipped'; reason = 'disk-attached' } }
    if ($removed -gt 0) { return [pscustomobject]@{ state = 'removed'; reason = 'disks-removed' } }
    [pscustomobject]@{ state = 'skipped'; reason = 'nothing-to-remove' }
}
