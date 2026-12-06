#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module twin-stack (stage deploy, class twin-builder): it creates the twin as a subscription-scope Deployment Stack and returns one stage-module result.

.DESCRIPTION
    The stage-module entrypoint of the twin stack, following the stage-result contract and the stage-descriptor contract. The script decides nothing about what to delete and starts no az command: it reads the twin plan that
    the twin builder wrote (Read-TwinBuilderPlan: group.name, group.mode, group.region and tags of <ArtifactsDir>/stage-modules/deploy/twin-builder.plan.json, and the file twin-builder.parameters.json beside
    it), takes the four run tags from the plan by key (ConvertTo-TwinRunTag, never composed here), builds the stack plan (New-TwinStackPlan over the stack template of the repository,
    Get-TwinStackTemplatePath) and calls Invoke-TwinStackDeployWithCleanup of TwinStack.psm1, which runs the approval gate, the stack lookup, the what-if, the cleanup ref, the create and the poll, and
    removes a deploy that did not complete through the cleanup executor and checks the teardown. Azure is reached only through that module.

    -Preflight is a gate that fails closed and changes nothing. It returns one row {id, ok, kind, message} for each check, in this order, and ends the list at the first row that is not ok; the id of that row
    is the reason of unavailable(<id>): the approval record (role), the twin plan, its parameters file and the stack template (customer-config, or review-required for a template under a folder named
    derived), the Azure CLI version 2.61.0 or later through the wrapper (customer-config), the effective permissions of the caller against the approval (role: missing-action, or probe-unavailable when the
    read is not allowed), the stack count against 90 percent of the limit of 800 (quota) and the state of the twin group (twin-group-conflict).

    The body returns not-applicable(whatif) under -WhatIf and otherwise one of: complete for a stack that succeeded and carries the four run tags; unavailable(customer-config) for a plan, a parameters file or
    a template that is missing or invalid; unavailable(review-required); unavailable(role); unavailable(twin-group-conflict) for a stack that already exists; unavailable(deploy-failed) after the teardown
    ran; unavailable(cleanup-failed) when the teardown left something. A passed module deadline raises ScanDeadlineExceeded, which the orchestrator turns into unavailable(timeout). The evidence is the stack
    name, the managed resource count and the group mode, written to <ArtifactsDir>/stage-modules/deploy/twin-stack.summary.json (no id), and evidence.artifactPath points at it. The ref of a completed twin
    stays in Context.Restore.CleanupRefs: its TTL, the drill-lifecycle group sweeper or an operator removes it; the driver never does.

.PARAMETER Context
    The stage context of New-StageContext.

.PARAMETER Options
    denyMode (none, denyDelete, denyWriteAndDelete), excludedPrincipals, excludedActions and stackApproval, as the descriptor says; timeoutMinutes is read by the orchestrator for the deadline.

.PARAMETER Preflight
    Answers the rows of the checks above and does nothing else.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$lib = Join-Path $PSScriptRoot '..' '..' 'lib'
Import-Module (Join-Path $lib 'ScanEngine.Common.psm1')
Import-Module (Join-Path $lib 'StageModule.Common.psm1')
Import-Module (Join-Path $lib 'TwinStack.psm1')

$summaryPath = 'stage-modules/deploy/twin-stack.summary.json'

function Get-ContextText {
    # A text member of the context, or an empty text.
    param([Parameter(Mandatory)][string]$Name)

    $property = $Context.PSObject.Properties[$Name]
    if ($null -ne $property -and $property.Value -is [string]) { return $property.Value }
    ''
}

function Get-OptionList {
    # The items of a list option as text; an absent option is an empty list. A value that is not text is kept as its text, so that the plan refuses it by name.
    param([Parameter(Mandatory)][string]$Name)

    if (-not $Options.ContainsKey($Name) -or $null -eq $Options[$Name]) { return }
    foreach ($item in @($Options[$Name])) { if ($null -ne $item) { [string]$item } }
}

function Get-ReasonToken {
    # The reason of a typed refusal as the module returns it: a refused wrapper call is a path or a value that az cannot take safely, which is the customer's configuration.
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Reason)

    if ([string]::Equals($Reason, 'cli-refused', [System.StringComparison]::Ordinal)) { return 'customer-config' }
    $Reason
}

