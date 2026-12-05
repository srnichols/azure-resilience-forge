#Requires -Version 7.4

<#
.SYNOPSIS
    The foundation that the libraries of the drill-lifecycle group share: the run id of a window, the name of a twin group, the protected-group rules,
    the one table of api-versions, the one reader of an instant text, the call context of the Azure calls and the lifecycle event that every job writes to standard output.

.DESCRIPTION
    Pure functions and no Azure call. The module imports no other module, so the runner image can carry it next to the schema it reads.

    Get-DrillRunId gives the one run id of a window: dr-<yyyyMMdd>-<8 lower-case hex digits of SHA-256(scheduleId + '|' + window start)>. The window start
    is the text yyyy-MM-ddTHH:mm:ssZ (UTC, invariant culture, whole seconds); a DateTime is accepted only when it is of kind Utc and has no
    fraction of a second, and any other text or type is refused. Every component (dispatcher, runner) calls this one function.

    Get-DrillTwinGroupName, Get-DrillTwinGroupPrefix, Get-ProtectedResourceGroups and Test-ResourceGroupProtected keep the names that Invoke-TtlCleanup.ps1
    refuses to delete and the prefixes it accepts. That script is not in this repository yet: the lists are copies of its reject list and its prefixes, and a test that reads both out of it with the
    syntax tree and fails when this module drifts comes with it. A group name that cannot be classified (an invisible character, a wildcard, a path, more than 90
    characters) is protected, never deletable.

    Get-DrillApiVersion is the only place in this group where an api-version is spelled (the api-version rule of the common checks of the tests fails on any other).

    ConvertTo-TagInstantText is the one reader of an instant that a tag or a query row carries (the scheduler, the sweeper and the cost line call it). It gives the text yyyy-MM-ddTHH:mm:ssZ for
    that text and for a DateTime of kind Utc and whole seconds (what ConvertFrom-Json makes of it), and $null for every other value; it never throws and reads no clock.

    New-DrillCallContext builds the -Context that every Azure call of this group passes to the pinned wrappers.

    New-LifecycleEvent builds one line of JSON, checks it against src/scripts/dr-pipeline/schema/lifecycle-event.schema.json (Test-Json) and returns it.
    The first three members are schema, type and severity. Strings are cut at 256 characters (never in the middle of a surrogate pair), a token-shaped
    text (a bearer token, a JWT, a sig= or token= parameter) is replaced by [redacted] before the cut, and a line of 2,048 bytes or more is refused and
    never cut to fit. Write-LifecycleEvent writes exactly one such line to a sink (standard output by default) and nothing to the success stream.

    Typed errors, each an ErrorRecord whose id is the name and whose exception has a Reason; none repeats the refused value in its message:

        DrillRunIdInvalid        Reason schedule-id, window-not-utc, window-not-whole-seconds, window-text, window-type, run-id
        DrillLifecycleInvalid    Reason protected-name, deadline-kind, subscription-id, workspace-id
        DrillApiVersionUnknown   Reason unknown-name
        LifecycleEventInvalid    Reason unknown-type, invalid-severity, reserved-field, invalid-field-name, unsupported-value, schema, twin-group-mismatch
        LifecycleEventTooLarge   Reason too-large
        LifecycleSchemaUnusable  Reason schema-unusable (Test-Json answers True for every document when its schema cannot be parsed, so the schema is
                                 tried on a document that it must refuse before the first event is judged)

    Every compare of an identity is ordinal or an anchored case-sensitive expression with \z, so a character that only looks like another (a zero-width
    space, a soft hyphen, the Kelvin sign) never passes for it. The module is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if (-not ('DrillLifecycleError' -as [type])) {
    Add-Type -TypeDefinition @'
public class DrillLifecycleError : System.Exception {
    public string Reason { get; private set; }
    public DrillLifecycleError(string reason, string message) : base(message) { Reason = reason; }
}
'@
}

