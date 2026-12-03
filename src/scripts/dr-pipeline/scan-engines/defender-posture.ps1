#Requires -Version 7.4

<#
.SYNOPSIS
    The defender-posture scan module: Defender for Cloud assessments, Azure Policy compliance and the security alerts of the drill window, for the twin resource group.

.DESCRIPTION
    Read-only. The module reads four sources, only through the two query wrappers of the Scan
    station (Invoke-ScanAzGraph and Invoke-ScanLogQuery, ScanQuery.psm1), and each query is scoped to the twin resource group of
    the context in its subscription: the resources of the group (resources), the Defender for Cloud assessments (securityresources),
    the Azure Policy states (policyresources) and, in the drill window, the SecurityAlert table of the workspace of the context.
    It never starts a policy scan or any other write-class action, and it makes no call but a Resource Graph query, the read of the
    workspace and a Log Analytics query. Every row is checked again on this side: a row that is not under the twin resource group of the
    context is dropped, and ids are compared case-insensitively and by ordinal rule (the assessments name a resource with a lower-case
    path, Resource Graph with a mixed-case one).

    Findings. An unhealthy assessment is a posture finding of the severity of the assessment (High, Medium, Low, Informational: an
    unknown or missing severity is medium, never harmless). A non-compliant policy state is a policy finding of the severity of
    options.policySeverity. An alert is a finding of the severity of the alert, of category malware or threat-intel when its type names
    one of them, else anomaly. A finding names its resource, a title that is a short cleaned text, and a pointer to the stored query result;
    it never carries a raw answer.

    Coverage. scope.unit is resources: total is the number of resources of the twin group (the list, plus any resource that an assessment
    names), inspected the number with at least one evaluated assessment (Healthy or Unhealthy; NotApplicable and an unknown status are
    not evidence). A resource with none is assessments-pending, and the result is partial, never complete: a new resource has no
    assessment for hours. The result is complete only when every source was read in full and every resource is inspected. Otherwise it is
    partial with ONE reason token, the first that applies of: timeout, results-truncated, assessments-pending, policy-unreadable,
    alerts-unreadable, no-drill-window, alerts-not-connected (the alert source: no workspace, a workspace id that is not one, or no
    SecurityAlert table; the absence of alerts is not evidence that there were none). Every condition that applies is also an info finding
    of category posture, id note-<reason>, in that order. The result is unavailable with: customer-config (no usable subscription or twin
    group name, and no Azure call), rbac (HTTP 401 or 403), timeout (the deadline passed before anything was read), no-resources-found
    (the group shows no resource) or engine-error.

    Evidence. When Context.ArtifactsDir is set, the projected rows that were read are written, without any time, to
    <ArtifactsDir>/scan-engines/defender-posture/query-results.json, and every finding points at one of them as
    <artifactPath>#<query id>/<reference>. Nothing is written for -Preflight, under -WhatIf or when the context has no ArtifactsDir; a
    write that fails is an info note and changes nothing else.

    unverified: the SecurityAlert columns and the ResourceId scoping (the table was not in the workspace of the first reads), the severity words of an
    alert, the order by of the Resource Graph queries, the isDeleted member of a policy state (a state that says true is skipped), the
    meaning of NotApplicable (treated as no evidence) and the paging of $skipToken beyond one page.

.PARAMETER Context
    The ScanContext of the scan-module-context contract. SubscriptionId and TwinRg are required; WorkspaceResourceId and DrillWindow {Start, End} are needed only for
    the alerts, ArtifactsDir only for the evidence file. DeadlineUtc is honoured by the wrappers, and by the wait for assessments.

.PARAMETER Options
    policySeverity (critical, high, medium, low or info; default medium), waitForAssessmentsMinutes (default 0: the assessments are read
    again once a minute for that many minutes while a resource has none, and never past the deadline) and maxFindings (1 to 1000, default
    100: the most severe findings stay, and one omitted-findings finding says what was left out). timeoutMinutes belongs to the
    orchestrator. Anything that cannot be read falls back to the default.

.PARAMETER Preflight
    Returns the rows { id, ok, kind, message, remediation? }: customer-config, or rbac (the twin group is readable with Resource Graph), or
    timeout or engine-error, and then alert-source (always ok: it says whether alerts will be read). It has no side effect.

.EXAMPLE
    & .\defender-posture.ps1 -Context $context -Options @{ policySeverity = 'medium'; maxFindings = 100 }
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A plain import, no -Force: a test that mocks az in the scope of ScanEngine.Common keeps its mock.
$libraryFolder = Join-Path (Split-Path -Parent $PSScriptRoot) 'lib'
Import-Module (Join-Path $libraryFolder 'ScanEngine.Common.psm1')
Import-Module (Join-Path $libraryFolder 'ScanQuery.psm1')

$script:EngineId = 'defender-posture'
$script:EngineVersion = '1.0.0'
$script:AlertTable = 'SecurityAlert'
$script:QueryResources = 'resource-graph-resources'
$script:QueryAssessments = 'resource-graph-assessments'
$script:QueryPolicy = 'resource-graph-policy-states'
$script:QueryAlerts = 'log-analytics-security-alert'
$script:EvidenceFolder = @('scan-engines', 'defender-posture')
$script:EvidenceFile = 'query-results.json'
$script:PollSeconds = 60
$script:DefaultMaxFindings = 100
$script:MaxFindingsLimit = 1000
$script:MaxTextLength = 160
$script:HashLength = 16
$script:AssessmentMarker = '/providers/microsoft.security/assessments/'
$script:PolicyMarker = '/providers/microsoft.policyinsights/policystates/'
$script:SeverityRank = @{ critical = 4; high = 3; medium = 2; low = 1; info = 0 }
$script:SeverityName = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
foreach ($pair in @(@('critical', 'critical'), @('high', 'high'), @('medium', 'medium'), @('low', 'low'), @('informational', 'info'), @('info', 'info'))) {
    $script:SeverityName[$pair[0]] = $pair[1]
}
# The conditions that cap coverage at partial, most important first: the first one is the reason, and all of them are notes.
$script:ConditionOrder = @('timeout', 'results-truncated', 'assessments-pending', 'policy-unreadable', 'alerts-unreadable', 'no-drill-window', 'alerts-not-connected')

function Get-PostureMember {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function ConvertTo-PostureText {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -is [string]) { return $Value }
    ''
}

function Get-PostureHash {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text.ToLowerInvariant())
    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant().Substring(0, $script:HashLength)
}

