#Requires -Version 7.4

# Reference restore provider of the suite v2 (tests only): a GOOD provider for a service that is a state machine, shaped like the Site Recovery test failover of the replication-restore group. It
# passes the generic provider suite against tests/stage-framework/fixtures/restore/provider-suite-v2/state-machine, and ProviderSuiteV2.Providers.Tests.ps1 shows that a one-line change of each kind
# below makes the suite fail it.
#
# The pre-flight only reads: the twin network and the replicated item. The restore starts ONE test failover with a POST that addresses the item (the item lives in the vault group, a source scope, and
# that POST is the one write that may go there). The test machine that the service makes is named by the service, so before the POST the provider records ONE cleanup ref for the ITEM (kind
# suite-machine, the proof requestedAt: the fixture says that this ref stands for the machine) and writes a lease into the artifacts folder; a second call for the same run finds the lease and
# starts nothing again. It waits for the job through a client module that has its own clock (a fixture can replace it, so a wait of minutes takes no time), tags the machine through the tags API (a
# merge: a failure to tag is a finding and never a failure of the restore) and hands the ref over; the restored ref names no source vault, because the group of the vault holds the ref and the
# executor would refuse it. Its finally block ends the test failover only when the call did not complete, through Invoke-RestoreCleanup and the handler of the kind, which sends the cleanup POST;
# the provider never sends it itself.
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'ForgeRunTag.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '..' 'lib' 'RefStateClient.psm1') -ErrorAction Stop

$providerId = 'state-machine-good'
$providerKind = 'native'
$recoverySource = 'azure-site-recovery'
$asrApi = '2026-10-01'
$twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup
$protectedItemId = [string]$Options['protectedItemId']
$vaultId = $protectedItemId.Substring(0, $protectedItemId.IndexOf('/replicationFabrics/', [System.StringComparison]::OrdinalIgnoreCase))

function ConvertTo-IsoUtc {
    param([Parameter(Mandatory)][object]$Value)
    ([datetime]$Value).ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-PreflightCheck {
    $checks = [System.Collections.Generic.List[object]]::new()
    try {
        $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version=2026-01-01' -f $Context.Twin.VnetId)
        $checks.Add([pscustomobject]@{ id = 'target-vnet'; state = 'pass'; reason = $null })
    }
    catch { $checks.Add([pscustomobject]@{ id = 'target-vnet'; state = 'unavailable'; reason = 'none' }) }
    $item = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $protectedItemId, $asrApi)
    if ([string]$item.properties.protectionState -ceq 'Protected') { $checks.Add([pscustomobject]@{ id = 'replication-item'; state = 'pass'; reason = $null }) }
    else { $checks.Add([pscustomobject]@{ id = 'replication-item'; state = 'unavailable'; reason = 'none' }) }
    $checks.ToArray()
}

if ($Preflight) { return [pscustomobject]@{ checks = @(Get-PreflightCheck) } }

