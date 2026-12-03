#Requires -Version 7.4

<#
.SYNOPSIS
    The defender-ti scan module: matches the file hashes that a backup partner reported against
    the active indicators of Microsoft Defender Threat Intelligence in a Log Analytics workspace.

.DESCRIPTION
    Follows the scan-module-context entrypoint. -Preflight returns one row and has no side effects, no Azure call. A normal run returns one scan result with the engine id defender-ti. The module only reads: the workspace (one GET) and Log Analytics queries (POST), both through
    Invoke-ScanLogQuery and so through the one Azure door, Invoke-ScanAzRest. It creates, changes and removes nothing, writes no file
    (not even under ArtifactsDir) and prints nothing.

    The hash source. The scan specification does not say where the hashes of a drill come from; this module reads them from the results table that a
    backup partner writes to the workspace, the one that the Sentinel analytics rule for indicator matching joins: the distinct values of IocHashes of the last options.lookbackHours, SHA-256 values. The table is
    options.partnerHashTable (default LitwareThreatDetection_CL). The read is not narrowed to the CELL of the drill (the scan
    context holds no CELL id) and the drill window is not used.

    What the module reports, in the order in which it decides:
        unavailable(customer-config)        the context names no workspace, or an option cannot be used; nothing was asked of Azure
        unavailable(timeout)                the deadline passed before the partner read or before the first match query ended
        unavailable(rbac)                   a read was refused (HTTP 401 or 403)
        unavailable(engine-error)           a read failed for another reason, or the service marked an answer as partial
        not-applicable(no-hash-source)      the partner results table does not exist, or holds no hash in the lookback
        unavailable(defender-ti-connector)  partner hashes exist and ThreatIntelIndicators does not
        partial(timeout | query-failed)     some batches were matched, then the deadline passed or a batch failed: the rest is counted
        partial(invalid-hash)               every batch was matched, and some partner values are no SHA-256 hash (counted as skipped)
        complete                            every hash was matched against the indicators

    Never better than what was read. The hashes are matched in batches of 100, in ordinal order. A batch that is not answered
    in full (a failure, a partial answer from the service, the deadline) is never read as clean: it and every batch after it are counted
    as failed or timed out, and the coverage drops to partial. The scope unit is hashes: total is inspected plus skipped plus timedOut plus
    failed. A value of the partner table that is not a SHA-256 hash is never sent anywhere: it is counted as skipped.

    Findings. A match is one finding of category threat-intel with the indicator id as its evidence (ThreatIntelIndicators:<id>), and
    nothing else of the answer: no file hash, no feed text. Severity from the confidence: options.highConfidence (default 80) or more is
    high, options.mediumConfidence (default 50) or more is medium, less is low, and an indicator with no confidence is medium. Findings are
    listed high first, then by confidence, then by evidence, and numbered defender-ti-001 on in that order; one finding for each indicator.
    options.maxFindings (default 100) caps the list: the rest is counted in one info finding, defender-ti-cap, and the coverage is not lowered.

    -WhatIf. The module has nothing to withhold under -WhatIf, because it only reads: the common parameter is accepted and the run
    is a normal one (a test pins that). A -WhatIf given to this script does not reach the wrapper, because a module does not inherit
    it. A WhatIfPreference of the global scope does reach it: the wrapper then makes no temporary file for the body of a query, as its
    own help says, and this module has no way to shield itself from that (unverified: no test sets a global preference, which would
    also stop the test framework).

    Limits (unverified: both threat-intelligence tables were missing in the workspace of the first reads, so no live answer was measured). The column and
    key names are the ones that Microsoft Learn documents. A Log Analytics call took 8 to 23 seconds in the first live reads, so the default
    deadline of 15 minutes covers about 40 to 110 batches (4,000 to 11,000 hashes) and a longer list ends partial(timeout). The default
    scan profile carries no workspace in its context, so a drill that does not set one reports this module as unavailable(customer-config).

.PARAMETER Context
    The ScanContext. WorkspaceResourceId and DeadlineUtc are read; nothing is changed.

.PARAMETER Options
    lookbackHours (1 to 720, default 24), highConfidence (0 to 100, default 80), mediumConfidence (0 to 100, at most highConfidence,
    default 50), maxFindings (1 to 1000, default 100), partnerHashTable (a table name, default LitwareThreatDetection_CL). remediation
    (none) and timeoutMinutes belong to the descriptor and the orchestrator; this script does not read them.