# A text of the service, as a short cleaned line: the one redaction of the Scan station (format characters out, control characters to
# spaces, secrets and links redacted), one space between words, a fixed length.
function ConvertTo-PostureLine {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][AllowEmptyString()][string]$Fallback)

    $text = ConvertTo-ScanRedactedMessage -Text (ConvertTo-PostureText -Value $Value)
    $text = [regex]::Replace($text, '\s+', ' ').Trim()
    if ($text.Length -eq 0) { $text = $Fallback }
    if ($text.Length -gt $script:MaxTextLength) { $text = $text.Substring(0, $script:MaxTextLength).TrimEnd() }
    $text
}

function ConvertTo-PostureSeverity {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    $mapped = $null
    if ($Value -is [string] -and $script:SeverityName.TryGetValue($Value.Trim(), [ref]$mapped)) { return $mapped }
    'medium'
}

function ConvertTo-UtcInstant {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Local) { return $Value.ToUniversalTime() }
        return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc)
    }
    if ($Value -is [string]) {
        $parsed = [datetime]::MinValue
        $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal
        if ([datetime]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $parsed }
    }
    $null
}

function Get-DeadlineSecond {
    [CmdletBinding()]
    [OutputType([double])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $deadline = Get-PostureMember -InputObject $Context -Name 'DeadlineUtc'
    if ($null -eq $deadline) { return [double]::PositiveInfinity }
    ([datetime]$deadline).ToUniversalTime().Subtract([datetime]::UtcNow).TotalSeconds
}

# The context, checked. SubscriptionId and TwinRg are the only scope of every query, so what is not a subscription id or a plain group
# name stops the module before any call: the allow-list below is the guard against a query that names something else.
function Get-PostureTarget {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $problems = [System.Collections.Generic.List[string]]::new()
    $subscriptionText = Get-PostureMember -InputObject $Context -Name 'SubscriptionId'
    $subscription = [guid]::Empty
    if ($subscriptionText -isnot [string] -or $subscriptionText.Length -ne 36 -or -not [guid]::TryParseExact($subscriptionText, 'D', [ref]$subscription)) {
        $problems.Add('The context has no subscription id.')
    }
    $group = Get-PostureMember -InputObject $Context -Name 'TwinRg'
    if ($group -isnot [string] -or -not [regex]::IsMatch($group, '\A[A-Za-z0-9_.()\-]{1,90}\z')) {
        $problems.Add('The context has no twin resource group name that is plain (1 to 90 letters, digits, hyphens, underscores, periods or parentheses).')
        $group = ''
    }
    $workspace = ConvertTo-PostureText -Value (Get-PostureMember -InputObject $Context -Name 'WorkspaceResourceId')
    $window = Get-PostureMember -InputObject $Context -Name 'DrillWindow'
    $start = ConvertTo-UtcInstant -Value (Get-PostureMember -InputObject $window -Name 'Start')
    $end = ConvertTo-UtcInstant -Value (Get-PostureMember -InputObject $window -Name 'End')
    $subscriptionId = $subscription.ToString('D')
    [pscustomobject]@{
        Valid               = ($problems.Count -eq 0)
        Problem             = ($problems -join ' ')
        SubscriptionId      = $subscriptionId
        TwinRg              = $group
        ScopePrefix         = ('/subscriptions/{0}/resourcegroups/{1}/' -f $subscriptionId, $group.ToLowerInvariant())
        WorkspaceResourceId = $workspace
        HasWindow           = ($null -ne $start -and $null -ne $end -and $end -gt $start)
        WindowStart         = $start
        WindowEnd           = $end
    }
}

function Get-PostureQuery {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][ValidateSet('probe', 'resources', 'assessments', 'policy', 'alerts', IgnoreCase = $false)][string]$Kind,
        [Parameter(Mandatory)][pscustomobject]$Target
    )

    $group = $Target.TwinRg
    switch ($Kind) {
        'probe' { "resources | where resourceGroup =~ '$group' | project id" }
        'resources' { "resources | where resourceGroup =~ '$group' | project id, name, type | order by id asc" }
        # The projection that leaves out the large additionalData of an assessment.
        'assessments' { "securityresources | where type =~ 'microsoft.security/assessments' | where resourceGroup =~ '$group' | project id, name, properties = bag_remove_keys(properties, dynamic(['additionalData', 'resourceAdditionalData'])) | order by id asc" }
        'policy' { "policyresources | where type =~ 'microsoft.policyinsights/policystates' | where resourceGroup =~ '$group' | project id, name, properties | order by id asc" }
        'alerts' {
            $format = "yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'"
            $from = $Target.WindowStart.ToString($format, [System.Globalization.CultureInfo]::InvariantCulture)
            $to = $Target.WindowEnd.ToString($format, [System.Globalization.CultureInfo]::InvariantCulture)
            "$script:AlertTable | where TimeGenerated between (datetime($from) .. datetime($to)) | where ResourceId startswith '$($Target.ScopePrefix)' | summarize arg_max(TimeGenerated, *) by SystemAlertId | project TimeGenerated, SystemAlertId, AlertName, AlertType, AlertSeverity, ResourceId, ProductName, Status"
        }
    }
}

function Get-PostureReadFailure {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    $kind = 'error'
    $status = ''
    if ($exception -is [ScanDeadlineExceeded]) { $kind = 'timeout' }
    elseif ([string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'TableNotFound', [System.StringComparison]::Ordinal)) { $kind = 'table-missing' }
    elseif ($exception -is [ScanAzRestFailed]) {
        $code = $exception.StatusCode
        if ($code -is [int]) { $status = [string]$code }
        if ($code -is [int] -and ($code -eq 401 -or $code -eq 403)) { $kind = 'rbac' }
    }
    elseif ($exception -is [System.ArgumentException]) { $kind = 'invalid-argument' }
    [pscustomobject]@{
        Ok        = $false
        Rows      = [object[]]@()
        Truncated = $false
        Partial   = $false
        Failure   = $kind
        Status    = $status
        Detail    = (ConvertTo-ScanRedactedMessage -Text $exception.Message)
    }
}

function Read-PostureGraph {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Target,
        [Parameter(Mandatory)][string]$Query,
        [ValidateRange(1, 1000)][int]$PageSize = 1000,
        [ValidateRange(1, 100)][int]$MaxPages = 20
    )

    try {
        $answer = Invoke-ScanAzGraph -Context $Context -Query $Query -SubscriptionId $Target.SubscriptionId -PageSize $PageSize -MaxPages $MaxPages
        [pscustomobject]@{ Ok = $true; Rows = [object[]]@($answer.Rows); Truncated = [bool]$answer.Truncated; Partial = $false; Failure = ''; Status = ''; Detail = '' }
    }
    catch {
        Get-PostureReadFailure -ErrorRecord $_
    }
}

