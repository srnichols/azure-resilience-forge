#Requires -Version 7.4

# AzureBackupRest.psm1: the one door from the restore providers of the azure-backup-restore group to Azure Backup, and the helpers that read what a restore produced.
#
#   Invoke-AzureBackupRest     every call toward Microsoft.RecoveryServices and Microsoft.DataProtection goes through this function and no other. It sends
#                              reads (GET) and exactly three POST actions (the restore of a recovery point, the validate-restore and the restorable time
#                              ranges of a Backup instance). Every other method, every other POST, a host other than Azure Resource Manager and a path that
#                              is malformed or outside the two namespaces is refused with the typed AzureBackupWriteRefused before az starts. A restore of
#                              a recovery point must ask for RestoreDisks or AlternateLocation. A 429 and the two documented in-progress codes become the
#                              typed AzureBackupThrottled; every other failure passes through unchanged.
#   Invoke-TwinResourceRest    the twin side. It reads anywhere in Compute, Network, Storage, Authorization and Resources and writes Compute, Network and
#                              Storage only inside the twin group of the context. It never sends a removal: a removal goes through the cleanup path of
#                              the stage-module framework, from a handler.
#   ConvertTo-RestoreRecoveryPoint, Get-AzureBackupJob, Wait-AzureBackupJob, Get-AzureBackupRestoredDisk, New-RestoreResourceName
#                              the normalizer of the four REST shapes, the job helpers, the finder of what a restore made, and the deterministic names.
#   Get-RestPagedItem          every item of a list through one of the two doors, in at most 20 pages, with the first page's query parameters and a lower page limit
#                              when the caller asks.
#   Get-BackupVaultNetworkReason  the two network checks of a Backup vault, read from the vault answer: one rule for the providers of Disk and Blob.
#   Get-BackupRoleDefinition   the one judge of the custom role of the vault identity (VM, Disk and Blob): the answer of the read of the role definitions of one name goes in, the id and the
#                              actions exactly as read come out, or one of four reasons.
#   Get-RestoreLease, Set-RestoreLease, Test-RestoreRequestRefused
#                              the lease of a restore request: one file of the artifacts folder for a run, a provider and a key, which the VM and the
#                              Blob provider read before they send the restore request and write around it, and the judge of a failure that proves the request was not taken.
#   Invoke-AcceptedRestoreRead, and the option -WaitOutThrottle of Wait-AzureBackupJob
#                              the reads that follow an accepted restore request wait a throttle of the Backup door out in place, so that the typed
#                              throttle never leaves a call after the request was sent and a retry of the item never sends it again.
#
# The only module that reaches az is ScanEngine.Common, through Invoke-ScanAzRest, and only from the two doors below. Nothing here logs a body, a url, a token
# or a name: the call log keeps the method, the family and the action. The file is ASCII.

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'DrPipeline.Common.psm1')

if (-not ('AzureBackupWriteRefused' -as [type])) {
    Add-Type -TypeDefinition @'
public class AzureBackupWriteRefused : System.Exception {
    public string Reason { get; private set; }
    public AzureBackupWriteRefused(string reason, string message) : base(message) { Reason = reason; }
}
public class TwinWriteRefused : System.Exception {
    public string Reason { get; private set; }
    public TwinWriteRefused(string reason, string message) : base(message) { Reason = reason; }
}
public class AzureBackupThrottled : System.Exception {
    public string Reason { get; private set; }
    public object StatusCode { get; private set; }
    public string ServiceErrorCode { get; private set; }
    public AzureBackupThrottled(string reason, object statusCode, string serviceErrorCode, string message) : base(message) {
        Reason = reason; StatusCode = statusCode; ServiceErrorCode = serviceErrorCode;
    }
}
'@
}

# One api-version per family. These nine lines are the only places where a date of an api-version is written.
$script:RecoveryServicesBackupApiVersion = '2026-10-01'
$script:RecoveryServicesVaultApiVersion = '2026-07-01'
$script:DataProtectionApiVersion = '2026-07-01'
$script:ComputeApiVersion = '2026-04-01'
$script:DiskApiVersion = '2026-03-02'
$script:NetworkApiVersion = '2025-09-01'
$script:StorageApiVersion = '2026-04-01'
$script:AuthorizationApiVersion = '2022-04-01'
$script:ResourcesApiVersion = '2021-04-01'

$script:ApiVersionByFamily = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:ApiVersionByFamily['RecoveryServicesBackup'] = $script:RecoveryServicesBackupApiVersion
$script:ApiVersionByFamily['RecoveryServicesVault'] = $script:RecoveryServicesVaultApiVersion
$script:ApiVersionByFamily['DataProtection'] = $script:DataProtectionApiVersion
$script:ApiVersionByFamily['Compute'] = $script:ComputeApiVersion
$script:ApiVersionByFamily['Disk'] = $script:DiskApiVersion
$script:ApiVersionByFamily['Network'] = $script:NetworkApiVersion
$script:ApiVersionByFamily['Storage'] = $script:StorageApiVersion
$script:ApiVersionByFamily['Authorization'] = $script:AuthorizationApiVersion
$script:ApiVersionByFamily['Resources'] = $script:ResourcesApiVersion

$script:Invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:InvariantIgnoreCase = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
$script:GuidPattern = '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
$script:NamePattern = '[A-Za-z0-9._;-]+'
# What Invoke-WithRestoreRole (RestoreRole.psm1) takes as the action of a role, written out a second time on purpose: a definition is judged before the helper is asked, so that a role that
# the helper refuses is unavailable(role) and is never trimmed to pass. The tests of the providers send the same lists to the helper itself and fail when the two disagree.
$script:RoleActionPattern = '\A[A-Za-z][A-Za-z0-9]*(\.[A-Za-z][A-Za-z0-9]*)+(/[A-Za-z0-9][A-Za-z0-9._-]*)+\z'
$script:AuthorizationNamespace = 'Microsoft.Authorization'
$script:CallLogLimit = 500
$script:MaxListPages = 20
$script:ThrottleWaitDefaultMinutes = 15
$script:CallLog = [System.Collections.Generic.List[object]]::new()
$script:CallLogDropped = 0

$script:InProgressCode = [System.Collections.Generic.HashSet[string]]::new([string[]]@('UserErrorBackupOperationInProgress', 'BMSUserErrorObjectLocked'), [System.StringComparer]::Ordinal)
$script:TerminalJobStatus = [System.Collections.Generic.HashSet[string]]::new([string[]]@('Completed', 'CompletedWithWarnings', 'Failed', 'Cancelled'), [System.StringComparer]::Ordinal)
$script:ConsistencyWord = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
$script:ConsistencyWord['AppConsistent'] = 'application'
$script:ConsistencyWord['FileSystemConsistent'] = 'file-system'
$script:ConsistencyWord['CrashConsistent'] = 'crash'
$script:RecoveryPointShape = [System.Collections.Generic.Dictionary[string, hashtable]]::new([System.StringComparer]::Ordinal)
$script:RecoveryPointShape['IaasVMRecoveryPoint'] = @{ Kind = 'vm'; Family = 'RecoveryServices' }
$script:RecoveryPointShape['AzureFileShareRecoveryPoint'] = @{ Kind = 'files'; Family = 'RecoveryServices' }
$script:RecoveryPointShape['AzureBackupDiscreteRecoveryPoint'] = @{ Kind = 'datasource'; Family = 'DataProtection' }

$script:TwinReadNamespace = @('Microsoft.Compute', 'Microsoft.Network', 'Microsoft.Storage', 'Microsoft.Authorization', 'Microsoft.Resources')
$script:TwinWriteNamespace = @('Microsoft.Compute', 'Microsoft.Network', 'Microsoft.Storage')
$script:DiskResourceType = @('disks', 'snapshots', 'diskAccesses', 'diskEncryptionSets')
$script:SecretPostAction = @('listKeys', 'listAccountSas', 'listServiceSas', 'regenerateKey', 'revokeUserDelegationKeys', 'grantAccess', 'runCommand', 'retrieveBootDiagnosticsData')
# The segments of a path that Azure answers with key material, a PIN or a secret: neither door sends a request whose path holds one, whatever the method.
$script:SecretPathSegment = @('extendedInformation', 'certs', 'backupSecurityPIN', 'securityPIN', 'registeredIdentities', 'listKeys', 'listCredentials', 'generateCredentials', 'listConnectionStrings')

$script:RefusalText = @{
    method         = 'the method is not allowed here'
    host           = 'the host is not Azure Resource Manager'
    path           = 'the path is not a well-formed Azure resource path, or it names a secret that no door reads'
    family         = 'the path is not in a namespace that this door reaches'
    'post-action'  = 'the POST action is not one that this door sends'
    'restore-type' = 'a restore asks for RestoreDisks or AlternateLocation and nothing else'
    body           = 'a read carries no body'
    parameter      = 'a query parameter is not allowed'
    namespace      = 'the namespace is not one that the twin door reads or writes'
    subscription   = 'a write is outside the subscription of the twin'
    group          = 'a write is outside the resource group of the twin'
    'source-group' = 'a write would reach the source CELL group'
    context        = 'the context holds no twin subscription and group, so no write can be judged'
}

# ---- small readers ----

function Get-RestMember {
    <#
    .SYNOPSIS
        One member of an object or a dictionary, or $null when it is not there; never an error, whatever the shape of the input.
    #>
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

function Test-RestChoice {
    <#
    .SYNOPSIS
        Whether a value is a string that equals one of the allowed words, ordinally.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string[]]$Allowed)

    if ($Value -isnot [string]) { return $false }
    foreach ($word in $Allowed) { if ([string]::Equals($word, $Value, [System.StringComparison]::Ordinal)) { return $true } }
    $false
}

function ConvertTo-RestUtcTime {
    <#
    .SYNOPSIS
        An instant as a UTC [datetime], or $null when the value names none. A date of the kind Utc is kept, a local one is converted, one of unspecified kind
        is refused (it could be read an hour off), and a text counts only when it carries Z or an offset and has at most seven fractional digits.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Utc) { return $Value }
        if ($Value.Kind -eq [System.DateTimeKind]::Local) { return $Value.ToUniversalTime() }
        return $null
    }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    if ($Value -isnot [string]) { return $null }
    if (-not [regex]::IsMatch($Value, '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,7})?(?:Z|[+-][0-9]{2}:[0-9]{2})\z', $script:Invariant)) { return $null }
    $parsed = [datetimeoffset]::MinValue
    $formats = [string[]]@('yyyy-MM-ddTHH:mm:ssK', 'yyyy-MM-ddTHH:mm:ss.FFFFFFFK')
    if (-not [datetimeoffset]::TryParseExact($Value, $formats, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $null }
    $parsed.UtcDateTime
}

