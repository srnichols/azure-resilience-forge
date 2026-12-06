#Requires -Version 7.4

<#
.SYNOPSIS
    The operator's teardown of a twin by its run id: it deletes the stacks that the run created, each only after the one ownership proof, and then asserts that nothing is left.

.DESCRIPTION
    The script derives the two exact stack names of the run (stack-forge-twin-<RunId> and stack-forge-twin-src-<RunId>, Get-TwinStackName), reads each stack by its exact name (no list, no
    prefix, no tag search: a stack that has this run's tag and another name is never read), builds the expected proof with the derived group (Get-TwinGroupName, or -AdoptedGroup for the twin stack in
    mode adopt) and deletes only a stack that Test-TwinStackOwner proves, through Remove-TwinStack: the same proof and the same delete as the twin-stack handler of the cleanup executor, so the two cannot
    disagree. A stack that is refused is reported with its reason and is never deleted. The script never deletes a group directly, never reads a stack list, and does not copy the reject list of
    Invoke-TtlCleanup.ps1 (the protected groups come from Get-TwinProtectedGroup). It then runs Assert-NoOrphans.ps1 as a child process and returns its exit code (1 as well when a stack was refused or
    failed).

    A DRY RUN IS THE DEFAULT: without -Execute nothing is deleted; the script reads, proves and says what it would delete, and validates the orphan check without querying. -Execute deletes (and asks
    for each stack, because ConfirmImpact is High: a non-interactive run needs -Confirm:$false). -WhatIf with -Execute still deletes nothing.

    -BypassStackOutOfSync exists for a human and nobody else: it needs -Execute and an explicit -Confirm (a person reads the managed list that the refusal printed first), and it appends the CLI flag
    --bypass-stack-out-of-sync-error to the delete of a proven stack. Nothing else in this repository passes it.

.PARAMETER RunId
    The run id: 1 to 40 lower-case letters, digits and dashes (the rule of Get-ForgeRunTag).

.PARAMETER SubscriptionId
    The subscription of the twin, a lower-case GUID. It is mandatory so that a stack is never read or deleted in the subscription that the CLI happens to use: every read goes to this subscription and every stack delete
    carries it as --subscription (Remove-TwinStack refuses a proof in another subscription). Assert-NoOrphans.ps1 still refuses a subscription that is not the one the Azure CLI uses.

.PARAMETER AdoptedGroup
    The existing group that the twin stack sits beside (mode adopt, such as the marker group of the drill-lifecycle group runner). The stack then manages no group, so a delete can never remove it. Absent in mode create.

.PARAMETER Execute
    Deletes. Without it the script is a dry run.

.PARAMETER BypassStackOutOfSync
    For a human, after the managed list was reviewed. Needs -Execute and -Confirm.

.PARAMETER OrphanCheckPath
    The orphan check that the script starts as a child process; the sibling Assert-NoOrphans.ps1 by default. A test passes a stand-in.

.EXAMPLE
    .\Invoke-TwinStackTeardown.ps1 -RunId dr-20261110-ab12cd34 -SubscriptionId <subscription id>    # the dry run

.EXAMPLE
    .\Invoke-TwinStackTeardown.ps1 -RunId dr-20261110-ab12cd34 -SubscriptionId <subscription id> -Execute -Confirm:$false
#>

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$RunId,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$SubscriptionId,

    [Parameter()]
    [string]$AdoptedGroup = '',

    [Parameter()]
    [switch]$Execute,

    [Parameter()]
    [switch]$BypassStackOutOfSync,

    [Parameter()]
    [string]$OrphanCheckPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---- guards (terminating, before anything is read) ----