# The alert source: not connected (no workspace, a workspace id that is not one, no SecurityAlert table), no usable window, unreadable,
# cut by the deadline, or read. A read that was partial keeps its rows.
function Read-PostureAlert {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Target
    )

    $state = {
        param([string]$State, [object[]]$Rows = @(), [bool]$Partial = $false, [string]$Detail = '')
        [pscustomobject]@{ State = $State; Rows = [object[]]@($Rows); Partial = $Partial; Detail = $Detail }
    }
    if ($Target.WorkspaceResourceId.Length -eq 0) { return (& $state 'not-connected' -Detail 'no workspace') }
    if (-not $Target.HasWindow) { return (& $state 'no-window') }
    try {
        $query = Get-PostureQuery -Kind 'alerts' -Target $Target
        $timespan = '{0}/{1}' -f $Target.WindowStart.ToString('yyyy-MM-dd\THH:mm:ss.fffffff\Z', [System.Globalization.CultureInfo]::InvariantCulture), $Target.WindowEnd.ToString('yyyy-MM-dd\THH:mm:ss.fffffff\Z', [System.Globalization.CultureInfo]::InvariantCulture)
        $answer = Invoke-ScanLogQuery -Context $Context -Query $query -Timespan $timespan -TableName $script:AlertTable
        & $state 'read' $answer.Rows ([bool]$answer.Partial)
    }
    catch {
        $failure = Get-PostureReadFailure -ErrorRecord $_
        switch ($failure.Failure) {
            'timeout' { & $state 'timeout' }
            'table-missing' { & $state 'not-connected' -Detail 'no SecurityAlert table' }
            'invalid-argument' { & $state 'not-connected' -Detail 'the workspace id is not a Log Analytics workspace id' }
            default { & $state 'unreadable' -Detail $failure.Detail }
        }
    }
}