# ---- constants ----
$script:EventSchemaName = 'forge.lifecycle/1'
$script:MaxEventBytes = 2048
$script:MaxStringLength = 256
$script:MaxValueDepth = 4
$script:RunIdPattern = '^dr-[0-9]{8}-[0-9a-f]{8}\z'
$script:ScheduleIdPattern = '^[A-Za-z0-9][A-Za-z0-9._-]{0,79}\z'
$script:WindowTextPattern = '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z'
$script:WindowFormat = 'yyyy-MM-dd\THH:mm:ss\Z'
$script:GroupNamePattern = '^[A-Za-z0-9_().-]{1,90}\z'
$script:ProtectedEntryPattern = '^[A-Za-z0-9_().-]{1,90}\*?\z'
$script:GuidPattern = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z'
$script:WorkspaceIdPattern = '^/subscriptions/[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}/resourceGroups/[A-Za-z0-9_().-]{1,90}/providers/Microsoft\.OperationalInsights/workspaces/[A-Za-z0-9-]{4,63}\z'
$script:EnvelopeName = @('schema', 'type', 'severity')
$script:EnvelopeSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$script:EnvelopeName, [System.StringComparer]::Ordinal)

# The names that Invoke-TtlCleanup.ps1 refuses to delete (an exact name, or a prefix that ends in a single *) and the prefixes that it accepts.
$script:ProtectedDefault = @(
    'rg-forge-dev-001'
    'rg-forge-cell-*'
    'rg-forge-hub-*'
    'rg-forge-platform-*'
    'rg-forge-connectivity-*'
    'rg-forge-identity-*'
    'rg-forge-management-*'
    'rg-forge-security-*'
)
$script:TwinPrefix = @('rg-forge-vtwin-', 'rg-forge-dt-')

# The one table of api-versions: every Azure call of this group reads its version from here (actionGroups and scheduledQueryRules use the versions that Learn documents for the
# List By Resource Group operation). A version that a service refuses is changed here and nowhere else.
$script:ApiVersion = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:ApiVersion['jobs'] = '2026-07-01'
$script:ApiVersion['computeUsages'] = '2026-04-01'
$script:ApiVersion['costQuery'] = '2026-06-01'
$script:ApiVersion['costQueryPrevious'] = '2025-03-01'
$script:ApiVersion['budgets'] = '2026-06-01'
$script:ApiVersion['actionGroups'] = '2021-09-01'
$script:ApiVersion['scheduledQueryRules'] = '2021-08-01'
$script:ApiVersion['tags'] = '2021-04-01'
$script:ApiVersion['resourceList'] = '2021-04-01'
$script:ApiVersion['recoveryServicesItems'] = '2026-10-01'
$script:ApiVersion['dataProtectionInstances'] = '2026-07-01'
$script:ApiVersion['providerOperations'] = '2022-04-01'
$script:ApiVersion['deploymentStacks'] = '2025-07-01'
$script:ApiVersion['providers'] = '2021-04-01'
$script:ApiVersion['roleDefinitions'] = '2022-04-01'
$script:ApiVersion['roleAssignments'] = '2022-04-01'
# The version that the helper ScanQuery.psm1 uses for its own read of a Log Analytics workspace;
# keep it equal to the constant of the helper (the test that compares the two is not in this repository yet).
$script:ApiVersion['workspaceRead'] = '2026-03-01'
# The read of one resource group (Learn, Resource Groups - Get: its location, its tags and its provisioning state).
# It is the version of the other Microsoft.Resources operations of this table.
$script:ApiVersion['resourceGroups'] = '2021-04-01'

# Token-shaped text that never reaches a log line. Case-insensitive without the culture, so that a Turkish dotted capital I changes nothing.
$script:TokenRule = @(
    [regex]::new('eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    [regex]::new('\bBearer\s+[A-Za-z0-9._~+/=-]{20,}', ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant))
    [regex]::new('\b(?:sig|signature|token|access_token|refresh_token|id_token|client_secret|secret|password|pwd|accountkey|sharedaccesskey|sharedaccesssignature|apikey|api-key|key)=[^&\s"'']+', ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant))
)

