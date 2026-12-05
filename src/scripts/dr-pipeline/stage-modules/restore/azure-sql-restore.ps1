#Requires -Version 7.4

# Restore provider azure-sql-restore: Azure SQL Database and SQL Managed Instance, restored into the twin group of the run.
#
# THE PROVIDER RESTS ON DOCUMENTATION ONLY. No SQL server, no database and no managed instance was available to read, so every shape of an answer or of a
# request below is built from the REST reference and Microsoft Learn and is unverified: no live validation has been made. What it does, in order:
#   - the source CELL guard first; every write is asked of Assert-DataRestoreWriteTarget first, and goes through one function (Invoke-SqlPut);
#   - the pre-flight (read only): the core ids of the stage-module framework through Test-RestorePreflight (target-group, target-vnet, role, region) and the ids of this
#     descriptor (customer-config, csr-constraint, retention or pitr-same-server), each at most once, in a fixed order;
#   - a latest request is restored by geo-restore when the source keeps geo or geo-zone redundant backups and lists a recoverable database, else from the newest
#     long-term retention backup; a point in time from the newest long-term retention backup at or before it; Azure SQL Database restores a point in time only
#     onto the source server, which Forge never writes to, so a point that only the short-term window holds is unavailable(pitr-same-server);
#   - the target is a NEW server in the twin group (public network access off, TLS 1.2, a Microsoft Entra-only administrator, no password, the run tags) and a
#     database on the smallest of Basic or S0 that holds the source; the restore request has no member about the network: networkOverrideInRestoreRequest is
#     unknown, so the provider verifies what was restored; the private access comes from New-DataRestorePrivateAccess and the privacy from
#     Test-RestoredResourcePrivate; a restore onto an existing managed instance creates no server and no endpoint (the database is its only ref);
#   - every ref is recorded before the call that creates its resource; a call that does not complete is cleaned in the finally block through the executor of the
#     stage-module framework and is returned as unavailable(<reason>) with a failure; the refs of a completed restore stay for the stages that read the data.

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot '..' '..' 'lib' 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '..' '..' 'lib' 'ForgeRunTag.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '..' '..' 'lib' 'RestoreProvider.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '..' '..' 'lib' 'RestorePreflight.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '..' '..' 'lib' 'DrPipeline.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot '..' '..' 'lib' 'DataServiceRestore.Common.psm1') -ErrorAction Stop

$script:ProviderId = 'azure-sql-restore'
$script:ProviderVersion = '1.0.0'
$script:PageCap = 20
$script:ItemCap = 2000
$script:PollDefault = 30
$script:TimeoutDefault = 360
$script:PreflightOrder = @('target-group', 'target-vnet', 'customer-config', 'role', 'region', 'csr-constraint', 'retention', 'pitr-same-server')
$script:TokenPattern = '\A[a-z0-9][a-z0-9-]{0,63}\z'
$script:ManagedInstancePattern = '(?i)\A/subscriptions/[0-9a-f-]{36}/resourceGroups/[A-Za-z0-9._()-]{1,90}/providers/Microsoft\.Sql/managedInstances/[A-Za-z0-9-]{1,63}\z'

