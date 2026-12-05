#Requires -Version 7.4

<#
.SYNOPSIS
    The shared module of the six data-service restore providers and of their cleanup handlers.

.DESCRIPTION
    Twelve functions that the providers (Azure SQL, SQL Server on Azure VMs, PostgreSQL and MySQL flexible servers, Cosmos DB, AKS through Azure
    Backup) and the cleanup handlers of the kinds only this group creates share:

        Get-DataRestoreApiVersion        one named api-version constant per service: the eight of the six providers and of the private-access families, and eight more that the providers read besides their own
        Resolve-DataRestoreSource        the source of a restore: options.sourceResourceId, else the one resource of the type in the production group
        Test-DataRestoreWindow           the retention check: a requested time inside a restore window, or the sentence that names the window
        New-DataRestoreName              the deterministic name of what a provider creates (a CAF prefix and a 10-character hash of the run id)
        Resolve-RestoreAdminPrincipal    the Microsoft Entra administrator of a restored server: an object id, never a password
        Wait-DataRestoreResource         polls a read until a predicate holds, the provisioning state fails or the deadline passes
        New-DataRestorePrivateAccess     the private DNS zone, its link, the private endpoint and its zone group for SQL and Cosmos DB
        New-DataRestoreFlexibleNetwork   the delegated subnet and the private DNS zone of a PostgreSQL or MySQL flexible server
        Test-RestoredResourcePrivate     whether a restored resource is private, by the rule of its kind
        Assert-DataRestoreWriteTarget    containment: a write goes to the twin group and nowhere else
        Test-DataRestoreRunProvenance    a thin wrapper over the one tag proof of the stage-module framework (Test-RunTagProvenance), with this group's containment
        Invoke-DataRestoreArmDelete      a thin wrapper over the one cleanup delete of the stage-module framework (Invoke-CleanupDelete), with this group's containment

    All Azure access goes through Invoke-ScanAzRest and Invoke-ScanAzGraph (the stage-module framework, one door), and the one removal goes through Invoke-CleanupDelete.
    The module builds no tag set (Get-ForgeRunTag does), proves no tag of its own (Test-RunTagProvenance does), sends no removal of its own and
    has no loop that waits for a long-running removal (Invoke-CleanupDelete polls). Every compare of a name, an id or a token is ordinal: an
    invisible character is another character. A check is { id, state, reason } with the state pass, unavailable or whatif, the shape of the
    pre-flight of the stage-module framework. A typed error is an ErrorRecord whose FullyQualifiedErrorId is the name of its class and whose message names no
    value of the caller:

        DataRestoreUnknownService   Get-DataRestoreApiVersion was asked for a service that the module does not know
        DataRestoreKindUnsupported  a kind, or a group id, that the function does not take
        DataRestoreWriteRefused     a write target outside the twin group; .Reason is invalid-id, group-level, outside-twin-subscription,
                                    source-protected, outside-twin-group or kind-mismatch
        DataRestoreNotProven        a resource that is not proven to have been created by this run; .Reason is the token of the proof

    The module is ASCII, holds no GUID and no secret, and writes to no stream.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A plain import, no -Force: a test that mocks az in the scope of ScanEngine.Common keeps its mock, and a handler that imports this module in its own
# body gets the instances that the executor already holds.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanQuery.psm1')
Import-Module (Join-Path $PSScriptRoot 'ForgeRunTag.psm1')
Import-Module (Join-Path $PSScriptRoot 'RestoreProvider.psm1')

# Typed errors: one exception class for each name, thrown inside an ErrorRecord whose id is exactly the name (the way RestoreProvider.psm1 does).
if (-not ('DataRestoreUnknownService' -as [type])) {
    Add-Type -TypeDefinition @'
public class DataRestoreUnknownService : System.Exception {
    public DataRestoreUnknownService(string message) : base(message) { }
}
public class DataRestoreKindUnsupported : System.Exception {
    public DataRestoreKindUnsupported(string message) : base(message) { }
}
public class DataRestoreWriteRefused : System.Exception {
    public string Reason { get; private set; }
    public DataRestoreWriteRefused(string reason, string message) : base(message) { Reason = reason; }
}
public class DataRestoreNotProven : System.Exception {
    public string Reason { get; private set; }
    public DataRestoreNotProven(string reason, string message) : base(message) { Reason = reason; }
}
'@
}

# ---- constants ----

# One api-version for each service: the value that a recorded live read answered where there is one (the recordings are not part of this repository), else the documented value.
# The six providers name the family that their own reads use; the two private-access services are the Network and the Private DNS families.
$script:ApiVersionByService = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:ApiVersionByService['azure-sql-restore'] = '2023-08-01'
$script:ApiVersionByService['sql-vm-restore'] = '2026-10-01'
$script:ApiVersionByService['postgres-flex-restore'] = '2024-08-01'
$script:ApiVersionByService['mysql-flex-restore'] = '2023-12-30'
$script:ApiVersionByService['cosmos-restore'] = '2024-11-15'
$script:ApiVersionByService['aks-backup-restore'] = '2024-04-01'
$script:ApiVersionByService['private-access'] = '2026-01-01'
$script:ApiVersionByService['private-dns'] = '2018-09-01'

# Eight more, the families that the providers and the AKS cleanup handler read besides their own, so that no
# provider types an api-version. A value that no recorded live read answered is marked unverified; compute and storage are the values that the stage-module framework holds.
$script:ApiVersionByService['aks-cluster'] = '2024-09-01' # managed clusters and the Trusted Access role bindings below one, seen in a recorded live read; not the Data Protection version of aks-backup-restore
$script:ApiVersionByService['aks-extension'] = '2023-05-01' # unverified: Microsoft.KubernetesConfiguration extensions, documented and not seen in a recorded live read
$script:ApiVersionByService['aks-extension-types'] = '2024-11-01-preview' # unverified: the extension types of a region, documented; the one preview, no stable version exists
$script:ApiVersionByService['sql-vm-vault'] = '2026-07-01' # the Recovery Services vault, seen in a recorded live read; sql-vm-restore is the backup family
$script:ApiVersionByService['authorization'] = '2022-04-01' # unverified: role definitions, role assignments and permissions, documented and not seen in a recorded live read
$script:ApiVersionByService['resources'] = '2021-04-01' # unverified: resource provider registrations and resource reads, documented and not seen in a recorded live read
$script:ApiVersionByService['compute'] = '2026-04-01' # unverified: the value of RestorePreflight.psm1, not seen in a recorded live read
$script:ApiVersionByService['storage'] = '2026-09-01' # unverified: the value of the storage-account cleanup handler, not seen in a recorded live read

# The CAF prefix of each name that a provider creates. The hash that follows is 10 lower-case hexadecimal digits, so every name is inside the limit of its
# service (a storage account has no dash and 24 characters at most, a Cosmos DB account 44, a SQL database 128, a private endpoint 80).
$script:NamePrefixByKind = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:NamePrefixByKind['sql-server'] = 'sql-'
$script:NamePrefixByKind['sql-database'] = 'sqldb-'
$script:NamePrefixByKind['postgres-server'] = 'psql-'
$script:NamePrefixByKind['mysql-server'] = 'mysql-'
$script:NamePrefixByKind['cosmos-account'] = 'cosmos-'
$script:NamePrefixByKind['aks-cluster'] = 'aks-'
$script:NamePrefixByKind['aks-staging-storage'] = 'stg'
$script:NamePrefixByKind['aks-extension-storage'] = 'ste'
$script:NamePrefixByKind['private-endpoint'] = 'pep-'

# The kinds that Invoke-DataRestoreArmDelete removes and the resource type of the id that each may carry: a ref removes what its kind says and nothing else.
$script:DeleteTypeByKind = [System.Collections.Generic.Dictionary[string, string[]]]::new([System.StringComparer]::Ordinal)
$script:DeleteTypeByKind['sql-server'] = [string[]]@('Microsoft.Sql/servers')
$script:DeleteTypeByKind['sql-database'] = [string[]]@('Microsoft.Sql/servers/databases', 'Microsoft.Sql/managedInstances/databases')
$script:DeleteTypeByKind['postgres-server'] = [string[]]@('Microsoft.DBforPostgreSQL/flexibleServers')
$script:DeleteTypeByKind['mysql-server'] = [string[]]@('Microsoft.DBforMySQL/flexibleServers')
$script:DeleteTypeByKind['cosmos-account'] = [string[]]@('Microsoft.DocumentDB/databaseAccounts')
$script:DeleteTypeByKind['aks-cluster'] = [string[]]@('Microsoft.ContainerService/managedClusters')

# Microsoft Graph: the one read of Resolve-RestoreAdminPrincipal asks for the object id of the signed-in principal and nothing else.
$script:GraphMeUri = 'https://graph.microsoft.com/v1.0/me'
$script:GraphAudience = 'https://graph.microsoft.com'

# A token that an executor reads: lower-case letters, digits and dashes.
$script:ReasonPattern = '\A[a-z0-9][a-z0-9-]{0,63}\z'
$script:RunIdPattern = '\A[a-z0-9][a-z0-9-]{0,39}\z'
$script:GuidPattern = '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z'
$script:ApiVersionPattern = '\A[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?\z'
$script:SegmentPattern = '\A[A-Za-z0-9._()-]{1,253}\z'
$script:NamespacePattern = '\A[A-Za-z0-9]+(\.[A-Za-z0-9]+)+\z'
$script:ResourceTypePattern = '\A[A-Za-z0-9]+(\.[A-Za-z0-9]+)+(/[A-Za-z0-9]+)+\z'
$script:GroupNamePattern = '\A[A-Za-z0-9._()-]{1,90}\z'
$script:CodePattern = '\A[A-Za-z0-9_.-]{1,64}\z'

# ---- members, texts and ids ----

function Get-DataRestoreMember {
    <#
    .SYNOPSIS
        A member of a dictionary or of an object by name, exactly as it is stored, or $null when there is none.

    .DESCRIPTION
        The value comes back wrapped in an array of one element (the unary comma), which the pipeline unrolls, so a list stays a list and an empty list
        stays an empty list. Read the result by plain assignment and never put the call in @().
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-DataRestorePath {
    <#
    .SYNOPSIS
        The member at the end of a path of member names, or $null as soon as one of them is missing. Read the result by plain assignment.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string[]]$Path
    )

    $current = $InputObject
    foreach ($name in $Path) {
        if ($null -eq $current) { return $null }
        $current = Get-DataRestoreMember -InputObject $current -Name $name
    }
    , $current
}

function Get-DataRestoreList {
    <#
    .SYNOPSIS
        The items of a member that holds a list, as an array: an empty array for a missing member, a list of one item for a single object.
        Read the result by plain assignment and never put the call in @().
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return , [object[]]@() }
    if ($Value -is [string] -or $Value -is [System.Collections.IDictionary]) { return , [object[]]@($Value) }
    if ($Value -is [System.Collections.IEnumerable]) { return , [object[]]@($Value) }
    , [object[]]@($Value)
}