# The schema is read once. The event types and the order of the members of each type come from it, so the module and the file cannot disagree.
$script:SchemaPath = Join-Path $PSScriptRoot '..' 'schema' 'lifecycle-event.schema.json'
if (-not (Test-Path -LiteralPath $script:SchemaPath -PathType Leaf)) {
    throw [System.IO.FileNotFoundException]::new('The lifecycle event schema is missing: it is read from schema/lifecycle-event.schema.json next to the lib folder.', $script:SchemaPath)
}
$script:SchemaText = [System.IO.File]::ReadAllText($script:SchemaPath)
$script:SchemaReady = $false
$script:EventType = @()
$script:EventTypeSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
$script:SeveritySet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
$script:EventFieldOrder = [System.Collections.Generic.Dictionary[string, string[]]]::new([System.StringComparer]::Ordinal)
& {
    $document = ConvertFrom-Json -InputObject $script:SchemaText
    $script:EventType = @($document.properties.type.enum | ForEach-Object { [string]$_ })
    foreach ($name in $script:EventType) { $null = $script:EventTypeSet.Add($name) }
    foreach ($name in @($document.properties.severity.enum | ForEach-Object { [string]$_ })) { $null = $script:SeveritySet.Add($name) }
    foreach ($branch in @($document.allOf)) {
        $branchType = [string]$branch.if.properties.type.const
        $order = @()
        $thenProperty = $branch.then.PSObject.Properties['properties']
        if ($null -ne $thenProperty) {
            $order = @($thenProperty.Value.PSObject.Properties.Name | Where-Object { -not $script:EnvelopeSet.Contains($_) })
        }
        $script:EventFieldOrder[$branchType] = [string[]]$order
    }
}