.PARAMETER Preflight
    Returns the prerequisite rows (id, ok, kind, message, remediation when not met) and does nothing else.

.EXAMPLE
    & ./defender-ti.ps1 -Context $context -Options @{ lookbackHours = 6 }
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports without a forced reload: a test that mocks az in the scope of ScanEngine.Common keeps its mock.
$libDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1')
Import-Module (Join-Path $libDir 'ScanQuery.psm1')
Import-Module (Join-Path $libDir 'ScanThreatIntel.psm1')

$script:EngineId = 'defender-ti'
$script:BatchSize = 100
$script:IndicatorTable = 'ThreatIntelIndicators'
$script:IndicatorTimespan = 'P14D'
$script:HashShape = '\A[0-9A-Fa-f]{64}\z'
$script:TableShape = '\A[A-Za-z][A-Za-z0-9_]{0,99}\z'
# These defaults are the ones of src/manifests/catalog/scan-engines/defender-ti.json; a test pins that the two agree.
$script:OptionDefault = @{ lookbackHours = 24; highConfidence = 80; mediumConfidence = 50; maxFindings = 100; partnerHashTable = 'LitwareThreatDetection_CL' }
$script:NumberOption = @(
    @{ Name = 'lookbackHours'; Minimum = 1; Maximum = 720; Whole = $true }
    @{ Name = 'highConfidence'; Minimum = 0; Maximum = 100; Whole = $false }
    @{ Name = 'mediumConfidence'; Minimum = 0; Maximum = 100; Whole = $false }
    @{ Name = 'maxFindings'; Minimum = 1; Maximum = 1000; Whole = $true }
)
$script:SeverityRank = @{ high = 0; medium = 1; low = 2 }
$script:UnreadableSuffix = ':unreadable-id'
# A finding with no confidence sorts after every finding that has one.
$script:NoConfidence = -0.000001

function Get-DefenderTiOption {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Option)

    $resolved = @{}
    $problem = $null
    foreach ($rule in $script:NumberOption) {
        $value = $script:OptionDefault[$rule.Name]
        if ($Option.ContainsKey($rule.Name)) {
            $number = ConvertTo-ScanDouble -Value $Option[$rule.Name]
            $usable = $null -ne $number -and $number -ge $rule.Minimum -and $number -le $rule.Maximum -and (-not $rule.Whole -or $number -eq [System.Math]::Floor($number))
            if ($usable) { $value = $number }
            elseif ($null -eq $problem) { $problem = $rule.Name }
        }
        $resolved[$rule.Name] = $value
    }
    $table = $script:OptionDefault['partnerHashTable']
    if ($Option.ContainsKey('partnerHashTable')) {
        $candidate = $Option['partnerHashTable']
        if ($candidate -is [string] -and [regex]::IsMatch($candidate, $script:TableShape, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $table = $candidate }
        elseif ($null -eq $problem) { $problem = 'partnerHashTable' }
    }
    if ($null -eq $problem -and $resolved['mediumConfidence'] -gt $resolved['highConfidence']) { $problem = 'mediumConfidence' }

    [pscustomobject]@{
        Problem          = $problem
        LookbackHours    = [int]$resolved['lookbackHours']
        HighConfidence   = [double]$resolved['highConfidence']
        MediumConfidence = [double]$resolved['mediumConfidence']
        MaxFindings      = [int]$resolved['maxFindings']
        PartnerHashTable = $table
    }
}

function Test-WorkspaceNamed {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Scan)

    $property = $Scan.PSObject.Properties['WorkspaceResourceId']
    $null -ne $property -and $property.Value -is [string] -and -not [string]::IsNullOrWhiteSpace($property.Value)
}

function Get-PreflightRow {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][bool]$WorkspaceNamed,
        [AllowNull()][AllowEmptyString()][string]$OptionProblem
    )

    if ($WorkspaceNamed -and [string]::IsNullOrEmpty($OptionProblem)) {
        return [pscustomobject]@{ id = 'customer-config'; ok = $true; kind = 'customer-config'; message = 'A Log Analytics workspace is named and the options can be used.' }
    }
    if (-not $WorkspaceNamed) {
        return [pscustomobject]@{
            id          = 'customer-config'
            ok          = $false
            kind        = 'customer-config'
            message     = 'The scan context names no Log Analytics workspace, so there is no place to read the partner hashes and the indicators from.'
            remediation = 'Set WorkspaceResourceId on the scan context to the resource id of the Log Analytics workspace that holds the partner results table and ThreatIntelIndicators.'
        }
    }
    [pscustomobject]@{
        id          = 'customer-config'
        ok          = $false
        kind        = 'customer-config'
        message     = "The option $OptionProblem cannot be used."
        remediation = 'Correct the options of defender-ti in the profile; the descriptor of the module names the range of each option.'
    }
}