function Test-DataRestoreSameText {
    <#
    .SYNOPSIS
        Whether two values are texts that are equal in an ordinal compare (an invisible character is another character); false when either is no text.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$Left,
        [AllowNull()][object]$Right,
        [switch]$IgnoreCase
    )

    if ($Left -isnot [string] -or $Right -isnot [string]) { return $false }
    $mode = [System.StringComparison]::Ordinal
    if ($IgnoreCase) { $mode = [System.StringComparison]::OrdinalIgnoreCase }
    [string]::Equals($Left, $Right, $mode)
}

function Test-DataRestorePattern {
    <#
    .SYNOPSIS
        Whether a value is a text that matches a pattern, case-sensitively and in the invariant culture; false when it is no text.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$Pattern
    )

    if ($Value -isnot [string]) { return $false }
    [regex]::IsMatch($Value, $Pattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function ConvertFrom-DataRestoreResourceId {
    <#
    .SYNOPSIS
        The parts of an Azure id, or $null when the text is not one.

    .DESCRIPTION
        An id is /subscriptions/<guid>, /subscriptions/<guid>/resourceGroups/<name> or /subscriptions/<guid>/resourceGroups/<name>/providers/<namespace>/
        <type>/<name> with any number of <type>/<name> pairs after it (a path that ends in a type with no name is the collection of that type: its Type is
        $null). Every segment is 1 to 253 ASCII letters, digits, dots, dashes, underscores or parentheses, so a query, a dot segment, a space, a backslash,
        a trailing slash and a character that no culture shows are all refused. The three literal segments are read without regard to letter case.
        Scope is subscription, group or resource; Segment holds every segment of the id.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$ResourceId)

    if ($ResourceId -isnot [string] -or $ResourceId.Length -lt 16 -or $ResourceId.Length -gt 2048) { return $null }
    if (-not $ResourceId.StartsWith('/', [System.StringComparison]::Ordinal)) { return $null }
    $segment = $ResourceId.Substring(1).Split('/')
    foreach ($part in $segment) {
        if (-not (Test-DataRestorePattern -Value $part -Pattern $script:SegmentPattern)) { return $null }
        if ([string]::Equals($part, '.', [System.StringComparison]::Ordinal) -or [string]::Equals($part, '..', [System.StringComparison]::Ordinal)) { return $null }
    }
    if (-not [string]::Equals($segment[0], 'subscriptions', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    if ($segment.Count -lt 2 -or -not (Test-DataRestorePattern -Value $segment[1] -Pattern $script:GuidPattern)) { return $null }

    $scope = 'subscription'
    $group = $null
    $type = $null
    if ($segment.Count -gt 2) {
        if ($segment.Count -lt 4 -or -not [string]::Equals($segment[2], 'resourceGroups', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
        if ($segment[3].Length -gt 90) { return $null }
        $group = $segment[3]
        $scope = 'group'
        if ($segment.Count -gt 4) {
            if ($segment.Count -lt 8 -or -not [string]::Equals($segment[4], 'providers', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
            if (-not (Test-DataRestorePattern -Value $segment[5] -Pattern $script:NamespacePattern)) { return $null }
            $scope = 'resource'
            if (($segment.Count - 6) % 2 -eq 0) {
                $names = [System.Collections.Generic.List[string]]::new()
                for ($index = 6; $index -lt $segment.Count; $index += 2) { $names.Add($segment[$index]) }
                $type = '{0}/{1}' -f $segment[5], ($names -join '/')
            }
        }
    }
    [pscustomobject]@{ Subscription = $segment[1]; Group = $group; Scope = $scope; Type = $type; Segment = [string[]]$segment }
}

function Get-DataRestoreTwin {
    <#
    .SYNOPSIS
        The twin of a context as { Subscription, Group, Region, VnetId }, each member $null when the context does not have it.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Context)

    $twin = Get-DataRestoreMember -InputObject $Context -Name 'Twin'
    $subscription = Get-DataRestoreMember -InputObject $twin -Name 'SubscriptionId'
    $group = Get-DataRestoreMember -InputObject $twin -Name 'ResourceGroup'
    $region = Get-DataRestoreMember -InputObject $twin -Name 'Region'
    $vnetId = Get-DataRestoreMember -InputObject $twin -Name 'VnetId'
    [pscustomobject]@{ Subscription = $subscription; Group = $group; Region = $region; VnetId = $vnetId }
}

# ---- results and errors ----

function New-DataRestoreError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an error record in memory.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][ValidateSet('DataRestoreUnknownService', 'DataRestoreKindUnsupported', 'DataRestoreWriteRefused', 'DataRestoreNotProven', IgnoreCase = $false)][string]$Id,
        [Parameter(Mandatory)][string]$Message,
        [string]$Reason = ''
    )

    $exception = switch -CaseSensitive ($Id) {
        'DataRestoreUnknownService' { [DataRestoreUnknownService]::new($Message) }
        'DataRestoreKindUnsupported' { [DataRestoreKindUnsupported]::new($Message) }
        'DataRestoreWriteRefused' { [DataRestoreWriteRefused]::new($Reason, $Message) }
        'DataRestoreNotProven' { [DataRestoreNotProven]::new($Reason, $Message) }
    }
    [System.Management.Automation.ErrorRecord]::new($exception, $Id, [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function New-DataRestoreWriteRefusal {
    <#
    .SYNOPSIS
        The DataRestoreWriteRefused error of a reason, with a fixed message that names no id, no group and no subscription.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an error record in memory.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][ValidateSet('invalid-id', 'group-level', 'outside-twin-subscription', 'source-protected', 'outside-twin-group', 'kind-mismatch', IgnoreCase = $false)][string]$Reason)

    $message = switch -CaseSensitive ($Reason) {
        'invalid-id' { 'The write target is not a well formed resource id.' }
        'group-level' { 'The write target is a resource group or a subscription, never a resource.' }
        'outside-twin-subscription' { 'The write target lies outside the subscription of the twin.' }
        'source-protected' { 'The write target lies in a protected resource group: the source CELL group, the production group or the group of the source resource.' }
        'outside-twin-group' { 'The write target lies outside the resource group of the twin.' }
        'kind-mismatch' { 'The type of the resource id is not the type that the kind of the ref names.' }
    }
    New-DataRestoreError -Id 'DataRestoreWriteRefused' -Message $message -Reason $Reason
}

function New-DataRestoreCheck {
    <#
    .SYNOPSIS
        A check { id, state, reason } with the members of a pass added in the order given.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][ValidateSet('pass', 'unavailable', 'whatif', IgnoreCase = $false)][string]$State,
        [object]$Reason = $null,
        [System.Collections.IDictionary]$Member
    )

    $check = [ordered]@{ id = $Id; state = $State; reason = $Reason }
    if ($null -ne $Member) {
        foreach ($name in @($Member.Keys)) { $check[[string]$name] = $Member[$name] }
    }
    [pscustomobject]$check
}

function New-DataRestoreVerdict {
    <#
    .SYNOPSIS
        A proof verdict { exists, proven, reason } and, when it is given, the operatorManaged member.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][bool]$Exists,
        [Parameter(Mandatory)][bool]$Proven,
        [object]$Reason = $null,
        [object]$OperatorManaged = $null
    )

    $verdict = [ordered]@{ exists = $Exists; proven = $Proven; reason = $Reason }
    if ($OperatorManaged -is [bool]) { $verdict['operatorManaged'] = $OperatorManaged }
    [pscustomobject]$verdict
}

function Get-DataRestoreHash {
    <#
    .SYNOPSIS
        The first 10 lower-case hexadecimal digits of the SHA-256 of a run id: the hash of every name that a run creates.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$RunId)

    $digest = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($RunId))
    [System.Convert]::ToHexString($digest).ToLowerInvariant().Substring(0, 10)
}

# ---- the functions: names, api-versions, windows ----

function Get-DataRestoreApiVersion {
    <#
    .SYNOPSIS
        The api-version of a service. The six providers: azure-sql-restore, sql-vm-restore (the backup family), postgres-flex-restore, mysql-flex-restore,
        cosmos-restore and aks-backup-restore (Data Protection). The network: private-access (virtual networks, private endpoints and zone groups) and
        private-dns (zones and links). The reads that a provider makes besides its own: aks-cluster (managed clusters), aks-extension (extensions),
        aks-extension-types (the preview version of the extension types), sql-vm-vault (the Recovery Services vault), authorization, resources, compute and storage.

    .DESCRIPTION
        The first eight are the values of the recorded manifest of the live reads. The others are the values of that manifest where it holds one
        (aks-cluster, aks-extension-types), of the api-version table of the script of the live reads (aks-extension, sql-vm-vault, authorization, resources) and of two files of
        the stage-module framework (compute: RestorePreflight.psm1; storage: the storage-account cleanup handler). Anything else, in another letter case or with an invisible character
        too, raises the typed DataRestoreUnknownService.

    .PARAMETER Service
        The service id.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Service)

    if ($script:ApiVersionByService.ContainsKey($Service)) { return $script:ApiVersionByService[$Service] }
    throw (New-DataRestoreError -Id 'DataRestoreUnknownService' -Message 'The service is not one that this module knows an api-version for.')
}

function New-DataRestoreName {
    <#
    .SYNOPSIS
        The name of what a provider creates: a CAF prefix of the kind and a 10-character hash of the run id, lower case.

    .DESCRIPTION
        Deterministic: the same kind and run id give the same name, so a provider knows the id of a resource before it creates it and can record its
        cleanup ref first. The kinds are sql-server, sql-database, postgres-server, mysql-server, cosmos-account, aks-cluster, aks-staging-storage,
        aks-extension-storage and private-endpoint; any other kind raises the typed DataRestoreKindUnsupported, and a run id that is not 1 to 40
        lower-case letters, digits and dashes starting with a letter or a digit raises an ArgumentException. A message names neither value.

    .PARAMETER Kind
        The kind of the resource.

    .PARAMETER RunId
        The run id of the context.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a text and changes nothing.')]
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Kind,
        [Parameter(Mandatory)][AllowEmptyString()][string]$RunId
    )

    if (-not $script:NamePrefixByKind.ContainsKey($Kind)) {
        throw (New-DataRestoreError -Id 'DataRestoreKindUnsupported' -Message 'The kind is not one that this module names.')
    }
    if (-not (Test-DataRestorePattern -Value $RunId -Pattern $script:RunIdPattern)) {
        throw [System.ArgumentException]::new('The run id is not 1 to 40 lower-case letters, digits and dashes that start with a letter or a digit.', 'RunId')
    }
    '{0}{1}' -f $script:NamePrefixByKind[$Kind], (Get-DataRestoreHash -RunId $RunId)
}

