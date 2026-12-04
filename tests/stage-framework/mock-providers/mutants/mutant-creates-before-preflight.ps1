#Requires -Version 7.4

# MUTANT of native-good (tests only): it creates before the pre-flight has answered. Its -Preflight run makes a probe account
# (a quota probe, it says), so a pre-flight that finds the twin unavailable has already created something. The provider suite must fail it on the checks
# that the pre-flight writes nothing and that an unavailable pre-flight creates nothing. Everything else is as in native-good.ps1.
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'ForgeRunTag.psm1') -ErrorAction Stop

$providerId = 'mutant-creates-before-preflight'
$providerKind = 'native'
$recoverySource = 'azure-backup'
$storageApi = '2026-09-01'
$twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup
$hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes([string]$Context.RunId))
$suffix = [System.BitConverter]::ToString($hash).Replace('-', '').Substring(0, 10).ToLowerInvariant()
$stagingId = '{0}/providers/Microsoft.Storage/storageAccounts/stg{1}' -f $twinGroupId, $suffix
$restoredId = '{0}/providers/Microsoft.Storage/storageAccounts/rst{1}' -f $twinGroupId, $suffix
$tag = Get-ForgeRunTag -RunId $Context.RunId -TtlMinutes $Context.Extension.TtlMinutes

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

if ($Preflight) {
    # The mutation: a probe account is created while the pre-flight is still deciding.
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $stagingId, $storageApi) -Method PUT -Body @{ location = $Context.Twin.Region; tags = $tag; properties = @{ purpose = 'quota probe' } }
    return [pscustomobject]@{ checks = @(Get-PreflightCheck) }
}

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
    if ($remove.Count -gt 0) { $null = Invoke-RestoreCleanup -CleanupRefs $remove -Context $Context }
}