function New-DrillLifecycleError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Message
    )

    $exception = [DrillLifecycleError]::new($Reason, $Message)
    [System.Management.Automation.ErrorRecord]::new($exception, $Id, [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
}

# ---- run id and twin group ----

function ConvertTo-WindowInstant {
    <#
    .SYNOPSIS
        The window start as a UTC DateTime of whole seconds, from a DateTime of kind Utc or from the text yyyy-MM-ddTHH:mm:ssZ; anything else is refused.
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) {
        if ($Value.Kind -ne [System.DateTimeKind]::Utc) {
            throw (New-DrillLifecycleError -Id 'DrillRunIdInvalid' -Reason 'window-not-utc' -Message 'The window start must be UTC: a DateTime of kind Utc or the text yyyy-MM-ddTHH:mm:ssZ.')
        }
        if (($Value.Ticks % [System.TimeSpan]::TicksPerSecond) -ne 0) {
            throw (New-DrillLifecycleError -Id 'DrillRunIdInvalid' -Reason 'window-not-whole-seconds' -Message 'The window start must be a whole number of seconds.')
        }
        return $Value
    }
    if ($Value -is [string]) {
        $parsed = [datetime]::MinValue
        $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        if ($Value -cnotmatch $script:WindowTextPattern -or
            -not [datetime]::TryParseExact($Value, $script:WindowFormat, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) {
            throw (New-DrillLifecycleError -Id 'DrillRunIdInvalid' -Reason 'window-text' -Message 'The window start text must be exactly yyyy-MM-ddTHH:mm:ssZ, a real UTC date and time, with nothing before or after it.')
        }
        return $parsed
    }
    throw (New-DrillLifecycleError -Id 'DrillRunIdInvalid' -Reason 'window-type' -Message 'The window start must be a DateTime of kind Utc or the text yyyy-MM-ddTHH:mm:ssZ.')
}

function ConvertTo-TagInstantText {
    <#
    .SYNOPSIS
        An instant that a tag or a query row carries, as the text yyyy-MM-ddTHH:mm:ssZ; $null when the value is not one.

    .DESCRIPTION
        The one place that reads such an instant (the scheduler, the sweeper and the cost line call it). A text of the form yyyy-MM-ddTHH:mm:ssZ (UTC, whole seconds, a real calendar instant,
        nothing before or after it) comes back as the same text, and a DateTime of kind Utc and whole seconds comes back written in that form with the invariant
        culture. Every other value gives $null: a DateTime of kind Local or Unspecified, a DateTimeOffset, a text with an offset or a fraction of a second, a lower-case
        t or z, white space around the text, a date that does not exist (2026-02-30, 24:00:00), a number, a boolean, a hashtable, $null and the empty text. It never
        throws, gives exactly one object for each call and reads no clock: whether the instant is past is for the caller to say.

        Why a DateTime is read at all: Invoke-ScanAzRest, Invoke-ScanAzGraph and Invoke-ScanLogQuery return ConvertFrom-Json output. On pwsh 7.4 and later
        ConvertFrom-Json turns a text that ends in Z into a DateTime of kind Utc, and a text with an offset into a DateTime of kind Local, shifted to the zone of the
        machine (Invoke-TtlCleanup.ps1 and ScanQuery.psm1 describe the same trap). A reader that only matches texts calls every real expiry malformed; a reader that takes
        any DateTime lets a malformed tag pass, because a Local value has lost the offset that it was written with. So only kind Utc is read, and a fraction of a second
        is refused as it is in a text. A DateTime does not remember its spelling: a text that ConvertFrom-Json has already folded into whole seconds, such as
        2026-11-10T09:00:00.0000000Z, cannot be told from the plain one.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()][object]$Value)

    try {
        $instant = ConvertTo-WindowInstant -Value $Value
        return $instant.ToString($script:WindowFormat, [System.Globalization.CultureInfo]::InvariantCulture)
    }
    catch {
        # The function is total: a value that cannot be read, and a failure that nobody foresaw, both read as "not an instant".
        return $null
    }
}

function Get-DrillRunId {
    <#
    .SYNOPSIS
        The run id of one window of one schedule: dr-<yyyyMMdd>-<8 hex digits>, the same on every call and in every component.

    .DESCRIPTION
        The hash input is the schedule id, a vertical bar and the window start written yyyy-MM-ddTHH:mm:ssZ; the vector is
        weekly-validation at 2026-10-25T02:00:00Z, which gives dr-20261025-62a956fd. -ScheduleId is 1 to 80 characters of letters, digits, dots,
        underscores and hyphens and starts with a letter or a digit. The day of the id is the UTC day of the window, written with the invariant culture.
        The result passes New-DrillRunId, Assert-OrchestratedRunId and the strict run id check ^dr-[0-9]{8}-[0-9a-f]{8}\z.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$ScheduleId,
        [Parameter(Mandatory)][AllowNull()][object]$WindowStartUtc
    )

    if ($ScheduleId -cnotmatch $script:ScheduleIdPattern) {
        throw (New-DrillLifecycleError -Id 'DrillRunIdInvalid' -Reason 'schedule-id' -Message 'The schedule id must be 1 to 80 characters of letters, digits, dots, underscores and hyphens, starting with a letter or a digit.')
    }
    $instant = ConvertTo-WindowInstant -Value $WindowStartUtc
    $invariant = [System.Globalization.CultureInfo]::InvariantCulture
    $windowText = $instant.ToString($script:WindowFormat, $invariant)
    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($ScheduleId + '|' + $windowText))
    $hex = [System.Convert]::ToHexString($hash).ToLowerInvariant()
    'dr-' + $instant.ToString('yyyyMMdd', $invariant) + '-' + $hex.Substring(0, 8)
}

