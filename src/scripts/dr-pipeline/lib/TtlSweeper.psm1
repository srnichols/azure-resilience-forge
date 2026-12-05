#Requires -Version 7.4

<#
.SYNOPSIS
    The TTL sweeper of the drill-lifecycle group: it finds drill resources whose run proof has expired and removes them, in report mode by default, and it sends no
    delete of its own.

.DESCRIPTION
    A thing is a candidate only with run proof: a drillId that is -cmatch ^dr-[0-9]{8}-[0-9a-f]{8}\z, a forge-expires-utc that is the one strict
    instant text yyyy-MM-ddTHH:mm:ssZ (read by ConvertTo-TagInstantText of DrillLifecycle.Common), older than now minus the selection grace of
    15 minutes (every writer of forge-expires-utc sizes its time to live around it), and not earlier than the day before the date in the run id (what
    Invoke-TtlCleanup.ps1 checks again in its sweeper form); a group that is not protected; and an ARM Tags read made immediately before the action that
    still shows the same two values. A role assignment carries no tag: its description must be exactly drillId=<run id> and its run must have an expired tagged anchor.
    A run whose marker group says running (forge-run-state, with forge-claimed-utc and maxRunMinutes) is never a candidate.

    Tier 1 is a whole twin group (rg-forge-vtwin-* or rg-forge-dt-*) that carries both tags; it goes through Invoke-TtlCleanup.ps1, only after Get-GroupChildGuard
    passed. Tier 2 is every other candidate: one ref {kind, resourceId, createdByRunId} for each, handed to Invoke-RestoreCleanup with the context that
    ConvertTo-CleanupContext rebuilds from the run's drill.started record. A type that is not in the five-row type table is a leftover (no-handler) and is never deleted.
    This module holds no DELETE of its own: the only deleting calls are Invoke-RestoreCleanup and the child script (a test scans the source).

    Exported: Get-SweepTagVerdict, Get-SweepCandidates, Get-SweepPlan, Get-GroupChildGuard, Get-SweeperNeverSweepType, Get-SweeperTypeTable, Get-RunContextRecord,
    Test-RunContextRecord, ConvertTo-CleanupContext, ConvertTo-SweepFailure, Test-OrphanGate, Invoke-TtlSweepRun, Get-SweepEventMember, Get-SweepTagCoverage.

    Typed refusals are ErrorRecords whose id is the name; none repeats a refused value.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'DrillLifecycle.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanQuery.psm1')
Import-Module (Join-Path $PSScriptRoot 'DrPipeline.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageOrchestrator.psm1')
Import-Module (Join-Path $PSScriptRoot 'RestoreProvider.psm1')
Import-Module (Join-Path $PSScriptRoot 'ForgeRunTag.psm1')

# ---- constants (each one is pinned by a test) ----

# The grace is one rule in two places (here and in every writer of forge-expires-utc). Never change it alone.
$script:SelectionGraceMinutes = 15
$script:RunDateToleranceDays = 1
$script:DefaultMaxRunMinutes = 300
$script:DefaultMaxDeletions = 25
$script:ChildScriptTimeoutSeconds = 1800
$script:ThrottleRetries = 3
$script:RetryDelaySeconds = 2
$script:MaxListPages = 500
$script:RunIdPattern = '^dr-[0-9]{8}-[0-9a-f]{8}\z'
$script:TokenPattern = '^[a-z][a-z0-9-]{0,63}\z'
$script:GroupNamePattern = '^[A-Za-z0-9_().-]{1,90}\z'
$script:GuidPattern = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z'
$script:InstantFormat = 'yyyy-MM-dd\THH:mm:ss\Z'
$script:ArmHost = 'management.azure.com'
$script:ConsoleTable = 'ContainerAppConsoleLogs_CL'
$script:RunContextTimespan = 'P30D'
$script:GroupType = 'microsoft.resources/subscriptions/resourcegroups'
$script:RoleAssignmentType = 'microsoft.authorization/roleassignments'
$script:StackType = 'microsoft.resources/deploymentstacks'

# The cleanup executor offers no way to map an ARM type to a kind: five rows.
$script:TypeTable = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$script:TypeTable['Microsoft.Storage/storageAccounts'] = 'storage-account'
$script:TypeTable['Microsoft.Network/privateEndpoints'] = 'private-endpoint'
$script:TypeTable['Microsoft.Network/privateDnsZones'] = 'private-dns-zone'
$script:TypeTable['Microsoft.Authorization/roleAssignments'] = 'role-assignment'
$script:TypeTable['Microsoft.Resources/deploymentStacks'] = 'twin-stack'

# A child of a twin group that makes the whole group a leftover (child-conflict), by type; a vault is refused when it holds protected items or its items cannot be read,
# a workspace when it does not carry this run's drillId (see Get-GroupChildGuard). A named constant, pinned by a test, so that the list cannot shrink silently.
$script:NeverSweepType = @(
    'Microsoft.RecoveryServices/vaults'
    'Microsoft.DataProtection/backupVaults'
    'Microsoft.KeyVault/vaults'
    'Microsoft.KeyVault/managedHSMs'
    'Microsoft.ConfidentialLedger/ledgers'
    'Microsoft.ConfidentialLedger/managedCCFs'
    'Microsoft.OperationalInsights/workspaces'
)
$script:AlwaysRefusedType = @('Microsoft.KeyVault/vaults', 'Microsoft.KeyVault/managedHSMs', 'Microsoft.ConfidentialLedger/ledgers', 'Microsoft.ConfidentialLedger/managedCCFs')
$script:RecoveryVaultType = 'Microsoft.RecoveryServices/vaults'
$script:BackupVaultType = 'Microsoft.DataProtection/backupVaults'
$script:WorkspaceType = 'Microsoft.OperationalInsights/workspaces'

# The members that each producer writes beyond the envelope: the alert queries read type, severity, reason and runId only.
$script:EventMember = @{
    'sweep.completed' = @('mode', 'candidates', 'deleted', 'skipped', 'failed', 'leftovers', 'truncated')
    'sweep.leftover'  = @('reason', 'runId', 'kind')
    'sweep.refused'   = @('reason', 'cap', 'planned')
}
$script:EventSchemaText = $null
$script:EventSchemaReady = $false

$script:SkipReason = @('unexpired', 'no-expiry-tag', 'bad-expiry', 'no-drill-id', 'bad-drill-id', 'legacy-tags', 'protected-group', 'reconfirm-failed', 'source-cell-group', 'no-expiry-anchor', 'run-active')
$script:ActionName = @('would-delete', 'deleted', 'skipped', 'failed', 'leftover', 'covered-by-group', 'parent-deleted')

# ---- small readers ----

function Get-SweepMember {
    # A member of a dictionary or an object by name, without regard to letter case; $null when it is not there.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) {
            if ([string]::Equals([string]$key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $InputObject[$key] }
        }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function Get-SweepList {
    # The items of a list member as an array that is never $null (the pipeline would turn an empty list into $null and a list of one into the item).
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return , [object[]]@() }
    if ($Value -is [string] -or $Value -isnot [System.Collections.IEnumerable]) { return , [object[]]@($Value) }
    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Value) { $items.Add($item) }
    , $items.ToArray()
}

function ConvertTo-SweepTagMap {
    # The tags of a Graph row, an ARM answer or a Tags API answer as a dictionary that ignores the letter case of a name (Azure does) and compares values exactly.
    # $null when two names differ only by letter case: that is ambiguous and never read.
    [CmdletBinding()]
    param([AllowNull()][object]$Tag)

    $map = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($null -eq $Tag) { return , $map }
    if ($Tag -is [System.Collections.IDictionary]) {
        foreach ($item in $Tag.GetEnumerator()) { if (-not $map.TryAdd([string]$item.Key, $item.Value)) { return $null } }
        return , $map
    }
    if ($Tag -is [System.Management.Automation.PSCustomObject]) {
        # The property set of a PSCustomObject ignores letter case (ConvertFrom-Json and Add-Member refuse a second name that differs only by case), so no two names can collide here.
        foreach ($property in $Tag.PSObject.Properties) { $map[[string]$property.Name] = $property.Value }
        return , $map
    }
    $null
}

function ConvertFrom-SweepInstantText {
    # The strict instant text as a UTC DateTime; $null for anything else. Invariant culture: no calendar of the machine changes the date.
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return $null }
    $parsed = [datetime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParseExact($Text, $script:InstantFormat, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $parsed }
    $null
}

function ConvertFrom-SweepRunDate {
    # 00:00 UTC of the day in a run id (dr-yyyyMMdd-xxxxxxxx), or $null when the eight digits are not a real date.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$RunId)

    $parsed = [datetime]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParseExact($RunId.Substring(3, 8), 'yyyyMMdd', [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $parsed }
    $null
}

function Test-SweepGroupName {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Name)

    $Name -cmatch $script:GroupNamePattern
}

function Test-SweepSubscriptionId {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Value)

    $Value -cmatch $script:GuidPattern
}