function Test-DataRestoreWindow {
    <#
    .SYNOPSIS
        The retention check: a requested time inside the restore window passes; outside it, or for an empty window, the check is unavailable and its
        reason names the window.

    .DESCRIPTION
        Returns { id: retention, state: pass | unavailable, reason }. The three instants are compared as instants (a local time is converted) and written
        as UTC in the invariant culture: "requested 2026-09-01T00:00:00Z is before the earliest restore point 2026-10-13T08:00:00Z (window 7 days)". A
        time of unspecified kind could be read hours off and raises an ArgumentException. A missing earliest or latest point, an earliest point after the
        latest one and a window of no time or less are an empty window.

    .PARAMETER RequestedAt
        The point in time that the restore asks for.

    .PARAMETER EarliestAt
        The earliest restore point, or $null when the service names none.

    .PARAMETER LatestAt
        The latest restore point, or $null when the service names none.

    .PARAMETER Window
        The retention of the service, as a span.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][datetime]$RequestedAt,
        [Parameter(Mandatory)][AllowNull()][Nullable[datetime]]$EarliestAt,
        [Parameter(Mandatory)][AllowNull()][Nullable[datetime]]$LatestAt,
        [Parameter(Mandatory)][timespan]$Window
    )

    foreach ($instant in @(@('RequestedAt', $RequestedAt), @('EarliestAt', $EarliestAt), @('LatestAt', $LatestAt))) {
        if ($null -ne $instant[1] -and ([datetime]$instant[1]).Kind -eq [System.DateTimeKind]::Unspecified) {
            throw [System.ArgumentException]::new('A time of unspecified kind could be read hours off: pass a UTC or a local time.', [string]$instant[0])
        }
    }
    $format = "yyyy-MM-dd'T'HH:mm:ss'Z'"
    $invariant = [System.Globalization.CultureInfo]::InvariantCulture
    $days = $Window.TotalDays.ToString('0.##', $invariant)
    $unavailable = {
        param($Sentence)
        New-DataRestoreCheck -Id 'retention' -State 'unavailable' -Reason $Sentence
    }

    if ($null -eq $EarliestAt -or $null -eq $LatestAt) {
        return (& $unavailable ('the restore window is unknown: the service names no earliest or no latest restore point (window {0} days)' -f $days))
    }
    $requested = $RequestedAt.ToUniversalTime()
    $earliest = ([datetime]$EarliestAt).ToUniversalTime()
    $latest = ([datetime]$LatestAt).ToUniversalTime()
    if ($Window -le [timespan]::Zero) {
        return (& $unavailable ('the restore window is empty (window {0} days)' -f $days))
    }
    if ($earliest -gt $latest) {
        return (& $unavailable ('the restore window is empty: the earliest restore point {0} is after the latest restore point {1} (window {2} days)' -f $earliest.ToString($format, $invariant), $latest.ToString($format, $invariant), $days))
    }
    if ($requested -lt $earliest) {
        return (& $unavailable ('requested {0} is before the earliest restore point {1} (window {2} days)' -f $requested.ToString($format, $invariant), $earliest.ToString($format, $invariant), $days))
    }
    if ($requested -gt $latest) {
        return (& $unavailable ('requested {0} is after the latest restore point {1} (window {2} days)' -f $requested.ToString($format, $invariant), $latest.ToString($format, $invariant), $days))
    }
    New-DataRestoreCheck -Id 'retention' -State 'pass'
}

# ---- containment ----

function Assert-DataRestoreWriteTarget {
    <#
    .SYNOPSIS
        Refuses, with the typed DataRestoreWriteRefused, a write whose target is not inside the twin group. Returns nothing for a target that is.

    .DESCRIPTION
        Decides from the context and the id and reads no Azure. The order, and the .Reason of the error: invalid-id (not a well formed resource id: a
        query, a dot segment, a space or an invisible character), group-level (the id of a group or of a subscription), outside-twin-subscription,
        source-protected (the group is the source CELL group, the production group of the manifest or the group of options.sourceResourceId: the twin
        group too, when it is one of them), outside-twin-group (another group, with one exception) and a pass. The exception is a database of the SQL
        managed instance that options.targetManagedInstanceId names, in the subscription of the twin and outside a protected group: that id and the
        <instance>/databases/<name> ids below it, and nothing else. Subscriptions and groups are compared in an ordinal compare that ignores letter case,
        as Azure does. The message of an error names no value of the id.

    .PARAMETER Context
        The context of the run: Twin, SourceCellRg and Manifest.

    .PARAMETER ResourceId
        The id that a call is about to write to.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$ResourceId
    )

    $parts = ConvertFrom-DataRestoreResourceId -ResourceId $ResourceId
    if ($null -eq $parts) { throw (New-DataRestoreWriteRefusal -Reason 'invalid-id') }
    if (-not [string]::Equals($parts.Scope, 'resource', [System.StringComparison]::Ordinal)) { throw (New-DataRestoreWriteRefusal -Reason 'group-level') }
    $twin = Get-DataRestoreTwin -Context $Context
    if (-not (Test-DataRestoreSameText -Left $parts.Subscription -Right $twin.Subscription -IgnoreCase)) { throw (New-DataRestoreWriteRefusal -Reason 'outside-twin-subscription') }

    $protected = [System.Collections.Generic.List[string]]::new()
    $cellGroup = Get-DataRestoreMember -InputObject $Context -Name 'SourceCellRg'
    if ($cellGroup -is [string] -and $cellGroup.Length -gt 0) { $protected.Add($cellGroup) }
    $productionGroup = Get-DataRestorePath -InputObject $Context -Path @('Manifest', 'spec', 'source', 'production')
    if ($productionGroup -is [string] -and $productionGroup.Length -gt 0) { $protected.Add($productionGroup) }
    $sourceId = Get-DataRestorePath -InputObject $Context -Path @('Manifest', 'spec', 'restore', 'options', 'sourceResourceId')
    $sourceParts = ConvertFrom-DataRestoreResourceId -ResourceId $sourceId
    if ($null -ne $sourceParts -and $null -ne $sourceParts.Group) { $protected.Add($sourceParts.Group) }
    foreach ($name in $protected) {
        if (Test-DataRestoreSameText -Left $parts.Group -Right $name -IgnoreCase) { throw (New-DataRestoreWriteRefusal -Reason 'source-protected') }
    }

    if (Test-DataRestoreSameText -Left $parts.Group -Right $twin.Group -IgnoreCase) { return }

    $instanceId = Get-DataRestorePath -InputObject $Context -Path @('Manifest', 'spec', 'restore', 'options', 'targetManagedInstanceId')
    $instance = ConvertFrom-DataRestoreResourceId -ResourceId $instanceId
    if ($null -ne $instance -and [string]::Equals($instance.Scope, 'resource', [System.StringComparison]::Ordinal) -and
        (Test-DataRestoreSameText -Left $instance.Type -Right 'Microsoft.Sql/managedInstances' -IgnoreCase) -and
        (Test-DataRestoreSameText -Left $instance.Subscription -Right $twin.Subscription -IgnoreCase) -and
        $parts.Segment.Count -eq ($instance.Segment.Count + 2) -and
        [string]::Equals($parts.Segment[$instance.Segment.Count], 'databases', [System.StringComparison]::OrdinalIgnoreCase)) {
        $below = $true
        for ($index = 0; $index -lt $instance.Segment.Count; $index++) {
            if (-not [string]::Equals($parts.Segment[$index], $instance.Segment[$index], [System.StringComparison]::OrdinalIgnoreCase)) { $below = $false }
        }
        if ($below) { return }
    }
    throw (New-DataRestoreWriteRefusal -Reason 'outside-twin-group')
}

# ---- the source and the administrator ----

function Test-DataRestoreSourceId {
    <#
    .SYNOPSIS
        Whether a value is the id of a resource of the given type that does not lie in the twin group.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$ResourceId,
        [Parameter(Mandatory)][string]$ResourceType,
        [AllowNull()][object]$TwinGroup
    )

    $parts = ConvertFrom-DataRestoreResourceId -ResourceId $ResourceId
    if ($null -eq $parts -or -not [string]::Equals($parts.Scope, 'resource', [System.StringComparison]::Ordinal)) { return $false }
    if (-not (Test-DataRestoreSameText -Left $parts.Type -Right $ResourceType -IgnoreCase)) { return $false }
    -not (Test-DataRestoreSameText -Left $parts.Group -Right $TwinGroup -IgnoreCase)
}

function Resolve-DataRestoreSource {
    <#
    .SYNOPSIS
        The source of a restore: the resource that options.sourceResourceId names, else the single resource of the type in the production group of the
        manifest, found through Resource Graph.

    .DESCRIPTION
        Returns { id: customer-config, state: pass, reason, resourceId } or the same check unavailable, whose reason names options.sourceResourceId (and
        spec.source.production when that is what is wrong). An option that is not the id of a resource of the type, one that names a resource in the
        twin group, a production group that is not a group name, a query that finds none, several or a cut answer: all unavailable, and the query is sent
        only for a group name that cannot change its meaning. A returned id is never inside the twin group.

    .PARAMETER Context
        The context of the run.

    .PARAMETER Options
        The options of spec.restore, a dictionary or an object.

    .PARAMETER ResourceType
        The type of the source, for example Microsoft.Sql/servers/databases.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Options,
        [Parameter(Mandatory)][string]$ResourceType
    )

    if (-not (Test-DataRestorePattern -Value $ResourceType -Pattern $script:ResourceTypePattern)) {
        throw [System.ArgumentException]::new('The resource type is not a provider namespace and one or more types.', 'ResourceType')
    }
    $twin = Get-DataRestoreTwin -Context $Context
    $named = Get-DataRestoreMember -InputObject $Options -Name 'sourceResourceId'
    if ($null -ne $named) {
        if (Test-DataRestoreSourceId -ResourceId $named -ResourceType $ResourceType -TwinGroup $twin.Group) {
            return (New-DataRestoreCheck -Id 'customer-config' -State 'pass' -Member ([ordered]@{ resourceId = $named }))
        }
        return (New-DataRestoreCheck -Id 'customer-config' -State 'unavailable' -Reason ('options.sourceResourceId is not the id of a resource of the type {0} outside the twin group.' -f $ResourceType))
    }

    $production = Get-DataRestorePath -InputObject $Context -Path @('Manifest', 'spec', 'source', 'production')
    if (-not (Test-DataRestorePattern -Value $production -Pattern $script:GroupNamePattern)) {
        return (New-DataRestoreCheck -Id 'customer-config' -State 'unavailable' -Reason 'spec.source.production is not the name of a resource group, so no query was sent: name the source in options.sourceResourceId.')
    }
    $query = "resources | where type =~ '{0}' and resourceGroup =~ '{1}' | project id, name, resourceGroup" -f $ResourceType.ToLowerInvariant(), $production
    $found = Invoke-ScanAzGraph -Context $Context -Query $query -SubscriptionId $twin.Subscription
    if ($found.Truncated -or $found.Rows.Count -ne 1) {
        $what = 'found none'
        if ($found.Truncated -or $found.Rows.Count -gt 1) { $what = 'did not find exactly one' }
        return (New-DataRestoreCheck -Id 'customer-config' -State 'unavailable' -Reason ('The production group {0} resource of the type {1}: name the source in options.sourceResourceId.' -f $what, $ResourceType))
    }
    $foundId = Get-DataRestoreMember -InputObject $found.Rows[0] -Name 'id'
    if (-not (Test-DataRestoreSourceId -ResourceId $foundId -ResourceType $ResourceType -TwinGroup $twin.Group)) {
        return (New-DataRestoreCheck -Id 'customer-config' -State 'unavailable' -Reason ('The resource that the query found is not a usable source of the type {0}: name the source in options.sourceResourceId.' -f $ResourceType))
    }
    New-DataRestoreCheck -Id 'customer-config' -State 'pass' -Member ([ordered]@{ resourceId = $foundId })
}

