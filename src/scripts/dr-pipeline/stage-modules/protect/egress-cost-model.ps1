#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module egress-cost-model (protect stage): what the data of an ingest costs to move, from the egress estimate.

.DESCRIPTION
    Takes the stage-module entrypoint (-Context, -Options, -Preflight). It calls Get-ConnectEgressEstimate (lib/EgressCostModel.psm1) with the region of the
    context and the options, and maps the answer exactly, and never returns a score:

        estimated    coverage complete, cost.estimatedUsd and one info finding whose title is the report line (Format-ConnectEgressLine)
        unavailable  coverage unavailable(rate-missing), a cost with the volume and no estimatedUsd key (never 0, never a guess) and one info finding
                     that says that no estimate exists

    Options: dataGb (a number of GB, no default: without it the result is unavailable(customer-config)), sourceCloud (azure, aws, gcp or internet;
    default azure), direction (in, out, inter-region or inter-az; default out), tier (standard, or archive, which adds the archive retrieval as a second
    estimate that the rates file must hold; default standard) and customerRates ({ rateUsdPerGb, asOf, source } for a cloud other than azure, or to
    replace Azure's rate). The module reads one file and calls no Azure API.

    -Preflight answers two rows from the options and the rates file alone, and has no side effect: customer-config (the options are usable) and
    rate-missing (a rate is held for the source cloud, direction and region, or the customer supplied one).
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$lib = Join-Path $PSScriptRoot '..' '..' 'lib'
Import-Module (Join-Path $lib 'StageModule.Common.psm1')
Import-Module (Join-Path $lib 'EgressCostModel.psm1')

function Get-EgressModelOption {
    # The options of the module, checked: { Valid, Problem[], DataGb, SourceCloud, Direction, Tier, CustomerRates }. dataGb has no default.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Options)

    $problem = [System.Collections.Generic.List[string]]::new()
    $value = @{ sourceCloud = 'azure'; direction = 'out'; tier = 'standard'; dataGb = $null; customerRates = $null }
    foreach ($name in @($value.Keys)) { if ($Options.ContainsKey($name)) { $value[$name] = $Options[$name] } }
    if ($null -eq $value['dataGb']) { $problem.Add('dataGb') }
    foreach ($name in 'sourceCloud', 'direction') { if ($value[$name] -isnot [string]) { $problem.Add($name) } }
    $tier = $value['tier']
    if ($tier -isnot [string] -or -not ([string]::Equals($tier, 'standard', [System.StringComparison]::Ordinal) -or [string]::Equals($tier, 'archive', [System.StringComparison]::Ordinal))) { $problem.Add('tier') }
    [pscustomobject]@{
        Valid         = ($problem.Count -eq 0)
        Problem       = [string[]]$problem.ToArray()
        DataGb        = $value['dataGb']
        SourceCloud   = [string]$value['sourceCloud']
        Direction     = [string]$value['direction']
        Tier          = [string]$value['tier']
        CustomerRates = $value['customerRates']
    }
}

function Get-EgressModelEstimate {
    # The estimate or estimates of a valid option set: { Estimate, Archive }. A volume that is not a number is ConnectConfigError of the estimate: $null here.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Option,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Region
    )

    try {
        $estimate = Get-ConnectEgressEstimate -SourceCloud $Option.SourceCloud -Direction $Option.Direction -Region $Region -DataGb $Option.DataGb -CustomerRates $Option.CustomerRates
        $archive = $null
        if ([string]::Equals($Option.Tier, 'archive', [System.StringComparison]::Ordinal)) {
            $archive = Get-ConnectEgressEstimate -SourceCloud $Option.SourceCloud -Direction 'archive-retrieval' -Region $Region -DataGb $Option.DataGb
        }
        [pscustomobject]@{ Estimate = $estimate; Archive = $archive }
    }
    catch {
        if (-not [string]::Equals($_.FullyQualifiedErrorId, 'ConnectConfigError', [System.StringComparison]::Ordinal)) { throw }
        $null
    }
}