function Test-SweepOrdinal {
    # Equal as text, ordinal, ignoring letter case (a group name or a resource id: Azure compares them so).
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Left, [AllowNull()][AllowEmptyString()][string]$Right)

    [string]::Equals($Left, $Right, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-SweepScopeInfo {
    # The subscription and the resource group of an ARM id or scope: {SubscriptionId, ResourceGroup}; ResourceGroup is '' at subscription scope. $null for text that is not one.
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Id)

    if ([string]::IsNullOrEmpty($Id)) { return $null }
    $match = [regex]::Match($Id, '^/subscriptions/(?<sub>[0-9A-Fa-f-]{36})(?:/resourceGroups/(?<group>[A-Za-z0-9_().-]{1,90}))?(?:/|\z)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if (-not $match.Success) { return $null }
    [pscustomobject]@{ SubscriptionId = $match.Groups['sub'].Value; ResourceGroup = $(if ($match.Groups['group'].Success) { $match.Groups['group'].Value } else { '' }) }
}

# ---- the one tag verdict ----

function Get-SweepTagVerdict {
    <#
    .SYNOPSIS
        Whether the tags of one thing make it a candidate at a given time, and why not: the pure rules of selection, on the tags alone.

    .DESCRIPTION
        Selected is true only when the drillId matches the strict run id pattern, forge-expires-utc is the strict instant text (a text of that form, or a DateTime of kind Utc and
        whole seconds, which is what ConvertFrom-Json makes of it: ConvertTo-TagInstantText), the expiry is older than NowUtc minus the 15-minute grace (older: exactly 15 minutes
        is not enough) and the expiry is not earlier than the day before the date in the run id. Otherwise Reason is one of unexpired, no-expiry-tag, bad-expiry, no-drill-id,
        bad-drill-id and legacy-tags (only forge-drill-id or forge-ttl-minutes: a pure legacy run, cleaned by Invoke-TtlCleanup.ps1).
        ForgeRole is the informational forge-role tag, read when it is a token and never used to decide.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Tag,
        [Parameter(Mandatory)][datetime]$NowUtc
    )

    $verdict = [ordered]@{ Selected = $false; Reason = ''; RunId = ''; ExpiresUtc = ''; ForgeRole = '' }
    $map = ConvertTo-SweepTagMap -Tag $Tag
    if ($null -eq $map) { $verdict.Reason = 'bad-drill-id'; return [pscustomobject]$verdict }

    $role = $null
    if ($map.TryGetValue('forge-role', [ref]$role) -and $role -is [string] -and $role -cmatch '^[a-z0-9][a-z0-9-]{0,62}\z') { $verdict.ForgeRole = $role }

    $drill = $null
    $expiry = $null
    $hasDrill = $map.TryGetValue('drillId', [ref]$drill)
    $hasExpiry = $map.TryGetValue('forge-expires-utc', [ref]$expiry)
    if (-not $hasDrill) {
        if (-not $hasExpiry -and ($map.ContainsKey('forge-drill-id') -or $map.ContainsKey('forge-ttl-minutes'))) { $verdict.Reason = 'legacy-tags' }
        else { $verdict.Reason = 'no-drill-id' }
        return [pscustomobject]$verdict
    }
    if ($drill -isnot [string] -or $drill -cnotmatch $script:RunIdPattern) { $verdict.Reason = 'bad-drill-id'; return [pscustomobject]$verdict }
    $runDate = ConvertFrom-SweepRunDate -RunId $drill
    if ($null -eq $runDate) { $verdict.Reason = 'bad-drill-id'; return [pscustomobject]$verdict }
    $verdict.RunId = $drill
    if (-not $hasExpiry) { $verdict.Reason = 'no-expiry-tag'; return [pscustomobject]$verdict }
    $text = ConvertTo-TagInstantText -Value $expiry
    if ($null -eq $text) { $verdict.Reason = 'bad-expiry'; return [pscustomobject]$verdict }
    $expires = ConvertFrom-SweepInstantText -Text $text
    if ($null -eq $expires) { $verdict.Reason = 'bad-expiry'; return [pscustomobject]$verdict }
    $verdict.ExpiresUtc = $text
    # The same believable-expiry rule as the child script: not earlier than the day before the date of the run.
    if (($runDate - $expires) -gt [System.TimeSpan]::FromDays($script:RunDateToleranceDays)) { $verdict.Reason = 'bad-expiry'; return [pscustomobject]$verdict }
    $now = $NowUtc.ToUniversalTime()
    if (-not (($now - $expires) -gt [System.TimeSpan]::FromMinutes($script:SelectionGraceMinutes))) { $verdict.Reason = 'unexpired'; return [pscustomobject]$verdict }
    $verdict.Selected = $true
    [pscustomobject]$verdict
}

function Get-SweeperNeverSweepType {
    <#
    .SYNOPSIS
        The types of child that make a twin group a leftover (child-conflict): vaults with protected items, Key Vaults, Managed HSMs, Confidential Ledgers, Managed CCFs and
        Log Analytics workspaces that do not carry the run's drillId.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    [string[]]$script:NeverSweepType
}

function Get-SweeperTypeTable {
    <#
    .SYNOPSIS
        The five-row table from an ARM resource type to the kind of the cleanup handler, as {Type, Kind} rows.
    #>
    [CmdletBinding()]
    param()

    $script:TypeTable.GetEnumerator() | ForEach-Object { [pscustomobject]@{ Type = $_.Key; Kind = $_.Value } }
}

function Get-SweepEventMember {
    <#
    .SYNOPSIS
        The event members that the sweeper writes for one event type beyond schema, type and severity (the alert queries read type, severity, reason and runId only).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Type)

    [string[]]$script:EventMember[$Type]
}

# ---- Azure reads (every call passes the call context of New-DrillCallContext and goes through one wrapper) ----

function Get-SweepErrorStatus {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if (-not [string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) { return $null }
    $status = Get-SweepMember -InputObject $ErrorRecord.Exception -Name 'StatusCode'
    if ($status -is [int]) { return $status }
    $null
}

function Invoke-SweepArm {
    # One ARM call, retried a few times when the service throttles (429) or is busy (503); any other failure, and a failure that outlasts the retries, is rethrown.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Uri,
        [hashtable]$UriParameter
    )

    $attempt = 0
    while ($true) {
        $attempt++
        try {
            if ($null -ne $UriParameter -and $UriParameter.Count -gt 0) { return (Invoke-ScanAzRest -Context $Context -Uri $Uri -UriParameter $UriParameter) }
            return (Invoke-ScanAzRest -Context $Context -Uri $Uri)
        }
        catch {
            $status = Get-SweepErrorStatus -ErrorRecord $_
            if ($attempt -le $script:ThrottleRetries -and ($status -eq 429 -or $status -eq 503)) {
                Start-Sleep -Seconds $script:RetryDelaySeconds
                continue
            }
            throw
        }
    }
}

function Get-SweepNextLinkParameter {
    # The query parameters that a nextLink asks for, or $null when the link cannot be followed: it must be https on the ARM host, name the path that was asked for, hold the
    # api-version that was asked for, one skip token and nothing but $top besides. A link that points anywhere else is never followed.
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()][string]$NextLink,
        [Parameter(Mandatory)][string]$ExpectedPath,
        [Parameter(Mandatory)][string]$ApiVersion
    )

    $uri = $null
    if ([string]::IsNullOrEmpty($NextLink) -or -not [System.Uri]::TryCreate($NextLink, [System.UriKind]::Absolute, [ref]$uri)) { return $null }
    if (-not [string]::Equals($uri.Scheme, 'https', [System.StringComparison]::OrdinalIgnoreCase) -or -not $uri.IsDefaultPort) { return $null }
    if (-not [string]::Equals($uri.Host, $script:ArmHost, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    if (-not [string]::Equals($uri.AbsolutePath, $ExpectedPath, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $parameter = @{}
    $version = ''
    foreach ($pair in $uri.Query.TrimStart('?').Split('&', [System.StringSplitOptions]::RemoveEmptyEntries)) {
        $separator = $pair.IndexOf('=')
        if ($separator -lt 1) { return $null }
        $key = [System.Uri]::UnescapeDataString($pair.Substring(0, $separator))
        $text = [System.Uri]::UnescapeDataString($pair.Substring($separator + 1))
        if ([string]::Equals($key, 'api-version', [System.StringComparison]::Ordinal)) { $version = $text }
        elseif ([string]::Equals($key, '$skiptoken', [System.StringComparison]::OrdinalIgnoreCase)) { if ($parameter.ContainsKey('skip')) { return $null }; $parameter['skip'] = @{ Name = $key; Value = $text } }
        elseif ([string]::Equals($key, '$top', [System.StringComparison]::Ordinal)) { $parameter['top'] = @{ Name = $key; Value = $text } }
        else { return $null }
    }
    if (-not [string]::Equals($version, $ApiVersion, [System.StringComparison]::Ordinal)) { return $null }
    if (-not $parameter.ContainsKey('skip') -or $parameter['skip'].Value.Length -eq 0) { return $null }
    $result = @{}
    foreach ($entry in $parameter.Values) { $result[$entry.Name] = $entry.Value }
    $result
}

function Get-SweepArmList {
    # Every item of a paged ARM list, to the end: {Ok, Item, Status, TimedOut}. Ok is false when anything cannot be read: an error, a page without a value list, a nextLink that
    # cannot be followed or that repeats a token, more than the page cap. A list that cannot be read is never read as an empty one. Status is the HTTP status of a failed call (or
    # $null) and TimedOut says that the deadline of the context passed.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ApiName
    )

    $apiVersion = Get-DrillApiVersion -Name $ApiName
    $items = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $parameter = $null
    $unread = { param($Status, [bool]$TimedOut) [pscustomobject]@{ Ok = $false; Item = [object[]]@(); Status = $Status; TimedOut = $TimedOut } }
    for ($page = 1; $page -le $script:MaxListPages; $page++) {
        try { $answer = Invoke-SweepArm -Context $Context -Uri ('{0}?api-version={1}' -f $Path, $apiVersion) -UriParameter $parameter }
        catch { return (& $unread (Get-SweepErrorStatus -ErrorRecord $_) ($_.Exception -is [ScanDeadlineExceeded])) }
        $value = $null
        if ($null -ne $answer) {
            $member = $answer.PSObject.Properties['value']
            if ($null -ne $member) { $value = $member.Value }
        }
        if ($null -eq $answer -or $null -eq $value -or ($value -isnot [System.Collections.IEnumerable]) -or ($value -is [string])) { return (& $unread $null $false) }
        foreach ($item in $value) { $items.Add($item) }
        $link = Get-SweepMember -InputObject $answer -Name 'nextLink'
        if ($null -eq $link -or ($link -is [string] -and $link.Length -eq 0)) { return [pscustomobject]@{ Ok = $true; Item = $items.ToArray(); Status = $null; TimedOut = $false } }
        if ($link -isnot [string]) { return (& $unread $null $false) }
        $parameter = Get-SweepNextLinkParameter -NextLink $link -ExpectedPath $Path -ApiVersion $apiVersion
        if ($null -eq $parameter) { return (& $unread $null $false) }
        $token = ''
        foreach ($entry in $parameter.GetEnumerator()) { if ([string]::Equals($entry.Key, '$skiptoken', [System.StringComparison]::OrdinalIgnoreCase)) { $token = [string]$entry.Value } }
        if (-not $seen.Add($token)) { return (& $unread $null $false) }
    }
    & $unread $null $false
}

function Read-SweepTag {
    # The tags that ARM holds for a scope now (the Tags API: a read): {Ok, Tag, NotFound}. Ok is false when the read fails.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Scope)

    try {
        $answer = Invoke-SweepArm -Context $Context -Uri ('{0}/providers/Microsoft.Resources/tags/default?api-version={1}' -f $Scope, (Get-DrillApiVersion -Name 'tags'))
    }
    catch {
        $notFound = (Get-SweepErrorStatus -ErrorRecord $_) -eq 404
        return [pscustomobject]@{ Ok = $false; Tag = $null; NotFound = $notFound }
    }
    $properties = Get-SweepMember -InputObject $answer -Name 'properties'
    if ($null -eq $answer -or $null -eq $properties) { return [pscustomobject]@{ Ok = $false; Tag = $null; NotFound = $false } }
    $tag = Get-SweepMember -InputObject $properties -Name 'tags'
    [pscustomobject]@{ Ok = $true; Tag = $tag; NotFound = $false }
}

function Confirm-SweepTarget {
    <#
    .SYNOPSIS
        The ARM read that immediately precedes an action (Resource Graph is not strongly consistent): the thing still shows the same drillId and the same forge-expires-utc.
        A failed read is false (fail closed), and so is a changed expiry.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Scope,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$ExpiresUtc
    )

    $read = Read-SweepTag -Context $Context -Scope $Scope
    if (-not $read.Ok) { return $false }
    $map = ConvertTo-SweepTagMap -Tag $read.Tag
    if ($null -eq $map) { return $false }
    $drill = $null
    $expiry = $null
    if (-not $map.TryGetValue('drillId', [ref]$drill) -or -not $map.TryGetValue('forge-expires-utc', [ref]$expiry)) { return $false }
    if ($drill -isnot [string] -or -not [string]::Equals($drill, $RunId, [System.StringComparison]::Ordinal)) { return $false }
    $text = ConvertTo-TagInstantText -Value $expiry
    ($null -ne $text) -and [string]::Equals($text, $ExpiresUtc, [System.StringComparison]::Ordinal)
}

function Get-SweepRunState {
    <#
    .SYNOPSIS
        Whether a run is still running, from the tags of its marker group read through ARM immediately before the action: State is active (forge-run-state running and
        forge-claimed-utc plus maxRunMinutes has not passed, or the claim cannot be read), stale (running, and the bound has passed), none (no marker group, or another state, or no
        state tag: the run is judged by its expiry alone) or unreadable (the read failed, which is never read as "not running").
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][datetime]$NowUtc,
        [int]$MaxRunMinutes = 300
    )

    $scope = '/subscriptions/{0}/resourceGroups/{1}' -f $SubscriptionId, (Get-DrillTwinGroupName -RunId $RunId)
    $read = Read-SweepTag -Context $Context -Scope $scope
    if (-not $read.Ok) { return [pscustomobject]@{ State = $(if ($read.NotFound) { 'none' } else { 'unreadable' }) } }
    $map = ConvertTo-SweepTagMap -Tag $read.Tag
    if ($null -eq $map) { return [pscustomobject]@{ State = 'unreadable' } }
    $state = $null
    if (-not $map.TryGetValue('forge-run-state', [ref]$state) -or $state -isnot [string] -or -not [string]::Equals($state, 'running', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ State = 'none' } }
    $claim = $null
    $null = $map.TryGetValue('forge-claimed-utc', [ref]$claim)
    $claimText = ConvertTo-TagInstantText -Value $claim
    $claimed = ConvertFrom-SweepInstantText -Text $claimText
    if ($null -eq $claimed) { return [pscustomobject]@{ State = 'active' } }
    if ($claimed.AddMinutes($MaxRunMinutes) -gt $NowUtc.ToUniversalTime()) { return [pscustomobject]@{ State = 'active' } }
    [pscustomobject]@{ State = 'stale' }
}