function Resolve-RestoreAdminPrincipal {
    <#
    .SYNOPSIS
        The Microsoft Entra administrator of a restored SQL or PostgreSQL server: options.adminObjectId, else the signed-in principal. Never a password.

    .DESCRIPTION
        Returns { id: customer-config, state, reason, objectId }. options.adminObjectId has to be a GUID that is not the nil GUID; a value that is not
        gives an unavailable check that names the option, and a valid one is taken without a call. Without it one read goes to Microsoft Graph for the
        object id of the signed-in principal and nothing else; a service principal (no such read), a refusal, a deadline that has passed and an answer
        with no object id all give an unavailable check that names options.adminObjectId. The answer, the status and the message of a failure are never
        copied into the result.

    .PARAMETER Options
        The options of spec.restore, a dictionary or an object (or $null).

    .PARAMETER Context
        Optional. Its DeadlineUtc, when it has one, stops the Graph call before it starts; without a context the call has no deadline.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Options,
        [pscustomobject]$Context
    )

    $named = Get-DataRestoreMember -InputObject $Options -Name 'adminObjectId'
    if ($null -ne $named) {
        if ((Test-DataRestorePattern -Value $named -Pattern $script:GuidPattern) -and -not [string]::Equals($named.Replace('-', '').Trim('0'), '', [System.StringComparison]::Ordinal)) {
            return (New-DataRestoreCheck -Id 'customer-config' -State 'pass' -Member ([ordered]@{ objectId = $named }))
        }
        return (New-DataRestoreCheck -Id 'customer-config' -State 'unavailable' -Reason 'options.adminObjectId is not the object id (a GUID) of a Microsoft Entra principal.')
    }

    $unavailable = 'No administrator could be resolved: name a Microsoft Entra principal in options.adminObjectId.'
    $callContext = [pscustomobject]@{}
    if ($PSBoundParameters.ContainsKey('Context')) { $callContext = $Context }
    try {
        $answer = Invoke-ScanAzRest -Context $callContext -Uri $script:GraphMeUri -Method GET -Resource $script:GraphAudience -UriParameter @{ '$select' = 'id' }
    }
    catch {
        return (New-DataRestoreCheck -Id 'customer-config' -State 'unavailable' -Reason $unavailable)
    }
    $objectId = Get-DataRestoreMember -InputObject $answer -Name 'id'
    if (-not (Test-DataRestorePattern -Value $objectId -Pattern $script:GuidPattern) -or [string]::Equals($objectId.Replace('-', '').Trim('0'), '', [System.StringComparison]::Ordinal)) {
        return (New-DataRestoreCheck -Id 'customer-config' -State 'unavailable' -Reason $unavailable)
    }
    New-DataRestoreCheck -Id 'customer-config' -State 'pass' -Member ([ordered]@{ objectId = $objectId })
}

# ---- waiting ----

function Wait-DataRestoreResource {
    <#
    .SYNOPSIS
        Reads a resource until a predicate holds, its provisioning state fails or the deadline passes. It never waits for a removal.

    .DESCRIPTION
        Returns { state: ready | failed | timeout, resource, error }, and never throws for those three. Resource is the last answer for ready and timeout
        and $null for failed, so that the service's own error text never travels in a result. A read that answers 404 is the resource not being
        there yet: the poll goes on. The provisioning state Failed or Canceled is failed. Any other failure of a read is failed, and its error names the
        status and the service code only (never the message, the body or the url); a predicate that raises is failed too. At the deadline (checked before
        every read, so a deadline that has passed makes no call) the state is timeout. The poll sleeps for -PollSeconds and never past the deadline.
        Invoke-CleanupDelete polls its own removal, so this function is for a provisioning state or a job state.

    .PARAMETER ResourceId
        The resource, or the operation, to read: an Azure id with a /providers/ segment.

    .PARAMETER ApiVersion
        yyyy-mm-dd or yyyy-mm-dd-preview.

    .PARAMETER ReadyWhen
        A script block that gets the answer of a read and returns $true when the resource is ready.

    .PARAMETER DeadlineUtc
        When to stop, in UTC or local time (a time of unspecified kind is refused).

    .PARAMETER PollSeconds
        The pause between two reads, 0 to 3600; 5 by default.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ResourceId,
        [Parameter(Mandatory)][string]$ApiVersion,
        [Parameter(Mandatory)][scriptblock]$ReadyWhen,
        [Parameter(Mandatory)][datetime]$DeadlineUtc,
        [ValidateRange(0, 3600)][double]$PollSeconds = 5
    )

    $parts = ConvertFrom-DataRestoreResourceId -ResourceId $ResourceId
    if ($null -eq $parts -or -not [string]::Equals($parts.Scope, 'resource', [System.StringComparison]::Ordinal)) {
        throw [System.ArgumentException]::new('The resource id is not a well formed Azure resource id.', 'ResourceId')
    }
    if (-not (Test-DataRestorePattern -Value $ApiVersion -Pattern $script:ApiVersionPattern)) {
        throw [System.ArgumentException]::new('The api-version is not yyyy-mm-dd or yyyy-mm-dd-preview.', 'ApiVersion')
    }
    if ($DeadlineUtc.Kind -eq [System.DateTimeKind]::Unspecified) {
        throw [System.ArgumentException]::new('A deadline of unspecified kind could be read hours off: pass a UTC or a local time.', 'DeadlineUtc')
    }
    $deadline = $DeadlineUtc.ToUniversalTime()
    $callContext = [pscustomobject]@{ DeadlineUtc = $deadline }
    $uri = '{0}?api-version={1}' -f $ResourceId, $ApiVersion
    $last = $null

    while ($true) {
        if ([datetime]::UtcNow -ge $deadline) {
            return [pscustomobject]@{ state = 'timeout'; resource = $last; error = 'The deadline passed before the resource was ready.' }
        }
        $answered = $false
        try {
            $last = Invoke-ScanAzRest -Context $callContext -Uri $uri -Method GET
            $answered = $true
        }
        catch {
            $failure = $_
            $failureId = $failure.FullyQualifiedErrorId
            if ([string]::Equals($failureId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) {
                return [pscustomobject]@{ state = 'timeout'; resource = $last; error = 'The deadline passed before the resource was ready.' }
            }
            if (-not [string]::Equals($failureId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) { throw }
            $status = Get-DataRestoreMember -InputObject $failure.Exception -Name 'StatusCode'
            if (-not ($status -is [int] -and $status -eq 404)) {
                $code = Get-DataRestoreMember -InputObject $failure.Exception -Name 'ServiceErrorCode'
                $statusText = 'unknown'
                if ($status -is [int]) { $statusText = [string]$status }
                $codeText = 'none'
                if (Test-DataRestorePattern -Value $code -Pattern $script:CodePattern) { $codeText = $code }
                return [pscustomobject]@{ state = 'failed'; resource = $null; error = ('The read failed with the status {0} and the service code {1}.' -f $statusText, $codeText) }
            }
        }

        if ($answered) {
            $provisioning = Get-DataRestorePath -InputObject $last -Path @('properties', 'provisioningState')
            foreach ($final in @('Failed', 'Canceled')) {
                if (Test-DataRestoreSameText -Left $provisioning -Right $final) {
                    return [pscustomobject]@{ state = 'failed'; resource = $null; error = ('The provisioning state is {0}.' -f $final) }
                }
            }
            try { $verdict = @(& $ReadyWhen $last) }
            catch { return [pscustomobject]@{ state = 'failed'; resource = $null; error = 'The ready condition raised an error while it read the answer.' } }
            if ($verdict.Count -eq 1 -and $verdict[0] -is [bool] -and $verdict[0]) {
                return [pscustomobject]@{ state = 'ready'; resource = $last; error = $null }
            }
        }

        $remaining = ($deadline - [datetime]::UtcNow).TotalSeconds
        $sleepSeconds = [math]::Max([double]0, [math]::Min([double]$PollSeconds, [double]$remaining))
        Start-Sleep -Milliseconds ([int][math]::Ceiling($sleepSeconds * 1000))
    }
}

# ---- the two thin wrappers over the stage-module framework ----

function Test-DataRestoreRunProvenance {
    <#
    .SYNOPSIS
        Whether a resource was created by this run: a thin wrapper over Test-RunTagProvenance, the one tag proof of the stage-module framework, with this group's containment.

    .DESCRIPTION
        Returns { exists, proven, reason } (and operatorManaged when the stage-module framework gives it), the shape of Test-<Kind>Provenance, and never throws for these cases:
        a ref outside the containment of Assert-DataRestoreWriteTarget (the twin group, or a database of the named managed instance) is not read and
        gives { exists: true, proven: false, reason: <the token of the refusal> }, so the executor reports it as failed and never as skipped; the verdict
        of Test-RunTagProvenance passes through; a missing resource is { exists: false, proven: false, reason: not-found }; a throw of any kind (a 403, a
        500, a timeout, an exceeded deadline) and a malformed verdict (no verdict, a list, a member that is not a boolean, a missing resource that is
        proven) give { exists: true, proven: false, reason: proof-unavailable }. It reads no tag, compares no tag and names no api-version of its own.

    .PARAMETER Ref
        The cleanup ref: its resourceId is the resource.

    .PARAMETER Context
        The context of the run.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    $unavailable = New-DataRestoreVerdict -Exists $true -Proven $false -Reason 'proof-unavailable'
    $resourceId = Get-DataRestoreMember -InputObject $Ref -Name 'resourceId'
    if ($resourceId -isnot [string]) { return (New-DataRestoreVerdict -Exists $true -Proven $false -Reason 'invalid-id') }
    try { Assert-DataRestoreWriteTarget -Context $Context -ResourceId $resourceId }
    catch {
        $refusal = Get-DataRestoreMember -InputObject $_.Exception -Name 'Reason'
        if (Test-DataRestorePattern -Value $refusal -Pattern $script:ReasonPattern) { return (New-DataRestoreVerdict -Exists $true -Proven $false -Reason $refusal) }
        return $unavailable
    }

    try { $verdict = Test-RunTagProvenance -Ref $Ref -Context $Context }
    catch { return $unavailable }
    if ($null -eq $verdict -or $verdict -is [System.Array]) { return $unavailable }
    $exists = Get-DataRestoreMember -InputObject $verdict -Name 'exists'
    $proven = Get-DataRestoreMember -InputObject $verdict -Name 'proven'
    $reason = Get-DataRestoreMember -InputObject $verdict -Name 'reason'
    if ($exists -isnot [bool] -or $proven -isnot [bool]) { return $unavailable }
    if ($null -ne $reason -and -not (Test-DataRestorePattern -Value $reason -Pattern $script:ReasonPattern)) { return $unavailable }
    if (-not $exists) {
        if ($proven) { return $unavailable }
        return (New-DataRestoreVerdict -Exists $false -Proven $false -Reason 'not-found')
    }
    New-DataRestoreVerdict -Exists $true -Proven $proven -Reason $reason -OperatorManaged (Get-DataRestoreMember -InputObject $verdict -Name 'operatorManaged')
}

function Assert-DataRestoreRefKind {
    <#
    .SYNOPSIS
        Refuses a ref whose id is not of the type that its kind names: a ref removes what its kind says and nothing else.

    .DESCRIPTION
        A kind that this group does not remove through Invoke-DataRestoreArmDelete raises the typed DataRestoreKindUnsupported; a resource id of another
        type raises DataRestoreWriteRefused with the reason kind-mismatch. Neither message names a value.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [AllowNull()][object]$ResourceId
    )

    $kind = Get-DataRestoreMember -InputObject $Ref -Name 'kind'
    if ($kind -isnot [string] -or -not $script:DeleteTypeByKind.ContainsKey($kind)) {
        throw (New-DataRestoreError -Id 'DataRestoreKindUnsupported' -Message 'The kind of the ref is not one that this module removes.')
    }
    $parts = ConvertFrom-DataRestoreResourceId -ResourceId $ResourceId
    foreach ($type in $script:DeleteTypeByKind[$kind]) {
        if ($null -ne $parts -and (Test-DataRestoreSameText -Left $parts.Type -Right $type -IgnoreCase)) { return }
    }
    throw (New-DataRestoreWriteRefusal -Reason 'kind-mismatch')
}