function Get-RestPathInfo {
    <#
    .SYNOPSIS
        Reads a path of Azure Resource Manager: the host rule, the shape rule and the scope, or the reason for a refusal (host or path).

    .DESCRIPTION
        A path is a text that starts with a slash (or with https://management.azure.com, in any letter case, and then a slash), of ASCII letters, digits and
        . _ ; - and slashes only: no query, no fragment, no escape, no space or control character, no empty segment, no . or .. segment, no trailing slash.
        It is the root of a tenant (/providers/...) or of a subscription (/subscriptions/<guid>, then /resourceGroups/<name> and /providers/...). Every
        providers segment is a namespace marker (a resource that is named providers is refused, which fails closed). The text that is not a path is a
        host problem when it starts like a url and a path problem otherwise.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyString()][string]$Path)

    $refuse = { param($Reason) [pscustomobject]@{ Ok = $false; Reason = $Reason } }
    if ([string]::IsNullOrEmpty($Path)) { return (& $refuse 'path') }
    $hostMatch = [regex]::Match($Path, '\Ahttps://management\.azure\.com(?=/|\z)', $script:InvariantIgnoreCase)
    if ($hostMatch.Success) { $relative = $Path.Substring($hostMatch.Length) }
    elseif ([regex]::IsMatch($Path, '\A(?://|[A-Za-z][A-Za-z0-9+.-]*://)', $script:Invariant)) { return (& $refuse 'host') }
    elseif ($Path.StartsWith('/', [System.StringComparison]::Ordinal)) { $relative = $Path }
    else { return (& $refuse 'path') }
    if (-not [regex]::IsMatch($relative, '\A/[A-Za-z0-9/._;-]+\z', $script:Invariant)) { return (& $refuse 'path') }
    $segment = $relative.Substring(1).Split('/')
    foreach ($part in $segment) {
        if ($part.Length -eq 0 -or $part -ceq '.' -or $part -ceq '..') { return (& $refuse 'path') }
    }
    $index = 0
    $subscription = $null
    $group = $null
    if ([string]::Equals($segment[0], 'subscriptions', [System.StringComparison]::OrdinalIgnoreCase)) {
        if ($segment.Count -lt 2 -or -not [regex]::IsMatch($segment[1], "\A$script:GuidPattern\z", $script:Invariant)) { return (& $refuse 'path') }
        $subscription = $segment[1]
        $index = 2
        if ($index -lt $segment.Count -and [string]::Equals($segment[$index], 'resourceGroups', [System.StringComparison]::OrdinalIgnoreCase)) {
            if ($index + 1 -ge $segment.Count -or -not [regex]::IsMatch($segment[$index + 1], '\A[A-Za-z0-9._-]{1,90}\z', $script:Invariant) -or $segment[$index + 1].EndsWith('.', [System.StringComparison]::Ordinal)) {
                return (& $refuse 'path')
            }
            $group = $segment[$index + 1]
            $index += 2
        }
    }
    if ($index -lt $segment.Count -and -not [string]::Equals($segment[$index], 'providers', [System.StringComparison]::OrdinalIgnoreCase)) { return (& $refuse 'path') }
    $namespace = [System.Collections.Generic.List[string]]::new()
    $tailStart = $segment.Count
    for ($at = $index; $at -lt $segment.Count; $at++) {
        if (-not [string]::Equals($segment[$at], 'providers', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($at + 1 -ge $segment.Count -or -not [regex]::IsMatch($segment[$at + 1], '\A[A-Za-z][A-Za-z0-9]*(?:\.[A-Za-z][A-Za-z0-9]*)+\z', $script:Invariant)) { return (& $refuse 'path') }
        $namespace.Add($segment[$at + 1])
        $tailStart = $at + 2
        $at++
    }
    [pscustomobject]@{
        Ok           = $true
        Path         = $relative
        Segment      = [string[]]$segment
        Subscription = $subscription
        Group        = $group
        Namespace    = [string[]]$namespace.ToArray()
        Tail         = [string[]]@($segment | Select-Object -Skip $tailStart)
    }
}

function Test-RestNamespace {
    <#
    .SYNOPSIS
        Whether two namespaces are the same, ignoring letter case, as Azure reads them.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][string]$Left, [AllowNull()][string]$Right)

    [string]::Equals($Left, $Right, [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-RestSecretSegment {
    <#
    .SYNOPSIS
        Whether one segment of a path is a word that Azure answers with key material, a PIN or a secret (extendedInformation, certs, backupSecurityPIN,
        securityPIN, registeredIdentities, listKeys, listCredentials, generateCredentials or listConnectionStrings): a whole segment, compared ordinally and
        ignoring letter case, so that a name that merely holds the word is not it.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Segment)

    foreach ($part in $Segment) {
        foreach ($word in $script:SecretPathSegment) {
            if ([string]::Equals($part, $word, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
    }
    $false
}

function Test-RestUriParameter {
    <#
    .SYNOPSIS
        Whether the query parameters are allowed: names of 1 to 64 characters that start with a letter or a dollar sign, never api-version, and text values
        without a control character. The module appends the api-version of the family and nothing else.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][hashtable]$UriParameter)

    if ($null -eq $UriParameter) { return $true }
    foreach ($name in $UriParameter.Keys) {
        if ($name -isnot [string] -or -not [regex]::IsMatch($name, '\A[A-Za-z$][A-Za-z0-9_.$-]{0,63}\z', $script:Invariant)) { return $false }
        if ([string]::Equals($name, 'api-version', [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
        $value = $UriParameter[$name]
        if ($value -isnot [string] -or $value.Length -gt 4096 -or [regex]::IsMatch($value, '[\x00-\x1F\x7F]', $script:Invariant)) { return $false }
    }
    $true
}

function New-RestRefusal {
    <#
    .SYNOPSIS
        The typed refusal of a door: an error record whose id is the name of the exception class, holding its reason and a fixed message that never
        repeats a path, a name or a body.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an error record in memory.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][ValidateSet('Backup', 'Twin', IgnoreCase = $false)][string]$Door,
        [Parameter(Mandatory)][string]$Reason
    )

    $text = $script:RefusalText[$Reason]
    if ($Door -ceq 'Backup') {
        $exception = [AzureBackupWriteRefused]::new($Reason, "The Azure Backup door refused the request: $text.")
        $errorId = 'AzureBackupWriteRefused'
    }
    else {
        $exception = [TwinWriteRefused]::new($Reason, "The twin resource door refused the request: $text.")
        $errorId = 'TwinWriteRefused'
    }
    [System.Management.Automation.ErrorRecord]::new($exception, $errorId, [System.Management.Automation.ErrorCategory]::PermissionDenied, $null)
}

function Get-AzureBackupApiVersion {
    <#
    .SYNOPSIS
        The api-version of a family: RecoveryServicesBackup, RecoveryServicesVault, DataProtection, Compute, Disk, Network, Storage, Authorization or
        Resources. Any other family is an error.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Family)

    $version = $null
    if (-not $script:ApiVersionByFamily.TryGetValue($Family, [ref]$version)) { throw [System.ArgumentException]::new('That is not a family that has an api-version.', 'Family') }
    $version
}

# ---- the call log ----

function Add-AzureBackupCallLogEntry {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It appends to a list in memory.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Family, [Parameter(Mandatory)][string]$Action)

    $script:CallLog.Add([pscustomobject][ordered]@{ method = $Method; family = $Family; action = $Action })
    while ($script:CallLog.Count -gt $script:CallLogLimit) {
        $script:CallLog.RemoveAt(0)
        $script:CallLogDropped = $script:CallLogDropped + 1
    }
}

function Get-AzureBackupCallLog {
    <#
    .SYNOPSIS
        A copy of the call log: the entries (method, family and action of each call that was sent, the newest 500), the number of entries that were dropped
        and the limit. Never a body, a url, a name or a token.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $entries = @($script:CallLog | ForEach-Object { [pscustomobject][ordered]@{ method = $_.method; family = $_.family; action = $_.action } })
    [pscustomobject][ordered]@{ Entries = $entries; Dropped = $script:CallLogDropped; Limit = $script:CallLogLimit }
}

function Clear-AzureBackupCallLog {
    <#
    .SYNOPSIS
        Empties the call log and the count of dropped entries.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It empties a list in memory.')]
    [CmdletBinding()]
    param()

    $script:CallLog.Clear()
    $script:CallLogDropped = 0
}

# ---- the Backup door ----

function Test-AzureBackupRequest {
    <#
    .SYNOPSIS
        Judges a method and a path for the Backup door, and sends nothing.

    .DESCRIPTION
        Allowed: a GET toward Microsoft.RecoveryServices or Microsoft.DataProtection (and the permissions of the caller below them, which live in
        Microsoft.Authorization), and exactly three POST actions: the restore of a Recovery Services recovery point, and the restore, the validate-restore and
        the restorable time ranges of a Backup instance. The checks run in this order and the first one that fails names the reason: method (exactly GET or POST,
        compared ordinally), host, path, family (the first namespace is one of the two and a later one is Microsoft.Authorization), post-action (the path is not
        one of the three, anchored), and last the secret segments: a path that holds a whole segment equal, ignoring letter case, to extendedInformation, certs,
        backupSecurityPIN, securityPIN, registeredIdentities, listKeys, listCredentials, generateCredentials or listConnectionStrings is refused with the reason
        path whatever its method (a read of the key material or the PIN of a vault is never sent; a name that only holds one of the words is not it). The body
        and the query parameters are judged by Invoke-AzureBackupRest, which knows them.

    .PARAMETER Method
        The HTTP method.

    .PARAMETER Path
        A path of Azure Resource Manager, or the full url of Azure Resource Manager for one.

    .OUTPUTS
        Allowed, Reason (null when allowed), Family (RecoveryServices or DataProtection), Action (read, restore, validate-restore or restorable-time-ranges),
        ApiFamily (the key of the api-version) and Path (the path that is sent).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Method,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Path
    )

    $refuse = { param($Reason) [pscustomobject]@{ Allowed = $false; Reason = $Reason; Family = $null; Action = $null; ApiFamily = $null; Path = $null } }
    if (-not (Test-RestChoice -Value $Method -Allowed @('GET', 'POST'))) { return (& $refuse 'method') }
    $info = Get-RestPathInfo -Path $Path
    if (-not $info.Ok) { return (& $refuse $info.Reason) }
    $namespace = @($info.Namespace)
    $isRecoveryServices = $namespace.Count -gt 0 -and (Test-RestNamespace -Left $namespace[0] -Right 'Microsoft.RecoveryServices')
    $isDataProtection = $namespace.Count -gt 0 -and (Test-RestNamespace -Left $namespace[0] -Right 'Microsoft.DataProtection')
    if (-not $isRecoveryServices -and -not $isDataProtection) { return (& $refuse 'family') }
    foreach ($later in @($namespace | Select-Object -Skip 1)) {
        if (-not (Test-RestNamespace -Left $later -Right 'Microsoft.Authorization')) { return (& $refuse 'family') }
    }
    $family = $(if ($isRecoveryServices) { 'RecoveryServices' } else { 'DataProtection' })
    $tail = @($info.Tail)
    $apiFamily = 'DataProtection'
    if ($namespace.Count -gt 1) { $apiFamily = 'Authorization' }
    elseif ($isRecoveryServices) {
        $isVaultResource = $tail.Count -ge 1 -and $tail.Count -le 2 -and [string]::Equals($tail[0], 'vaults', [System.StringComparison]::OrdinalIgnoreCase)
        $apiFamily = $(if ($isVaultResource) { 'RecoveryServicesVault' } else { 'RecoveryServicesBackup' })
    }

    $action = 'read'
    if ($Method -ceq 'POST') {
        $action = Get-AzureBackupPostAction -Path $info.Path
        if ($null -eq $action) { return (& $refuse 'post-action') }
    }
    if (Test-RestSecretSegment -Segment $info.Segment) { return (& $refuse 'path') }
    [pscustomobject]@{ Allowed = $true; Reason = $null; Family = $family; Action = $action; ApiFamily = $apiFamily; Path = $info.Path }
}

function Get-AzureBackupPostAction {
    <#
    .SYNOPSIS
        The action name of a path that is one of the three POST actions, anchored at both ends, or $null.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    $head = "\A/subscriptions/$script:GuidPattern/resourceGroups/$script:NamePattern/providers"
    $restorePoint = "$head/Microsoft\.RecoveryServices/vaults/$script:NamePattern/backupFabrics/$script:NamePattern/protectionContainers/$script:NamePattern/protectedItems/$script:NamePattern/recoveryPoints/$script:NamePattern/restore\z"
    if ([regex]::IsMatch($Path, $restorePoint, $script:InvariantIgnoreCase)) { return 'restore' }
    $instance = [regex]::Match($Path, "$head/Microsoft\.DataProtection/backupVaults/$script:NamePattern/backupInstances/$script:NamePattern/(?<action>restore|validateRestore|findRestorableTimeRanges)\z", $script:InvariantIgnoreCase)
    if (-not $instance.Success) { return $null }
    $word = $instance.Groups['action'].Value
    if ([string]::Equals($word, 'restore', [System.StringComparison]::OrdinalIgnoreCase)) { return 'restore' }
    if ([string]::Equals($word, 'validateRestore', [System.StringComparison]::OrdinalIgnoreCase)) { return 'validate-restore' }
    'restorable-time-ranges'
}

function Test-RestoreRequestBody {
    <#
    .SYNOPSIS
        Whether the body of a Recovery Services restore asks for RestoreDisks or AlternateLocation: properties.recoveryType, a text, compared ordinally. A
        restore to the original location writes to the source and is never sent.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Body)

    $properties = Get-RestMember -InputObject $Body -Name 'properties'
    if ($properties -isnot [System.Collections.IDictionary] -and $properties -isnot [pscustomobject]) { return $false }
    Test-RestChoice -Value (Get-RestMember -InputObject $properties -Name 'recoveryType') -Allowed @('RestoreDisks', 'AlternateLocation')
}

