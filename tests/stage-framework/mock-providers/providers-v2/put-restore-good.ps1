#Requires -Version 7.4

# Reference restore provider of the suite v2 (tests only): a GOOD provider whose restore is a PUT of a resource that takes time to be ready, shaped like the data-service
# providers of the data-service-restore group (Azure SQL, PostgreSQL, MySQL, Cosmos DB). It passes the generic provider suite against tests/stage-framework/fixtures/restore/provider-suite-v2/put-restore, and
# ProviderSuiteV2.Providers.Tests.ps1 shows that a one-line change of each kind below, and a fixture that does not say what the service does, make the suite fail it.
#
# It records the cleanup ref of the restored account BEFORE the PUT that creates it (the run tags go into that PUT), waits until the account reads properties.provisioningState Succeeded (the
# service stamps it when the fixture says so), switches shared-key access off with a PATCH of the account it made, and makes a child of the account (a container) that has NO ref of its own and
# no tags: the ref of the account stands for it, because the service removes the children of what it removes (model.cascadeDelete). Its finally block removes everything only when the call did
# not complete, through Invoke-RestoreCleanup and the core storage-account handler; it never writes a delete of its own.
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'ForgeRunTag.psm1') -ErrorAction Stop

$providerId = 'put-restore-good'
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

function Wait-ProvisioningSucceeded {
    param([Parameter(Mandatory)][string]$ResourceId)
    for ($attempt = 1; $attempt -le 20; $attempt++) {
        $resource = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $ResourceId, $storageApi)
        $state = [string]$resource.properties.provisioningState
        if ($state -ceq 'Succeeded') { return $resource }
        if ($state -ceq 'Failed') { throw [System.InvalidOperationException]::new('The restored account ended as Failed.') }
        Start-Sleep -Milliseconds 1
    }
    throw [System.TimeoutException]::new('The restored account was not Succeeded after 20 reads.')
}

$hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes([string]$Context.RunId))
$suffix = [System.BitConverter]::ToString($hash).Replace('-', '').Substring(0, 10).ToLowerInvariant()
$accountId = '{0}/providers/Microsoft.Storage/storageAccounts/rst{1}' -f $twinGroupId, $suffix
$containerId = '{0}/blobServices/default/containers/restored' -f $accountId
$requestedAt = [datetime]::UtcNow
$completed = $false
try {
    $itemId = [string]$Options['protectedItemId']
    $item = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version=2026-10-01' -f $itemId)
    $point = Invoke-ScanAzRest -Context $Context -Uri ('{0}/recoveryPoints/{1}?api-version=2026-10-01' -f $itemId, $Options['recoveryPointName'])
    # The vault is named by the id of the protected item, up to its backupFabrics segment: the vaultId of the item is a URL and is never copied.
    $vaultId = ([string]$item.id).Substring(0, ([string]$item.id).IndexOf('/backupFabrics/', [System.StringComparison]::OrdinalIgnoreCase))

    $accountRef = Add-RestoreCleanupRef -Context $Context -Kind 'storage-account' -ResourceId $accountId
    $tag = Get-ForgeRunTag -RunId $Context.RunId -TtlMinutes $Context.Extension.TtlMinutes
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $accountId, $storageApi) -Method PUT -Body @{ location = $Context.Twin.Region; tags = $tag; properties = @{ purpose = 'restored' } }
    $jobStartedAt = [datetime]::UtcNow
    $null = Wait-ProvisioningSucceeded -ResourceId $accountId
    $jobCompletedAt = [datetime]::UtcNow
    # A property of the account that the provider switches after it exists (Cosmos DB switches local authentication off the same way): a PATCH of what it made.
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $accountId, $storageApi) -Method PATCH -Body @{ properties = @{ allowSharedKeyAccess = $false } }
    # A child of the account: no ref of its own and no tags, because the ref of the account stands for it and the run tags of the account prove who owns it.
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $containerId, $storageApi) -Method PUT -Body @{ properties = @{ publicAccess = 'None' } }
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $containerId, $storageApi)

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
        restoredRefs   = @([pscustomobject]@{ kind = 'storage-account'; shape = 'files'; resourceId = $accountId; restorePointId = [string]$point.id; sourceVaultId = $vaultId })
        cleanupRefs    = @($accountRef)
        preflight      = [pscustomobject]@{ checks = @(Get-PreflightCheck) }
        cost           = [pscustomobject]@{}
    }
}
finally {
    if (-not $completed -and @($Context.Restore.CleanupRefs).Count -gt 0) {
        $null = Invoke-RestoreCleanup -CleanupRefs @($Context.Restore.CleanupRefs) -Context $Context
    }
}
