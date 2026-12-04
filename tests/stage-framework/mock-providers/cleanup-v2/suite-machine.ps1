# Mock cleanup handler of the kind suite-machine (tests only; suite v2): the ref of a test failover of a state machine, shaped like the handler of a Site Recovery provider. The kind has
# the neutral prefix suite- (suite v2.3), which no real provider can own: a core handler of a real kind would be run by the framework's own cleanup instead of this one.
# The ref is for the REPLICATED ITEM, which lives in a vault group: its resourceId is the item id and its proof holds requestedAt (an ISO 8601 UTC instant that the provider read before the
# start) and, once the start was answered, jobId. The test machine that the service makes has no ref of its own: the ref of the item stands for it, and the one thing that ends it is the cleanup POST that
# this handler sends to the item (there is no delete of the machine). The handler proves that the test failover that the item reports is the one of the run: a test failover is in progress, it is of the
# job in the proof when the proof has one, and it started at or after requestedAt. An item that reports no test failover has nothing to end. The file holds only functions.

function Get-SuiteMachineProof {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][string]$Name
    )

    foreach ($property in $Ref.PSObject.Properties) {
        if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { return $property.Value }
    }
    $null
}

function ConvertTo-SuiteMachineInstant {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    if ($Value -isnot [string]) { return $null }
    $parsed = [datetime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $parsed }
    $null
}

function Test-SuiteMachineProvenance {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanEngine.Common.psm1') -ErrorAction Stop
    $item = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version=2026-10-01' -f ([string]$Ref.resourceId).TrimEnd('/'))
    $current = $item.properties.currentScenario
    if ($null -eq $current -or [string]$current.scenarioName -cne 'TestFailover') { return [pscustomobject]@{ exists = $false; proven = $false; reason = 'no-test-failover' } }
    $requestedAt = ConvertTo-SuiteMachineInstant -Value (Get-SuiteMachineProof -Ref $Ref -Name 'requestedAt')
    if ($null -eq $requestedAt) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'no-requested-at' } }
    $jobId = Get-SuiteMachineProof -Ref $Ref -Name 'jobId'
    if ($jobId -is [string] -and $jobId.Length -gt 0 -and -not [string]::Equals([string]$current.jobId, $jobId, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'other-job' } }
    $startedAt = ConvertTo-SuiteMachineInstant -Value $current.startTime
    if ($null -eq $startedAt -or $startedAt -lt $requestedAt) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'older-than-request' } }
    [pscustomobject]@{ exists = $true; proven = $true; reason = $null }
}

function Remove-SuiteMachineResource {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The pinned signature of a handler has no ShouldProcess: the executor decides under -WhatIf and calls this function only for a proven ref.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Import-Module -Name (Join-Path $PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanEngine.Common.psm1') -ErrorAction Stop
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}/testFailoverCleanup?api-version=2026-10-01' -f ([string]$Ref.resourceId).TrimEnd('/')) -Method POST -Body @{ properties = @{ comments = ('forge run {0}' -f $Context.RunId) } }
    [pscustomobject]@{ state = 'removed'; reason = 'test-failover-ended' }
}