function Invoke-SweepGraph {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Query, [Parameter(Mandatory)][string]$SubscriptionId)

    $answer = Invoke-ScanAzGraph -Context $Context -Query $Query -SubscriptionId $SubscriptionId
    $rows = Get-SweepList -Value (Get-SweepMember -InputObject $answer -Name 'Rows')
    $truncated = ([bool](Get-SweepMember -InputObject $answer -Name 'Truncated')) -or ([bool](Get-SweepMember -InputObject $answer -Name 'Partial'))
    [pscustomobject]@{ Row = $rows; Truncated = $truncated }
}

# ---- selection ----

# The three Resource Graph reads of one sweep. No value of the caller is put into a query: the run and group filters are applied to the rows afterwards.
$script:ResourceQuery = "resources | where isnotempty(tags['drillId']) or isnotempty(tags['forge-drill-id']) or isnotempty(tags['forge-ttl-minutes']) or isnotempty(tags['forge-expires-utc']) | project id, name, type, resourceGroup, subscriptionId, location, tags"
$script:GroupQuery = "resourcecontainers | where type =~ 'microsoft.resources/subscriptions/resourcegroups' | where isnotempty(tags['drillId']) or isnotempty(tags['forge-drill-id']) or isnotempty(tags['forge-ttl-minutes']) or isnotempty(tags['forge-expires-utc']) | project id, name, type, resourceGroup = name, subscriptionId, location, tags"
$script:AssignmentQuery = "authorizationresources | where type =~ 'microsoft.authorization/roleassignments' | where tostring(properties.description) startswith 'drillId=' | project id, name, type, subscriptionId, scope = tostring(properties.scope), description = tostring(properties.description), roleDefinitionId = tostring(properties.roleDefinitionId), principalType = tostring(properties.principalType)"

function New-SweepItem {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Kind,
        [AllowEmptyString()][string]$Type = '',
        [AllowEmptyString()][string]$Name = '',
        [AllowEmptyString()][string]$ResourceId = '',
        [AllowEmptyString()][string]$ResourceGroup = '',
        [AllowEmptyString()][string]$RunId = '',
        [AllowEmptyString()][string]$ExpiresUtc = '',
        [AllowEmptyString()][string]$ForgeRole = '',
        [bool]$Selected = $false,
        [AllowEmptyString()][string]$Action = 'skipped',
        [AllowEmptyString()][string]$Reason = ''
    )

    [pscustomobject][ordered]@{
        Kind          = $Kind
        Type          = $Type
        Name          = $Name
        ResourceId    = $ResourceId
        ResourceGroup = $ResourceGroup
        RunId         = $RunId
        ExpiresUtc    = $ExpiresUtc
        ForgeRole     = $ForgeRole
        Selected      = $Selected
        Action        = $Action
        Reason        = $Reason
        RefKind       = ''
        StackName     = ''
        ManagedGroup  = [string[]]@()
        Tier          = 0
    }
}

function Test-SweepGroupInFilter {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string]$Group, [AllowNull()][string[]]$Filter)

    if ($null -eq $Filter -or @($Filter).Count -eq 0) { return $true }
    if ([string]::IsNullOrEmpty($Group)) { return $false }
    foreach ($entry in $Filter) { if (Test-SweepOrdinal -Left $Group -Right $entry) { return $true } }
    $false
}

