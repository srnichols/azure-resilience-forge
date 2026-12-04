#Requires -Version 7.4

# MUTANT of service-named-good (tests only): it hands over a scope-level ref whose handler is greedy. The ref has the kind
# scope-set-greedy, so the cleanup deletes every resource of the group that is tagged for the run (a NIC that the job did not list included) and then
# tries to delete the group, instead of removing only the resources that the job lists. The service-named part of the provider suite must fail it on the
# check that exactly the resources of the job are removed and the others survive. Everything else is as in service-named-good.ps1.
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop

$providerId = 'mutant-service-named-greedy-handler'
$providerKind = 'native'
$recoverySource = 'azure-backup'
$jobApi = '2024-01-01'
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
$jobUri = '/subscriptions/{0}/providers/Forge.Test/jobs/job{1}?api-version={2}' -f $Context.Twin.SubscriptionId, $suffix, $jobApi
$handlerRoot = Join-Path $PSScriptRoot '..' 'cleanup'
$requestedAt = [datetime]::UtcNow
$completed = $false
try {
    $itemId = [string]$Options['protectedItemId']
    $item = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version=2026-10-01' -f $itemId)
    $point = Invoke-ScanAzRest -Context $Context -Uri ('{0}/recoveryPoints/{1}?api-version=2026-10-01' -f $itemId, $Options['recoveryPointName'])
    $vaultId = ([string]$item.id).Substring(0, ([string]$item.id).IndexOf('/backupFabrics/', [System.StringComparison]::OrdinalIgnoreCase))

    # The mutation: the kind of the ref is the greedy handler.
    $groupRef = Add-RestoreCleanupRef -Context $Context -Kind 'scope-set-greedy' -ResourceId $twinGroupId -Proof @{ requestedAt = (ConvertTo-IsoUtc -Value $requestedAt) }
    $job = Invoke-ScanAzRest -Context $Context -Uri $jobUri -Method PUT -Body @{ properties = @{ target = $twinGroupId; recoveryPointId = [string]$point.id } }
    $null = Set-RestoreCleanupProof -Context $Context -Kind 'scope-set-greedy' -ResourceId $twinGroupId -Proof @{ jobId = [string]$job.name }
    $jobStartedAt = [datetime]::UtcNow
    $status = Invoke-ScanAzRest -Context $Context -Uri $jobUri
    $jobCompletedAt = [datetime]::UtcNow
    $restored = @(@($status.properties.resources) | ForEach-Object {
            [pscustomobject]@{ kind = 'disk'; shape = 'vm-disk'; resourceId = [string]$_; restorePointId = [string]$point.id; sourceVaultId = $vaultId }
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
        jobStartedAt   = (ConvertTo-IsoUtc -Value $jobStartedAt)
        jobCompletedAt = (ConvertTo-IsoUtc -Value $jobCompletedAt)
        dataReadyAt    = (ConvertTo-IsoUtc -Value $jobCompletedAt)
        restoredRefs   = $restored
        cleanupRefs    = @($groupRef)
        preflight      = [pscustomobject]@{ checks = @(Get-PreflightCheck) }
        cost           = [pscustomobject]@{}
    }
}
finally {
    if (-not $completed -and @($Context.Restore.CleanupRefs).Count -gt 0) {
        $null = Invoke-RestoreCleanup -CleanupRefs @($Context.Restore.CleanupRefs) -Context $Context -HandlerRoot $handlerRoot
    }
}
