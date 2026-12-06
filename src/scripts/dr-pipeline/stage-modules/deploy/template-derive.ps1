#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module template-derive (stage deploy, class twin-builder): the best-effort derivation of an ARM template and a Bicep file from the source group, labelled derived and never deployed.

.DESCRIPTION
    The module follows the stage-result contract and the stage-descriptor contract. The body checks the deadline, the options (Test-TemplateDeriveOption) and the source group of the run
    (Test-SourceGroupName; the group is Context.SourceCellRg), removes the three files of an earlier derivation, refuses a request that sets the option deploy to true (unavailable(review-required), before any
    call), and then exports the group (Export-SourceTemplate: one Resource Graph count, then the one wrapper that starts az group export) and writes, under <ArtifactsDir>/stage-modules/deploy/derived/,
    template.json (the scrubbed export), template.bicep (the local decompile, with a header that says derived, unreviewed and not deployable) and derived.json (Write-DerivedArtifact);
    evidence.artifactPath is stage-modules/deploy/derived/derived.json. Nothing here deploys, and nothing in the program takes a derived file as the input of a deployment: a person reviews the Bicep and a
    review record that names its hash is the only way in (Assert-TemplateReviewed).

    The state is complete when the export is complete and the decompile succeeded. It is partial when the export finished with errors on its error stream (derived.json warns export-completed-with-errors) or
    the decompile failed (derived.json says decompile failed and there is no template.bicep); the reason of a partial result is export-error in both cases. An unavailable result has the reason customer-config
    (an option or the source group is refused), review-required (deploy is true), export-limit (more than 200 resources), export-error (the count or the export failed, or the output is not a template), or
    timeout (the deadline passed). The files of an earlier derivation are removed once the deadline, the options, the source group and the artifacts folder have passed their checks: a refusal before that point leaves them alone and a refusal after it leaves none. The scope unit is resource: total is the Resource Graph count, inspected is the number of resources in the export.

    -Preflight answers one row {id, ok, kind, message, remediation} for each check, in this order, and ends the list at the first row that is not ok; the id of that row is the reason of the run:
    customer-config (the options and the source group) and review-required. It reads nothing, writes nothing and never throws.

.PARAMETER Context
    The stage context of New-StageContext (SourceCellRg, SubscriptionId, ArtifactsDir and DeadlineUtc are read).

.PARAMETER Options
    deploy, as the descriptor says (the orchestrator merges the defaults of the descriptor before it calls the module).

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
Import-Module (Join-Path $libRoot 'TemplateDerive.psm1')

$moduleId = 'template-derive'
$artifactPath = 'stage-modules/deploy/derived/derived.json'
$sourceName = 'azure-resource-manager'

# What a failed check says, by its Detail (a token that names no value).
$text = @{
    'options'        = @('The options are not a dictionary.', 'Give the options as a JSON object with the one option deploy, a boolean.')
    'deploy-option'  = @('The option deploy is missing or is not a boolean.', 'Set deploy to false, spelled as written.')
    'group-name'     = @('The source resource group of the run is not a resource group name.', 'Run the module in a context that carries the source resource group of the run.')
    'argument'       = @('The source resource group name holds a parenthesis, which the Windows az.cmd shim cannot pass safely.', 'Export the group by hand, or rename it.')
}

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
        $verdict = Test-TemplateDeriveOption -Options $Options
        $detail = $null
        if (-not $verdict.Valid) { $detail = [string]$verdict.Detail }
        else { $detail = (Test-SourceGroupName -Group (Get-ContextText -Name 'SourceCellRg')).Detail }
        if ($null -ne $detail) {
            $message = $(if ([string]::Equals($detail, 'unknown-option', [System.StringComparison]::Ordinal)) { "The options hold an option that this module does not have: '$($verdict.Key)' (the only option is deploy, spelled as written)." } else { $text[$detail][0] })
            $remediation = $(if ([string]::Equals($detail, 'unknown-option', [System.StringComparison]::Ordinal)) { 'Use only the option deploy.' } else { $text[$detail][1] })
            $rows.Add((& $row $false 'customer-config' 'customer-config' $message $remediation))
            return $rows.ToArray()
        }
        $rows.Add((& $row $true 'customer-config' 'customer-config' 'The option deploy is a boolean and the source resource group of the run is a resource group name.' ''))

        if ($verdict.Deploy) {
            $rows.Add((& $row $false 'review-required' 'customer-config' 'The option deploy is true: a derived template is never deployed without a review.' 'Leave deploy at false, review the derived Bicep and deploy it by hand with a review record.'))
            return $rows.ToArray()
        }
        $rows.Add((& $row $true 'review-required' 'customer-config' 'The option deploy is false: nothing that this module derives is deployed.' ''))
    }
    catch {
        $failure = $_.Exception
        $rows.Add((& $row $false 'engine-error' 'tool' $failure.GetType().Name ''))
    }
    return $rows.ToArray()
}

$startedAt = [datetime]::UtcNow
$identity = @{ Stage = 'deploy'; ModuleId = $moduleId; ModuleClass = 'twin-builder'; Maturity = 'ga'; StartedAt = $startedAt }
$unavailable = {
    param([string]$Reason)
    New-StageModuleResult @identity -Source @($sourceName) -CoverageState unavailable -Reason $Reason
}

if (Test-DeadlinePassed) { return (& $unavailable 'timeout') }

$verdict = Test-TemplateDeriveOption -Options $Options
if (-not $verdict.Valid) { return (& $unavailable 'customer-config') }
$group = Get-ContextText -Name 'SourceCellRg'
if (-not (Test-SourceGroupName -Group $group).Valid) { return (& $unavailable 'customer-config') }
$artifactsDir = Get-ContextText -Name 'ArtifactsDir'
if ($artifactsDir.Length -eq 0) { return (& $unavailable 'customer-config') }

# The files of an earlier derivation are removed here, once the checks above have passed: a refusal below never leaves a derived file that looks current, and a refusal above leaves them alone.
$folder = [System.IO.Path]::Combine($artifactsDir, 'stage-modules', 'deploy', 'derived')
Clear-DerivedArtifact -Folder $folder
if ($verdict.Deploy) { return (& $unavailable 'review-required') }

try { $export = Export-SourceTemplate -Context $Context -Group $group }
catch {
    if ($_.Exception -is [ScanDeadlineExceeded]) { return (& $unavailable 'timeout') }
    throw
}
if ([string]::Equals([string]$export.State, 'unavailable', [System.StringComparison]::Ordinal)) { return (& $unavailable ([string]$export.Reason)) }

$written = Write-DerivedArtifact -Folder $folder -Export $export
if (-not $written.Valid) { return (& $unavailable 'export-error') }

$total = [long]$export.ResourceCount
$exportComplete = [string]::Equals([string]$export.State, 'complete', [System.StringComparison]::Ordinal)
$inspected = $(if ($exportComplete) { $total } else { [System.Math]::Min($total, [long]$export.ExportedCount) })
$scope = @{ unit = 'resource'; total = $total; inspected = $inspected; skipped = 0; timedOut = 0; failed = 0 }
if ($exportComplete -and [string]::Equals([string]$written.Decompile, 'succeeded', [System.StringComparison]::Ordinal)) {
    return (New-StageModuleResult @identity -Source @($sourceName) -CoverageState complete -Scope $scope -ArtifactPath $artifactPath)
}
New-StageModuleResult @identity -Source @($sourceName) -CoverageState partial -Reason 'export-error' -Scope $scope -ArtifactPath $artifactPath
