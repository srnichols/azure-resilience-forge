#Requires -Version 7.4

<#
.SYNOPSIS
    The ttl-sweeper stage module (stage score, class lifecycle-job): a read-only tag-coverage check of one drill. It never deletes anything.

.DESCRIPTION
    The sweeper that removes expired drill resources is the job Invoke-TtlSweep.ps1, and it is the only thing that removes anything. This module only tells a drill whether the
    resources of its twin resource group carry the run tags (drillId, forge-ttl-minutes and forge-expires-utc, every one of them naming this run), because a resource that
    lacks them can never be swept and so can never be told apart from a customer's resource. A gap is a finding with counts, never a silent pass: no resource name, no resource id and no
    tag value leaves this script.

    The result, one stage-result object (weight 0: it never moves a score):
      complete                    every resource of the twin group carries the run tags (an empty group counts: nothing is missing).
      partial (tag-missing)       some do not: one finding (category configuration, severity medium) with the counts; coverage.fraction is the share that carries the tags.
      unavailable (role)          the read was refused (HTTP 401 or 403): the job identity has no Reader role on the drill subscription.
      unavailable (timeout)       the deadline of the context passed.
      unavailable (engine-error)  the group could not be read for any other reason.

    The script sends GET calls only. -Preflight has no side effect, reads nothing and returns no check row: the one prerequisite (role) is the read of the body, and a check that costs
    as much as the check itself would only repeat it.

.PARAMETER Context
    The stage context of New-StageContext. The script reads SubscriptionId, TwinRg and RunId of it, and passes it to the wrappers, which read its DeadlineUtc.

.PARAMETER Options
    The module takes no option (the descriptor has none). The parameter is part of the entry point of every stage module.

.PARAMETER Preflight
    Returns no check row and touches nothing.
#>
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Options', Justification = 'Every stage module takes -Options; this module has no option.')]
[CmdletBinding()]
[OutputType([pscustomobject])]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($Preflight) { return }

Import-Module (Join-Path $PSScriptRoot '..' '..' 'lib' 'StageModule.Common.psm1')
Import-Module (Join-Path $PSScriptRoot '..' '..' 'lib' 'TtlSweeper.psm1')

$started = [datetime]::UtcNow
$common = @{ Stage = 'score'; ModuleId = 'ttl-sweeper'; ModuleClass = 'lifecycle-job'; Maturity = 'ga'; StartedAt = $started }
$coverage = Get-SweepTagCoverage -Context $Context -SubscriptionId ([string]$Context.SubscriptionId) -ResourceGroup ([string]$Context.TwinRg) -RunId ([string]$Context.RunId)

if (-not $coverage.Ok) {
    $reason = switch ($coverage.Reason) { 'role' { 'role' } 'timeout' { 'timeout' } default { 'engine-error' } }
    New-StageModuleResult @common -CompletedAt ([datetime]::UtcNow) -CoverageState unavailable -Reason $reason
    return
}

$total = [int]$coverage.Total
$missing = [int]$coverage.Missing
if ($missing -eq 0) {
    New-StageModuleResult @common -CompletedAt ([datetime]::UtcNow) -CoverageState complete -Scope @{ unit = 'resource'; total = $total; inspected = $total; skipped = 0; timedOut = 0; failed = 0 }
    return
}

$finding = @{
    id          = 'tag-missing'
    severity    = 'medium'
    category    = 'configuration'
    title       = ('{0} of {1} resources of the twin resource group do not carry the run tags of this drill, so the TTL sweeper cannot remove them' -f $missing, $total)
    remediation = 'Tag every resource that a drill creates through Get-ForgeRunTag; the sweeper never removes a resource that lacks the run tags.'
}
New-StageModuleResult @common -CompletedAt ([datetime]::UtcNow) -CoverageState partial -Reason 'tag-missing' -Fraction (($total - $missing) / $total) `
    -Scope @{ unit = 'resource'; total = $total; inspected = $total; skipped = 0; timedOut = 0; failed = $missing } -Finding @($finding)
