#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module storage-mover-ingest (protect stage): the health of the Azure Storage Mover ingest, read-only.

.DESCRIPTION
    Takes the stage-module entrypoint (-Context, -Options, -Preflight). The reading and the result are the work of Get-StorageMoverIngestResult in
    lib/IngestPath.psm1: Storage Movers, agents, projects, job definitions and job runs through Invoke-ScanAzRest with GET only; the findings
    ingest-job-failed, ingest-agent-offline and ingest-stale; the lag as the measurement ingest.lag and never as a finding.

    -Preflight answers one row, customer-config, from the options alone (rpoTarget and storageMoverId): the other prerequisites of the descriptor
    (role, no-ingest-run, agent-offline, engine-error) are known only by reading Azure, which a preflight never does. It has no side effect.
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
    $check = Test-IngestOption -Service storage-mover -Option $Options
    $row = [ordered]@{ id = 'customer-config'; ok = [bool]$check.Valid; kind = 'customer-config'; message = $(if ($check.Valid) { 'The options of the module are usable.' } else { 'An option is not usable: ' + ($check.Problem -join ', ') + '.' }) }
    if (-not $check.Valid) { $row['remediation'] = 'Set rpoTarget to a whole number and m, h or d (for example 4h), and storageMoverId to the resource id of a Storage Mover or leave it empty.' }
    return @([pscustomobject]$row)
}

Get-StorageMoverIngestResult -Context $Context -Option $Options -Now $Now