if ($RunId -cnotmatch '^[a-z0-9][a-z0-9-]{0,39}\z') {
    Write-Error 'RUN ID GUARD: -RunId is 1 to 40 lower-case letters, digits and dashes and starts with a letter or a digit. Nothing was called.'
    exit 1
}
if ($SubscriptionId -cnotmatch '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z') {
    Write-Error 'SUBSCRIPTION GUARD: -SubscriptionId is the lower-case GUID of the subscription of the twin. Nothing was called.'
    exit 1
}
if (-not [string]::IsNullOrEmpty($AdoptedGroup) -and ($AdoptedGroup -cnotmatch '^[A-Za-z0-9_().-]{1,90}\z' -or $AdoptedGroup -ceq '.' -or $AdoptedGroup -ceq '..' -or $AdoptedGroup.EndsWith('.', [System.StringComparison]::Ordinal))) {
    Write-Error 'GROUP GUARD: -AdoptedGroup is 1 to 90 of A-Z a-z 0-9 _ ( ) . - and not a dot segment. Nothing was called.'
    exit 1
}
if ($BypassStackOutOfSync -and (-not $Execute -or -not ($PSBoundParameters.ContainsKey('Confirm') -and $PSBoundParameters['Confirm']))) {
    Write-Error 'BYPASS GUARD: -BypassStackOutOfSync is for a human after the managed list was reviewed: it needs -Execute and an explicit -Confirm. Nothing was called.'
    exit 1
}
if ([string]::IsNullOrWhiteSpace($OrphanCheckPath)) { $OrphanCheckPath = Join-Path $PSScriptRoot 'Assert-NoOrphans.ps1' }
if (-not (Test-Path -LiteralPath $OrphanCheckPath -PathType Leaf)) {
    Write-Error 'The orphan check script does not exist, so a teardown could not be proven. Nothing was called.'
    exit 1
}

Import-Module (Join-Path $PSScriptRoot 'lib' 'TwinStack.psm1')

$dryRun = -not $Execute
$failures = 0

function New-StackContext {
    # A fresh 60 minute budget for each call that waits, so that the second stack is not starved by the first.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param()

    [pscustomobject]@{ RunId = $RunId; SubscriptionId = $SubscriptionId; DeadlineUtc = [datetime]::UtcNow.AddMinutes(60) }
}

function Get-StackVerdict {
    # Reads one stack by its exact name and proves it; deletes nothing. Returns {Name, State (absent, unreadable, refused or proven), Expected, GroupName, GroupMode, Managed, Text}.
    param([Parameter(Mandatory)][string]$Role, [Parameter(Mandatory)][string]$GroupName, [Parameter(Mandatory)][string]$GroupMode)

    $name = Get-TwinStackName -RunId $RunId -Role $Role
    $expected = [pscustomobject]@{ StackName = $name; GroupId = ('/subscriptions/{0}/resourceGroups/{1}' -f $SubscriptionId, $GroupName); GroupMode = $GroupMode; RunId = $RunId }
    $verdict = [ordered]@{ Name = $name; State = 'absent'; Expected = $expected; GroupName = $GroupName; GroupMode = $GroupMode; Managed = [string[]]@(); Text = "[STACK] ${name}: not found, nothing to delete" }
    $read = Read-TwinStack -Context (New-StackContext) -SubscriptionId $SubscriptionId -StackName $name
    if ($read.State -ceq 'absent') { return [pscustomobject]$verdict }
    if ($read.State -cne 'present') {
        $verdict.State = 'unreadable'
        $verdict.Text = "[STACK] ${name}: REFUSED (stack-unreadable): the stack could not be read, so it is not proven"
        return [pscustomobject]$verdict
    }
    $proof = Test-TwinStackOwner -Stack $read.Stack -Expected $expected
    $verdict.Managed = [string[]]@($proof.Managed)
    $managedText = "managed: $(@($proof.Managed).Count) item(s) $(@($proof.Managed) -join ', ')"
    if ($proof.Proven) {
        $verdict.State = 'proven'
        $verdict.Text = "[STACK] ${name}: proven ($GroupMode group $GroupName); $managedText"
    }
    else {
        $verdict.State = 'refused'
        $verdict.Text = "[STACK] ${name}: REFUSED ($($proof.Reason)); $managedText"
    }
    [pscustomobject]$verdict
}