function Get-DrillTwinGroupName {
    <#
    .SYNOPSIS
        The name of the twin group of a run: rg-forge-dt-<RunId>. The run id must be a drill run id (dr-<8 digits>-<8 lower-case hex digits>, nothing after it).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$RunId)

    if ($RunId -cnotmatch $script:RunIdPattern) {
        throw (New-DrillLifecycleError -Id 'DrillRunIdInvalid' -Reason 'run-id' -Message 'The run id must be dr-<8 digits>-<8 lower-case hex digits> with nothing after it.')
    }
    $script:TwinPrefix[1] + $RunId
}

function Get-DrillTwinGroupPrefix {
    <#
    .SYNOPSIS
        The prefixes of the names that Invoke-TtlCleanup.ps1 accepts as a twin group, in its order: rg-forge-vtwin- and rg-forge-dt-.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    $script:TwinPrefix
}

# ---- protected groups ----

function Get-ProtectedResourceGroups {
    <#
    .SYNOPSIS
        The protected resource group names: the reject list of Invoke-TtlCleanup.ps1, then the names of -Additional (an exact name, or a prefix that ends in
        a single star), each once without regard to letter case.

    .DESCRIPTION
        An additional entry is 1 to 90 characters of letters, digits and _ ( ) . - with at most one star at the end. Anything else is refused with
        DrillLifecycleInvalid (Reason protected-name): a pattern that this module cannot read must never shrink the protection.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is part of the interface of the module, and it lists a set of groups.')]
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][string[]]$Additional = @())

    $list = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $script:ProtectedDefault) { $list.Add($entry) }
    foreach ($entry in $Additional) {
        if ($null -eq $entry -or $entry -cnotmatch $script:ProtectedEntryPattern) {
            throw (New-DrillLifecycleError -Id 'DrillLifecycleInvalid' -Reason 'protected-name' -Message 'A protected group entry is 1 to 90 characters of letters, digits and _ ( ) . - with at most one star at the end.')
        }
        $present = $false
        foreach ($existing in $list) { if ([string]::Equals($existing, $entry, [System.StringComparison]::OrdinalIgnoreCase)) { $present = $true } }
        if (-not $present) { $list.Add($entry) }
    }
    $list.ToArray()
}

