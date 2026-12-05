#Requires -Version 7.4

<#
.SYNOPSIS
    The stage module asr-hybrid-prereqs: whether the hybrid sources of one Recovery Services vault are fit for a drill, as one stage-module result. It reads
    and changes nothing: it installs, changes and registers nothing (Forge Connect installs the agents on premises; this module only reads what Site Recovery reports).

.DESCRIPTION
    The entrypoint of every stage module: -Context, -Options and -Preflight. The module reads four lists of the vault in options.vaultId through the client library (AsrReplication), with GET requests only and in this order: the recovery services providers (Get-AsrRecoveryServicesProvider), the fabrics (Get-AsrReplicationFabric, and only when no
    provider names its site type), the replication appliances (Get-AsrReplicationAppliance) and the replicated items (Get-AsrReplicatedItem and ConvertTo-AsrItemSummary,
    for the items of the classic kind). It answers one result that is built by New-StageModuleResult, so it is valid by construction. It emits no measurement (the registry has no
    appliance row) and writes no file.

    Options. vaultId is the resource id of the vault (a text; its shape is the client's to judge, before any call). heartbeatStaleMinutes is a whole number from 5 to 1440
    (default 30) and versionExpiryWarnDays one from 1 to 365 (default 30): both are Forge defaults and no Microsoft figure. maxItems is a whole number from 1 to 500 (default 100):
    the sources beyond it are not evaluated. A bad option, or none, is unavailable(customer-config) before any call. The descriptor holds the same bounds; a test keeps the two equal.

    Sources. The unit of the coverage is the source: a modernized appliance, a provider that is not classic, a classic configuration server and a classic item. The classic
    configuration server is a provider whose site type is VMware, or, when no provider names a site type, a fabric of the type VMware (unverified: no page says that VMware is the
    classic type; the word is the one that the client reads). A classic source is counted and never evaluated (only the modernized appliance is targeted for VMware and physical
    machines), and it is never counted as covered. A provider that names no site type is evaluated and counted as skipped, because the module cannot tell whether it is classic.
    A fabric of another type, and a replicated item that is not classic, are no source. Appliances are evaluated before providers, in the order of the lists, up to maxItems.
    When more than one of the following holds, the first one names the reason:
        no source at all, every list read      not-applicable, reason no-hybrid-source (a not-applicable result carries no finding)
        a list the deadline kept unread        partial, reason timeout (each unread list is one unreached source in timedOut, because the sources behind it cannot be counted)
        more sources than maxItems             partial, reason item-limit (scope.skipped counts the sources that were not evaluated)
        classic sources and nothing else       unavailable, reason classic-retired
        some classic source                    partial, reason classic-retired
        a provider with no site type           partial, reason provider-type-unconfirmed
        everything evaluated                   complete
    A read that is refused (401, 403) is unavailable(rbac). The deadline of the context is checked here, because the client reads every page before it yields: before the first
    list and before each later one; a read that got no answer is partial(timeout) when the deadline has passed by then, and an error of the call (the typed Asr.* errors of the client,
    which the orchestrator reports as engine-error) when it has not. Every other failed read is that error too. The words rbac, item-limit, no-hybrid-source and
    provider-type-unconfirmed are listed in the descriptor; the others are canonical.

    Findings. Every title is a fixed text with the ordinal of the source in its list, so no machine name and no word of the answer is quoted. A modernized appliance has two
    components, the replication agent and the process server: a health other than Normal, no heartbeat within heartbeatStaleMinutes (an unknown heartbeat counts as stale: it fails
    closed) and health errors are each a medium finding, and so is each of the five usage statuses of the process server that is not Healthy. A provider has a connection status
    other than Connected (high), a stale heartbeat (medium), health errors (medium), a version that expires within versionExpiryWarnDays (medium) or that has expired (high; the
    expiry is the earlier of the two members that hold it, and a provider with none is not expiring). The classic path is one high finding for the whole vault that points to the
    modernized appliance. The notes (severity info) say what to do for a bad option, a refused read, sources beyond the limit, providers with no site type, and what the result
    rests on: the shapes are the documented ones, fixture-verified, because no appliance, provider or fabric list of a live vault has been observed.

    The words that read as healthy are documented samples only and unverified: no page says which word of ProtectionHealth, of RcmComponentStatus or of connectionStatus is the
    healthy one. Each compare is one named choice. Normal, Healthy and Connected are compared ordinally, the documented spelling only: a service word that is not one of its
    documented spellings (another letter case, a space, an invisible character, an empty text, a missing member) is unknown, and an unknown word is never healthy. The site type word
    VMware is the one exception: it is compared ordinally without regard to letter case, because the client classifies the type word of a fabric that way and the module classifies like
    the client; a type word that is not VMware in any letter case is no classic server (a provider that names none is the unconfirmed one).

    -Preflight answers one row, customer-config, that says whether the options are good. It makes no call and writes nothing.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports, made only when the commands are not there yet: a test that mocks one of them (the clock above all) keeps its mock, which a second import into this scope would shadow.
$libRoot = Join-Path $PSScriptRoot '..' '..' 'lib'
if ($null -eq (Get-Command -Name New-StageModuleResult -ErrorAction Ignore)) { Import-Module (Join-Path $libRoot 'StageModule.Common.psm1') }
if ($null -eq (Get-Command -Name Get-AsrReplicatedItem -ErrorAction Ignore)) { Import-Module (Join-Path $libRoot 'AsrReplication.psm1') }

$stageName = 'protect'
$moduleId = 'asr-hybrid-prereqs'
$scopeUnit = 'source'
$classicItemKind = 'vmware-classic'
$staleMinutesDefault = 30
$staleMinutesMinimum = 5
$staleMinutesMaximum = 1440
$warnDaysDefault = 30
$warnDaysMaximum = 365
$maxItemsDefault = 100
$maxItemsMaximum = 500

# unverified: the words that read as healthy. No page says which word of ProtectionHealth (None, Normal, Warning, Critical), of RcmComponentStatus (Healthy, Warning, Critical, Unknown)
# or of connectionStatus (a plain string) is the healthy one: the words below are those of the documentation samples and of the names of the enumerations. All three are compared
# ordinally, the documented spelling only: a word in another letter case, with a space or an invisible character, an empty one or a missing member is unknown and never healthy. No page
# says that the type word VMware is the classic site type either (the dated quotes, what no page says, item 6); it is the word that the client reads as classic, and it is compared without
# regard to letter case as the client compares it, because the module classifies like the client.
$healthyProtectionHealth = 'Normal'
$healthyComponentStatus = 'Healthy'
$connectedStatus = 'Connected'
$classicSiteType = 'VMware'

# The five usage statuses of a process server, in the order of their findings, with the part of the title that names each.
$usageStatus = @(
    @{ Member = 'DiskUsageStatus'; Label = 'disk usage' }
    @{ Member = 'MemoryUsageStatus'; Label = 'memory usage' }
    @{ Member = 'ProcessorUsageStatus'; Label = 'processor usage' }
    @{ Member = 'SystemLoadStatus'; Label = 'system load' }
    @{ Member = 'ThroughputStatus'; Label = 'throughput' }
)

# What an option that is wrong says, one text for the result and for -Preflight. The values of the options are never quoted.
$optionProblem = @{
    vaultId               = [pscustomobject]@{ Option = 'vaultId'; Title = 'The option vaultId is not the resource id of a Recovery Services vault.'; Remediation = 'Set options.vaultId in the stage profile to the resource id of the Recovery Services vault whose hybrid sources are read.' }
    heartbeatStaleMinutes = [pscustomobject]@{ Option = 'heartbeatStaleMinutes'; Title = "The option heartbeatStaleMinutes is not a whole number from $staleMinutesMinimum to $staleMinutesMaximum."; Remediation = "Set options.heartbeatStaleMinutes to a whole number of minutes from $staleMinutesMinimum to $staleMinutesMaximum, or leave it out for the default of $staleMinutesDefault." }
    versionExpiryWarnDays = [pscustomobject]@{ Option = 'versionExpiryWarnDays'; Title = "The option versionExpiryWarnDays is not a whole number from 1 to $warnDaysMaximum."; Remediation = "Set options.versionExpiryWarnDays to a whole number of days from 1 to $warnDaysMaximum, or leave it out for the default of $warnDaysDefault." }
    maxItems              = [pscustomobject]@{ Option = 'maxItems'; Title = "The option maxItems is not a whole number from 1 to $maxItemsMaximum."; Remediation = "Set options.maxItems to a whole number from 1 to $maxItemsMaximum, or leave it out for the default of $maxItemsDefault." }
}

# The findings about one source. {0} is the ordinal of the source in its list; the other places are filled with words of this table or with numbers, never with a word of the answer.
$findingText = @{
    'classic-retired'           = @{ Severity = 'high'; Category = 'posture'; Title = 'This vault holds classic VMware or physical replication (replicated items: {0}, configuration servers: {1}): it was retired in March 2026 and is not covered.'; Remediation = 'Move the machines to the modernized replication appliance: deploy it, protect the machines again there, then remove the classic items and the configuration server. Only the modernized appliance is targeted for VMware and physical machines.' }
    'appliance-health'          = @{ Severity = 'medium'; Category = 'recovery'; Title = 'Appliance {0}: the health of the {1} does not read as Normal.'; Remediation = 'Open the appliance in the vault, read the health errors of the component and fix their cause before the next drill. The module counts a health that it does not know as a risk and never as healthy.' }
    'appliance-heartbeat'       = @{ Severity = 'medium'; Category = 'recovery'; Title = 'Appliance {0}: the {1} sent no heartbeat in the last {2} minutes, or reports none.'; Remediation = 'Check that the appliance machine is running and can reach Azure and that the component is registered. Raise options.heartbeatStaleMinutes only when a longer gap is normal for it.' }
    'appliance-errors'          = @{ Severity = 'medium'; Category = 'recovery'; Title = 'Appliance {0}: the {1} reports health errors.'; Remediation = 'Open the appliance in the vault, read the health errors that it lists and fix their cause before the next drill.' }
    'appliance-usage'           = @{ Severity = 'medium'; Category = 'performance'; Title = 'Appliance {0}: the {1} of the process server does not read as Healthy.'; Remediation = 'Give the process server more of the resource that is short, or move machines to another appliance, before the next drill.' }
    'provider-connection'       = @{ Severity = 'high'; Category = 'recovery'; Title = 'Recovery services provider {0}: the connection status does not read as Connected.'; Remediation = 'Check that the host of the provider is running, that the provider service runs there and that it can reach Azure, then register it again if it stays disconnected.' }
    'provider-heartbeat'        = @{ Severity = 'medium'; Category = 'recovery'; Title = 'Recovery services provider {0}: no heartbeat in the last {1} minutes, or none is reported.'; Remediation = 'Check that the host of the provider is running and can reach Azure. Raise options.heartbeatStaleMinutes only when a longer gap is normal for it.' }
    'provider-errors'           = @{ Severity = 'medium'; Category = 'recovery'; Title = 'Recovery services provider {0}: it reports health errors.'; Remediation = 'Open the provider in the vault, read the health errors that it lists and fix their cause before the next drill.' }
    'provider-version-expiring' = @{ Severity = 'medium'; Category = 'posture'; Title = 'Recovery services provider {0}: its version expires within {1} days.'; Remediation = 'Update the provider on its host before the version expires: an expired provider can no longer replicate.' }
    'provider-version-expired'  = @{ Severity = 'high'; Category = 'posture'; Title = 'Recovery services provider {0}: its version has expired.'; Remediation = 'Update the provider on its host now.' }
}

function Test-WholeNumberInRange {
    # True when the value is a number of a numeric type (never a text and never a boolean) that is whole and lies from Minimum to Maximum. NaN and the infinities fall out of the comparisons.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][double]$Minimum, [Parameter(Mandatory)][double]$Maximum)

    $isNumber = $Value -is [byte] -or $Value -is [int16] -or $Value -is [int32] -or $Value -is [int64] -or $Value -is [uint16] -or $Value -is [uint32] -or $Value -is [uint64] -or $Value -is [single] -or $Value -is [double] -or $Value -is [decimal]
    if (-not $isNumber) { return $false }
    $number = [double]$Value
    $number -eq [math]::Floor($number) -and $number -ge $Minimum -and $number -le $Maximum
}

function Get-OptionProblem {
    # The first option that is wrong, in the order vaultId, heartbeatStaleMinutes, versionExpiryWarnDays, maxItems, as one of the texts of $optionProblem, or $null when every option is fine.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Option)

    $vault = $null
    if ($Option.ContainsKey('vaultId')) { $vault = $Option['vaultId'] }
    if ($vault -isnot [string] -or [string]::IsNullOrWhiteSpace($vault)) { return $optionProblem['vaultId'] }
    if ($Option.ContainsKey('heartbeatStaleMinutes') -and -not (Test-WholeNumberInRange -Value $Option['heartbeatStaleMinutes'] -Minimum $staleMinutesMinimum -Maximum $staleMinutesMaximum)) { return $optionProblem['heartbeatStaleMinutes'] }
    if ($Option.ContainsKey('versionExpiryWarnDays') -and -not (Test-WholeNumberInRange -Value $Option['versionExpiryWarnDays'] -Minimum 1 -Maximum $warnDaysMaximum)) { return $optionProblem['versionExpiryWarnDays'] }
    if ($Option.ContainsKey('maxItems') -and -not (Test-WholeNumberInRange -Value $Option['maxItems'] -Minimum 1 -Maximum $maxItemsMaximum)) { return $optionProblem['maxItems'] }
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

function Get-SourceScope {
    # The scope of a coverage: every source is counted once, as inspected, skipped or timed out (an unread list is one unreached source), and no read of a source fails by itself.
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
        [AllowEmptyCollection()][object[]]$Finding = @()
    )

    $arguments = @{ Stage = $stageName; ModuleId = $moduleId; StartedAt = $StartedAt; CompletedAt = (Get-AsrNow); CoverageState = $State; Finding = $Finding; Measurement = @() }
    if (-not [string]::IsNullOrEmpty($Reason)) { $arguments['Reason'] = $Reason }
    if ($null -ne $Scope) { $arguments['Scope'] = $Scope }
    New-StageModuleResult @arguments
}

function Get-NoteFinding {
    # A note that says what to do: severity info, category configuration, and no resource.
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Title, [Parameter(Mandatory)][string]$Remediation)

    [ordered]@{ id = $Id; severity = 'info'; category = 'configuration'; title = $Title; remediation = $Remediation }
}