$twinGroup = $(if ([string]::IsNullOrEmpty($AdoptedGroup)) { Get-TwinGroupName -RunId $RunId -Role twin } else { $AdoptedGroup })
$twinMode = $(if ([string]::IsNullOrEmpty($AdoptedGroup)) { 'create' } else { 'adopt' })
if ($dryRun) { Write-Output 'DRY RUN: nothing is deleted. Add -Execute to delete the stacks that are proven.' }
$verdicts = @(
    Get-StackVerdict -Role twin -GroupName $twinGroup -GroupMode $twinMode
    Get-StackVerdict -Role source -GroupName (Get-TwinGroupName -RunId $RunId -Role source) -GroupMode create
)
foreach ($verdict in $verdicts) {
    $name = $verdict.Name
    if ($verdict.State -ceq 'absent') { Write-Output $verdict.Text; continue }
    if ($verdict.State -cne 'proven') { $failures++; Write-Output $verdict.Text; continue }
    if ($dryRun) { Write-Output "$($verdict.Text); DRY RUN, it would be deleted with -Execute"; continue }
    Write-Output $verdict.Text
    $action = $(if ($BypassStackOutOfSync) { 'Delete the stack and everything it manages (action-on-unmanage deleteAll), with the out-of-sync bypass: the managed list was reviewed' } else { 'Delete the stack and everything it manages (action-on-unmanage deleteAll)' })
    if (-not $PSCmdlet.ShouldProcess("deployment stack $name", $action)) { Write-Output "[STACK] ${name}: not deleted (declined or -WhatIf)"; continue }
    try {
        $removal = $(if ($BypassStackOutOfSync) { Remove-TwinStack -Context (New-StackContext) -Expected $verdict.Expected -BypassStackOutOfSync } else { Remove-TwinStack -Context (New-StackContext) -Expected $verdict.Expected })
        Write-Output "[STACK] ${name}: $($removal.state) ($($removal.reason))"
    }
    catch {
        $failures++
        if ($_.Exception -is [TwinStackCleanupFailed]) {
            $hint = $(if ($_.Exception.Detail -ceq 'out-of-sync') { ' The stack list may be out of sync: review the managed items above, then an operator may run this script again with -BypassStackOutOfSync -Execute -Confirm (that passes --bypass-stack-out-of-sync-error).' } else { '' })
            Write-Output "[STACK] ${name}: FAILED ($($_.Exception.Detail)); managed: $(@($_.Exception.Managed).Count) item(s) $(@($_.Exception.Managed) -join ', ').$hint"
        }
        else { Write-Output "[STACK] ${name}: FAILED (unexpected error: $($_.Exception.GetType().Name))" }
    }
}

# ---- the orphan check, as a child process (it ends with exit 1 on a failure) ----
$orphanArgument = [System.Collections.Generic.List[string]]::new()
$orphanArgument.AddRange([string[]]@('-NoProfile', '-File', $OrphanCheckPath, '-RunId', $RunId, '-SubscriptionId', $SubscriptionId))
if ($dryRun -or $WhatIfPreference) { $orphanArgument.Add('-DryRun') }
elseif ($twinMode -ceq 'create') { $orphanArgument.AddRange([string[]]@('-TwinRg', $twinGroup)) }
$pwsh = (Get-Process -Id $PID).Path
$orphanLine = @(& $pwsh @($orphanArgument.ToArray()) 2>&1 | ForEach-Object { "$_" })
$orphanExit = [int]$LASTEXITCODE
foreach ($line in $orphanLine) { Write-Output $line }
if ($failures -gt 0 -and $orphanExit -eq 0) { $orphanExit = 1 }
exit $orphanExit