function Get-FailureKind {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    if ($exception -is [ScanDeadlineExceeded]) { return 'timeout' }
    if ([string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'TableNotFound', [System.StringComparison]::Ordinal)) { return 'table-not-found' }
    if ($exception -is [System.ArgumentException] -and [string]::Equals($exception.ParamName, 'Context', [System.StringComparison]::Ordinal)) { return 'customer-config' }
    if ($exception -is [ScanAzRestFailed] -and $exception.StatusCode -is [int] -and ($exception.StatusCode -eq 401 -or $exception.StatusCode -eq 403)) { return 'rbac' }
    'engine-error'
}

# One read. A service answer that is marked partial is a failed read: rows may be missing, so it can never make a result complete.
function Invoke-TiQuery {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Scan,
        [Parameter(Mandatory)][string]$Query,
        [Parameter(Mandatory)][string]$Timespan,
        [Parameter(Mandatory)][string]$TableName
    )

    try {
        $answer = Invoke-ScanLogQuery -Context $Scan -Query $Query -Timespan $Timespan -TableName $TableName
        if ($answer.Partial) { return [pscustomobject]@{ Ok = $false; Kind = 'engine-error'; Rows = @() } }
        [pscustomobject]@{ Ok = $true; Kind = $null; Rows = @($answer.Rows) }
    }
    catch {
        [pscustomobject]@{ Ok = $false; Kind = (Get-FailureKind -ErrorRecord $_); Rows = @() }
    }
}

function Get-LookbackTimespan {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][int]$Hours)

    $days = [int][System.Math]::Floor($Hours / 24)
    $rest = $Hours % 24
    if ($days -eq 0) { return 'PT{0}H' -f $rest }
    if ($rest -eq 0) { return 'P{0}D' -f $days }
    'P{0}DT{1}H' -f $days, $rest
}

function Read-PartnerHash {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Scan,
        [Parameter(Mandatory)][pscustomobject]$Option
    )

    $lines = @(
        $Option.PartnerHashTable
        ('| where TimeGenerated >= ago({0}h)' -f $Option.LookbackHours)
        '| where isnotempty(IocHashes)'
        '| mv-expand IocHash = IocHashes to typeof(string)'
        '| where isnotempty(IocHash)'
        '| distinct IocHash'
        '| sort by IocHash asc'
    )
    Invoke-TiQuery -Scan $Scan -Query ($lines -join "`n") -Timespan (Get-LookbackTimespan -Hours $Option.LookbackHours) -TableName $Option.PartnerHashTable
}

# Valid SHA-256 hashes in lower case, once each, in ordinal order; and how many distinct other values there were. Nothing that is not a
# hash goes any further.
function Select-PartnerHash {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyCollection()][object[]]$Row)

    $valid = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $invalid = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($item in @($Row)) {
        $property = $item.PSObject.Properties['IocHash']
        if ($null -eq $property -or $null -eq $property.Value) { continue }
        $value = $property.Value
        if ($value -is [string] -and $value.Length -eq 0) { continue }
        if ($value -is [string] -and [regex]::IsMatch($value, $script:HashShape, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $null = $valid.Add($value.ToLowerInvariant()) }
        else { $null = $invalid.Add([string]$value) }
    }
    $hashes = [string[]]::new($valid.Count)
    $valid.CopyTo($hashes)
    [array]::Sort($hashes, [System.StringComparer]::Ordinal)
    [pscustomobject]@{ Hash = $hashes; Skipped = $invalid.Count }
}

