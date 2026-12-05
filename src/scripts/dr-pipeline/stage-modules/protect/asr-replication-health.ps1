#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module asr-replication-health: the replication health and the worst-case replication RPO of the replicated items of
    one Recovery Services vault, as one stage-module result. It reads and changes nothing.

.DESCRIPTION
    The entrypoint of every stage module: -Context, -Options and -Preflight. The module lists the replicated items of the vault in
    options.vaultId through the client library (Get-AsrReplicatedItem, which follows every page before it yields), summarizes each item
    (ConvertTo-AsrItemSummary) and answers one result that is built by New-StageModuleResult, so it is valid by construction.

    Options. vaultId is the resource id of the vault (a text; its shape is the client's to judge, before any call). maxItems is a whole number from
    1 to 500 (default 100): the items beyond it are not evaluated. rpoThresholdSeconds is a whole number from 1 to 31622400 and has no default: without it
    the RPO is evidence only, and with it an item whose RPO is above it is a finding. A bad option, or none, is unavailable(customer-config) before any call.
    The descriptor holds the same bounds; a test keeps the two equal.

    Coverage. The scope unit is the item: total is the number of items that the vault lists, inspected the items whose health and RPO were read,
    skipped the classic items, the items that report no RPO and the items beyond maxItems, and timedOut the items that the deadline kept the module from
    reaching. When more than one of the following holds, the first one names the reason:
        the vault lists no item                  not-applicable, reason no-replicated-items
        the deadline of the context has passed   partial, reason timeout (the items read before it are kept)
        more items than maxItems                 partial, reason item-limit (scope.skipped counts the items that were not evaluated)
        every item is a classic item             unavailable, reason classic-retired
        some item is a classic item              partial, reason classic-retired (a classic item is never counted as covered)
        some item reports no RPO                 partial, reason rpo-unavailable (a hybrid item reports none: no hybrid RPO member is known to the client)
        every item reports an RPO                complete
    A read that is refused (401, 403) is unavailable(rbac). The deadline is checked here, because the client reads every page before it yields: before the
    list is read, and before each item; a failed read with no status is partial(timeout) when the deadline has passed by then, and an error of the call
    (the typed Asr.* errors of the client, which the orchestrator reports as engine-error) when it has not. Every other failed read is that error too.
    The words rbac, item-limit, no-replicated-items and rpo-unavailable are listed in the descriptor; the others are canonical.

    Findings. Replication health is read by exact words: Normal is healthy, Warning is medium, Critical is high, and every other word, an empty one and an
    absent one are medium and never read as healthy. A classic item has one high finding about its retirement and no other. With a threshold, an item whose
    RPO is above it (strictly) is one more medium finding. Titles are fixed texts with the ordinal of the item, so no machine name and no word of the answer
    is quoted; the resourceRef of a finding is the id of its item. The notes that say what to do (severity info) are for a bad option, a refused read, items
    beyond the limit and facts that could not be written.

    Measurement. The measurement of the RPO is the one that Get-AsrRpoMeasurement builds from the summaries of all items (the largest RPO, source
    platform). It is left out unless the result is complete, so a part of the items, or an item with no RPO, never gives a number.

    Evidence. The result holds pointers only, so the facts of every listed item (an ordinal, the kind, the health and the states, the allowed
    operations, the active location and the RPO, and neither the name nor the id of the item) are written to items.json under
    <ArtifactsDir>/stage-modules/protect/asr-replication-health. evidence.artifactPath names the file and the evidenceRef of a finding names the entry of
    its item. Without an artifacts folder, or with -WhatIf, nothing is written and nothing is pointed at; a file that cannot be written is a warning of
    fixed text and a note, never a failed run. The log lines (verbose) carry counts only.

    -Preflight answers one row, customer-config, that says whether the options are good. It makes no call and writes nothing.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports, made only when the commands are not there yet: a test that mocks one of them (the clock above all) keeps its mock, which a second import into
# this scope would shadow.
$libRoot = Join-Path $PSScriptRoot '..' '..' 'lib'
if ($null -eq (Get-Command -Name New-StageModuleResult -ErrorAction Ignore)) { Import-Module (Join-Path $libRoot 'StageModule.Common.psm1') }
if ($null -eq (Get-Command -Name Get-AsrReplicatedItem -ErrorAction Ignore)) { Import-Module (Join-Path $libRoot 'AsrReplication.psm1') }

$stageName = 'protect'
$moduleId = 'asr-replication-health'
$scopeUnit = 'item'
$classicKind = 'vmware-classic'
$evidenceRelative = 'stage-modules/protect/asr-replication-health/items.json'
$maxItemsDefault = 100
$maxItemsMaximum = 500
$rpoThresholdMaximum = 31622400

# What an option that is wrong says, one text for the result and for -Preflight. The values of the options are never quoted.
$optionProblem = @{
    vaultId             = [pscustomobject]@{ Option = 'vaultId'; Title = 'The option vaultId is not the resource id of a Recovery Services vault.'; Remediation = 'Set options.vaultId in the stage profile to the resource id of the Recovery Services vault that holds the replicated items.' }
    maxItems            = [pscustomobject]@{ Option = 'maxItems'; Title = "The option maxItems is not a whole number from 1 to $maxItemsMaximum."; Remediation = "Set options.maxItems to a whole number from 1 to $maxItemsMaximum, or leave it out for the default of $maxItemsDefault." }
    rpoThresholdSeconds = [pscustomobject]@{ Option = 'rpoThresholdSeconds'; Title = "The option rpoThresholdSeconds is not a whole number of seconds from 1 to $rpoThresholdMaximum."; Remediation = "Set options.rpoThresholdSeconds to a whole number of seconds from 1 to $rpoThresholdMaximum, or leave it out to read the RPO as evidence only." }
}

# The findings about one item: {0} is the ordinal of the item in the list, and a threshold finding adds the RPO as {1} and the threshold as {2}.
$findingText = @{
    'classic-retired'                 = @{ Severity = 'high'; Category = 'posture'; Title = 'Replicated item {0}: classic VMware replication was retired in March 2026, and this item is not covered.'; Remediation = 'Move the machine to the modernized replication appliance: protect it again there, then remove the classic item.' }
    'replication-health-warning'      = @{ Severity = 'medium'; Category = 'recovery'; Title = 'Replicated item {0}: the replication health is Warning.'; Remediation = 'Open the item in the vault, read the health errors that it lists and fix their cause before the next drill.' }
    'replication-health-critical'     = @{ Severity = 'high'; Category = 'recovery'; Title = 'Replicated item {0}: the replication health is Critical.'; Remediation = 'Fix the health errors of the item first: a Critical item may not recover to a recent point. Read them in the vault, under the replicated items.' }
    'replication-health-unrecognized' = @{ Severity = 'medium'; Category = 'recovery'; Title = 'Replicated item {0}: the replication health is not one of Normal, Warning and Critical.'; Remediation = 'Open the item in the vault and read its health. The module counts a health that it does not know as a risk and never as healthy.' }
    'replication-rpo-above-threshold' = @{ Severity = 'medium'; Category = 'recovery'; Title = 'Replicated item {0}: the RPO is {1} seconds, above the threshold of {2} seconds.'; Remediation = 'Find out why the replication lags (the change rate, the bandwidth, the health of the item), or set options.rpoThresholdSeconds to the value that your recovery plan needs.' }
}

function Test-WholeNumberInRange {
    # True when the value is a number of a numeric type (never a text and never a boolean) that is whole and lies from Minimum to Maximum. NaN and the
    # infinities fall out of the comparisons.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][double]$Minimum, [Parameter(Mandatory)][double]$Maximum)

    $isNumber = $Value -is [byte] -or $Value -is [int16] -or $Value -is [int32] -or $Value -is [int64] -or $Value -is [uint16] -or $Value -is [uint32] -or $Value -is [uint64] -or $Value -is [single] -or $Value -is [double] -or $Value -is [decimal]
    if (-not $isNumber) { return $false }
    $number = [double]$Value
    $number -eq [math]::Floor($number) -and $number -ge $Minimum -and $number -le $Maximum
}

function Get-OptionProblem {
    # The first option that is wrong, in the order vaultId, maxItems, rpoThresholdSeconds, as one of the texts of $optionProblem, or $null when every option is fine.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Option)

    $vault = $null
    if ($Option.ContainsKey('vaultId')) { $vault = $Option['vaultId'] }
    if ($vault -isnot [string] -or [string]::IsNullOrWhiteSpace($vault)) { return $optionProblem['vaultId'] }
    if ($Option.ContainsKey('maxItems') -and -not (Test-WholeNumberInRange -Value $Option['maxItems'] -Minimum 1 -Maximum $maxItemsMaximum)) { return $optionProblem['maxItems'] }
    if ($Option.ContainsKey('rpoThresholdSeconds') -and -not (Test-WholeNumberInRange -Value $Option['rpoThresholdSeconds'] -Minimum 1 -Maximum $rpoThresholdMaximum)) { return $optionProblem['rpoThresholdSeconds'] }
    $null
}

function Get-ContextDeadline {
    # The deadline of the context as a UTC instant, or $null when it has none (no member, or a member that is null). A member that is no date is an error of the call.
    [CmdletBinding()]
    [OutputType([System.Nullable[datetime]])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $member = $Context.PSObject.Properties['DeadlineUtc']
    if ($null -eq $member -or $null -eq $member.Value) { return $null }
    if ($member.Value -isnot [datetime]) { throw [System.ArgumentException]::new('The deadline of the context is not a date.', 'Context') }
    if ($member.Value.Kind -eq [System.DateTimeKind]::Local) { return $member.Value.ToUniversalTime() }
    [datetime]::SpecifyKind($member.Value, [System.DateTimeKind]::Utc)
}

function Get-ContextArtifactsDir {
    # The artifacts folder of the context, or $null when it has none (no member, or a text that is blank).
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $member = $Context.PSObject.Properties['ArtifactsDir']
    if ($null -eq $member -or $member.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($member.Value)) { return $null }
    $member.Value
}

function Get-ItemScope {
    # The scope of a coverage: every item is counted once, as inspected, skipped or timed out, and no read of an item fails by itself.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][int]$Total, [Parameter(Mandatory)][int]$Inspected, [Parameter(Mandatory)][int]$Skipped, [Parameter(Mandatory)][int]$TimedOut)

    @{ unit = $scopeUnit; total = $Total; inspected = $Inspected; skipped = $Skipped; timedOut = $TimedOut; failed = 0 }
}

function Get-ModuleResult {
    # The one result of the module, from the builder of the contract. The clock is read here, for the end of the run.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$StartedAt,
        [Parameter(Mandatory)][string]$State,
        [string]$Reason,
        [object]$Scope,
        [AllowEmptyCollection()][object[]]$Finding = @(),
        [AllowEmptyCollection()][object[]]$Measurement = @(),
        [string]$ArtifactPath
    )

    $arguments = @{ Stage = $stageName; ModuleId = $moduleId; StartedAt = $StartedAt; CompletedAt = (Get-AsrNow); CoverageState = $State; Finding = $Finding; Measurement = $Measurement }
    if (-not [string]::IsNullOrEmpty($Reason)) { $arguments['Reason'] = $Reason }
    if ($null -ne $Scope) { $arguments['Scope'] = $Scope }
    if (-not [string]::IsNullOrEmpty($ArtifactPath)) { $arguments['ArtifactPath'] = $ArtifactPath }
    New-StageModuleResult @arguments
}

function Get-NoteFinding {
    # A note that says what to do: severity info, category configuration, and no resource.
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string]$Remediation)

    [ordered]@{ id = $Id; severity = 'info'; category = 'configuration'; title = $Title; remediation = $Remediation }
}