function Get-AzureBackupThrottleReason {
    <#
    .SYNOPSIS
        The reason that a failure of the wrapper maps to, or $null: throttled for the status 429, operation-in-progress for the service code or an
        inner code UserErrorBackupOperationInProgress or BMSUserErrorObjectLocked (compared ordinally, so letter case and look-alike characters never match).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Failure)

    $status = $Failure.StatusCode
    if (($status -is [int] -or $status -is [long]) -and $status -eq 429) { return 'throttled' }
    $service = $Failure.ServiceErrorCode
    if ($service -is [string] -and $script:InProgressCode.Contains($service)) { return 'operation-in-progress' }
    foreach ($inner in @($Failure.InnerErrorCodes)) {
        if ($inner -is [string] -and $script:InProgressCode.Contains($inner)) { return 'operation-in-progress' }
    }
    $null
}

function Invoke-RestDoor {
    <#
    .SYNOPSIS
        The one place that calls Invoke-ScanAzRest for a door that has already judged the request; it appends the api-version of the family and logs the call
        when the service answered it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Context,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ApiFamily,
        [AllowNull()][object]$Body,
        [AllowNull()][hashtable]$UriParameter,
        [Parameter(Mandatory)][string]$LogFamily,
        [Parameter(Mandatory)][string]$LogAction,
        [switch]$MapThrottle
    )

    $argument = @{ Context = $Context; Uri = ($Path + '?api-version=' + (Get-AzureBackupApiVersion -Family $ApiFamily)); Method = $Method }
    if ($null -ne $Body) { $argument['Body'] = $Body }
    if ($null -ne $UriParameter -and $UriParameter.Count -gt 0) { $argument['UriParameter'] = $UriParameter }
    try {
        $answer = Invoke-ScanAzRest @argument
    }
    catch {
        $record = $_
        if ($record.Exception -is [ScanAzRestFailed]) {
            Add-AzureBackupCallLogEntry -Method $Method -Family $LogFamily -Action $LogAction
            $reason = $(if ($MapThrottle) { Get-AzureBackupThrottleReason -Failure $record.Exception } else { $null })
            if ($null -ne $reason) {
                $text = $(if ($reason -ceq 'throttled') { 'The service throttled the request; try again later.' } else { 'The vault has another operation in progress for this item; try again later.' })
                $typed = [AzureBackupThrottled]::new($reason, $record.Exception.StatusCode, $record.Exception.ServiceErrorCode, $text)
                throw [System.Management.Automation.ErrorRecord]::new($typed, 'AzureBackupThrottled', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null)
            }
        }
        throw
    }
    Add-AzureBackupCallLogEntry -Method $Method -Family $LogFamily -Action $LogAction
    $answer
}

function Invoke-AzureBackupRest {
    <#
    .SYNOPSIS
        The one door toward Microsoft.RecoveryServices and Microsoft.DataProtection: sends a read or one of the three POST actions, and refuses everything else.

    .DESCRIPTION
        Judged by Test-AzureBackupRequest first; a refusal is the typed AzureBackupWriteRefused (an ErrorRecord whose id is that name, with its Reason) and az is
        never started. Then, in this order: the body of a Recovery Services restore must ask for RestoreDisks or AlternateLocation (restore-type), a read carries
        no body (body) and the query parameters are allowed (parameter). The call goes through Invoke-ScanAzRest with ?api-version= and the constant of the
        family; the log keeps the method, the family and the action. A failure whose status is 429, or whose service code or an inner code is
        UserErrorBackupOperationInProgress or BMSUserErrorObjectLocked, becomes the typed AzureBackupThrottled; every other failure passes through.

    .PARAMETER Context
        A stage context.

    .PARAMETER Method
        GET or POST.

    .PARAMETER Path
        A path of Azure Resource Manager (or its full url).

    .PARAMETER Body
        The body of a POST, an object that is sent as JSON.

    .PARAMETER UriParameter
        Query parameters other than api-version, sent as a file and never in the url.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Method,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Path,
        [AllowNull()][object]$Body,
        [AllowNull()][hashtable]$UriParameter
    )

    $decision = Test-AzureBackupRequest -Method $Method -Path $Path
    if (-not $decision.Allowed) { throw (New-RestRefusal -Door 'Backup' -Reason $decision.Reason) }
    if ($decision.Action -ceq 'restore' -and $decision.Family -ceq 'RecoveryServices' -and -not (Test-RestoreRequestBody -Body $Body)) { throw (New-RestRefusal -Door 'Backup' -Reason 'restore-type') }
    if ($Method -ceq 'GET' -and $null -ne $Body) { throw (New-RestRefusal -Door 'Backup' -Reason 'body') }
    if (-not (Test-RestUriParameter -UriParameter $UriParameter)) { throw (New-RestRefusal -Door 'Backup' -Reason 'parameter') }
    Invoke-RestDoor -Context $Context -Method $Method -Path $decision.Path -ApiFamily $decision.ApiFamily -Body $Body -UriParameter $UriParameter -LogFamily $decision.Family -LogAction $decision.Action -MapThrottle
}

# ---- the twin door ----

function Test-TwinResourceRequest {
    <#
    .SYNOPSIS
        Judges a method and a path for the twin door, and sends nothing.

    .DESCRIPTION
        Methods: GET, PUT, PATCH and POST, compared ordinally; there is no removal. The checks run in this order and the first one that fails names the
        reason: method; host and path (the shape of the path); family (a Recovery Services or Data Protection namespace anywhere in the path belongs to the
        Backup door); namespace (a read stays in Compute, Network, Storage, Authorization and Resources, a path with no providers segment being Resources; a
        write stays in Compute, Network and Storage and needs a providers segment); then, for a write only: context (a twin subscription, a twin group and a
        source group must be there), source-group (the twin group is not the source group: the guard of the pipeline), group (the path names a group), subscription
        (the subscription of the path is the twin's, so a group of the same name in another subscription never passes), source-group again (the group of the path
        is the source group by name), group again (the group of the path is the twin group) and post-action (a POST whose last segment is an action that reveals a
        secret or runs code, or any list action); and last the secret segments, for every method: a path that holds a whole segment equal, ignoring letter case, to
        extendedInformation, certs, backupSecurityPIN, securityPIN, registeredIdentities, listKeys, listCredentials, generateCredentials or listConnectionStrings is
        refused with the reason path (so a GET of the keys of a storage account is refused too). Subscriptions and groups are compared ignoring letter case, as
        Azure does.

    .PARAMETER Context
        A stage context: Twin.SubscriptionId, Twin.ResourceGroup and SourceCellRg.

    .PARAMETER Method
        The HTTP method.

    .PARAMETER Path
        A path of Azure Resource Manager, or the full url of Azure Resource Manager for one.

    .OUTPUTS
        Allowed, Reason, Family (Compute, Network, Storage, Authorization or Resources), Action (read or write), ApiFamily (the key of the api-version) and Path.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Context,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Method,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Path
    )

    $refuse = { param($Reason) [pscustomobject]@{ Allowed = $false; Reason = $Reason; Family = $null; Action = $null; ApiFamily = $null; Path = $null } }
    if (-not (Test-RestChoice -Value $Method -Allowed @('GET', 'PUT', 'PATCH', 'POST'))) { return (& $refuse 'method') }
    $info = Get-RestPathInfo -Path $Path
    if (-not $info.Ok) { return (& $refuse $info.Reason) }
    $namespace = @($info.Namespace)
    foreach ($name in $namespace) {
        if ((Test-RestNamespace -Left $name -Right 'Microsoft.RecoveryServices') -or (Test-RestNamespace -Left $name -Right 'Microsoft.DataProtection')) { return (& $refuse 'family') }
    }
    $isWrite = $Method -cne 'GET'
    $allowedNamespace = $(if ($isWrite) { $script:TwinWriteNamespace } else { $script:TwinReadNamespace })
    if ($isWrite -and $namespace.Count -eq 0) { return (& $refuse 'namespace') }
    foreach ($name in $namespace) {
        $known = $false
        foreach ($candidate in $allowedNamespace) { if (Test-RestNamespace -Left $name -Right $candidate) { $known = $true } }
        if (-not $known) { return (& $refuse 'namespace') }
    }
    if ($isWrite) {
        $problem = Get-TwinWriteProblem -Context $Context -Info $info -Method $Method
        if ($null -ne $problem) { return (& $refuse $problem) }
    }
    if (Test-RestSecretSegment -Segment $info.Segment) { return (& $refuse 'path') }

    $family = 'Resources'
    $apiFamily = 'Resources'
    if ($namespace.Count -gt 0) {
        $last = $namespace[$namespace.Count - 1]
        $tail = @($info.Tail)
        foreach ($candidate in $script:TwinReadNamespace) {
            if (-not (Test-RestNamespace -Left $last -Right $candidate)) { continue }
            $family = $candidate.Substring('Microsoft.'.Length)
            $apiFamily = $family
        }
        if ($family -ceq 'Compute' -and $tail.Count -gt 0) {
            foreach ($type in $script:DiskResourceType) { if ([string]::Equals($tail[0], $type, [System.StringComparison]::OrdinalIgnoreCase)) { $apiFamily = 'Disk' } }
        }
    }
    [pscustomobject]@{ Allowed = $true; Reason = $null; Family = $family; Action = $(if ($isWrite) { 'write' } else { 'read' }); ApiFamily = $apiFamily; Path = $info.Path }
}

function Get-TwinWriteProblem {
    <#
    .SYNOPSIS
        The reason that a write is refused for the twin door (context, source-group, group, subscription or post-action), or $null when it may go; the
        namespace was judged before this function runs.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object]$Context,
        [Parameter(Mandatory)][pscustomobject]$Info,
        [Parameter(Mandatory)][string]$Method
    )

    $twin = Get-RestMember -InputObject $Context -Name 'Twin'
    $twinSubscription = [string](Get-RestMember -InputObject $twin -Name 'SubscriptionId')
    $twinGroup = [string](Get-RestMember -InputObject $twin -Name 'ResourceGroup')
    $sourceGroup = [string](Get-RestMember -InputObject $Context -Name 'SourceCellRg')
    if ([string]::IsNullOrWhiteSpace($twinSubscription) -or [string]::IsNullOrWhiteSpace($twinGroup) -or [string]::IsNullOrWhiteSpace($sourceGroup)) { return 'context' }
    try { Assert-NotSourceCellRg -TwinRg $twinGroup -SourceCellRg $sourceGroup }
    catch { return 'source-group' }
    if ($null -eq $Info.Group) { return 'group' }
    if (-not [string]::Equals($Info.Subscription, $twinSubscription, [System.StringComparison]::OrdinalIgnoreCase)) { return 'subscription' }
    if ([string]::Equals($Info.Group, $sourceGroup, [System.StringComparison]::OrdinalIgnoreCase)) { return 'source-group' }
    if (-not [string]::Equals($Info.Group, $twinGroup, [System.StringComparison]::OrdinalIgnoreCase)) { return 'group' }
    $last = $Info.Segment[$Info.Segment.Count - 1]
    if ($Method -ceq 'POST') {
        foreach ($action in $script:SecretPostAction) { if ([string]::Equals($last, $action, [System.StringComparison]::OrdinalIgnoreCase)) { return 'post-action' } }
        if ($last.StartsWith('list', [System.StringComparison]::OrdinalIgnoreCase)) { return 'post-action' }
    }
    $null
}

function Invoke-TwinResourceRest {
    <#
    .SYNOPSIS
        The twin-side door: reads anywhere in Compute, Network, Storage, Authorization and Resources, and writes Compute, Network and Storage only inside the
        twin group of the context. It never sends a removal.

    .DESCRIPTION
        Judged by Test-TwinResourceRequest first; a refusal is the typed TwinWriteRefused (an ErrorRecord whose id is that name, with its Reason) and az is
        never started. Then a read carries no body (body) and the query parameters are allowed (parameter). A failure of the call passes through unchanged:
        only the Backup door maps a throttle.

    .PARAMETER Context
        A stage context with Twin.SubscriptionId, Twin.ResourceGroup and SourceCellRg.

    .PARAMETER Method
        GET, PUT, PATCH or POST.

    .PARAMETER Path
        A path of Azure Resource Manager (or its full url).

    .PARAMETER Body
        The body of a write, an object that is sent as JSON.

    .PARAMETER UriParameter
        Query parameters other than api-version, sent as a file and never in the url.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Method,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Path,
        [AllowNull()][object]$Body,
        [AllowNull()][hashtable]$UriParameter
    )

    $decision = Test-TwinResourceRequest -Context $Context -Method $Method -Path $Path
    if (-not $decision.Allowed) { throw (New-RestRefusal -Door 'Twin' -Reason $decision.Reason) }
    if ($Method -ceq 'GET' -and $null -ne $Body) { throw (New-RestRefusal -Door 'Twin' -Reason 'body') }
    if (-not (Test-RestUriParameter -UriParameter $UriParameter)) { throw (New-RestRefusal -Door 'Twin' -Reason 'parameter') }
    Invoke-RestDoor -Context $Context -Method $Method -Path $decision.Path -ApiFamily $decision.ApiFamily -Body $Body -UriParameter $UriParameter -LogFamily $decision.Family -LogAction $decision.Action
}

