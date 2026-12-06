#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module twin-guardrails (stage deploy, class twin-builder): it plans the three Azure Policy assignments of built-in definitions that Stage 1 v2 puts on the twin group.

.DESCRIPTION
    The module follows the stage-result contract and the stage-descriptor contract. The body checks the options (Test-TwinGuardrailOption) and the region, removes the plan of an earlier run, checks that the caller may write
    policy assignments (Test-TwinGuardrailRole: Get-TwinEffectivePermission and Test-TwinActionAllowed of TwinStack.psm1) and writes the plan to <ArtifactsDir>/stage-modules/deploy/twin-guardrails.plan.json (UTF-8
    without a BOM, one line feed, ConvertTo-ScanJson -Depth 20); evidence.artifactPath is that relative path. TwinStage.psm1 reads the file for the guardrails member of the twin plan and for the guardrailPlan parameter of
    guardrails.bicep, and sets deployGuardrails. The module deploys nothing, grants no role and reads nothing but the effective permissions (one GET).

    The module is advisory and never required (the profile decides, the descriptor defaults say so). unavailable(role) means: build the twin without guardrails, and say so. An unavailable result has the
    Reason customer-config (an option is refused), region (the region of the run is not a region word), role (the permission is missing, or cannot be read) or timeout (the deadline passed); the plan of an earlier run is
    removed once the options, the region and the artifacts folder are accepted and before the permission is read, so a refusal of the role never leaves a plan that TwinStage.psm1 could deploy; a refusal before that point (an option, the region, a passed deadline) leaves the plan of an earlier run alone, and TwinStage.psm1 reads a plan only through the evidence.artifactPath of a result that has one.

    -Preflight answers one row {id, ok, kind, message, remediation} for each check, in this order, and ends the list at the first row that is not ok; the id of that row is the reason of the run: customer-config
    (the options), region, role (the same row with probe-unavailable in its message when the permissions cannot be read). It never throws and writes nothing.

.PARAMETER Context
    The stage context of New-StageContext (Region, SubscriptionId and ArtifactsDir are read).

.PARAMETER Options
    effect, blockedResourceTypes and allowedLocations, as the descriptor says (the orchestrator merges the defaults of the descriptor before it calls the module).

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
Import-Module (Join-Path $libRoot 'TwinGuardrails.psm1')

$moduleId = 'twin-guardrails'
$planName = 'twin-guardrails.plan.json'
$planPath = "stage-modules/deploy/$planName"
$assignmentCount = 3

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
        $verdict = Test-TwinGuardrailOption -Options $Options
        if (-not $verdict.Valid) {
            $message = $(if ([string]::Equals([string]$verdict.Detail, 'unknown-option', [System.StringComparison]::Ordinal)) { "The options hold an option that this module does not have: '$($verdict.Key)' (the three options are effect, blockedResourceTypes and allowedLocations, spelled as written)." } else { "The option $($verdict.Key) is not valid ($($verdict.Detail))." })
            $rows.Add((& $row $false 'customer-config' 'customer-config' $message 'Use the effect Deny or Audit, the eight connectivity types plus any you add, and lower-case location words.'))
            return $rows.ToArray()
        }
        $rows.Add((& $row $true 'customer-config' 'customer-config' 'The options effect, blockedResourceTypes and allowedLocations are valid.' ''))

        $region = Get-ContextText -Name 'Region'
        if ($region -cnotmatch '\A[a-z][a-z0-9]{2,29}\z') {
            $rows.Add((& $row $false 'region' 'region' 'The region of the run is not a region name (3 to 30 lower-case letters and digits).' 'Run the module in a context that carries the region of the run.'))
            return $rows.ToArray()
        }
        $rows.Add((& $row $true 'region' 'region' 'The region of the run is a region name.' ''))

        $role = Test-TwinGuardrailRole -Context $Context
        if (-not $role.Ok) {
            $message = $(if ([string]::Equals([string]$role.Detail, 'probe-unavailable', [System.StringComparison]::Ordinal)) { 'The effective permissions of the caller could not be read (probe-unavailable).' } else { 'The effective permissions of the caller do not allow Microsoft.Authorization/policyAssignments/write (missing-action).' })
            $rows.Add((& $row $false 'role' 'rbac' $message 'Give the identity Resource Policy Contributor at the subscription, or build the twin without guardrails.'))
            return $rows.ToArray()
        }
        $rows.Add((& $row $true 'role' 'rbac' 'The caller may write policy assignments.' ''))
    }
    catch {
        $failure = $_.Exception
        if ($failure -is [ScanDeadlineExceeded]) { $rows.Add((& $row $false 'timeout' 'tool' 'The module deadline passed during the pre-flight.' '')) }
        else { $rows.Add((& $row $false 'engine-error' 'tool' $failure.GetType().Name '')) }
    }
    return $rows.ToArray()
}

$startedAt = [datetime]::UtcNow
$identity = @{ Stage = 'deploy'; ModuleId = $moduleId; ModuleClass = 'twin-builder'; Maturity = 'ga'; StartedAt = $startedAt }
$unavailable = {
    param([string]$Reason)
    New-StageModuleResult @identity -Source @('azure-policy-built-in') -CoverageState unavailable -Reason $Reason
}

if (Test-DeadlinePassed) { return (& $unavailable 'timeout') }

$verdict = Test-TwinGuardrailOption -Options $Options
if (-not $verdict.Valid) { return (& $unavailable 'customer-config') }
$region = Get-ContextText -Name 'Region'
$artifactsDir = Get-ContextText -Name 'ArtifactsDir'
if ($region -cnotmatch '\A[a-z][a-z0-9]{2,29}\z') { return (& $unavailable 'region') }
if ($artifactsDir.Length -eq 0) { return (& $unavailable 'customer-config') }

# The plan of an earlier run is removed here, once the checks above have passed: a refusal below never leaves a plan that TwinStage.psm1 could deploy, and a refusal above leaves it alone (TwinStage.psm1 reads a plan only through evidence.artifactPath).
$folder = [System.IO.Path]::Combine($artifactsDir, 'stage-modules', 'deploy')
$file = [System.IO.Path]::Combine($folder, $planName)
if ([System.IO.File]::Exists($file)) { [System.IO.File]::Delete($file) }

try { $role = Test-TwinGuardrailRole -Context $Context }
catch {
    if ($_.Exception -is [ScanDeadlineExceeded]) { return (& $unavailable 'timeout') }
    throw
}
if (-not $role.Ok) { return (& $unavailable 'role') }

$plan = Get-TwinGuardrailPlan -Region $region -Options $Options
[void][System.IO.Directory]::CreateDirectory($folder)
[System.IO.File]::WriteAllText($file, (ConvertTo-ScanJson -InputObject $plan -Depth 20).Replace("`r`n", "`n") + "`n", [System.Text.UTF8Encoding]::new($false))

$scope = @{ unit = 'assignment'; total = $assignmentCount; inspected = $assignmentCount; skipped = 0; timedOut = 0; failed = 0 }
New-StageModuleResult @identity -Source @('azure-policy-built-in') -CoverageState complete -Scope $scope -ArtifactPath $planPath