function Get-HealthFindingId {
    # The id of the finding for a replication health, or $null for a healthy item. The words are compared as they are (ordinal): a word that only the culture equates with a
    # known one, an empty word and an absent one are not Normal.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][string]$Health)

    if ([string]::Equals($Health, 'Normal', [System.StringComparison]::Ordinal)) { return $null }
    if ([string]::Equals($Health, 'Warning', [System.StringComparison]::Ordinal)) { return 'replication-health-warning' }
    if ([string]::Equals($Health, 'Critical', [System.StringComparison]::Ordinal)) { return 'replication-health-critical' }
    'replication-health-unrecognized'
}

function Get-ItemFinding {
    # One finding about one item, from the fixed texts of $findingText. Site is the place of the item: its ordinal, its resourceRef and, when the facts were written, its evidenceRef.
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][pscustomobject]$Site, [object[]]$Argument = @())

    $text = $findingText[$Id]
    $value = [object[]]@(@($Site.Ordinal) + @($Argument))
    $finding = [ordered]@{ id = $Id; severity = $text.Severity; category = $text.Category; title = [string]::Format([cultureinfo]::InvariantCulture, $text.Title, $value) }
    $finding['resourceRef'] = $Site.Reference
    if ($null -ne $Site.EvidenceRef) { $finding['evidenceRef'] = $Site.EvidenceRef }
    $finding['remediation'] = $text.Remediation
    $finding
}

