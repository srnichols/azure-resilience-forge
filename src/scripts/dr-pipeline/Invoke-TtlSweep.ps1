#Requires -Version 7.4

<#
.SYNOPSIS
    The TTL sweeper job: finds expired drill resources by their run proof and, in apply mode only, removes them. Report mode is the default.

.DESCRIPTION
    Reads FORGE_SWEEPER_MODE (report or apply, default report; the -Apply switch asks for apply as well), FORGE_SWEEP_RESOURCE_GROUPS (comma-separated; -ResourceGroup wins; empty
    means every unprotected group), FORGE_PROTECTED_RGS (comma-separated names that are never touched, on top of the protected list of Invoke-TtlCleanup.ps1), FORGE_MAX_RUN_MINUTES
    (the stale bound of a running drill and the deadline of this job, default 300) and FORGE_WORKSPACE_RESOURCE_ID (the workspace that holds the drill.started records). The
    subscription is -SubscriptionId, else FORGE_SUBSCRIPTION_ID, else the one in the workspace resource id.

    The sweeper sends no delete of its own: Tier-2 items go through Invoke-RestoreCleanup and a whole twin group through Invoke-TtlCleanup.ps1 after the child guard, then
    Assert-NoOrphans.ps1 runs for every run that was touched. It writes lifecycle events to standard output (sweep.completed, sweep.leftover, sweep.refused) and the report as JSON
    (the success stream, and -ReportPath when given).

    Exit codes: 0 clean (every report-mode run too), 1 at least one leftover or failed item (event sweep.leftover) or an unforeseen failure, 2 refused (more than -MaxDeletions
    deletions: event sweep.refused, reason max-deletions) or invalid input. -WhatIf in apply mode passes -WhatIf to the executor and -DryRun to the child script. The job sets
    replicaRetryLimit 0: a leftover exits 1 and the next tick retries.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Apply,
    [string[]]$ResourceGroup,
    [string]$RunId,
    [ValidateRange(1, 1000)][int]$MaxDeletions = 25,
    [string]$SubscriptionId,
    [string]$WorkspaceResourceId,
    [string]$ReportPath,
    [string]$ArtifactsDir,
    [string]$CleanupScript = (Join-Path $PSScriptRoot 'Invoke-TtlCleanup.ps1'),
    [string]$OrphanScript = (Join-Path $PSScriptRoot 'Assert-NoOrphans.ps1')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'lib' 'DrillLifecycle.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib' 'TtlSweeper.psm1')

function Get-EnvironmentList {
    param([string]$Name)
    $value = [System.Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($value)) { return [string[]]@() }
    [string[]]@($value.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_.Length -gt 0 })
}

try {
    $mode = 'report'
    $modeText = [System.Environment]::GetEnvironmentVariable('FORGE_SWEEPER_MODE')
    if (-not [string]::IsNullOrEmpty($modeText)) {
        if ($modeText -cnotin @('report', 'apply')) { throw [System.ArgumentException]::new('invalid-mode') }
        $mode = $modeText
    }
    if ($Apply) { $mode = 'apply' }

    $groups = $ResourceGroup
    if (-not $PSBoundParameters.ContainsKey('ResourceGroup')) { $groups = @(Get-EnvironmentList -Name 'FORGE_SWEEP_RESOURCE_GROUPS') }
    $protected = @(Get-EnvironmentList -Name 'FORGE_PROTECTED_RGS')
    $maxRunMinutes = 300
    $maxText = [System.Environment]::GetEnvironmentVariable('FORGE_MAX_RUN_MINUTES')
    if (-not [string]::IsNullOrEmpty($maxText) -and (-not [int]::TryParse($maxText, [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$maxRunMinutes) -or $maxRunMinutes -lt 1 -or $maxRunMinutes -gt 1440)) {
        throw [System.ArgumentException]::new('invalid-max-run-minutes')
    }
    if (-not $PSBoundParameters.ContainsKey('WorkspaceResourceId')) { $WorkspaceResourceId = [string][System.Environment]::GetEnvironmentVariable('FORGE_WORKSPACE_RESOURCE_ID') }
    if (-not $PSBoundParameters.ContainsKey('SubscriptionId')) { $SubscriptionId = [string][System.Environment]::GetEnvironmentVariable('FORGE_SUBSCRIPTION_ID') }
    if ([string]::IsNullOrEmpty($SubscriptionId) -and $WorkspaceResourceId -match '^/subscriptions/(?<sub>[0-9A-Fa-f-]{36})/') { $SubscriptionId = $Matches['sub'] }
    if ([string]::IsNullOrEmpty($SubscriptionId)) { throw [System.ArgumentException]::new('subscription-needed') }
    if ([string]::IsNullOrEmpty($ArtifactsDir)) { $ArtifactsDir = Join-Path ([System.IO.Path]::GetTempPath()) ('ttl-sweep-' + [guid]::NewGuid().ToString('N')) }

    $call = New-DrillCallContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes($maxRunMinutes)) -SubscriptionId $SubscriptionId -WorkspaceResourceId $WorkspaceResourceId
    $arguments = @{
        Context        = $call
        SubscriptionId = $SubscriptionId
        Mode           = $mode
        ProtectedGroup = $protected
        MaxRunMinutes  = $maxRunMinutes
        MaxDeletions   = $MaxDeletions
        CleanupScript  = $CleanupScript
        OrphanScript   = $OrphanScript
        ArtifactsDir   = $ArtifactsDir
    }
    if (@($groups).Count -gt 0) { $arguments['ResourceGroup'] = [string[]]$groups }
    if (-not [string]::IsNullOrEmpty($RunId)) { $arguments['RunId'] = $RunId }
    $result = Invoke-TtlSweepRun @arguments -WhatIf:$WhatIfPreference
    $json = ConvertTo-Json -InputObject $result.Report -Depth 6
    if (-not [string]::IsNullOrEmpty($ReportPath)) { [System.IO.File]::WriteAllText($ReportPath, $json, [System.Text.UTF8Encoding]::new($false)) }
    $json
    exit $result.ExitCode
}
catch {
    # A refusal of the input (exit 2) or an unforeseen failure (exit 1, so that the next tick retries): one line with a token or the type of the error, never a message, which could hold a value.
    $detail = $_.Exception.GetType().Name
    if ($_.Exception -is [DrillLifecycleError]) { $detail = [string]$_.Exception.Reason }
    elseif ($_.Exception -is [System.ArgumentException] -and $_.Exception.Message -cmatch '^[a-z][a-z0-9-]{0,63}\z') { $detail = $_.Exception.Message }
    [System.Console]::Error.WriteLine('Invoke-TtlSweep.ps1 stopped: ' + $detail)
    exit $(if ($_.Exception -is [System.ArgumentException] -or $_.Exception -is [DrillLifecycleError]) { 2 } else { 1 })
}