# Every call of the provider, with the Azure action that it needs and the kind of scope that grants it: source is a right that the customer grants and that the
# role pre-flight only verifies (the reads of the source and of the subscription, and the managed instance), twin is the twin group, where the identity of the
# run has its own role. Verify says whether the role pre-flight asks for the action (the probe itself and the Resource Graph query, made only when no option
# names the source, are not asked for). The calls of the cleanup are made by the executor and by the handlers, not by this script: their actions are in
# SqlCleanupActions. The descriptor lists the roles that these two tables give, and a test keeps them equal.
$script:SqlCalls = @(
    @{ Name = 'resource-graph'; Group = 'restore'; Method = 'POST'; Pattern = '/providers/Microsoft.ResourceGraph/resources'; Action = 'Microsoft.ResourceGraph/resources/read'; Scope = 'source'; Verify = $false }
    @{ Name = 'permissions'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Authorization/permissions'; Action = 'Microsoft.Authorization/permissions/read'; Scope = 'source'; Verify = $false }
    @{ Name = 'source-database'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/servers/*/databases/*'; Action = 'Microsoft.Sql/servers/databases/read'; Scope = 'source'; Verify = $true }
    @{ Name = 'source-short-term-policy'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/servers/*/databases/*/backupShortTermRetentionPolicies/default'; Action = 'Microsoft.Sql/servers/databases/backupShortTermRetentionPolicies/read'; Scope = 'source'; Verify = $true }
    @{ Name = 'source-long-term-policy'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/servers/*/databases/*/backupLongTermRetentionPolicies/default'; Action = 'Microsoft.Sql/servers/databases/backupLongTermRetentionPolicies/read'; Scope = 'source'; Verify = $true }
    @{ Name = 'long-term-retention-backups'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/locations/*/longTermRetentionServers/*/longTermRetentionDatabases/*/longTermRetentionBackups'; Action = 'Microsoft.Sql/locations/longTermRetentionServers/longTermRetentionDatabases/longTermRetentionBackups/read'; Scope = 'source'; Verify = $true }
    @{ Name = 'recoverable-databases'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/servers/*/recoverableDatabases'; Action = 'Microsoft.Sql/servers/recoverableDatabases/read'; Scope = 'source'; Verify = $true }
    @{ Name = 'capabilities'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/locations/*/capabilities'; Action = 'Microsoft.Sql/locations/capabilities/read'; Scope = 'source'; Verify = $true }
    @{ Name = 'tags-read'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Resources/tags/default'; Action = 'Microsoft.Resources/tags/read'; Scope = 'twin'; Verify = $true }
    @{ Name = 'twin-network-read'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Network/virtualNetworks/*'; Action = 'Microsoft.Network/virtualNetworks/read'; Scope = 'twin'; Verify = $true }
    @{ Name = 'server-read'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/servers/*'; Action = 'Microsoft.Sql/servers/read'; Scope = 'twin'; Verify = $true }
    @{ Name = 'server-write'; Group = 'restore'; Method = 'PUT'; Pattern = '*/providers/Microsoft.Sql/servers/*'; Action = 'Microsoft.Sql/servers/write'; Scope = 'twin'; Verify = $true }
    @{ Name = 'database-read'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/servers/*/databases/*'; Action = 'Microsoft.Sql/servers/databases/read'; Scope = 'twin'; Verify = $true }
    @{ Name = 'database-write'; Group = 'restore'; Method = 'PUT'; Pattern = '*/providers/Microsoft.Sql/servers/*/databases/*'; Action = 'Microsoft.Sql/servers/databases/write'; Scope = 'twin'; Verify = $true }
    @{ Name = 'database-operations'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/servers/*/databases/*/operations'; Action = 'Microsoft.Sql/servers/databases/operations/read'; Scope = 'twin'; Verify = $true }
    @{ Name = 'server-firewall-rules'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/servers/*/firewallRules'; Action = 'Microsoft.Sql/servers/firewallRules/read'; Scope = 'twin'; Verify = $true }
    @{ Name = 'server-network-rules'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/servers/*/virtualNetworkRules'; Action = 'Microsoft.Sql/servers/virtualNetworkRules/read'; Scope = 'twin'; Verify = $true }
    @{ Name = 'zone-read'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Network/privateDnsZones/*'; Action = 'Microsoft.Network/privateDnsZones/read'; Scope = 'twin'; Verify = $true }
    @{ Name = 'zone-write'; Group = 'restore'; Method = 'PUT'; Pattern = '*/providers/Microsoft.Network/privateDnsZones/*'; Action = 'Microsoft.Network/privateDnsZones/write'; Scope = 'twin'; Verify = $true }
    @{ Name = 'zone-links-read'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Network/privateDnsZones/*/virtualNetworkLinks'; Action = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks/read'; Scope = 'twin'; Verify = $true }
    @{ Name = 'zone-link-write'; Group = 'restore'; Method = 'PUT'; Pattern = '*/providers/Microsoft.Network/privateDnsZones/*/virtualNetworkLinks/*'; Action = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks/write'; Scope = 'twin'; Verify = $true }
    @{ Name = 'endpoint-read'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Network/privateEndpoints/*'; Action = 'Microsoft.Network/privateEndpoints/read'; Scope = 'twin'; Verify = $true }
    @{ Name = 'endpoint-write'; Group = 'restore'; Method = 'PUT'; Pattern = '*/providers/Microsoft.Network/privateEndpoints/*'; Action = 'Microsoft.Network/privateEndpoints/write'; Scope = 'twin'; Verify = $true }
    @{ Name = 'zone-group-read'; Group = 'restore'; Method = 'GET'; Pattern = '*/providers/Microsoft.Network/privateEndpoints/*/privateDnsZoneGroups/default'; Action = 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups/read'; Scope = 'twin'; Verify = $true }
    @{ Name = 'zone-group-write'; Group = 'restore'; Method = 'PUT'; Pattern = '*/providers/Microsoft.Network/privateEndpoints/*/privateDnsZoneGroups/default'; Action = 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups/write'; Scope = 'twin'; Verify = $true }
    @{ Name = 'mi-source-database'; Group = 'managed-instance'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/managedInstances/*/databases/*'; Action = 'Microsoft.Sql/managedInstances/databases/read'; Scope = 'source'; Verify = $true }
    @{ Name = 'mi-source-backups'; Group = 'managed-instance'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/locations/*/longTermRetentionManagedInstances/*/longTermRetentionDatabases/*/longTermRetentionManagedInstanceBackups'; Action = 'Microsoft.Sql/locations/longTermRetentionManagedInstances/longTermRetentionDatabases/longTermRetentionManagedInstanceBackups/read'; Scope = 'source'; Verify = $true }
    @{ Name = 'mi-target-instance'; Group = 'managed-instance'; Method = 'GET'; Pattern = '*/providers/Microsoft.Sql/managedInstances/*'; Action = 'Microsoft.Sql/managedInstances/read'; Scope = 'source'; Verify = $true }
    @{ Name = 'mi-target-database-write'; Group = 'managed-instance'; Method = 'PUT'; Pattern = '*/providers/Microsoft.Sql/managedInstances/*/databases/*'; Action = 'Microsoft.Sql/managedInstances/databases/write'; Scope = 'source'; Verify = $true }
)

# The actions that the cleanup needs and that the role pre-flight asks for, so that a restore never starts that could not be removed: the removals go through the
# executor of the stage-module framework and the handlers (the twin group), and through the handler of the database for a managed instance (the customer's right on the instance).
$script:SqlCleanupActions = @{
    twin    = @('Microsoft.Sql/servers/delete', 'Microsoft.Sql/servers/databases/delete', 'Microsoft.Network/privateEndpoints/delete', 'Microsoft.Network/privateDnsZones/delete', 'Microsoft.Network/privateDnsZones/virtualNetworkLinks/delete')
    managed = @('Microsoft.Sql/managedInstances/databases/delete')
}

# ---- members, texts and times ----

function Get-SqlMember {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-SqlPath {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string[]]$Path)

    $current = $InputObject
    foreach ($name in $Path) {
        $current = Get-SqlMember -InputObject $current -Name $name
        if ($null -eq $current) { return $null }
    }
    , $current
}

function Get-SqlList {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return , @() }
    , @($Value)
}

function ConvertTo-SqlInstant {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        return $Value.ToUniversalTime()
    }
    if ($Value -isnot [string]) { return $null }
    $shape = '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,7})?(Z|[+-][0-9]{2}:[0-9]{2})\z'
    if (-not [regex]::IsMatch($Value, $shape, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
    $formats = [string[]]@("yyyy-MM-dd'T'HH:mm:ssK", "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFK")
    $parsed = [datetimeoffset]::MinValue
    if ([datetimeoffset]::TryParseExact($Value, $formats, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $parsed.UtcDateTime }
    $null
}

function Format-SqlInstant {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Value)

    $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-SqlRegion {
    [CmdletBinding()]
    param([AllowNull()][object]$Text)

    if ($Text -isnot [string]) { return $null }
    $normal = $Text.Replace(' ', '').ToLowerInvariant()
    if ([regex]::IsMatch($normal, '\A[a-z0-9]{2,40}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $normal }
    $null
}

function ConvertTo-SqlByteCount {
    [CmdletBinding()]
    param([AllowNull()][object]$Size)

    $limit = Get-SqlMember -InputObject $Size -Name 'limit'
    $unit = Get-SqlMember -InputObject $Size -Name 'unit'
    if ($unit -isnot [string]) { return $null }
    if ($limit -isnot [int] -and $limit -isnot [long] -and $limit -isnot [double] -and $limit -isnot [decimal]) { return $null }
    $number = [double]$limit
    if ([double]::IsNaN($number) -or [double]::IsInfinity($number) -or $number -lt 0) { return $null }
    $factor = switch -CaseSensitive ($unit.ToLowerInvariant()) {
        'megabytes' { 1048576 }
        'gigabytes' { 1073741824 }
        'terabytes' { 1099511627776 }
        'petabytes' { 1125899906842624 }
        default { 0 }
    }
    if ($factor -eq 0) { return $null }
    [long][math]::Floor($number * $factor)
}

function Get-SqlDeadline {
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][AllowNull()][object]$Context, [Parameter(Mandatory)][datetime]$Started, [Parameter(Mandatory)][double]$TimeoutMinutes)

    $own = $Started.ToUniversalTime().AddMinutes($TimeoutMinutes)
    $given = Get-SqlMember -InputObject $Context -Name 'DeadlineUtc'
    if ($given -is [datetime]) {
        $theirs = $given.ToUniversalTime()
        if ($theirs -lt $own) { return $theirs }
    }
    $own
}

function ConvertTo-SqlNextRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Link,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ApiVersion
    )

    $uri = $null
    if (-not [System.Uri]::TryCreate($Link, [System.UriKind]::Absolute, [ref]$uri)) { return $null }
    if ($uri.Scheme -cne 'https' -or -not [string]::Equals($uri.Host, 'management.azure.com', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    if ($uri.Port -ne 443 -or $uri.UserInfo.Length -gt 0 -or $uri.Fragment.Length -gt 0) { return $null }
    $linkPath = $uri.AbsolutePath
    if (-not [regex]::IsMatch($linkPath, '\A[A-Za-z0-9/._;-]+\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
    $isSame = [string]::Equals($linkPath, $Path, [System.StringComparison]::OrdinalIgnoreCase)
    if (-not $isSame -and -not $linkPath.StartsWith($Path + '/', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $parameters = @{}
    foreach ($pair in $uri.Query.TrimStart('?').Split('&')) {
        if ($pair.Length -eq 0) { continue }
        $at = $pair.IndexOf('=', [System.StringComparison]::Ordinal)
        if ($at -lt 1) { return $null }
        $name = [System.Uri]::UnescapeDataString($pair.Substring(0, $at))
        if ($parameters.ContainsKey($name)) { return $null }
        $parameters[$name] = [System.Uri]::UnescapeDataString($pair.Substring($at + 1))
    }
    if (-not $parameters.ContainsKey('api-version') -or -not [string]::Equals([string]$parameters['api-version'], $ApiVersion, [System.StringComparison]::Ordinal)) { return $null }
    $parameters.Remove('api-version')
    [pscustomobject]@{ Uri = ('{0}?api-version={1}' -f $linkPath, $ApiVersion); Parameter = $parameters }
}

# ---- checks, errors and results ----

function New-SqlCheck {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][ValidateSet('pass', 'unavailable')][string]$State, [AllowNull()][string]$Reason)

    $text = $(if ($State -ceq 'pass') { $null } else { $Reason })
    [pscustomobject]@{ id = $Id; state = $State; reason = $text }
}

function New-SqlError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an error record in memory.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Message, [string]$Reason = '')

    $exception = [System.InvalidOperationException]::new($Message)
    if ($Reason.Length -gt 0) { $exception.Data['Reason'] = $Reason }
    [System.Management.Automation.ErrorRecord]::new($exception, $Id, [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

# The closed reason that a typed error carries: the Reason member of the exceptions of the shared module, or the Reason entry of the data of an error that this
# script raises. Anything that is not a token is no reason.
function Get-SqlReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $reason = Get-SqlMember -InputObject $ErrorRecord.Exception -Name 'Reason'
    if ($reason -isnot [string]) { $reason = $ErrorRecord.Exception.Data['Reason'] }
    if ($reason -is [string] -and [regex]::IsMatch($reason, $script:TokenPattern)) { return $reason }
    $null
}

# A failure is told by its id, the closed reason of a typed error and the status and the service code of a failed call, and never by a message or a value.
function Get-SqlFailureDetail {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $id = [string]$ErrorRecord.FullyQualifiedErrorId
    $text = $(if ([regex]::IsMatch($id, '\A[A-Za-z][A-Za-z0-9_.-]{0,63}\z')) { $id } else { 'error' })
    $reason = Get-SqlReason -ErrorRecord $ErrorRecord
    if ($null -ne $reason) { $text += ' (' + $reason + ')' }
    $status = Get-SqlMember -InputObject $ErrorRecord.Exception -Name 'StatusCode'
    if ($status -is [int]) { $text += ', status ' + [string]$status }
    $code = Get-SqlMember -InputObject $ErrorRecord.Exception -Name 'ServiceErrorCode'
    if ($code -is [string] -and [regex]::IsMatch($code, '\A[A-Za-z0-9_.-]{1,64}\z')) { $text += ', service code ' + $code }
    $text
}

# ---- Azure ----

function Invoke-SqlGet {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Id, [string]$Service = 'azure-sql-restore')

    Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $Id, (Get-DataRestoreApiVersion -Service $Service)) -Method GET
}

# One read of an id: { Exists, Body }. A 404 is not an error here; every other failure reaches the caller.
function Get-SqlOptional {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Id, [string]$Service = 'azure-sql-restore')

    try { $body = Invoke-SqlGet -Context $Context -Id $Id -Service $Service }
    catch {
        $status = Get-SqlMember -InputObject $_.Exception -Name 'StatusCode'
        if ([string]::Equals($_.FullyQualifiedErrorId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal) -and $status -is [int] -and $status -eq 404) {
            return [pscustomobject]@{ Exists = $false; Body = $null }
        }
        throw
    }
    [pscustomobject]@{ Exists = $true; Body = $body }
}

# A list that can page, read by one bounded loop: at most PageCap pages and ItemCap items, and a next link only on the Resource Manager host, over https, on the
# path of the list and with the same api-version (a list that cannot be read completely is an error, never a shorter list).
function Read-SqlList {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Path)

    $version = Get-DataRestoreApiVersion -Service 'azure-sql-restore'
    $items = [System.Collections.Generic.List[object]]::new()
    $uri = '{0}?api-version={1}' -f $Path, $version
    $parameters = $null
    for ($page = 1; $page -le $script:PageCap; $page++) {
        if ($null -eq $parameters) { $answer = Invoke-ScanAzRest -Context $Context -Uri $uri -Method GET }
        else { $answer = Invoke-ScanAzRest -Context $Context -Uri $uri -Method GET -UriParameter $parameters }
        $value = Get-SqlMember -InputObject $answer -Name 'value'
        if ($null -eq $value) { throw (New-SqlError -Id 'SqlListUnreadable' -Message 'The answer of a list has no value member.') }
        foreach ($item in @($value)) { $items.Add($item) }
        if ($items.Count -gt $script:ItemCap) { throw (New-SqlError -Id 'SqlListTooLong' -Message ('A list holds more than {0} items.' -f $script:ItemCap)) }
        $link = Get-SqlMember -InputObject $answer -Name 'nextLink'
        if ($link -isnot [string] -or $link.Length -eq 0) { return , $items.ToArray() }
        $next = ConvertTo-SqlNextRequest -Link $link -Path $Path -ApiVersion $version
        if ($null -eq $next) { throw (New-SqlError -Id 'SqlListLinkRefused' -Message 'A list names a next link that is not followed (another host, another path or another api-version).') }
        $uri = $next.Uri
        $parameters = $next.Parameter
    }
    throw (New-SqlError -Id 'SqlListPageCap' -Message ('A list has more than {0} pages.' -f $script:PageCap))
}

# The one write of the provider: asked of Assert-DataRestoreWriteTarget first, always.
function Invoke-SqlPut {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][System.Collections.IDictionary]$Body)

    Assert-DataRestoreWriteTarget -Context $Context -ResourceId $Id
    [void](Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $Id, (Get-DataRestoreApiVersion -Service 'azure-sql-restore')) -Method PUT -Body $Body)
}

# The ref comes before the call that creates its resource, and once: a resumed run finds it in the context.
function Add-SqlCleanupRef {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It records a ref in the context and changes nothing in Azure.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$ResourceId, [switch]$Adopted)

    $recorded = $null
    foreach ($entry in @($Context.Restore.CleanupRefs)) {
        $sameKind = [string]::Equals([string](Get-SqlMember -InputObject $entry -Name 'kind'), $Kind, [System.StringComparison]::Ordinal)
        $sameId = [string]::Equals([string](Get-SqlMember -InputObject $entry -Name 'resourceId'), $ResourceId, [System.StringComparison]::OrdinalIgnoreCase)
        if ($sameKind -and $sameId) { $recorded = $entry; break }
    }
    if ($null -eq $recorded) {
        [void](Add-RestoreCleanupRef -Context $Context -Kind $Kind -ResourceId $ResourceId)
        $recorded = @($Context.Restore.CleanupRefs | Where-Object { [string]::Equals([string](Get-SqlMember -InputObject $_ -Name 'kind'), $Kind, [System.StringComparison]::Ordinal) -and [string]::Equals([string](Get-SqlMember -InputObject $_ -Name 'resourceId'), $ResourceId, [System.StringComparison]::OrdinalIgnoreCase) })[0]
    }
    $hasAdopted = $null -ne (Get-SqlMember -InputObject $recorded -Name 'adopted')
    if ($Adopted -or $hasAdopted) { [void](Set-RestoreCleanupProof -Context $Context -Kind $Kind -ResourceId $ResourceId -Proof @{ adopted = [bool]$Adopted }) }
}

function Invoke-SqlCreate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$ResourceId,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Body
    )

    Assert-DataRestoreWriteTarget -Context $Context -ResourceId $ResourceId
    Add-SqlCleanupRef -Context $Context -Kind $Kind -ResourceId $ResourceId
    Invoke-SqlPut -Context $Context -Id $ResourceId -Body $Body
}