# ---- lists ----

function New-AzureBackupListIncompleteError {
    <#
    .SYNOPSIS
        The error of a list that cannot be read to its end: a next link that leads elsewhere or holds no token, or more pages than the limit.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an error record in memory.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param()

    $exception = [System.InvalidOperationException]::new('A list could not be read to its end, so no part of it is an answer.')
    [System.Management.Automation.ErrorRecord]::new($exception, 'AzureBackupListIncomplete', [System.Management.Automation.ErrorCategory]::InvalidResult, $null)
}

function ConvertFrom-RestNextLink {
    <#
    .SYNOPSIS
        The query parameters of a next link, decoded, or AzureBackupListIncomplete. A link counts only when it is the Azure Resource Manager url of the same
        path, and it has at least one parameter besides api-version (the token).
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()][object]$Link, [Parameter(Mandatory)][string]$Path)

    $prefix = "https://management.azure.com${Path}?"
    if ($Link -isnot [string] -or -not $Link.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { throw (New-AzureBackupListIncompleteError) }
    $parameter = @{}
    foreach ($pair in $Link.Substring($prefix.Length).Split('&')) {
        $at = $pair.IndexOf('=', [System.StringComparison]::Ordinal)
        if ($at -lt 1) { throw (New-AzureBackupListIncompleteError) }
        $name = [System.Uri]::UnescapeDataString($pair.Substring(0, $at))
        if ([string]::Equals($name, 'api-version', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($parameter.ContainsKey($name)) { throw (New-AzureBackupListIncompleteError) }
        $parameter[$name] = [System.Uri]::UnescapeDataString($pair.Substring($at + 1))
    }
    if ($parameter.Count -eq 0) { throw (New-AzureBackupListIncompleteError) }
    $parameter
}

function Get-RestPagedItem {
    <#
    .SYNOPSIS
        Every item of a list, page after page through the door that was named: at most 20 pages (or fewer, with -MaxPage), and a next link that is not the same
        path with a token ends in AzureBackupListIncomplete. Returns an object whose Item member holds the items.

    .PARAMETER UriParameter
        The query parameters of the first page only (the SKU list of a region needs its $filter there); the next pages ask for what their links carry. None by default.

    .PARAMETER MaxPage
        The pages that are read before the list counts as incomplete, from 1 to 20; 20 by default, which is the limit of the module and is never raised.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Context,
        [Parameter(Mandatory)][ValidateSet('Backup', 'Twin', IgnoreCase = $false)][string]$Door,
        [Parameter(Mandatory)][string]$Path,
        [hashtable]$UriParameter = $null,
        [int]$MaxPage = $script:MaxListPages
    )

    if ($MaxPage -lt 1 -or $MaxPage -gt $script:MaxListPages) { throw [System.ArgumentOutOfRangeException]::new('MaxPage', "A list is read in 1 to $script:MaxListPages pages.") }
    $items = [System.Collections.Generic.List[object]]::new()
    $parameter = $UriParameter
    for ($page = 1; $page -le $MaxPage; $page++) {
        $argument = @{ Context = $Context; Method = 'GET'; Path = $Path }
        if ($null -ne $parameter) { $argument['UriParameter'] = $parameter }
        $answer = $(if ($Door -ceq 'Backup') { Invoke-AzureBackupRest @argument } else { Invoke-TwinResourceRest @argument })
        $value = Get-RestMember -InputObject $answer -Name 'value'
        if ($value -is [System.Collections.IList]) { foreach ($item in $value) { $items.Add($item) } }
        $link = Get-RestMember -InputObject $answer -Name 'nextLink'
        if ($null -eq $link -or ($link -is [string] -and $link.Length -eq 0)) { return [pscustomobject]@{ Item = $items.ToArray() } }
        $parameter = ConvertFrom-RestNextLink -Link $link -Path $Path
    }
    throw (New-AzureBackupListIncompleteError)
}

# ---- the network checks of a Backup vault ----

function Get-BackupVaultNetworkReason {
    <#
    .SYNOPSIS
        The reason that the check private-endpoint or private-dns gives for a Backup vault, read from the vault answer itself, or $null when the check passes.

    .DESCRIPTION
        The stage-module framework reads the network of a vault only from a Recovery Services vault id, so its two checks answer vault-id-invalid for the id of a Backup vault (the vault of
        Disk and Blob); this function stands in for them, one rule for both providers, until the shape that a live Backup vault answers is observed. unverified: a
        documented Backup vault has no network setting, so a vault that answers none cannot refuse a restore by its network and passes. publicNetworkAccess is read as
        the service spells it, ordinally and in that letter case: Enabled passes; Disabled needs an approved private endpoint (private-endpoint says
        no-private-endpoint or private-endpoint-not-approved; private-dns says private-dns-not-evaluated when an endpoint is approved, because the zone is not in the vault
        answer); a word that is not exactly Enabled or Disabled, and a value that is not text, are vault-network-unreadable: an unknown spelling is never healthy.
        A vault that is $null was not found: vault-not-found, so a caller that has no vault cannot pass it.

    .PARAMETER Vault
        The vault as the Backup door read it, or $null.

    .PARAMETER Id
        private-endpoint or private-dns, spelled as the stage-module framework spells the checks.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Vault,
        [Parameter(Mandatory)][ValidateSet('private-endpoint', 'private-dns', IgnoreCase = $false)][string]$Id
    )

    if ($null -eq $Vault) { return 'vault-not-found' }
    $properties = Get-RestMember -InputObject $Vault -Name 'properties'
    $public = Get-RestMember -InputObject $properties -Name 'publicNetworkAccess'
    if ($null -eq $public) { return $null }
    if ($public -isnot [string]) { return 'vault-network-unreadable' }
    if ([string]::Equals($public, 'Enabled', [System.StringComparison]::Ordinal)) { return $null }
    if (-not [string]::Equals($public, 'Disabled', [System.StringComparison]::Ordinal)) { return 'vault-network-unreadable' }
    $listed = Get-RestMember -InputObject $properties -Name 'privateEndpointConnections'
    $connection = $(if ($null -eq $listed) { @() } else { @($listed) })
    $approved = 0
    foreach ($entry in $connection) {
        $state = Get-RestMember -InputObject (Get-RestMember -InputObject $entry -Name 'properties') -Name 'privateLinkServiceConnectionState'
        $status = Get-RestMember -InputObject $state -Name 'status'
        if ($status -is [string] -and [string]::Equals($status, 'Approved', [System.StringComparison]::Ordinal)) { $approved++ }
    }
    if ([string]::Equals($Id, 'private-endpoint', [System.StringComparison]::Ordinal)) {
        if ($approved -gt 0) { return $null }
        if (@($connection | Where-Object { $null -ne $_ }).Count -gt 0) { return 'private-endpoint-not-approved' }
        return 'no-private-endpoint'
    }
    if ($approved -eq 0) { return $null }
    'private-dns-not-evaluated'
}

# ---- the custom role of a vault identity ----

function Get-RestRoleEntry {
    <#
    .SYNOPSIS
        The entries of a member of a block, one by one and none dropped: a null entry stays an entry (that is not text, which the judge refuses), a member that holds one value gives that
        value, and an absent member gives none.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    $value = Get-RestMember -InputObject $InputObject -Name $Name
    if ($null -ne $value) { $value }
}

function Test-RestAuthorizationWrite {
    <#
    .SYNOPSIS
        True for an action of Microsoft.Authorization that is not a read (a lock, a role assignment, a role definition, elevateAccess): a role that holds one does more than a restore needs, and
        the role helper refuses it. The namespace and the last segment are compared ordinally, ignoring letter case.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Action)

    $segment = $Action.Split('/')
    [string]::Equals($segment[0], $script:AuthorizationNamespace, [System.StringComparison]::OrdinalIgnoreCase) -and -not [string]::Equals($segment[$segment.Count - 1], 'read', [System.StringComparison]::OrdinalIgnoreCase)
}

function New-RestRoleVerdict {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Reason)

    [pscustomobject]@{ Id = $null; Actions = [string[]]@(); Reason = $Reason }
}

function Get-BackupRoleDefinition {
    <#
    .SYNOPSIS
        The judge of the custom role of a vault identity: {Id, Actions, Reason}. Reason is $null when the role may be granted, and then Id and Actions are what was read.

    .DESCRIPTION
        One rule for the providers of VM, Disk and Blob; each provider reads the role by its name through the twin door and hands the answer over. The four reasons, in
        this order of precedence: custom-role-missing (no definition of that name, or none that has an id; a definition of another name is not taken), custom-role-ambiguous (more than one),
        role-definition-privileged (a star in an action or in a data action, an entry of the data actions that is not text or is empty, or an action of Microsoft.Authorization that is not a read,
        which the helper refuses) and role-definition-invalid (an id that is not a role definition of the subscription of the twin, no action, an action that is not text or is not a provider
        operation, or a block of permissions that is not an object); privileged wins over invalid. The actions of every block are taken in order and nothing is filtered, trimmed, sorted
        or added: the helper judges the list that it is told while the assignment grants the definition that was read, so a list that left something out would hide it from the helper. The data actions are judged here because the helper cannot see them. The name is compared ordinally and the id ignoring letter case, as Azure has it.

    .PARAMETER Answer
        The body of the read of <group>/providers/Microsoft.Authorization/roleDefinitions with the filter roleName eq '<name>', or $null when the read answered that the group is not there
        (a role that cannot be read is a role that is not defined).

    .PARAMETER RoleName
        The name of the custom role.

    .PARAMETER SubscriptionId
        The subscription of the twin: the only one whose role definitions are taken.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Answer,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$RoleName,
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$SubscriptionId
    )

    $found = [System.Collections.Generic.List[object]]::new()
    foreach ($definition in @(Get-RestRoleEntry -InputObject $Answer -Name 'value')) {
        $named = Get-RestMember -InputObject (Get-RestMember -InputObject $definition -Name 'properties') -Name 'roleName'
        $given = Get-RestMember -InputObject $definition -Name 'id'
        if ($named -is [string] -and [string]::Equals($named, $RoleName, [System.StringComparison]::Ordinal) -and $given -is [string]) { $found.Add($definition) }
    }
    if ($found.Count -eq 0) { return (New-RestRoleVerdict -Reason 'custom-role-missing') }
    if ($found.Count -gt 1) { return (New-RestRoleVerdict -Reason 'custom-role-ambiguous') }
    $id = [string](Get-RestMember -InputObject $found[0] -Name 'id')
    $action = [System.Collections.Generic.List[object]]::new()
    $privileged = $false
    $invalid = $false
    foreach ($block in @(Get-RestRoleEntry -InputObject (Get-RestMember -InputObject $found[0] -Name 'properties') -Name 'permissions')) {
        if ($block -isnot [System.Collections.IDictionary] -and $block -isnot [System.Management.Automation.PSCustomObject]) { $invalid = $true; continue }
        foreach ($item in @(Get-RestRoleEntry -InputObject $block -Name 'actions')) { $action.Add($item) }
        foreach ($item in @(Get-RestRoleEntry -InputObject $block -Name 'dataActions')) {
            if ($item -isnot [string] -or $item.Trim().Length -eq 0 -or $item.Contains('*') -or (Test-RestAuthorizationWrite -Action $item)) { $privileged = $true }
        }
    }
    if ($action.Count -eq 0) { $invalid = $true }
    $idPattern = '\A/subscriptions/' + [regex]::Escape($SubscriptionId) + '/providers/' + [regex]::Escape($script:AuthorizationNamespace) + '/roleDefinitions/' + $script:GuidPattern + '\z'
    if (-not [regex]::IsMatch($id, $idPattern, $script:InvariantIgnoreCase)) { $invalid = $true }
    foreach ($item in $action) {
        if ($item -isnot [string]) { $invalid = $true; continue }
        if ($item.Contains('*')) { $privileged = $true; continue }
        if (-not [regex]::IsMatch($item, $script:RoleActionPattern, $script:Invariant)) { $invalid = $true; continue }
        if (Test-RestAuthorizationWrite -Action $item) { $privileged = $true }
    }
    if ($privileged) { return (New-RestRoleVerdict -Reason 'role-definition-privileged') }
    if ($invalid) { return (New-RestRoleVerdict -Reason 'role-definition-invalid') }
    [pscustomobject]@{ Id = $id; Actions = [string[]]$action.ToArray(); Reason = $null }
}