function Test-ResourceGroupProtected {
    <#
    .SYNOPSIS
        Whether a resource group name is protected: it is a name of the list (an exact name or a prefix), in any letter case, or it cannot be classified.

    .DESCRIPTION
        The compare is ordinal and ignores letter case without the culture. A name that is empty, longer than 90 characters or holds anything but letters,
        digits and _ ( ) . - (an invisible character, a space, a wildcard, a slash, a line feed) is protected: it fails closed.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Name,
        [AllowNull()][string[]]$Additional = @()
    )

    if ($Name -cnotmatch $script:GroupNamePattern) { return $true }
    foreach ($entry in @(Get-ProtectedResourceGroups -Additional $Additional)) {
        if ($entry.EndsWith('*', [System.StringComparison]::Ordinal)) {
            if ($Name.StartsWith($entry.Substring(0, $entry.Length - 1), [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
        elseif ([string]::Equals($Name, $entry, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

# ---- api versions and the call context ----

function Get-DrillApiVersion {
    <#
    .SYNOPSIS
        The api-version of a named Azure surface. The only place in this group where an api-version is spelled.

    .DESCRIPTION
        The name is looked up exactly (letter case included); a name that is not in the table is refused with DrillApiVersionUnknown.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Name)

    $value = $null
    if (-not $script:ApiVersion.TryGetValue($Name, [ref]$value)) {
        throw (New-DrillLifecycleError -Id 'DrillApiVersionUnknown' -Reason 'unknown-name' -Message 'There is no api-version of that name in the table of DrillLifecycle.Common.')
    }
    $value
}

function Get-DrillApiVersionName {
    <#
    .SYNOPSIS
        The names that Get-DrillApiVersion knows, in the order of the table.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    [string[]]$script:ApiVersion.Keys
}

function New-DrillCallContext {
    <#
    .SYNOPSIS
        The -Context that every Azure call of this group passes to Invoke-ScanAzRest, Invoke-ScanAzGraph and Invoke-ScanLogQuery.

    .DESCRIPTION
        A custom object with the members DeadlineUtc (a DateTime of kind Utc: a local one is converted and one of unspecified kind is refused, because
        it could be read hours off), SubscriptionId and WorkspaceResourceId (the empty text for one that is not given). The subscription id is a GUID and
        the workspace id the Azure resource id of a Log Analytics workspace; anything else is refused with DrillLifecycleInvalid.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$DeadlineUtc,
        [AllowNull()][AllowEmptyString()][string]$SubscriptionId = '',
        [AllowNull()][AllowEmptyString()][string]$WorkspaceResourceId = ''
    )

    switch ($DeadlineUtc.Kind) {
        ([System.DateTimeKind]::Utc) { $deadline = $DeadlineUtc }
        ([System.DateTimeKind]::Local) { $deadline = $DeadlineUtc.ToUniversalTime() }
        default { throw (New-DrillLifecycleError -Id 'DrillLifecycleInvalid' -Reason 'deadline-kind' -Message 'The deadline must be UTC or local; one of unspecified kind could be read hours off.') }
    }
    if ($SubscriptionId.Length -gt 0 -and $SubscriptionId -cnotmatch $script:GuidPattern) {
        throw (New-DrillLifecycleError -Id 'DrillLifecycleInvalid' -Reason 'subscription-id' -Message 'The subscription id must be a GUID.')
    }
    if ($WorkspaceResourceId.Length -gt 0 -and
        -not [regex]::IsMatch($WorkspaceResourceId, $script:WorkspaceIdPattern, ([System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant))) {
        throw (New-DrillLifecycleError -Id 'DrillLifecycleInvalid' -Reason 'workspace-id' -Message 'The workspace id must be the resource id of a Log Analytics workspace.')
    }
    [pscustomobject][ordered]@{
        DeadlineUtc         = $deadline
        SubscriptionId      = $SubscriptionId
        WorkspaceResourceId = $WorkspaceResourceId
    }
}

# ---- lifecycle events ----

function Get-LifecycleEventType {
    <#
    .SYNOPSIS
        The event types of the schema, in its order.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    $script:EventType
}

function Get-LifecycleEventMarker {
    <#
    .SYNOPSIS
        The text that every lifecycle line starts with: {"schema":"forge.lifecycle/1". The alert queries select on it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    '{"schema":"' + $script:EventSchemaName + '"'
}

function Assert-LifecycleSchemaUsable {
    # Test-Json answers True for every document when its schema cannot be parsed and the error is silenced, so the schema is tried once on a document that
    # it must refuse and on one that it must accept before an event is judged by it.
    [CmdletBinding()]
    param()

    if ($script:SchemaReady) { return }
    $usable = $false
    try {
        $refused = Test-Json -Json '{}' -Schema $script:SchemaText -ErrorAction SilentlyContinue
        $accepted = Test-Json -Json ('{"schema":"' + $script:EventSchemaName + '","type":"schedule.tick","severity":"info"}') -Schema $script:SchemaText -ErrorAction SilentlyContinue
        $usable = ($refused -eq $false) -and ($accepted -eq $true)
    }
    catch {
        $usable = $false
    }
    if (-not $usable) {
        throw (New-DrillLifecycleError -Id 'LifecycleSchemaUnusable' -Reason 'schema-unusable' -Message 'The lifecycle event schema cannot judge a document: it did not refuse an empty object or did not accept a minimal event.')
    }
    $script:SchemaReady = $true
}

function ConvertTo-LifecycleText {
    # A string with token-shaped text replaced by [redacted] and then cut at 256 characters, never between the two halves of a surrogate pair.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $result = $Text
    foreach ($rule in $script:TokenRule) { $result = $rule.Replace($result, '[redacted]') }
    if ($result.Length -gt $script:MaxStringLength) {
        $cut = $script:MaxStringLength
        if ([char]::IsHighSurrogate($result[$cut - 1])) { $cut-- }
        $result = $result.Substring(0, $cut)
    }
    $result
}

function ConvertTo-LifecycleValue {
    # A value of a field as JSON-ready data: a string redacted and cut, a number, a boolean, $null, an object of members or a list. Anything else is refused.
    [CmdletBinding()]
    param([AllowNull()][object]$Value, [int]$Depth = 0)

    $unsupported = { throw (New-DrillLifecycleError -Id 'LifecycleEventInvalid' -Reason 'unsupported-value' -Message 'A field holds a value that is not a string, a number, a boolean, null, a list or an object of those.') }
    if ($Depth -gt $script:MaxValueDepth) { & $unsupported }
    if ($null -eq $Value) { return $null }
    if ($Value -is [string]) { return (ConvertTo-LifecycleText -Text $Value) }
    if ($Value -is [bool]) { return $Value }
    if ($Value -is [decimal]) { return $Value }
    if ($Value -is [System.ValueType] -and $Value.GetType().IsPrimitive -and $Value -isnot [char]) {
        if (($Value -is [double] -or $Value -is [float]) -and -not [double]::IsFinite([double]$Value)) { & $unsupported }
        return $Value
    }
    if ($Value -is [System.Collections.IDictionary] -or $Value -is [System.Management.Automation.PSCustomObject]) {
        $members = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        $pairs = if ($Value -is [System.Collections.IDictionary]) { @($Value.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Key = $_.Key; Value = $_.Value } }) }
        else { @($Value.PSObject.Properties | ForEach-Object { [pscustomobject]@{ Key = $_.Name; Value = $_.Value } }) }
        foreach ($pair in $pairs) {
            if ($pair.Key -isnot [string]) {
                throw (New-DrillLifecycleError -Id 'LifecycleEventInvalid' -Reason 'invalid-field-name' -Message 'A member name of a field must be a string.')
            }
            $members[[string]$pair.Key] = ConvertTo-LifecycleValue -Value $pair.Value -Depth ($Depth + 1)
        }
        [string[]]$names = @($members.Keys)
        [System.Array]::Sort($names, [System.StringComparer]::Ordinal)
        $sorted = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($name in $names) { $sorted[$name] = $members[$name] }
        return $sorted
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) { $items.Add((ConvertTo-LifecycleValue -Value $item -Depth ($Depth + 1))) }
        return , $items.ToArray()
    }
    & $unsupported
}

function New-LifecycleEvent {
    <#
    .SYNOPSIS
        One lifecycle event as one line of JSON (see the module help for the rules).

    .DESCRIPTION
        -Type is one of the event types of the schema and -Severity info, warning or high (default info), both compared exactly. -Field holds the members of
        the type: a dictionary, or nothing. A member named schema, type or severity is refused (the envelope owns it). The members of the schema come first in
        the order of the schema, then any other in ordinal order. The line is checked against the schema file with Test-Json, and for drill.started the
        twin group must equal Get-DrillTwinGroupName of the run id.

    .OUTPUTS
        The line, a string without a line break.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Type,
        [AllowNull()][AllowEmptyString()][string]$Severity = 'info',
        [AllowNull()][System.Collections.IDictionary]$Field
    )

    if (-not $script:EventTypeSet.Contains($Type)) {
        throw (New-DrillLifecycleError -Id 'LifecycleEventInvalid' -Reason 'unknown-type' -Message 'The event type is not one of the types of the lifecycle event schema.')
    }
    if (-not $script:SeveritySet.Contains($Severity)) {
        throw (New-DrillLifecycleError -Id 'LifecycleEventInvalid' -Reason 'invalid-severity' -Message 'The severity must be exactly info, warning or high.')
    }

    $members = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    if ($null -ne $Field) {
        foreach ($entry in $Field.GetEnumerator()) {
            if ($entry.Key -isnot [string]) {
                throw (New-DrillLifecycleError -Id 'LifecycleEventInvalid' -Reason 'invalid-field-name' -Message 'A member name must be a string.')
            }
            if ($script:EnvelopeSet.Contains([string]$entry.Key)) {
                throw (New-DrillLifecycleError -Id 'LifecycleEventInvalid' -Reason 'reserved-field' -Message 'The members schema, type and severity belong to the envelope and cannot be given as fields.')
            }
            $members[[string]$entry.Key] = ConvertTo-LifecycleValue -Value $entry.Value
        }
    }

    $line = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
    $line['schema'] = $script:EventSchemaName
    $line['type'] = $Type
    $line['severity'] = $Severity
    $known = $script:EventFieldOrder[$Type]
    $knownSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$known, [System.StringComparer]::Ordinal)
    foreach ($name in $known) { if ($members.ContainsKey($name)) { $line[$name] = $members[$name] } }
    [string[]]$rest = @($members.Keys | Where-Object { -not $knownSet.Contains($_) })
    [System.Array]::Sort($rest, [System.StringComparer]::Ordinal)
    foreach ($name in $rest) { $line[$name] = $members[$name] }

    $json = ConvertTo-Json -InputObject $line -Compress -Depth 8
    if ([System.Text.Encoding]::UTF8.GetByteCount($json) -ge $script:MaxEventBytes) {
        throw (New-DrillLifecycleError -Id 'LifecycleEventTooLarge' -Reason 'too-large' -Message 'The event is 2,048 bytes or more. It is never cut to fit: give it fewer or shorter members.')
    }

    Assert-LifecycleSchemaUsable
    $valid = Test-Json -Json $json -Schema $script:SchemaText -ErrorAction SilentlyContinue
    if ($valid -ne $true) {
        throw (New-DrillLifecycleError -Id 'LifecycleEventInvalid' -Reason 'schema' -Message 'The event does not match lifecycle-event.schema.json.')
    }
    if ([string]::Equals($Type, 'drill.started', [System.StringComparison]::Ordinal)) {
        $expected = Get-DrillTwinGroupName -RunId ([string]$members['runId'])
        if (-not [string]::Equals([string]$members['twinResourceGroup'], $expected, [System.StringComparison]::Ordinal)) {
            throw (New-DrillLifecycleError -Id 'LifecycleEventInvalid' -Reason 'twin-group-mismatch' -Message 'The twin group of a drill.started record must be rg-forge-dt- followed by its run id.')
        }
    }
    $json
}

function Write-LifecycleEvent {
    <#
    .SYNOPSIS
        Writes one lifecycle event as exactly one line to -Sink (standard output by default) and nothing to the success stream.

    .DESCRIPTION
        The event is built and checked by New-LifecycleEvent first, so an invalid event calls no sink and writes nothing. A value that the sink returns is
        dropped, so that the success stream stays empty.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Type,
        [AllowNull()][AllowEmptyString()][string]$Severity = 'info',
        [AllowNull()][System.Collections.IDictionary]$Field,
        [scriptblock]$Sink
    )

    $line = New-LifecycleEvent -Type $Type -Severity $Severity -Field $Field
    if ($null -ne $Sink) { $null = & $Sink $line }
    else { [System.Console]::Out.WriteLine($line) }
}

Export-ModuleMember -Function Get-DrillRunId, Get-DrillTwinGroupName, Get-DrillTwinGroupPrefix, Get-ProtectedResourceGroups, Test-ResourceGroupProtected,
    Get-DrillApiVersion, Get-DrillApiVersionName, ConvertTo-TagInstantText, New-DrillCallContext, Get-LifecycleEventType, Get-LifecycleEventMarker, New-LifecycleEvent, Write-LifecycleEvent