# What a resource of the name of this run is: absent, adopt (the proof says this run created it) or foreign (it exists and this run did not create it).
function Get-SqlExisting {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$ResourceId)

    $read = Get-SqlOptional -Context $Context -Id $ResourceId
    if (-not $read.Exists) { return [pscustomobject]@{ State = 'absent'; Body = $null } }
    $ref = [pscustomobject]@{ kind = $Kind; resourceId = $ResourceId; createdByRunId = [string]$Context.RunId }
    $proof = Test-DataRestoreRunProvenance -Ref $ref -Context $Context
    if (-not $proof.exists) { return [pscustomobject]@{ State = 'absent'; Body = $null } }
    if ($proof.proven) { return [pscustomobject]@{ State = 'adopt'; Body = $read.Body } }
    [pscustomobject]@{ State = 'foreign'; Body = $read.Body }
}

# ---- the options, the request and the twin ----

function Get-SqlTwin {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    [pscustomobject]@{
        Subscription = [string]$Context.Twin.SubscriptionId
        Group        = [string]$Context.Twin.ResourceGroup
        Region       = [string]$Context.Twin.Region
        VnetId       = [string]$Context.Twin.VnetId
    }
}

# The options as the provider reads them, checked: { Problems, Managed, InstanceId, Sku, SourceResourceId, AdminObjectId, PollSeconds, TimeoutMinutes }.
function Test-SqlOption {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Option)

    $problems = [System.Collections.Generic.List[string]]::new()
    $managed = $false
    $kind = $Option['targetKind']
    if ($null -ne $kind) {
        if ($kind -isnot [string] -or ($kind -cne 'sql-server' -and $kind -cne 'managed-instance')) { $problems.Add('options.targetKind is not sql-server or managed-instance.') }
        elseif ($kind -ceq 'managed-instance') { $managed = $true }
    }
    $instance = $Option['targetManagedInstanceId']
    if ($managed) {
        if ($instance -isnot [string] -or -not [regex]::IsMatch($instance, $script:ManagedInstancePattern)) {
            $problems.Add('options.targetManagedInstanceId is not the id of a SQL managed instance.')
        }
    }
    elseif ($null -ne $instance) { $problems.Add('options.targetManagedInstanceId is given, but options.targetKind is not managed-instance.') }
    $sku = $Option['sku']
    if ($null -ne $sku -and ($sku -isnot [string] -or -not [regex]::IsMatch($sku, '\A[A-Za-z][A-Za-z0-9_]{0,31}\z'))) { $problems.Add('options.sku is not the name of a service objective.') }
    elseif ($managed -and $null -ne $sku) { $problems.Add('options.sku applies to a database on a new server and not to a managed instance.') }
    $poll = $script:PollDefault
    $given = $Option['pollSeconds']
    if ($null -ne $given) {
        if (($given -is [int] -or $given -is [long]) -and $given -ge 1 -and $given -le 3600) { $poll = [int]$given }
        else { $problems.Add('options.pollSeconds is not a whole number from 1 to 3600.') }
    }
    $timeout = $script:TimeoutDefault
    $limit = $Option['timeoutMinutes']
    if ($null -ne $limit) {
        if (($limit -is [int] -or $limit -is [long]) -and $limit -ge 1 -and $limit -le 1440) { $timeout = [int]$limit }
        else { $problems.Add('options.timeoutMinutes is not a whole number from 1 to 1440.') }
    }
    [pscustomobject]@{
        Problems         = $problems.ToArray()
        Managed          = $managed
        InstanceId       = $(if ($managed -and $instance -is [string]) { $instance } else { $null })
        Sku              = $(if ($sku -is [string]) { $sku } else { $null })
        SourceResourceId = $Option['sourceResourceId']
        AdminObjectId    = $Option['adminObjectId']
        PollSeconds      = $poll
        TimeoutMinutes   = $timeout
    }
}

function Get-SqlRequest {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $recovery = Get-SqlMember -InputObject $Context.Restore -Name 'RecoveryPoint'
    $at = Get-SqlMember -InputObject $recovery -Name 'at'
    if ($null -eq $at -or ($at -is [string] -and $at.Length -eq 0)) { return [pscustomobject]@{ Kind = 'latest'; At = $null; Problem = $null } }
    $instant = ConvertTo-SqlInstant -Value $at
    if ($null -eq $instant) {
        return [pscustomobject]@{ Kind = 'point'; At = $null; Problem = 'Context.Restore.RecoveryPoint.at is not ISO 8601 text with Z or an offset, nor a UTC or local date time.' }
    }
    [pscustomobject]@{ Kind = 'point'; At = $instant; Problem = $null }
}

# ---- the capabilities, the service objective and the recovery point ----

# The service objectives that a location offers: { Name, Edition, Sku, MaxBytes }, a disabled one left out, the maximum size from the sizes that are readable.
function Get-SqlObjective {
    [CmdletBinding()]
    param([AllowNull()][object]$Capabilities)

    $found = [System.Collections.Generic.List[object]]::new()
    foreach ($version in (Get-SqlList -Value (Get-SqlMember -InputObject $Capabilities -Name 'supportedServerVersions'))) {
        foreach ($edition in (Get-SqlList -Value (Get-SqlMember -InputObject $version -Name 'supportedEditions'))) {
            $editionName = Get-SqlMember -InputObject $edition -Name 'name'
            $editionStatus = Get-SqlMember -InputObject $edition -Name 'status'
            foreach ($objective in (Get-SqlList -Value (Get-SqlMember -InputObject $edition -Name 'supportedServiceLevelObjectives'))) {
                $name = Get-SqlMember -InputObject $objective -Name 'name'
                $status = Get-SqlMember -InputObject $objective -Name 'status'
                if ($name -isnot [string] -or $editionName -isnot [string]) { continue }
                if (($editionStatus -is [string] -and $editionStatus -ieq 'Disabled') -or ($status -is [string] -and $status -ieq 'Disabled')) { continue }
                $largest = $null
                foreach ($size in (Get-SqlList -Value (Get-SqlMember -InputObject $objective -Name 'supportedMaxSizes'))) {
                    $sizeStatus = Get-SqlMember -InputObject $size -Name 'status'
                    if ($sizeStatus -is [string] -and $sizeStatus -ieq 'Disabled') { continue }
                    $bytes = ConvertTo-SqlByteCount -Size (Get-SqlMember -InputObject $size -Name 'maxValue')
                    if ($null -ne $bytes -and ($null -eq $largest -or $bytes -gt $largest)) { $largest = $bytes }
                }
                $sku = [ordered]@{}
                $given = Get-SqlMember -InputObject $objective -Name 'sku'
                foreach ($member in 'name', 'tier', 'family', 'capacity') {
                    $value = Get-SqlMember -InputObject $given -Name $member
                    if ($value -is [string] -or $value -is [int] -or $value -is [long]) { $sku[$member] = $value }
                }
                $found.Add([pscustomobject]@{ Name = $name; Edition = $editionName; Sku = $sku; MaxBytes = $largest })
            }
        }
    }
    , $found.ToArray()
}

