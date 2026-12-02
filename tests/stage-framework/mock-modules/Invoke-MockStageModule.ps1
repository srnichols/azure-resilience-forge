#Requires -Version 7.4

<#
.SYNOPSIS
    The mock stage module: one implementation that serves six scenarios, called by thin entrypoints named by module id.

.DESCRIPTION
    A stage module script is named <module-id>.ps1 and takes the stage-module entrypoint: -Context, -Options and -Preflight. The scripts next to this
    file (mock-complete, mock-partial, mock-high-finding, mock-unavailable) and in faults/ (mock-throws, mock-slow) each call this file with
    their scenario and their id, so the orchestrator, which finds a script by the id of a profile row, can run all six. The result is built
    with New-StageModuleResult, so it is valid by construction, and the stage of the result is Context.Stage.

        complete       a complete result, two of two references inspected, no finding
        partial        a partial result for the reason timeout, six of ten inspected
        high-finding   a complete result with one high finding
        unavailable    an unavailable result for the reason customer-config
        throws         throws a plain error; Options.message is the text of it (the default has no secret in it)
        slow           waits until Context.DeadlineUtc has passed (at once when the context has none), then makes one Invoke-ScanAzRest call, which
                       raises ScanDeadlineExceeded before any az call; it gives up after 30 seconds, so a missing deadline cannot hang a run

    -Preflight returns one passing row and has no side effect. The script does no network I/O and writes nothing, and it imports the libraries
    without -Force.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('complete', 'partial', 'high-finding', 'unavailable', 'throws', 'slow', IgnoreCase = $false)][string]$Scenario,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,63}\z', Options = 'None')][string]$ModuleId,
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$lib = Join-Path $PSScriptRoot '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib'
Import-Module (Join-Path $lib 'ScanEngine.Common.psm1')
Import-Module (Join-Path $lib 'StageModule.Common.psm1')

if ($Preflight) {
    return @([pscustomobject]@{ id = 'mock-prereq'; ok = $true; kind = 'customer-config'; message = 'ready' })
}

$started = [datetime]::UtcNow
$stage = if ($null -ne $Context.PSObject.Properties['Stage']) { [string]$Context.Stage } else { 'protect' }

switch ($Scenario) {
    'throws' {
        $text = if ($Options.ContainsKey('message')) { [string]$Options['message'] } else { 'mock stage module failure' }
        throw $text
    }
    'slow' {
        $callContext = $Context
        $deadline = if ($null -ne $Context.PSObject.Properties['DeadlineUtc']) { $Context.DeadlineUtc } else { $null }
        if ($null -ne $deadline) {
            $limit = [datetime]::UtcNow.AddSeconds(30)
            while ([datetime]::UtcNow -lt ([datetime]$deadline).ToUniversalTime()) {
                if ([datetime]::UtcNow -gt $limit) { throw 'mock stage module slow: the deadline did not pass within 30 seconds.' }
                Start-Sleep -Milliseconds 25
            }
        }
        else {
            # No deadline: an expired copy, so that the wrapper still refuses the call before it could reach az.
            $callContext = $Context.PSObject.Copy()
            Add-Member -InputObject $callContext -NotePropertyName 'DeadlineUtc' -NotePropertyValue ([datetime]::UtcNow.AddSeconds(-1)) -Force
        }
        $null = Invoke-ScanAzRest -Context $callContext -Uri '/providers/Microsoft.Storage?api-version=2023-05-01'
        throw 'mock stage module slow: the wrapper call was not stopped by the deadline.'
    }
}

$common = @{ Stage = $stage; ModuleId = $ModuleId; ModuleVersion = '1.0.0'; Mode = 'advisory'; Required = $false; StartedAt = $started; CompletedAt = [datetime]::UtcNow }
switch ($Scenario) {
    'complete' {
        New-StageModuleResult @common -CoverageState complete -Scope @{ unit = 'restored-ref'; total = 2; inspected = 2; skipped = 0; timedOut = 0; failed = 0 }
    }
    'partial' {
        New-StageModuleResult @common -CoverageState partial -Reason timeout -Scope @{ unit = 'restored-ref'; total = 10; inspected = 6; skipped = 0; timedOut = 4; failed = 0 }
    }
    'high-finding' {
        New-StageModuleResult @common -CoverageState complete -Scope @{ unit = 'restored-ref'; total = 2; inspected = 2; skipped = 0; timedOut = 0; failed = 0 } -Finding @(@{ id = 'mock-high'; severity = 'high'; category = 'posture'; title = 'A mock high finding' })
    }
    'unavailable' {
        New-StageModuleResult @common -CoverageState unavailable -Reason customer-config
    }
}