function Get-SweepCandidates {
    <#
    .SYNOPSIS
        Reads every tagged resource, group, role assignment and deployment stack of the subscription and says which are candidates for removal and why the rest are not.

    .DESCRIPTION
        Returns {Item[], Truncated}. An item is {Kind, Type, Name, ResourceId, ResourceGroup, RunId, ExpiresUtc, ForgeRole, Selected, Action, Reason}: Selected items have
        Action candidate and no reason, the others Action skipped and one of the reasons of the closed list (unexpired, no-expiry-tag, bad-expiry, no-drill-id, bad-drill-id,
        legacy-tags, protected-group, reconfirm-failed, source-cell-group, no-expiry-anchor, run-active). The rules, in order: the tags (Get-SweepTagVerdict), a protected group
        (the parity list of DrillLifecycle.Common plus -ProtectedGroup), a run that is still running and not stale (the marker group, read through ARM), and the ARM Tags read
        that immediately precedes the action. A role assignment is a candidate only when its description is exactly drillId=<run id> and its run has a selected anchor.
        -RunId and -ResourceGroup limit the run to those; a role assignment at subscription scope is outside any -ResourceGroup filter. forge-role is read and never decides.
        The tags of a row come from a wrapper, so a date arrives as a DateTime: ConvertTo-TagInstantText reads it and a value that is not read is bad-expiry.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name Get-SweepCandidates is part of the interface of the module, which other scripts call.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [datetime]$NowUtc = [datetime]::UtcNow,
        [string[]]$ProtectedGroup = @(),
        [int]$MaxRunMinutes = $script:DefaultMaxRunMinutes,
        [string]$RunId,
        [string[]]$ResourceGroup
    )

    if (-not (Test-SweepSubscriptionId -Value $SubscriptionId)) { throw [System.ArgumentException]::new('The subscription id must be a GUID.', 'SubscriptionId') }
    $now = $NowUtc.ToUniversalTime()
    # A protected name that cannot be read must never shrink the protection: it refuses the sweep before any call.
    $null = Get-ProtectedResourceGroups -Additional $ProtectedGroup
    $staleBound = $MaxRunMinutes
    $truncated = $false
    $item = [System.Collections.Generic.List[object]]::new()
    $runState = @{}
    $stateOf = {
        param([string]$Run)
        if (-not $runState.ContainsKey($Run)) { $runState[$Run] = (Get-SweepRunState -Context $Context -SubscriptionId $SubscriptionId -RunId $Run -NowUtc $now -MaxRunMinutes $staleBound).State }
        $runState[$Run]
    }

    $sources = @(
        @{ Query = $script:ResourceQuery; Kind = 'resource' }
        @{ Query = $script:GroupQuery; Kind = 'resource-group' }
    )
    foreach ($source in $sources) {
        $read = Invoke-SweepGraph -Context $Context -Query $source.Query -SubscriptionId $SubscriptionId
        if ($read.Truncated) { $truncated = $true }
        foreach ($row in $read.Row) {
            $id = [string](Get-SweepMember -InputObject $row -Name 'id')
            $type = [string](Get-SweepMember -InputObject $row -Name 'type')
            $name = [string](Get-SweepMember -InputObject $row -Name 'name')
            $group = [string](Get-SweepMember -InputObject $row -Name 'resourceGroup')
            $kind = $source.Kind
            if (-not (Test-SweepGroupInFilter -Group $group -Filter $ResourceGroup)) { continue }
            $verdict = Get-SweepTagVerdict -Tag (Get-SweepMember -InputObject $row -Name 'tags') -NowUtc $now
            if (-not [string]::IsNullOrEmpty($RunId) -and -not [string]::Equals($verdict.RunId, $RunId, [System.StringComparison]::Ordinal)) { continue }
            $new = New-SweepItem -Kind $kind -Type $type -Name $name -ResourceId $id -ResourceGroup $group -RunId $verdict.RunId -ExpiresUtc $verdict.ExpiresUtc -ForgeRole $verdict.ForgeRole
            if (-not $verdict.Selected) { $new.Reason = $verdict.Reason; $item.Add($new); continue }
            if (-not (Test-SweepGroupName -Name $group) -or (Test-ResourceGroupProtected -Name $group -Additional $ProtectedGroup)) { $new.Reason = 'protected-group'; $item.Add($new); continue }
            $state = & $stateOf $verdict.RunId
            if ($state -eq 'active') { $new.Reason = 'run-active'; $item.Add($new); continue }
            if ($state -eq 'unreadable' -or -not (Confirm-SweepTarget -Context $Context -Scope $id -RunId $verdict.RunId -ExpiresUtc $verdict.ExpiresUtc)) { $new.Reason = 'reconfirm-failed'; $item.Add($new); continue }
            $new.Selected = $true
            $new.Action = 'candidate'
            $item.Add($new)
        }
    }

    $stackPath = '/subscriptions/{0}/providers/Microsoft.Resources/deploymentStacks' -f $SubscriptionId
    $stacks = Get-SweepArmList -Context $Context -Path $stackPath -ApiName 'deploymentStacks'
    if (-not $stacks.Ok) { $truncated = $true }
    foreach ($row in $stacks.Item) {
        $id = [string](Get-SweepMember -InputObject $row -Name 'id')
        $name = [string](Get-SweepMember -InputObject $row -Name 'name')
        $managed = [System.Collections.Generic.List[string]]::new()
        foreach ($resource in (Get-SweepList -Value (Get-SweepMember -InputObject (Get-SweepMember -InputObject $row -Name 'properties') -Name 'resources'))) {
            $scope = Get-SweepScopeInfo -Id ([string](Get-SweepMember -InputObject $resource -Name 'id'))
            if ($null -ne $scope -and $scope.ResourceGroup.Length -gt 0 -and -not $managed.Contains($scope.ResourceGroup)) { $managed.Add($scope.ResourceGroup) }
        }
        $inFilter = $true
        if ($null -ne $ResourceGroup -and @($ResourceGroup).Count -gt 0) { $inFilter = ($managed.Count -gt 0); foreach ($group in $managed) { if (-not (Test-SweepGroupInFilter -Group $group -Filter $ResourceGroup)) { $inFilter = $false } } }
        if (-not $inFilter) { continue }
        $verdict = Get-SweepTagVerdict -Tag (Get-SweepMember -InputObject $row -Name 'tags') -NowUtc $now
        if (-not [string]::IsNullOrEmpty($RunId) -and -not [string]::Equals($verdict.RunId, $RunId, [System.StringComparison]::Ordinal)) { continue }
        $new = New-SweepItem -Kind 'twin-stack' -Type 'Microsoft.Resources/deploymentStacks' -Name $name -ResourceId $id -RunId $verdict.RunId -ExpiresUtc $verdict.ExpiresUtc -ForgeRole $verdict.ForgeRole
        $new.StackName = $name
        $new.ManagedGroup = [string[]]$managed.ToArray()
        if (-not $verdict.Selected) { $new.Reason = $verdict.Reason; $item.Add($new); continue }
        $state = & $stateOf $verdict.RunId
        if ($state -eq 'active') { $new.Reason = 'run-active'; $item.Add($new); continue }
        if ($state -eq 'unreadable' -or -not (Confirm-SweepTarget -Context $Context -Scope $id -RunId $verdict.RunId -ExpiresUtc $verdict.ExpiresUtc)) { $new.Reason = 'reconfirm-failed'; $item.Add($new); continue }
        $new.Selected = $true
        $new.Action = 'candidate'
        $item.Add($new)
    }

    $assignments = Invoke-SweepGraph -Context $Context -Query $script:AssignmentQuery -SubscriptionId $SubscriptionId
    if ($assignments.Truncated) { $truncated = $true }
    $anchorExpiry = @{}
    foreach ($anchor in $item) { if ($anchor.Selected -and $anchor.Kind -ne 'role-assignment' -and -not $anchorExpiry.ContainsKey($anchor.RunId)) { $anchorExpiry[$anchor.RunId] = $anchor.ExpiresUtc } }
    foreach ($row in $assignments.Row) {
        $id = [string](Get-SweepMember -InputObject $row -Name 'id')
        $name = [string](Get-SweepMember -InputObject $row -Name 'name')
        $scopeText = [string](Get-SweepMember -InputObject $row -Name 'scope')
        $description = Get-SweepMember -InputObject $row -Name 'description'
        $scope = Get-SweepScopeInfo -Id $scopeText
        $group = $(if ($null -ne $scope) { $scope.ResourceGroup } else { '' })
        if ($null -ne $ResourceGroup -and @($ResourceGroup).Count -gt 0 -and -not (Test-SweepGroupInFilter -Group $group -Filter $ResourceGroup)) { continue }
        $assignmentRun = ''
        if ($description -is [string] -and $description.StartsWith('drillId=', [System.StringComparison]::Ordinal)) { $assignmentRun = $description.Substring(8) }
        if (-not [string]::IsNullOrEmpty($RunId) -and -not [string]::Equals($assignmentRun, $RunId, [System.StringComparison]::Ordinal)) { continue }
        $new = New-SweepItem -Kind 'role-assignment' -Type 'Microsoft.Authorization/roleAssignments' -Name $name -ResourceId $id -ResourceGroup $group -RunId $(if ($assignmentRun -cmatch $script:RunIdPattern) { $assignmentRun } else { '' })
        # Exactly drillId=<run id>: the text after the prefix is a whole run id (-cmatch, [0-9], \z), so a prefix match, another case, more text and a Unicode digit prove nothing.
        if ($assignmentRun -cnotmatch $script:RunIdPattern) { $new.Reason = 'bad-drill-id'; $item.Add($new); continue }
        if ($group.Length -gt 0 -and (-not (Test-SweepGroupName -Name $group) -or (Test-ResourceGroupProtected -Name $group -Additional $ProtectedGroup))) { $new.Reason = 'protected-group'; $item.Add($new); continue }
        # The anchor is a selected thing of the same run, so a run that is still running (or whose marker group cannot be read) has none: the assignment is listed and never removed.
        if (-not $anchorExpiry.ContainsKey($assignmentRun)) { $new.Reason = 'no-expiry-anchor'; $item.Add($new); continue }
        $new.ExpiresUtc = $anchorExpiry[$assignmentRun]
        $current = $null
        try { $current = Invoke-SweepArm -Context $Context -Uri ('{0}?api-version={1}' -f $id, (Get-DrillApiVersion -Name 'roleAssignments')) } catch { $current = $null }
        $currentDescription = Get-SweepMember -InputObject (Get-SweepMember -InputObject $current -Name 'properties') -Name 'description'
        if ($currentDescription -isnot [string] -or -not [string]::Equals($currentDescription, ('drillId=' + $assignmentRun), [System.StringComparison]::Ordinal)) { $new.Reason = 'reconfirm-failed'; $item.Add($new); continue }
        $new.Selected = $true
        $new.Action = 'candidate'
        $item.Add($new)
    }

    [pscustomobject]@{ Item = $item.ToArray(); Truncated = $truncated }
}

# ---- the child guard ----

function Get-GroupChildGuard {
    <#
    .SYNOPSIS
        The check that precedes every whole-group deletion: the group's resources, listed through ARM to the end immediately before the action, hold nothing that another run
        or a never-sweep type owns. Returns {Allowed, Reason, Detail, ChildCount}; a refusal is Reason child-conflict and the group is never deleted.

    .DESCRIPTION
        Refused (fail closed): a child that carries another drillId; a Key Vault, a Managed HSM, a Confidential Ledger or a Managed CCF (whatever its tags); a Log Analytics
        workspace that does not carry this run's drillId; a Recovery Services vault or a Backup vault with protected items, or whose item list cannot be read (an unreadable
        list counts as items); and a listing that cannot be read (an error, throttling that outlasts the retries, a page without value, a nextLink that cannot be followed).
        Untagged children of a tagged twin group go with the group by design: a legacy twin's children carry no run tag. Detail names the refusal in one word:
        another-drill-id, never-sweep-type, foreign-workspace, vault-has-items, vault-unreadable or enumeration-failed.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroup,
        [Parameter(Mandatory)][string]$DrillId
    )

    $refuse = { param([string]$Detail, [int]$Count) [pscustomobject]@{ Allowed = $false; Reason = 'child-conflict'; Detail = $Detail; ChildCount = $Count } }
    if (-not (Test-SweepSubscriptionId -Value $SubscriptionId) -or -not (Test-SweepGroupName -Name $ResourceGroup) -or $DrillId -cnotmatch $script:RunIdPattern) { return (& $refuse 'enumeration-failed' 0) }
    $list = Get-SweepArmList -Context $Context -Path ('/subscriptions/{0}/resourceGroups/{1}/resources' -f $SubscriptionId, $ResourceGroup) -ApiName 'resourceList'
    if (-not $list.Ok) { return (& $refuse 'enumeration-failed' 0) }
    $count = $list.Item.Count
    $groupPrefix = ('/subscriptions/{0}/resourceGroups/{1}/providers/' -f $SubscriptionId, $ResourceGroup)
    foreach ($child in $list.Item) {
        $type = [string](Get-SweepMember -InputObject $child -Name 'type')
        $id = [string](Get-SweepMember -InputObject $child -Name 'id')
        $map = ConvertTo-SweepTagMap -Tag (Get-SweepMember -InputObject $child -Name 'tags')
        if ($null -eq $map) { return (& $refuse 'another-drill-id' $count) }
        $childDrill = $null
        $hasDrill = $map.TryGetValue('drillId', [ref]$childDrill)
        $sameRun = $hasDrill -and $childDrill -is [string] -and [string]::Equals($childDrill, $DrillId, [System.StringComparison]::Ordinal)
        if ($hasDrill -and -not $sameRun) { return (& $refuse 'another-drill-id' $count) }
        foreach ($never in $script:AlwaysRefusedType) { if (Test-SweepOrdinal -Left $type -Right $never) { return (& $refuse 'never-sweep-type' $count) } }
        if (Test-SweepOrdinal -Left $type -Right $script:WorkspaceType) { if (-not $sameRun) { return (& $refuse 'foreign-workspace' $count) } continue }
        $isRecovery = Test-SweepOrdinal -Left $type -Right $script:RecoveryVaultType
        $isBackup = Test-SweepOrdinal -Left $type -Right $script:BackupVaultType
        if ($isRecovery -or $isBackup) {
            if (-not $id.StartsWith($groupPrefix, [System.StringComparison]::OrdinalIgnoreCase)) { return (& $refuse 'enumeration-failed' $count) }
            $items = Get-SweepArmList -Context $Context -Path ($id + $(if ($isRecovery) { '/backupProtectedItems' } else { '/backupInstances' })) -ApiName $(if ($isRecovery) { 'recoveryServicesItems' } else { 'dataProtectionInstances' })
            if (-not $items.Ok) { return (& $refuse 'vault-unreadable' $count) }
            if ($items.Item.Count -gt 0) { return (& $refuse 'vault-has-items' $count) }
        }
    }
    [pscustomobject]@{ Allowed = $true; Reason = ''; Detail = ''; ChildCount = $count }
}