# The service objective of the restored database: { Objective } or { Problem } (a sentence that names options.sku).
function Select-SqlObjective {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Objective,
        [Parameter(Mandatory)][long]$SourceBytes,
        [Parameter(Mandatory)][bool]$Hyperscale,
        [AllowNull()][string]$Named
    )

    if (-not [string]::IsNullOrEmpty($Named)) {
        $match = @($Objective | Where-Object { [string]::Equals($_.Name, $Named, [System.StringComparison]::Ordinal) })
        if ($match.Count -eq 0) { return [pscustomobject]@{ Objective = $null; Problem = 'options.sku names a service objective that the location does not offer, or that is disabled.' } }
        if ($null -eq $match[0].MaxBytes -or $match[0].MaxBytes -lt $SourceBytes) { return [pscustomobject]@{ Objective = $null; Problem = 'options.sku names a service objective that cannot hold the maximum size of the source database.' } }
        if ($Hyperscale -and -not [string]::Equals($match[0].Edition, 'Hyperscale', [System.StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{ Objective = $null; Problem = 'options.sku names a service objective that is not Hyperscale, and a Hyperscale database restores only to Hyperscale.' }
        }
        return [pscustomobject]@{ Objective = $match[0]; Problem = $null }
    }
    if ($Hyperscale) { return [pscustomobject]@{ Objective = $null; Problem = 'The source is a Hyperscale database, which restores only to Hyperscale: name a Hyperscale service objective in options.sku.' } }
    foreach ($name in 'Basic', 'S0') {
        $match = @($Objective | Where-Object { [string]::Equals($_.Name, $name, [System.StringComparison]::Ordinal) })
        if ($match.Count -gt 0 -and $null -ne $match[0].MaxBytes -and $match[0].MaxBytes -ge $SourceBytes) { return [pscustomobject]@{ Objective = $match[0]; Problem = $null } }
    }
    [pscustomobject]@{ Objective = $null; Problem = 'Neither Basic (up to 2 GB) nor S0 (up to 250 GB) holds the maximum size of the source database: name a service objective in options.sku.' }
}

# The recovery point of the request: { Ok = $true, Mode, CreateMode, Reference, PointId, PointInTime, CreatedAt, Tier, Source, Consistency, RecoveryId } or
# { Ok = $false, Id, Reason } where Id is retention, pitr-same-server or customer-config.
function Select-SqlPoint {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Fact)

    $latest = ($Fact.Request.Kind -ceq 'latest')
    $backups = @($Fact.Backups | Sort-Object -Property Time -Descending)
    $stop = { param($Id, $Reason) [pscustomobject]@{ Ok = $false; Id = $Id; Reason = $Reason } }
    $fromBackup = {
        param($Backup)
        [pscustomobject]@{ Ok = $true; Mode = 'ltr'; CreateMode = 'RestoreLongTermRetentionBackup'; Reference = $Backup.Id; PointId = $Backup.Id; PointInTime = $null; CreatedAt = $Backup.Time; Tier = 'vault'; Source = 'long-term-retention'; Consistency = 'unknown'; RecoveryId = $Backup.Id }
    }
    $fromInstant = {
        param($Instant)
        [pscustomobject]@{
            Ok = $true; Mode = 'pitr'; CreateMode = 'PointInTimeRestore'; Reference = $Fact.SourceId; PointId = $null; PointInTime = $Instant; CreatedAt = $Instant; Tier = 'pitr'; Source = 'pitr'; Consistency = 'unknown'
            RecoveryId = ('{0}/restorePoints/{1}' -f $Fact.SourceId, $Instant.ToString("yyyyMMdd'T'HHmmss'Z'", [System.Globalization.CultureInfo]::InvariantCulture))
        }
    }
    $now = [datetime]$Fact.Now
    $window = $(if ($Fact.WindowDays -gt 0) { [timespan]::FromDays($Fact.WindowDays) } elseif ($null -ne $Fact.Earliest -and $Fact.Earliest -lt $now) { $now - $Fact.Earliest } else { [timespan]::FromDays(1) })

    if ($Fact.Managed) {
        if ($latest -or $Fact.Request.At -le $now) {
            $at = $(if ($latest) { $now } else { $Fact.Request.At })
            $check = Test-DataRestoreWindow -RequestedAt $at -EarliestAt $Fact.Earliest -LatestAt $now -Window $window
            if ($check.state -ceq 'pass') { return (& $fromInstant ([datetime]::new($at.Ticks - ($at.Ticks % [timespan]::TicksPerSecond), [System.DateTimeKind]::Utc))) }
        }
        if ($latest) { if ($backups.Count -gt 0) { return (& $fromBackup $backups[0]) } }
        else {
            $before = @($backups | Where-Object { $_.Time -le $Fact.Request.At })
            if ($before.Count -gt 0) { return (& $fromBackup $before[0]) }
        }
        $sentence = $(if ($latest) { 'The managed-instance database has no restore point in its short-term window and no long-term retention backup is listed.' } else { (Test-DataRestoreWindow -RequestedAt $Fact.Request.At -EarliestAt $Fact.Earliest -LatestAt $now -Window $window).reason + ' ' + (Get-SqlBackupSentence -Backup $backups) })
        return (& $stop 'retention' $sentence)
    }

    if ($latest) {
        if ($Fact.Geo -and $null -ne $Fact.RecoverableId -and $null -ne $Fact.RecoverableAt) {
            return [pscustomobject]@{ Ok = $true; Mode = 'geo'; CreateMode = 'Recovery'; Reference = $Fact.RecoverableId; PointId = $Fact.RecoverableId; PointInTime = $null; CreatedAt = $Fact.RecoverableAt; Tier = 'pitr'; Source = 'geo-backup'; Consistency = 'application'; RecoveryId = $Fact.RecoverableId }
        }
        if ($backups.Count -gt 0) { return (& $fromBackup $backups[0]) }
        if ($Fact.Geo -or $Fact.Policy) {
            return (& $stop 'retention' 'No eligible restore point is listed yet: the source lists no recoverable database for a geo-restore and no long-term retention backup (the first long-term retention backup can take up to seven days after a policy is configured).')
        }
        return (& $stop 'customer-config' 'The source database keeps neither geo-redundant or geo-zone-redundant backup storage nor a long-term retention policy, so no point of it can be restored into another server: the customer enables one of them on the source (Forge changes nothing).')
    }

    $requested = $Fact.Request.At
    if ($requested -gt $now) { return (& $stop 'retention' (Test-DataRestoreWindow -RequestedAt $requested -EarliestAt $Fact.Earliest -LatestAt $now -Window $window).reason) }
    $before = @($backups | Where-Object { $_.Time -le $requested })
    if ($before.Count -gt 0) { return (& $fromBackup $before[0]) }
    $check = Test-DataRestoreWindow -RequestedAt $requested -EarliestAt $Fact.Earliest -LatestAt $now -Window $window
    if ($check.state -ceq 'pass') {
        return (& $stop 'pitr-same-server' ('The requested time lies in the short-term retention window of the source database (earliest restore point {0}), and Azure SQL Database restores a point in time only onto the source server, which Forge never writes to: a twin restore needs a long-term retention backup at or before that time (none is listed) or a geo-restore of the latest point.' -f (Format-SqlInstant -Value $Fact.Earliest)))
    }
    & $stop 'retention' ($check.reason + ' ' + (Get-SqlBackupSentence -Backup $backups))
}

function Get-SqlBackupSentence {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Backup)

    if ($Backup.Count -eq 0) { return 'No long-term retention backup is listed.' }
    'No long-term retention backup is at or before that time: the oldest listed is {0}.' -f (Format-SqlInstant -Value $Backup[-1].Time)
}

# ---- the plan: the pre-flight and what the restore takes from it ----

# A managed instance as the target: it has to be a place where Forge writes (the guard of the module decides, from the context alone), to exist, to be ready and
# to lie in the region of the twin. Anything else is unavailable(target-group), and a region that differs is unavailable(region) once the region is judged.
function Add-SqlInstanceCheck {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    $instanceId = $State.Plan.TargetInstanceId
    if ($null -eq $instanceId) { return }
    $problem = $null
    try { Assert-DataRestoreWriteTarget -Context $State.Context -ResourceId ($instanceId + '/databases/' + $State.Plan.DatabaseName) }
    catch {
        $closed = Get-SqlMember -InputObject $_.Exception -Name 'Reason'
        $problem = 'The managed instance is not a place where Forge writes' + $(if ($closed -is [string] -and [regex]::IsMatch($closed, $script:TokenPattern)) { ' (' + $closed + ')' } else { '' }) + '.'
    }
    if ($null -eq $problem) {
        $read = Get-SqlOptional -Context $State.Context -Id $instanceId
        $ready = $(if ($read.Exists) { Get-SqlPath -InputObject $read.Body -Path @('properties', 'state') } else { $null })
        if (-not $read.Exists) { $problem = 'The managed instance does not exist.' }
        elseif ($ready -isnot [string] -or -not [string]::Equals($ready, 'Ready', [System.StringComparison]::Ordinal)) { $problem = 'The managed instance is not ready.' }
        else {
            $location = ConvertTo-SqlRegion -Text (Get-SqlMember -InputObject $read.Body -Name 'location')
            if ($null -eq $location -or $location -cne (ConvertTo-SqlRegion -Text $State.Plan.Twin.Region)) { $State.InstanceRegionProblem = 'The managed instance is not in the region of the twin.' }
        }
    }
    if ($null -ne $problem) { $State.Checks['target-group'] = New-SqlCheck -Id 'target-group' -State 'unavailable' -Reason $problem }
}

# The private endpoint of a server goes into the one subnet of the twin network whose name ends -pe: the same rule as New-DataRestorePrivateAccess, asked before the
# restore starts and not after it (a test keeps the two equal).
function Add-SqlEndpointSubnetCheck {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    $read = Get-SqlOptional -Context $State.Context -Id $State.Plan.Twin.VnetId -Service 'private-access'
    $reason = $null
    if (-not $read.Exists) { $reason = 'The virtual network of the twin does not exist.' }
    else {
        $found = 0
        foreach ($subnet in (Get-SqlList -Value (Get-SqlPath -InputObject $read.Body -Path @('properties', 'subnets')))) {
            $name = Get-SqlMember -InputObject $subnet -Name 'name'
            if ($name -is [string] -and [regex]::IsMatch($name, '\A[A-Za-z0-9._()-]{1,253}\z') -and $name.EndsWith('-pe', [System.StringComparison]::Ordinal)) { $found++ }
        }
        if ($found -eq 0) { $reason = 'The virtual network of the twin has no subnet whose name ends -pe, so the private endpoint has no place.' }
        elseif ($found -gt 1) { $reason = 'The virtual network of the twin has several subnets whose name ends -pe, so the private endpoint has no single place.' }
    }
    if ($null -ne $reason) { $State.Checks['target-vnet'] = New-SqlCheck -Id 'target-vnet' -State 'unavailable' -Reason $reason }
}

function Add-SqlTargetCheck {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    $ids = @('target-group')
    if (-not $State.Plan.Managed) { $ids += 'target-vnet' }
    $core = Test-RestorePreflight -Context $State.Context -Checks $ids
    foreach ($check in $core.checks) { $State.Checks[[string]$check.id] = New-SqlCheck -Id ([string]$check.id) -State ([string]$check.state) -Reason $check.reason }
    if ($State.Plan.Managed) { Add-SqlInstanceCheck -State $State }
    elseif ($State.Checks['target-vnet'].state -ceq 'pass') { Add-SqlEndpointSubnetCheck -State $State }
}

# The source: the one database of options.sourceResourceId (or of the production group), the administrator of a new server, and the subscription of the source.
function Add-SqlSourceCheck {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    $type = $(if ($State.Plan.Managed) { 'Microsoft.Sql/managedInstances/databases' } else { 'Microsoft.Sql/servers/databases' })
    $source = Resolve-DataRestoreSource -Context $State.Context -Options @{ sourceResourceId = $State.Options.SourceResourceId } -ResourceType $type
    if ($source.state -ceq 'unavailable') { $State.Config.Add([string]$source.reason); $State.Stop = $true }
    else { $State.Plan.SourceId = [string]$source.resourceId }
    if (-not $State.Plan.Managed) {
        $admin = Resolve-RestoreAdminPrincipal -Options @{ adminObjectId = $State.Options.AdminObjectId } -Context $State.Context
        if ($admin.state -ceq 'unavailable') { $State.Config.Add([string]$admin.reason) }
        else { $State.Plan.AdminObjectId = [string]$admin.objectId }
    }
    if ($null -eq $State.Plan.SourceId) { return }
    $sourceSubscription = [regex]::Match($State.Plan.SourceId, '(?i)\A/subscriptions/(?<sub>[^/]+)/').Groups['sub'].Value
    if ([string]::Equals($sourceSubscription, $State.Plan.Twin.Subscription, [System.StringComparison]::OrdinalIgnoreCase)) { $State.Checks['csr-constraint'] = New-SqlCheck -Id 'csr-constraint' -State 'pass' -Reason $null }
    else { $State.Checks['csr-constraint'] = New-SqlCheck -Id 'csr-constraint' -State 'unavailable' -Reason 'The twin is in another subscription than the source database, and a long-term retention restore and a geo-restore stay in the subscription of the source.' }
}