function Invoke-DataRestoreArmDelete {
    <#
    .SYNOPSIS
        Removes a resource that this run created: a thin wrapper over Invoke-CleanupDelete, the one cleanup call of the stage-module framework, with this group's checks first.

    .DESCRIPTION
        The order is fixed, and every refusal happens before the one call: Assert-DataRestoreWriteTarget (a group-level id, a source-side id, an id
        outside the twin group), the type of the id against the kind of the ref (kind-mismatch), ShouldProcess (-WhatIf makes no call at all, not even a
        read) and the proof of Test-DataRestoreRunProvenance: a missing resource is { state: skipped, reason: not-found } without a call, a resource that
        is not proven this run's raises the typed DataRestoreNotProven. Only then it makes one call, Invoke-CleanupDelete with the id of the ref, the
        api-version and the context unchanged, and returns its { state, reason }. A typed CleanupDeleteRefused or any other throw of that call reaches
        the caller unchanged: the wrapper adds no wait, no retry and no catch, sends nothing itself and has no loop. The confirmation preference of the
        caller counts even across the module boundary: the cleanup executor calls a handler with no switch below a caller that turned confirmation off.

    .PARAMETER Ref
        The cleanup ref { kind, resourceId, createdByRunId }.

    .PARAMETER ApiVersion
        The api-version of the resource type, from Get-DataRestoreApiVersion or the handler.

    .PARAMETER Context
        The context of the run.
    #>
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][string]$ApiVersion,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    $resourceId = Get-DataRestoreMember -InputObject $Ref -Name 'resourceId'
    Assert-DataRestoreWriteTarget -Context $Context -ResourceId $resourceId
    Assert-DataRestoreRefKind -Ref $Ref -ResourceId $resourceId

    # A function of a module does not see the preference variable that its caller set in a local scope, so a prompt would come up below a caller that
    # turned confirmation off (the cleanup executor passes no switch to a handler, and its caller says -Confirm:$false).
    if (-not $PSBoundParameters.ContainsKey('Confirm')) { $ConfirmPreference = $PSCmdlet.SessionState.PSVariable.GetValue('ConfirmPreference') }
    if (-not $PSCmdlet.ShouldProcess($resourceId, 'Remove the resource that this run created')) { return }

    $proof = Test-DataRestoreRunProvenance -Ref $Ref -Context $Context
    if (-not $proof.exists) { return [pscustomobject]@{ state = 'skipped'; reason = 'not-found' } }
    if (-not $proof.proven) {
        throw (New-DataRestoreError -Id 'DataRestoreNotProven' -Message 'The resource is not proven to have been created by this run, so it is not removed.' -Reason ([string]$proof.reason))
    }
    Invoke-CleanupDelete -ResourceId $resourceId -ApiVersion $ApiVersion -Context $Context
}

# ---- the network functions: private access, flexible-server network, the privacy check ----

# The private DNS zone of each group id, from one table: SQL has one, and Cosmos DB one for each API that Forge restores (not Cassandra).
$script:PrivateAccessByKind = [System.Collections.Generic.Dictionary[string, pscustomobject]]::new([System.StringComparer]::Ordinal)
$sqlZone = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$sqlZone['sqlServer'] = 'privatelink.database.windows.net'
$script:PrivateAccessByKind['sql-server'] = [pscustomobject]@{ DefaultGroupId = 'sqlServer'; Zone = $sqlZone }
$cosmosZone = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$cosmosZone['Sql'] = 'privatelink.documents.azure.com'
$cosmosZone['MongoDB'] = 'privatelink.mongo.cosmos.azure.com'
$cosmosZone['Gremlin'] = 'privatelink.gremlin.cosmos.azure.com'
$cosmosZone['Table'] = 'privatelink.table.cosmos.azure.com'
$script:PrivateAccessByKind['cosmos-account'] = [pscustomobject]@{ DefaultGroupId = 'Sql'; Zone = $cosmosZone }

# A flexible server is VNet-integrated: the service that a subnet is delegated to, and the suffix that the name of its private DNS zone ends with.
$script:FlexibleByKind = [System.Collections.Generic.Dictionary[string, pscustomobject]]::new([System.StringComparer]::Ordinal)
$script:FlexibleByKind['postgres-server'] = [pscustomobject]@{ Service = 'Microsoft.DBforPostgreSQL/flexibleServers'; Suffix = 'postgres.database.azure.com' }
$script:FlexibleByKind['mysql-server'] = [pscustomobject]@{ Service = 'Microsoft.DBforMySQL/flexibleServers'; Suffix = 'mysql.database.azure.com' }

# The kinds that Test-RestoredResourcePrivate judges.
$script:PrivacyKind = [System.Collections.Generic.HashSet[string]]::new([string[]]@('sql-server', 'cosmos-account', 'postgres-server', 'mysql-server', 'aks-cluster'), [System.StringComparer]::Ordinal)

# How long a provider waits for a private endpoint when its context has no deadline.
$script:EndpointWaitMinutes = 30

function Get-DataRestoreArmResource {
    <#
    .SYNOPSIS
        One read of an Azure id: { exists, body }. A 404 is exists false; every other failure reaches the caller unchanged.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ResourceId,
        [Parameter(Mandatory)][string]$Service
    )

    $uri = '{0}?api-version={1}' -f $ResourceId, (Get-DataRestoreApiVersion -Service $Service)
    try { $body = Invoke-ScanAzRest -Context $Context -Uri $uri -Method GET }
    catch {
        $status = Get-DataRestoreMember -InputObject $_.Exception -Name 'StatusCode'
        if ([string]::Equals($_.FullyQualifiedErrorId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal) -and $status -is [int] -and $status -eq 404) {
            return [pscustomobject]@{ exists = $false; body = $null }
        }
        throw
    }
    [pscustomobject]@{ exists = $true; body = $body }
}

function Invoke-DataRestorePut {
    <#
    .SYNOPSIS
        The one write of the network functions: a PUT of a body to an Azure id. The answer is not used.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ResourceId,
        [Parameter(Mandatory)][string]$Service,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Body
    )

    $uri = '{0}?api-version={1}' -f $ResourceId, (Get-DataRestoreApiVersion -Service $Service)
    $null = Invoke-ScanAzRest -Context $Context -Uri $uri -Method PUT -Body $Body
}

function Add-DataRestoreCleanupRefOnce {
    <#
    .SYNOPSIS
        Records a cleanup ref before the call that creates its resource, unless the context already holds one of that kind and id (a resumed run).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$ResourceId,
        [switch]$Adopted
    )

    $restore = Get-DataRestoreMember -InputObject $Context -Name 'Restore'
    $refs = Get-DataRestoreList -Value (Get-DataRestoreMember -InputObject $restore -Name 'CleanupRefs')
    $recorded = $null
    foreach ($entry in $refs) {
        $entryKind = Get-DataRestoreMember -InputObject $entry -Name 'kind'
        $entryId = Get-DataRestoreMember -InputObject $entry -Name 'resourceId'
        if ((Test-DataRestoreSameText -Left $entryKind -Right $Kind) -and (Test-DataRestoreSameText -Left $entryId -Right $ResourceId -IgnoreCase)) { $recorded = $entry; break }
    }
    if ($null -eq $recorded) {
        $null = Add-RestoreCleanupRef -Context $Context -Kind $Kind -ResourceId $ResourceId
        $recorded = @($Context.Restore.CleanupRefs | Where-Object { (Test-DataRestoreSameText -Left (Get-DataRestoreMember -InputObject $_ -Name 'kind') -Right $Kind) -and (Test-DataRestoreSameText -Left (Get-DataRestoreMember -InputObject $_ -Name 'resourceId') -Right $ResourceId -IgnoreCase) })[0]
    }
    $hasAdopted = $null -ne (Get-DataRestoreMember -InputObject $recorded -Name 'adopted')
    if ($Adopted -or $hasAdopted) { [void](Set-RestoreCleanupProof -Context $Context -Kind $Kind -ResourceId $ResourceId -Proof @{ adopted = [bool]$Adopted }) }
}