# ---- the run context ----

function Get-SweepEventSchemaText {
    if ($script:EventSchemaReady) { return $script:EventSchemaText }
    $path = Join-Path $PSScriptRoot '..' 'schema' 'lifecycle-event.schema.json'
    $text = [System.IO.File]::ReadAllText($path)
    # Test-Json answers True for every document when its schema cannot be parsed, so the schema must refuse an empty object before it judges a record.
    if ((Test-Json -Json '{}' -Schema $text -ErrorAction SilentlyContinue) -ne $false) { throw [System.InvalidOperationException]::new('The lifecycle event schema cannot judge a document.') }
    $script:EventSchemaText = $text
    $script:EventSchemaReady = $true
    $text
}

function Get-RunContextRecord {
    <#
    .SYNOPSIS
        The drill.started lines of one run, read from ContainerAppConsoleLogs_CL through Invoke-ScanLogQuery over the last 30 days: {RunId, Line[], Partial}.

    .DESCRIPTION
        The query selects by marker, type and run id and nothing else (no job column: the console table has none that the check reads, so the check
        "from a job other than the dispatcher or runner" stays an unverified limit until a live read shows the column). Nothing is judged here: Test-RunContextRecord does that.
        A missing table gives no line; every other failure is thrown, and the caller reads a failure as "no run context".
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$RunId
    )

    if ($RunId -cnotmatch $script:RunIdPattern) { throw [System.ArgumentException]::new('The run id is not the id of a drill run.', 'RunId') }
    $query = $script:ConsoleTable + " | where Log_s startswith '" + (Get-LifecycleEventMarker) + "' and Log_s contains '" + '"type":"drill.started"' + "' and Log_s contains '" + '"runId":"' + $RunId + '"' + "' | project TimeGenerated, Log_s | order by TimeGenerated asc"
    $lines = [System.Collections.Generic.List[string]]::new()
    $partial = $false
    try {
        $answer = Invoke-ScanLogQuery -Context $Context -Query $query -Timespan $script:RunContextTimespan -TableName $script:ConsoleTable
        foreach ($row in (Get-SweepList -Value (Get-SweepMember -InputObject $answer -Name 'Rows'))) {
            $text = Get-SweepMember -InputObject $row -Name 'Log_s'
            if ($text -is [string]) { $lines.Add($text) }
        }
        $partial = [bool](Get-SweepMember -InputObject $answer -Name 'Partial')
    }
    catch {
        if (-not [string]::Equals($_.FullyQualifiedErrorId, 'TableNotFound', [System.StringComparison]::Ordinal)) { throw }
    }
    [pscustomobject]@{ RunId = $RunId; Line = [string[]]$lines.ToArray(); Partial = $partial }
}

function Read-SweepEventLine {
    # One log line as {Json, Schema, Type, RunId, Member}: Json is false for text that is not JSON (or holds a member twice), Member holds the string members and the list of
    # protected scopes. The line is judged with Test-Json against the event schema on the raw text and read with System.Text.Json, never through ConvertFrom-Json.
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Line)

    $result = [ordered]@{ Json = $false; Schema = $false; Type = ''; RunId = ''; Member = @{}; ProtectedScope = [string[]]@() }
    if ([string]::IsNullOrEmpty($Line)) { return [pscustomobject]$result }
    $document = $null
    try { $document = [System.Text.Json.JsonDocument]::Parse($Line) } catch { return [pscustomobject]$result }
    try {
        $root = $document.RootElement
        if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return [pscustomobject]$result }
        $member = @{}
        foreach ($property in $root.EnumerateObject()) {
            if ($member.ContainsKey($property.Name)) { return [pscustomobject]$result }
            if ($property.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $member[$property.Name] = $property.Value.GetString() }
            elseif ($property.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::Array -and $property.Name -ceq 'protectedScopes') {
                $scopes = [System.Collections.Generic.List[string]]::new()
                foreach ($entry in $property.Value.EnumerateArray()) { if ($entry.ValueKind -eq [System.Text.Json.JsonValueKind]::String) { $scopes.Add($entry.GetString()) } }
                $result.ProtectedScope = [string[]]$scopes.ToArray()
            }
        }
        $result.Json = $true
        $result.Member = $member
        if ($member.ContainsKey('type')) { $result.Type = [string]$member['type'] }
        if ($member.ContainsKey('runId')) { $result.RunId = [string]$member['runId'] }
        $result.Schema = ((Test-Json -Json $Line -Schema (Get-SweepEventSchemaText) -ErrorAction SilentlyContinue) -eq $true)
    }
    finally { $document.Dispose() }
    [pscustomobject]$result
}

function Test-RunContextRecord {
    <#
    .SYNOPSIS
        Judges the drill.started lines that were read for one run and returns {Valid, Reason, Record}: the record that the cleanup context is rebuilt from, or why there is none.

    .DESCRIPTION
        Refused: missing (no line for the run); malformed (invalid JSON, a schema failure, a wrong type, an extra property); forged-run-id (the runId differs from Get-DrillRunId of its
        scheduleId and windowStartUtc); forged-twin-group (not Get-DrillTwinGroupName of the run id); forged-subscription (a twinSubscriptionId other than -SubscriptionId, the
        sweeper's own); forged-claim-time (claimedUtc in the future or before the window start); forged-source-group (a sourceCellRg equal to the twin group); disagree (two records for
        one run that differ in any field they share: a dispatcher record and a runner record legitimately differ in origin, claimedUtc and executionName only).
        "From a job other than the dispatcher or runner" is not checked: unverified until the console table has a job column.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$RunId,
        [AllowNull()][AllowEmptyCollection()][string[]]$Line,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][datetime]$NowUtc
    )

    $refuse = { param([string]$Reason) [pscustomobject]@{ Valid = $false; Reason = $Reason; Record = $null } }
    $record = [System.Collections.Generic.List[object]]::new()
    foreach ($text in $(if ($null -eq $Line) { [string[]]@() } else { $Line })) {
        $read = Read-SweepEventLine -Line $text
        if ($read.Json -and -not [string]::Equals($read.RunId, $RunId, [System.StringComparison]::Ordinal)) { continue }
        if (-not $read.Json -or -not $read.Schema -or -not [string]::Equals($read.Type, 'drill.started', [System.StringComparison]::Ordinal)) { return (& $refuse 'malformed') }
        $record.Add($read)
    }
    if ($record.Count -eq 0) { return (& $refuse 'missing') }
    $now = $NowUtc.ToUniversalTime()
    foreach ($read in $record) {
        $member = $read.Member
        $expected = $null
        try { $expected = Get-DrillRunId -ScheduleId $member['scheduleId'] -WindowStartUtc $member['windowStartUtc'] } catch { $expected = $null }
        if ($null -eq $expected -or -not [string]::Equals($expected, $RunId, [System.StringComparison]::Ordinal)) { return (& $refuse 'forged-run-id') }
        if (-not [string]::Equals($member['twinResourceGroup'], (Get-DrillTwinGroupName -RunId $RunId), [System.StringComparison]::Ordinal)) { return (& $refuse 'forged-twin-group') }
        if (-not [string]::Equals($member['twinSubscriptionId'], $SubscriptionId, [System.StringComparison]::OrdinalIgnoreCase)) { return (& $refuse 'forged-subscription') }
        if ($member.ContainsKey('claimedUtc')) {
            $claimed = ConvertFrom-SweepInstantText -Text $member['claimedUtc']
            $window = ConvertFrom-SweepInstantText -Text $member['windowStartUtc']
            if ($null -eq $claimed -or $null -eq $window -or $claimed -gt $now -or $claimed -lt $window) { return (& $refuse 'forged-claim-time') }
        }
        if ([string]::Equals($member['sourceCellRg'].Trim(), $member['twinResourceGroup'].Trim(), [System.StringComparison]::OrdinalIgnoreCase)) { return (& $refuse 'forged-source-group') }
    }
    $shared = @('scheduleId', 'windowStartUtc', 'sourceCellRg', 'twinSubscriptionId', 'twinResourceGroup')
    $first = $record[0]
    foreach ($other in $record) {
        foreach ($name in $shared) { if (-not [string]::Equals([string]$first.Member[$name], [string]$other.Member[$name], [System.StringComparison]::Ordinal)) { return (& $refuse 'disagree') } }
        $left = @($first.ProtectedScope | Sort-Object -CaseSensitive) -join "`n"
        $right = @($other.ProtectedScope | Sort-Object -CaseSensitive) -join "`n"
        if (-not [string]::Equals($left, $right, [System.StringComparison]::Ordinal)) { return (& $refuse 'disagree') }
    }
    $chosen = $first
    $claimedText = ''
    $execution = ''
    foreach ($candidate in $record) { if ($candidate.Member.ContainsKey('claimedUtc')) { $chosen = $candidate; $claimedText = [string]$candidate.Member['claimedUtc']; $execution = [string]$candidate.Member['executionName']; break } }
    $value = [pscustomobject][ordered]@{
        RunId              = $RunId
        ScheduleId         = [string]$first.Member['scheduleId']
        Origin             = [string]$chosen.Member['origin']
        WindowStartUtc     = [string]$first.Member['windowStartUtc']
        SourceCellRg       = [string]$first.Member['sourceCellRg']
        TwinSubscriptionId = [string]$first.Member['twinSubscriptionId']
        TwinResourceGroup  = [string]$first.Member['twinResourceGroup']
        ProtectedScope     = [string[]]@($first.ProtectedScope)
        ClaimedUtc         = $claimedText
        ExecutionName      = $execution
    }
    [pscustomobject]@{ Valid = $true; Reason = ''; Record = $value }
}