function ConvertTo-InstantText {
    # An instant as UTC text with seven fractional digits and a Z, or $null when there is none.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Instant)

    if ($null -eq $Instant) { return $null }
    $Instant.ToString('o', [cultureinfo]::InvariantCulture)
}

function Export-ItemEvidence {
    # Writes the facts of every listed item to items.json under the artifacts folder, and throws when the folder or the file cannot be written. An item is an ordinal and its
    # words and numbers; neither its name nor its id is written.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][string]$ArtifactsDir, [Parameter(Mandatory)][object[]]$Summary)

    $entry = [System.Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $Summary.Count; $index++) {
        $item = $Summary[$index]
        $entry.Add([ordered]@{
                ordinal           = $index + 1
                kind              = $item.Kind
                replicationHealth = $item.ReplicationHealth
                protectionState   = $item.ProtectionState
                testFailoverState = $item.TestFailoverState
                allowedOperations = [string[]]@($item.AllowedOperations)
                activeLocation    = $item.ActiveLocation
                rpoSeconds        = $item.RpoSeconds
                rpoCalculatedUtc  = ConvertTo-InstantText -Instant $item.RpoCalculatedUtc
                lastHeartbeatUtc  = ConvertTo-InstantText -Instant $item.LastHeartbeatUtc
            })
    }
    $document = [ordered]@{ schemaVersion = 1; listed = $Summary.Count; items = $entry.ToArray() }
    $file = Join-Path $ArtifactsDir $evidenceRelative
    [void](New-Item -ItemType Directory -Path (Split-Path -Parent $file) -Force -ErrorAction Stop)
    Set-Content -LiteralPath $file -Value (ConvertTo-Json -InputObject $document -Depth 6) -Encoding utf8NoBOM -ErrorAction Stop
}