function Get-SourceFinding {
    # One finding about one source, from the fixed texts of $findingText. Reference is what the finding points at; Argument fills the places of the title after the ordinal.
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Reference, [object[]]$Argument = @())

    $text = $findingText[$Id]
    $value = [object[]]@($Argument)
    $finding = [ordered]@{ id = $Id; severity = $text.Severity; category = $text.Category; title = [string]::Format([cultureinfo]::InvariantCulture, $text.Title, $value) }
    $finding['resourceRef'] = $Reference
    $finding['remediation'] = $text.Remediation
    $finding
}

function Test-HealthyProtectionHealth {
    # True for the word that reads as the healthy ProtectionHealth, compared ordinally: the documented spelling only (unverified: the word is a sample's). Another letter case, a space, an
    # invisible character, an empty text and a missing member are not healthy.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][string]$Word)

    [string]::Equals($Word, $healthyProtectionHealth, [System.StringComparison]::Ordinal)
}

function Test-HealthyComponentStatus {
    # True for the word that reads as the healthy RcmComponentStatus, compared exactly (unverified: the word is the name of the enumeration's first value).
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][string]$Word)

    [string]::Equals($Word, $healthyComponentStatus, [System.StringComparison]::Ordinal)
}

function Test-ConnectedStatus {
    # True for the word that reads as a connected provider, compared ordinally: the documented spelling only (unverified: the word is a sample's). Another letter case, a space, an invisible
    # character, an empty text and a missing member are not connected.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][string]$Word)

    [string]::Equals($Word, $connectedStatus, [System.StringComparison]::Ordinal)
}