$runId = Get-ContextText -Name 'RunId'
$subscription = Get-ContextText -Name 'SubscriptionId'
$artifactsDir = Get-ContextText -Name 'ArtifactsDir'
$sourceGroup = Get-ContextText -Name 'SourceCellRg'

if ($Preflight) {
    $row = {
        param([bool]$Ok, [string]$Id, [string]$Kind, [string]$Message)
        [pscustomobject]@{ id = $Id; ok = $Ok; kind = $Kind; message = $Message }
    }
    $rows = [System.Collections.Generic.List[object]]::new()
    try {
        $record = Test-TwinStackApproval -Options $Options -Context $Context -RecordOnly
        if (-not $record.Ok) { $rows.Add((& $row $false $record.Reason 'rbac' ([string]$record.Detail))); return $rows.ToArray() }
        $rows.Add((& $row $true 'approval-record' 'rbac' 'The approval record is complete.'))

        $plan = Read-TwinBuilderPlan -ArtifactsDir $artifactsDir
        $null = Get-TwinStackTemplatePath
        $rows.Add((& $row $true 'plan-files' 'customer-config' 'The twin plan, its parameters file and the stack template exist.'))

        $version = Test-TwinCliVersion
        if (-not $version.Ok) { $rows.Add((& $row $false 'customer-config' 'tool' ([string]$version.Detail))); return $rows.ToArray() }
        $rows.Add((& $row $true 'cli-version' 'tool' 'The Azure CLI has az stack.'))

        $read = Get-TwinEffectivePermission -Context $Context -SubscriptionId $subscription
        if ($read.State -cne 'ok') { $rows.Add((& $row $false 'role' 'rbac' 'probe-unavailable')); return $rows.ToArray() }
        $approval = Test-TwinStackApproval -Options $Options -Context $Context -EffectivePermission $read.Permission
        if (-not $approval.Ok) { $rows.Add((& $row $false $approval.Reason 'rbac' (@([string]$approval.Detail) + @($approval.Missing) -join ' '))); return $rows.ToArray() }
        $rows.Add((& $row $true 'effective-permissions' 'rbac' 'The caller holds the actions that the approval names.'))

        $count = Get-TwinStackCount -Context $Context -SubscriptionId $subscription
        if (-not $count.Ok) { $rows.Add((& $row $false 'quota' 'quota' ([string]$count.Detail))); return $rows.ToArray() }
        $rows.Add((& $row $true 'stack-count' 'quota' 'The subscription is below 90 percent of the stack limit.'))

        try { $state = Get-TwinGroupState -Context $Context -SubscriptionId $subscription -Group $plan.GroupName }
        catch {
            if ($_.Exception -isnot [TwinStackError]) { throw }
            $rows.Add((& $row $false 'twin-group-conflict' 'customer-config' ([string]$_.Exception.Detail)))
            return $rows.ToArray()
        }
        $verdict = Test-TwinGroupAdoptable -GroupState $state -RunId $runId -Group $plan.GroupName -SourceCellRg $sourceGroup
        if ($null -eq $verdict.Mode) { $rows.Add((& $row $false 'twin-group-conflict' 'customer-config' ([string]$verdict.Reason))); return $rows.ToArray() }
        if (-not [string]::Equals([string]$verdict.Mode, $plan.GroupMode, [System.StringComparison]::Ordinal)) { $rows.Add((& $row $false 'twin-group-conflict' 'customer-config' 'mode-mismatch')); return $rows.ToArray() }
        $rows.Add((& $row $true 'group-state' 'customer-config' 'The twin group can be used in the mode of the plan.'))
    }
    catch {
        $exception = $_.Exception
        if ($exception -is [ScanDeadlineExceeded]) { $rows.Add((& $row $false 'timeout' 'tool' 'The module deadline passed during the preflight.')) }
        elseif ($exception -is [TwinStackError]) { $rows.Add((& $row $false (Get-ReasonToken -Reason $exception.Reason) 'customer-config' ([string]$exception.Detail))) }
        else { $rows.Add((& $row $false 'engine-error' 'tool' $exception.GetType().Name)) }
    }
    return $rows.ToArray()
}