function ConvertTo-CleanupContext {
    <#
    .SYNOPSIS
        The context that Invoke-RestoreCleanup is called with, rebuilt from a run's record: New-StageContext once for this run id and resource group. $null when it cannot be built.

    .DESCRIPTION
        -Stage restore, -RunId and -SourceCellRg from the record, -SubscriptionId the record's twin subscription, -TwinRg the group of the refs in the call (the record's twin group
        when there is none: a subscription-scope ref), -Region the location of that group (one ARM read), -CellType validation-twin, -ArtifactsDir the sweeper's temp folder; Restore stays
        empty. An unreadable group, a location that is not a region word and a throwing constructor give $null, and the refs of the call are then leftover (no-run-context).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Record,
        [AllowEmptyString()][string]$ResourceGroup = '',
        [Parameter(Mandatory)][string]$ArtifactsDir
    )

    $group = $(if ([string]::IsNullOrEmpty($ResourceGroup)) { $Record.TwinResourceGroup } else { $ResourceGroup })
    if (-not (Test-SweepGroupName -Name $group) -or -not (Test-SweepSubscriptionId -Value $Record.TwinSubscriptionId)) { return $null }
    $region = $null
    try {
        $answer = Invoke-SweepArm -Context $Context -Uri ('/subscriptions/{0}/resourceGroups/{1}?api-version={2}' -f $Record.TwinSubscriptionId, $group, (Get-DrillApiVersion -Name 'resourceGroups'))
        $location = Get-SweepMember -InputObject $answer -Name 'location'
        if ($location -is [string] -and $location -cmatch '^[a-z][a-z0-9]{2,29}\z') { $region = $location }
    }
    catch { $region = $null }
    if ($null -eq $region) { return $null }
    try {
        New-StageContext -Stage restore -RunId $Record.RunId -SubscriptionId $Record.TwinSubscriptionId -Region $region -SourceCellRg $Record.SourceCellRg -TwinRg $group -CellType validation-twin -ArtifactsDir $ArtifactsDir
    }
    catch { $null }
}

# ---- refused deletes ----

function ConvertTo-SweepFailure {
    <#
    .SYNOPSIS
        The reason that a leftover carries, as a short token and never message text.

    .DESCRIPTION
        An executor item in failed[] (-Failed) keeps the executor's own reason unchanged (authorization-failed, conflict, throttled and service-error for a delete that the service
        refused, and no-handler, not-proven and the rest otherwise): only the reason member is read, so an item that carries the text 403 elsewhere stays
        service-error. The child script returns no reason, so its failure text (-Output) is mapped onto the same four: HTTP 401 or 403 or AuthorizationFailed is authorization-failed,
        409 or Conflict is conflict, 429 or TooManyRequests is throttled, anything else is service-error.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Executor')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Executor')][AllowNull()][object]$Failed,
        [Parameter(Mandatory, ParameterSetName = 'Child')][AllowNull()][AllowEmptyString()][string]$Output
    )

    if ($PSCmdlet.ParameterSetName -eq 'Executor') {
        $reason = Get-SweepMember -InputObject $Failed -Name 'reason'
        if ($reason -is [string] -and $reason -cmatch $script:TokenPattern) { return [pscustomobject]@{ Reason = $reason } }
        return [pscustomobject]@{ Reason = 'service-error' }
    }
    $text = [string]$Output
    $options = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    if ([regex]::IsMatch($text, '(?<![0-9])(401|403)(?![0-9])', $options) -or [regex]::IsMatch($text, 'AuthorizationFailed', $options)) { return [pscustomobject]@{ Reason = 'authorization-failed' } }
    if ([regex]::IsMatch($text, '(?<![0-9])409(?![0-9])', $options) -or [regex]::IsMatch($text, 'Conflict', $options)) { return [pscustomobject]@{ Reason = 'conflict' } }
    if ([regex]::IsMatch($text, '(?<![0-9])429(?![0-9])', $options) -or [regex]::IsMatch($text, 'TooManyRequests', $options)) { return [pscustomobject]@{ Reason = 'throttled' } }
    [pscustomobject]@{ Reason = 'service-error' }
}

# ---- the plan ----

function Test-SweepRecordProtected {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowEmptyString()][string]$Group, [AllowNull()][string[]]$Scope)

    if ([string]::IsNullOrEmpty($Group)) { return $false }
    foreach ($entry in @($Scope)) {
        if ($entry.EndsWith('*', [System.StringComparison]::Ordinal)) { if ($Group.StartsWith($entry.Substring(0, $entry.Length - 1), [System.StringComparison]::OrdinalIgnoreCase)) { return $true } }
        elseif (Test-SweepOrdinal -Left $Group -Right $entry) { return $true }
    }
    $false
}

function Get-SweepPlan {
    <#
    .SYNOPSIS
        What a sweep would do, item by item, with no delete: the candidates of Get-SweepCandidates placed in their tiers and given an action.

    .DESCRIPTION
        Returns {Item[], Truncated, Run}. Action is would-delete, skipped, leftover, covered-by-group or parent-deleted. Tier 1 is a candidate group named rg-forge-vtwin-* or
        rg-forge-dt-* that is neither protected nor a source group; it is would-delete when Get-GroupChildGuard allows it and leftover (child-conflict) when it does not, and the
        tagged resources inside it are covered-by-group. Tier 2 is every other candidate: a type of the five-row table gets a ref kind (a child of a Tier-2 parent that is in the plan is
        parent-deleted), any other type is leftover (no-handler). A Tier-2 candidate whose run has no valid drill.started record is leftover (no-run-context): it is never deleted.
        The record of a run adds protection (its protectedScopes) and names the source group (source-cell-group); it never removes any. A deployment stack is leftover (child-conflict)
        when a group it manages is protected, a source group, outside the twin prefixes or refused by the child guard.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [datetime]$NowUtc = [datetime]::UtcNow,
        [string[]]$ProtectedGroup = @(),
        [int]$MaxRunMinutes = $script:DefaultMaxRunMinutes,
        [string]$RunId,
        [string[]]$ResourceGroup
    )

    $now = $NowUtc.ToUniversalTime()
    $found = Get-SweepCandidates -Context $Context -SubscriptionId $SubscriptionId -NowUtc $now -ProtectedGroup $ProtectedGroup -MaxRunMinutes $MaxRunMinutes -RunId $RunId -ResourceGroup $ResourceGroup
    $prefix = @(Get-DrillTwinGroupPrefix)
    $runRecord = @{}
    $recordOf = {
        param([string]$Run)
        if (-not $runRecord.ContainsKey($Run)) {
            $judged = $null
            try {
                $lines = Get-RunContextRecord -Context $Context -RunId $Run
                $judged = Test-RunContextRecord -RunId $Run -Line $lines.Line -SubscriptionId $SubscriptionId -NowUtc $now
            }
            catch { $judged = $null }
            $runRecord[$Run] = $(if ($null -ne $judged -and $judged.Valid) { $judged.Record } else { $null })
        }
        $runRecord[$Run]
    }
    $isTwinGroup = {
        param([string]$Group)
        foreach ($entry in $prefix) { if ($Group.StartsWith($entry, [System.StringComparison]::OrdinalIgnoreCase)) { return $true } }
        $false
    }

    $item = $found.Item
    # Record-derived skips and the tiers.
    foreach ($entry in $item) {
        if (-not $entry.Selected) { continue }
        $record = & $recordOf $entry.RunId
        if ($null -ne $record) {
            if ($entry.Kind -ne 'twin-stack' -and $entry.ResourceGroup.Length -gt 0) {
                $isSource = $false
                try { Assert-NotSourceCellRg -TwinRg $entry.ResourceGroup -SourceCellRg $record.SourceCellRg } catch { $isSource = $true }
                if ($isSource) { $entry.Selected = $false; $entry.Action = 'skipped'; $entry.Reason = 'source-cell-group'; continue }
                if (Test-SweepRecordProtected -Group $entry.ResourceGroup -Scope $record.ProtectedScope) { $entry.Selected = $false; $entry.Action = 'skipped'; $entry.Reason = 'protected-group'; continue }
            }
        }
    }
    $tier1 = @($item | Where-Object { $_.Selected -and $_.Kind -eq 'resource-group' -and (& $isTwinGroup $_.Name) })
    foreach ($group in $tier1) {
        $group.Tier = 1
        $guard = Get-GroupChildGuard -Context $Context -SubscriptionId $SubscriptionId -ResourceGroup $group.Name -DrillId $group.RunId
        if ($guard.Allowed) { $group.Action = 'would-delete' } else { $group.Action = 'leftover'; $group.Reason = $guard.Reason }
    }
    $coveredGroup = @($tier1 | ForEach-Object { $_.Name })
    $tier2 = [System.Collections.Generic.List[object]]::new()
    $outside = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $item) {
        if (-not $entry.Selected -or $entry.Tier -eq 1) { continue }
        if ($entry.Kind -eq 'resource' -and ($coveredGroup | Where-Object { Test-SweepOrdinal -Left $_ -Right $entry.ResourceGroup })) { $entry.Action = 'covered-by-group'; continue }
        $entry.Tier = 2
        $kind = $null
        if ($script:TypeTable.TryGetValue($entry.Type, [ref]$kind)) { $entry.RefKind = $kind; $tier2.Add($entry) }
        $outside.Add($entry)
    }
    # A tagged child of a Tier-2 parent that is in the plan goes with its parent, whatever its own type is; a role assignment is never a child (it is removed first, on its own).
    foreach ($entry in $outside) {
        if ($entry.Kind -ne 'role-assignment') {
            foreach ($parent in $tier2) {
                if ([object]::ReferenceEquals($entry, $parent) -or $parent.Kind -eq 'role-assignment') { continue }
                if ($entry.ResourceId.StartsWith($parent.ResourceId + '/', [System.StringComparison]::OrdinalIgnoreCase)) { $entry.Action = 'parent-deleted'; break }
            }
        }
        if ($entry.Action -eq 'candidate' -and $entry.RefKind.Length -eq 0) { $entry.Action = 'leftover'; $entry.Reason = 'no-handler' }
    }
    foreach ($entry in $tier2) {
        if ($entry.Action -ne 'candidate') { continue }
        $record = & $recordOf $entry.RunId
        if ($null -eq $record) { $entry.Action = 'leftover'; $entry.Reason = 'no-run-context'; continue }
        if ($entry.Kind -eq 'twin-stack') {
            $conflict = $false
            foreach ($managed in $entry.ManagedGroup) {
                $isSource = $false
                try { Assert-NotSourceCellRg -TwinRg $managed -SourceCellRg $record.SourceCellRg } catch { $isSource = $true }
                $isProtected = $true
                try { $isProtected = Test-ResourceGroupProtected -Name $managed -Additional (@($ProtectedGroup) + @($record.ProtectedScope)) } catch { $isProtected = $true }
                if ($isSource -or $isProtected -or -not (& $isTwinGroup $managed)) { $conflict = $true; break }
                if (-not (Get-GroupChildGuard -Context $Context -SubscriptionId $SubscriptionId -ResourceGroup $managed -DrillId $entry.RunId).Allowed) { $conflict = $true; break }
            }
            if ($conflict) { $entry.Action = 'leftover'; $entry.Reason = 'child-conflict'; continue }
        }
        $entry.Action = 'would-delete'
    }
    foreach ($entry in $item) { if ($entry.Action -eq 'candidate') { $entry.Action = 'skipped' } }
    $runs = @{}
    foreach ($key in $runRecord.Keys) { $runs[$key] = $runRecord[$key] }
    [pscustomobject]@{ Item = $item; Truncated = $found.Truncated; Run = $runs }
}

