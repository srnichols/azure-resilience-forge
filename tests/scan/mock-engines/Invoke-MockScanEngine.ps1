#Requires -Version 7.4

<#
.SYNOPSIS
    The mock scan module: one script that serves six descriptor ids by the scenario in its options.

.DESCRIPTION
    Follows the scan-module-context entrypoint. Options.scenario (default complete) picks what it does and Options.engineId (default
    mock-<scenario>) is the engine id of the result:
        complete, partial, high-finding, unavailable   return a scan result read from the fixtures under
                                                       tests/scan/fixtures/engine-results, with engine.id set
        throws                                         throws a plain error
        slow                                           waits until Context.DeadlineUtc has passed (at once when the context
                                                       has none), then makes one Invoke-ScanAzRest call, which raises
                                                       ScanDeadlineExceeded before any az call
    -Preflight returns one passing row and has no side effects. The script does no network I/O and writes nothing.
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($Preflight) {
    return @([pscustomobject]@{ id = 'mock-prereq'; ok = $true; kind = 'customer-config'; message = 'ready' })
}

$scenario = if ($Options.ContainsKey('scenario')) { [string]$Options['scenario'] } else { 'complete' }
$engineId = if ($Options.ContainsKey('engineId')) { [string]$Options['engineId'] } else { "mock-$scenario" }
$fixtures = @{ 'complete' = 'valid-complete-clean'; 'partial' = 'valid-partial-timeouts'; 'high-finding' = 'valid-complete-high-finding'; 'unavailable' = 'valid-unavailable-prereq' }

if ([string]::Equals($scenario, 'throws', [System.StringComparison]::Ordinal)) { throw 'mock engine failure' }

if ([string]::Equals($scenario, 'slow', [System.StringComparison]::Ordinal)) {
    $deadlineProperty = $Context.PSObject.Properties['DeadlineUtc']
    $callContext = $Context
    if ($null -ne $deadlineProperty -and $null -ne $deadlineProperty.Value) {
        while ([datetime]::UtcNow -lt ([datetime]$deadlineProperty.Value).ToUniversalTime()) { Start-Sleep -Milliseconds 50 }
    }
    else {
        # No deadline: use an expired copy, so the wrapper still refuses the call before it could reach az.
        $callContext = $Context.PSObject.Copy()
        Add-Member -InputObject $callContext -NotePropertyName 'DeadlineUtc' -NotePropertyValue ([datetime]::UtcNow.AddSeconds(-1)) -Force
    }
    $null = Invoke-ScanAzRest -Context $callContext -Uri '/providers/Microsoft.Storage?api-version=2023-05-01'
    throw 'mock engine slow: the wrapper call was not stopped by the deadline'
}

if (-not $fixtures.ContainsKey($scenario)) { throw "Unknown mock scenario '$scenario'." }

# The dry-run builder copies this script into a scratch tree, so walk up to the folder that holds the fixtures
# instead of counting parents.
$root = $PSScriptRoot
while ($root -and -not (Test-Path -LiteralPath (Join-Path $root 'tests' 'scan' 'fixtures' 'engine-results'))) { $root = Split-Path -Parent $root }
if (-not $root) { throw 'The mock engine cannot find tests/scan/fixtures/engine-results above its own folder.' }
$result = Get-Content -LiteralPath (Join-Path $root 'tests' 'scan' 'fixtures' 'engine-results' "$($fixtures[$scenario]).json") -Raw | ConvertFrom-Json
$result.engine.id = $engineId
# ConvertFrom-Json reads an ISO date as a datetime; put the text back, so the result is what the contract says.
foreach ($name in @('startedAt', 'completedAt')) {
    if ($result.$name -is [datetime]) { $result.$name = $result.$name.ToUniversalTime().ToString('yyyy-MM-dd\THH:mm:ss.fff\Z', [System.Globalization.CultureInfo]::InvariantCulture) }
}
$result