function Get-ResourceRecord {
    [CmdletBinding()]
    param([AllowNull()][object]$Row, [Parameter(Mandatory)][pscustomobject]$Target)

    $id = ConvertTo-PostureText -Value (Get-PostureMember -InputObject $Row -Name 'id')
    if (-not $id.StartsWith($Target.ScopePrefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    [pscustomobject]@{ Id = $id; Type = (ConvertTo-PostureLine -Value (Get-PostureMember -InputObject $Row -Name 'type') -Fallback 'unknown') }
}

# The resource of an assessment is the scope of its id: <resource id>/providers/Microsoft.Security/assessments/<key>.
function Get-AssessmentRecord {
    [CmdletBinding()]
    param([AllowNull()][object]$Row, [Parameter(Mandatory)][pscustomobject]$Target)

    $id = ConvertTo-PostureText -Value (Get-PostureMember -InputObject $Row -Name 'id')
    if (-not $id.StartsWith($Target.ScopePrefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $cut = $id.LastIndexOf($script:AssessmentMarker, [System.StringComparison]::OrdinalIgnoreCase)
    if ($cut -lt 1) { return $null }
    $properties = Get-PostureMember -InputObject $Row -Name 'properties'
    $status = ConvertTo-PostureText -Value (Get-PostureMember -InputObject (Get-PostureMember -InputObject $properties -Name 'status') -Name 'code')
    $evaluated = [string]::Equals($status, 'Healthy', [System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($status, 'Unhealthy', [System.StringComparison]::OrdinalIgnoreCase)
    $name = ConvertTo-PostureLine -Value (Get-PostureMember -InputObject $Row -Name 'name') -Fallback 'unknown'
    [pscustomobject]@{
        Reference   = Get-PostureHash -Text $id
        ResourceId  = $id.Substring(0, $cut)
        DisplayName = ConvertTo-PostureLine -Value (Get-PostureMember -InputObject $properties -Name 'displayName') -Fallback "Defender assessment $name"
        Severity    = Get-PostureMember -InputObject (Get-PostureMember -InputObject $properties -Name 'metadata') -Name 'severity'
        Status      = ConvertTo-PostureLine -Value $status -Fallback 'unknown'
        Evaluated   = $evaluated
        Unhealthy   = ($evaluated -and [string]::Equals($status, 'Unhealthy', [System.StringComparison]::OrdinalIgnoreCase))
    }
}

function Get-PolicyRecord {
    [CmdletBinding()]
    param([AllowNull()][object]$Row, [Parameter(Mandatory)][pscustomobject]$Target)

    $id = ConvertTo-PostureText -Value (Get-PostureMember -InputObject $Row -Name 'id')
    if (-not $id.StartsWith($Target.ScopePrefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $properties = Get-PostureMember -InputObject $Row -Name 'properties'
    # unverified: isDeleted is false in every recorded row; a state that says true is the state of a resource that is gone.
    $deleted = Get-PostureMember -InputObject $properties -Name 'isDeleted'
    if ($deleted -is [bool] -and $deleted) { return $null }
    $resourceId = ConvertTo-PostureText -Value (Get-PostureMember -InputObject $properties -Name 'resourceId')
    if ($resourceId.Length -eq 0) {
        $cut = $id.LastIndexOf($script:PolicyMarker, [System.StringComparison]::OrdinalIgnoreCase)
        $resourceId = if ($cut -ge 1) { $id.Substring(0, $cut) } else { $id }
    }
    $name = ''
    foreach ($member in @('policyDefinitionReferenceId', 'policyDefinitionName', 'policyAssignmentName')) {
        $name = ConvertTo-PostureLine -Value (Get-PostureMember -InputObject $properties -Name $member) -Fallback ''
        if ($name.Length -gt 0) { break }
    }
    $state = ConvertTo-PostureText -Value (Get-PostureMember -InputObject $properties -Name 'complianceState')
    [pscustomobject]@{
        Reference    = Get-PostureHash -Text $id
        ResourceId   = $resourceId
        PolicyName   = $name
        Assignment   = ConvertTo-PostureLine -Value (Get-PostureMember -InputObject $properties -Name 'policyAssignmentName') -Fallback ''
        State        = ConvertTo-PostureLine -Value $state -Fallback 'unknown'
        NonCompliant = [string]::Equals($state, 'NonCompliant', [System.StringComparison]::OrdinalIgnoreCase)
    }
}

function Get-AlertRecord {
    [CmdletBinding()]
    param([AllowNull()][object]$Row, [Parameter(Mandatory)][pscustomobject]$Target)

    $resourceId = ConvertTo-PostureText -Value (Get-PostureMember -InputObject $Row -Name 'ResourceId')
    if (-not $resourceId.StartsWith($Target.ScopePrefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $time = ConvertTo-UtcInstant -Value (Get-PostureMember -InputObject $Row -Name 'TimeGenerated')
    if ($null -eq $time) { $time = [datetime]::MinValue }
    $name = ConvertTo-PostureLine -Value (Get-PostureMember -InputObject $Row -Name 'AlertName') -Fallback ''
    $type = ConvertTo-PostureLine -Value (Get-PostureMember -InputObject $Row -Name 'AlertType') -Fallback ''
    $severity = ConvertTo-PostureSeverity -Value (Get-PostureMember -InputObject $Row -Name 'AlertSeverity')
    $key = ConvertTo-PostureText -Value (Get-PostureMember -InputObject $Row -Name 'SystemAlertId')
    if ($key.Length -eq 0) { $key = 'no-id|{0}|{1}|{2}|{3}' -f $name, $type, $resourceId, $time.Ticks }
    [pscustomobject]@{
        Key        = $key
        Reference  = Get-PostureHash -Text $key
        ResourceId = $resourceId
        Name       = $name
        Type       = $type
        Severity   = $severity
        Time       = $time
        Status     = ConvertTo-PostureLine -Value (Get-PostureMember -InputObject $Row -Name 'Status') -Fallback 'unknown'
        Product    = ConvertTo-PostureLine -Value (Get-PostureMember -InputObject $Row -Name 'ProductName') -Fallback 'unknown'
    }
}

function Compare-PostureText {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Left, [Parameter(Mandatory)][AllowEmptyString()][string]$Right)

    [string]::CompareOrdinal($Left.ToLowerInvariant(), $Right.ToLowerInvariant())
}

# True when the first alert is the better version of the same alert: the later one, then the more severe, then by name and resource.
function Test-AlertBetter {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Left, [Parameter(Mandatory)][pscustomobject]$Right)

    if ($Left.Time -ne $Right.Time) { return ($Left.Time -gt $Right.Time) }
    $rankLeft = $script:SeverityRank[$Left.Severity]
    $rankRight = $script:SeverityRank[$Right.Severity]
    if ($rankLeft -ne $rankRight) { return ($rankLeft -gt $rankRight) }
    $byName = Compare-PostureText -Left $Left.Name -Right $Right.Name
    if ($byName -ne 0) { return ($byName -lt 0) }
    (Compare-PostureText -Left $Left.ResourceId -Right $Right.ResourceId) -lt 0
}

function Get-AlertRecordList {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Row, [Parameter(Mandatory)][pscustomobject]$Target)

    $newest = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $Row) {
        $record = Get-AlertRecord -Row $item -Target $Target
        if ($null -eq $record) { continue }
        $known = $null
        if (-not $newest.TryGetValue($record.Key, [ref]$known) -or (Test-AlertBetter -Left $record -Right $known)) { $newest[$record.Key] = $record }
    }
    $newest.Values
}

function Get-RecordList {
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Row,
        [Parameter(Mandatory)][ValidateSet('resource', 'assessment', 'policy', IgnoreCase = $false)][string]$Kind,
        [Parameter(Mandatory)][pscustomobject]$Target
    )

    # A row that the service repeats (the page of a skip token can overlap) counts once.
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $Row) {
        $record = switch ($Kind) {
            'resource' { Get-ResourceRecord -Row $item -Target $Target }
            'assessment' { Get-AssessmentRecord -Row $item -Target $Target }
            'policy' { Get-PolicyRecord -Row $item -Target $Target }
        }
        if ($null -eq $record) { continue }
        if ($Kind -cne 'resource' -and -not $seen.Add($record.Reference)) { continue }
        $record
    }
}

function Add-ResourceSpelling {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, string]]$Index,
        [Parameter(Mandatory)][string]$Id
    )

    $known = $null
    if (-not $Index.TryGetValue($Id, [ref]$known) -or [string]::CompareOrdinal($Id, $known) -lt 0) { $Index[$Id] = $Id }
}

# The id that names each resource of the group, whatever case a source uses: the spelling of the list, and for a resource that only
# an assessment names, the spelling of the assessments. Among spellings of one id, the first in ordinal order is the one.
function Get-ResourceIndex {
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, string]])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Resource,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Assessment
    )

    $index = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $listed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($item in $Resource) {
        $null = $listed.Add($item.Id)
        Add-ResourceSpelling -Index $index -Id $item.Id
    }
    foreach ($item in $Assessment) {
        if (-not $listed.Contains($item.ResourceId)) { Add-ResourceSpelling -Index $index -Id $item.ResourceId }
    }
    $index
}

function Resolve-ResourceRef {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, string]]$Index,
        [Parameter(Mandatory)][string]$Id
    )

    $known = $null
    if ($Index.TryGetValue($Id, [ref]$known)) { return $known }
    $Id
}

function Get-PostureCount {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Resource,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Assessment
    )

    $index = Get-ResourceIndex -Resource $Resource -Assessment $Assessment
    $evaluated = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($record in $Assessment) {
        if ($record.Evaluated) { $null = $evaluated.Add($record.ResourceId) }
    }
    [pscustomobject]@{ Index = $index; Total = $index.Count; Inspected = $evaluated.Count }
}

function Get-CutKind {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][pscustomobject]$Read)

    if (-not $Read.Truncated) { return 'none' }
    if ((Get-DeadlineSecond -Context $Context) -le 0) { return 'deadline' }
    'service'
}

function Get-UnavailableReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Read)

    switch ($Read.Failure) {
        'rbac' { 'rbac' }
        'timeout' { 'timeout' }
        default { 'engine-error' }
    }
}

# What each option makes of a value that cannot be read: the default (maxFindings, policySeverity) or no wait. The range of the minutes
# (0 to 480) is the option schema's, which the profile resolver enforces; here the deadline is what bounds the wait.
function Get-PostureWaitSecond {
    [CmdletBinding()]
    [OutputType([double])]
    param([Parameter(Mandatory)][hashtable]$Options)

    $minutes = ConvertTo-ScanDouble -Value (Get-PostureMember -InputObject $Options -Name 'waitForAssessmentsMinutes')
    if ($null -eq $minutes -or $minutes -le 0) { return 0.0 }
    $minutes * 60.0
}