# Matches the hashes against the indicators, one batch at a time. The first batch that is not answered in full stops the run: it and the
# batches after it are counted as timed out (the deadline) or failed (anything else).
function Invoke-HashMatch {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Scan,
        [Parameter(Mandatory)][string[]]$Hash
    )

    $outcome = [pscustomobject]@{ Rows = [System.Collections.Generic.List[object]]::new(); Inspected = 0; Failed = 0; TimedOut = 0; Stopped = $null }
    for ($start = 0; $start -lt $Hash.Count; $start += $script:BatchSize) {
        $last = [System.Math]::Min($start + $script:BatchSize, $Hash.Count) - 1
        $batch = [string[]]$Hash[$start..$last]
        $query = Get-ThreatIntelObservableQuery -Kind 'file-hash' -Value $batch
        $answer = Invoke-TiQuery -Scan $Scan -Query $query -Timespan $script:IndicatorTimespan -TableName $script:IndicatorTable
        if ($answer.Ok) {
            $outcome.Rows.AddRange([object[]]$answer.Rows)
            $outcome.Inspected += $batch.Count
            continue
        }
        $outcome.Stopped = $answer.Kind
        if ([string]::Equals($answer.Kind, 'timeout', [System.StringComparison]::Ordinal)) { $outcome.TimedOut = $Hash.Count - $start }
        else { $outcome.Failed = $Hash.Count - $start }
        break
    }
    $outcome
}

# The confidence of a finding as a number from 0 to 1, or the no-confidence value, which is below every real one.
function Get-FindingConfidence {
    [CmdletBinding()]
    [OutputType([double])]
    param([Parameter(Mandatory)][pscustomobject]$Finding)

    $property = $Finding.PSObject.Properties['confidence']
    if ($null -eq $property) { return $script:NoConfidence }
    [double]$property.Value
}

# One finding for each indicator (the highest confidence when an indicator matched twice), high first, then by confidence, then by
# evidence in ordinal order, numbered in that order. The sort key is built so that an ordinal comparison of the keys gives that order,
# and its last part, the position, keeps keys apart. (Array.Sort with keys and items does not reorder the items when PowerShell binds the
# generic overload, so the items go through a sorted list.)
function ConvertTo-FindingList {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$Row,
        [Parameter(Mandatory)][pscustomobject]$Option
    )

    $byEvidence = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $unreadable = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Row)) {
        $finding = ConvertTo-ThreatIntelFinding -Match $item -Id 'pending' -Kind 'file-hash' -HighConfidence $Option.HighConfidence -MediumConfidence $Option.MediumConfidence
        if ($finding.evidenceRef.EndsWith($script:UnreadableSuffix, [System.StringComparison]::Ordinal)) { $unreadable.Add($finding); continue }
        $known = $null
        if (-not $byEvidence.TryGetValue($finding.evidenceRef, [ref]$known)) { $byEvidence[$finding.evidenceRef] = $finding; continue }
        if ((Get-FindingConfidence -Finding $finding) -gt (Get-FindingConfidence -Finding $known)) { $byEvidence[$finding.evidenceRef] = $finding }
    }
    $sorted = [System.Collections.Generic.SortedList[string, object]]::new([System.StringComparer]::Ordinal)
    $position = 0
    foreach ($finding in (@($byEvidence.Values) + @($unreadable))) {
        $inverted = 1000000 - [long][System.Math]::Round((Get-FindingConfidence -Finding $finding) * 1000000)
        $sorted.Add(('{0}|{1:D7}|{2}|{3:D6}' -f $script:SeverityRank[$finding.severity], $inverted, $finding.evidenceRef, $position), $finding)
        $position++
    }
    $ordered = [object[]]@($sorted.Values)
    for ($index = 0; $index -lt $ordered.Count; $index++) { $ordered[$index].id = 'defender-ti-{0:D3}' -f ($index + 1) }
    , $ordered
}

function Get-DefenderTiResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$StartedAt,
        [Parameter(Mandatory)][string]$State,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Reason,
        [AllowNull()][object]$Scope = $null,
        [AllowNull()][AllowEmptyCollection()][object[]]$Finding = @()
    )

    $completedAt = [datetime]::UtcNow
    if ($completedAt -lt $StartedAt) { $completedAt = $StartedAt }
    $parameters = @{ EngineId = $script:EngineId; StartedAt = $StartedAt; CompletedAt = $completedAt; CoverageState = $State }
    if ($Reason.Length -gt 0) { $parameters['Reason'] = $Reason }
    if ($null -ne $Scope) { $parameters['Scope'] = $Scope }
    if (@($Finding).Count -gt 0) { $parameters['Finding'] = @($Finding) }
    New-ScanEngineResult @parameters
}