if ($null -eq $Options) { $Options = @{} }

if ($Preflight) {
    $problem = Get-OptionProblem -Option $Options
    if ($null -eq $problem) {
        return [pscustomobject][ordered]@{ id = 'customer-config'; ok = $true; kind = 'customer-config'; message = 'The options name a vault and keep to their bounds.' }
    }
    return [pscustomobject][ordered]@{ id = 'customer-config'; ok = $false; kind = 'customer-config'; message = $problem.Title; remediation = $problem.Remediation }
}

$started = Get-AsrNow
Write-Verbose 'asr-replication-health: start.'

$problem = Get-OptionProblem -Option $Options
if ($null -ne $problem) {
    Write-Verbose 'asr-replication-health: an option is not valid, so no call was made.'
    return (Get-ModuleResult -StartedAt $started -State 'unavailable' -Reason 'customer-config' -Finding @((Get-NoteFinding -Id 'customer-config' -Title $problem.Title -Remediation $problem.Remediation)))
}
$vaultId = [string]$Options['vaultId']
$maxItems = $(if ($Options.ContainsKey('maxItems')) { [int][double]$Options['maxItems'] } else { $maxItemsDefault })
$threshold = $(if ($Options.ContainsKey('rpoThresholdSeconds')) { [double]$Options['rpoThresholdSeconds'] } else { $null })

$deadline = Get-ContextDeadline -Context $Context
if ($null -ne $deadline -and $started -ge $deadline) {
    Write-Verbose 'asr-replication-health: the deadline had passed before the list was read, so no call was made.'
    return (Get-ModuleResult -StartedAt $started -State 'partial' -Reason 'timeout' -Scope (Get-ItemScope -Total 0 -Inspected 0 -Skipped 0 -TimedOut 0))
}

$listed = $null
try { $listed = @(Get-AsrReplicatedItem -Context $Context -VaultId $vaultId) }
catch {
    $failure = $_
    $errorId = $failure.FullyQualifiedErrorId
    if ($failure.Exception -is [System.ArgumentException] -and [string]::Equals($failure.Exception.ParamName, 'VaultId', [System.StringComparison]::Ordinal)) {
        Write-Verbose 'asr-replication-health: the client refused the vault id, so no call was made.'
        $note = $optionProblem['vaultId']
        return (Get-ModuleResult -StartedAt $started -State 'unavailable' -Reason 'customer-config' -Finding @((Get-NoteFinding -Id 'customer-config' -Title $note.Title -Remediation $note.Remediation)))
    }
    if ([string]::Equals($errorId, 'Asr.Forbidden', [System.StringComparison]::Ordinal)) {
        Write-Verbose 'asr-replication-health: the read was refused for lack of permission.'
        $rbacNote = Get-NoteFinding -Id 'rbac' -Title 'The replicated items of the vault could not be read: the identity of the run lacks the permission.' -Remediation 'Give the identity of the run a role at the scope of the vault that allows reading the replicated items of Site Recovery, then run the module again.'
        return (Get-ModuleResult -StartedAt $started -State 'unavailable' -Reason 'rbac' -Finding @($rbacNote))
    }
    if ([string]::Equals($errorId, 'Asr.NoResponse', [System.StringComparison]::Ordinal) -and $null -ne $deadline -and (Get-AsrNow) -ge $deadline) {
        Write-Verbose 'asr-replication-health: the read got no answer and the deadline has passed.'
        return (Get-ModuleResult -StartedAt $started -State 'partial' -Reason 'timeout' -Scope (Get-ItemScope -Total 0 -Inspected 0 -Skipped 0 -TimedOut 0))
    }
    throw $failure
}