function Test-DataRestoreZoneLinked {
    <#
    .SYNOPSIS
        Whether a private DNS zone has a virtual network link to the given network.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ZoneId,
        [Parameter(Mandatory)][string]$VnetId
    )

    $links = Get-DataRestoreArmResource -Context $Context -ResourceId ($ZoneId + '/virtualNetworkLinks') -Service 'private-dns'
    if (-not $links.exists) { return $false }
    $items = Get-DataRestoreList -Value (Get-DataRestoreMember -InputObject $links.body -Name 'value')
    foreach ($item in $items) {
        $linked = Get-DataRestorePath -InputObject $item -Path @('properties', 'virtualNetwork', 'id')
        if (Test-DataRestoreSameText -Left $linked -Right $VnetId -IgnoreCase) { return $true }
    }
    $false
}

function Get-DataRestoreZoneState {
    <#
    .SYNOPSIS
        What a private DNS zone of the twin group is for this run: absent, adopt (this run created it), reuse (another owner created it) or unprovable
        (the proof could not be read), and whether it is linked to the twin network.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ZoneId,
        [Parameter(Mandatory)][string]$VnetId
    )

    $zone = Get-DataRestoreArmResource -Context $Context -ResourceId $ZoneId -Service 'private-dns'
    if (-not $zone.exists) { return [pscustomobject]@{ State = 'absent'; Linked = $false } }
    $linked = Test-DataRestoreZoneLinked -Context $Context -ZoneId $ZoneId -VnetId $VnetId
    $proof = Test-DataRestoreRunProvenance -Ref ([pscustomobject]@{ kind = 'private-dns-zone'; resourceId = $ZoneId; createdByRunId = $Context.RunId }) -Context $Context
    if ($proof.proven) { return [pscustomobject]@{ State = 'adopt'; Linked = $linked } }
    if (Test-DataRestoreSameText -Left $proof.reason -Right 'proof-unavailable') { return [pscustomobject]@{ State = 'unprovable'; Linked = $linked } }
    [pscustomobject]@{ State = 'reuse'; Linked = $linked }
}

function New-DataRestorePrivateAccess {
    <#
    .SYNOPSIS
        The private access of a restored SQL server or Cosmos DB account: a private DNS zone with its link to the twin network, a private endpoint in
        the -pe subnet of the twin network, and the zone group that registers the endpoint in the zone.

    .DESCRIPTION
        Returns one check { id, state, reason }: pass (id private-endpoint) with privateEndpointId, privateDnsZoneId and subnetId, unavailable (id
        target-vnet when the twin network has none or several subnets whose name ends -pe, private-dns when a zone of the twin group that this run did not
        create is not linked to the twin network, private-endpoint for an endpoint of the name of this run that this run did not create or that
        connects elsewhere, or that does not reach Succeeded) or whatif. The kind is sql-server (group id sqlServer) or cosmos-account (group id Sql,
        MongoDB, Gremlin or Table, from one table); a flexible server is VNet-integrated and has no private endpoint, so any other kind, and a group id that
        the kind does not have, raise the typed DataRestoreKindUnsupported. The target is a write toward it and goes through
        Assert-DataRestoreWriteTarget (DataRestoreWriteRefused). Everything is read first and nothing is written for an unavailable answer. Then each
        resource this run creates is recorded with Add-RestoreCleanupRef before the call that creates it: the zone, then (after its link) the endpoint;
        the link goes with its zone and the zone group with its endpoint, so neither is a ref. A zone or an endpoint that the proof of this run says it
        created is adopted (nothing is written again, and the ref is recorded once); a zone of the twin group that this run did not create is reused when it
        is linked to the twin network and is never listed. Tags come from Get-ForgeRunTag. -WhatIf makes no call at all, reads included.

    .PARAMETER Context
        The context of the run.

    .PARAMETER TargetResourceId
        The restored SQL server or Cosmos DB account, in the twin group.

    .PARAMETER Kind
        sql-server or cosmos-account.

    .PARAMETER GroupId
        The group id of the endpoint; sqlServer or Sql by default.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$TargetResourceId,
        [Parameter(Mandatory)][string]$Kind,
        [string]$GroupId
    )

    if (-not $script:PrivateAccessByKind.ContainsKey($Kind)) {
        throw (New-DataRestoreError -Id 'DataRestoreKindUnsupported' -Message 'A private endpoint is made for a SQL server or a Cosmos DB account only: a flexible server is VNet-integrated and has none.')
    }
    $table = $script:PrivateAccessByKind[$Kind]
    $selectedGroupId = $table.DefaultGroupId
    if ($PSBoundParameters.ContainsKey('GroupId')) { $selectedGroupId = $GroupId }
    if (-not $table.Zone.ContainsKey($selectedGroupId)) {
        throw (New-DataRestoreError -Id 'DataRestoreKindUnsupported' -Message 'The group id is not one that this kind has.')
    }
    Assert-DataRestoreWriteTarget -Context $Context -ResourceId $TargetResourceId

    $twin = Get-DataRestoreTwin -Context $Context
    $zoneId = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Network/privateDnsZones/{2}' -f $twin.Subscription, $twin.Group, $table.Zone[$selectedGroupId]
    $endpointId = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Network/privateEndpoints/{2}' -f $twin.Subscription, $twin.Group, (New-DataRestoreName -Kind 'private-endpoint' -RunId $Context.RunId)
    Assert-DataRestoreWriteTarget -Context $Context -ResourceId $zoneId
    if (-not $PSCmdlet.ShouldProcess($endpointId, 'Create the private access of the restored resource')) {
        return (New-DataRestoreCheck -Id 'private-endpoint' -State 'whatif' -Reason 'What if: a private DNS zone, its link, a private endpoint and its zone group would be created in the twin group.')
    }

    # Reads first: the twin network and its subnet, the zone, the endpoint. Nothing is written or listed until every answer is in.
    $vnetId = $twin.VnetId
    $vnetParts = ConvertFrom-DataRestoreResourceId -ResourceId $vnetId
    if ($null -eq $vnetParts -or -not (Test-DataRestoreSameText -Left $vnetParts.Type -Right 'Microsoft.Network/virtualNetworks' -IgnoreCase)) {
        return (New-DataRestoreCheck -Id 'target-vnet' -State 'unavailable' -Reason 'The context names no virtual network of the twin.')
    }
    $vnet = Get-DataRestoreArmResource -Context $Context -ResourceId $vnetId -Service 'private-access'
    if (-not $vnet.exists) { return (New-DataRestoreCheck -Id 'target-vnet' -State 'unavailable' -Reason 'The virtual network of the twin does not exist.') }
    $candidate = [System.Collections.Generic.List[string]]::new()
    $subnets = Get-DataRestoreList -Value (Get-DataRestorePath -InputObject $vnet.body -Path @('properties', 'subnets'))
    foreach ($subnet in $subnets) {
        $subnetName = Get-DataRestoreMember -InputObject $subnet -Name 'name'
        if ((Test-DataRestorePattern -Value $subnetName -Pattern $script:SegmentPattern) -and $subnetName.EndsWith('-pe', [System.StringComparison]::Ordinal)) { $candidate.Add($subnetName) }
    }
    if ($candidate.Count -ne 1) {
        $what = 'has no subnet whose name ends -pe'
        if ($candidate.Count -gt 1) { $what = 'has several subnets whose name ends -pe' }
        return (New-DataRestoreCheck -Id 'target-vnet' -State 'unavailable' -Reason ('The virtual network of the twin {0}, so the private endpoint has no place.' -f $what))
    }
    $subnetId = '{0}/subnets/{1}' -f $vnetId, $candidate[0]

    $zone = Get-DataRestoreZoneState -Context $Context -ZoneId $zoneId -VnetId $vnetId
    if ([string]::Equals($zone.State, 'unprovable', [System.StringComparison]::Ordinal)) {
        return (New-DataRestoreCheck -Id 'private-dns' -State 'unavailable' -Reason 'The private DNS zone exists and whether this run created it could not be proven, so it is neither reused nor changed.')
    }
    if ([string]::Equals($zone.State, 'reuse', [System.StringComparison]::Ordinal) -and -not $zone.Linked) {
        return (New-DataRestoreCheck -Id 'private-dns' -State 'unavailable' -Reason 'A private DNS zone of the twin group that this run did not create exists and is not linked to the twin network, so it is neither reused nor changed.')
    }

    $endpoint = Get-DataRestoreArmResource -Context $Context -ResourceId $endpointId -Service 'private-access'
    $groupExists = $false
    if ($endpoint.exists) {
        $proof = Test-DataRestoreRunProvenance -Ref ([pscustomobject]@{ kind = 'private-endpoint'; resourceId = $endpointId; createdByRunId = $Context.RunId }) -Context $Context
        if (-not $proof.proven) {
            return (New-DataRestoreCheck -Id 'private-endpoint' -State 'unavailable' -Reason 'A private endpoint of the name of this run exists and this run did not create it (or that could not be proven), so it is neither adopted nor changed.')
        }
        $sameTarget = $false
        $connections = Get-DataRestoreList -Value (Get-DataRestorePath -InputObject $endpoint.body -Path @('properties', 'privateLinkServiceConnections'))
        foreach ($connection in $connections) {
            $connectedTo = Get-DataRestorePath -InputObject $connection -Path @('properties', 'privateLinkServiceId')
            if (Test-DataRestoreSameText -Left $connectedTo -Right $TargetResourceId -IgnoreCase) { $sameTarget = $true }
        }
        if (-not $sameTarget) {
            return (New-DataRestoreCheck -Id 'private-endpoint' -State 'unavailable' -Reason 'The private endpoint of the name of this run connects to another resource than the target.')
        }
        $existingGroup = Get-DataRestoreArmResource -Context $Context -ResourceId ($endpointId + '/privateDnsZoneGroups/default') -Service 'private-access'
        $groupExists = $existingGroup.exists
    }

    # Writes: a ref goes in before the call that creates its resource.
    $runTag = Get-ForgeRunTag -RunId $Context.RunId -TtlMinutes $Context.Extension.TtlMinutes
    if (-not [string]::Equals($zone.State, 'reuse', [System.StringComparison]::Ordinal)) {
        Add-DataRestoreCleanupRefOnce -Context $Context -Kind 'private-dns-zone' -ResourceId $zoneId -Adopted:([string]::Equals($zone.State, 'adopt', [System.StringComparison]::Ordinal))
        if ([string]::Equals($zone.State, 'absent', [System.StringComparison]::Ordinal)) {
            Invoke-DataRestorePut -Context $Context -ResourceId $zoneId -Service 'private-dns' -Body @{ location = 'global'; tags = $runTag }
        }
        if (-not $zone.Linked) {
            $linkName = 'link-{0}' -f (Get-DataRestoreHash -RunId $Context.RunId)
            Invoke-DataRestorePut -Context $Context -ResourceId ($zoneId + '/virtualNetworkLinks/' + $linkName) -Service 'private-dns' -Body @{
                location   = 'global'
                tags       = $runTag
                properties = @{ virtualNetwork = @{ id = $vnetId }; registrationEnabled = $false }
            }
        }
    }
    Add-DataRestoreCleanupRefOnce -Context $Context -Kind 'private-endpoint' -ResourceId $endpointId -Adopted:$endpoint.exists
    if (-not $endpoint.exists) {
        $connectionName = '{0}-conn' -f ($endpointId -split '/')[-1]
        Invoke-DataRestorePut -Context $Context -ResourceId $endpointId -Service 'private-access' -Body @{
            location   = $twin.Region
            tags       = $runTag
            properties = @{
                subnet                        = @{ id = $subnetId }
                privateLinkServiceConnections = @(@{ name = $connectionName; properties = @{ privateLinkServiceId = $TargetResourceId; groupIds = @($selectedGroupId) } })
            }
        }
    }

    $deadline = Get-DataRestoreMember -InputObject $Context -Name 'DeadlineUtc'
    if ($deadline -isnot [datetime]) { $deadline = [datetime]::UtcNow.AddMinutes($script:EndpointWaitMinutes) }
    $ready = Wait-DataRestoreResource -ResourceId $endpointId -ApiVersion (Get-DataRestoreApiVersion -Service 'private-access') -DeadlineUtc $deadline -ReadyWhen {
        param($Body)
        Test-DataRestoreSameText -Left (Get-DataRestorePath -InputObject $Body -Path @('properties', 'provisioningState')) -Right 'Succeeded'
    }
    if (-not [string]::Equals($ready.state, 'ready', [System.StringComparison]::Ordinal)) {
        return (New-DataRestoreCheck -Id 'private-endpoint' -State 'unavailable' -Reason ('The private endpoint did not reach the provisioning state Succeeded: {0}.' -f $ready.state))
    }
    if (-not $groupExists) {
        Invoke-DataRestorePut -Context $Context -ResourceId ($endpointId + '/privateDnsZoneGroups/default') -Service 'private-access' -Body @{
            properties = @{ privateDnsZoneConfigs = @(@{ name = 'config'; properties = @{ privateDnsZoneId = $zoneId } }) }
        }
    }
    New-DataRestoreCheck -Id 'private-endpoint' -State 'pass' -Member ([ordered]@{ privateEndpointId = $endpointId; privateDnsZoneId = $zoneId; subnetId = $subnetId })
}