function Get-PostureMaxFinding {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][hashtable]$Options)

    $limit = ConvertTo-ScanDouble -Value (Get-PostureMember -InputObject $Options -Name 'maxFindings')
    if ($null -eq $limit -or $limit -lt 1 -or $limit -gt $script:MaxFindingsLimit -or $limit -ne [System.Math]::Floor($limit)) { return $script:DefaultMaxFindings }
    [int]$limit
}

# The conditions that cap coverage, most important first. A cut read explains the resources that it left without an assessment, so
# assessments-pending is only a condition when the assessments were read in full.
function Get-PostureCondition {
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string]$ListCut,
        [Parameter(Mandatory)][string]$AssessCut,
        [Parameter(Mandatory)][pscustomobject]$PolicyRead,
        [Parameter(Mandatory)][string]$PolicyCut,
        [Parameter(Mandatory)][pscustomobject]$Alert,
        [Parameter(Mandatory)][int]$Unassessed
    )

    $policyTimedOut = (-not $PolicyRead.Ok) -and ($PolicyRead.Failure -ceq 'timeout')
    $flag = @{
        'timeout'              = (($ListCut -ceq 'deadline') -or ($AssessCut -ceq 'deadline') -or ($PolicyCut -ceq 'deadline') -or $policyTimedOut -or ($Alert.State -ceq 'timeout'))
        'results-truncated'    = (($ListCut -ceq 'service') -or ($AssessCut -ceq 'service') -or ($PolicyCut -ceq 'service'))
        'assessments-pending'  = (($Unassessed -gt 0) -and ($AssessCut -ceq 'none'))
        'policy-unreadable'    = ((-not $PolicyRead.Ok) -and -not $policyTimedOut)
        'alerts-unreadable'    = (($Alert.State -ceq 'unreadable') -or (($Alert.State -ceq 'read') -and $Alert.Partial))
        'no-drill-window'      = ($Alert.State -ceq 'no-window')
        'alerts-not-connected' = ($Alert.State -ceq 'not-connected')
    }
    foreach ($name in $script:ConditionOrder) {
        if ($flag[$name]) { $name }
    }
}

function Get-PostureNoteTitle {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][int]$Unassessed,
        [Parameter(Mandatory)][int]$Total,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Detail
    )

    switch ($Reason) {
        'timeout' { 'The deadline passed before every source was read: what was read is reported, and what was not read counts as timed out.' }
        'results-truncated' { 'A Resource Graph answer was cut by a page limit or by the service, so resources, assessments or policy states may be missing.' }
        'assessments-pending' { "$Unassessed of $Total resources have no evaluated Defender assessment yet (the assessment of a new resource can take hours): they are skipped, never counted as clean." }
        'policy-unreadable' { 'The policy states of the twin group could not be read, so no policy finding was made.' }
        'alerts-unreadable' { 'The SecurityAlert table could not be read in full, so alerts of the drill window may be missing.' }
        'no-drill-window' { 'The context has no usable drill window, so no alert was read: the absence of alerts is not evidence that there were none.' }
        'alerts-not-connected' { "No alert source is connected ($Detail): no alert was read, and the absence of alerts is not evidence that there were none." }
        'evidence-not-written' { 'The query results could not be written under the artifacts folder, so the findings carry no evidence pointer.' }
        default { throw "No note is defined for the reason '$Reason'." }
    }
}

function Get-PostureCandidate {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Assessment,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Policy,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Alert,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, string]]$Index,
        [Parameter(Mandatory)][string]$PolicySeverity
    )

    foreach ($record in $Assessment) {
        if (-not $record.Unhealthy) { continue }
        [pscustomobject]@{
            Id          = "posture-$($record.Reference)"
            Severity    = ConvertTo-PostureSeverity -Value $record.Severity
            Category    = 'posture'
            Title       = $record.DisplayName
            ResourceRef = Resolve-ResourceRef -Index $Index -Id $record.ResourceId
            Query       = $script:QueryAssessments
            Reference   = $record.Reference
        }
    }
    foreach ($record in $Policy) {
        if (-not $record.NonCompliant) { continue }
        [pscustomobject]@{
            Id          = "policy-$($record.Reference)"
            Severity    = $PolicySeverity
            Category    = 'policy'
            Title       = $(if ($record.PolicyName.Length -gt 0) { "Non-compliant with policy $($record.PolicyName)" } else { 'Non-compliant with a policy' })
            ResourceRef = Resolve-ResourceRef -Index $Index -Id $record.ResourceId
            Query       = $script:QueryPolicy
            Reference   = $record.Reference
        }
    }
    foreach ($record in $Alert) {
        $kind = [regex]::Replace($record.Type.ToLowerInvariant(), '[^a-z0-9]', '')
        $category = if ($kind.Contains('malware')) { 'malware' } elseif ($kind.Contains('threatintel')) { 'threat-intel' } else { 'anomaly' }
        $title = if ($record.Name.Length -gt 0) { $record.Name } elseif ($record.Type.Length -gt 0) { "Security alert $($record.Type)" } else { 'Security alert' }
        [pscustomobject]@{
            Id          = "alert-$($record.Reference)"
            Severity    = $record.Severity
            Category    = $category
            Title       = $title
            ResourceRef = Resolve-ResourceRef -Index $Index -Id $record.ResourceId
            Query       = $script:QueryAlerts
            Reference   = $record.Reference
        }
    }
}

# The order of the findings of a result: resource, then title, then id, ordinal and without regard to case, so that it does not depend
# on the culture or on the order in which a source answered.
function Compare-PostureCandidate {
    [CmdletBinding()]
    [OutputType([int])]
    param([Parameter(Mandatory)][pscustomobject]$Left, [Parameter(Mandatory)][pscustomobject]$Right)

    $byResource = Compare-PostureText -Left $Left.ResourceRef -Right $Right.ResourceRef
    if ($byResource -ne 0) { return $byResource }
    $byTitle = Compare-PostureText -Left $Left.Title -Right $Right.Title
    if ($byTitle -ne 0) { return $byTitle }
    [string]::CompareOrdinal($Left.Id, $Right.Id)
}