# The rights that the run needs, scope by scope, from the two constant tables: the reads of the source (source scope), the writes and the removals of the twin group, and
# for a managed instance the rights on the source database and on the target instance that the customer grants.
function Get-SqlRequirement {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    $plan = $State.Plan
    $verified = @($script:SqlCalls | Where-Object { $_.Verify })
    $twinGroup = '/subscriptions/{0}/resourceGroups/{1}' -f $plan.Twin.Subscription, $plan.Twin.Group
    if (-not $plan.Managed) {
        $sourceAction = @($verified | Where-Object { $_.Group -ceq 'restore' -and $_.Scope -ceq 'source' } | ForEach-Object { $_.Action })
        $twinAction = @($verified | Where-Object { $_.Group -ceq 'restore' -and $_.Scope -ceq 'twin' } | ForEach-Object { $_.Action }) + @($script:SqlCleanupActions['twin'])
        return , @(@{ Scope = $plan.SourceId; Action = [string[]]@($sourceAction | Select-Object -Unique) }, @{ Scope = $twinGroup; Action = [string[]]@($twinAction | Select-Object -Unique) })
    }
    $sourceAction = @($verified | Where-Object { $_.Name -like 'mi-source-*' } | ForEach-Object { $_.Action })
    $tagAction = @($verified | Where-Object { $_.Name -ceq 'tags-read' } | ForEach-Object { $_.Action })
    $targetAction = @($verified | Where-Object { $_.Name -like 'mi-target-*' } | ForEach-Object { $_.Action }) + $tagAction + @($script:SqlCleanupActions['managed'])
    , @(
        @{ Scope = $plan.SourceId; Action = [string[]]@($sourceAction | Select-Object -Unique) },
        @{ Scope = $plan.TargetInstanceId; Action = [string[]]@($targetAction | Select-Object -Unique) },
        @{ Scope = $twinGroup; Action = [string[]]$tagAction }
    )
}

function Add-SqlRightCheck {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    if ($State.Plan.Managed -and $null -eq $State.Plan.TargetInstanceId) { return }
    $answer = Test-RestorePreflight -Context $State.Context -Checks @(@{ Id = 'role'; Requirement = (Get-SqlRequirement -State $State) })
    $check = New-SqlCheck -Id 'role' -State ([string]$answer.checks[0].state) -Reason $answer.checks[0].reason
    $State.Checks['role'] = $check
    if ($check.state -ceq 'unavailable') { $State.Stop = $true }
}

# What the source says about its restore points, for a database of a logical server.
function Read-SqlServerSource {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][object]$Document, [Parameter(Mandatory)][string]$Location)

    $context = $State.Context
    $sourceId = $State.Plan.SourceId
    $match = [regex]::Match($sourceId, '(?i)\A(?<server>/subscriptions/(?<sub>[^/]+)/resourceGroups/[^/]+/providers/Microsoft\.Sql/servers/(?<serverName>[^/]+))/databases/(?<name>[^/]+)\z')
    $properties = Get-SqlMember -InputObject $Document -Name 'properties'
    $fact = [pscustomobject]@{
        Request = $State.Request; Now = $State.Now; Managed = $false; SourceId = $sourceId; Geo = $false; Policy = $false; WindowDays = 0; Earliest = $null
        Backups = @(); RecoverableId = $null; RecoverableAt = $null; MaxBytes = $null; Hyperscale = $false
    }
    $storage = Get-SqlMember -InputObject $properties -Name 'currentBackupStorageRedundancy'
    if ($storage -isnot [string]) { $storage = Get-SqlMember -InputObject $properties -Name 'requestedBackupStorageRedundancy' }
    $fact.Geo = ($storage -is [string] -and ($storage -ieq 'Geo' -or $storage -ieq 'GeoZone'))
    $fact.Earliest = ConvertTo-SqlInstant -Value (Get-SqlMember -InputObject $properties -Name 'earliestRestoreDate')
    $size = Get-SqlMember -InputObject $properties -Name 'maxSizeBytes'
    if (($size -is [int] -or $size -is [long]) -and $size -ge 0) { $fact.MaxBytes = [long]$size }
    $tier = Get-SqlPath -InputObject $Document -Path @('sku', 'tier')
    if ($tier -isnot [string]) { $tier = Get-SqlPath -InputObject $properties -Path @('currentSku', 'tier') }
    $fact.Hyperscale = ($tier -is [string] -and $tier -ieq 'Hyperscale')

    $short = Get-SqlOptional -Context $context -Id ($sourceId + '/backupShortTermRetentionPolicies/default')
    $days = $(if ($short.Exists) { Get-SqlPath -InputObject $short.Body -Path @('properties', 'retentionDays') } else { $null })
    if (($days -is [int] -or $days -is [long]) -and $days -gt 0) { $fact.WindowDays = [int]$days }
    $long = Get-SqlOptional -Context $context -Id ($sourceId + '/backupLongTermRetentionPolicies/default')
    if ($long.Exists) {
        foreach ($member in 'weeklyRetention', 'monthlyRetention', 'yearlyRetention') {
            $value = Get-SqlPath -InputObject $long.Body -Path @('properties', $member)
            if ($value -is [string] -and $value.Length -gt 0 -and $value -ine 'PT0S') { $fact.Policy = $true }
        }
    }
    $recoverable = Read-SqlList -Context $context -Path ($match.Groups['server'].Value + '/recoverableDatabases')
    foreach ($item in $recoverable) {
        $name = Get-SqlMember -InputObject $item -Name 'name'
        $id = Get-SqlMember -InputObject $item -Name 'id'
        $at = ConvertTo-SqlInstant -Value (Get-SqlPath -InputObject $item -Path @('properties', 'lastAvailableBackupDate'))
        if ($name -is [string] -and [string]::Equals($name, $match.Groups['name'].Value, [System.StringComparison]::OrdinalIgnoreCase) -and $id -is [string] -and $null -ne $at) { $fact.RecoverableId = $id; $fact.RecoverableAt = $at }
    }
    $path = '/subscriptions/{0}/providers/Microsoft.Sql/locations/{1}/longTermRetentionServers/{2}/longTermRetentionDatabases/{3}/longTermRetentionBackups' -f $match.Groups['sub'].Value, $Location, $match.Groups['serverName'].Value, $match.Groups['name'].Value
    $fact.Backups = ConvertTo-SqlBackup -Item (Read-SqlList -Context $context -Path $path) -Now $State.Now
    $fact
}

# What the source says about its restore points, for a database of a managed instance.
function Read-SqlManagedSource {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State, [Parameter(Mandatory)][object]$Document, [Parameter(Mandatory)][string]$Location)

    $sourceId = $State.Plan.SourceId
    $match = [regex]::Match($sourceId, '(?i)\A/subscriptions/(?<sub>[^/]+)/resourceGroups/[^/]+/providers/Microsoft\.Sql/managedInstances/(?<instance>[^/]+)/databases/(?<name>[^/]+)\z')
    $properties = Get-SqlMember -InputObject $Document -Name 'properties'
    $earliest = ConvertTo-SqlInstant -Value (Get-SqlMember -InputObject $properties -Name 'earliestRestorePoint')
    if ($null -eq $earliest) { $earliest = ConvertTo-SqlInstant -Value (Get-SqlMember -InputObject $properties -Name 'earliestRestoreDate') }
    $path = '/subscriptions/{0}/providers/Microsoft.Sql/locations/{1}/longTermRetentionManagedInstances/{2}/longTermRetentionDatabases/{3}/longTermRetentionManagedInstanceBackups' -f $match.Groups['sub'].Value, $Location, $match.Groups['instance'].Value, $match.Groups['name'].Value
    [pscustomobject]@{
        Request = $State.Request; Now = $State.Now; Managed = $true; SourceId = $sourceId; Geo = $false; Policy = $false; WindowDays = 0; Earliest = $earliest
        Backups = (ConvertTo-SqlBackup -Item (Read-SqlList -Context $State.Context -Path $path) -Now $State.Now); RecoverableId = $null; RecoverableAt = $null; MaxBytes = $null; Hyperscale = $false
    }
}

# The long-term retention backups that can still be restored: { Id, Time } for each one that has an id and a time, and has not expired.
function ConvertTo-SqlBackup {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Item, [Parameter(Mandatory)][datetime]$Now)

    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Item) {
        $id = Get-SqlMember -InputObject $entry -Name 'id'
        $time = ConvertTo-SqlInstant -Value (Get-SqlPath -InputObject $entry -Path @('properties', 'backupTime'))
        $expires = ConvertTo-SqlInstant -Value (Get-SqlPath -InputObject $entry -Path @('properties', 'backupExpirationTime'))
        if ($id -isnot [string] -or $null -eq $time) { continue }
        if ($null -ne $expires -and $expires -le $Now) { continue }
        $list.Add([pscustomobject]@{ Id = $id; Time = $time })
    }
    , $list.ToArray()
}

