# Mock cleanup handler of the kind suite-disk-set (tests only; suite v2): the scope-level ref of a POST restore whose disks get service-chosen names, shaped like the handler of
# a virtual machine restore provider. The kind has the neutral prefix suite- (suite v2.3), which no real provider can own: a core handler of a real kind would be run by the framework's own cleanup
# instead of this one. The ref is for the twin group: its resourceId is the group id and its proof holds requestedAt (an ISO 8601 UTC instant that the provider read before the
# restore request), vaultId (the vault that holds the job) and, once the request was answered, jobId. The handler removes only the disks that the job lists, only those of the group of the ref and made
# at or after requestedAt, one by one through Invoke-CleanupDelete: never the group and never another resource of it. A ref with no jobId proves nothing, so the handler reports that nothing exists
# (a lost answer of the restore request leaves the disks to the TTL of the twin) and removes nothing. A disk that cannot be removed is an error that is thrown, so the executor keeps the ref. The file
# holds only functions.

function Get-SuiteDiskSetProof {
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

function ConvertTo-SuiteDiskSetInstant {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    if ($Value -isnot [string]) { return $null }
    $parsed = [datetime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $parsed }
    $null
}

function Test-SuiteDiskSetProvenance {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The pinned signature of a handler has Ref and Context.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    $jobId = Get-SuiteDiskSetProof -Ref $Ref -Name 'jobId'
    if ($jobId -isnot [string] -or [string]::IsNullOrEmpty($jobId)) { return [pscustomobject]@{ exists = $false; proven = $false; reason = 'no-job-id' } }
    [pscustomobject]@{ exists = $true; proven = $true; reason = $null }
}

function Remove-SuiteDiskSetResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanEngine.Common.psm1') -ErrorAction Stop
    $jobId = Get-SuiteDiskSetProof -Ref $Ref -Name 'jobId'
    $vaultId = Get-SuiteDiskSetProof -Ref $Ref -Name 'vaultId'
    $requestedAt = ConvertTo-SuiteDiskSetInstant -Value (Get-SuiteDiskSetProof -Ref $Ref -Name 'requestedAt')
    if ($jobId -isnot [string] -or [string]::IsNullOrEmpty($jobId) -or $vaultId -isnot [string] -or [string]::IsNullOrEmpty($vaultId) -or $null -eq $requestedAt) {
        throw [System.InvalidOperationException]::new('The scope-level ref carries no jobId, no vaultId or no usable requestedAt, so nothing was removed.')
    }
    $groupId = ([string]$Ref.resourceId).TrimEnd('/')
    $job = Invoke-ScanAzRest -Context $Context -Uri ('{0}/backupJobs/{1}?api-version=2026-10-01' -f $vaultId, $jobId)
    $listed = @(@($job.properties.extendedInfo.targetDiskIds) | ForEach-Object { ([string]$_).TrimEnd('/') })
    $disks = Invoke-ScanAzRest -Context $Context -Uri ('{0}/providers/Microsoft.Compute/disks?api-version=2024-03-02' -f $groupId)
    $removed = 0
    $kept = 0
    foreach ($disk in @($disks.value)) {
        $id = ([string]$disk.id).TrimEnd('/')
        if ($listed -notcontains $id) { continue }
        $createdAt = ConvertTo-SuiteDiskSetInstant -Value $disk.properties.timeCreated
        if ($null -eq $createdAt -or $createdAt -lt $requestedAt) { continue }
        $answer = Invoke-CleanupDelete -ResourceId $id -ApiVersion '2024-03-02' -Context $Context
        if ([string]::Equals([string]$answer.state, 'removed', [System.StringComparison]::Ordinal)) { $removed++ } else { $kept++ }
    }
    if ($kept -gt 0) { throw [System.InvalidOperationException]::new(('{0} restored disk(s) could not be removed.' -f $kept)) }
    if ($removed -gt 0) { return [pscustomobject]@{ state = 'removed'; reason = 'job-disks-removed' } }
    [pscustomobject]@{ state = 'skipped'; reason = 'nothing-to-remove' }
}