# ---- recovery points ----

function Get-RestTierWord {
    <#
    .SYNOPSIS
        The tier of a recovery point from its tier entries, as {Tier, Native, Keep}: the first Valid entry of InstantRP (snapshot) and HardenedRP (vault)
        decides, an entry of ArchivedRP only is not kept, and a Valid entry of another type gives unknown. Entries are objects with a text type and a text
        status; the order is never read, and a status is Valid only when it is the word Valid.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Entry, [Parameter(Mandatory)][string]$Valid, [Parameter(Mandatory)][hashtable]$Map, [string]$Ignored = '')

    $validType = [System.Collections.Generic.List[string]]::new()
    foreach ($candidate in $Entry) {
        if ([string]::Equals($candidate.status, $Valid, [System.StringComparison]::Ordinal)) { $validType.Add($candidate.type) }
    }
    foreach ($type in $Map.Keys | Sort-Object { $Map[$_].Order }) {
        if ($validType.Contains($type)) { return [pscustomobject]@{ Tier = $Map[$type].Tier; Native = $type; Keep = $true } }
    }
    $other = @($validType | Where-Object { -not [string]::Equals($_, $Ignored, [System.StringComparison]::Ordinal) })
    if ($other.Count -eq 0) { return [pscustomobject]@{ Tier = $null; Native = $null; Keep = $false } }
    $native = $null
    if ([regex]::IsMatch($other[0], '\A[A-Za-z][A-Za-z0-9_-]{0,63}\z', $script:Invariant)) { $native = $other[0] }
    [pscustomobject]@{ Tier = 'unknown'; Native = $native; Keep = $true }
}

function Get-RestTierEntry {
    <#
    .SYNOPSIS
        The tier entries of a point as {type, status} objects, from the list that the service gave (the type and the status members have the names that the
        shape uses). An entry that is not an object, or that lacks either text, is not read. $null when the list is not there, and a list that is not a list.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$List, [Parameter(Mandatory)][string]$TypeMember, [Parameter(Mandatory)][string]$StatusMember)

    if ($null -eq $List -or $List -isnot [System.Collections.IList] -or $List -is [string]) { return $null }
    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $List) {
        if ($item -isnot [pscustomobject] -and $item -isnot [System.Collections.IDictionary]) { continue }
        $type = Get-RestMember -InputObject $item -Name $TypeMember
        $status = Get-RestMember -InputObject $item -Name $StatusMember
        if ($type -is [string] -and $status -is [string]) { $entries.Add([pscustomobject][ordered]@{ type = $type; status = $status }) }
    }
    , $entries.ToArray()
}

function ConvertTo-RestoreRecoveryPoint {
    <#
    .SYNOPSIS
        Maps the REST shapes of a recovery point (a virtual machine and an Azure Files share of Recovery Services, and a managed disk or blob instance of a
        Backup vault) to the recoveryPoint of the contract the restore-provider-result contract, with the fields that the providers route by.

    .DESCRIPTION
        A point that cannot be restored is dropped: its shape is not known, its id names no vault, its time is not an instant, or its tier entries are all
        unusable (an archive copy only, or no entry that is Valid). The tier is the default: InstantRP gives snapshot, HardenedRP gives vault, a Valid
        entry of another type gives unknown with its own word in tierNative (when it is a token), and a Recovery Services point with no tier entries at all
        keeps the tier unknown; for a Backup vault point OperationalStore gives snapshot and VaultStore vault (documented, not yet observed). AppConsistent is
        application, FileSystemConsistent file-system, CrashConsistent crash and anything else unknown. The time is a UTC instant written with seven digits;
        a time that carries no zone is not read. The point is never changed and the url of a share snapshot is never copied.

    .PARAMETER Point
        One point or a list of them (as ConvertFrom-Json made them); also from the pipeline.

    .OUTPUTS
        For each point that is kept: recoveryPoint (id, createdAt, tier, tierNative when there is one, consistency, source), createdAtUtc, vaultId, itemId,
        family, kind (vm, files or datasource), tiers (each entry that was read), osType, vmSize, isEncrypted, diskKind, zones and sizeGb.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory, ValueFromPipeline)][AllowNull()][AllowEmptyCollection()][object[]]$Point)

    process {
        foreach ($item in @($Point)) {
            if ($null -eq $item) { continue }
            $converted = Convert-RestRecoveryPoint -Point $item
            if ($null -ne $converted) { $converted }
        }
    }
}

function Convert-RestRecoveryPoint {
    <#
    .SYNOPSIS
        One point of ConvertTo-RestoreRecoveryPoint: the object, or $null when the point is dropped.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Point)

    $id = Get-RestMember -InputObject $Point -Name 'id'
    $properties = Get-RestMember -InputObject $Point -Name 'properties'
    if ($id -isnot [string] -or ($properties -isnot [pscustomobject] -and $properties -isnot [System.Collections.IDictionary])) { return $null }
    $objectType = Get-RestMember -InputObject $properties -Name 'objectType'
    $shape = $null
    if ($objectType -isnot [string] -or -not $script:RecoveryPointShape.TryGetValue($objectType, [ref]$shape)) { return $null }
    $match = $(if ($shape.Family -ceq 'RecoveryServices') {
            [regex]::Match($id, '\A(?<item>(?<vault>/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.RecoveryServices/vaults/[^/]+)/backupFabrics/[^/]+/protectionContainers/[^/]+/protectedItems/[^/]+)/recoveryPoints/[^/]+\z', $script:InvariantIgnoreCase)
        }
        else {
            [regex]::Match($id, '\A(?<item>(?<vault>/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.DataProtection/backupVaults/[^/]+)/backupInstances/[^/]+)/recoveryPoints/[^/]+\z', $script:InvariantIgnoreCase)
        })
    if (-not $match.Success) { return $null }
    $time = ConvertTo-RestUtcTime -Value (Get-RestMember -InputObject $properties -Name 'recoveryPointTime')
    if ($null -eq $time) { return $null }

    $tierResult = Get-RestPointTier -Properties $properties -Family $shape.Family
    if ($null -eq $tierResult) { return $null }
    $consistency = 'unknown'
    $word = Get-RestMember -InputObject $properties -Name 'recoveryPointType'
    if ($word -is [string] -and $script:ConsistencyWord.ContainsKey($word)) { $consistency = $script:ConsistencyWord[$word] }

    $recoveryPoint = [ordered]@{ id = $id; createdAt = $time.ToString('o', [cultureinfo]::InvariantCulture); tier = $tierResult.Tier }
    if ($null -ne $tierResult.Native) { $recoveryPoint['tierNative'] = $tierResult.Native }
    $recoveryPoint['consistency'] = $consistency
    $recoveryPoint['source'] = 'azure-backup'

    $isVm = $shape.Kind -ceq 'vm'
    $encrypted = Get-RestMember -InputObject $properties -Name 'isSourceVMEncrypted'
    $zones = Get-RestMember -InputObject $properties -Name 'zones'
    $size = Get-RestMember -InputObject $properties -Name 'recoveryPointSizeInGB'
    $text = { param($Name) $value = Get-RestMember -InputObject $properties -Name $Name; if ($value -is [string]) { $value } else { $null } }
    [pscustomobject][ordered]@{
        recoveryPoint = [pscustomobject]$recoveryPoint
        createdAtUtc  = $time
        vaultId       = $match.Groups['vault'].Value
        itemId        = $match.Groups['item'].Value
        family        = $shape.Family
        kind          = $shape.Kind
        tiers         = @($tierResult.Entry)
        osType        = $(if ($isVm) { & $text 'osType' } else { $null })
        vmSize        = $(if ($isVm) { & $text 'virtualMachineSize' } else { $null })
        isEncrypted   = $(if ($isVm -and $encrypted -is [bool]) { $encrypted } else { $null })
        diskKind      = $(if ($isVm) { & $text 'sourceVMStorageType' } else { $null })
        zones         = $(if ($isVm -and $zones -is [System.Collections.IList] -and $zones -isnot [string]) { @($zones | Where-Object { $_ -is [string] }) } else { @() })
        sizeGb        = $(if ($shape.Kind -ceq 'files' -and ($size -is [int] -or $size -is [long] -or $size -is [double])) { $size } else { $null })
    }
}

function Get-RestPointTier {
    <#
    .SYNOPSIS
        The tier of a point and the entries that were read, {Tier, Native, Entry}, or $null when the point is dropped.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Properties, [Parameter(Mandatory)][string]$Family)

    $isRecoveryServices = $Family -ceq 'RecoveryServices'
    $listName = $(if ($isRecoveryServices) { 'recoveryPointTierDetails' } else { 'recoveryPointDataStoresDetails' })
    $entries = Get-RestTierEntry -List (Get-RestMember -InputObject $Properties -Name $listName) -TypeMember 'type' -StatusMember $(if ($isRecoveryServices) { 'status' } else { 'state' })
    $present = $null -ne (Get-RestMember -InputObject $Properties -Name $listName)
    if ($null -eq $entries) {
        if ($present) { return $null }
        return [pscustomobject]@{ Tier = 'unknown'; Native = $null; Entry = @() }
    }
    $map = $(if ($isRecoveryServices) { @{ InstantRP = @{ Tier = 'snapshot'; Order = 1 }; HardenedRP = @{ Tier = 'vault'; Order = 2 } } } else { @{ OperationalStore = @{ Tier = 'snapshot'; Order = 1 }; VaultStore = @{ Tier = 'vault'; Order = 2 } } })
    $valid = $(if ($isRecoveryServices) { 'Valid' } else { 'COMMITTED' })
    $archive = $(if ($isRecoveryServices) { 'ArchivedRP' } else { 'ArchiveStore' })
    $decided = Get-RestTierWord -Entry @($entries) -Valid $valid -Map $map -Ignored $archive
    if (-not $decided.Keep) { return $null }
    [pscustomobject]@{ Tier = $decided.Tier; Native = $decided.Native; Entry = @($entries) }
}

# ---- jobs ----

function Resolve-AzureBackupVault {
    <#
    .SYNOPSIS
        The kind of vault an id names, as {Family, JobsPath}, or an ArgumentException: only the id of a Recovery Services vault or of a Backup vault.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$VaultId)

    $head = "\A/subscriptions/$script:GuidPattern/resourceGroups/[A-Za-z0-9._-]+/providers"
    if ([regex]::IsMatch($VaultId, "$head/Microsoft\.RecoveryServices/vaults/[A-Za-z0-9._-]+\z", $script:InvariantIgnoreCase)) { return [pscustomobject]@{ Family = 'RecoveryServicesBackup'; JobsPath = "$VaultId/backupJobs" } }
    if ([regex]::IsMatch($VaultId, "$head/Microsoft\.DataProtection/backupVaults/[A-Za-z0-9._-]+\z", $script:InvariantIgnoreCase)) { return [pscustomobject]@{ Family = 'DataProtection'; JobsPath = "$VaultId/jobs" } }
    throw [System.ArgumentException]::new('The id is neither the id of a Recovery Services vault nor the id of a Backup vault.', 'VaultId')
}

function Resolve-AzureBackupJobName {
    <#
    .SYNOPSIS
        The name of a job from a name or from the full id of a job of this vault; anything else is an ArgumentException before any call.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$JobId, [Parameter(Mandatory)][string]$JobsPath)

    $name = $JobId
    if ($JobId.StartsWith('/', [System.StringComparison]::Ordinal)) {
        $prefix = "$JobsPath/"
        if (-not $JobId.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { throw [System.ArgumentException]::new('The id is not the id of a job of this vault.', 'JobId') }
        $name = $JobId.Substring($prefix.Length)
    }
    if (-not [regex]::IsMatch($name, '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z', $script:Invariant)) { throw [System.ArgumentException]::new('The job id is not a job name.', 'JobId') }
    $name
}