# The reads of the source, the region, the recovery point and the service objective: the checks region and retention (or pitr-same-server), and the config problems.
function Add-SqlRetentionCheck {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    $context = $State.Context
    $plan = $State.Plan
    $document = Get-SqlOptional -Context $context -Id $plan.SourceId
    if (-not $document.Exists) {
        $State.Config.Add('The source database that options.sourceResourceId names does not exist, or the operator cannot see it.')
        $State.Stop = $true
        return
    }
    $location = Get-SqlMember -InputObject $document.Body -Name 'location'
    $answer = Test-RestorePreflight -Context $context -Checks @(@{ Id = 'region'; SourceRegion = $location })
    $region = New-SqlCheck -Id 'region' -State ([string]$answer.checks[0].state) -Reason $answer.checks[0].reason
    if ($region.state -ceq 'pass' -and $null -ne $State.InstanceRegionProblem) { $region = New-SqlCheck -Id 'region' -State 'unavailable' -Reason $State.InstanceRegionProblem }
    $State.Checks['region'] = $region
    $segment = ConvertTo-SqlRegion -Text $location
    if ($region.state -ceq 'unavailable' -or $null -eq $segment) { $State.Stop = $true; return }
    try {
        $fact = $(if ($plan.Managed) { Read-SqlManagedSource -State $State -Document $document.Body -Location $segment } else { Read-SqlServerSource -State $State -Document $document.Body -Location $segment })
    }
    catch {
        if (-not [regex]::IsMatch([string]$_.FullyQualifiedErrorId, '\ASqlList')) { throw }
        $State.Checks['retention'] = New-SqlCheck -Id 'retention' -State 'unavailable' -Reason ('The restore points of the source could not be listed completely: ' + $_.Exception.Message)
        $State.Stop = $true
        return
    }
    if ($null -eq $State.Request.Problem) {
        $selection = Select-SqlPoint -Fact $fact
        if ($selection.Ok) { $plan.Selection = $selection; $State.Checks['retention'] = New-SqlCheck -Id 'retention' -State 'pass' -Reason $null }
        elseif ($selection.Id -ceq 'customer-config') { $State.Config.Add([string]$selection.Reason) }
        else { $State.Checks[[string]$selection.Id] = New-SqlCheck -Id ([string]$selection.Id) -State 'unavailable' -Reason ([string]$selection.Reason) }
    }
    if ($plan.Managed) { return }
    if ($null -eq $fact.MaxBytes) { $State.Config.Add('The source database reports no valid maximum size (properties.maxSizeBytes), so no service objective can be chosen.'); return }
    $twinRegion = ConvertTo-SqlRegion -Text $plan.Twin.Region
    if ($null -eq $twinRegion) { $State.Config.Add('The region of the twin is not a region name, so the service objectives of the location cannot be read.'); return }
    $capabilities = Invoke-SqlGet -Context $context -Id ('/subscriptions/{0}/providers/Microsoft.Sql/locations/{1}/capabilities' -f $plan.Twin.Subscription, $twinRegion)
    $objectives = Get-SqlObjective -Capabilities $capabilities
    $choice = Select-SqlObjective -Objective $objectives -SourceBytes $fact.MaxBytes -Hyperscale $fact.Hyperscale -Named $State.Options.Sku
    if ($null -ne $choice.Problem) { $State.Config.Add([string]$choice.Problem) }
    else { $plan.Objective = $choice.Objective }
}

# Everything that the restore needs from the pre-flight: { Checks, Ready, Interrupted, Managed, SourceId, TargetInstanceId, Selection, Objective, AdminObjectId, Twin, ... }.
# A read that throws interrupts the plan: the checks that were made stay in it, and the caller decides what an interrupted plan means.
function Get-SqlPlan {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][System.Collections.IDictionary]$Option, [Parameter(Mandatory)][datetime]$Now)

    $options = Test-SqlOption -Option $Option
    $plan = [pscustomobject]@{
        Checks = @(); Ready = $false; Interrupted = $null; Managed = $options.Managed; SourceId = $null; TargetInstanceId = $options.InstanceId; Selection = $null; Objective = $null
        AdminObjectId = $null; PollSeconds = $options.PollSeconds; TimeoutMinutes = $options.TimeoutMinutes; Twin = $null; ServerName = $null; DatabaseName = $null
    }
    $state = [pscustomobject]@{
        Context = $Context; Options = $options; Now = $Now; Request = $null; Plan = $plan; Checks = [ordered]@{}; Config = [System.Collections.Generic.List[string]]::new(); Stop = $false; InstanceRegionProblem = $null
    }
    foreach ($problem in $options.Problems) { $state.Config.Add($problem) }
    try {
        $plan.Twin = Get-SqlTwin -Context $Context
        $plan.ServerName = New-DataRestoreName -Kind 'sql-server' -RunId ([string]$Context.RunId)
        $plan.DatabaseName = New-DataRestoreName -Kind 'sql-database' -RunId ([string]$Context.RunId)
        $state.Request = Get-SqlRequest -Context $Context
        if ($null -ne $state.Request.Problem) { $state.Config.Add($state.Request.Problem) }
        Add-SqlTargetCheck -State $state
        Add-SqlSourceCheck -State $state
        if (-not $state.Stop) { Add-SqlRightCheck -State $state }
        if (-not $state.Stop) { Add-SqlRetentionCheck -State $state }
    }
    catch { $plan.Interrupted = $_ }
    $config = $(if ($state.Config.Count -eq 0) { New-SqlCheck -Id 'customer-config' -State 'pass' -Reason $null } else { New-SqlCheck -Id 'customer-config' -State 'unavailable' -Reason ($state.Config -join ' ') })
    $state.Checks['customer-config'] = $config
    $ordered = [System.Collections.Generic.List[object]]::new()
    foreach ($id in $script:PreflightOrder) { if ($state.Checks.Contains($id)) { $ordered.Add($state.Checks[$id]) } }
    $plan.Checks = $ordered.ToArray()
    $plan.Ready = ($null -eq $plan.Interrupted) -and (@($plan.Checks | Where-Object { $_.state -ceq 'unavailable' }).Count -eq 0)
    $plan
}

# ---- the run: failures, bodies and waits ----

# The failure of a result, { reason, detail }. A failure that this script names (SqlRestoreFailed) says its own reason and its own sentence, a deadline that passed
# is timeout, and anything else is engine-error told by its id, its closed reason and its status (never by a message).
function ConvertTo-SqlFailure {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $id = [string]$ErrorRecord.FullyQualifiedErrorId
    $reason = Get-SqlReason -ErrorRecord $ErrorRecord
    if ($id -ceq 'SqlRestoreFailed' -and $null -ne $reason) { return [pscustomobject]@{ reason = $reason; detail = [string]$ErrorRecord.Exception.Message } }
    if ($id -ceq 'ScanDeadlineExceeded') { return [pscustomobject]@{ reason = 'timeout'; detail = 'The deadline of the run passed.' } }
    [pscustomobject]@{ reason = 'engine-error'; detail = (Get-SqlFailureDetail -ErrorRecord $ErrorRecord) }
}

function Get-SqlServerBody {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$Region, [Parameter(Mandatory)][System.Collections.IDictionary]$Tag, [Parameter(Mandatory)][string]$AdminObjectId)

    [ordered]@{
        location   = $Region
        tags       = $Tag
        properties = [ordered]@{
            minimalTlsVersion   = '1.2'
            publicNetworkAccess = 'Disabled'
            administrators      = [ordered]@{ administratorType = 'ActiveDirectory'; sid = $AdminObjectId; azureADOnlyAuthentication = $true }
        }
    }
}

# The restore request of a database: the point that was chosen decides the create mode and its source. The body has no member about the network.
function Get-SqlDatabaseBody {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $selection = $Run.Plan.Selection
    $properties = [ordered]@{ createMode = $selection.CreateMode }
    if ($selection.Mode -ceq 'ltr') { $properties['longTermRetentionBackupResourceId'] = $selection.Reference }
    else { $properties['sourceDatabaseId'] = $selection.Reference }
    if ($Run.Plan.Managed) {
        if ($selection.Mode -ceq 'pitr') { $properties['restorePointInTime'] = Format-SqlInstant -Value $selection.PointInTime }
        return [ordered]@{ location = $Run.Plan.Twin.Region; tags = $Run.Tag; properties = $properties }
    }
    $properties['requestedBackupStorageRedundancy'] = 'Local'
    [ordered]@{ location = $Run.Plan.Twin.Region; tags = $Run.Tag; sku = $Run.Plan.Objective.Sku; properties = $properties }
}

# A ready condition for Wait-DataRestoreResource. The module runs it in its own scope, where no function of this script is visible, so it stands alone: the member
# of properties named Field equals Expected, and a value of Failing ends the wait as a failure. The healthy word is compared ordinally and by case: an undocumented
# spelling of it is never healthy; a failing word is compared without regard to the case, because ending the wait early is the safe side.
function New-SqlReadyWhen {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a script block in memory.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The script block that the function returns closes over its parameters.')]
    [CmdletBinding()]
    [OutputType([scriptblock])]
    param([Parameter(Mandatory)][string]$Field, [Parameter(Mandatory)][string]$Expected, [string[]]$Failing = @())

    $condition = {
        param($Body)
        $answer = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Body -Depth 20 -Compress) -AsHashtable
        $properties = $(if ($answer -is [System.Collections.IDictionary] -and $answer.Contains('properties')) { $answer['properties'] } else { $null })
        $value = $(if ($properties -is [System.Collections.IDictionary] -and $properties.Contains($Field)) { $properties[$Field] } else { $null })
        foreach ($stop in $Failing) {
            if ($value -is [string] -and [string]::Equals($value, $stop, [System.StringComparison]::OrdinalIgnoreCase)) { throw 'The state of the resource ends the wait.' }
        }
        $value -is [string] -and [string]::Equals($value, $Expected, [System.StringComparison]::Ordinal)
    }.GetNewClosure()
    $condition
}

