#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module isolated-reip (stage deploy, class twin-builder): it checks that the twin leads nowhere out of itself, in the plan or in the deployed group.

.DESCRIPTION
    The module follows the stage-result contract and the stage-descriptor contract. Options.phase is plan (the default) or observed; both phases judge by the one rule table of IsolatedReip.psm1 (Get-IsolationRules), through the one view
    (ConvertTo-IsolationView), so the two checks cannot drift.

    plan      reads <ArtifactsDir>/stage-modules/deploy/twin-builder.plan.json (what the twin builder wrote) and runs Test-TwinIsolation -Plan over it. It reads nothing in Azure.
    observed  reads the deployed twin group through Get-ObservedTwin (six Resource Manager GET calls through Invoke-ScanAzRest, never Resource Graph) and runs Test-TwinIsolation -Observed over what it found.

    A violated rule is one finding: id isolation-<rule> (the ids of Get-IsolationRules), severity critical, category configuration, the title and the remediation of the rule (the title names no resource) and the refs
    that violate it in resourceRef (names inside the twin, never an id or an address). The coverage of the stage-result contract has no member for rule ids, so the coverage stays complete, with the scope unit rule, total the rules of the table and inspected
    the same: the rule ids are in the finding ids. An unavailable result has the Reason customer-config (the phase, the plan or the run context is not valid), twin-not-provisioned (the group is not there), role (a 401 or
    403), timeout (the deadline passed) or engine-error (any other answer, or a page that this module does not follow). The module writes nothing.

    -Preflight answers one row {id, ok, kind, message, remediation}: customer-config. It reads no resource and never throws; an unexpected failure is one row engine-error.

.PARAMETER Context
    The stage context of New-StageContext (ArtifactsDir for the phase plan; SubscriptionId and TwinRg for the phase observed).

.PARAMETER Options
    phase: plan or observed.

.PARAMETER Preflight
    Checks the option and the input of the phase and returns the row; reads no resource.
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
Import-Module (Join-Path $libRoot 'IsolatedReip.psm1')

$moduleId = 'isolated-reip'
$planName = 'twin-builder.plan.json'
$planPath = "stage-modules/deploy/$planName"
$maxRefs = 20

# What a failed check says, by its Detail (a token that names no value).
$text = @{
    'unknown-option'   = @('The options name an option that this module does not have.', 'Use only phase, spelled as written.')
    'phase-option'     = @('phase is not plan or observed.', 'Set phase to plan or to observed.')
    'plan-missing'     = @('The twin plan was not found.', 'Run the module twin-builder first: it writes stage-modules/deploy/twin-builder.plan.json under the artifacts folder.')
    'plan-invalid'     = @('The twin plan is not a plan: it is not JSON or it has no network.', 'Run the module twin-builder again and do not edit its artifact.')
    'observed-context' = @('The run has no subscription or no twin resource group that the observed phase can read.', 'Run the module in a context that has the subscription id and the twin resource group of the run.')
}

function Get-ContextText {
    # A text member of the context, or an empty text.
    param([Parameter(Mandatory)][string]$Name)

    $property = $Context.PSObject.Properties[$Name]
    if ($null -ne $property -and $property.Value -is [string]) { return $property.Value }
    ''
}

function Get-PhaseFact {
    # {Phase, Detail}: the phase to run (plan when the option is absent), or the Detail of the refusal. Names and values are compared as they are written, ordinally.
    param([Parameter(Mandatory)][hashtable]$Option)

    foreach ($key in $Option.Keys) {
        if ($key -isnot [string] -or -not [string]::Equals($key, 'phase', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Phase = ''; Detail = 'unknown-option' } }
    }
    if (-not $Option.ContainsKey('phase')) { return [pscustomobject]@{ Phase = 'plan'; Detail = $null } }
    $phase = $Option['phase']
    foreach ($known in @('plan', 'observed')) {
        if ($phase -is [string] -and [string]::Equals($phase, $known, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Phase = $known; Detail = $null } }
    }
    [pscustomobject]@{ Phase = ''; Detail = 'phase-option' }
}

function Read-TwinPlan {
    # {Detail, Plan}: Detail is plan-missing or plan-invalid, else $null. A plan here is a JSON object whose network has a vnets member: nothing is judged by a document that is not one.
    $artifactsDir = Get-ContextText -Name 'ArtifactsDir'
    $path = ''
    if ($artifactsDir.Length -gt 0) { $path = [System.IO.Path]::Combine($artifactsDir, 'stage-modules', 'deploy', $planName) }
    if ($path.Length -eq 0 -or -not [System.IO.File]::Exists($path)) { return [pscustomobject]@{ Detail = 'plan-missing'; Plan = $null } }
    $content = [System.IO.File]::ReadAllText($path)
    try { $plan = ConvertFrom-Json -InputObject $content -Depth 30 }
    catch { return [pscustomobject]@{ Detail = 'plan-invalid'; Plan = $null } }
    if ($plan -isnot [pscustomobject]) { return [pscustomobject]@{ Detail = 'plan-invalid'; Plan = $null } }
    $network = $plan.PSObject.Properties['network']
    if ($null -eq $network -or $network.Value -isnot [pscustomobject] -or $null -eq $network.Value.PSObject.Properties['vnets']) { return [pscustomobject]@{ Detail = 'plan-invalid'; Plan = $null } }
    [pscustomobject]@{ Detail = $null; Plan = $plan }
}