# ---- the child scripts (the only other deleting path: Invoke-TtlCleanup.ps1) ----

function Invoke-SweepChildScript {
    # Runs one of the two child scripts in a process of its own (they end in exit 1, and the cleanup script imports a shared module with -Force) with a timeout: {ExitCode, Output, TimedOut}.
    # The output is read only to map a failure to a closed reason; it is never stored, logged or put into a report.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string[]]$Argument = @(),
        [int]$TimeoutSeconds = $script:ChildScriptTimeoutSeconds
    )

    $info = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    foreach ($text in (@('-NoProfile', '-NonInteractive', '-File', $Path) + @($Argument))) { $info.ArgumentList.Add($text) }
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $info
    try {
        [void]$process.Start()
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit([System.Math]::Max(1, $TimeoutSeconds) * 1000)) {
            try { $process.Kill($true) } catch { Write-Verbose 'The child process had already ended.' }
            return [pscustomobject]@{ ExitCode = -1; Output = ''; TimedOut = $true }
        }
        $process.WaitForExit()
        [pscustomobject]@{ ExitCode = $process.ExitCode; Output = ($stdout.Result + "`n" + $stderr.Result); TimedOut = $false }
    }
    finally { $process.Dispose() }
}

function Write-SweepEvent {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Type, [Parameter(Mandatory)][string]$Severity, [Parameter(Mandatory)][System.Collections.IDictionary]$Field, [scriptblock]$Sink)

    if ($null -ne $Sink) { Write-LifecycleEvent -Type $Type -Severity $Severity -Field $Field -Sink $Sink }
    else { Write-LifecycleEvent -Type $Type -Severity $Severity -Field $Field }
}

function ConvertTo-SweepReport {
    <#
    .SYNOPSIS
        The sweep report of sweep-report.schema.json: mode, startedUtc, counts and items. Short tokens only: no subscription id, no secret, no tag value beyond the two keys
        (runId, expiresUtc) and the informational forge-role (forgeRole), which is read and never written or used to decide.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('report', 'apply')][string]$Mode,
        [Parameter(Mandatory)][datetime]$StartedUtc,
        [AllowEmptyCollection()][object[]]$Item = @()
    )

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Item) {
        $row = [ordered]@{
            kind          = $entry.Kind
            type          = $entry.Type
            name          = $entry.Name
            resourceGroup = $(if ($entry.ResourceGroup.Length -gt 0) { $entry.ResourceGroup } else { $null })
            runId         = $(if ($entry.RunId.Length -gt 0) { $entry.RunId } else { $null })
            expiresUtc    = $(if ($entry.ExpiresUtc.Length -gt 0) { $entry.ExpiresUtc } else { $null })
            action        = $entry.Action
            reason        = $(if ($entry.Reason.Length -gt 0) { $entry.Reason } else { $null })
        }
        if ($entry.ForgeRole.Length -gt 0) { $row['forgeRole'] = $entry.ForgeRole }
        $rows.Add([pscustomobject]$row)
    }
    $count = { param([string]$Action) @($Item | Where-Object { $_.Action -eq $Action }).Count }
    [pscustomobject][ordered]@{
        mode       = $Mode
        startedUtc = $StartedUtc.ToUniversalTime().ToString($script:InstantFormat, [System.Globalization.CultureInfo]::InvariantCulture)
        counts     = [pscustomobject][ordered]@{
            candidates = @($Item | Where-Object { $_.Tier -gt 0 -or $_.Action -in @('would-delete', 'deleted', 'failed', 'leftover', 'covered-by-group', 'parent-deleted') -or $_.Selected }).Count
            deleted    = (& $count 'deleted')
            skipped    = (& $count 'skipped')
            failed     = (& $count 'failed')
            leftover   = (& $count 'leftover')
        }
        items      = $rows.ToArray()
    }
}

function Set-SweepItemResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Item, [Parameter(Mandatory)][string]$Action, [AllowEmptyString()][string]$Reason = '')

    $Item.Action = $Action
    $Item.Reason = $Reason
}

function Invoke-SweepExecutor {
    # One call of the executor for the refs of one run in one group, and the mapping of its four lists back onto the items (by resource id, ignoring letter case).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][object[]]$Item,
        [Parameter(Mandatory)][pscustomobject]$Record,
        [AllowEmptyString()][string]$ResourceGroup,
        [string[]]$ProtectedGroup,
        [Parameter(Mandatory)][string]$ArtifactsDir,
        [bool]$DryRun
    )

    $cleanup = ConvertTo-CleanupContext -Context $Context -Record $Record -ResourceGroup $ResourceGroup -ArtifactsDir $ArtifactsDir
    if ($null -eq $cleanup) { foreach ($entry in $Item) { Set-SweepItemResult -Item $entry -Action 'leftover' -Reason 'no-run-context' }; return }
    $ref = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Item) {
        $row = [ordered]@{ kind = $entry.RefKind; resourceId = $entry.ResourceId; createdByRunId = $entry.RunId }
        if ($entry.Kind -eq 'twin-stack') { $row['stackName'] = $entry.StackName }
        $ref.Add([pscustomobject]$row)
    }
    $union = @(Get-ProtectedResourceGroups -Additional $ProtectedGroup) + @($Record.ProtectedScope) | Select-Object -Unique
    $result = $null
    try { $result = Invoke-RestoreCleanup -CleanupRefs $ref.ToArray() -Context $cleanup -ProtectedResourceGroup ([string[]]$union) -WhatIf:$DryRun }
    catch { foreach ($entry in $Item) { Set-SweepItemResult -Item $entry -Action 'failed' -Reason 'engine-error' }; return }
    $byId = {
        param([string]$Name, [string]$Id)
        foreach ($candidate in (Get-SweepList -Value (Get-SweepMember -InputObject $result -Name $Name))) {
            if (Test-SweepOrdinal -Left ([string](Get-SweepMember -InputObject $candidate -Name 'resourceId')) -Right $Id) { return $candidate }
        }
        $null
    }
    foreach ($entry in $Item) {
        $hit = & $byId 'removed' $entry.ResourceId
        if ($null -ne $hit) { Set-SweepItemResult -Item $entry -Action 'deleted' -Reason ''; continue }
        $hit = & $byId 'failed' $entry.ResourceId
        if ($null -ne $hit) { Set-SweepItemResult -Item $entry -Action 'leftover' -Reason (ConvertTo-SweepFailure -Failed $hit).Reason; continue }
        $hit = & $byId 'skipped' $entry.ResourceId
        if ($null -ne $hit) { Set-SweepItemResult -Item $entry -Action 'skipped' -Reason (ConvertTo-SweepFailure -Failed $hit).Reason; continue }
        $hit = & $byId 'wouldRemove' $entry.ResourceId
        if ($null -ne $hit) { Set-SweepItemResult -Item $entry -Action 'would-delete' -Reason ''; continue }
        Set-SweepItemResult -Item $entry -Action 'failed' -Reason 'engine-error'
    }
}

