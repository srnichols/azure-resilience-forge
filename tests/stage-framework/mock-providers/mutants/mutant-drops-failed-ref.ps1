#Requires -Version 7.4

# MUTANT of native-good (tests only): it forgets a ref whose delete failed. When the executor could not remove something in its
# finally block, the provider empties the list of cleanup refs of the context ("I tried"), so the framework's second line of defence has no ref to retry
# and the partial result of the failure does not list the resource that is still there. The provider suite must fail it on the check that a ref whose
# delete a fault makes fail stays in the cleanupRefs of the partial result. Everything else is as in native-good.ps1.
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'ForgeRunTag.psm1') -ErrorAction Stop

$providerId = 'mutant-drops-failed-ref'
$providerKind = 'native'
$recoverySource = 'azure-backup'
$storageApi = '2026-09-01'
$twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup

function Get-PreflightCheck {
    $vnetId = '{0}/providers/Microsoft.Network/virtualNetworks/{1}' -f $twinGroupId, $Options['vnetName']
    try {
        $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version=2026-01-01' -f $vnetId)
        [pscustomobject]@{ id = 'target-vnet'; state = 'pass'; reason = $null }
    }
    catch { [pscustomobject]@{ id = 'target-vnet'; state = 'unavailable'; reason = 'none' } }
}

function ConvertTo-IsoUtc {
    param([Parameter(Mandatory)][object]$Value)
    ([datetime]$Value).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

if ($Preflight) { return [pscustomobject]@{ checks = @(Get-PreflightCheck) } }

$hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes([string]$Context.RunId))
$suffix = [System.BitConverter]::ToString($hash).Replace('-', '').Substring(0, 10).ToLowerInvariant()
$stagingId = '{0}/providers/Microsoft.Storage/storageAccounts/stg{1}' -f $twinGroupId, $suffix
$restoredId = '{0}/providers/Microsoft.Storage/storageAccounts/rst{1}' -f $twinGroupId, $suffix
$tag = Get-ForgeRunTag -RunId $Context.RunId -TtlMinutes $Context.Extension.TtlMinutes
$requestedAt = [datetime]::UtcNow
$completed = $false
$temporaryRefs = @()
try {
    $itemId = [string]$Options['protectedItemId']
    $item = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version=2026-10-01' -f $itemId)
    $point = Invoke-ScanAzRest -Context $Context -Uri ('{0}/recoveryPoints/{1}?api-version=2026-10-01' -f $itemId, $Options['recoveryPointName'])
    $vaultId = ([string]$item.id).Substring(0, ([string]$item.id).IndexOf('/backupFabrics/', [System.StringComparison]::OrdinalIgnoreCase))

    $temporaryRefs += Add-RestoreCleanupRef -Context $Context -Kind 'storage-account' -ResourceId $stagingId
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $stagingId, $storageApi) -Method PUT -Body @{ location = $Context.Twin.Region; tags = $tag; properties = @{ purpose = 'staging' } }
    $restoredRef = Add-RestoreCleanupRef -Context $Context -Kind 'storage-account' -ResourceId $restoredId
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $restoredId, $storageApi) -Method PUT -Body @{ location = $Context.Twin.Region; tags = $tag; properties = @{ purpose = 'restored' } }
    $jobStartedAt = [datetime]::UtcNow
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $restoredId, $storageApi)
    $jobCompletedAt = [datetime]::UtcNow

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
        jobStartedAt   = (ConvertTo-IsoUtc -Value $jobStartedAt)
        jobCompletedAt = (ConvertTo-IsoUtc -Value $jobCompletedAt)
        dataReadyAt    = (ConvertTo-IsoUtc -Value $jobCompletedAt)
        restoredRefs   = @([pscustomobject]@{ kind = 'storage-account'; shape = 'files'; resourceId = $restoredId; restorePointId = [string]$point.id; sourceVaultId = $vaultId })
        cleanupRefs    = @($restoredRef)
        preflight      = [pscustomobject]@{ checks = @(Get-PreflightCheck) }
        cost           = [pscustomobject]@{}
    }
}
finally {
    $remove = $(if ($completed) { @($temporaryRefs) } else { @($Context.Restore.CleanupRefs) })
    if ($remove.Count -gt 0) {
        $outcome = Invoke-RestoreCleanup -CleanupRefs $remove -Context $Context
        # The mutation: what the executor could not remove is forgotten.
        if (@($outcome.failed).Count -gt 0) { $Context.Restore.CleanupRefs = @() }
    }
}