function ConvertTo-AzureBackupJob {
    <#
    .SYNOPSIS
        The job of the contract: id, name, operation, status, startTime and endTime (UTC dates, or $null when the service gave no instant) and errorCode, the
        first error code of a failed job when it is a token and never its message.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][object]$Job)

    $properties = Get-RestMember -InputObject $Job -Name 'properties'
    $text = { param($Source, $Name) $value = Get-RestMember -InputObject $Source -Name $Name; if ($value -is [string]) { $value } else { $null } }
    $operation = & $text $properties 'operation'
    if ($null -eq $operation) { $operation = & $text $properties 'operationCategory' }
    $errorCode = $null
    $details = Get-RestMember -InputObject $properties -Name 'errorDetails'
    if ($details -is [System.Collections.IList] -and $details -isnot [string] -and $details.Count -gt 0) {
        $code = Get-RestMember -InputObject $details[0] -Name 'errorCode'
        if ($null -eq $code) { $code = Get-RestMember -InputObject $details[0] -Name 'code' }
        if ($code -is [int] -or $code -is [long]) { $code = $code.ToString([cultureinfo]::InvariantCulture) }
        if ($code -is [string] -and [regex]::IsMatch($code, '\A[A-Za-z0-9_.-]{1,64}\z', $script:Invariant)) { $errorCode = $code }
    }
    [pscustomobject][ordered]@{
        id        = & $text $Job 'id'
        name      = & $text $Job 'name'
        operation = $operation
        status    = & $text $properties 'status'
        startTime = ConvertTo-RestUtcTime -Value (Get-RestMember -InputObject $properties -Name 'startTime')
        endTime   = ConvertTo-RestUtcTime -Value (Get-RestMember -InputObject $properties -Name 'endTime')
        errorCode = $errorCode
    }
}

function Get-AzureBackupJob {
    <#
    .SYNOPSIS
        Reads one job of a vault by its name or id, or lists the jobs that started at or after a time, newest first. Only GET is sent.

    .DESCRIPTION
        A job is read from <vault>/backupJobs of a Recovery Services vault and from <vault>/jobs of a Backup vault. The list is read page by page and filtered
        here (the answer is a body only: no header is read): by the instant it started (at or after -Since, to the tick) and by the operation (compared
        exactly, in its letter case). A time of unspecified kind is refused. A throttled read is the typed AzureBackupThrottled; a list that cannot be read to
        its end is AzureBackupListIncomplete.

    .PARAMETER Context
        A stage context.

    .PARAMETER VaultId
        The id of a Recovery Services vault or a Backup vault.

    .PARAMETER JobId
        The name of a job, or its full id; the job is read by it and returned alone.

    .PARAMETER Since
        Only the jobs that started at or after this instant.

    .PARAMETER Operation
        Only the jobs of this operation, such as Restore.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$VaultId,
        [string]$JobId,
        [datetime]$Since,
        [string]$Operation
    )

    $vault = Resolve-AzureBackupVault -VaultId $VaultId
    if ($PSBoundParameters.ContainsKey('Since') -and $Since.Kind -eq [System.DateTimeKind]::Unspecified) { throw [System.ArgumentException]::new('A time of unspecified kind could be read an hour off; give a UTC or a local time.', 'Since') }
    if ($PSBoundParameters.ContainsKey('JobId')) {
        $name = Resolve-AzureBackupJobName -JobId $JobId -JobsPath $vault.JobsPath
        return (ConvertTo-AzureBackupJob -Job (Invoke-AzureBackupRest -Context $Context -Method 'GET' -Path "$($vault.JobsPath)/$name"))
    }
    $page = Get-RestPagedItem -Context $Context -Door 'Backup' -Path $vault.JobsPath
    $jobs = [System.Collections.Generic.List[object]]::new()
    $from = $(if ($PSBoundParameters.ContainsKey('Since')) { $Since.ToUniversalTime() } else { $null })
    foreach ($raw in $page.Item) {
        $job = ConvertTo-AzureBackupJob -Job $raw
        if ($PSBoundParameters.ContainsKey('Operation') -and -not [string]::Equals($job.operation, $Operation, [System.StringComparison]::Ordinal)) { continue }
        if ($null -ne $from -and ($null -eq $job.startTime -or $job.startTime -lt $from)) { continue }
        $jobs.Add($job)
    }
    @($jobs | Sort-Object -Property @{ Expression = { if ($null -eq $_.startTime) { [datetime]::MinValue } else { $_.startTime } }; Descending = $true })
}

function Wait-AzureBackupJob {
    <#
    .SYNOPSIS
        Polls a job with back-off until it is Completed, CompletedWithWarnings, Failed or Cancelled, or the time allowed is over. It never cancels a job.

    .DESCRIPTION
        Each wait is the interval, which starts at -PollIntervalSeconds, doubles after every wait and stops at -MaxIntervalSeconds; the last wait is what is left
        of the time allowed, so the deadline is never passed, and one more read follows it. A status that is not one of the four is not final, whatever its
        letter case. Every number is a double (fractions of a second count), a deadline too far away to be a date is the largest date, and the sleep and the
        clock can be given for a test. Only GET is sent; a failed read, a throttled one included, ends the wait with its own error (unless -WaitOutThrottle is given: then only a
        throttled read is waited out).

    .PARAMETER TimeoutMinutes
        The time allowed, from 0 (one read) up.

    .PARAMETER PollIntervalSeconds
        The first interval, greater than 0.

    .PARAMETER MaxIntervalSeconds
        The largest interval, greater than 0.

    .PARAMETER SleepScript
        A script block that waits the number of seconds it is given; Start-Sleep by default.

    .PARAMETER NowScript
        A script block that returns the current UTC time; the clock by default.

    .PARAMETER WaitOutThrottle
        For a poll that follows an accepted restore request: a read that the service throttles says nothing about the job, so it is read
        again after the next wait, in the time that is left, instead of ending the wait with the typed throttle (which would make a retry of the item send the restore request
        again). A wait whose reads are throttled to its deadline ends as timed out, with the last job that was read, or with a job that has no status and no times when none
        was. Every other failure of a read still ends the wait.

    .OUTPUTS
        The job of Get-AzureBackupJob and timedOut.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$VaultId,
        [Parameter(Mandatory)][string]$JobId,
        [double]$TimeoutMinutes = 360,
        [double]$PollIntervalSeconds = 5,
        [double]$MaxIntervalSeconds = 60,
        [scriptblock]$SleepScript,
        [scriptblock]$NowScript,
        [switch]$WaitOutThrottle
    )

    foreach ($number in @($TimeoutMinutes, $PollIntervalSeconds, $MaxIntervalSeconds)) {
        if ([double]::IsNaN($number) -or [double]::IsInfinity($number)) { throw [System.ArgumentException]::new('A time is a finite number.') }
    }
    if ($TimeoutMinutes -lt 0) { throw [System.ArgumentOutOfRangeException]::new('TimeoutMinutes', 'The time allowed is not negative.') }
    if ($PollIntervalSeconds -le 0) { throw [System.ArgumentOutOfRangeException]::new('PollIntervalSeconds', 'The interval is greater than zero.') }
    if ($MaxIntervalSeconds -le 0) { throw [System.ArgumentOutOfRangeException]::new('MaxIntervalSeconds', 'The largest interval is greater than zero.') }
    $readClock = $NowScript
    if ($null -eq $readClock) { $readClock = { [datetime]::UtcNow } }
    $waitFor = $SleepScript
    if ($null -eq $waitFor) { $waitFor = { param([double]$Seconds) Start-Sleep -Milliseconds ([int][math]::Ceiling($Seconds * 1000.0)) } }
    $started = [datetime](& $readClock)
    $deadline = [datetime]::MaxValue
    try { $deadline = $started.AddMinutes($TimeoutMinutes) }
    catch [System.ArgumentOutOfRangeException] { $deadline = [datetime]::MaxValue }
    $interval = $PollIntervalSeconds
    $last = $null
    while ($true) {
        $job = $null
        try { $job = Get-AzureBackupJob -Context $Context -VaultId $VaultId -JobId $JobId }
        catch {
            if (-not $WaitOutThrottle -or $_.Exception -isnot [AzureBackupThrottled]) { throw }
        }
        if ($null -ne $job) {
            $last = $job
            if ($null -ne $job.status -and $script:TerminalJobStatus.Contains($job.status)) { return (Add-Member -InputObject $job -NotePropertyName 'timedOut' -NotePropertyValue $false -PassThru) }
        }
        $left = ($deadline - [datetime](& $readClock)).TotalSeconds
        if ($left -le 0) {
            $shown = $last
            if ($null -eq $shown) { $shown = [pscustomobject][ordered]@{ id = $null; name = $null; operation = $null; status = $null; startTime = $null; endTime = $null; errorCode = $null } }
            return (Add-Member -InputObject $shown -NotePropertyName 'timedOut' -NotePropertyValue $true -PassThru)
        }
        $step = [math]::Min([math]::Min([double]$interval, [double]$MaxIntervalSeconds), [double]$left)
        & $waitFor $step
        $interval = [math]::Min([double]($interval * 2.0), [double]$MaxIntervalSeconds)
    }
}

function New-RestoreDeadlineError {
    # The error that Invoke-ScanAzRest raises for a deadline that has passed, raised here for a deadline that passed while a throttle was waited out: every provider catches it at its top
    # level and turns it into the failure timeout.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param()

    [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('The deadline of the call passed while a read of the restore was throttled.'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function Invoke-AcceptedRestoreRead {
    <#
    .SYNOPSIS
        Runs a block of reads that follow an accepted restore request, and waits out a throttle of the Backup door in place instead of letting the typed throttle leave the call.

    .DESCRIPTION
        A restore request that the service accepted must not be sent again, and the executor of the waves retries an item whose error is the typed
        throttle from its start. So after the request is sent no read of the provider may end with that error: the block is run, and when the Backup door answers it with the typed
        throttle the call waits (5, 10, 20, 40 and then 60 seconds by default, never past what is left) and runs the block again. The block is a read and nothing more, as it is run
        again whole. What a throttled run emitted before it failed is dropped: only the run that succeeded answers. The wait is bounded by Context.DeadlineUtc, or by 15 minutes from the
        first throttle when the context has none; when the time is over the call ends with the typed ScanDeadlineExceeded, which every provider turns into the failure timeout.
        Every other error passes through at once. The restore request itself (and the validate probe) is not run through this function: a throttle there passes through, as before.

    .PARAMETER ScriptBlock
        The reads. A block that is made in a function sees the variables of that function when the function calls this one; a block made with GetNewClosure holds their values but
        sees only the commands of the global session, so a script that imports the modules it calls passes a block that is not a closure.

    .PARAMETER InitialWaitSeconds
        The first wait, greater than 0; it doubles after every wait.

    .PARAMETER MaxWaitSeconds
        The largest wait, greater than 0.

    .PARAMETER SleepScript
        A script block that waits the number of seconds it is given; Start-Sleep by default.

    .PARAMETER NowScript
        A script block that returns the current UTC time; the clock by default.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock,
        [double]$InitialWaitSeconds = 5,
        [double]$MaxWaitSeconds = 60,
        [scriptblock]$SleepScript,
        [scriptblock]$NowScript
    )

    foreach ($number in @($InitialWaitSeconds, $MaxWaitSeconds)) {
        if ([double]::IsNaN($number) -or [double]::IsInfinity($number)) { throw [System.ArgumentException]::new('A time is a finite number.') }
    }
    if ($InitialWaitSeconds -le 0) { throw [System.ArgumentOutOfRangeException]::new('InitialWaitSeconds', 'The first wait is greater than zero.') }
    if ($MaxWaitSeconds -le 0) { throw [System.ArgumentOutOfRangeException]::new('MaxWaitSeconds', 'The largest wait is greater than zero.') }
    $readClock = $NowScript
    if ($null -eq $readClock) { $readClock = { [datetime]::UtcNow } }
    $waitFor = $SleepScript
    if ($null -eq $waitFor) { $waitFor = { param([double]$Seconds) Start-Sleep -Milliseconds ([int][math]::Ceiling($Seconds * 1000.0)) } }
    $limit = $null
    $interval = $InitialWaitSeconds
    while ($true) {
        try { $answer = @(& $ScriptBlock) }
        catch {
            if ($_.Exception -isnot [AzureBackupThrottled]) { throw }
            if ($null -eq $limit) {
                $contextDeadline = Get-RestMember -InputObject $Context -Name 'DeadlineUtc'
                $limit = $(if ($contextDeadline -is [datetime]) { $contextDeadline.ToUniversalTime() } else { ([datetime](& $readClock)).AddMinutes($script:ThrottleWaitDefaultMinutes) })
            }
            $left = ($limit - [datetime](& $readClock)).TotalSeconds
            if ($left -le 0) { throw (New-RestoreDeadlineError) }
            & $waitFor ([math]::Min([double]$interval, [double]$left))
            $interval = [math]::Min([double]($interval * 2.0), [double]$MaxWaitSeconds)
            continue
        }
        return $answer
    }
}

# ---- what a restore made ----

function Get-RestListedDiskId {
    <#
    .SYNOPSIS
        The ids of the managed disks that the output of a restore job lists: every text in properties.extendedInfo that is the id of a disk, whatever the shape
        that lists it.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.HashSet[string]])]
    param([AllowNull()][object]$Job)

    $found = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $pending = [System.Collections.Generic.Stack[object]]::new()
    $pending.Push((Get-RestMember -InputObject (Get-RestMember -InputObject $Job -Name 'properties') -Name 'extendedInfo'))
    $guard = 0
    while ($pending.Count -gt 0 -and $guard -lt 5000) {
        $guard++
        $node = $pending.Pop()
        if ($null -eq $node) { continue }
        if ($node -is [string]) {
            if ([regex]::IsMatch($node, "\A/subscriptions/$script:GuidPattern/resourceGroups/[A-Za-z0-9._-]+/providers/Microsoft\.Compute/disks/[A-Za-z0-9._-]+\z", $script:InvariantIgnoreCase)) { [void]$found.Add($node) }
        }
        elseif ($node -is [System.Collections.IDictionary]) { foreach ($value in $node.Values) { $pending.Push($value) } }
        elseif ($node -is [pscustomobject]) { foreach ($property in $node.PSObject.Properties) { $pending.Push($property.Value) } }
        elseif ($node -is [System.Collections.IEnumerable]) { foreach ($value in $node) { $pending.Push($value) } }
    }
    , $found
}

