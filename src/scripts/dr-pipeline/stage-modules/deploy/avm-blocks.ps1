#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module avm-blocks (stage deploy, class twin-builder, maturity preview): whether the Azure Verified Modules flavour of the twin network can be built, and the plan that says so.

.DESCRIPTION
    The module follows the stage-result contract and the stage-descriptor contract. The body checks the deadline and the option pins (Test-AvmOption: the two modules of network.avm.bicep, each with an exact version), removes
    the plan of an earlier run, asks the registry probe and the Bicep module cache whether every pin can be served, builds and lints network.avm.bicep with the local az bicep when they can, and writes
    <ArtifactsDir>/stage-modules/deploy/avm-blocks.plan.json: {schemaVersion, flavor, pins, compile} with compile passed, skipped or failed (UTF-8 without a BOM, one line feed, ConvertTo-ScanJson -Depth 20);
    evidence.artifactPath is that relative path. TwinStage.psm1 reads the file to decide the network flavour. The module deploys nothing, grants no role and needs no sign-in.

    The state is complete when the compile passed. It is skipped with the reason registry-unreachable when a pin can be served by neither the cache nor the registry (nothing is built; the plan says compile skipped).
    It is unavailable with the reason engine-error when the compile ran and failed (the plan says compile failed), customer-config (an option is refused), unpinned-module (a pin is missing or is not exactly three
    numbers: latest, a range, a wildcard, an empty text) or timeout (the deadline passed). A refusal that comes before the plan is known (an option, a pin, a missing artifacts folder, a passed deadline) leaves the plan of an earlier run alone: TwinStage.psm1 reads a plan only through the evidence.artifactPath of a result that has one. The scope unit is module: 2 of 2 for a complete result.

    -Preflight answers one row {id, ok, kind, message, remediation} for each check, in this order, and ends the list at the first row that is not ok; the id of that row is the reason of the run:
    customer-config (the options) and unpinned-module (the pins). It reads nothing, makes no web call, writes nothing and never throws.

.PARAMETER Context
    The stage context of New-StageContext (ArtifactsDir and DeadlineUtc are read).

.PARAMETER Options
    pins, as the descriptor says (the orchestrator merges the defaults of the descriptor before it calls the module).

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
Import-Module (Join-Path $libRoot 'AvmBlocks.psm1')

$moduleId = 'avm-blocks'
$planName = 'avm-blocks.plan.json'
$planPath = "stage-modules/deploy/$planName"
$sourceName = 'bicep-module-registry'
$moduleCount = 2

# What a failed check says, by its Detail (a token that names no value).
$text = @{
    'options'       = @('The options are not a dictionary.', 'Give the options as a JSON object with the one option pins.')
    'pins-option'   = @('The option pins is missing or is not a list.', 'Give pins as a list of {module, version} objects, one for each of the two modules.')
    'pin-shape'     = @('A pin is not an object with the members module and version.', 'Give each pin as {module, version}, spelled as written.')
    'duplicate-pin' = @('A module is pinned twice.', 'Pin each of the two modules once.')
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
        $verdict = Test-AvmOption -Options $Options
        if (-not $verdict.Valid -and [string]::Equals([string]$verdict.Reason, 'customer-config', [System.StringComparison]::Ordinal)) {
            if ([string]::Equals([string]$verdict.Detail, 'unknown-option', [System.StringComparison]::Ordinal)) {
                $message = "The options hold an option that this module does not have: '$($verdict.Key)' (the only option is pins, spelled as written)."
                $remediation = 'Use only the option pins.'
            }
            elseif ([string]::Equals([string]$verdict.Detail, 'unknown-module', [System.StringComparison]::Ordinal)) {
                $message = "A pin names a module that this module does not have: '$($verdict.Key)' (the two modules are the AVM virtual-network and network-security-group, spelled as written)."
                $remediation = 'Pin only the two modules of network.avm.bicep.'
            }
            else {
                $message = $text[[string]$verdict.Detail][0]
                $remediation = $text[[string]$verdict.Detail][1]
            }
            $rows.Add((& $row $false 'customer-config' 'customer-config' $message $remediation))
            return $rows.ToArray()
        }
        $rows.Add((& $row $true 'customer-config' 'customer-config' 'The option pins is a list of well-formed pins for the two modules.' ''))

        if (-not $verdict.Valid) {
            $rows.Add((& $row $false 'unpinned-module' 'customer-config' "The module $($verdict.Detail) has no exact version pin: a pin is three numbers, never latest, a range, a wildcard or an empty text." 'Pin each of the two modules to the exact version that network.avm.bicep references.'))
            return $rows.ToArray()
        }
        $rows.Add((& $row $true 'unpinned-module' 'customer-config' 'Both modules are pinned to an exact version.' ''))
    }
    catch {
        $failure = $_.Exception
        $rows.Add((& $row $false 'engine-error' 'tool' $failure.GetType().Name ''))
    }
    return $rows.ToArray()
}

$startedAt = [datetime]::UtcNow
$identity = @{ Stage = 'deploy'; ModuleId = $moduleId; ModuleClass = 'twin-builder'; Maturity = 'preview'; StartedAt = $startedAt }
$unavailable = {
    param([string]$Reason, [string]$ArtifactPath)
    $arguments = @{ CoverageState = 'unavailable'; Reason = $Reason; Source = @($sourceName) }
    if ($ArtifactPath.Length -gt 0) { $arguments['ArtifactPath'] = $ArtifactPath }
    New-StageModuleResult @identity @arguments
}

if (Test-DeadlinePassed) { return (& $unavailable 'timeout' '') }

$verdict = Test-AvmOption -Options $Options
if (-not $verdict.Valid) { return (& $unavailable ([string]$verdict.Reason) '') }
$artifactsDir = ''
$property = $Context.PSObject.Properties['ArtifactsDir']
if ($null -ne $property -and $property.Value -is [string]) { $artifactsDir = $property.Value }
if ($artifactsDir.Length -eq 0) { return (& $unavailable 'customer-config' '') }

# The plan of an earlier run is removed here, once the checks above have passed: a plan builder that throws leaves no plan, and a refusal above this line leaves the plan of an earlier run alone (TwinStage.psm1 reads a plan only through evidence.artifactPath).
$folder = [System.IO.Path]::Combine($artifactsDir, 'stage-modules', 'deploy')
$file = [System.IO.Path]::Combine($folder, $planName)
if ([System.IO.File]::Exists($file)) { [System.IO.File]::Delete($file) }

$result = Get-AvmBlockPlan -Options $Options
if ($null -eq $result.Plan) { return (& $unavailable ([string]$result.Reason) '') }
[void][System.IO.Directory]::CreateDirectory($folder)
[System.IO.File]::WriteAllText($file, (ConvertTo-ScanJson -InputObject $result.Plan -Depth 20).Replace("`r`n", "`n") + "`n", [System.Text.UTF8Encoding]::new($false))

if ([string]::Equals([string]$result.State, 'complete', [System.StringComparison]::Ordinal)) {
    $scope = @{ unit = 'module'; total = $moduleCount; inspected = $moduleCount; skipped = 0; timedOut = 0; failed = 0 }
    return (New-StageModuleResult @identity -Source @($sourceName) -CoverageState complete -Scope $scope -ArtifactPath $planPath)
}
if ([string]::Equals([string]$result.State, 'skipped', [System.StringComparison]::Ordinal)) {
    return (New-StageModuleResult @identity -Source @($sourceName) -CoverageState skipped -Reason ([string]$result.Reason) -ArtifactPath $planPath)
}
& $unavailable ([string]$result.Reason) $planPath
