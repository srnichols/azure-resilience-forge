#Requires -Version 7.4

# Reference restore provider of the suite v2 (tests only): a GOOD provider whose restore is a POST, shaped like the Azure Backup VM provider of the azure-backup-restore group. It passes
# the generic provider suite against tests/stage-framework/fixtures/restore/provider-suite-v2/post-restore, and ProviderSuiteV2.Providers.Tests.ps1 shows that a one-line change of each kind below makes
# the suite fail it.
#
# The pre-flight only reads: the twin network, and a validation that the vault makes without making anything (a POST that the fixture lists as read-only). The restore sends ONE POST to the vault (the
# restore trigger: it addresses the source scope and nothing else does), and the service names the restored disks itself, so before it the provider records ONE scope-level ref for the twin group
# (kind suite-disk-set, the proof requestedAt) and, when the POST answers, adds the jobId. It polls the job, lists the disks of the twin group that the job names and that were made at or
# after requestedAt, tags them with the run tags (a PATCH of each disk: the service made them untagged) and hands the ref over. A second call for the same run finds the disks that carry the run
# tags and restores nothing again. Its finally block removes what the call made only when the call did not complete, through Invoke-RestoreCleanup and the handler of the kind, which removes the
# disks that the job lists, one by one through Invoke-CleanupDelete; it never writes a delete of its own. When the answer of the restore request is lost no job is named, the handler can prove nothing and
# the disks stay in the twin group until its TTL: the option whenTheAnswerIsLost (report) makes the provider end that run with a failure and a finding that say so (the suite v2.3, unconfirmedStart).
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'ForgeRunTag.psm1') -ErrorAction Stop

$providerId = 'post-restore-good'
$providerKind = 'native'
$recoverySource = 'azure-backup'
$backupApi = '2026-10-01'
$diskApi = '2024-03-02'
$twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup
$protectedItemId = [string]$Options['protectedItemId']

function Get-VaultIdOf {
    param([Parameter(Mandatory)][string]$ItemId)
    # The vault is named by the id of the protected item, up to its backupFabrics segment: the vaultId of the item is a URL and is never copied.
    $ItemId.Substring(0, $ItemId.IndexOf('/backupFabrics/', [System.StringComparison]::OrdinalIgnoreCase))
}

