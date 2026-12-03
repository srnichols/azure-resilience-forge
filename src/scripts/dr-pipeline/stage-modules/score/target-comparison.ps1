#Requires -Version 7.4

<#
.SYNOPSIS
    The target-comparison stage module (stage score): the measured RTO and RPO against the targets of the manifest, as findings.

.DESCRIPTION
    Follows the module entrypoint: -Context, -Options and -Preflight. A normal run returns one native stage-module result for the module target-comparison in the stage
    score. It reads Context.Extension.Measured (the measured-recovery object that Get-MeasuredRecovery built, handed over by Stage 6) and nothing else of the extension, calls nothing outside the
    process and writes no file.

    For each row of the comparison it writes: a finding of severity high and category recovery for a verdict missed (the workload, the measured value and the target in minutes, and the
    source and the confidence of the measurement), a finding of severity info and category recovery for a verdict unknown (naming its reason), and nothing for met. The finding ids are
    target-missed-<n> and target-unknown-<n>, n being the 1-based position of the row in comparison[]. The coverage is complete, its scope the rows. The module adds no measurement and no
    name; it is advisory and never required, and the ScoreV2 engine does not read it (a stage score result that is not a corroboration module is not read at all): it is information for
    the operator and for the telemetry.

    A Measured that is null, absent or not a measured-recovery object (no list of comparison rows of the shape that the measured-recovery contract gives) is unavailable(input-format), and so is a row that cannot be read.
    The module takes no option: an option that is given is unavailable(customer-config). It never throws; anything unexpected is unavailable(engine-error) with no text.

    -WhatIf. The module has nothing to withhold under -WhatIf, because it changes nothing: the common parameter is accepted and this script does not look at it. It makes no ShouldProcess
    call; the suppression below is the one that rto-collector.ps1 and defender-ti.ps1 carry for the same reason.

.PARAMETER Context
    The stage context (New-StageContext) of the second call of Stage 6. Extension.Measured is read; nothing is changed.

.PARAMETER Options
    None: the options schema of the descriptor is closed and empty.

.PARAMETER Preflight
    Returns the prerequisite rows, which are none, and does nothing else.

.EXAMPLE
    & ./target-comparison.ps1 -Context $context -Options @{}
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

# A plain import without a forced reload: a test that mocks a function of the module keeps its mock.
$libDir = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'lib'
Import-Module (Join-Path $libDir 'StageModule.Common.psm1')

$moduleId = 'target-comparison'
$verdictWord = @('met', 'missed', 'unknown')
$metricWord = @('rto', 'rpo')

function Test-ComparisonRecord {
    # A record: a dictionary or a custom object (what ConvertFrom-Json makes).
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $false }
    if ($Value -is [System.Collections.IDictionary]) { return $true }
    $Value.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]
}

function Get-ComparisonMember {
    # The value of the member of exactly this name, or $null when it is absent. A list value stays a list, so call this without @().
    param([Parameter(Mandatory)][object]$Record, [Parameter(Mandatory)][string]$Name)

    if ($Record -is [System.Collections.IDictionary]) {
        foreach ($key in $Record.Keys) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::Ordinal)) { return , $Record[$key] }
        }
        return $null
    }
    foreach ($property in $Record.PSObject.Properties) {
        if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { return , $property.Value }
    }
    $null
}

function ConvertTo-ComparisonDuration {
    # A finite number of seconds, zero or more, as a [double]; $null for anything else.
    param([AllowNull()][object]$Value)

    $isNumber = ($Value -is [double]) -or ($Value -is [int]) -or ($Value -is [long]) -or ($Value -is [decimal]) -or ($Value -is [single]) -or ($Value -is [int16]) -or ($Value -is [byte])
    if (-not $isNumber) { return $null }
    $seconds = [double]$Value
    if ([double]::IsNaN($seconds) -or [double]::IsInfinity($seconds) -or $seconds -lt 0.0) { return $null }
    $seconds
}

function Get-ComparisonMinute {
    # Seconds as minutes with at most two decimals, written with the invariant culture.
    param([Parameter(Mandatory)][double]$Seconds)

    ([math]::Round($Seconds / 60.0, 2)).ToString('0.##', [System.Globalization.CultureInfo]::InvariantCulture)
}