function Test-ClassicSiteType {
    # True for the site type word that stands for the classic configuration server, compared ordinally without regard to letter case, as the client compares the type word of a fabric: the
    # module classifies like the client (one rule for a classification). A type word that is not this word in any letter case is no classic server and never classic by guess.
    # (unverified: no page says that this word is the classic type).
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][string]$Word)

    [string]::Equals($Word, $classicSiteType, [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-HeartbeatStale {
    # True when the heartbeat is older than the minutes, and when there is none: an instant that is not known fails closed. A heartbeat that lies in the future is not stale.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Heartbeat, [Parameter(Mandatory)][datetime]$Now, [Parameter(Mandatory)][int]$Minutes)

    if ($null -eq $Heartbeat) { return $true }
    ($Now - $Heartbeat) -gt [timespan]::FromMinutes($Minutes)
}

function Get-VersionExpiryState {
    # expired when the earlier of the two expiry instants is not after Now, expiring when it lies within WarnDays from Now, and none otherwise, and when neither instant is known (a version with no expiry is not expiring).
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$First, [AllowNull()][object]$Second, [Parameter(Mandatory)][datetime]$Now, [Parameter(Mandatory)][int]$WarnDays)

    $expiry = $null
    foreach ($candidate in @($First, $Second)) {
        if ($null -ne $candidate -and ($null -eq $expiry -or $candidate -lt $expiry)) { $expiry = $candidate }
    }
    if ($null -eq $expiry) { return 'none' }
    if ($expiry -le $Now) { return 'expired' }
    if ($expiry -le $Now.AddDays($WarnDays)) { return 'expiring' }
    'none'
}

function Add-ApplianceFinding {
    # The findings of one appliance, in the order: the replication agent (health, heartbeat, health errors), then the process server (the same three, then the five usage statuses).
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Finding,
        [Parameter(Mandatory)][pscustomobject]$Appliance,
        [Parameter(Mandatory)][int]$Ordinal,
        [Parameter(Mandatory)][string]$Reference,
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][int]$Minutes
    )

    $component = @(
        @{ Name = 'replication agent'; Detail = $Appliance.Dra; Usage = $false }
        @{ Name = 'process server'; Detail = $Appliance.ProcessServer; Usage = $true }
    )
    foreach ($part in $component) {
        $detail = $part.Detail
        if (-not (Test-HealthyProtectionHealth -Word $detail.Health)) { $Finding.Add((Get-SourceFinding -Id 'appliance-health' -Reference $Reference -Argument @($Ordinal, $part.Name))) }
        if (Test-HeartbeatStale -Heartbeat $detail.LastHeartbeatUtc -Now $Now -Minutes $Minutes) { $Finding.Add((Get-SourceFinding -Id 'appliance-heartbeat' -Reference $Reference -Argument @($Ordinal, $part.Name, $Minutes))) }
        if (@($detail.Errors).Count -gt 0) { $Finding.Add((Get-SourceFinding -Id 'appliance-errors' -Reference $Reference -Argument @($Ordinal, $part.Name))) }
        if (-not $part.Usage) { continue }
        foreach ($status in $usageStatus) {
            if (-not (Test-HealthyComponentStatus -Word $detail.($status.Member))) { $Finding.Add((Get-SourceFinding -Id 'appliance-usage' -Reference $Reference -Argument @($Ordinal, $status.Label))) }
        }
    }
}