# The reason of an unavailable result for a failure kind. A missing table is not decided here: the caller knows which table it was.
function Get-UnavailableReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Kind)

    switch -CaseSensitive ($Kind) {
        'timeout' { 'timeout' }
        'rbac' { 'rbac' }
        'customer-config' { 'customer-config' }
        default { 'engine-error' }
    }
}

function Get-MatchResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$StartedAt,
        [Parameter(Mandatory)][pscustomobject]$Outcome,
        [Parameter(Mandatory)][int]$Skipped,
        [Parameter(Mandatory)][pscustomobject]$Option
    )

    $stopped = [string]$Outcome.Stopped
    if ($Outcome.Inspected -eq 0) {
        $reason = if ([string]::Equals($stopped, 'table-not-found', [System.StringComparison]::Ordinal)) { 'defender-ti-connector' } else { Get-UnavailableReason -Kind $stopped }
        return Get-DefenderTiResult -StartedAt $StartedAt -State 'unavailable' -Reason $reason
    }

    $all = ConvertTo-FindingList -Row $Outcome.Rows -Option $Option
    $findings = [System.Collections.Generic.List[object]]::new()
    $findings.AddRange([object[]]@($all | Select-Object -First $Option.MaxFindings))
    $left = $all.Count - $findings.Count
    if ($left -gt 0) {
        $noun = if ($left -eq 1) { 'match is' } else { 'matches are' }
        $title = '{0} further {1} not listed (maxFindings is {2})' -f $left, $noun, $Option.MaxFindings
        $findings.Add((New-ScanFinding -Id 'defender-ti-cap' -Severity 'info' -Category 'threat-intel' -Title $title))
    }

    $total = $Outcome.Inspected + $Skipped + $Outcome.TimedOut + $Outcome.Failed
    $scope = @{ unit = 'hashes'; total = $total; inspected = $Outcome.Inspected; skipped = $Skipped; timedOut = $Outcome.TimedOut; failed = $Outcome.Failed }
    if ($Outcome.TimedOut -gt 0) { $state = 'partial'; $reason = 'timeout' }
    elseif ($Outcome.Failed -gt 0) { $state = 'partial'; $reason = 'query-failed' }
    elseif ($Skipped -gt 0) { $state = 'partial'; $reason = 'invalid-hash' }
    else { $state = 'complete'; $reason = '' }
    Get-DefenderTiResult -StartedAt $StartedAt -State $state -Reason $reason -Scope $scope -Finding $findings.ToArray()
}

$startedAt = [datetime]::UtcNow
$settings = Get-DefenderTiOption -Option $Options
$workspaceNamed = Test-WorkspaceNamed -Scan $Context

if ($Preflight) {
    return Get-PreflightRow -WorkspaceNamed $workspaceNamed -OptionProblem $settings.Problem
}

if (-not $workspaceNamed -or $null -ne $settings.Problem) {
    return Get-DefenderTiResult -StartedAt $startedAt -State 'unavailable' -Reason 'customer-config'
}

$partner = Read-PartnerHash -Scan $Context -Option $settings
if (-not $partner.Ok) {
    if ([string]::Equals([string]$partner.Kind, 'table-not-found', [System.StringComparison]::Ordinal)) {
        return Get-DefenderTiResult -StartedAt $startedAt -State 'not-applicable' -Reason 'no-hash-source'
    }
    return Get-DefenderTiResult -StartedAt $startedAt -State 'unavailable' -Reason (Get-UnavailableReason -Kind ([string]$partner.Kind))
}

$selected = Select-PartnerHash -Row $partner.Rows
if ($selected.Hash.Count -eq 0 -and $selected.Skipped -eq 0) {
    return Get-DefenderTiResult -StartedAt $startedAt -State 'not-applicable' -Reason 'no-hash-source'
}
if ($selected.Hash.Count -eq 0) {
    $emptyScope = @{ unit = 'hashes'; total = $selected.Skipped; inspected = 0; skipped = $selected.Skipped; timedOut = 0; failed = 0 }
    return Get-DefenderTiResult -StartedAt $startedAt -State 'partial' -Reason 'invalid-hash' -Scope $emptyScope
}

$outcome = Invoke-HashMatch -Scan $Context -Hash $selected.Hash
Get-MatchResult -StartedAt $startedAt -Outcome $outcome -Skipped $selected.Skipped -Option $settings
