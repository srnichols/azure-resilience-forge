#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module file-sync-ingest (protect stage): the health of the Azure File Sync ingest, read-only.

.DESCRIPTION
    Takes the stage-module entrypoint (-Context, -Options, -Preflight). The reading and the result are the work of Get-FileSyncIngestResult in
    lib/IngestPath.psm1: storage sync services, registered servers, sync groups and server endpoints through Invoke-ScanAzRest with GET only; the
    findings sync-unhealthy and server-endpoint-stale; the lag as the measurement ingest.lag and never as a finding.

    -Preflight answers one row, customer-config, from the options alone (rpoTarget and storageSyncServiceId): the other prerequisites of the
    descriptor (role, no-ingest-run, agent-offline, engine-error) are known only by reading Azure, which a preflight never does. It has no side effect.
    -Now is a seam for a test: the orchestrator never passes it.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight,
    [datetime]$Now = [datetime]::UtcNow
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$lib = Join-Path $PSScriptRoot '..' '..' 'lib'
Import-Module (Join-Path $lib 'ScanEngine.Common.psm1')
Import-Module (Join-Path $lib 'IngestPath.psm1')

if ($Preflight) {
    $check = Test-IngestOption -Service file-sync -Option $Options
    $row = [ordered]@{ id = 'customer-config'; ok = [bool]$check.Valid; kind = 'customer-config'; message = $(if ($check.Valid) { 'The options of the module are usable.' } else { 'An option is not usable: ' + ($check.Problem -join ', ') + '.' }) }
    if (-not $check.Valid) { $row['remediation'] = 'Set rpoTarget to a whole number and m, h or d (for example 4h), and storageSyncServiceId to the resource id of a storage sync service or leave it empty.' }
    return @([pscustomobject]$row)
}

Get-FileSyncIngestResult -Context $Context -Option $Options -Now $Now