function Get-AzureBackupRestoredDisk {
    <#
    .SYNOPSIS
        The managed disks of the twin group that a restore made: a disk that the restore job lists, or that carries the tag drillId with the run id of the
        context, and that was created at or after the instant the restore was requested.

    .DESCRIPTION
        The twin group is read (every page) through the twin door and nothing is written. A disk is returned only when it was created at or after
        -RequestedAt, to the tick, and a disk with no creation time, or one that is not an instant, is left out (it fails closed); so an older disk, a disk of
        another run (the tag name is compared exactly, in its letter case, and so is its value) and an untagged disk that the job does not list are never
        returned. A job with no listing and no tagged disk gives nothing. Without -VaultId and -JobId only the tag counts. A time of unspecified kind is
        refused.

    .PARAMETER Context
        A stage context: RunId and Twin.

    .PARAMETER VaultId
        The vault of the restore job; with -JobId.

    .PARAMETER JobId
        The restore job, by name or full id; with -VaultId.

    .PARAMETER RequestedAt
        The instant the restore was requested.

    .OUTPUTS
        For each disk: id, name, createdAt (UTC), managedBy ($null when no machine holds it), listedByJob and taggedWithRun.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [string]$VaultId,
        [string]$JobId,
        [Parameter(Mandatory)][datetime]$RequestedAt
    )

    if ($RequestedAt.Kind -eq [System.DateTimeKind]::Unspecified) { throw [System.ArgumentException]::new('A time of unspecified kind could be read an hour off; give a UTC or a local time.', 'RequestedAt') }
    if ($PSBoundParameters.ContainsKey('VaultId') -ne $PSBoundParameters.ContainsKey('JobId')) { throw [System.ArgumentException]::new('Give the vault and the job together, or neither.', 'JobId') }
    $runId = [string](Get-RestMember -InputObject $Context -Name 'RunId')
    $twin = Get-RestMember -InputObject $Context -Name 'Twin'
    $subscription = [string](Get-RestMember -InputObject $twin -Name 'SubscriptionId')
    $group = [string](Get-RestMember -InputObject $twin -Name 'ResourceGroup')
    if ([string]::IsNullOrWhiteSpace($runId) -or [string]::IsNullOrWhiteSpace($subscription) -or [string]::IsNullOrWhiteSpace($group)) { throw [System.ArgumentException]::new('The context holds no run id or no twin.', 'Context') }
    $requested = $RequestedAt.ToUniversalTime()

    $listed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if ($PSBoundParameters.ContainsKey('JobId')) {
        $vault = Resolve-AzureBackupVault -VaultId $VaultId
        $name = Resolve-AzureBackupJobName -JobId $JobId -JobsPath $vault.JobsPath
        $listed = Get-RestListedDiskId -Job (Invoke-AzureBackupRest -Context $Context -Method 'GET' -Path "$($vault.JobsPath)/$name")
    }
    $page = Get-RestPagedItem -Context $Context -Door 'Twin' -Path "/subscriptions/$subscription/resourceGroups/$group/providers/Microsoft.Compute/disks"
    foreach ($disk in $page.Item) {
        $id = Get-RestMember -InputObject $disk -Name 'id'
        if ($id -isnot [string]) { continue }
        $created = ConvertTo-RestUtcTime -Value (Get-RestMember -InputObject (Get-RestMember -InputObject $disk -Name 'properties') -Name 'timeCreated')
        if ($null -eq $created -or $created -lt $requested) { continue }
        $isListed = $listed.Contains($id)
        $isTagged = $false
        $tags = Get-RestMember -InputObject $disk -Name 'tags'
        if ($tags -is [pscustomobject]) {
            foreach ($tag in $tags.PSObject.Properties) { if ([string]::Equals($tag.Name, 'drillId', [System.StringComparison]::Ordinal) -and $tag.Value -is [string] -and [string]::Equals($tag.Value, $runId, [System.StringComparison]::Ordinal)) { $isTagged = $true } }
        }
        elseif ($tags -is [System.Collections.IDictionary]) {
            foreach ($key in $tags.Keys) { if ($key -is [string] -and [string]::Equals($key, 'drillId', [System.StringComparison]::Ordinal) -and $tags[$key] -is [string] -and [string]::Equals($tags[$key], $runId, [System.StringComparison]::Ordinal)) { $isTagged = $true } }
        }
        if (-not $isListed -and -not $isTagged) { continue }
        $managedBy = Get-RestMember -InputObject $disk -Name 'managedBy'
        $diskName = Get-RestMember -InputObject $disk -Name 'name'
        [pscustomobject][ordered]@{
            id            = $id
            name          = $(if ($diskName -is [string]) { $diskName } else { $null })
            createdAt     = $created
            managedBy     = $(if ($managedBy -is [string] -and $managedBy.Length -gt 0) { $managedBy } else { $null })
            listedByJob   = $isListed
            taggedWithRun = $isTagged
        }
    }
}

# ---- the restore lease: one record of a restore request, so that a second call of one run does not send it again ----
# A restore request is not idempotent: sent twice it starts two restores. The lease is a file of the artifacts folder of the run, written just before the request (requested), when
# the job is known (accepted) and when the restore is complete (completed); it is abandoned when the service did not take the request or when nothing of it is left. The conventions
# are those of the lease of the replication-restore group, copied and not imported: one file for a run, a provider and a key, written whole to a temporary file next to it and
# moved into place, tried again on an IOException or an UnauthorizedAccessException, nothing written under -WhatIf, a malformed file skipped and never an error. A context with no
# artifacts folder, or one that is not a full path, has no lease: the calls answer nothing and write nothing, and the provider runs as it did before the lease.

$script:LeaseState = [System.Collections.Generic.HashSet[string]]::new([string[]]@('requested', 'accepted', 'completed', 'abandoned'), [System.StringComparer]::Ordinal)
$script:LeaseWriteAttempts = 3
$script:LeaseWriteDelaySeconds = 0.2
$script:LeaseRunIdPattern = '\A[a-z0-9][a-z0-9-]{0,39}\z'
$script:LeaseProviderPattern = '\A[a-z][a-z0-9-]{0,39}\z'
$script:LeaseKeyPattern = '\A[\x20-\x7E]{1,1024}\z'
$script:LeaseJobNamePattern = '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z'
$script:LeaseInstantPattern = '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{7}Z\z'
$script:LeaseInstantFormat = 'yyyy-MM-dd\THH:mm:ss.fffffff\Z'

function Get-RestoreLeaseFolder {
    # The artifacts folder of a context when it is a full path, else $null: a relative folder would be written under the current directory of whatever process runs.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $folder = Get-RestMember -InputObject $Context -Name 'ArtifactsDir'
    if ($folder -isnot [string] -or [string]::IsNullOrWhiteSpace($folder)) { return $null }
    if (-not [System.IO.Path]::IsPathFullyQualified($folder)) { return $null }
    $folder
}

function Resolve-RestoreLeaseRunId {
    # The run id of the context, after the provider and the key are judged: an ArgumentException when one of the three is not usable.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Provider,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Key
    )

    $runId = Get-RestMember -InputObject $Context -Name 'RunId'
    if ($runId -isnot [string] -or -not [regex]::IsMatch($runId, $script:LeaseRunIdPattern, $script:Invariant)) { throw [System.ArgumentException]::new('The context has no usable RunId.', 'Context') }
    if (-not [regex]::IsMatch($Provider, $script:LeaseProviderPattern, $script:Invariant)) { throw [System.ArgumentException]::new('The provider is not a provider id.', 'Provider') }
    if (-not [regex]::IsMatch($Key, $script:LeaseKeyPattern, $script:Invariant)) { throw [System.ArgumentException]::new('The key is 1 to 1024 printable ASCII characters.', 'Key') }
    $runId
}

function Get-RestoreLeaseFileName {
    # restore-lease-<provider>-<run id>-<12 lower-case hex characters of the SHA-256 of the lower-cased key>.json
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$RunId, [Parameter(Mandatory)][string]$Provider, [Parameter(Mandatory)][string]$Key)

    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Key.ToLowerInvariant()))
    'restore-lease-{0}-{1}-{2}.json' -f $Provider, $RunId, ([System.Convert]::ToHexString($hash).Substring(0, 12).ToLowerInvariant())
}

function Read-RestoreLeaseFile {
    # One lease file as an object, or $null when it is not a sound lease of the name it carries (a malformed file is skipped, never an error).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Path)

    $document = $null
    try { $document = [System.Text.Json.JsonDocument]::Parse([System.IO.File]::ReadAllText($Path)) }
    catch { return $null }
    try {
        $root = $document.RootElement
        if ($root.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $null }
        $member = @{}
        foreach ($property in $root.EnumerateObject()) {
            if ($member.ContainsKey($property.Name)) { return $null }
            $member[$property.Name] = $property.Value
        }
        if ($member.Count -ne 8) { return $null }
        foreach ($required in @('schemaVersion', 'runId', 'provider', 'key', 'state', 'requestedAt', 'jobId', 'vaultId')) { if (-not $member.ContainsKey($required)) { return $null } }
        $version = [long]0
        if ($member['schemaVersion'].ValueKind -ne [System.Text.Json.JsonValueKind]::Number -or -not $member['schemaVersion'].TryGetInt64([ref]$version) -or $version -ne 1) { return $null }
        foreach ($text in @('runId', 'provider', 'key', 'state', 'requestedAt')) { if ($member[$text].ValueKind -ne [System.Text.Json.JsonValueKind]::String) { return $null } }
        $runId = $member['runId'].GetString()
        $provider = $member['provider'].GetString()
        $key = $member['key'].GetString()
        $state = $member['state'].GetString()
        if (-not [regex]::IsMatch($runId, $script:LeaseRunIdPattern, $script:Invariant) -or -not [regex]::IsMatch($provider, $script:LeaseProviderPattern, $script:Invariant) -or -not [regex]::IsMatch($key, $script:LeaseKeyPattern, $script:Invariant)) { return $null }
        if (-not $script:LeaseState.Contains($state)) { return $null }
        $requestedText = $member['requestedAt'].GetString()
        $requested = [datetime]::MinValue
        if (-not [regex]::IsMatch($requestedText, $script:LeaseInstantPattern, $script:Invariant)) { return $null }
        if (-not [datetime]::TryParseExact($requestedText, $script:LeaseInstantFormat, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal, [ref]$requested)) { return $null }
        $jobId = $null
        if ($member['jobId'].ValueKind -eq [System.Text.Json.JsonValueKind]::String) {
            $jobId = $member['jobId'].GetString()
            if (-not [regex]::IsMatch($jobId, $script:LeaseJobNamePattern, $script:Invariant)) { return $null }
        }
        elseif ($member['jobId'].ValueKind -ne [System.Text.Json.JsonValueKind]::Null) { return $null }
        $vaultId = $null
        if ($member['vaultId'].ValueKind -eq [System.Text.Json.JsonValueKind]::String) {
            $vaultId = $member['vaultId'].GetString()
            try { [void](Resolve-AzureBackupVault -VaultId $vaultId) }
            catch { return $null }
        }
        elseif ($member['vaultId'].ValueKind -ne [System.Text.Json.JsonValueKind]::Null) { return $null }
        if (-not [string]::Equals([System.IO.Path]::GetFileName($Path), (Get-RestoreLeaseFileName -RunId $runId -Provider $provider -Key $key), [System.StringComparison]::Ordinal)) { return $null }
        [pscustomobject][ordered]@{ SchemaVersion = 1; RunId = $runId; Provider = $provider; Key = $key; State = $state; RequestedAt = $requested; JobId = $jobId; VaultId = $vaultId }
    }
    finally { $document.Dispose() }
}