$summary = @($listed | ForEach-Object { ConvertTo-AsrItemSummary -Item $_ })
$total = $summary.Count
Write-Verbose "asr-replication-health: the vault lists $total items."
if ($total -eq 0) {
    return (Get-ModuleResult -StartedAt $started -State 'not-applicable' -Reason 'no-replicated-items')
}

$artifactPath = $null
$evidenceFailed = $false
$artifactsDir = Get-ContextArtifactsDir -Context $Context
if ($null -ne $artifactsDir -and $PSCmdlet.ShouldProcess('the facts of the replicated items', 'write them under the artifacts folder')) {
    try {
        Export-ItemEvidence -ArtifactsDir $artifactsDir -Summary $summary
        $artifactPath = $evidenceRelative
    }
    catch {
        $evidenceFailed = $true
        Write-Warning 'The facts of the replicated items could not be written under the artifacts folder of the run.'
    }
}

$findings = [System.Collections.Generic.List[object]]::new()
$inspected = 0
$classic = 0
$withoutRpo = 0
$beyondLimit = 0
$timedOut = 0
$deadlineReached = $false
for ($index = 0; $index -lt $total; $index++) {
    $item = $summary[$index]
    if ($index -ge $maxItems) { $beyondLimit++; continue }
    if (-not $deadlineReached -and $null -ne $deadline -and (Get-AsrNow) -ge $deadline) { $deadlineReached = $true }
    if ($deadlineReached) { $timedOut++; continue }
    $site = [pscustomobject]@{
        Ordinal     = $index + 1
        Reference   = $(if ($item.Id.Length -gt 0) { $item.Id } else { $vaultId })
        EvidenceRef = $(if ($null -ne $artifactPath) { $artifactPath + '#items/' + ($index + 1) } else { $null })
    }
    if ([string]::Equals($item.Kind, $classicKind, [System.StringComparison]::Ordinal)) {
        $classic++
        $findings.Add((Get-ItemFinding -Id 'classic-retired' -Site $site))
        continue
    }
    $healthId = Get-HealthFindingId -Health $item.ReplicationHealth
    if ($null -ne $healthId) { $findings.Add((Get-ItemFinding -Id $healthId -Site $site)) }
    if ($null -eq $item.RpoSeconds) { $withoutRpo++; continue }
    $inspected++
    if ($null -ne $threshold -and $item.RpoSeconds -gt $threshold) {
        $findings.Add((Get-ItemFinding -Id 'replication-rpo-above-threshold' -Site $site -Argument @($item.RpoSeconds, $threshold)))
    }
}

$skipped = $classic + $withoutRpo + $beyondLimit
$state = 'complete'
$reason = $null
if ($timedOut -gt 0) { $state = 'partial'; $reason = 'timeout' }
elseif ($beyondLimit -gt 0) { $state = 'partial'; $reason = 'item-limit' }
elseif ($classic -gt 0 -and $classic -eq $total) { $state = 'unavailable'; $reason = 'classic-retired' }
elseif ($classic -gt 0) { $state = 'partial'; $reason = 'classic-retired' }
elseif ($withoutRpo -gt 0) { $state = 'partial'; $reason = 'rpo-unavailable' }

if ($beyondLimit -gt 0) {
    $findings.Add((Get-NoteFinding -Id 'item-limit' -Title "Only the first $maxItems of $total replicated items were evaluated." -Remediation 'Raise options.maxItems to cover the rest (the descriptor gives its largest value), or split the replicated items over more than one vault.'))
}
if ($evidenceFailed) {
    $findings.Add((Get-NoteFinding -Id 'evidence-not-written' -Title 'The facts of the replicated items could not be written to the artifacts folder.' -Remediation 'Check that the artifacts folder of the run exists and can be written. The coverage and the findings do not depend on the file.'))
}

$measurement = @()
if ($state -ceq 'complete') { $measurement = @(Get-AsrRpoMeasurement -Item $summary) }

Write-Verbose "asr-replication-health: $total items, $inspected inspected, $skipped skipped, $timedOut timed out; the coverage is $state."
Get-ModuleResult -StartedAt $started -State $state -Reason $reason -Scope (Get-ItemScope -Total $total -Inspected $inspected -Skipped $skipped -TimedOut $timedOut) -Finding $findings.ToArray() -Measurement $measurement -ArtifactPath $artifactPath