function Add-ProviderFinding {
    # The findings of one provider, in the order: the connection, the heartbeat, the health errors, then the expiry of the version.
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Finding,
        [Parameter(Mandatory)][pscustomobject]$Provider,
        [Parameter(Mandatory)][int]$Ordinal,
        [Parameter(Mandatory)][string]$Reference,
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][int]$Minutes,
        [Parameter(Mandatory)][int]$WarnDays
    )

    if (-not (Test-ConnectedStatus -Word $Provider.ConnectionStatus)) { $Finding.Add((Get-SourceFinding -Id 'provider-connection' -Reference $Reference -Argument @($Ordinal))) }
    if (Test-HeartbeatStale -Heartbeat $Provider.LastHeartbeatUtc -Now $Now -Minutes $Minutes) { $Finding.Add((Get-SourceFinding -Id 'provider-heartbeat' -Reference $Reference -Argument @($Ordinal, $Minutes))) }
    if (@($Provider.HealthErrors).Count -gt 0) { $Finding.Add((Get-SourceFinding -Id 'provider-errors' -Reference $Reference -Argument @($Ordinal))) }
    $expiry = Get-VersionExpiryState -First $Provider.ProviderVersionExpiryUtc -Second $Provider.VersionDetails.ExpiryUtc -Now $Now -WarnDays $WarnDays
    if ([string]::Equals($expiry, 'expired', [System.StringComparison]::Ordinal)) { $Finding.Add((Get-SourceFinding -Id 'provider-version-expired' -Reference $Reference -Argument @($Ordinal))) }
    elseif ([string]::Equals($expiry, 'expiring', [System.StringComparison]::Ordinal)) { $Finding.Add((Get-SourceFinding -Id 'provider-version-expiring' -Reference $Reference -Argument @($Ordinal, $WarnDays))) }
}