function ConvertTo-EgressModelResult {
    # The native result for what Get-ConnectEgressEstimate said (and for the archive retrieval, when the tier is archive): complete with the sum and one info
    # finding for each line when every estimate is estimated; otherwise unavailable(rate-missing) with no amount at all, never a partial number.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][pscustomobject]$Estimate,
        [AllowNull()][object]$Archive,
        [Parameter(Mandatory)][double]$DataGb
    )

    $common = @{ Stage = $Stage; ModuleId = 'egress-cost-model'; ModuleClass = 'cost-reporter'; Maturity = 'ga'; StartedAt = $Started; CompletedAt = [datetime]::UtcNow; MeteredUnits = $DataGb; CostUnit = 'GB' }
    $line = @($Estimate)
    if ($null -ne $Archive) { $line += $Archive }
    $missing = @($line | Where-Object { -not [string]::Equals([string]$_.state, 'estimated', [System.StringComparison]::Ordinal) })
    if ($missing.Count -gt 0) {
        $finding = @{ id = 'egress-estimate-unavailable'; severity = 'info'; category = 'recovery'; title = (Format-ConnectEgressLine -Estimate $missing[0]) }
        return New-StageModuleResult @common -CoverageState unavailable -Reason rate-missing -Finding @($finding)
    }
    $total = [decimal]0
    $finding = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $line) {
        $total += [decimal]$entry.estimatedUsd
        $id = if ($finding.Count -eq 0) { 'egress-estimate' } else { 'egress-archive-estimate' }
        $finding.Add(@{ id = $id; severity = 'info'; category = 'recovery'; title = (Format-ConnectEgressLine -Estimate $entry) })
    }
    New-StageModuleResult @common -CoverageState complete -Scope @{ unit = 'estimate'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } -Finding $finding.ToArray() -EstimatedUsd ([double]$total)
}

$region = if ($null -ne $Context.PSObject.Properties['Region']) { [string]$Context.Region } else { '' }
$option = Get-EgressModelOption -Options $Options

if ($Preflight) {
    $rows = [System.Collections.Generic.List[object]]::new()
    $rows.Add([pscustomobject]@{
            id          = 'customer-config'
            ok          = [bool]$option.Valid
            kind        = 'customer-config'
            message     = $(if ($option.Valid) { 'The options of the module are usable.' } else { 'An option is not usable or is missing: ' + ($option.Problem -join ', ') + '.' })
            remediation = 'Set dataGb to the volume in GB, sourceCloud and direction to words that the estimate knows, and tier to standard or archive.'
        })
    $probe = Get-ConnectEgressEstimate -SourceCloud $option.SourceCloud -Direction $option.Direction -Region $region -DataGb 1 -CustomerRates $option.CustomerRates
    $held = [string]::Equals([string]$probe.state, 'estimated', [System.StringComparison]::Ordinal)
    $rows.Add([pscustomobject]@{
            id          = 'rate-missing'
            ok          = $held
            kind        = 'customer-config'
            message     = $(if ($held) { 'A rate is held for the source cloud, the direction and the region.' } else { 'No rate is held for the source cloud, the direction and the region.' })
            remediation = 'Give customerRates with rateUsdPerGb, asOf (yyyy-MM-dd) and source.'
        })
    return $rows.ToArray()
}

$started = [datetime]::UtcNow
$stage = if ($null -ne $Context.PSObject.Properties['Stage']) { [string]$Context.Stage } else { 'protect' }
$answer = $null
if ($option.Valid) { $answer = Get-EgressModelEstimate -Option $option -Region $region }
if ($null -eq $answer) {
    New-StageModuleResult -Stage $stage -ModuleId 'egress-cost-model' -ModuleClass 'cost-reporter' -Maturity ga -StartedAt $started -CompletedAt ([datetime]::UtcNow) -CoverageState unavailable -Reason customer-config
    return
}
ConvertTo-EgressModelResult -Stage $stage -Started $started -Estimate $answer.Estimate -Archive $answer.Archive -DataGb ([double]$option.DataGb)
