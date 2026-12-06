#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module topology-reader (stage deploy, class twin-builder): reads the topology of the source
    resource group and keeps it as one artifact.

.DESCRIPTION
    A read-only module. It reads one source resource group through Azure Resource Graph (TopologyReader.psm1, over
    Invoke-ScanAzGraph and so over the one Azure door of the scan foundation) and, when it read all or part of the group, writes the
    SourceTopology document to <ArtifactsDir>/stage-modules/deploy/topology-reader.topology.json (the path that
    evidence.artifactPath gives, relative to ArtifactsDir). It writes nothing else and changes nothing in Azure. It reports no
    finding, no measurement and no score: the topology is the input of the isolated address-space rules and of the twin
    builder, and of nothing in the score.

    The result is the stage-result contract (New-StageModuleResult):
        complete     every kind was read and none was cut: scope { unit kind, total 8, inspected 8 } (total 6 with
                     includeCompute false); evidence.artifactPath; cost.meteredUnits (the queries sent) in the unit query
        partial      Reason max-items: a kind held more rows than options.maxItems and its list is cut (limits.truncated of the
                     document names it); inspected is total less the cut kinds
        unavailable  Reason customer-config (an option, the manifest or the group name is wrong), source-not-found,
                     topology-unreadable (a query failed, a row is not a row, or the document breaks its schema) or timeout;
                     no artifact and no evidence

    -Preflight answers rows {id, ok, kind, message, remediation} for the prerequisites customer-config and role, and the
    failing reason of the module when there is one. It sends one query (the source group), writes nothing and never throws.

    Options (descriptor): sourceResourceGroups (a list of at most one group name), maxItems (1 to 2000, default 500) and
    includeCompute (default true). The group is the option, then spec.source.production of the manifest, then the source group
    of the context.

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
Import-Module (Join-Path $libRoot 'TopologyReader.psm1')

$moduleId = 'topology-reader'
$artifactName = 'topology-reader.topology.json'

# What a failed check says, by its Detail (a token that names no value) and by its reason when the Detail has no text of its own.
$text = @{
    'unknown-option'         = @('The options name an option that this module does not have.', 'Use only sourceResourceGroups, maxItems and includeCompute, spelled as written.')
    'max-items-option'       = @('maxItems is not a whole number from 1 to 2000.', 'Set maxItems to a whole number from 1 to 2000.')
    'include-compute-option' = @('includeCompute is not true or false.', 'Set includeCompute to true or false.')
    'source-groups-option'   = @('sourceResourceGroups is not a list of group names.', 'Give sourceResourceGroups as a list with one resource group name.')
    'more-than-one-group'    = @('sourceResourceGroups names more than one group, and this version reads one.', 'Name exactly one source resource group.')
    'group-name'             = @('The source resource group name is not a valid resource group name.', 'Use 1 to 90 letters, digits, hyphens, underscores, periods and parentheses, not ending in a period.')
    'manifest-group'         = @('spec.source.production of the manifest is not a valid resource group name.', 'Correct spec.source.production, or remove it to use the source resource group of the cell.')
    'no-source-group'        = @('No source resource group is set.', 'Set spec.source.production in the manifest or sourceResourceGroups in the options.')
    'source-not-found'       = @('The source resource group was not found in the subscription.', 'Check the name of the source resource group and the subscription of the run.')
    'topology-unreadable'    = @('Azure Resource Graph could not be read for the source resource group.', 'Check that the identity of the run has the Reader role on the source resource group, and run again.')
    'role'                   = @('The identity of the run cannot read the source resource group.', 'Grant the Reader role on the source resource group to the identity of the run.')
    'timeout'                = @('The deadline of the module passed before the topology was read.', 'Run again, or give the module more time.')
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
        if ($null -eq $entry) { $entry = @('The options or the source resource group are not valid.', 'Check the options and the manifest of the run.') }
        [pscustomobject][ordered]@{ id = $Id; ok = $false; kind = $Kind; message = $entry[0]; remediation = $entry[1] }
    }
    if ($reason -ceq 'customer-config') { $row.Add((& $fail 'customer-config' 'customer-config')); return , $row.ToArray() }
    if ($reason -ceq 'timeout') { $row.Add((& $fail 'timeout' 'network')); return , $row.ToArray() }
    $row.Add([pscustomobject][ordered]@{ id = 'customer-config'; ok = $true; kind = 'customer-config'; message = 'The options and the source resource group are valid.' })
    if ($reason -ceq 'topology-unreadable') { $row.Add((& $fail 'topology-unreadable' 'network')); return , $row.ToArray() }
    if ($reason -ceq 'role') { $row.Add((& $fail 'role' 'rbac')); return , $row.ToArray() }
    $row.Add([pscustomobject][ordered]@{ id = 'role'; ok = $true; kind = 'rbac'; message = 'The identity of the run can read the source resource group.' })
    if ($reason -ceq 'source-not-found') { $row.Add((& $fail 'source-not-found' 'customer-config')) }
    , $row.ToArray()
}

if ($Preflight) {
    $check = Get-SourceTopology -Context $Context -Options $Options -Preflight
    # Assigned and then written: the rows leave one by one, and an array that a function returned whole would leave as one object.
    $row = Get-PreflightRow -Check $check
    $row
    return
}

$startedAt = [datetime]::UtcNow
$read = Get-SourceTopology -Context $Context -Options $Options
$identity = @{ Stage = 'deploy'; ModuleId = $moduleId; ModuleClass = 'twin-builder'; Maturity = 'ga'; Source = @('azure-resource-graph'); StartedAt = $startedAt }

if ($read.State -ceq 'unavailable') {
    New-StageModuleResult @identity -CoverageState unavailable -Reason $read.Reason
    return
}

$artifactPath = [System.IO.Path]::Combine([string]$Context.ArtifactsDir, 'stage-modules', 'deploy', $artifactName)
[void][System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($artifactPath))
[System.IO.File]::WriteAllText($artifactPath, (ConvertTo-ScanJson -InputObject $read.Topology -Depth 20) + "`n", [System.Text.UTF8Encoding]::new($false))

$total = @($read.Kind).Count
$scope = @{ unit = 'kind'; total = $total; inspected = $total - @($read.Truncated).Count; skipped = 0; timedOut = 0; failed = 0 }
$result = @{ CoverageState = $read.State; Scope = $scope; ArtifactPath = "stage-modules/deploy/$artifactName"; MeteredUnits = $read.Queries; CostUnit = 'query' }
if ($read.State -ceq 'partial') { $result['Reason'] = $read.Reason }
New-StageModuleResult @identity @result
