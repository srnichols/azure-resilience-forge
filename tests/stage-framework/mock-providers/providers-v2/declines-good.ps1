#Requires -Version 7.4

# Reference restore provider of the suite v2.3 (tests only): a GOOD provider that never restores in its phase, by design, shaped like the MABS restore of the hybrid-connect group (no scriptable
# restore of Azure Backup Server is documented, so the provider answers its pre-flight and ends every run with a failure that says so). It passes the generic provider suite against
# tests/stage-framework/fixtures/restore/provider-suite-v2/declines, which says so in expected.restore (declines, with its reason) and declares the two kinds of scenario that such a provider can show: an
# unavailable pre-flight and a declined run. ProviderSuiteV2.Providers.Tests.ps1 shows that a one-line change of each kind below, and a fixture that does not say that the provider declines, make
# the suite fail it.
#
# The pre-flight only reads: the host machine that would run the restore (a GET of a virtual machine of the twin group) and the options. The run sends no write at all: it reads the same, returns a result
# whose failure is customer-config and whose finding is the manual steps, and records no cleanup ref and no restored ref, because nothing was made. Its finally block calls the executor only for a call
# that did not complete and holds refs, which this provider never does, so the executor is never reached; the provider never writes a delete of its own.
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop

$providerId = 'declines-good'
$providerKind = 'native'
$computeApi = '2024-03-01'
$hostId = [string]$Options['hostResourceId']

function Get-PreflightCheck {
    $checks = [System.Collections.Generic.List[object]]::new()
    $version = [string]$Options['serverVersion']
    $checks.Add([pscustomobject]@{ id = 'server-version'; state = $(if ($version -cmatch '^[0-9]+(\.[0-9]+){1,3}\z') { 'pass' } else { 'unavailable' }); reason = $(if ($version -cmatch '^[0-9]+(\.[0-9]+){1,3}\z') { $null } else { 'customer-config' }) })
    $hostReason = $null
    try {
        $hostMachine = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $hostId, $computeApi)
        if ([string]$hostMachine.properties.storageProfile.osDisk.osType -cne 'Windows') { $hostReason = 'not-windows' }
    }
    catch { $hostReason = 'host-unreadable' }
    $checks.Add([pscustomobject]@{ id = 'restore-host'; state = $(if ($null -eq $hostReason) { 'pass' } else { 'unavailable' }); reason = $hostReason })
    $checks.ToArray()
}

if ($Preflight) { return [pscustomobject]@{ checks = @(Get-PreflightCheck) } }

$completed = $false
try {
    # Nothing is restored: the run reads what the pre-flight reads, and ends with the failure that the fixture declares.
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $hostId, $computeApi)
    [pscustomobject]@{
        provider       = [pscustomobject]@{ id = $providerId; version = '1.0.0'; kind = $providerKind }
        recoveryPoint  = $null
        requestedAt    = $null
        jobStartedAt   = $null
        jobCompletedAt = $null
        dataReadyAt    = $null
        restoredRefs   = @()
        cleanupRefs    = @()
        failure        = [pscustomobject]@{ reason = 'customer-config'; detail = 'No scriptable restore of this service is documented, so the restore has to be done by hand: see the finding.' }
        findings       = @([pscustomobject]@{ id = 'restore-by-hand'; severity = 'info'; category = 'recovery'; title = 'The restore of this service is not scripted: the steps are in the runbook of the operator.' })
        preflight      = [pscustomobject]@{ checks = @(Get-PreflightCheck) }
        cost           = [pscustomobject]@{}
    }
}
finally {
    if (-not $completed -and @($Context.Restore.CleanupRefs).Count -gt 0) {
        $null = Invoke-RestoreCleanup -CleanupRefs @($Context.Restore.CleanupRefs) -Context $Context
    }
}