# The connection of the private endpoint is Approved: a connection of this endpoint that is Rejected or Disconnected ends the wait as a failure, one that is still
# Pending goes on.
function New-SqlApprovedWhen {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a script block in memory.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The script block that the function returns closes over its parameter.')]
    [CmdletBinding()]
    [OutputType([scriptblock])]
    param([Parameter(Mandatory)][string]$EndpointId)

    $condition = {
        param($Body)
        $answer = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Body -Depth 20 -Compress) -AsHashtable
        $walk = {
            param($Node, [string[]]$Path)
            foreach ($name in $Path) { if ($Node -is [System.Collections.IDictionary] -and $Node.Contains($name)) { $Node = $Node[$name] } else { return $null } }
            $Node
        }
        $approved = $false
        foreach ($connection in @(& $walk $answer @('properties', 'privateEndpointConnections'))) {
            $own = & $walk $connection @('properties', 'privateEndpoint', 'id')
            if ($own -isnot [string] -or -not [string]::Equals($own, $EndpointId, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            $status = & $walk $connection @('properties', 'privateLinkServiceConnectionState', 'status')
            if ($status -is [string] -and [string]::Equals($status, 'Approved', [System.StringComparison]::Ordinal)) { $approved = $true }
            if ($status -is [string] -and ([string]::Equals($status, 'Rejected', [System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($status, 'Disconnected', [System.StringComparison]::OrdinalIgnoreCase))) { throw 'The connection ends the wait.' }
        }
        $approved
    }.GetNewClosure()
    $condition
}

# One wait on a read, to the earlier of the deadline of the context and the start of the run plus options.timeoutMinutes, with options.pollSeconds between two reads.
function Wait-SqlResource {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Run, [Parameter(Mandatory)][string]$ResourceId, [Parameter(Mandatory)][scriptblock]$ReadyWhen)

    $deadline = Get-SqlDeadline -Context $Run.Context -Started $Run.Started -TimeoutMinutes $Run.Plan.TimeoutMinutes
    Wait-DataRestoreResource -ResourceId $ResourceId -ApiVersion (Get-DataRestoreApiVersion -Service 'azure-sql-restore') -ReadyWhen $ReadyWhen -DeadlineUtc $deadline -PollSeconds $Run.Plan.PollSeconds
}

# A wait that did not end ready is a failure of the run: the deadline is timeout (or the reason that the caller names), a failed read or state is engine-error.
function Assert-SqlReady {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Outcome, [string]$TimeoutReason = 'timeout', [string]$TimeoutSentence = 'The deadline passed before the resource was ready.')

    if ($Outcome.state -ceq 'ready') { return }
    if ($Outcome.state -ceq 'timeout') { throw (New-SqlError -Id 'SqlRestoreFailed' -Reason $TimeoutReason -Message $TimeoutSentence) }
    throw (New-SqlError -Id 'SqlRestoreFailed' -Reason 'engine-error' -Message ([string]$Outcome.error))
}

# The platform start of the restore from the operations of the database: the earliest start that lies near the request. No record, or a list that cannot be read,
# is no start (the timer says it then).
function Get-SqlJobStart {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    try { $items = Read-SqlList -Context $Run.Context -Path ($Run.DatabaseId + '/operations') }
    catch {
        $id = [string]$_.FullyQualifiedErrorId
        if ($id -ceq 'ScanAzRestFailed' -or $id.StartsWith('SqlList', [System.StringComparison]::Ordinal)) { return }
        throw
    }
    $earliest = $null
    foreach ($item in $items) {
        $start = ConvertTo-SqlInstant -Value (Get-SqlPath -InputObject $item -Path @('properties', 'startTime'))
        if ($null -eq $start -or $start -lt $Run.RequestedAt.AddMinutes(-2) -or $start -gt [datetime]::UtcNow.AddMinutes(2)) { continue }
        if ($null -eq $earliest -or $start -lt $earliest) { $earliest = $start }
    }
    $earliest
}

# ---- the run: the steps ----

# The server: a new one in the twin group, or the one that the proof says this run created, never a server that another owner made.
function Invoke-SqlServerStep {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $existing = Get-SqlExisting -Context $Run.Context -Kind 'sql-server' -ResourceId $Run.ServerId
    if ($existing.State -ceq 'foreign') { throw (New-SqlError -Id 'SqlRestoreFailed' -Reason 'target-group' -Message 'A server of the name that this run derives exists and this run did not create it, so nothing was written.') }
    if ($existing.State -ceq 'adopt') {
        Assert-DataRestoreWriteTarget -Context $Run.Context -ResourceId $Run.ServerId
        Add-SqlCleanupRef -Context $Run.Context -Kind 'sql-server' -ResourceId $Run.ServerId -Adopted
    }
    else {
        $body = Get-SqlServerBody -Region $Run.Plan.Twin.Region -Tag $Run.Tag -AdminObjectId $Run.Plan.AdminObjectId
        try { Invoke-SqlCreate -Context $Run.Context -Kind 'sql-server' -ResourceId $Run.ServerId -Body $body }
        catch {
            # The request that creates the server is the write of the administrator: a status 400 is the customer's to correct (options.adminObjectId); any other failure of it is no proof that the principal is wrong.
            $status = Get-SqlMember -InputObject $_.Exception -Name 'StatusCode'
            if ([string]::Equals($_.FullyQualifiedErrorId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal) -and $status -is [int] -and $status -eq 400) {
                throw (New-SqlError -Id 'SqlRestoreFailed' -Reason 'customer-config' -Message 'The service refused the request that creates the server with a status 400, and that request carries the administrator: options.adminObjectId, or the signed-in principal that stands in for it, is not a principal that the service accepts as the Microsoft Entra administrator.')
            }
            throw
        }
    }
    Assert-SqlReady -Outcome (Wait-SqlResource -Run $Run -ResourceId $Run.ServerId -ReadyWhen (New-SqlReadyWhen -Field 'state' -Expected 'Ready'))
}

# The database: requestedAt is one reading of the clock just before the creating call; the platform start comes from the operations of the database.
function Invoke-SqlDatabaseStep {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $existing = Get-SqlExisting -Context $Run.Context -Kind 'sql-database' -ResourceId $Run.DatabaseId
    if ($existing.State -ceq 'foreign') { throw (New-SqlError -Id 'SqlRestoreFailed' -Reason 'target-group' -Message 'A database of the name that this run derives exists and this run did not create it, so nothing was written.') }
    if ($existing.State -ceq 'adopt') {
        Assert-DataRestoreWriteTarget -Context $Run.Context -ResourceId $Run.DatabaseId
        Add-SqlCleanupRef -Context $Run.Context -Kind 'sql-database' -ResourceId $Run.DatabaseId -Adopted
        $created = ConvertTo-SqlInstant -Value (Get-SqlPath -InputObject $existing.Body -Path @('properties', 'creationDate'))
        $Run.RequestedAt = $(if ($null -ne $created -and $created -le [datetime]::UtcNow) { $created } else { [datetime]::UtcNow })
        $Run.TimerStartedAt = $Run.RequestedAt
    }
    else {
        $Run.RequestedAt = [datetime]::UtcNow
        Invoke-SqlCreate -Context $Run.Context -Kind 'sql-database' -ResourceId $Run.DatabaseId -Body (Get-SqlDatabaseBody -Run $Run)
        $Run.TimerStartedAt = [datetime]::UtcNow
    }
    $ready = New-SqlReadyWhen -Field 'status' -Expected 'Online' -Failing @('Suspect', 'Inaccessible', 'EmergencyMode')
    Assert-SqlReady -Outcome (Wait-SqlResource -Run $Run -ResourceId $Run.DatabaseId -ReadyWhen $ready)
    $Run.JobCompletedAt = [datetime]::UtcNow
    if (-not $Run.Plan.Managed) { $Run.PlatformStartedAt = Get-SqlJobStart -Run $Run }
}

# Why the connection did not become Approved: the deadline, or the state that the server names for the connection of this endpoint.
function Get-SqlConnectionSentence {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Run, [Parameter(Mandatory)][pscustomobject]$Outcome, [Parameter(Mandatory)][string]$EndpointId)

    if ($Outcome.state -ceq 'timeout') { return 'The private endpoint connection did not reach Approved before the deadline.' }
    $status = $null
    try {
        $server = Invoke-SqlGet -Context $Run.Context -Id $Run.ServerId
        foreach ($connection in (Get-SqlList -Value (Get-SqlPath -InputObject $server -Path @('properties', 'privateEndpointConnections')))) {
            $own = Get-SqlPath -InputObject $connection -Path @('properties', 'privateEndpoint', 'id')
            if ($own -is [string] -and [string]::Equals($own, $EndpointId, [System.StringComparison]::OrdinalIgnoreCase)) {
                $status = Get-SqlPath -InputObject $connection -Path @('properties', 'privateLinkServiceConnectionState', 'status')
            }
        }
    }
    catch { $status = $null }
    if ($status -is [string] -and [string]::Equals($status, 'Rejected', [System.StringComparison]::OrdinalIgnoreCase)) { return 'The private endpoint connection was rejected.' }
    if ($status -is [string] -and [string]::Equals($status, 'Disconnected', [System.StringComparison]::OrdinalIgnoreCase)) { return 'The private endpoint connection was disconnected.' }
    'The private endpoint connection did not become Approved: ' + [string]$Outcome.error
}

# The private access of the new server, then the wait for its connection to be Approved, then the verdict on what was restored: a server that is not private is
# removed and never repaired.
function Invoke-SqlPrivateStep {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $access = New-DataRestorePrivateAccess -Context $Run.Context -TargetResourceId $Run.ServerId -Kind 'sql-server' -Confirm:$false
    if ($access.state -cne 'pass') { throw (New-SqlError -Id 'SqlRestoreFailed' -Reason ([string]$access.id) -Message ([string]$access.reason)) }
    $endpointId = [string]$access.privateEndpointId
    $outcome = Wait-SqlResource -Run $Run -ResourceId $Run.ServerId -ReadyWhen (New-SqlApprovedWhen -EndpointId $endpointId)
    if ($outcome.state -cne 'ready') { throw (New-SqlError -Id 'SqlRestoreFailed' -Reason 'private-endpoint' -Message (Get-SqlConnectionSentence -Run $Run -Outcome $outcome -EndpointId $endpointId)) }
    $verdict = Test-RestoredResourcePrivate -Resource (Invoke-SqlGet -Context $Run.Context -Id $Run.ServerId) -Kind 'sql-server' -Context $Run.Context
    if (-not $verdict.private) { throw (New-SqlError -Id 'SqlRestoreFailed' -Reason 'private-endpoint' -Message ('The restored server is not private: ' + [string]$verdict.reason + '.')) }
}

# The whole restore, in the order of the plan: server, database, private access, verdict. A managed instance has the database only.
function Invoke-SqlRestore {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $Run.Tag = Get-ForgeRunTag -RunId ([string]$Run.Context.RunId) -TtlMinutes ([int]$Run.Context.Extension.TtlMinutes)
    if (-not $Run.Plan.Managed) { Invoke-SqlServerStep -Run $Run }
    Invoke-SqlDatabaseStep -Run $Run
    if (-not $Run.Plan.Managed) { Invoke-SqlPrivateStep -Run $Run }
    $Run.DataReadyAt = [datetime]::UtcNow
}

# ---- the result ----

function New-SqlRun {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][pscustomobject]$Plan)

    $serverId = $null
    $databaseId = $null
    if ($Plan.Ready -and $Plan.Managed) { $databaseId = $Plan.TargetInstanceId + '/databases/' + $Plan.DatabaseName }
    elseif ($Plan.Ready) {
        $serverId = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Sql/servers/{2}' -f $Plan.Twin.Subscription, $Plan.Twin.Group, $Plan.ServerName
        $databaseId = $serverId + '/databases/' + $Plan.DatabaseName
    }
    [pscustomobject]@{
        Context = $Context; Plan = $Plan; Mode = 'unavailable'; Started = [datetime]::UtcNow; Tag = $null; ServerId = $serverId; DatabaseId = $databaseId
        RequestedAt = $null; TimerStartedAt = $null; PlatformStartedAt = $null; JobCompletedAt = $null; DataReadyAt = $null; Failure = $null; Cleanup = $null; CleanupError = $null
    }
}

# The checks that the pre-flight answers: those of the plan in their order and, for a plan that a read interrupted, one more that says why (timeout, or check-error).
function Get-SqlCheckList {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Plan)

    $checks = [System.Collections.Generic.List[object]]::new()
    foreach ($check in $Plan.Checks) { $checks.Add($check) }
    if ($null -ne $Plan.Interrupted) {
        $failure = ConvertTo-SqlFailure -ErrorRecord $Plan.Interrupted
        if ($failure.reason -ceq 'timeout') { $checks.Add((New-SqlCheck -Id 'timeout' -State 'unavailable' -Reason 'The deadline passed before the pre-flight was complete.')) }
        else { $checks.Add((New-SqlCheck -Id 'check-error' -State 'unavailable' -Reason ('A read of the pre-flight failed: ' + $failure.detail))) }
    }
    , $checks.ToArray()
}