function Read-ComparisonRow {
    # The rows of the comparison of a measured-recovery object as plain values, or $null when the object is none or a row cannot be read. The list is handed back as the one value it is.
    param([AllowNull()][object]$Measured)

    if (-not (Test-ComparisonRecord -Value $Measured)) { return $null }
    $rows = Get-ComparisonMember -Record $Measured -Name 'comparison'
    if ($rows -isnot [System.Collections.IList]) { return $null }
    $list = [System.Collections.Generic.List[object]]::new()
    $position = 0
    foreach ($row in $rows) {
        $position++
        if (-not (Test-ComparisonRecord -Value $row)) { return $null }
        $workload = Get-ComparisonMember -Record $row -Name 'workload'
        $metric = Get-ComparisonMember -Record $row -Name 'metric'
        $verdict = Get-ComparisonMember -Record $row -Name 'verdict'
        if ($workload -isnot [string] -or $workload.Length -eq 0) { return $null }
        if ($metric -isnot [string] -or $metricWord -cnotcontains $metric) { return $null }
        if ($verdict -isnot [string] -or $verdictWord -cnotcontains $verdict) { return $null }
        $entry = [ordered]@{ Position = $position; Workload = $workload; Metric = $metric; Verdict = $verdict; Value = 0.0; Target = 0.0; Source = ''; Confidence = ''; Reason = '' }
        if ([string]::Equals($verdict, 'missed', [System.StringComparison]::Ordinal)) {
            $value = ConvertTo-ComparisonDuration -Value (Get-ComparisonMember -Record $row -Name 'valueSeconds')
            $target = ConvertTo-ComparisonDuration -Value (Get-ComparisonMember -Record $row -Name 'targetSeconds')
            $source = Get-ComparisonMember -Record $row -Name 'source'
            $confidence = Get-ComparisonMember -Record $row -Name 'confidence'
            if ($null -eq $value -or $null -eq $target -or $source -isnot [string] -or $confidence -isnot [string]) { return $null }
            $entry['Value'] = $value
            $entry['Target'] = $target
            $entry['Source'] = $source
            $entry['Confidence'] = $confidence
        }
        elseif ([string]::Equals($verdict, 'unknown', [System.StringComparison]::Ordinal)) {
            $reason = Get-ComparisonMember -Record $row -Name 'reason'
            if ($reason -isnot [string] -or $reason.Length -eq 0) { return $null }
            $entry['Reason'] = $reason
        }
        $list.Add([pscustomobject]$entry)
    }
    , $list.ToArray()
}

function Get-ComparisonFinding {
    # The findings of the rows. -Plain leaves the workload label out of the titles (the fallback for a label that the result check refuses).
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row, [switch]$Plain)

    $finding = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $Row) {
        $label = if ($Plain) { "row $($row.Position)" } else { "workload '$($row.Workload)'" }
        if ([string]::Equals($row.Verdict, 'missed', [System.StringComparison]::Ordinal)) {
            $title = "Target missed for $label ($($row.Metric)): measured $(Get-ComparisonMinute -Seconds $row.Value) min, target $(Get-ComparisonMinute -Seconds $row.Target) min (source $($row.Source), confidence $($row.Confidence))"
            $finding.Add(@{ id = "target-missed-$($row.Position)"; severity = 'high'; category = 'recovery'; title = $title })
        }
        elseif ([string]::Equals($row.Verdict, 'unknown', [System.StringComparison]::Ordinal)) {
            $title = "Target not decided for $label ($($row.Metric)): $($row.Reason)"
            $finding.Add(@{ id = "target-unknown-$($row.Position)"; severity = 'info'; category = 'recovery'; title = $title })
        }
    }
    , $finding.ToArray()
}

function Get-ComparisonResult {
    # One result of the module: complete over the rows, or a state with a reason.
    param(
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][ValidateSet('complete', 'unavailable', IgnoreCase = $false)][string]$State,
        [string]$Reason,
        [AllowEmptyCollection()][object[]]$Row = @(),
        [switch]$Plain
    )

    $argument = @{
        Stage         = 'score'
        ModuleId      = $moduleId
        ModuleVersion = '1.0.0'
        ModuleClass   = 'score-engine'
        Maturity      = 'ga'
        StartedAt     = $Started
        CompletedAt   = [datetime]::UtcNow
        CoverageState = $State
    }
    if ([string]::Equals($State, 'complete', [System.StringComparison]::Ordinal)) {
        $argument['Scope'] = @{ unit = 'target'; total = $Row.Count; inspected = $Row.Count; skipped = 0; timedOut = 0; failed = 0 }
        $argument['Finding'] = Get-ComparisonFinding -Row $Row -Plain:$Plain
    }
    else { $argument['Reason'] = $Reason }
    New-StageModuleResult @argument
}

if ($Preflight) { return }

$started = [datetime]::UtcNow
try {
    if ($Options.Count -gt 0) { return (Get-ComparisonResult -Started $started -State 'unavailable' -Reason 'customer-config') }
    $measured = $null
    $extension = $Context.PSObject.Properties['Extension']
    if ($null -ne $extension -and (Test-ComparisonRecord -Value $extension.Value)) { $measured = Get-ComparisonMember -Record $extension.Value -Name 'Measured' }
    $row = Read-ComparisonRow -Measured $measured
    if ($null -eq $row) { return (Get-ComparisonResult -Started $started -State 'unavailable' -Reason 'input-format') }
    try { return (Get-ComparisonResult -Started $started -State 'complete' -Row $row) }
    catch { return (Get-ComparisonResult -Started $started -State 'complete' -Row $row -Plain) }
}
catch { return (Get-ComparisonResult -Started $started -State 'unavailable' -Reason 'engine-error') }