function Get-LeasePath {
    if ([string]::IsNullOrEmpty([string]$Context.ArtifactsDir)) { return '' }
    Join-Path ([string]$Context.ArtifactsDir) ('suite-machine-{0}.json' -f $Context.RunId)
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
$findings = [System.Collections.Generic.List[object]]::new()
try {
    $point = Invoke-ScanAzRest -Context $Context -Uri ('{0}/recoveryPoints/{1}?api-version={2}' -f $protectedItemId, $Options['recoveryPointName'], $asrApi)
    $lease = Read-Lease
    if ($null -ne $lease) {
        # A second call for the same run: the lease says that the first call started the test failover, so nothing is started again.
        $requestedAt = ([datetime]$lease.requestedAt).ToUniversalTime()
        $jobId = [string]$lease.jobId
        $ref = Add-RestoreCleanupRef -Context $Context -Kind 'suite-machine' -ResourceId $protectedItemId -Proof @{ requestedAt = (ConvertTo-IsoUtc -Value $requestedAt); jobId = $jobId }
    }
    else {
        $ref = Add-RestoreCleanupRef -Context $Context -Kind 'suite-machine' -ResourceId $protectedItemId -Proof @{ requestedAt = (ConvertTo-IsoUtc -Value $requestedAt) }
        Write-Lease -Content @{ runId = [string]$Context.RunId; itemId = $protectedItemId; requestedAt = (ConvertTo-IsoUtc -Value $requestedAt); jobId = '' }
        $started = Invoke-ScanAzRest -Context $Context -Uri ('{0}/testFailover?api-version={1}' -f $protectedItemId, $asrApi) -Method POST -Body @{ properties = @{ failoverDirection = 'PrimaryToRecovery'; networkType = 'VmNetworkAsInput'; networkId = [string]$Context.Twin.VnetId } }
        $jobId = [string]$started.name
        $null = Set-RestoreCleanupProof -Context $Context -Kind 'suite-machine' -ResourceId $protectedItemId -Proof @{ jobId = $jobId }
        Write-Lease -Content @{ runId = [string]$Context.RunId; itemId = $protectedItemId; requestedAt = (ConvertTo-IsoUtc -Value $requestedAt); jobId = $jobId }
    }
    $job = Wait-RefJob -Context $Context -JobUri ('{0}/replicationJobs/{1}?api-version={2}' -f $vaultId, $jobId, $asrApi) -PollSeconds 30
    $item = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $protectedItemId, $asrApi)
    $machineId = '{0}/providers/Microsoft.Compute/virtualMachines/{1}' -f $twinGroupId, $item.properties.providerSpecificDetails.recoveryAzureVMName
    $machine = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version=2024-07-01' -f $machineId)
    $machineTag = $machine.PSObject.Properties['tags']
    $tagged = $null -ne $machineTag -and $null -ne $machineTag.Value -and $null -ne $machineTag.Value.PSObject.Properties['drillId']
    if (-not $tagged) {
        # The service made the machine with no tags. A failure to tag it is a finding: the restore is still complete, and the ref of the item ends the test failover.
        $tag = Get-ForgeRunTag -RunId $Context.RunId -TtlMinutes $Context.Extension.TtlMinutes
        try { $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}/providers/Microsoft.Resources/tags/default?api-version=2021-04-01' -f $machineId) -Method PATCH -Body @{ operation = 'Merge'; properties = @{ tags = $tag } } }
        catch { $findings.Add([pscustomobject]@{ id = 'tag-failed'; severity = 'medium'; category = 'configuration'; title = 'The run tags could not be written to the test machine'; resourceRef = $machineId }) }
    }

    $recoveryPoint = [ordered]@{ id = [string]$point.id; createdAt = (ConvertTo-IsoUtc -Value $point.properties.recoveryPointTime); tier = 'replica'; consistency = 'crash'; source = $recoverySource }
    $completed = $true
    [pscustomobject]@{
        provider       = [pscustomobject]@{ id = $providerId; version = '1.0.0'; kind = $providerKind }
        recoveryPoint  = [pscustomobject]$recoveryPoint
        requestedAt    = (ConvertTo-IsoUtc -Value $requestedAt)
        jobStartedAt   = (ConvertTo-IsoUtc -Value $job.properties.startTime)
        jobCompletedAt = (ConvertTo-IsoUtc -Value $job.properties.endTime)
        dataReadyAt    = (ConvertTo-IsoUtc -Value $job.properties.endTime)
        restoredRefs   = @([pscustomobject]@{ kind = 'vm'; shape = 'vm-disk'; resourceId = $machineId; restorePointId = [string]$point.id })
        cleanupRefs    = @($ref)
        findings       = $findings.ToArray()
        preflight      = [pscustomobject]@{ checks = @(Get-PreflightCheck) }
        cost           = [pscustomobject]@{}
    }
}
finally {
    if (-not $completed -and @($Context.Restore.CleanupRefs).Count -gt 0) {
        $null = Invoke-RestoreCleanup -CleanupRefs @($Context.Restore.CleanupRefs) -Context $Context -HandlerRoot $handlerRoot
    }
}