# The cap keeps the most severe findings (ties in the order of the result) and says what it left out, with the highest severity left out.
function Select-PostureCandidate {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Candidate,
        [Parameter(Mandatory)][int]$Limit
    )

    $ranked = [System.Collections.Generic.List[object]]::new($Candidate)
    $ranked.Sort([System.Comparison[object]] {
            param($left, $right)
            $byRank = [int]$script:SeverityRank[$right.Severity] - [int]$script:SeverityRank[$left.Severity]
            if ($byRank -ne 0) { return $byRank }
            Compare-PostureCandidate -Left $left -Right $right
        })
    $kept = [System.Collections.Generic.List[object]]::new()
    for ($position = 0; $position -lt [System.Math]::Min($Limit, $ranked.Count); $position++) { $kept.Add($ranked[$position]) }
    $kept.Sort([System.Comparison[object]] {
            param($left, $right)
            Compare-PostureCandidate -Left $left -Right $right
        })
    $omittedCount = $ranked.Count - $kept.Count
    $summary = $null
    if ($omittedCount -gt 0) {
        $highest = $ranked[$kept.Count].Severity
        $plural = if ($omittedCount -eq 1) { 'finding was' } else { 'findings were' }
        $summary = [pscustomobject]@{
            Id          = 'omitted-findings'
            Severity    = $highest
            Category    = 'posture'
            Title       = "$omittedCount more $plural left out because options.maxFindings is $Limit; the highest severity left out is $highest."
            ResourceRef = ''
            Query       = ''
            Reference   = ''
        }
    }
    [pscustomobject]@{ Kept = $kept.ToArray(); Summary = $summary }
}

function Build-PostureFinding {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Candidate, [Parameter(Mandatory)][AllowEmptyString()][string]$ArtifactPath)

    $arguments = @{ Id = $Candidate.Id; Severity = $Candidate.Severity; Category = $Candidate.Category; Title = $Candidate.Title }
    if ($Candidate.ResourceRef.Length -gt 0) { $arguments['ResourceRef'] = $Candidate.ResourceRef }
    if ($ArtifactPath.Length -gt 0 -and $Candidate.Query.Length -gt 0) { $arguments['EvidenceRef'] = '{0}#{1}/{2}' -f $ArtifactPath, $Candidate.Query, $Candidate.Reference }
    New-ScanFinding @arguments
}

function Build-PostureNote {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][int]$Unassessed,
        [Parameter(Mandatory)][int]$Total,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Detail
    )

    New-ScanFinding -Id "note-$Reason" -Severity 'info' -Category 'posture' -Title (Get-PostureNoteTitle -Reason $Reason -Unassessed $Unassessed -Total $Total -Detail $Detail)
}

# The projected rows that were read, as stored: a reference, the resource and a few cleaned fields, never a raw row, and no time, so that
# the same answers give the same file.
function Get-PostureEvidence {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Resource,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Assessment,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Policy,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Alert,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, string]]$Index,
        [Parameter(Mandatory)][string[]]$QueryId
    )

    $sorted = {
        param([object[]]$Row)
        $list = [System.Collections.Generic.List[object]]::new([object[]]@($Row))
        $list.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal($left.ref, $right.ref) })
        , $list.ToArray()
    }
    $queries = [ordered]@{}
    if ($QueryId -ccontains $script:QueryResources) {
        $queries[$script:QueryResources] = [ordered]@{ rows = (& $sorted @($Resource | ForEach-Object { [pscustomobject][ordered]@{ ref = (Get-PostureHash -Text $_.Id); resource = (Resolve-ResourceRef -Index $Index -Id $_.Id); type = $_.Type } })) }
    }
    if ($QueryId -ccontains $script:QueryAssessments) {
        $queries[$script:QueryAssessments] = [ordered]@{ rows = (& $sorted @($Assessment | ForEach-Object { [pscustomobject][ordered]@{ ref = $_.Reference; resource = (Resolve-ResourceRef -Index $Index -Id $_.ResourceId); assessment = $_.DisplayName; severity = (ConvertTo-PostureLine -Value $_.Severity -Fallback 'unknown'); status = $_.Status } })) }
    }
    if ($QueryId -ccontains $script:QueryPolicy) {
        $queries[$script:QueryPolicy] = [ordered]@{ rows = (& $sorted @($Policy | ForEach-Object { [pscustomobject][ordered]@{ ref = $_.Reference; resource = (Resolve-ResourceRef -Index $Index -Id $_.ResourceId); policy = $_.PolicyName; assignment = $_.Assignment; state = $_.State } })) }
    }
    if ($QueryId -ccontains $script:QueryAlerts) {
        $queries[$script:QueryAlerts] = [ordered]@{ rows = (& $sorted @($Alert | ForEach-Object { [pscustomobject][ordered]@{ ref = $_.Reference; resource = (Resolve-ResourceRef -Index $Index -Id $_.ResourceId); alert = $_.Name; type = $_.Type; severity = $_.Severity; status = $_.Status; product = $_.Product } })) }
    }
    [ordered]@{ schemaVersion = '1.0'; engine = $script:EngineId; queries = $queries }
}

# Writes the evidence file under the artifacts folder and nothing else. It returns written, or declined when -WhatIf says not to write;
# a failure to write is thrown to the caller, which keeps the result and adds a note.
function Write-PostureEvidence {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$ArtifactsDir, [Parameter(Mandatory)][object]$Content)

    $folder = [System.IO.Path]::Combine($ArtifactsDir, $script:EvidenceFolder[0], $script:EvidenceFolder[1])
    $path = [System.IO.Path]::Combine($folder, $script:EvidenceFile)
    if (-not $PSCmdlet.ShouldProcess($path, 'Write the query results of the module')) { return 'declined' }
    $null = [System.IO.Directory]::CreateDirectory($folder)
    [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $Content -Depth 8), [System.Text.UTF8Encoding]::new($false))
    'written'
}

function Build-PostureResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$StartedAt,
        [Parameter(Mandatory)][ValidateSet('complete', 'partial', 'unavailable', IgnoreCase = $false)][string]$State,
        [string]$Reason = '',
        [AllowNull()][object]$Scope = $null,
        [AllowEmptyCollection()][object[]]$Finding = @(),
        [string]$ArtifactPath = '',
        [string[]]$QueryId = @()
    )

    $arguments = @{
        EngineId      = $script:EngineId
        EngineVersion = $script:EngineVersion
        StartedAt     = $StartedAt
        CompletedAt   = [datetime]::UtcNow
        CoverageState = $State
        Finding       = $Finding
        QueryId       = $QueryId
        EstimatedUsd  = 0
        MeteredUnits  = 0
        CostUnit      = 'none'
    }
    if ($Reason.Length -gt 0) { $arguments['Reason'] = $Reason }
    if ($null -ne $Scope) { $arguments['Scope'] = $Scope }
    if ($ArtifactPath.Length -gt 0) { $arguments['ArtifactPath'] = $ArtifactPath }
    New-ScanEngineResult @arguments
}