$started = [datetime]::UtcNow
$stage = $(if ($null -ne $Context.PSObject.Properties['Stage']) { [string]$Context.Stage } else { 'deploy' })
$common = @{ Stage = $stage; ModuleId = 'twin-stack'; ModuleVersion = '1.0.0'; StartedAt = $started }

if (-not $PSCmdlet.ShouldProcess("the twin Deployment Stack of run $runId", 'Create')) {
    return (New-StageModuleResult @common -CoverageState not-applicable -Reason whatif)
}

$stackName = ''
try { $stackName = Get-TwinStackName -RunId $runId }
catch { $stackName = '' } # an invalid run id is refused below by the plan, as customer-config

function Write-Summary {
    # The evidence of a run, under ArtifactsDir: the outcome with its reason, the stack name, the managed count and the group mode, and no id. Returns the path relative to ArtifactsDir, or an empty text when there is no folder.
    param(
        [Parameter(Mandatory)][string]$Outcome,
        [string]$Reason = '',
        [string]$Detail = '',
        [AllowNull()][object]$ManagedCount = $null,
        [string]$GroupMode = ''
    )

    if ($artifactsDir.Length -eq 0) { return '' }
    $content = [ordered]@{
        schemaVersion = 1
        module        = 'twin-stack'
        outcome       = $Outcome
        reason        = $Reason
        detail        = $Detail
        stackName     = $stackName
        managedCount  = $ManagedCount
        groupMode     = $GroupMode
    }
    $folder = [System.IO.Path]::Combine($artifactsDir, 'stage-modules', 'deploy')
    $null = New-Item -ItemType Directory -Force -Path $folder
    [System.IO.File]::WriteAllText([System.IO.Path]::Combine($folder, 'twin-stack.summary.json'), (ConvertTo-Json -InputObject $content -Depth 3), [System.Text.UTF8Encoding]::new($false))
    $summaryPath
}

$unavailable = {
    param([string]$Reason, [string]$Detail, [string]$GroupMode)
    $path = Write-Summary -Outcome 'unavailable' -Reason $Reason -Detail $Detail -GroupMode $GroupMode
    New-StageModuleResult @common -CoverageState unavailable -Reason $Reason -ArtifactPath $path
}

$groupMode = ''
try {
    $plan = Read-TwinBuilderPlan -ArtifactsDir $artifactsDir
    $groupMode = $plan.GroupMode
    $tag = ConvertTo-TwinRunTag -Tag $plan.Tag
    $template = Get-TwinStackTemplatePath
    $planArgument = @{
        RunId              = $runId
        GroupName          = $plan.GroupName
        GroupMode          = $plan.GroupMode
        Region             = $plan.Region
        TemplateFile       = $template
        ParametersFile     = $plan.ParametersFile
        Tag                = $tag
        DenyMode           = $(if ($Options.ContainsKey('denyMode') -and $null -ne $Options['denyMode']) { [string]$Options['denyMode'] } else { 'none' })
        ExcludedPrincipal  = [string[]]@(Get-OptionList -Name 'excludedPrincipals')
        ExcludedAction     = [string[]]@(Get-OptionList -Name 'excludedActions')
    }
    $stackPlan = New-TwinStackPlan @planArgument
    $read = Get-TwinEffectivePermission -Context $Context -SubscriptionId $subscription
    if ($read.State -cne 'ok') { return (& $unavailable 'role' 'probe-unavailable' $groupMode) }
    $deployed = Invoke-TwinStackDeployWithCleanup -Context $Context -Options $Options -EffectivePermission $read.Permission -Plan $stackPlan
}
catch {
    if ($_.Exception -isnot [TwinStackError]) { throw }
    return (& $unavailable (Get-ReasonToken -Reason $_.Exception.Reason) ([string]$_.Exception.Detail) $groupMode)
}

if (-not $deployed.Succeeded) { return (& $unavailable ([string]$deployed.Reason) ([string]$deployed.Detail) $groupMode) }

$path = Write-Summary -Outcome 'complete' -ManagedCount $deployed.Deployment.ManagedCount -GroupMode $deployed.Deployment.GroupMode
New-StageModuleResult @common -CoverageState complete -Scope @{ unit = 'stack'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } -ArtifactPath $path