function New-DataRestoreFlexibleNetwork {
    <#
    .SYNOPSIS
        The network of a restored PostgreSQL or MySQL flexible server: the one subnet of the twin network that is delegated to the service and a private
        DNS zone linked to the twin network. It creates no subnet and no private endpoint.

    .DESCRIPTION
        Returns one check { id: target-vnet, state, reason }: pass with delegatedSubnetId and privateDnsZoneId for the restore request, unavailable (a twin
        network in another region than the twin, no subnet delegated to the service, several without options.delegatedSubnetId, or a named subnet that is
        not of the twin network or not delegated to the service; private-dns for a zone of the name of this run that this run did not create or whose
        owner could not be proven) or whatif. The twin add-on, the lab or the customer supplies the subnet and the function never creates, changes
        or deletes one. A zone of the twin group that is linked to the twin network and whose name ends with the suffix of the service is reused (the first
        in ordinal order of the name), else a tagged zone <label>.private.<suffix> (never named like a server) and its link are created, the zone listed
        with Add-RestoreCleanupRef before the call that creates it. A zone that this run created is adopted and listed once; a reused one is never listed.
        The kind is postgres-server or mysql-server; any other raises the typed DataRestoreKindUnsupported. -WhatIf makes no call at all, reads included.

    .PARAMETER Context
        The context of the run.

    .PARAMETER Kind
        postgres-server or mysql-server.

    .PARAMETER Options
        The options of spec.restore; options.delegatedSubnetId names a customer-supplied subnet.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Kind,
        [AllowNull()][object]$Options
    )

    if (-not $script:FlexibleByKind.ContainsKey($Kind)) {
        throw (New-DataRestoreError -Id 'DataRestoreKindUnsupported' -Message 'A network of this kind is made for a PostgreSQL or a MySQL flexible server only.')
    }
    $service = $script:FlexibleByKind[$Kind]
    $twin = Get-DataRestoreTwin -Context $Context
    $zoneBase = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Network/privateDnsZones' -f $twin.Subscription, $twin.Group
    $zoneId = '{0}/zone{1}.private.{2}' -f $zoneBase, (Get-DataRestoreHash -RunId $Context.RunId), $service.Suffix
    Assert-DataRestoreWriteTarget -Context $Context -ResourceId $zoneId
    if (-not $PSCmdlet.ShouldProcess($zoneId, 'Resolve the delegated subnet and the private DNS zone of the flexible server')) {
        return (New-DataRestoreCheck -Id 'target-vnet' -State 'whatif' -Reason 'What if: a delegated subnet of the twin network and a private DNS zone linked to it would be resolved, and a zone and its link created when none exists.')
    }

    $vnetId = $twin.VnetId
    $vnetParts = ConvertFrom-DataRestoreResourceId -ResourceId $vnetId
    if ($null -eq $vnetParts -or -not (Test-DataRestoreSameText -Left $vnetParts.Type -Right 'Microsoft.Network/virtualNetworks' -IgnoreCase)) {
        return (New-DataRestoreCheck -Id 'target-vnet' -State 'unavailable' -Reason 'The context names no virtual network of the twin.')
    }
    $vnet = Get-DataRestoreArmResource -Context $Context -ResourceId $vnetId -Service 'private-access'
    if (-not $vnet.exists) { return (New-DataRestoreCheck -Id 'target-vnet' -State 'unavailable' -Reason 'The virtual network of the twin does not exist.') }
    $vnetLocation = Get-DataRestoreMember -InputObject $vnet.body -Name 'location'
    if (-not (Test-DataRestoreSameText -Left $vnetLocation -Right $twin.Region -IgnoreCase)) {
        return (New-DataRestoreCheck -Id 'target-vnet' -State 'unavailable' -Reason 'The virtual network of the twin does not lie in the region of the twin, and a flexible server is restored in that region.')
    }

    $delegated = [System.Collections.Generic.List[string]]::new()
    $subnets = Get-DataRestoreList -Value (Get-DataRestorePath -InputObject $vnet.body -Path @('properties', 'subnets'))
    foreach ($subnet in $subnets) {
        $subnetName = Get-DataRestoreMember -InputObject $subnet -Name 'name'
        if (-not (Test-DataRestorePattern -Value $subnetName -Pattern $script:SegmentPattern)) { continue }
        $delegations = Get-DataRestoreList -Value (Get-DataRestorePath -InputObject $subnet -Path @('properties', 'delegations'))
        foreach ($delegation in $delegations) {
            $delegatedTo = Get-DataRestorePath -InputObject $delegation -Path @('properties', 'serviceName')
            if (Test-DataRestoreSameText -Left $delegatedTo -Right $service.Service -IgnoreCase) {
                $delegated.Add(('{0}/subnets/{1}' -f $vnetId, $subnetName))
                break
            }
        }
    }
    $delegatedSubnetId = $null
    $named = Get-DataRestoreMember -InputObject $Options -Name 'delegatedSubnetId'
    if ($null -ne $named) {
        foreach ($candidateId in $delegated) {
            if (Test-DataRestoreSameText -Left $candidateId -Right $named -IgnoreCase) { $delegatedSubnetId = $candidateId }
        }
        if ($null -eq $delegatedSubnetId) {
            return (New-DataRestoreCheck -Id 'target-vnet' -State 'unavailable' -Reason ('options.delegatedSubnetId does not name a subnet of the twin network that is delegated to {0}.' -f $service.Service))
        }
    }
    elseif ($delegated.Count -eq 0) {
        return (New-DataRestoreCheck -Id 'target-vnet' -State 'unavailable' -Reason ('The twin network has no subnet delegated to {0}: the twin add-on, the lab or the customer provides one (options.delegatedSubnetId names a customer subnet).' -f $service.Service))
    }
    elseif ($delegated.Count -gt 1) {
        return (New-DataRestoreCheck -Id 'target-vnet' -State 'unavailable' -Reason ('The twin network has several subnets delegated to {0}: name one in options.delegatedSubnetId.' -f $service.Service))
    }
    else { $delegatedSubnetId = $delegated[0] }

    # The zone: the one of this run first (a resumed run adopts it), then a linked zone that the twin group already holds, else a new one.
    $chosenId = $null
    $chosen = $null
    $own = Get-DataRestoreZoneState -Context $Context -ZoneId $zoneId -VnetId $vnetId
    if ([string]::Equals($own.State, 'unprovable', [System.StringComparison]::Ordinal)) {
        return (New-DataRestoreCheck -Id 'private-dns' -State 'unavailable' -Reason 'The private DNS zone of the name of this run exists and whether this run created it could not be proven, so it is neither reused nor changed.')
    }
    if ([string]::Equals($own.State, 'adopt', [System.StringComparison]::Ordinal)) { $chosenId = $zoneId; $chosen = $own }
    else {
        $listed = Get-DataRestoreArmResource -Context $Context -ResourceId $zoneBase -Service 'private-dns'
        $names = [System.Collections.Generic.List[string]]::new()
        if ($listed.exists) {
            foreach ($item in (Get-DataRestoreList -Value (Get-DataRestoreMember -InputObject $listed.body -Name 'value'))) {
                $itemName = Get-DataRestoreMember -InputObject $item -Name 'name'
                if ((Test-DataRestorePattern -Value $itemName -Pattern $script:SegmentPattern) -and $itemName.EndsWith('.' + $service.Suffix, [System.StringComparison]::OrdinalIgnoreCase)) { $names.Add($itemName) }
            }
        }
        $ordered = [string[]]$names.ToArray()
        [System.Array]::Sort($ordered, [System.StringComparer]::Ordinal)
        foreach ($zoneName in $ordered) {
            $candidateZoneId = '{0}/{1}' -f $zoneBase, $zoneName
            if (-not (Test-DataRestoreZoneLinked -Context $Context -ZoneId $candidateZoneId -VnetId $vnetId)) { continue }
            $state = Get-DataRestoreZoneState -Context $Context -ZoneId $candidateZoneId -VnetId $vnetId
            if ([string]::Equals($state.State, 'unprovable', [System.StringComparison]::Ordinal)) {
                return (New-DataRestoreCheck -Id 'private-dns' -State 'unavailable' -Reason 'A private DNS zone of the twin group exists and whether this run created it could not be proven, so it is neither reused nor changed.')
            }
            if ($state.Linked) { $chosenId = $candidateZoneId; $chosen = $state; break }
        }
        if ($null -eq $chosen) {
            if ([string]::Equals($own.State, 'reuse', [System.StringComparison]::Ordinal)) {
                return (New-DataRestoreCheck -Id 'private-dns' -State 'unavailable' -Reason 'A private DNS zone of the name of this run exists, this run did not create it and it is not linked to the twin network, so it is neither reused nor changed.')
            }
            $chosenId = $zoneId
            $chosen = [pscustomobject]@{ State = 'absent'; Linked = $false }
        }
    }

    if (-not [string]::Equals($chosen.State, 'reuse', [System.StringComparison]::Ordinal)) {
        $runTag = Get-ForgeRunTag -RunId $Context.RunId -TtlMinutes $Context.Extension.TtlMinutes
        Add-DataRestoreCleanupRefOnce -Context $Context -Kind 'private-dns-zone' -ResourceId $chosenId -Adopted:([string]::Equals($chosen.State, 'adopt', [System.StringComparison]::Ordinal))
        if ([string]::Equals($chosen.State, 'absent', [System.StringComparison]::Ordinal)) {
            Invoke-DataRestorePut -Context $Context -ResourceId $chosenId -Service 'private-dns' -Body @{ location = 'global'; tags = $runTag }
        }
        if (-not $chosen.Linked) {
            $linkName = 'link-{0}' -f (Get-DataRestoreHash -RunId $Context.RunId)
            Invoke-DataRestorePut -Context $Context -ResourceId ($chosenId + '/virtualNetworkLinks/' + $linkName) -Service 'private-dns' -Body @{
                location   = 'global'
                tags       = $runTag
                properties = @{ virtualNetwork = @{ id = $vnetId }; registrationEnabled = $false }
            }
        }
    }
    New-DataRestoreCheck -Id 'target-vnet' -State 'pass' -Member ([ordered]@{ delegatedSubnetId = $delegatedSubnetId; privateDnsZoneId = $chosenId })
}