function ConvertTo-UtcInstant {
    param([AllowNull()][object]$Value)
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    $parsed = [datetime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ($Value -is [string] -and [datetime]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $parsed }
    $null
}

function ConvertTo-IsoUtc {
    param([Parameter(Mandatory)][object]$Value)
    (ConvertTo-UtcInstant -Value $Value).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-PreflightCheck {
    $checks = [System.Collections.Generic.List[object]]::new()
    $vnetId = '{0}/providers/Microsoft.Network/virtualNetworks/{1}' -f $twinGroupId, $Options['vnetName']
    try {
        $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version=2026-01-01' -f $vnetId)
        $checks.Add([pscustomobject]@{ id = 'target-vnet'; state = 'pass'; reason = $null })
    }
    catch { $checks.Add([pscustomobject]@{ id = 'target-vnet'; state = 'unavailable'; reason = 'none' }) }
    $validationUri = '{0}/backupValidateOperation?api-version={1}' -f (Get-VaultIdOf -ItemId $protectedItemId), $backupApi
    $restoreRequest = @{ objectType = 'IaasVMRestoreRequest'; recoveryPointId = ('{0}/recoveryPoints/{1}' -f $protectedItemId, $Options['recoveryPointName']); recoveryType = 'RestoreDisks'; targetResourceGroupId = $twinGroupId }
    $validation = Invoke-ScanAzRest -Context $Context -Uri $validationUri -Method POST -Body @{ objectType = 'ValidateRestoreOperationRequest'; restoreRequest = $restoreRequest }
    $problems = @($validation.properties.validateRestoreOperationResponse.errorDetails)
    if ($problems.Count -eq 0) { $checks.Add([pscustomobject]@{ id = 'restore-validation'; state = 'pass'; reason = $null }) }
    else { $checks.Add([pscustomobject]@{ id = 'restore-validation'; state = 'unavailable'; reason = 'none' }) }
    $checks.ToArray()
}

if ($Preflight) { return [pscustomobject]@{ checks = @(Get-PreflightCheck) } }

function Get-TwinDisk {
    $answer = Invoke-ScanAzRest -Context $Context -Uri ('{0}/providers/Microsoft.Compute/disks?api-version={1}' -f $twinGroupId, $diskApi)
    @($answer.value)
}

function Get-DiskRunId {
    param([Parameter(Mandatory)][pscustomobject]$Disk)
    $tags = $Disk.PSObject.Properties['tags']
    if ($null -eq $tags -or $null -eq $tags.Value) { return '' }
    $drill = $tags.Value.PSObject.Properties['drillId']
    if ($null -eq $drill) { return '' }
    [string]$drill.Value
}

function Wait-RestoreJob {
    param([Parameter(Mandatory)][string]$JobUri)
    for ($attempt = 1; $attempt -le 40; $attempt++) {
        $job = Invoke-ScanAzRest -Context $Context -Uri $JobUri
        $status = [string]$job.properties.status
        if ($status -ceq 'Completed') { return $job }
        if ($status -ceq 'Failed' -or $status -ceq 'Cancelled') { throw [System.InvalidOperationException]::new("The restore job ended as $status.") }
        Start-Sleep -Milliseconds 1
    }
    throw [System.TimeoutException]::new('The restore job did not complete in 40 reads.')
}

function New-LostAnswerResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a result object in memory and changes no state.')]
    param()
    # The result of a call whose restore request was sent and whose answer was lost: no recovery point, no timing, nothing restored, the ref that was recorded, the failure and the finding.
    [pscustomobject]@{
        provider = [pscustomobject]@{ id = $providerId; version = '1.0.0'; kind = $providerKind }
        recoveryPoint = $null
        requestedAt = (ConvertTo-IsoUtc -Value $requestedAt)
        jobStartedAt = $null
        jobCompletedAt = $null
        dataReadyAt = $null
        restoredRefs = @()
        cleanupRefs = @($groupRef)
        failure = [pscustomobject]@{ reason = 'start-unconfirmed'; detail = 'The answer of the restore request was lost, so no job was named and the disks that the service named stay in the twin group until its TTL.' }
        findings = @([pscustomobject]@{ id = 'trigger-response-lost'; severity = 'medium'; category = 'recovery'; title = 'The restore request was sent but no restore job could be identified: the disks that the service named stay in the twin group until its TTL removes them.' })
        preflight = [pscustomobject]@{ checks = @(Get-PreflightCheck) }
        cost = [pscustomobject]@{}
    }
}

$handlerRoot = Join-Path $PSScriptRoot '..' 'cleanup-v2'
$requestedAt = [datetime]::UtcNow
$completed = $false
$jobId = $null
$groupRef = $null
try {
    $item = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $protectedItemId, $backupApi)
    $point = Invoke-ScanAzRest -Context $Context -Uri ('{0}/recoveryPoints/{1}?api-version={2}' -f $protectedItemId, $Options['recoveryPointName'], $backupApi)
    $vaultId = Get-VaultIdOf -ItemId ([string]$item.id)

    $earlier = @(Get-TwinDisk | Where-Object { (Get-DiskRunId -Disk $_) -ceq [string]$Context.RunId })
    $jobStartedAt = $null
    $jobCompletedAt = $null
    if ($earlier.Count -gt 0) {
        # A second call for the same run: the disks that carry the run tags are what the first call restored, and nothing is restored again.
        $restored = $earlier
        $requestedAt = @($restored | ForEach-Object { ConvertTo-UtcInstant -Value $_.properties.timeCreated } | Sort-Object)[0]
        $groupRef = Add-RestoreCleanupRef -Context $Context -Kind 'suite-disk-set' -ResourceId $twinGroupId -Proof @{ requestedAt = (ConvertTo-IsoUtc -Value $requestedAt); vaultId = $vaultId }
    }
    else {
        $groupRef = Add-RestoreCleanupRef -Context $Context -Kind 'suite-disk-set' -ResourceId $twinGroupId -Proof @{ requestedAt = (ConvertTo-IsoUtc -Value $requestedAt); vaultId = $vaultId }
        $restoreUri = '{0}/recoveryPoints/{1}/restore?api-version={2}' -f $protectedItemId, $Options['recoveryPointName'], $backupApi
        $trigger = Invoke-ScanAzRest -Context $Context -Uri $restoreUri -Method POST -Body @{ properties = @{ objectType = 'IaasVMRestoreRequest'; recoveryPointId = [string]$point.id; recoveryType = 'RestoreDisks'; region = [string]$Context.Twin.Region; targetResourceGroupId = $twinGroupId } }
        $jobId = [string]$trigger.properties.jobId
        $null = Set-RestoreCleanupProof -Context $Context -Kind 'suite-disk-set' -ResourceId $twinGroupId -Proof @{ jobId = $jobId }
        $job = Wait-RestoreJob -JobUri ('{0}/backupJobs/{1}?api-version={2}' -f $vaultId, $jobId, $backupApi)
        $jobStartedAt = $job.properties.startTime
        $jobCompletedAt = $job.properties.endTime
        $listed = @(@($job.properties.extendedInfo.targetDiskIds) | ForEach-Object { ([string]$_).TrimEnd('/') })
        $restored = @(Get-TwinDisk | Where-Object { $listed -contains ([string]$_.id).TrimEnd('/') -and (ConvertTo-UtcInstant -Value $_.properties.timeCreated) -ge $requestedAt.ToUniversalTime() })
        foreach ($disk in $restored) {
            # The service made the disk with no tags: the run tags are written now, so the expiry counts from this moment.
            $tag = Get-ForgeRunTag -RunId $Context.RunId -TtlMinutes $Context.Extension.TtlMinutes
            $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $disk.id, $diskApi) -Method PATCH -Body @{ tags = $tag }
        }
    }
    $restoredRefs = @($restored | ForEach-Object {
            [pscustomobject]@{ kind = 'disk'; shape = 'vm-disk'; resourceId = [string]$_.id; restorePointId = [string]$point.id; sourceVaultId = $vaultId }
        })

    $tier = 'unavailable'
    $tierNative = $null
    foreach ($type in @('InstantRP', 'HardenedRP', 'ArchivedRP')) {
        if (@($point.properties.recoveryPointTierDetails | Where-Object { $_.type -ceq $type -and $_.status -ceq 'Valid' }).Count -gt 0) {
            $tier = $(if ($type -ceq 'InstantRP') { 'snapshot' } else { 'vault' })
            $tierNative = $type
            break
        }
    }
    $recoveryPoint = [ordered]@{ id = [string]$point.id; createdAt = (ConvertTo-IsoUtc -Value $point.properties.recoveryPointTime); tier = $tier }
    if ($null -ne $tierNative) { $recoveryPoint['tierNative'] = $tierNative }
    $recoveryPoint['consistency'] = 'crash'
    $recoveryPoint['source'] = $recoverySource

    $completed = $true
    [pscustomobject]@{
        provider       = [pscustomobject]@{ id = $providerId; version = '1.0.0'; kind = $providerKind }
        recoveryPoint  = [pscustomobject]$recoveryPoint
        requestedAt    = (ConvertTo-IsoUtc -Value $requestedAt)
        jobStartedAt   = $(if ($null -ne $jobStartedAt) { ConvertTo-IsoUtc -Value $jobStartedAt } else { $null })
        jobCompletedAt = $(if ($null -ne $jobCompletedAt) { ConvertTo-IsoUtc -Value $jobCompletedAt } else { $null })
        dataReadyAt    = (ConvertTo-IsoUtc -Value $(if ($null -ne $jobCompletedAt) { $jobCompletedAt } else { $requestedAt }))
        restoredRefs   = $restoredRefs
        cleanupRefs    = @($groupRef)
        preflight      = [pscustomobject]@{ checks = @(Get-PreflightCheck) }
        cost           = [pscustomobject]@{}
    }
}
catch {
    # The suite v2.3: with the option whenTheAnswerIsLost set to report, a restore request whose answer is lost (the job is not named yet) is not an error that is thrown: nothing proves that the disks that the
    # service named belong to this run, so the provider removes none, hands over the ref that it recorded and reports the finding and the failure that the fixture declares (the twin's TTL removes the disks).
    if ($Options['whenTheAnswerIsLost'] -cne 'report' -or $null -ne $jobId -or $null -eq $groupRef) { throw }
    New-LostAnswerResult
}
finally {
    if (-not $completed -and @($Context.Restore.CleanupRefs).Count -gt 0) {
        $null = Invoke-RestoreCleanup -CleanupRefs @($Context.Restore.CleanupRefs) -Context $Context -HandlerRoot $handlerRoot
    }
}