# Stores the evidence and says where: a relative path under ArtifactsDir, or none when there is no ArtifactsDir, when -WhatIf declines, or
# when the write fails (Failed is then true and the caller adds a note).
function Save-PostureEvidence {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Resource,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Assessment,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Policy,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Alert,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, string]]$Index,
        [Parameter(Mandatory)][string[]]$QueryId
    )

    $directory = Get-PostureMember -InputObject $Context -Name 'ArtifactsDir'
    if ($directory -isnot [string] -or $directory.Length -eq 0) { return [pscustomobject]@{ Path = ''; Failed = $false } }
    try {
        $resolved = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($directory)
        $content = Get-PostureEvidence -Resource $Resource -Assessment $Assessment -Policy $Policy -Alert $Alert -Index $Index -QueryId $QueryId
        if ((Write-PostureEvidence -ArtifactsDir $resolved -Content $content) -ceq 'written') {
            return [pscustomobject]@{ Path = (($script:EvidenceFolder -join '/') + '/' + $script:EvidenceFile); Failed = $false }
        }
        [pscustomobject]@{ Path = ''; Failed = $false }
    }
    catch {
        Write-Warning ('defender-posture: the query results were not written: ' + (ConvertTo-ScanRedactedMessage -Text $_.Exception.Message))
        [pscustomobject]@{ Path = ''; Failed = $true }
    }
}

function Invoke-PostureScan {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][hashtable]$Options,
        [Parameter(Mandatory)][pscustomobject]$Target,
        [Parameter(Mandatory)][datetime]$StartedAt
    )

    if (-not $Target.Valid) {
        Write-Warning "defender-posture: $($Target.Problem)"
        return (Build-PostureResult -StartedAt $StartedAt -State 'unavailable' -Reason 'customer-config')
    }

    # 1. The resources of the group: the denominator of the coverage. A group that shows none is not an empty twin: the read may lag or
    # the identity may lack Reader, and Resource Graph answers with no row in both cases.
    $queryId = [System.Collections.Generic.List[string]]::new()
    $listRead = Read-PostureGraph -Context $Context -Target $Target -Query (Get-PostureQuery -Kind 'resources' -Target $Target)
    if (-not $listRead.Ok) { return (Build-PostureResult -StartedAt $StartedAt -State 'unavailable' -Reason (Get-UnavailableReason -Read $listRead)) }
    $queryId.Add($script:QueryResources)
    $listCut = Get-CutKind -Context $Context -Read $listRead
    $resource = @(Get-RecordList -Row $listRead.Rows -Kind 'resource' -Target $Target)
    if ($resource.Count -eq 0) {
        $reason = if ($listCut -ceq 'deadline') { 'timeout' } else { 'no-resources-found' }
        return (Build-PostureResult -StartedAt $StartedAt -State 'unavailable' -Reason $reason)
    }

    # 2. The assessments, and the wait for resources that have none (never past the deadline, and not after a read that was cut).
    $assessRead = Read-PostureGraph -Context $Context -Target $Target -Query (Get-PostureQuery -Kind 'assessments' -Target $Target)
    if (-not $assessRead.Ok) { return (Build-PostureResult -StartedAt $StartedAt -State 'unavailable' -Reason (Get-UnavailableReason -Read $assessRead)) }
    $queryId.Add($script:QueryAssessments)
    $assessCut = Get-CutKind -Context $Context -Read $assessRead
    $assessment = @(Get-RecordList -Row $assessRead.Rows -Kind 'assessment' -Target $Target)
    $count = Get-PostureCount -Resource $resource -Assessment $assessment
    $waitSeconds = Get-PostureWaitSecond -Options $Options
    $waited = 0.0
    while ($assessCut -ceq 'none' -and $count.Inspected -lt $count.Total -and ($waited + $script:PollSeconds) -le $waitSeconds -and (Get-DeadlineSecond -Context $Context) -ge $script:PollSeconds) {
        Start-Sleep -Seconds $script:PollSeconds
        $waited += $script:PollSeconds
        $again = Read-PostureGraph -Context $Context -Target $Target -Query (Get-PostureQuery -Kind 'assessments' -Target $Target)
        # A poll that fails or is cut keeps what the earlier one gave.
        if (-not $again.Ok -or $again.Truncated) { break }
        $assessment = @(Get-RecordList -Row $again.Rows -Kind 'assessment' -Target $Target)
        $count = Get-PostureCount -Resource $resource -Assessment $assessment
    }

    # 3. The policy states and the alerts: neither can make the module unavailable, each can only cap its coverage.
    $policyRead = Read-PostureGraph -Context $Context -Target $Target -Query (Get-PostureQuery -Kind 'policy' -Target $Target)
    $policyCut = 'none'
    $policy = @()
    if ($policyRead.Ok) {
        $queryId.Add($script:QueryPolicy)
        $policyCut = Get-CutKind -Context $Context -Read $policyRead
        $policy = @(Get-RecordList -Row $policyRead.Rows -Kind 'policy' -Target $Target)
    }
    $alertRead = Read-PostureAlert -Context $Context -Target $Target
    $alert = @()
    if ($alertRead.State -ceq 'read') {
        $queryId.Add($script:QueryAlerts)
        $alert = @(Get-AlertRecordList -Row $alertRead.Rows -Target $Target)
    }

    # 4. Coverage, findings and evidence.
    $unassessed = $count.Total - $count.Inspected
    $condition = @(Get-PostureCondition -ListCut $listCut -AssessCut $assessCut -PolicyRead $policyRead -PolicyCut $policyCut -Alert $alertRead -Unassessed $unassessed)
    $timedOut = if ($assessCut -ceq 'deadline') { $unassessed } else { 0 }
    $scope = @{ unit = 'resources'; total = $count.Total; inspected = $count.Inspected; skipped = ($unassessed - $timedOut); timedOut = $timedOut; failed = 0 }
    $policySeverity = ConvertTo-PostureSeverity -Value (Get-PostureMember -InputObject $Options -Name 'policySeverity')
    $candidate = @(Get-PostureCandidate -Assessment $assessment -Policy $policy -Alert $alert -Index $count.Index -PolicySeverity $policySeverity)
    $selection = Select-PostureCandidate -Candidate $candidate -Limit (Get-PostureMaxFinding -Options $Options)
    $artifact = Save-PostureEvidence -Context $Context -Resource $resource -Assessment $assessment -Policy $policy -Alert $alert -Index $count.Index -QueryId $queryId.ToArray()

    $finding = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $selection.Kept) { $finding.Add((Build-PostureFinding -Candidate $item -ArtifactPath $artifact.Path)) }
    if ($null -ne $selection.Summary) { $finding.Add((Build-PostureFinding -Candidate $selection.Summary -ArtifactPath $artifact.Path)) }
    $noteReason = @($condition)
    if ($artifact.Failed) { $noteReason += 'evidence-not-written' }
    foreach ($noteItem in $noteReason) {
        $finding.Add((Build-PostureNote -Reason $noteItem -Unassessed $unassessed -Total $count.Total -Detail $alertRead.Detail))
    }

    $state = if ($condition.Count -eq 0) { 'complete' } else { 'partial' }
    $reasonToken = if ($condition.Count -gt 0) { $condition[0] } else { '' }
    Build-PostureResult -StartedAt $StartedAt -State $state -Reason $reasonToken -Scope $scope -Finding $finding.ToArray() -ArtifactPath $artifact.Path -QueryId $queryId.ToArray()
}

