#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module drift-engine (stage deploy, class twin-builder): the semantic difference between the source resource group and the twin resource
    group, scored per the drift specification, kept as one artifact.

.DESCRIPTION
    A read-only module. It compares the source group (spec.source.production of the manifest, else the source group of the context) with the twin group (the twin group of the
    context) through Azure Resource Graph (DriftEngine.psm1, over Invoke-ScanAzGraph and so over the one Azure door of the scan foundation), lets the twin plan say which differences are on
    purpose, scores the rest and applies the thresholds. It writes the TwinDriftResult document to <ArtifactsDir>/stage-modules/deploy/drift-engine.drift.json (the path that
    evidence.artifactPath gives, relative to ArtifactsDir) and nothing else, and changes nothing in Azure. It needs the twin plan at
    <ArtifactsDir>/stage-modules/deploy/twin-builder.plan.json, and with sourceFrom topology the document of the topology reader at
    <ArtifactsDir>/stage-modules/deploy/topology-reader.topology.json.

    The result is the stage-result contract (New-StageModuleResult):
        complete     the score exists and no category is unknown: scope { unit category, total = compared, inspected = compared }; a warn or critical result carries the one finding
                     twin-drift (case E1 of the drift specification, the source group is missing, is complete with one critical finding); evidence.artifactPath; cost.meteredUnits (the queries sent, retries
                     included) in the unit query
        partial      the score exists and a category could not be read (Reason drift-side-unreadable, or max-items when every unread category was cut): scope total = compared +
                     unknown, inspected = compared, failed = unknown; the score is a lower bound
        unavailable  Reason customer-config (an option, a group name, the subscription id, the twin plan or the topology document is wrong; no artifact), timeout (no artifact), role (a
                     401 or a 403), drift-side-unreadable (a read failed, or the twin did not converge), max-items (a cut read left nothing to compare) or twin-not-provisioned
                     (case E2 of the drift specification: the twin group does not exist, the document says skipped); each of these four keeps the artifact. engine-error (the document broke its own schema)
                     has no artifact.

    -Preflight answers rows {id, ok, kind, message, remediation} for the prerequisites customer-config and role, and the failing reason of the module when there is one. It sends one
    query (the source group, or the twin group with sourceFrom topology), reads no plan, writes nothing and never throws.

    Options (descriptor): profile, warnPercent, criticalPercent, thresholdBasis, weights, categories, ignoredFields, ignoredTagValues, sourceFrom, convergeSeconds and maxItems.

.PARAMETER Context
    The stage context of New-StageContext.

.PARAMETER Options
    The options of the module.

.PARAMETER Preflight
    Checks the prerequisites and returns rows; reads nothing else.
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
Import-Module (Join-Path $libRoot 'DriftEngine.psm1')

$moduleId = 'drift-engine'
$artifactName = 'drift-engine.drift.json'

# What a failed check says, by its Detail (a token that names no value) and by its reason when the Detail has no text of its own.
$text = @{
    'unknown-option'            = @('The options name an option that this module does not have.', 'Use only the options of the module, spelled as written: profile, warnPercent, criticalPercent, thresholdBasis, weights, categories, ignoredFields, ignoredTagValues, sourceFrom, convergeSeconds and maxItems.')
    'profile-option'            = @('profile is not isolated-twin or full.', 'Set profile to isolated-twin or full.')
    'thresholds-option'         = @('warnPercent and criticalPercent are not numbers with 0 <= warnPercent < criticalPercent <= 100.', 'Set warnPercent and criticalPercent to numbers with 0 <= warnPercent < criticalPercent <= 100.')
    'basis-option'              = @('thresholdBasis is not ratio or weighted.', 'Set thresholdBasis to ratio or weighted.')
    'weights-option'            = @('weights is not an object with the six categories, each a number that is not negative, and a sum above 0.', 'Give weights for networking, sku-size, encryption, tags, rbac and policies, each a number that is not negative, with a sum above 0.')
    'categories-option'         = @('categories is not a list of one or more of the six categories, each once.', 'Give categories as a list of networking, sku-size, encryption, tags, rbac and policies, each at most once.')
    'ignored-fields-option'     = @('ignoredFields is not a list of field names that holds the seven fields of the drift specification.', 'Keep id, etag, createdTime, changedTime, location, provisioningState and resourceGuid in ignoredFields; add fields after them.')
    'ignored-tag-values-option' = @('ignoredTagValues is not a list of tag names.', 'Give ignoredTagValues as a list of tag names.')
    'source-from-option'        = @('sourceFrom is not live or topology.', 'Set sourceFrom to live or topology.')
    'converge-option'           = @('convergeSeconds is not a whole number from 0 to 600.', 'Set convergeSeconds to a whole number from 0 to 600.')
    'max-items-option'          = @('maxItems is not a whole number from 1 to 2000.', 'Set maxItems to a whole number from 1 to 2000.')
    'group-name'                = @('A resource group name is not a valid resource group name.', 'Use 1 to 90 letters, digits, hyphens, underscores, periods and parentheses, not ending in a period.')
    'manifest-group'            = @('spec.source.production of the manifest is not a valid resource group name.', 'Correct spec.source.production, or remove it to use the source resource group of the cell.')
    'no-source-group'           = @('No source resource group is set.', 'Set spec.source.production in the manifest, or the source resource group of the cell.')
    'subscription-id'           = @('The subscription id of the run is not a subscription id.', 'Run the module with a stage context that holds the id of the subscription.')
    'plan-missing'              = @('The twin plan was not found.', 'Run the twin builder first: it writes twin-builder.plan.json.')
    'plan-invalid'              = @('The twin plan cannot be read.', 'Run the twin builder again to write a valid twin-builder.plan.json.')
    'twin-group-mismatch'       = @('The twin plan names another resource group than the twin group of the run.', 'Run the twin builder again for this run.')
    'topology-missing'          = @('sourceFrom is topology and the topology document was not found.', 'Run the topology reader first, or set sourceFrom to live.')
    'topology-invalid'          = @('The topology document does not match its schema.', 'Run the topology reader again, or set sourceFrom to live.')
    'role'                      = @('The identity of the run cannot read the resource groups.', 'Grant the Reader role on the source resource group and on the twin resource group to the identity of the run.')
    'drift-side-unreadable'     = @('Azure Resource Graph could not be read for a resource group.', 'Check that the identity of the run has the Reader role on both resource groups, and run again.')
    'timeout'                   = @('The deadline of the module passed before the groups were compared.', 'Run again, or give the module more time.')
}