function Read-HybridList {
    # One list read, as {Outcome, Value}. Outcome is read (Value holds the entries), vault (the client refused the vault id as an argument, before any call), forbidden (401 or 403) or
    # timeout (no answer, and the deadline has passed by then); any other failure is thrown as it is.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][scriptblock]$Reader, [AllowNull()][object]$Deadline)

    try { return [pscustomobject]@{ Outcome = 'read'; Value = @(& $Reader) } }
    catch {
        $failure = $_
        $errorId = $failure.FullyQualifiedErrorId
        if ($failure.Exception -is [System.ArgumentException] -and [string]::Equals($failure.Exception.ParamName, 'VaultId', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Outcome = 'vault'; Value = @() } }
        if ([string]::Equals($errorId, 'Asr.Forbidden', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Outcome = 'forbidden'; Value = @() } }
        if ([string]::Equals($errorId, 'Asr.NoResponse', [System.StringComparison]::Ordinal) -and $null -ne $Deadline -and (Get-AsrNow) -ge $Deadline) { return [pscustomobject]@{ Outcome = 'timeout'; Value = @() } }
        throw $failure
    }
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
Write-Verbose 'asr-hybrid-prereqs: start.'

$problem = Get-OptionProblem -Option $Options
if ($null -ne $problem) {
    Write-Verbose 'asr-hybrid-prereqs: an option is not valid, so no call was made.'
    return (Get-ModuleResult -StartedAt $started -State 'unavailable' -Reason 'customer-config' -Finding @((Get-NoteFinding -Id 'customer-config' -Title $problem.Title -Remediation $problem.Remediation)))
}
$vaultId = [string]$Options['vaultId']
$staleMinutes = $(if ($Options.ContainsKey('heartbeatStaleMinutes')) { [int][double]$Options['heartbeatStaleMinutes'] } else { $staleMinutesDefault })
$warnDays = $(if ($Options.ContainsKey('versionExpiryWarnDays')) { [int][double]$Options['versionExpiryWarnDays'] } else { $warnDaysDefault })
$maxItems = $(if ($Options.ContainsKey('maxItems')) { [int][double]$Options['maxItems'] } else { $maxItemsDefault })

$deadline = Get-ContextDeadline -Context $Context
if ($null -ne $deadline -and $started -ge $deadline) {
    Write-Verbose 'asr-hybrid-prereqs: the deadline had passed before the first list was read, so no call was made.'
    return (Get-ModuleResult -StartedAt $started -State 'partial' -Reason 'timeout' -Scope (Get-SourceScope -Total 0 -Inspected 0 -Skipped 0 -TimedOut 0))
}

# The four lists, in the order in which they are read. The fabrics are read only when no provider that was read names its site type (a list that was not read names none).
$reader = @(
    [pscustomobject]@{ Name = 'providers'; Read = { Get-AsrRecoveryServicesProvider -Context $Context -VaultId $vaultId } }
    [pscustomobject]@{ Name = 'fabrics'; Read = { Get-AsrReplicationFabric -Context $Context -VaultId $vaultId } }
    [pscustomobject]@{ Name = 'appliances'; Read = { Get-AsrReplicationAppliance -Context $Context -VaultId $vaultId } }
    [pscustomobject]@{ Name = 'items'; Read = { Get-AsrReplicatedItem -Context $Context -VaultId $vaultId | ForEach-Object { ConvertTo-AsrItemSummary -Item $_ } } }
)
$listed = @{ providers = @(); fabrics = @(); appliances = @(); items = @() }
$unread = 0
$stopped = $false
foreach ($entry in $reader) {
    if ([string]::Equals($entry.Name, 'fabrics', [System.StringComparison]::Ordinal) -and @($listed['providers'] | Where-Object { $_.FabricType.Length -gt 0 }).Count -gt 0) { continue }
    if ($stopped) { $unread++; continue }
    if ($null -ne $deadline -and (Get-AsrNow) -ge $deadline) { $stopped = $true; $unread++; continue }
    $outcome = Read-HybridList -Reader $entry.Read -Deadline $deadline
    if ([string]::Equals($outcome.Outcome, 'read', [System.StringComparison]::Ordinal)) { $listed[$entry.Name] = $outcome.Value; continue }
    if ([string]::Equals($outcome.Outcome, 'vault', [System.StringComparison]::Ordinal)) {
        Write-Verbose 'asr-hybrid-prereqs: the client refused the vault id, so no call was made.'
        $note = $optionProblem['vaultId']
        return (Get-ModuleResult -StartedAt $started -State 'unavailable' -Reason 'customer-config' -Finding @((Get-NoteFinding -Id 'customer-config' -Title $note.Title -Remediation $note.Remediation)))
    }
    if ([string]::Equals($outcome.Outcome, 'forbidden', [System.StringComparison]::Ordinal)) {
        Write-Verbose 'asr-hybrid-prereqs: a read was refused for lack of permission.'
        $rbacNote = Get-NoteFinding -Id 'rbac' -Title 'The appliances, providers, fabrics or replicated items of the vault could not be read: the identity of the run lacks the permission.' -Remediation 'Give the identity of the run a role at the scope of the vault that allows reading them, Site Recovery Reader or a custom role that holds the reads that it lacks, then run the module again.'
        return (Get-ModuleResult -StartedAt $started -State 'unavailable' -Reason 'rbac' -Finding @($rbacNote))
    }
    Write-Verbose 'asr-hybrid-prereqs: a read got no answer and the deadline has passed.'
    $stopped = $true
    $unread++
}

$providers = @($listed['providers'])
$fabrics = @($listed['fabrics'])
$appliances = @($listed['appliances'])
$items = @($listed['items'])

# The classic path is counted and never evaluated. The classic configuration server comes from the providers, or from the fabrics when no provider named a site type (then none were read).
$classicServers = @($providers | Where-Object { Test-ClassicSiteType -Word $_.FabricType }).Count + @($fabrics | Where-Object { Test-ClassicSiteType -Word $_.InstanceType }).Count
$classicItems = @($items | Where-Object { [string]::Equals($_.Kind, $classicItemKind, [System.StringComparison]::Ordinal) }).Count
$classicTotal = $classicServers + $classicItems

# The sources that are evaluated: the appliances, then the providers that are not classic, each with its ordinal in its own list.
$evaluable = [System.Collections.Generic.List[object]]::new()
for ($index = 0; $index -lt $appliances.Count; $index++) { $evaluable.Add([pscustomobject]@{ Part = 'appliance'; Source = $appliances[$index]; Ordinal = $index + 1 }) }
for ($index = 0; $index -lt $providers.Count; $index++) {
    if (Test-ClassicSiteType -Word $providers[$index].FabricType) { continue }
    $evaluable.Add([pscustomobject]@{ Part = 'provider'; Source = $providers[$index]; Ordinal = $index + 1 })
}

$total = $evaluable.Count + $classicTotal + $unread
$timedOut = $unread
Write-Verbose "asr-hybrid-prereqs: the lists name $total sources, $unread of them behind a list that was not read."
if ($total -eq 0) {
    return (Get-ModuleResult -StartedAt $started -State 'not-applicable' -Reason 'no-hybrid-source')
}

$now = Get-AsrNow
$findings = [System.Collections.Generic.List[object]]::new()
$inspected = 0
$skipped = $classicTotal
$unconfirmed = 0
$beyondLimit = 0
$position = 0
foreach ($candidate in $evaluable) {
    $position++
    if ($position -gt $maxItems) { $beyondLimit++; $skipped++; continue }
    $source = $candidate.Source
    $reference = $(if ($source.Id.Length -gt 0) { $source.Id } else { $vaultId })
    if ([string]::Equals($candidate.Part, 'appliance', [System.StringComparison]::Ordinal)) {
        Add-ApplianceFinding -Finding $findings -Appliance $source -Ordinal $candidate.Ordinal -Reference $reference -Now $now -Minutes $staleMinutes
        $inspected++
        continue
    }
    Add-ProviderFinding -Finding $findings -Provider $source -Ordinal $candidate.Ordinal -Reference $reference -Now $now -Minutes $staleMinutes -WarnDays $warnDays
    if ($source.FabricType.Length -eq 0) { $unconfirmed++; $skipped++ } else { $inspected++ }
}

$state = 'complete'
$reason = $null
if ($unread -gt 0) { $state = 'partial'; $reason = 'timeout' }
elseif ($beyondLimit -gt 0) { $state = 'partial'; $reason = 'item-limit' }
elseif ($evaluable.Count -eq 0) { $state = 'unavailable'; $reason = 'classic-retired' }
elseif ($classicTotal -gt 0) { $state = 'partial'; $reason = 'classic-retired' }
elseif ($unconfirmed -gt 0) { $state = 'partial'; $reason = 'provider-type-unconfirmed' }

if ($classicTotal -gt 0) { $findings.Add((Get-SourceFinding -Id 'classic-retired' -Reference $vaultId -Argument @($classicItems, $classicServers))) }
if ($beyondLimit -gt 0) {
    $findings.Add((Get-NoteFinding -Id 'item-limit' -Title "Only the first $maxItems of $($evaluable.Count) sources were evaluated." -Remediation 'Raise options.maxItems to cover the rest (the descriptor gives its largest value), or split the sources over more than one vault.'))
}
if ($unconfirmed -gt 0) {
    $findings.Add((Get-NoteFinding -Id 'provider-type-unconfirmed' -Title "$unconfirmed recovery services providers report no site type, so the module cannot tell whether they belong to the classic path." -Remediation 'Open the providers in the vault and check their site type. The module reads their health in the meantime and does not count them as covered.'))
}
if ($evaluable.Count + $classicTotal -gt 0) {
    $findings.Add((Get-NoteFinding -Id 'documented-shapes' -Title 'The shapes that this module reads are the documented ones, fixture-verified: no appliance, provider or fabric list of a live vault has been observed. The words that read as healthy (Normal, Healthy, Connected) are those of the documentation samples, and the type words InMageRcm (modernized) and InMageAzureV2 (classic) are assumed, not confirmed.' -Remediation 'Treat the result as advisory until a run against a vault with a hybrid source confirms the shapes and the words (the replication-restore group live validation).'))
}

Write-Verbose "asr-hybrid-prereqs: $total sources, $inspected inspected, $skipped skipped, $timedOut timed out; the coverage is $state."
Get-ModuleResult -StartedAt $started -State $state -Reason $reason -Scope (Get-SourceScope -Total $total -Inspected $inspected -Skipped $skipped -TimedOut $timedOut) -Finding $findings.ToArray()