function Read-DataRestoreArmForPrivacy {
    <#
    .SYNOPSIS
        One read for the privacy check: { ok, body }. A failed read (any status) and a passed deadline are ok false, so that the verdict is unverifiable.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ResourceId,
        [Parameter(Mandatory)][string]$Service
    )

    $uri = '{0}?api-version={1}' -f $ResourceId, (Get-DataRestoreApiVersion -Service $Service)
    try { $body = Invoke-ScanAzRest -Context $Context -Uri $uri -Method GET }
    catch {
        $failureId = $_.FullyQualifiedErrorId
        if ([string]::Equals($failureId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal) -or [string]::Equals($failureId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) {
            return [pscustomobject]@{ ok = $false; body = $null }
        }
        throw
    }
    [pscustomobject]@{ ok = $true; body = $body }
}

function Get-DataRestoreEndpointReason {
    <#
    .SYNOPSIS
        Why the approved private endpoint connections of a SQL server or a Cosmos DB account are not all in the twin network, or $null when one at
        least exists and every approved one is.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][object]$Properties
    )

    $approved = [System.Collections.Generic.List[object]]::new()
    $connections = Get-DataRestoreList -Value (Get-DataRestoreMember -InputObject $Properties -Name 'privateEndpointConnections')
    foreach ($connection in $connections) {
        $status = Get-DataRestorePath -InputObject $connection -Path @('properties', 'privateLinkServiceConnectionState', 'status')
        if (Test-DataRestoreSameText -Left $status -Right 'Approved' -IgnoreCase) { $approved.Add($connection) }
    }
    if ($approved.Count -eq 0) { return 'no-approved-private-endpoint' }
    $twin = Get-DataRestoreTwin -Context $Context
    if ($null -eq (ConvertFrom-DataRestoreResourceId -ResourceId $twin.VnetId)) { return 'unverifiable' }
    $prefix = '{0}/subnets/' -f $twin.VnetId
    foreach ($connection in $approved) {
        $endpointId = Get-DataRestorePath -InputObject $connection -Path @('properties', 'privateEndpoint', 'id')
        $endpointParts = ConvertFrom-DataRestoreResourceId -ResourceId $endpointId
        if ($null -eq $endpointParts -or -not (Test-DataRestoreSameText -Left $endpointParts.Type -Right 'Microsoft.Network/privateEndpoints' -IgnoreCase)) { return 'unverifiable' }
        $read = Read-DataRestoreArmForPrivacy -Context $Context -ResourceId $endpointId -Service 'private-access'
        if (-not $read.ok) { return 'unverifiable' }
        $subnetId = Get-DataRestorePath -InputObject $read.body -Path @('properties', 'subnet', 'id')
        if ($subnetId -isnot [string]) { return 'unverifiable' }
        if (-not $subnetId.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return 'private-endpoint-outside-twin' }
    }
    $null
}

function Get-DataRestorePrivacyReason {
    <#
    .SYNOPSIS
        Why a restored resource is not private by the rule of its kind, a token, or $null when it is private.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Resource,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][object]$Properties,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    if ([string]::Equals($Kind, 'aks-cluster', [System.StringComparison]::Ordinal)) {
        $privateApi = Get-DataRestorePath -InputObject $Properties -Path @('apiServerAccessProfile', 'enablePrivateCluster')
        if ($privateApi -is [bool] -and $privateApi) { return $null }
        return 'api-server-public'
    }
    if ($script:FlexibleByKind.ContainsKey($Kind)) {
        $network = Get-DataRestoreMember -InputObject $Properties -Name 'network'
        $subnet = Get-DataRestoreMember -InputObject $network -Name 'delegatedSubnetResourceId'
        if ($subnet -isnot [string] -or $subnet.Length -eq 0) { return 'not-vnet-integrated' }
        if (-not (Test-DataRestoreSameText -Left (Get-DataRestoreMember -InputObject $network -Name 'publicNetworkAccess') -Right 'Disabled' -IgnoreCase)) { return 'public-access-not-disabled' }
        $twin = Get-DataRestoreTwin -Context $Context
        if ($null -eq (ConvertFrom-DataRestoreResourceId -ResourceId $twin.VnetId)) { return 'unverifiable' }
        if (-not $subnet.StartsWith(('{0}/subnets/' -f $twin.VnetId), [System.StringComparison]::OrdinalIgnoreCase)) { return 'subnet-outside-twin' }
        return $null
    }

    if (-not (Test-DataRestoreSameText -Left (Get-DataRestoreMember -InputObject $Properties -Name 'publicNetworkAccess') -Right 'Disabled' -IgnoreCase)) { return 'public-access-not-disabled' }
    if ([string]::Equals($Kind, 'sql-server', [System.StringComparison]::Ordinal)) {
        $resourceId = Get-DataRestoreMember -InputObject $Resource -Name 'id'
        $parts = ConvertFrom-DataRestoreResourceId -ResourceId $resourceId
        if ($null -eq $parts -or -not (Test-DataRestoreSameText -Left $parts.Type -Right 'Microsoft.Sql/servers' -IgnoreCase)) { return 'unverifiable' }
        foreach ($rule in @(@('firewallRules', 'ip-rule-present'), @('virtualNetworkRules', 'network-rule-present'))) {
            $read = Read-DataRestoreArmForPrivacy -Context $Context -ResourceId ('{0}/{1}' -f $resourceId, $rule[0]) -Service 'azure-sql-restore'
            if (-not $read.ok) { return 'unverifiable' }
            $value = Get-DataRestoreMember -InputObject $read.body -Name 'value'
            if ($null -eq $value) { return 'unverifiable' }
            $items = Get-DataRestoreList -Value $value
            if ($items.Count -gt 0) { return $rule[1] }
        }
    }
    else {
        $ipRules = Get-DataRestoreMember -InputObject $Properties -Name 'ipRules'
        $networkRules = Get-DataRestoreMember -InputObject $Properties -Name 'virtualNetworkRules'
        if ($null -eq $ipRules -or $null -eq $networkRules) { return 'unverifiable' }
        $ipItems = Get-DataRestoreList -Value $ipRules
        if ($ipItems.Count -gt 0) { return 'ip-rule-present' }
        $networkItems = Get-DataRestoreList -Value $networkRules
        if ($networkItems.Count -gt 0) { return 'network-rule-present' }
    }
    Get-DataRestoreEndpointReason -Context $Context -Properties $Properties
}

function Test-RestoredResourcePrivate {
    <#
    .SYNOPSIS
        Whether a restored resource is private, by the rule of its kind, and why not.

    .DESCRIPTION
        Returns { private: bool, reason }; reason is $null for private and one token of public-access-not-disabled, ip-rule-present, network-rule-present,
        no-approved-private-endpoint, private-endpoint-outside-twin, not-vnet-integrated, subnet-outside-twin, api-server-public and unverifiable. A SQL
        server or a Cosmos DB account is private only when public network access is off, it holds no IP rule (not 0.0.0.0 either) and no virtual network
        rule, at least one private endpoint connection is approved and EVERY approved connection belongs to a private endpoint in a subnet of the twin
        network (a pending connection beside an approved one is ignored); the rules of a SQL server are read from the service, those of a Cosmos DB
        account are in its document. A PostgreSQL or MySQL flexible server is private only when it is VNet-integrated into a delegated subnet of the twin
        network with public network access off (a public-access server never is, whatever its rules). An AKS cluster is private when its API server is.
        A document that cannot be read (nothing, a text, a list, an object with no properties), a read that fails and a deadline that has passed give
        { private: false, reason: unverifiable }: the function never throws for them. Only a kind that it does not judge raises DataRestoreKindUnsupported.

    .PARAMETER Resource
        The restored resource as the service returns it: a dictionary or an object.

    .PARAMETER Kind
        sql-server, cosmos-account, postgres-server, mysql-server or aks-cluster.

    .PARAMETER Context
        The context of the run: Twin.VnetId is the network that an endpoint or a subnet has to belong to.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object]$Resource,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    if (-not $script:PrivacyKind.Contains($Kind)) {
        throw (New-DataRestoreError -Id 'DataRestoreKindUnsupported' -Message 'The privacy of this kind is not judged by this module.')
    }
    $properties = $null
    if ($Resource -is [System.Collections.IDictionary] -or $Resource -is [System.Management.Automation.PSCustomObject]) {
        $properties = Get-DataRestoreMember -InputObject $Resource -Name 'properties'
    }
    if ($properties -isnot [System.Collections.IDictionary] -and $properties -isnot [System.Management.Automation.PSCustomObject]) {
        return [pscustomobject]@{ private = $false; reason = 'unverifiable' }
    }
    $reason = Get-DataRestorePrivacyReason -Resource $Resource -Kind $Kind -Properties $properties -Context $Context
    if ($null -eq $reason) { return [pscustomobject]@{ private = $true; reason = $null } }
    [pscustomobject]@{ private = $false; reason = $reason }
}

Export-ModuleMember -Function Get-DataRestoreApiVersion, Resolve-DataRestoreSource, Test-DataRestoreWindow, New-DataRestoreName, Resolve-RestoreAdminPrincipal, Wait-DataRestoreResource, New-DataRestorePrivateAccess, New-DataRestoreFlexibleNetwork, Test-RestoredResourcePrivate, Assert-DataRestoreWriteTarget, Test-DataRestoreRunProvenance, Invoke-DataRestoreArmDelete