function Get-PreflightRow {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Check)

    $row = [System.Collections.Generic.List[object]]::new()
    $reason = ''
    if ($Check.State -ceq 'unavailable') { $reason = [string]$Check.Reason }
    $fail = {
        param([string]$Id, [string]$Kind)
        $key = $Id
        if ($Id -ceq 'customer-config') { $key = [string]$Check.Detail }
        $entry = $text[$key]
        if ($null -eq $entry) { $entry = @('The options or the resource groups are not valid.', 'Check the options and the manifest of the run.') }
        [pscustomobject][ordered]@{ id = $Id; ok = $false; kind = $Kind; message = $entry[0]; remediation = $entry[1] }
    }
    if ($reason -ceq 'customer-config') { $row.Add((& $fail 'customer-config' 'customer-config')); return , $row.ToArray() }
    if ($reason -ceq 'timeout') { $row.Add((& $fail 'timeout' 'network')); return , $row.ToArray() }
    $row.Add([pscustomobject][ordered]@{ id = 'customer-config'; ok = $true; kind = 'customer-config'; message = 'The options and the resource groups are valid.' })
    if ($reason -ceq 'drift-side-unreadable') { $row.Add((& $fail 'drift-side-unreadable' 'network')); return , $row.ToArray() }
    if ($reason -ceq 'role') { $row.Add((& $fail 'role' 'rbac')); return , $row.ToArray() }
    $row.Add([pscustomobject][ordered]@{ id = 'role'; ok = $true; kind = 'rbac'; message = 'The identity of the run can read the resource groups.' })
    , $row.ToArray()
}

if ($Preflight) {
    $check = Invoke-DriftEngine -Context $Context -Options $Options -Preflight
    # Assigned and then written: the rows leave one by one, and an array that a function returned whole would leave as one object.
    $row = Get-PreflightRow -Check $check
    $row
    return
}

$startedAt = [datetime]::UtcNow
$run = Invoke-DriftEngine -Context $Context -Options $Options
$identity = @{ Stage = 'deploy'; ModuleId = $moduleId; ModuleClass = 'twin-builder'; Maturity = 'ga'; Source = @('azure-resource-graph'); StartedAt = $startedAt }
$result = @{ CoverageState = $run.State }
if (-not [string]::IsNullOrEmpty($run.Reason)) { $result['Reason'] = $run.Reason }

if ($null -ne $run.Drift) {
    $artifactPath = [System.IO.Path]::Combine([string]$Context.ArtifactsDir, 'stage-modules', 'deploy', $artifactName)
    [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($artifactPath))
    [System.IO.File]::WriteAllText($artifactPath, (ConvertTo-ScanJson -InputObject $run.Drift -Depth 20).Replace("`r`n", "`n") + "`n", [System.Text.UTF8Encoding]::new($false))
    $result['ArtifactPath'] = "stage-modules/deploy/$artifactName"
    if ($run.State -ceq 'complete' -or $run.State -ceq 'partial') {
        $compared = @($run.Drift.categories | Where-Object { $_.state -ceq 'compared' }).Count
        $unknown = @($run.Drift.categories | Where-Object { $_.state -ceq 'unknown' }).Count
        $result['Scope'] = @{ unit = 'category'; total = $compared + $unknown; inspected = $compared; skipped = 0; timedOut = 0; failed = $unknown }
        $finding = New-DriftFinding -Drift $run.Drift
        if ($null -ne $finding) { $result['Finding'] = @($finding) }
    }
}
if ($run.Queries -gt 0) { $result['MeteredUnits'] = $run.Queries; $result['CostUnit'] = 'query' }
New-StageModuleResult @identity @result
