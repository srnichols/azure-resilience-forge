#Requires -Version 7.4

# Reference restore provider of the suite v2.1 (tests only): a GOOD provider whose result ARM cannot see, shaped like the SQL Server on a virtual machine provider of the data-service-restore group. The restore
# puts a database INSIDE a virtual machine of the twin that existed before the run, so no resource that the restore made shows in ARM: the refs, restored and cleanup, name the machine, and the fixture says
# so (expected.creation optional, with its reason). It passes the generic provider suite against tests/stage-framework/fixtures/restore/provider-suite-v2/vm-database, and ProviderSuiteV2.Providers.Tests.ps1
# shows that a one-line change of each kind below, and the fixture that does not say that creation is optional, make the suite fail it.
#
# The pre-flight only reads: the machine of the twin. The restore sends ONE POST that addresses the protected database in the vault (a source scope, and the one write that may go there), after the provider
# recorded ONE cleanup ref for the machine (kind suite-vm-database, the proofs databaseName and requestedAt) and added the jobId when the POST answered. It waits for the job through a client module that has its
# own clock, then reads the machine, and writes a lease into the artifacts folder: a second call for the same run finds the lease and restores nothing again. Its finally block runs the cleanup only when the
# call did not complete, through Invoke-RestoreCleanup and the handler of the kind, which removes no resource of ARM; the provider never writes a delete of its own.
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '..' 'lib' 'RefStateClient.psm1') -ErrorAction Stop

$providerId = 'vm-database-good'
$providerKind = 'native'
$recoverySource = 'azure-backup'
$backupApi = '2026-10-01'
$computeApi = '2024-07-01'
$twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup
$machineId = '{0}/providers/Microsoft.Compute/virtualMachines/{1}' -f $twinGroupId, $Options['vmName']
$protectedItemId = [string]$Options['protectedItemId']
$vaultId = $protectedItemId.Substring(0, $protectedItemId.IndexOf('/backupFabrics/', [System.StringComparison]::OrdinalIgnoreCase))
$databaseName = [string]$Options['databaseName']

function ConvertTo-IsoUtc {
    param([Parameter(Mandatory)][object]$Value)
    ([datetime]$Value).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-PreflightCheck {
    try {
        $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $machineId, $computeApi)
        [pscustomobject]@{ id = 'target-vm'; state = 'pass'; reason = $null }
    }
    catch { [pscustomobject]@{ id = 'target-vm'; state = 'unavailable'; reason = 'none' } }
}

if ($Preflight) { return [pscustomobject]@{ checks = @(Get-PreflightCheck) } }

function Get-LeasePath {
    if ([string]::IsNullOrEmpty([string]$Context.ArtifactsDir)) { return '' }
    Join-Path ([string]$Context.ArtifactsDir) ('sql-vm-restore-{0}.json' -f $Context.RunId)
}

function Read-Lease {
    $path = Get-LeasePath
    if ($path.Length -eq 0 -or -not [System.IO.File]::Exists($path)) { return $null }
    ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path))
}

function Write-Lease {
    param([Parameter(Mandatory)][hashtable]$Content)
    $path = Get-LeasePath
    if ($path.Length -gt 0) { [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $Content -Compress), [System.Text.UTF8Encoding]::new($false)) }
}

$handlerRoot = Join-Path $PSScriptRoot '..' 'cleanup-v2'
$requestedAt = Get-RefInstant
$completed = $false
try {
    $point = Invoke-ScanAzRest -Context $Context -Uri ('{0}/recoveryPoints/{1}?api-version={2}' -f $protectedItemId, $Options['recoveryPointName'], $backupApi)
    $lease = Read-Lease
    if ($null -ne $lease) {
        # A second call for the same run: the lease says that the first call restored the database, so nothing is restored again.
        $requestedAt = ([datetime]$lease.requestedAt).ToUniversalTime()
        $jobStartedAt = $lease.jobStartedAt
        $jobCompletedAt = $lease.jobCompletedAt
        $ref = Add-RestoreCleanupRef -Context $Context -Kind 'suite-vm-database' -ResourceId $machineId -Proof @{ databaseName = $databaseName; requestedAt = (ConvertTo-IsoUtc -Value $requestedAt); jobId = [string]$lease.jobId }
    }
    else {
        $ref = Add-RestoreCleanupRef -Context $Context -Kind 'suite-vm-database' -ResourceId $machineId -Proof @{ databaseName = $databaseName; requestedAt = (ConvertTo-IsoUtc -Value $requestedAt) }
        $restoreUri = '{0}/recoveryPoints/{1}/restore?api-version={2}' -f $protectedItemId, $Options['recoveryPointName'], $backupApi
        $trigger = Invoke-ScanAzRest -Context $Context -Uri $restoreUri -Method POST -Body @{ properties = @{ objectType = 'AzureWorkloadSQLPointInTimeRestoreRequest'; recoveryType = 'AlternateLocation'; targetVirtualMachineId = $machineId; databaseName = $databaseName } }
        $jobId = [string]$trigger.properties.jobId
        $null = Set-RestoreCleanupProof -Context $Context -Kind 'suite-vm-database' -ResourceId $machineId -Proof @{ jobId = $jobId }
        $job = Wait-RefJob -Context $Context -JobUri ('{0}/backupJobs/{1}?api-version={2}' -f $vaultId, $jobId, $backupApi) -PollSeconds 30
        $jobStartedAt = $job.properties.startTime
        $jobCompletedAt = $job.properties.endTime
        Write-Lease -Content @{ runId = [string]$Context.RunId; requestedAt = (ConvertTo-IsoUtc -Value $requestedAt); jobId = $jobId; jobStartedAt = (ConvertTo-IsoUtc -Value $jobStartedAt); jobCompletedAt = (ConvertTo-IsoUtc -Value $jobCompletedAt) }
    }
    # The database lives inside the machine: the read of the machine tells that it is still there to hold it.
    $machine = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $machineId, $computeApi)
    if (-not [string]::Equals(([string]$machine.id).TrimEnd('/'), $machineId, [System.StringComparison]::OrdinalIgnoreCase)) { throw [System.InvalidOperationException]::new('The machine that holds the restored database was not found.') }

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
    $recoveryPoint['consistency'] = 'application'
    $recoveryPoint['source'] = $recoverySource

    $completed = $true
    [pscustomobject]@{
        provider       = [pscustomobject]@{ id = $providerId; version = '1.0.0'; kind = $providerKind }
        recoveryPoint  = [pscustomobject]$recoveryPoint
        requestedAt    = (ConvertTo-IsoUtc -Value $requestedAt)
        jobStartedAt   = (ConvertTo-IsoUtc -Value $jobStartedAt)
        jobCompletedAt = (ConvertTo-IsoUtc -Value $jobCompletedAt)
        dataReadyAt    = (ConvertTo-IsoUtc -Value $jobCompletedAt)
        restoredRefs   = @([pscustomobject]@{ kind = 'sql-database'; shape = 'database'; resourceId = $machineId; restorePointId = [string]$point.id; sourceVaultId = $vaultId })
        cleanupRefs    = @($ref)
        preflight      = [pscustomobject]@{ checks = @(Get-PreflightCheck) }
        cost           = [pscustomobject]@{}
    }
}
finally {
    if (-not $completed -and @($Context.Restore.CleanupRefs).Count -gt 0) {
        $null = Invoke-RestoreCleanup -CleanupRefs @($Context.Restore.CleanupRefs) -Context $Context -HandlerRoot $handlerRoot
    }
}