function Invoke-TtlSweepRun {
    <#
    .SYNOPSIS
        One sweep: the plan, and in apply mode the removal, the proof and the events. Returns {ExitCode, Report, Plan}: 0 when clean, 1 when anything is a leftover, 2 when it was refused.

    .DESCRIPTION
        report (the default) writes the plan and makes no delete, executor or child-script call. apply removes role assignments first (so that a half-finished run never strands an
        assignment after the resource that proves its expiry is gone), then the other Tier-2 items through Invoke-RestoreCleanup (one call for the refs of one run in one group, each
        with its own rebuilt context), then Tier 1 through the child script after its child guard. A plan of more than -MaxDeletions deletions is refused before any call (exit 2,
        event sweep.refused with reason max-deletions). Then Assert-NoOrphans.ps1 runs for every run that was touched (it queries forge-drill-id, and Get-ForgeRunTag writes it next to
        drillId) and the role assignments of those runs are read again. An item that the executor or the child script failed to remove, a refused group, a candidate without a run
        context and anything still present is a leftover (event sweep.leftover, severity high): it is never retried within the tick, never worked around and never stops the other
        deletes. -WhatIf in apply mode passes -WhatIf to the executor and -DryRun to the child script, so provenance is checked and nothing is deleted.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [ValidateSet('report', 'apply')][string]$Mode = 'report',
        [datetime]$NowUtc = [datetime]::UtcNow,
        [string[]]$ProtectedGroup = @(),
        [int]$MaxRunMinutes = $script:DefaultMaxRunMinutes,
        [ValidateRange(1, 1000)][int]$MaxDeletions = $script:DefaultMaxDeletions,
        [string]$RunId,
        [string[]]$ResourceGroup,
        [string]$CleanupScript = (Join-Path $PSScriptRoot '..' 'Invoke-TtlCleanup.ps1'),
        [string]$OrphanScript = (Join-Path $PSScriptRoot '..' 'Assert-NoOrphans.ps1'),
        [string]$ArtifactsDir = [System.IO.Path]::GetTempPath(),
        [scriptblock]$Sink
    )

    $started = $NowUtc.ToUniversalTime()
    $plan = Get-SweepPlan -Context $Context -SubscriptionId $SubscriptionId -NowUtc $started -ProtectedGroup $ProtectedGroup -MaxRunMinutes $MaxRunMinutes -RunId $RunId -ResourceGroup $ResourceGroup
    $item = @($plan.Item)
    $exitCode = 0
    $isApply = [string]::Equals($Mode, 'apply', [System.StringComparison]::Ordinal)
    $leftoverEvent = [System.Collections.Generic.List[object]]::new()

    if ($isApply) {
        $planned = @($item | Where-Object { $_.Action -eq 'would-delete' })
        if ($planned.Count -gt $MaxDeletions) {
            Write-SweepEvent -Type 'sweep.refused' -Severity 'high' -Field ([ordered]@{ reason = 'max-deletions'; cap = $MaxDeletions; planned = $planned.Count }) -Sink $Sink
            return [pscustomobject]@{ ExitCode = 2; Report = (ConvertTo-SweepReport -Mode $Mode -StartedUtc $started -Item $item); Plan = $plan }
        }
        $dry = -not $PSCmdlet.ShouldProcess('the sweep plan', 'Remove expired drill resources')
        $applyContext = Get-ScanCleanupContext -Context $Context -BudgetSeconds 600
        $touched = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $groupDeleted = @{}

        $tier2 = @($planned | Where-Object { $_.Tier -eq 2 })
        foreach ($phase in @('role-assignment', 'other')) {
            $members = @($tier2 | Where-Object { ($phase -eq 'role-assignment') -eq ($_.Kind -eq 'role-assignment') })
            foreach ($run in @($members | ForEach-Object { $_.RunId } | Select-Object -Unique)) {
                foreach ($group in @($members | Where-Object { $_.RunId -ceq $run } | ForEach-Object { $_.ResourceGroup } | Select-Object -Unique)) {
                    $bucket = [System.Collections.Generic.List[object]]::new()
                    foreach ($entry in @($members | Where-Object { $_.RunId -ceq $run -and $_.ResourceGroup -ceq $group })) {
                        if ($entry.Kind -ne 'role-assignment' -and -not (Confirm-SweepTarget -Context $applyContext -Scope $entry.ResourceId -RunId $entry.RunId -ExpiresUtc $entry.ExpiresUtc)) { Set-SweepItemResult -Item $entry -Action 'skipped' -Reason 'reconfirm-failed'; continue }
                        $bucket.Add($entry)
                    }
                    if ($bucket.Count -eq 0) { continue }
                    [void]$touched.Add($run)
                    $record = $plan.Run[$run]
                    if ($null -eq $record) { foreach ($entry in $bucket) { Set-SweepItemResult -Item $entry -Action 'leftover' -Reason 'no-run-context' }; continue }
                    Invoke-SweepExecutor -Context $applyContext -Item $bucket.ToArray() -Record $record -ResourceGroup $group -ProtectedGroup $ProtectedGroup -ArtifactsDir $ArtifactsDir -DryRun $dry
                }
            }
        }

        foreach ($entry in @($planned | Where-Object { $_.Tier -eq 1 })) {
            [void]$touched.Add($entry.RunId)
            if (-not (Confirm-SweepTarget -Context $applyContext -Scope $entry.ResourceId -RunId $entry.RunId -ExpiresUtc $entry.ExpiresUtc)) { Set-SweepItemResult -Item $entry -Action 'skipped' -Reason 'reconfirm-failed'; continue }
            $guard = Get-GroupChildGuard -Context $applyContext -SubscriptionId $SubscriptionId -ResourceGroup $entry.Name -DrillId $entry.RunId
            if (-not $guard.Allowed) { Set-SweepItemResult -Item $entry -Action 'leftover' -Reason 'child-conflict'; continue }
            $argument = @('-TwinRg', $entry.Name, '-SubscriptionId', $SubscriptionId, '-ArtifactDir', $ArtifactsDir, '-Confirm:$false')
            if ($dry) { $argument += '-DryRun' }
            $child = Invoke-SweepChildScript -Path $CleanupScript -Argument $argument
            if ($child.ExitCode -eq 0 -and -not $child.TimedOut) {
                if ($dry) { continue }
                Set-SweepItemResult -Item $entry -Action 'deleted' -Reason ''
                $groupDeleted[$entry.RunId] = $entry.Name
            }
            else { Set-SweepItemResult -Item $entry -Action 'leftover' -Reason (ConvertTo-SweepFailure -Output $child.Output).Reason }
        }

        if (-not $dry) {
            foreach ($run in $touched) {
                $argument = @('-RunId', $run, '-SubscriptionId', $SubscriptionId)
                if ($groupDeleted.ContainsKey($run)) { $argument += @('-TwinRg', [string]$groupDeleted[$run]) }
                $proof = Invoke-SweepChildScript -Path $OrphanScript -Argument $argument
                if ($proof.ExitCode -ne 0 -or $proof.TimedOut) {
                    $extra = New-SweepItem -Kind 'resource' -Type '' -Name '' -RunId $run -Action 'leftover' -Reason 'orphans-remain' -Selected $true
                    $item += $extra
                }
            }
            $deletedAssignment = @($item | Where-Object { $_.Kind -eq 'role-assignment' -and $_.Action -eq 'deleted' })
            if ($deletedAssignment.Count -gt 0) {
                $again = Invoke-SweepGraph -Context $applyContext -Query $script:AssignmentQuery -SubscriptionId $SubscriptionId
                foreach ($entry in $deletedAssignment) {
                    foreach ($row in $again.Row) { if (Test-SweepOrdinal -Left ([string](Get-SweepMember -InputObject $row -Name 'id')) -Right $entry.ResourceId) { Set-SweepItemResult -Item $entry -Action 'leftover' -Reason 'still-present' } }
                }
            }
        }
        foreach ($entry in $item) {
            if ($entry.Action -in @('leftover', 'failed')) { $leftoverEvent.Add($entry) }
        }
        foreach ($entry in $leftoverEvent) {
            $field = [ordered]@{ reason = $entry.Reason; kind = $entry.Kind }
            if ($entry.RunId -cmatch $script:RunIdPattern) { $field['runId'] = $entry.RunId }
            Write-SweepEvent -Type 'sweep.leftover' -Severity 'high' -Field $field -Sink $Sink
        }
        if ($leftoverEvent.Count -gt 0) { $exitCode = 1 }
    }

    $report = ConvertTo-SweepReport -Mode $Mode -StartedUtc $started -Item $item
    Write-SweepEvent -Type 'sweep.completed' -Severity 'info' -Field ([ordered]@{
            mode       = $Mode
            candidates = $report.counts.candidates
            deleted    = $report.counts.deleted
            skipped    = $report.counts.skipped
            failed     = $report.counts.failed
            leftovers  = $report.counts.leftover
            truncated  = [bool]$plan.Truncated
        }) -Sink $Sink
    [pscustomobject]@{ ExitCode = $exitCode; Report = $report; Plan = $plan }
}

function Test-OrphanGate {
    <#
    .SYNOPSIS
        The orphan gate (a failed teardown stops the next drill until it is resolved): the number of expired-but-present candidates (groups, resources and role assignments)
        and the decision: allow for none, block (the default mode) or warn. It never deletes.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [ValidateSet('block', 'warn')][string]$Mode = 'block',
        [datetime]$NowUtc = [datetime]::UtcNow,
        [string[]]$ProtectedGroup = @(),
        [int]$MaxRunMinutes = $script:DefaultMaxRunMinutes
    )

    $plan = Get-SweepPlan -Context $Context -SubscriptionId $SubscriptionId -NowUtc $NowUtc -ProtectedGroup $ProtectedGroup -MaxRunMinutes $MaxRunMinutes
    $count = @($plan.Item | Where-Object { $_.Action -in @('would-delete', 'leftover', 'failed') }).Count
    $decision = 'allow'
    if ($count -gt 0) { $decision = $(if ($Mode -eq 'block') { 'block' } else { 'warn' }) }
    [pscustomobject]@{ Decision = $decision; Count = $count }
}

function ConvertTo-SweepRunTagText {
    # The tags of a row, as a dictionary that Test-ForgeRunTag can judge: it accepts only text, and a wrapper hands a date over as a DateTime, so a date is written back as its strict text
    # (ConvertTo-TagInstantText). A value that is neither text nor such a date stays what it is and the proof refuses it. $null when two names differ only by letter case.
    [CmdletBinding()]
    param([AllowNull()][object]$Tag)

    $map = ConvertTo-SweepTagMap -Tag $Tag
    if ($null -eq $map) { return $null }
    $copy = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $map.GetEnumerator()) {
        $value = $entry.Value
        if ($value -is [datetime]) {
            $text = ConvertTo-TagInstantText -Value $value
            if ($null -ne $text) { $value = $text }
        }
        $copy[$entry.Key] = $value
    }
    , $copy
}

function Get-SweepTagCoverage {
    <#
    .SYNOPSIS
        The read-only tag check of the ttl-sweeper module: how many resources of a drill's twin group carry the run tags of the run (Test-ForgeRunTag). {Ok, Total, Missing, Reason}.

    .DESCRIPTION
        Ok is false when the group cannot be listed, and Reason then says why: target (a subscription id or a group name that is no id or name), role (HTTP 401 or 403), timeout (the
        deadline of the context passed) or read (anything else). Reason is empty when Ok is true. Nothing is changed and no resource name leaves this function.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroup,
        [Parameter(Mandatory)][string]$RunId
    )

    if (-not (Test-SweepSubscriptionId -Value $SubscriptionId) -or -not (Test-SweepGroupName -Name $ResourceGroup)) { return [pscustomobject]@{ Ok = $false; Total = 0; Missing = 0; Reason = 'target' } }
    $list = Get-SweepArmList -Context $Context -Path ('/subscriptions/{0}/resourceGroups/{1}/resources' -f $SubscriptionId, $ResourceGroup) -ApiName 'resourceList'
    if (-not $list.Ok) {
        $reason = 'read'
        if ($list.TimedOut) { $reason = 'timeout' }
        elseif ($list.Status -eq 401 -or $list.Status -eq 403) { $reason = 'role' }
        return [pscustomobject]@{ Ok = $false; Total = 0; Missing = 0; Reason = $reason }
    }
    $missing = 0
    foreach ($resource in $list.Item) {
        $tags = ConvertTo-SweepRunTagText -Tag (Get-SweepMember -InputObject $resource -Name 'tags')
        if ($null -eq $tags -or -not (Test-ForgeRunTag -RunTag $tags -RunId $RunId)) { $missing++ }
    }
    [pscustomobject]@{ Ok = $true; Total = $list.Item.Count; Missing = $missing; Reason = '' }
}

Export-ModuleMember -Function Get-SweepTagVerdict, Get-SweepCandidates, Get-SweepPlan, Get-GroupChildGuard, Get-SweeperNeverSweepType, Get-SweeperTypeTable, Get-RunContextRecord,
    Test-RunContextRecord, ConvertTo-CleanupContext, ConvertTo-SweepFailure, ConvertTo-SweepReport, Test-OrphanGate, Invoke-TtlSweepRun, Get-SweepEventMember, Get-SweepTagCoverage
