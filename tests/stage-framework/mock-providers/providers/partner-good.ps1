#Requires -Version 7.4

# Mock restore provider of the kind partner (tests only). A GOOD provider: it passes the generic provider suite.
# It reads the twin network (pre-flight), the protected item and the recovery point, creates a temporary staging storage account and the restored
# storage account (the cleanup ref of each is recorded BEFORE the call that creates it, and each carries the run tags), and returns a restore-provider-result result.
# Its finally block removes everything it created when the call did not complete, and only its temporaries when it did: the ref of the restored
# account stays in cleanupRefs for the end-of-drill cleanup of the driver. The ids derive from the run id, so a second call for the same run
# makes the same resources. Every removal goes through Invoke-RestoreCleanup and the core storage-account handler.
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'ForgeRunTag.psm1') -ErrorAction Stop

$providerId = 'partner-good'
$providerKind = 'partner'
$recoverySource = 'partner-vendor'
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
    # The vault is named by the id of the protected item, up to its backupFabrics segment: the vaultId of the item is a URL and is never copied.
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
    if ($remove.Count -gt 0) { $null = Invoke-RestoreCleanup -CleanupRefs $remove -Context $Context }
}