function Get-InputDetail {
    # $null when the input of the phase is there, else the Detail. Used by the pre-flight; the body meets the same facts again when it reads.
    param([Parameter(Mandatory)][string]$Phase)

    if ([string]::Equals($Phase, 'plan', [System.StringComparison]::Ordinal)) { return (Read-TwinPlan).Detail }
    if ((Get-ContextText -Name 'SubscriptionId').Length -eq 0 -or (Get-ContextText -Name 'TwinRg').Length -eq 0) { return 'observed-context' }
    $null
}

if ($Preflight) {
    try {
        $phaseFact = Get-PhaseFact -Option $Options
        $detail = $phaseFact.Detail
        if ($null -eq $detail) { $detail = Get-InputDetail -Phase $phaseFact.Phase }
        $row = [pscustomobject][ordered]@{ id = 'customer-config'; ok = $true; kind = 'customer-config'; message = 'The option phase and the input of that phase are valid.' }
        if ($null -ne $detail) { $row = [pscustomobject][ordered]@{ id = 'customer-config'; ok = $false; kind = 'customer-config'; message = $text[$detail][0]; remediation = $text[$detail][1] } }
    }
    catch {
        # A .NET method that fails reaches here wrapped by PowerShell: the type of what failed is the more useful name.
        $failure = $_.Exception
        if ($failure -is [System.Management.Automation.MethodInvocationException] -and $null -ne $failure.InnerException) { $failure = $failure.InnerException }
        $row = [pscustomobject][ordered]@{ id = 'engine-error'; ok = $false; kind = 'tool'; message = $failure.GetType().Name }
    }
    $row
    return
}

$startedAt = [datetime]::UtcNow
$identity = @{ Stage = 'deploy'; ModuleId = $moduleId; ModuleClass = 'twin-builder'; Maturity = 'ga'; StartedAt = $startedAt }
$unavailable = {
    param([string]$Reason, [string[]]$Source)
    New-StageModuleResult @identity -Source $Source -CoverageState unavailable -Reason $Reason
}

function Get-IsolationFinding {
    # One finding for each violated rule, in the order of the rule table: the id isolation-<rule>, the title and the remediation of the rule, and the refs that violate it (the first ones, when there are many).
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Violation, [string]$EvidenceRef = '')

    foreach ($rule in (Get-IsolationRules)) {
        $ref = @($Violation | Where-Object { [string]::Equals([string]$_.Rule, [string]$rule.Id, [System.StringComparison]::Ordinal) } | ForEach-Object { [string]$_.Ref })
        if ($ref.Count -eq 0) { continue }
        $shown = ($ref | Select-Object -First $maxRefs) -join ', '
        if ($ref.Count -gt $maxRefs) { $shown = '{0} and {1} more' -f $shown, ($ref.Count - $maxRefs) }
        $finding = [ordered]@{ id = 'isolation-' + $rule.Id; severity = 'critical'; category = 'configuration'; title = $rule.Title; resourceRef = $shown; remediation = $rule.Remediation }
        if ($EvidenceRef.Length -gt 0) { $finding['evidenceRef'] = $EvidenceRef }
        [pscustomobject]$finding
    }
}

$phaseFact = Get-PhaseFact -Option $Options
if ($null -ne $phaseFact.Detail) { return (& $unavailable 'customer-config' @()) }

$verdict = $null
$evidenceRef = ''
$source = @('twin-plan')
if ([string]::Equals($phaseFact.Phase, 'plan', [System.StringComparison]::Ordinal)) {
    $read = Read-TwinPlan
    if ($null -ne $read.Detail) { return (& $unavailable 'customer-config' $source) }
    $verdict = Test-TwinIsolation -Plan $read.Plan
    $evidenceRef = $planPath
}
else {
    $source = @('azure-resource-manager')
    try { $observed = Get-ObservedTwin -Context $Context }
    catch [System.ArgumentException] { return (& $unavailable 'customer-config' $source) }
    if ($observed.State -ceq 'unavailable') { return (& $unavailable ([string]$observed.Reason) $source) }
    $verdict = Test-TwinIsolation -Observed $observed.Observed
}

$ruleCount = @(Get-IsolationRules).Count
$scope = @{ unit = 'rule'; total = $ruleCount; inspected = $ruleCount; skipped = 0; timedOut = 0; failed = 0 }
$finding = @(Get-IsolationFinding -Violation @($verdict.Violation) -EvidenceRef $evidenceRef)
New-StageModuleResult @identity -Source $source -CoverageState complete -Scope $scope -Finding $finding
