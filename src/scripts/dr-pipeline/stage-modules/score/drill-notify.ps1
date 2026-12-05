#Requires -Version 7.4

<#
.SYNOPSIS
    The drill-notify stage module (stage score, class lifecycle-job): whether the notification path of the five Forge alert rules is wired.

.DESCRIPTION
    Read-only. The module lists the action groups and the scheduled query rules of the subscription of the context (Reader at subscription scope; two GET calls through
    Invoke-ScanAzRest at the api-versions of Get-DrillApiVersion, with the call context of New-DrillCallContext) and runs Test-NotificationWiring on them. It never reads
    or prints a receiver name, an address, a callback URI or a service URI: a finding names one of the five rules or a place in the listing, and says how to fix it.

    The result (one stage-result object, no scores; the weight 0 lives in the descriptor):
        complete                          the wiring check passed: five rules, each enabled and listing an action group whose receivers are fine.
        partial(customer-config)          the check only warned, or failed while receivers exist (a legacy ITSM connector, a webhook without Microsoft Entra
                                          authentication, a rule with no action group, a rule that is missing or disabled).
        partial(engine-error)             the wiring check passed, but a listing carried a next link that the wrapper cannot follow, so it is not complete.
        unavailable(customer-config)      no receiver exists behind the rules (including no rule at all), or the context has no subscription id, or the service said
                                          that the subscription was not found.
        unavailable(role)                 the list was refused (401 or 403): the identity needs the Reader role at subscription scope.
        unavailable(timeout)              the deadline of the module passed.
        unavailable(engine-error)         any other failure.
    The coverage scope counts the five rules (alert-rules): inspected are the healthy ones, skipped the ones that are not deployed, failed the others.

    unverified: no list answer of either service was observed; the subscription-scope list
    calls, the list shapes and the member list of a rule at the api-version of the table are read from the Learn pages of the create calls and the Bicep references.

.PARAMETER Context
    The stage context. SubscriptionId (a GUID) is required; DeadlineUtc is the deadline of the module (15 minutes from now when there is none).

.PARAMETER Options
    This module has no option of its own. timeoutMinutes belongs to the orchestrator, which sets DeadlineUtc from it.

.PARAMETER Preflight
    Returns the rows { id, ok, kind, message, remediation? }: customer-config (the context names a subscription) and role (the list can be read, one GET call), or
    timeout or engine-error. It has no side effect and never throws.

.EXAMPLE
    & .\drill-notify.ps1 -Context $context
#>
[CmdletBinding()]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Options', Justification = 'Every module entrypoint has the parameters Context, Options and Preflight; this module has no option, and timeoutMinutes belongs to the orchestrator.')]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A plain import, no -Force: a test that mocks az in the scope of ScanEngine.Common keeps its mock.
$libraryFolder = Join-Path $PSScriptRoot '..' '..' 'lib'
Import-Module (Join-Path $libraryFolder 'DrillLifecycle.Common.psm1')
Import-Module (Join-Path $libraryFolder 'ScanEngine.Common.psm1')
Import-Module (Join-Path $libraryFolder 'StageModule.Common.psm1')
Import-Module (Join-Path $libraryFolder 'DrillNotify.psm1')

$script:ModuleId = 'drill-notify'
$script:ModuleVersion = '1.0.0'
$script:RuleUnit = 'alert-rules'
$script:DefaultTimeoutMinutes = 15

function Get-ContextValue {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$StageContext, [Parameter(Mandatory)][string]$Name)

    $property = $StageContext.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

# The call context of this module: the deadline of the module and the subscription. $null when the stage context names no subscription that is a GUID.
function Get-CallContext {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$StageContext)

    $subscriptionId = Get-ContextValue -StageContext $StageContext -Name 'SubscriptionId'
    if ($subscriptionId -isnot [string] -or $subscriptionId.Length -eq 0) { return $null }
    $deadline = Get-ContextValue -StageContext $StageContext -Name 'DeadlineUtc'
    if ($deadline -isnot [datetime]) { $deadline = [datetime]::UtcNow.AddMinutes($script:DefaultTimeoutMinutes) }
    try { New-DrillCallContext -DeadlineUtc $deadline -SubscriptionId $subscriptionId }
    catch [DrillLifecycleError] { $null }
}

# The reason word of a failed call: only the status code and the kind of the exception are read, never a message.
function Get-FailureReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    if ($exception -is [ScanDeadlineExceeded]) { return 'timeout' }
    if ($exception -is [ScanAzRestFailed]) {
        $status = $exception.StatusCode
        if ($status -is [int] -and ($status -eq 401 -or $status -eq 403)) { return 'role' }
        if ($status -is [int] -and $status -eq 404) { return 'customer-config' }
    }
    'engine-error'
}

function New-PreflightRow {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][bool]$Ok,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Message,
        [string]$Remediation
    )

    $row = [ordered]@{ id = $Id; ok = $Ok; kind = $Kind; message = $Message }
    if (-not $Ok -and $PSBoundParameters.ContainsKey('Remediation')) { $row['remediation'] = $Remediation }
    [pscustomobject]$row
}