function Build-PreflightRow {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][bool]$Ok,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$Message,
        [string]$Remediation = ''
    )

    $row = [ordered]@{ id = $Id; ok = $Ok; kind = $Kind; message = $Message }
    if ($Remediation.Length -gt 0) { $row['remediation'] = $Remediation }
    [pscustomobject]$row
}

# The alert source is optional: its row always passes, and says what the run will do about alerts.
function Get-AlertSourceRow {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][pscustomobject]$Target)

    $row = {
        param([string]$Message, [string]$Remediation = '')
        Build-PreflightRow -Id 'alert-source' -Ok $true -Kind 'alert-source' -Message $Message -Remediation $Remediation
    }
    if ($Target.WorkspaceResourceId.Length -eq 0) {
        return (& $row 'No workspace is configured, so no alert will be read and coverage stays partial (alerts-not-connected).' 'Give stage 4 the resource id of the Log Analytics workspace (-WorkspaceResourceId).')
    }
    if (-not $Target.HasWindow) {
        return (& $row 'The context has no usable drill window, so no alert will be read and coverage stays partial (no-drill-window).' 'Give stage 4 the start and the end of the drill (-DrillStartUtc and -DrillEndUtc).')
    }
    try {
        $null = Invoke-ScanLogQuery -Context $Context -Query "$script:AlertTable | take 1" -Timespan 'P1D' -TableName $script:AlertTable
        & $row 'The SecurityAlert table of the workspace is readable: the alerts of the drill window will be read.'
    }
    catch {
        $failure = Get-PostureReadFailure -ErrorRecord $_
        if ($failure.Failure -ceq 'timeout') {
            & $row 'The module deadline passed before the SecurityAlert table was probed, so it is not known whether the alerts of the drill window can be read.' 'Run the preflight again with a later deadline.'
        }
        elseif ($failure.Failure -ceq 'table-missing' -or $failure.Failure -ceq 'invalid-argument') {
            & $row 'No alert source is connected (the workspace id is not a workspace, or SecurityAlert is not in it): no alert will be read and coverage stays partial (alerts-not-connected).' 'Onboard Microsoft Sentinel or the Defender connectors to the workspace, or accept the cap.'
        }
        else {
            & $row 'The SecurityAlert table could not be read, so the alerts of the drill window may be missing and coverage stays partial (alerts-unreadable).' 'Grant the identity Log Analytics Reader on the workspace.'
        }
    }
}

function Get-PosturePreflight {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][pscustomobject]$Target)

    if (-not $Target.Valid) {
        return (Build-PreflightRow -Id 'customer-config' -Ok $false -Kind 'customer-config' -Message $Target.Problem -Remediation 'Give the module the subscription id and the name of the twin resource group (stage 4: -SubscriptionId and -TwinRg).')
    }
    # The probe reads the twin group the way the run does. It asks for one row of one page: a group with more is not a problem.
    $probe = Read-PostureGraph -Context $Context -Target $Target -Query (Get-PostureQuery -Kind 'probe' -Target $Target) -PageSize 1 -MaxPages 1
    if (-not $probe.Ok) {
        $status = if ($probe.Status.Length -gt 0) { " (HTTP $($probe.Status))" } else { '' }
        switch ($probe.Failure) {
            'rbac' {
                return (Build-PreflightRow -Id 'rbac' -Ok $false -Kind 'rbac' -Message "The identity cannot read the twin resource group with Resource Graph$($status): it needs the built-in roles Reader and Security Reader on the twin resource group." -Remediation 'Ask an owner to assign Reader and Security Reader on the twin resource group (and Log Analytics Reader on the workspace for the alerts) to the identity that runs the scan.')
            }
            'timeout' { return (Build-PreflightRow -Id 'timeout' -Ok $false -Kind 'timeout' -Message 'The module deadline passed before the Resource Graph probe was sent.') }
            default { return (Build-PreflightRow -Id 'engine-error' -Ok $false -Kind 'engine-error' -Message "The Resource Graph probe failed$($status): $($probe.Detail)") }
        }
    }
    if ($probe.Truncated -and (Get-DeadlineSecond -Context $Context) -le 0) {
        return (Build-PreflightRow -Id 'timeout' -Ok $false -Kind 'timeout' -Message 'The module deadline passed before the Resource Graph probe was sent.')
    }
    Build-PreflightRow -Id 'rbac' -Ok $true -Kind 'rbac' -Message 'Resource Graph answers for the twin resource group.'
    Get-AlertSourceRow -Context $Context -Target $Target
}

$startedAt = [datetime]::UtcNow
try {
    $target = Get-PostureTarget -Context $Context
    if ($Preflight) { Get-PosturePreflight -Context $Context -Target $target }
    else { Invoke-PostureScan -Context $Context -Options $Options -Target $target -StartedAt $startedAt }
}
catch {
    Write-Warning ('defender-posture failed: ' + (ConvertTo-ScanRedactedMessage -Text $_.Exception.Message))
    if ($Preflight) { Build-PreflightRow -Id 'engine-error' -Ok $false -Kind 'engine-error' -Message 'The module failed before it could check its prerequisites.' }
    else { Build-PostureResult -StartedAt $startedAt -State 'unavailable' -Reason 'engine-error' }
}