function ConvertTo-SqlTimestamp {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) { return (Format-SqlInstant -Value $Value) }
    $null
}

function Get-SqlRecoveryPoint {
    [CmdletBinding()]
    param([AllowNull()][pscustomobject]$Selection)

    if ($null -eq $Selection) { return $null }
    [pscustomobject][ordered]@{
        id          = [string]$Selection.RecoveryId
        createdAt   = Format-SqlInstant -Value $Selection.CreatedAt
        tier        = [string]$Selection.Tier
        consistency = [string]$Selection.Consistency
        source      = [string]$Selection.Source
    }
}

# What the twin holds after a completed restore, for the stages that read the data: the database (with the point that the service names) and its server.
function Get-SqlRestoredRef {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $refs = [System.Collections.Generic.List[object]]::new()
    $database = [ordered]@{ kind = 'sql-database'; shape = 'database'; resourceId = $Run.DatabaseId }
    if ($null -ne $Run.Plan.Selection.PointId) { $database['restorePointId'] = [string]$Run.Plan.Selection.PointId }
    $refs.Add([pscustomobject]$database)
    if (-not $Run.Plan.Managed) { $refs.Add([pscustomobject][ordered]@{ kind = 'sql-server'; shape = 'database'; resourceId = $Run.ServerId }) }
    , $refs.ToArray()
}

# Everything that this run recorded as created, newest first: the order in which the executor removes it (an endpoint before its zone, a database before its server).
function Get-SqlReverseRef {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $refs = [System.Collections.Generic.List[object]]::new()
    foreach ($ref in @($Context.Restore.CleanupRefs)) { if ($null -ne $ref) { $refs.Add($ref) } }
    $refs.Reverse()
    $refs.ToArray()
}

function Get-SqlMeasurement {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][object]$Value, [Parameter(Mandatory)][string]$Unit, [Parameter(Mandatory)][datetime]$ObservedAt)

    [pscustomobject][ordered]@{ name = $Name; value = $Value; unit = $Unit; source = 'forge-timer'; observedAt = (Format-SqlInstant -Value $ObservedAt) }
}

# The times that only this script can measure: the platform start is converted from jobStartedAt, so the timer says the start only where the service gave none, and
# the end of the job (the database is Online) is always the timer's, because the operations of a database carry no completion time.
function Get-SqlMeasurementList {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $list = [System.Collections.Generic.List[object]]::new()
    if ($null -ne $Run.JobCompletedAt -and $null -ne $Run.TimerStartedAt) {
        if ($null -eq $Run.PlatformStartedAt) {
            $list.Add((Get-SqlMeasurement -Name 'restore.job.started' -Value (Format-SqlInstant -Value $Run.TimerStartedAt) -Unit 'utc' -ObservedAt $Run.TimerStartedAt))
        }
        $list.Add((Get-SqlMeasurement -Name 'restore.job.completed' -Value (Format-SqlInstant -Value $Run.JobCompletedAt) -Unit 'utc' -ObservedAt $Run.JobCompletedAt))
        $from = $(if ($null -ne $Run.PlatformStartedAt) { $Run.PlatformStartedAt } else { $Run.TimerStartedAt })
        $seconds = [math]::Max([double]0, [math]::Round(($Run.JobCompletedAt - $from).TotalSeconds, 3))
        $list.Add((Get-SqlMeasurement -Name 'restore.job.duration' -Value $seconds -Unit 's' -ObservedAt $Run.JobCompletedAt))
    }
    , $list.ToArray()
}

# A removal that did not complete is a finding of the severity high for that resource (the executor names the closed reason), and an executor that could not run is
# one for every ref that it was given: nothing that this run created may be left unsaid.
function Get-SqlCleanupFinding {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $list = [System.Collections.Generic.List[object]]::new()
    if ($null -ne $Run.Cleanup) {
        foreach ($entry in @($Run.Cleanup.failed)) {
            $title = 'The cleanup could not remove a {0}: {1}.' -f [string]$entry.kind, [string]$entry.reason
            $list.Add([pscustomobject][ordered]@{ id = ('cleanup-failed-' + [string]$entry.kind); severity = 'high'; category = 'recovery'; title = $title; resourceRef = [string]$entry.resourceId })
        }
    }
    if ($null -ne $Run.CleanupError) {
        $title = 'The cleanup could not run ({0}).' -f (Get-SqlFailureDetail -ErrorRecord $Run.CleanupError)
        foreach ($ref in @($Run.Context.Restore.CleanupRefs)) {
            $list.Add([pscustomobject][ordered]@{ id = 'cleanup-not-run'; severity = 'high'; category = 'recovery'; title = $title; resourceRef = [string]$ref.resourceId })
        }
    }
    , $list.ToArray()
}

# -WhatIf: what the call would do, as findings of the severity info; nothing is created and nothing is recorded.
function Get-SqlWhatIfFinding {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $plan = $Run.Plan
    $selection = $plan.Selection
    $point = Format-SqlInstant -Value $selection.CreatedAt
    $titles = [System.Collections.Generic.List[string]]::new()
    if ($plan.Managed) {
        $titles.Add(('What if: restore the database {0} onto the managed instance by createMode {1} from the point {2}.' -f $plan.DatabaseName, $selection.CreateMode, $point))
    }
    else {
        $titles.Add(('What if: create the server {0} in the twin group: public network access Disabled, TLS 1.2, a Microsoft Entra-only administrator, no password.' -f $plan.ServerName))
        $titles.Add(('What if: restore the database {0} by createMode {1} from the point {2} on the service objective {3}.' -f $plan.DatabaseName, $selection.CreateMode, $point, $plan.Objective.Name))
        $titles.Add('What if: create a private DNS zone, its link, a private endpoint and its zone group in the twin group, and verify that the restored server is private.')
    }
    $list = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($title in $titles) {
        $index++
        $list.Add([pscustomobject][ordered]@{ id = ('{0}-plan-{1}' -f $script:ProviderId, $index); severity = 'info'; category = 'advisory'; title = $title })
    }
    , $list.ToArray()
}

# The restore-provider-result result of the call: unavailable (the pre-flight did not pass, nothing was sent), what-if, or executed (completed, or not: the failure is then present and
# the refs that were created stay in cleanupRefs, as the cleanup executor needs them).
function Get-SqlResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $plan = $Run.Plan
    $executed = ($Run.Mode -ceq 'executed')
    $point = $null
    if ($Run.Mode -cne 'unavailable') { $point = Get-SqlRecoveryPoint -Selection $plan.Selection }
    $restored = @()
    $created = @()
    $measurements = @()
    $findings = @()
    if ($executed) {
        $created = @(Get-SqlReverseRef -Context $Run.Context)
        if ($null -eq $Run.Failure) { $restored = Get-SqlRestoredRef -Run $Run }
        $measurements = Get-SqlMeasurementList -Run $Run
        $findings = Get-SqlCleanupFinding -Run $Run
    }
    elseif ($Run.Mode -ceq 'whatif') { $findings = Get-SqlWhatIfFinding -Run $Run }
    $checks = Get-SqlCheckList -Plan $plan
    $result = [ordered]@{
        provider       = [pscustomobject][ordered]@{ id = $script:ProviderId; version = $script:ProviderVersion; kind = 'native' }
        recoveryPoint  = $point
        requestedAt    = ConvertTo-SqlTimestamp -Value $Run.RequestedAt
        jobStartedAt   = ConvertTo-SqlTimestamp -Value $Run.PlatformStartedAt
        jobCompletedAt = $null
        dataReadyAt    = ConvertTo-SqlTimestamp -Value $Run.DataReadyAt
        restoredRefs   = $restored
        cleanupRefs    = $created
    }
    if ($null -ne $Run.Failure) { $result['failure'] = $Run.Failure }
    $result['measurements'] = $measurements
    $result['findings'] = $findings
    $result['preflight'] = [pscustomobject]@{ checks = $checks }
    $result['cost'] = [pscustomobject]@{}
    [pscustomobject]$result
}

# ---- the call ----

Assert-NotSourceCellRg -TwinRg ([string]$Context.TwinRg) -SourceCellRg ([string]$Context.SourceCellRg)

# Each option is read here by its own key and handed on one by one: no other function sees the whole table.
$option = @{
    sourceResourceId        = $Options['sourceResourceId']
    adminObjectId           = $Options['adminObjectId']
    sku                     = $Options['sku']
    targetKind              = $Options['targetKind']
    targetManagedInstanceId = $Options['targetManagedInstanceId']
    pollSeconds             = $Options['pollSeconds']
    timeoutMinutes          = $Options['timeoutMinutes']
}
$plan = Get-SqlPlan -Context $Context -Option $option -Now ([datetime]::UtcNow)
if ($Preflight) { return [pscustomobject]@{ checks = (Get-SqlCheckList -Plan $plan) } }

$run = New-SqlRun -Context $Context -Plan $plan
if (-not $plan.Ready) {
    if ($null -ne $plan.Interrupted) { $run.Failure = ConvertTo-SqlFailure -ErrorRecord $plan.Interrupted }
    return (Get-SqlResult -Run $run)
}
$twinGroup = '/subscriptions/{0}/resourceGroups/{1}' -f $plan.Twin.Subscription, $plan.Twin.Group
if (-not $PSCmdlet.ShouldProcess($twinGroup, 'Restore the database of the source into the twin group of the run')) {
    $run.Mode = 'whatif'
    return (Get-SqlResult -Run $run)
}

$run.Mode = 'executed'
$completed = $false
try {
    Invoke-SqlRestore -Run $run
    $completed = $true
}
catch { $run.Failure = ConvertTo-SqlFailure -ErrorRecord $_ }
finally {
    # A restore that did not complete removes what it created, in reverse order, through the executor of the stage-module framework; adopted refs are retained for handover and a completed one removes nothing.
    if (-not $completed) {
        $left = @(Get-SqlReverseRef -Context $Context | Where-Object { -not [bool](Get-SqlMember -InputObject $_ -Name 'adopted') })
        if ($left.Count -gt 0) {
            try { $run.Cleanup = Invoke-RestoreCleanup -CleanupRefs $left -Context $Context -Confirm:$false }
            catch { $run.CleanupError = $_ }
        }
    }
}
Get-SqlResult -Run $run

# ---- END OF FILE ----