function Get-PreflightRow {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$StageContext)

    $rows = [System.Collections.Generic.List[object]]::new()
    $callContext = Get-CallContext -StageContext $StageContext
    if ($null -eq $callContext) {
        $rows.Add((New-PreflightRow -Id 'customer-config' -Ok $false -Kind 'customer-config' -Message 'The stage context names no subscription id that can be read.' -Remediation 'Run the drill with the id of the subscription that holds the Forge alert rules.'))
        return $rows.ToArray()
    }
    $rows.Add((New-PreflightRow -Id 'customer-config' -Ok $true -Kind 'customer-config' -Message 'The stage context names a subscription.'))
    $subscriptionId = [string](Get-ContextValue -StageContext $StageContext -Name 'SubscriptionId')
    try {
        [void](Invoke-ScanAzRest -Context $callContext -Uri "/subscriptions/$subscriptionId/providers/Microsoft.Insights/actionGroups?api-version=$(Get-DrillApiVersion -Name actionGroups)")
        $rows.Add((New-PreflightRow -Id 'role' -Ok $true -Kind 'rbac' -Message 'The action groups of the subscription can be listed.'))
    }
    catch {
        switch -CaseSensitive (Get-FailureReason -ErrorRecord $_) {
            'role' { $rows.Add((New-PreflightRow -Id 'role' -Ok $false -Kind 'rbac' -Message 'The list of the action groups was refused.' -Remediation 'Give the identity that runs the module the Reader role at subscription scope.')) }
            'timeout' { $rows.Add((New-PreflightRow -Id 'timeout' -Ok $false -Kind 'timeout' -Message 'The deadline of the module passed before the list was read.')) }
            'customer-config' { $rows.Add((New-PreflightRow -Id 'customer-config' -Ok $false -Kind 'customer-config' -Message 'The service did not find the subscription.' -Remediation 'Run the drill with the id of a subscription that exists.')) }
            default { $rows.Add((New-PreflightRow -Id 'engine-error' -Ok $false -Kind 'engine-error' -Message 'The list of the action groups failed.')) }
        }
    }
    $rows.ToArray()
}

# One finding for each check of the wiring: the problem as the title, the fix as the remediation, never a name of an action group or a receiver.
function ConvertTo-FindingList {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check)

    $count = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
    $findings = [System.Collections.Generic.List[object]]::new()
    foreach ($check in $Check) {
        $number = 1
        if ($count.ContainsKey($check.Id)) { $number = $count[$check.Id] + 1 }
        $count[$check.Id] = $number
        $severity = if ([string]::Equals($check.Outcome, 'fail', [System.StringComparison]::Ordinal)) { 'high' } else { 'medium' }
        $findings.Add(@{
                id          = ('wiring-{0}-{1}' -f $check.Id, $number)
                severity    = $severity
                category    = 'configuration'
                title       = $check.Problem
                remediation = $check.Fix
            })
    }
    , $findings.ToArray()
}

function New-ModuleResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][datetime]$StartedAt,
        [Parameter(Mandatory)][ValidateSet('complete', 'partial', 'unavailable', IgnoreCase = $false)][string]$State,
        [string]$Reason,
        [object]$Scope,
        [AllowEmptyCollection()][object[]]$Finding = @()
    )

    $arguments = @{
        Stage         = 'score'
        ModuleId      = $script:ModuleId
        ModuleVersion = $script:ModuleVersion
        ModuleClass   = 'lifecycle-job'
        Maturity      = 'ga'
        Source        = [string[]]@(
            ('Microsoft.Insights/actionGroups api-version ' + (Get-DrillApiVersion -Name actionGroups))
            ('Microsoft.Insights/scheduledQueryRules api-version ' + (Get-DrillApiVersion -Name scheduledQueryRules))
        )
        StartedAt     = $StartedAt
        CompletedAt   = [datetime]::UtcNow
        CoverageState = $State
        Finding       = $Finding
    }
    if ($State -cne 'complete') { $arguments['Reason'] = $Reason }
    if ($null -ne $Scope) { $arguments['Scope'] = $Scope }
    New-StageModuleResult @arguments
}

function Invoke-NotifyModule {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$StageContext)

    $startedAt = [datetime]::UtcNow
    $callContext = Get-CallContext -StageContext $StageContext
    if ($null -eq $callContext) { return (New-ModuleResult -StartedAt $startedAt -State 'unavailable' -Reason 'customer-config') }
    try { $listing = Get-NotificationListing -CallContext $callContext }
    catch { return (New-ModuleResult -StartedAt $startedAt -State 'unavailable' -Reason (Get-FailureReason -ErrorRecord $_)) }

    $wiring = Test-NotificationWiring -ActionGroup $listing.ActionGroup -Rule $listing.Rule
    $total = @($wiring.Rule).Count
    $healthy = @($wiring.Rule | Where-Object { $_.Healthy }).Count
    $missing = @($wiring.Rule | Where-Object { -not $_.Found }).Count
    $scope = @{ unit = $script:RuleUnit; total = $total; inspected = $healthy; skipped = $missing; timedOut = 0; failed = ($total - $healthy - $missing) }
    $findings = ConvertTo-FindingList -Check @($wiring.Check)

    if ($wiring.ReceiverCount -eq 0) { return (New-ModuleResult -StartedAt $startedAt -State 'unavailable' -Reason 'customer-config' -Finding $findings) }
    if ([string]::Equals($wiring.Outcome, 'pass', [System.StringComparison]::Ordinal)) {
        if ($listing.Truncated) { return (New-ModuleResult -StartedAt $startedAt -State 'partial' -Reason 'engine-error' -Scope $scope -Finding $findings) }
        return (New-ModuleResult -StartedAt $startedAt -State 'complete' -Scope $scope -Finding $findings)
    }
    New-ModuleResult -StartedAt $startedAt -State 'partial' -Reason 'customer-config' -Scope $scope -Finding $findings
}

if ($Preflight) {
    try { Get-PreflightRow -StageContext $Context }
    catch { New-PreflightRow -Id 'engine-error' -Ok $false -Kind 'engine-error' -Message 'The module failed before it could check its prerequisites.' }
}
else {
    try { Invoke-NotifyModule -StageContext $Context }
    catch { New-ModuleResult -StartedAt ([datetime]::UtcNow) -State 'unavailable' -Reason 'engine-error' }
}
