#Requires -Version 7.4

# Reference restore provider of the suite v2.2 (tests only): a GOOD provider whose restore makes a resource that cannot carry a tag and holds a temporary role for the length of its
# work, shaped like the MARS restore of the hybrid-connect group. It passes the generic provider suite against tests/stage-framework/fixtures/restore/provider-suite-v2/blob-restore, and ProviderSuiteV2.Providers.Tests.ps1
# shows that a one-line change of each kind below, and a fixture that does not say what the provider does, make the suite fail it.
#
# The restore makes ONE blob container in a storage account of the twin that existed before the run. A container carries metadata and never a tag, so it is marked with the container metadata of
# the run tag (ConvertTo-ContainerMetadata) and the fixture declares it, with its reason, in expected.untaggable; its cleanup ref is recorded BEFORE the PUT that makes it, and the handler of its kind
# proves it by the metadata name drillId. The work under the container is done while the call holds a role assignment at the container (Invoke-WithRestoreRole of the stage-module framework): the helper names the
# assignment with a NEW GUID for every call and revokes it in its own finally block, so the paths of the PUTs of a second call differ from those of the first by design, and the fixture says so in
# expected.idempotence (left-behind). The assignment carries no tag either (its description proves it) and is declared in expected.untaggable too. Its finally block removes the container only when the
# call did not complete, through Invoke-RestoreCleanup and the handler of the kind; it never writes a delete of its own.
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'ForgeRunTag.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'RestoreRole.psm1') -ErrorAction Stop

$providerId = 'blob-restore-good'
$providerKind = 'native'
$recoverySource = 'azure-backup'
$storageApi = '2026-09-01'
$twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup
$accountId = '{0}/providers/Microsoft.Storage/storageAccounts/{1}' -f $twinGroupId, $Options['targetAccountName']

function Get-PreflightCheck {
    try {
        $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $accountId, $storageApi)
        [pscustomobject]@{ id = 'target-account'; state = 'pass'; reason = $null }
    }
    catch { [pscustomobject]@{ id = 'target-account'; state = 'unavailable'; reason = 'none' } }
}

function ConvertTo-IsoUtc {
    param([Parameter(Mandatory)][object]$Value)
    ([datetime]$Value).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

if ($Preflight) { return [pscustomobject]@{ checks = @(Get-PreflightCheck) } }

$handlerRoot = Join-Path $PSScriptRoot '..' 'cleanup-v2'
$containerName = 'restore-' + $Context.RunId
$containerId = '{0}/blobServices/default/containers/{1}' -f $accountId, $containerName
$requestedAt = [datetime]::UtcNow
$completed = $false
try {
    $itemId = [string]$Options['protectedItemId']
    $item = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version=2026-10-01' -f $itemId)
    $point = Invoke-ScanAzRest -Context $Context -Uri ('{0}/recoveryPoints/{1}?api-version=2026-10-01' -f $itemId, $Options['recoveryPointName'])
    # The vault is named by the id of the protected item, up to its backupFabrics segment: the vaultId of the item is a URL and is never copied.
    $vaultId = ([string]$item.id).Substring(0, ([string]$item.id).IndexOf('/backupFabrics/', [System.StringComparison]::OrdinalIgnoreCase))

    $containerRef = Add-RestoreCleanupRef -Context $Context -Kind 'suite-blob-container' -ResourceId $containerId
    $metadata = ConvertTo-ContainerMetadata -RunTag (Get-ForgeRunTag -RunId $Context.RunId -TtlMinutes $Context.Extension.TtlMinutes)
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $containerId, $storageApi) -Method PUT -Body @{ properties = @{ metadata = $metadata; publicAccess = 'None' } }
    $jobStartedAt = [datetime]::UtcNow
    # The work that needs the role (the host writes the restored files into the container): the probe is the work itself, so it answers yes.
    $held = Invoke-WithRestoreRole -PrincipalId ([string]$Options['hostPrincipalId']) -Scope $containerId -RoleDefinition ([string]$Options['roleDefinitionId']) -Probe { $true } -Context $Context -ScriptBlock {
        Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $containerId, $storageApi)
    }
    if ($held.State -cne 'completed') { throw [System.InvalidOperationException]::new('The role that lets the host write could not be held for the call.') }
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
        restoredRefs   = @([pscustomobject]@{ kind = 'blob-container'; shape = 'files'; resourceId = $accountId; container = $containerName; restorePointId = [string]$point.id; sourceVaultId = $vaultId })
        cleanupRefs    = @($containerRef)
        preflight      = [pscustomobject]@{ checks = @(Get-PreflightCheck) }
        cost           = [pscustomobject]@{}
    }
}
finally {
    if (-not $completed -and @($Context.Restore.CleanupRefs).Count -gt 0) {
        $null = Invoke-RestoreCleanup -CleanupRefs @($Context.Restore.CleanupRefs) -Context $Context -HandlerRoot $handlerRoot
    }
}