function Get-RestoreLease {
    <#
    .SYNOPSIS
        The lease of one restore request, as {SchemaVersion, RunId, Provider, Key, State, RequestedAt, JobId, VaultId}, or $null when there is none.

    .DESCRIPTION
        The file is Context.ArtifactsDir/restore-lease-<provider>-<run id>-<12 hex characters of the SHA-256 of the lower-cased key>.json. There is no lease when the
        context has no artifacts folder or one that is not a full path, when the file is not there and when it is not a sound lease of the name it carries (not JSON,
        not exactly the eight members, a value of the wrong shape, or a run id, provider and key that do not give its file name): such a file is skipped and never an
        error. The provider and the key are judged first, and an ArgumentException answers a context with no usable run id, a provider that is not a provider id and a key
        that is not 1 to 1024 printable ASCII characters. Nothing is written and the folder is not created.

    .PARAMETER Provider
        The id of the provider, such as azure-backup-vm.

    .PARAMETER Key
        What the restore is for: the id of the machine that the VM provider plans, the id of the account that the Blob provider makes.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Provider,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Key
    )

    $runId = Resolve-RestoreLeaseRunId -Context $Context -Provider $Provider -Key $Key
    $folder = Get-RestoreLeaseFolder -Context $Context
    if ($null -eq $folder) { return $null }
    $path = Join-Path $folder (Get-RestoreLeaseFileName -RunId $runId -Provider $Provider -Key $Key)
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    Read-RestoreLeaseFile -Path $path
}

function Move-RestoreLeaseFile {
    # The one move of a lease file into place, replacing the lease that is there: a seam, so that a test can refuse it as a scanner of the machine does for a moment.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$Destination)

    [System.IO.File]::Move($Source, $Destination, $true)
}

function Write-RestoreLeaseFile {
    # The one write of the temporary lease file: a seam of the same kind. The text is ASCII, as every member is judged before it is written.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Text)

    [System.IO.File]::WriteAllText($Path, $Text, [System.Text.Encoding]::ASCII)
}

function Set-RestoreLease {
    <#
    .SYNOPSIS
        Writes the lease of one restore request: its state, when the request was made, the job once it is known and the vault.

    .DESCRIPTION
        The record is {schemaVersion: 1, runId, provider, key, state, requestedAt, jobId, vaultId} in the file that Get-RestoreLease reads. State is requested (just
        before the request), accepted (the job is known), completed (the restore is complete) or abandoned (the service did not take the request, or nothing of it is
        left). requestedAt is UTC to the tick. A write never replaces the job id or the vault id that the record holds by nothing: a later write that names neither keeps them.
        The file is written whole to a temporary file next to it and moved into place; a write or a move that is refused with an IOException or an UnauthorizedAccessException
        (a scanner of the machine holds the file for a moment) is tried again, 3 tries in all around both, after 0.2 and then 0.4 seconds, and any other error and the third
        refusal go up as they are. Under -WhatIf nothing is written. A context with no artifacts folder, or one that is not a full path, writes nothing and answers $null. Every
        argument is judged first (an ArgumentException), the folder or not. Answers the lease as Get-RestoreLease reads it.

    .PARAMETER State
        requested, accepted, completed or abandoned.

    .PARAMETER RequestedAt
        When the request was made; a UTC or a local time, never one of unspecified kind.

    .PARAMETER JobId
        The name of the restore job.

    .PARAMETER VaultId
        The id of the vault that the request was sent to.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Provider,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Key,
        [Parameter(Mandatory)][AllowEmptyString()][string]$State,
        [Parameter(Mandatory)][datetime]$RequestedAt,
        [string]$JobId,
        [string]$VaultId
    )

    $runId = Resolve-RestoreLeaseRunId -Context $Context -Provider $Provider -Key $Key
    if (-not $script:LeaseState.Contains($State)) { throw [System.ArgumentException]::new('The state is requested, accepted, completed or abandoned.', 'State') }
    if ($RequestedAt.Kind -eq [System.DateTimeKind]::Unspecified) { throw [System.ArgumentException]::new('A time of unspecified kind could be read an hour off; give a UTC or a local time.', 'RequestedAt') }
    if ($PSBoundParameters.ContainsKey('JobId') -and -not [regex]::IsMatch($JobId, $script:LeaseJobNamePattern, $script:Invariant)) { throw [System.ArgumentException]::new('The job id is not a job name.', 'JobId') }
    if ($PSBoundParameters.ContainsKey('VaultId')) { [void](Resolve-AzureBackupVault -VaultId $VaultId) }
    $folder = Get-RestoreLeaseFolder -Context $Context
    if ($null -eq $folder) { return $null }
    $path = Join-Path $folder (Get-RestoreLeaseFileName -RunId $runId -Provider $Provider -Key $Key)
    $job = $(if ($PSBoundParameters.ContainsKey('JobId')) { $JobId } else { $null })
    $vault = $(if ($PSBoundParameters.ContainsKey('VaultId')) { $VaultId } else { $null })
    if (($null -eq $job -or $null -eq $vault) -and (Test-Path -LiteralPath $path -PathType Leaf)) {
        $existing = Read-RestoreLeaseFile -Path $path
        if ($null -ne $existing) {
            if ($null -eq $job) { $job = $existing.JobId }
            if ($null -eq $vault) { $vault = $existing.VaultId }
        }
    }
    $instant = $RequestedAt.ToUniversalTime()
    $document = [ordered]@{
        schemaVersion = 1; runId = $runId; provider = $Provider; key = $Key; state = $State
        requestedAt   = $instant.ToString($script:LeaseInstantFormat, [cultureinfo]::InvariantCulture); jobId = $job; vaultId = $vault
    }
    if ($PSCmdlet.ShouldProcess('the lease of one restore request', 'Write')) {
        $null = New-Item -ItemType Directory -Path $folder -Force
        $temporary = $path + '.tmp'
        $text = (ConvertTo-Json -InputObject $document -Depth 3).Replace("`r`n", "`n") + "`n"
        for ($attempt = 1; $true; $attempt++) {
            try {
                Write-RestoreLeaseFile -Path $temporary -Text $text
                Move-RestoreLeaseFile -Source $temporary -Destination $path
                break
            }
            catch [System.IO.IOException], [System.UnauthorizedAccessException] {
                if ($attempt -ge $script:LeaseWriteAttempts) { throw }
                Start-Sleep -Seconds ($script:LeaseWriteDelaySeconds * $attempt)
            }
        }
    }
    [pscustomobject][ordered]@{ SchemaVersion = 1; RunId = $runId; Provider = $Provider; Key = $Key; State = $State; RequestedAt = $instant; JobId = $job; VaultId = $vault }
}

function Test-RestoreRequestRefused {
    <#
    .SYNOPSIS
        Whether a failure of the restore request proves that the service did not take it, so that a later call may send it again.

    .DESCRIPTION
        True for a refusal before anything was sent (the refusal of the door, the refusal of the wrapper, the deadline that passed before the request) and for a failure of
        the service whose status is 400 to 499 other than 408; the typed throttle carries its status too, so a 429 and an operation in progress (a 409) count. False for
        everything else: no status, the status 0 or a status that is text, a 5xx, a 408 and any other error prove nothing, because the service may have taken the request
        before the answer was lost.

    .PARAMETER ErrorRecord
        The error of the call that sent the request.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $failure = $ErrorRecord.Exception
    if ($failure -is [AzureBackupWriteRefused] -or $failure -is [ScanAzRestRefused] -or $failure -is [ScanDeadlineExceeded]) { return $true }
    $status = $null
    if ($failure -is [AzureBackupThrottled] -or $failure -is [ScanAzRestFailed]) { $status = $failure.StatusCode }
    ($status -is [int] -or $status -is [long]) -and $status -ge 400 -and $status -le 499 -and $status -ne 408
}

# ---- names ----

function New-RestoreResourceName {
    <#
    .SYNOPSIS
        A deterministic name for a resource that a restore creates: the prefix, a four-digit index and the end of the run id, within the limit of its kind.

    .DESCRIPTION
        General is {prefix}-{index}-{tail} of at most 63 characters, WindowsComputer the same of at most 15, and StorageAccount {prefix}{index}{tail} of at most 24
        lower-case letters and digits. The tail is the last characters of the run id with its dashes removed, as many as fit; the part that tells one name of a
        batch from another (the index) is in front of it, so a long run id never cuts it. The same inputs always give the same name, and a prefix that leaves
        fewer than four characters of the run id is refused. The run id is a run id of Get-ForgeRunTag, the prefix a letter and up to 19 letters and digits.

    .PARAMETER RunId
        ^[a-z0-9][a-z0-9-]{0,39}\z.

    .PARAMETER Index
        0 to 9999.

    .PARAMETER Prefix
        ^[a-z][a-z0-9]{0,19}\z; rst by default.

    .PARAMETER Kind
        General (the default), WindowsComputer or StorageAccount.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a string.')]
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$RunId,
        [Parameter(Mandatory)][int]$Index,
        [AllowEmptyString()][string]$Prefix = 'rst',
        [string]$Kind = 'General'
    )

    if (-not [regex]::IsMatch($RunId, '\A[a-z0-9][a-z0-9-]{0,39}\z', $script:Invariant)) { throw [System.ArgumentException]::new('The run id is not a run id.', 'RunId') }
    if (-not [regex]::IsMatch($Prefix, '\A[a-z][a-z0-9]{0,19}\z', $script:Invariant)) { throw [System.ArgumentException]::new('The prefix is a letter and up to 19 letters and digits.', 'Prefix') }
    if ($Index -lt 0 -or $Index -gt 9999) { throw [System.ArgumentOutOfRangeException]::new('Index', 'The index is from 0 to 9999.') }
    if (-not (Test-RestChoice -Value $Kind -Allowed @('General', 'WindowsComputer', 'StorageAccount'))) { throw [System.ArgumentException]::new('The kind is General, WindowsComputer or StorageAccount.', 'Kind') }
    $limit = 63
    if ([string]::Equals($Kind, 'WindowsComputer', [System.StringComparison]::Ordinal)) { $limit = 15 }
    elseif ([string]::Equals($Kind, 'StorageAccount', [System.StringComparison]::Ordinal)) { $limit = 24 }
    $digits = $Index.ToString('D4', [cultureinfo]::InvariantCulture)
    $isStorage = [string]::Equals($Kind, 'StorageAccount', [System.StringComparison]::Ordinal)
    $fixed = $(if ($isStorage) { $Prefix.Length + 4 } else { $Prefix.Length + 6 })
    $room = $limit - $fixed
    if ($room -lt 4) { throw [System.ArgumentException]::new('The prefix leaves fewer than four characters of the run id.', 'Prefix') }
    $clean = $RunId.Replace('-', '')
    $tail = $(if ($clean.Length -gt $room) { $clean.Substring($clean.Length - $room) } else { $clean })
    if ($isStorage) { return "$Prefix$digits$tail" }
    "$Prefix-$digits-$tail"
}

Export-ModuleMember -Function Test-AzureBackupRequest, Invoke-AzureBackupRest, Test-TwinResourceRequest, Invoke-TwinResourceRest, Get-AzureBackupApiVersion,
Get-AzureBackupCallLog, Clear-AzureBackupCallLog, ConvertTo-RestoreRecoveryPoint, Get-AzureBackupJob, Wait-AzureBackupJob, Get-AzureBackupRestoredDisk, New-RestoreResourceName,
Get-RestPagedItem, Get-BackupVaultNetworkReason, Get-BackupRoleDefinition, Get-RestoreLease, Set-RestoreLease, Test-RestoreRequestRefused, Invoke-AcceptedRestoreRead
