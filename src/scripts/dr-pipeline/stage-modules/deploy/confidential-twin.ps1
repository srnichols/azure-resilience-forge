#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module confidential-twin (stage deploy, class twin-builder, maturity preview): it picks a confidential-capable size for an optional twin shell and says that nothing was deployed.

.DESCRIPTION
    The module follows the stage-result contract and the stage-descriptor contract. The module is a preview, optional and never required: the descriptor schema refuses required true for it. The body checks the option
    sizePattern and the region, removes the plan of an earlier run and asks Get-ConfidentialShellPlan of ConfidentialTwin.psm1 for a size (two GET calls through Invoke-ScanAzRest: the SKUs of the region and the
    usages of the region). It writes <ArtifactsDir>/stage-modules/deploy/confidential-twin.plan.json ({schemaVersion, region, size, vCpus, securityType}; UTF-8 without a BOM, LF line ends, one line feed at the
    end; nothing in the twin-fidelity group reads it) and returns a complete result whose coverage scope says that a plan exists and nothing was deployed (unit plan-not-deployed, 1 of 1). No size in the region is unavailable(region),
    too little quota unavailable(quota), a 401 or 403 unavailable(role), a passed deadline unavailable(timeout).

    -Preflight answers one row {id, ok, kind, message, remediation} for each check, in this order, and ends the list at the first row that is not ok: customer-config (the option) and region. It reads nothing,
    never throws and writes nothing; the permission and the quota are met in the body, where the reads are.

.PARAMETER Context
    The stage context of New-StageContext (Region, SubscriptionId and ArtifactsDir are read).

.PARAMETER Options
    sizePattern, as the descriptor says (the orchestrator merges the default before it calls the module).

.PARAMETER Preflight
    Answers the rows of the checks above and does nothing else.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$libRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', 'lib'))
# Plain imports, no -Force: another file keeps the modules that it holds, and a mock in the scope of a module is kept.
Import-Module (Join-Path $libRoot 'ScanJson.psm1')
Import-Module (Join-Path $libRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $libRoot 'StageModule.Common.psm1')
Import-Module (Join-Path $libRoot 'ConfidentialTwin.psm1')

$moduleId = 'confidential-twin'
$planName = 'confidential-twin.plan.json'
$planPath = "stage-modules/deploy/$planName"

function Get-ContextText {
    # A text member of the context, or an empty text.
    param([Parameter(Mandatory)][string]$Name)

    $property = $Context.PSObject.Properties[$Name]
    if ($null -ne $property -and $property.Value -is [string]) { return $property.Value }
    ''
}

function Test-DeadlinePassed {
    $property = $Context.PSObject.Properties['DeadlineUtc']
    $null -ne $property -and $property.Value -is [datetime] -and [datetime]::UtcNow -ge $property.Value.ToUniversalTime()
}

if ($Preflight) {
    $row = {
        param([bool]$Ok, [string]$Id, [string]$Kind, [string]$Message, [string]$Remediation)
        $item = [ordered]@{ id = $Id; ok = $Ok; kind = $Kind; message = $Message }
        if (-not $Ok -and $Remediation.Length -gt 0) { $item['remediation'] = $Remediation }
        [pscustomobject]$item
    }
    $rows = [System.Collections.Generic.List[object]]::new()
    try {
        $verdict = Test-ConfidentialOption -Options $Options
        if (-not $verdict.Valid) {
            $message = $(if ([string]::Equals([string]$verdict.Detail, 'unknown-option', [System.StringComparison]::Ordinal)) { "The options hold an option that this module does not have: '$($verdict.Key)' (the one option is sizePattern, spelled as written)." } else { "The option $($verdict.Key) is not valid ($($verdict.Detail))." })
            $rows.Add((& $row $false 'customer-config' 'customer-config' $message 'Set sizePattern to a regular expression of printable ASCII, 1 to 200 characters, or leave the default.'))
            return $rows.ToArray()
        }
        $rows.Add((& $row $true 'customer-config' 'customer-config' 'The option sizePattern is valid.' ''))
        $region = Get-ContextText -Name 'Region'
        if ($region -cnotmatch '\A[a-z][a-z0-9]{2,29}\z') {
            $rows.Add((& $row $false 'region' 'region' 'The region of the run is not a region name (3 to 30 lower-case letters and digits).' 'Run the module in a context that carries the region of the run.'))
            return $rows.ToArray()
        }
        $rows.Add((& $row $true 'region' 'region' 'The region of the run is a region name; whether it offers a confidential size is read in the body.' ''))
    }
    catch {
        $rows.Add((& $row $false 'engine-error' 'tool' $_.Exception.GetType().Name ''))
    }
    return $rows.ToArray()
}

$startedAt = [datetime]::UtcNow
$identity = @{ Stage = 'deploy'; ModuleId = $moduleId; ModuleClass = 'twin-builder'; Maturity = 'preview'; StartedAt = $startedAt }
$source = @('compute-skus', 'compute-usages')
$unavailable = {
    param([string]$Reason)
    New-StageModuleResult @identity -Source $source -CoverageState unavailable -Reason $Reason
}

if (Test-DeadlinePassed) { return (& $unavailable 'timeout') }

$verdict = Test-ConfidentialOption -Options $Options
if (-not $verdict.Valid) { return (& $unavailable 'customer-config') }
$region = Get-ContextText -Name 'Region'
$artifactsDir = Get-ContextText -Name 'ArtifactsDir'
if ($region -cnotmatch '\A[a-z][a-z0-9]{2,29}\z') { return (& $unavailable 'region') }
if ($artifactsDir.Length -eq 0) { return (& $unavailable 'customer-config') }

# The plan of an earlier run is removed here, once the checks above have passed: a refusal below never leaves a plan that looks current, and a refusal above leaves it alone.
$folder = [System.IO.Path]::Combine($artifactsDir, 'stage-modules', 'deploy')
$file = [System.IO.Path]::Combine($folder, $planName)
if ([System.IO.File]::Exists($file)) { [System.IO.File]::Delete($file) }

try { $answer = Get-ConfidentialShellPlan -Context $Context -Region $region -Options $Options }
catch {
    if ($_.Exception -is [ScanDeadlineExceeded]) { return (& $unavailable 'timeout') }
    throw
}
if ($answer.State -cne 'complete') { return (& $unavailable ([string]$answer.Reason)) }

[void][System.IO.Directory]::CreateDirectory($folder)
[System.IO.File]::WriteAllText($file, (ConvertTo-ScanJson -InputObject $answer.Plan -Depth 20).Replace("`r`n", "`n") + "`n", [System.Text.UTF8Encoding]::new($false))

$scope = @{ unit = 'plan-not-deployed'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
New-StageModuleResult @identity -Source $source -CoverageState complete -Scope $scope -ArtifactPath $planPath
