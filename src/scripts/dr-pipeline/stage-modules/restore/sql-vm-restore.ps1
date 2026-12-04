#Requires -Version 7.4

<#
.SYNOPSIS
    The restore provider sql-vm-restore: a SQL Server database that Azure Backup protects inside an Azure VM, restored into a twin VM.

.DESCRIPTION
    The source is a protected item of a Recovery Services vault (options.sourceResourceId). The target is a VM of this run's twin group that the customer
    registered with the same vault beforehand (options.targetVmId): Forge never registers a host, never unregisters one and never changes the vault. The restore goes to the alternate location of that VM, as a database under <source>_forge_<run hash> or as files to options.filesPath; it never
    asks for the original location and never overwrites. A point in time uses the log chain only for a database in full or bulk-logged recovery whose time
    lies inside a log range that the vault returns, and otherwise the nearest full or differential point at or before the time.

    The database, or the files, lives inside the twin VM, so it carries no tag and has no delete call: it goes away with the twin VM, and the one cleanup ref
    (kind sql-vm-database) is proven by group membership and the chosen name or path by the handler of the same name. This script holds no DELETE call.

    -Preflight returns only {checks[]}: the ten prerequisites of the descriptor, in its order. -WhatIf reads, asks ShouldProcess before its first write and
    sends none. Every Azure call goes through Invoke-ScanAzRest (one door), the one write is the restore trigger, and the roles of the operator are verified
    and never granted: this script calls the role helper for nothing.

    Marks: a member of a body that only the REST reference shows is documented; a name that the reference does not show is marked unverified: in its comment.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports, never -Force: a test that mocks az in the scope of ScanEngine.Common keeps its mock.
$libDir = Join-Path $PSScriptRoot '..' '..' 'lib'
Import-Module (Join-Path $libDir 'ScanEngine.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'RestoreProvider.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'RestorePreflight.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'DrPipeline.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'DataServiceRestore.Common.psm1') -ErrorAction Stop
Import-Module (Join-Path $libDir 'AzureBackupRest.psm1') -ErrorAction Stop

# ---- constants (functions, so that a test can call the helpers without running the script) ----

function Get-SqlVmSetting {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    [pscustomobject]@{
        ProviderId            = 'sql-vm-restore'
        ProviderVersion       = '1.0.0'
        ProviderKind          = 'native'
        RecoverySource        = 'azure-backup'
        PageCap               = 20
        ItemCap               = 2000
        JobLookupAttempts     = 6
        JobLookupPauseSeconds = 5
        PollSeconds           = 30
        DefaultTimeoutMinutes = 360
        MaxTimeoutMinutes     = 1440
        PathLimit             = 256
        ArmHost               = 'management.azure.com'
        PreflightWorkload     = 'sql-vm'
    }
}

# One block of {call, Azure action, scope kind}: the descriptor identityRoles, the role pre-flight and the role action map are written from it. The scope kind
# vault is the Recovery Services vault, source the VM that the protected item names and twin the target VM. The restore action and the jobs read are the rows of
# the recorded manifest of the live reads; the other action names are from the REST reference and are unverified: no live call has answered them.
function Get-SqlVmCallTable {
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param()

    $vaultPath = '*/providers/Microsoft.RecoveryServices/vaults/*'
    $itemPath = $vaultPath + '/backupFabrics/*/protectionContainers/*/protectedItems/*'
    $vaultNamespace = 'Microsoft.RecoveryServices/Vaults'
    @(
        [pscustomobject]@{ Call = 'read the vault'; Method = 'GET'; PathPattern = $vaultPath; Action = ($vaultNamespace + '/read'); Scope = 'vault' }
        [pscustomobject]@{ Call = 'list the protection containers'; Method = 'GET'; PathPattern = ($vaultPath + '/backupProtectionContainers'); Action = ($vaultNamespace + '/backupProtectionContainers/read'); Scope = 'vault' }
        [pscustomobject]@{ Call = 'read the protected item'; Method = 'GET'; PathPattern = $itemPath; Action = ($vaultNamespace + '/backupFabrics/protectionContainers/protectedItems/read'); Scope = 'vault' }
        [pscustomobject]@{ Call = 'list the recovery points'; Method = 'GET'; PathPattern = ($itemPath + '/recoveryPoints'); Action = ($vaultNamespace + '/backupFabrics/protectionContainers/protectedItems/recoveryPoints/read'); Scope = 'vault' }
        [pscustomobject]@{ Call = 'start the restore'; Method = 'POST'; PathPattern = ($itemPath + '/recoveryPoints/*/restore'); Action = ($vaultNamespace + '/backupFabrics/protectionContainers/protectedItems/recoveryPoints/restore/action'); Scope = 'vault' }
        [pscustomobject]@{ Call = 'list the jobs'; Method = 'GET'; PathPattern = ($vaultPath + '/backupJobs'); Action = ($vaultNamespace + '/backupJobs/read'); Scope = 'vault' }
        [pscustomobject]@{ Call = 'read the restore job'; Method = 'GET'; PathPattern = ($vaultPath + '/backupJobs/*'); Action = ($vaultNamespace + '/backupJobs/read'); Scope = 'vault' }
        [pscustomobject]@{ Call = 'read the source VM'; Method = 'GET'; PathPattern = '*/providers/Microsoft.Compute/virtualMachines/*'; Action = 'Microsoft.Compute/virtualMachines/read'; Scope = 'source' }
        [pscustomobject]@{ Call = 'read the target VM'; Method = 'GET'; PathPattern = '*/providers/Microsoft.Compute/virtualMachines/*'; Action = 'Microsoft.Compute/virtualMachines/read'; Scope = 'twin' }
    )
}

# One block of {role, scope kind, principal source}: Learn names these three roles for a restore of this kind. The operator holds them as standing roles, the
# role pre-flight verifies them, and the provider grants none of them during a restore (the role helper refuses Contributor by name and by id; Backup Operator at
# the vault is the standing assignment that the operator makes once for the vault).
function Get-SqlVmRoleTable {
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param()

    @(
        [pscustomobject]@{ Role = 'Backup Operator'; Scope = 'vault'; Subject = 'the vault'; PrincipalSource = 'the operator who runs the drill'; GrantedByForge = $false }
        [pscustomobject]@{ Role = 'Contributor'; Scope = 'source'; Subject = 'the source VM'; PrincipalSource = 'the operator who runs the drill'; GrantedByForge = $false }
        [pscustomobject]@{ Role = 'Contributor'; Scope = 'twin'; Subject = 'the target VM'; PrincipalSource = 'the operator who runs the drill'; GrantedByForge = $false }
    )
}

function Get-SqlVmRoleRequirement {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Scope)

    [string[]]@(Get-SqlVmCallTable | Where-Object { [string]::Equals($_.Scope, $Scope, [System.StringComparison]::Ordinal) } | ForEach-Object { $_.Action } | Select-Object -Unique)
}

# ---- members, checks, instants ----

function Get-SqlVmMember {
    <#
    .SYNOPSIS
        A member of a dictionary or of an object by name, or $null when there is none. Read the result by plain assignment.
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

function Get-SqlVmPath {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string[]]$Path)

    $current = $InputObject
    foreach ($name in $Path) {
        if ($null -eq $current) { return $null }
        $current = Get-SqlVmMember -InputObject $current -Name $name
    }
    , $current
}

function New-SqlVmCheck {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][ValidateSet('pass', 'unavailable', IgnoreCase = $false)][string]$State,
        [AllowNull()][string]$Reason = $null
    )

    [pscustomobject][ordered]@{ id = $Id; state = $State; reason = $(if ([string]::Equals($State, 'pass', [System.StringComparison]::Ordinal)) { $null } else { $Reason }) }
}

function Format-SqlVmInstant {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Value)

    $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-SqlVmInstant {
    <#
    .SYNOPSIS
        The UTC instant of a [datetime] of kind Utc or Local, or of an ISO 8601 text with Z or an offset; $null for anything else.
        -AssumeUtc is for a field that the service documents as UTC (recoveryPointTimeInUTC): a time of unspecified kind, or a text without a zone, is then UTC.
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param([AllowNull()][object]$Value, [switch]$AssumeUtc)

    if ($Value -is [datetime]) {
        $given = [datetime]$Value
        if ($given.Kind -eq [System.DateTimeKind]::Unspecified) {
            if (-not $AssumeUtc) { return $null }
            return [datetime]::SpecifyKind($given, [System.DateTimeKind]::Utc)
        }
        return $given.ToUniversalTime()
    }
    if ($Value -isnot [string]) { return $null }
    $invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    if (-not [regex]::IsMatch($Value, '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,7})?(Z|[+-][0-9]{2}:[0-9]{2})?\z', $invariant)) { return $null }
    $hasZone = [regex]::IsMatch($Value, '(Z|[+-][0-9]{2}:[0-9]{2})\z', $invariant)
    if (-not $hasZone -and -not $AssumeUtc) { return $null }
    $styles = [System.Globalization.DateTimeStyles]::AdjustToUniversal
    if (-not $hasZone) { $styles = $styles -bor [System.Globalization.DateTimeStyles]::AssumeUniversal }
    $parsed = [datetime]::MinValue
    if (-not [datetime]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $null }
    $parsed
}

function ConvertTo-SqlVmRegion {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Text)

    if ($Text -isnot [string]) { return $null }
    $region = $Text.ToLowerInvariant().Replace(' ', '')
    if (-not [regex]::IsMatch($region, '\A[a-z0-9]{2,40}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
    $region
}

function Get-SqlVmDeadline {
    <#
    .SYNOPSIS
        The effective deadline: the earlier of the deadline of the context and now plus timeoutMinutes, in UTC.
    #>
    [CmdletBinding()]
    [OutputType([datetime])]
    param(
        [AllowNull()][Nullable[datetime]]$ContextDeadline,
        [Parameter(Mandatory)][int]$TimeoutMinutes,
        [Parameter(Mandatory)][datetime]$Now
    )

    $own = $Now.ToUniversalTime().AddMinutes($TimeoutMinutes)
    if ($null -eq $ContextDeadline) { return $own }
    $given = ([datetime]$ContextDeadline).ToUniversalTime()
    if ($given -lt $own) { return $given }
    $own
}

# ---- names and ids ----

function Get-SqlVmRunHash {
    <#
    .SYNOPSIS
        The first 10 lower-case hexadecimal digits of the SHA-256 of the UTF-8 run id: the hash of New-DataRestoreName, which has no kind for a database in a VM.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$RunId)

    $digest = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($RunId))
    [System.Convert]::ToHexString($digest).ToLowerInvariant().Substring(0, 10)
}

function Get-SqlVmDatabaseName {
    <#
    .SYNOPSIS
        The name that this run gives the restored database: <source>_forge_<run hash>, a source part of letters, digits and underscores (111 at most), so that the
        name is 128 characters at most and the handler can prove it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$SourceName,
        [Parameter(Mandatory)][AllowEmptyString()][string]$RunId
    )

    if ($SourceName.Length -eq 0) { throw [System.ArgumentException]::new('The source database name is empty.', 'SourceName') }
    if ($RunId.Length -eq 0) { throw [System.ArgumentException]::new('The run id is empty.', 'RunId') }
    $part = [regex]::Replace($SourceName, '[^A-Za-z0-9_]', '_')
    if ($part.Length -gt 111) { $part = $part.Substring(0, 111) }
    '{0}_forge_{1}' -f $part, (Get-SqlVmRunHash -RunId $RunId)
}

function ConvertFrom-SqlVmItemId {
    <#
    .SYNOPSIS
        The parts of the id of a protected SQL item, or $null. The module of the data-service-restore group refuses a semicolon in a segment and every real name of Azure Backup holds
        some, so this is a check of its own: /subscriptions/<guid>/resourceGroups/<group>/providers/Microsoft.RecoveryServices/vaults/<vault>/
        backupFabrics/Azure/protectionContainers/<container>/protectedItems/SQLDataBase;<instance>;<database>, every segment of letters, digits, dot, underscore,
        dash and semicolon, no query, no dot segment, no space and no invisible character.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyString()][object]$ResourceId)

    if ($ResourceId -isnot [string] -or $ResourceId.Length -lt 20 -or $ResourceId.Length -gt 1024) { return $null }
    $segment = $ResourceId.Split('/')
    if ($segment.Count -ne 15 -or $segment[0].Length -ne 0) { return $null }
    $invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    for ($index = 1; $index -lt $segment.Count; $index++) {
        if (-not [regex]::IsMatch($segment[$index], '\A[A-Za-z0-9._;-]{1,253}\z', $invariant)) { return $null }
        if ([string]::Equals($segment[$index], '.', [System.StringComparison]::Ordinal) -or [string]::Equals($segment[$index], '..', [System.StringComparison]::Ordinal)) { return $null }
    }
    $ignoreCase = [System.StringComparison]::OrdinalIgnoreCase
    $words = @(@(1, 'subscriptions'), @(3, 'resourceGroups'), @(5, 'providers'), @(6, 'Microsoft.RecoveryServices'), @(7, 'vaults'), @(9, 'backupFabrics'), @(10, 'Azure'), @(11, 'protectionContainers'), @(13, 'protectedItems'))
    foreach ($word in $words) {
        if (-not [string]::Equals($segment[$word[0]], $word[1], $ignoreCase)) { return $null }
    }
    if (-not [regex]::IsMatch($segment[2], '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z', $invariant)) { return $null }
    if ($segment[4].Length -gt 90) { return $null }
    $itemParts = $segment[14].Split(';')
    if ($itemParts.Count -ne 3 -or -not [string]::Equals($itemParts[0], 'SQLDataBase', $ignoreCase) -or $itemParts[1].Length -eq 0 -or $itemParts[2].Length -eq 0) { return $null }
    [pscustomobject]@{
        SubscriptionId = $segment[2]
        Group          = $segment[4]
        VaultName      = $segment[8]
        VaultId        = ($segment[0..8] -join '/')
        ContainerName  = $segment[12]
        ItemName       = $segment[14]
        Instance       = $itemParts[1]
        Database       = $itemParts[2]
    }
}

function ConvertFrom-SqlVmVirtualMachineId {
    <#
    .SYNOPSIS
        The parts of the id of a VM (/subscriptions/<guid>/resourceGroups/<group>/providers/Microsoft.Compute/virtualMachines/<name>), or $null.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyString()][object]$ResourceId)

    if ($ResourceId -isnot [string] -or $ResourceId.Length -lt 20 -or $ResourceId.Length -gt 1024) { return $null }
    $segment = $ResourceId.Split('/')
    if ($segment.Count -ne 9 -or $segment[0].Length -ne 0) { return $null }
    $invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    for ($index = 1; $index -lt $segment.Count; $index++) {
        if (-not [regex]::IsMatch($segment[$index], '\A[A-Za-z0-9._-]{1,90}\z', $invariant)) { return $null }
        if ([string]::Equals($segment[$index], '.', [System.StringComparison]::Ordinal) -or [string]::Equals($segment[$index], '..', [System.StringComparison]::Ordinal)) { return $null }
    }
    $ignoreCase = [System.StringComparison]::OrdinalIgnoreCase
    $words = @(@(1, 'subscriptions'), @(3, 'resourceGroups'), @(5, 'providers'), @(6, 'Microsoft.Compute'), @(7, 'virtualMachines'))
    foreach ($word in $words) {
        if (-not [string]::Equals($segment[$word[0]], $word[1], $ignoreCase)) { return $null }
    }
    if (-not [regex]::IsMatch($segment[2], '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z', $invariant)) { return $null }
    [pscustomobject]@{ SubscriptionId = $segment[2]; Group = $segment[4]; Name = $segment[8] }
}

function Test-SqlVmFilesPath {
    <#
    .SYNOPSIS
        Whether a text is an absolute Windows path of plain segments (a drive, then segments of letters, digits, dot, underscore, parentheses, space and dash, none
        empty, none of dots only, none that ends with a dot or a space), at most 256 characters: the limit of a proof of a cleanup ref.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Path)

    $invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    if ($Path -isnot [string] -or $Path.Length -lt 3 -or $Path.Length -gt (Get-SqlVmSetting).PathLimit) { return $false }
    if (-not [regex]::IsMatch($Path, '\A[A-Za-z]:\\', $invariant)) { return $false }
    $rest = $Path.Substring(3)
    if ($rest.Length -eq 0) { return $true }
    $segments = @($rest.Split('\'))
    if ($segments.Count -gt 1 -and $segments[$segments.Count - 1].Length -eq 0) { $segments = @($segments[0..($segments.Count - 2)]) }
    foreach ($segment in $segments) {
        if (-not [regex]::IsMatch($segment, '\A[A-Za-z0-9._() -]{1,255}\z', $invariant)) { return $false }
        if ([regex]::IsMatch($segment, '\A\.+\z', $invariant)) { return $false }
        if ($segment.EndsWith('.', [System.StringComparison]::Ordinal) -or $segment.EndsWith(' ', [System.StringComparison]::Ordinal)) { return $false }
    }
    $true
}

# ---- lists, reads and their failures ----

function Get-SqlVmNextPageParameter {
    <#
    .SYNOPSIS
        The query parameters of a next link other than api-version, as a table for -UriParameter, or $null when the link is not one to follow: its host has to be the
        ARM host of the request (https, the default port, no user information) and its path the path of the first request. Invoke-ScanAzRest returns the
        body only and checks no host, so a next link is never given to it as a URL.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()][AllowEmptyString()][string]$NextLink, [Parameter(Mandatory)][string]$Path)

    $ignoreCase = [System.StringComparison]::OrdinalIgnoreCase
    $link = $null
    if ([string]::IsNullOrEmpty($NextLink) -or -not [System.Uri]::TryCreate($NextLink, [System.UriKind]::Absolute, [ref]$link)) { return $null }
    if (-not [string]::Equals($link.Scheme, 'https', $ignoreCase)) { return $null }
    if (-not [string]::Equals($link.Host, (Get-SqlVmSetting).ArmHost, $ignoreCase)) { return $null }
    if (-not $link.IsDefaultPort -or $link.UserInfo.Length -gt 0) { return $null }
    $linkPath = $link.AbsolutePath
    if (-not ([string]::Equals($linkPath, $Path, $ignoreCase) -or $linkPath.StartsWith(($Path + '/'), $ignoreCase))) { return $null }
    $parameters = @{}
    foreach ($pair in $link.Query.TrimStart('?').Split('&')) {
        if ($pair.Length -eq 0) { continue }
        $at = $pair.IndexOf('=')
        $name = [System.Uri]::UnescapeDataString($(if ($at -ge 0) { $pair.Substring(0, $at) } else { $pair }))
        $value = $(if ($at -ge 0) { [System.Uri]::UnescapeDataString($pair.Substring($at + 1)) } else { '' })
        if ([string]::Equals($name, 'api-version', $ignoreCase)) { continue }
        if (-not [regex]::IsMatch($name, '\A\$?[A-Za-z][A-Za-z0-9]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
        $parameters[$name] = $value
    }
    $parameters
}

function Read-SqlVmList {
    <#
    .SYNOPSIS
        Every item of a list that can page: one bounded loop (a page cap and an item cap, both named in Get-SqlVmSetting) that follows a next link only through
        Get-SqlVmNextPageParameter. A list that is cut short is an error, never a shorter list.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ApiVersion,
        [hashtable]$UriParameter
    )

    $setting = Get-SqlVmSetting
    $items = [System.Collections.Generic.List[object]]::new()
    $parameters = $UriParameter
    $uri = '{0}?api-version={1}' -f $Path, $ApiVersion
    for ($page = 1; $page -le $setting.PageCap; $page++) {
        if ($null -ne $parameters -and $parameters.Count -gt 0) { $answer = Invoke-ScanAzRest -Context $Context -Uri $uri -UriParameter $parameters }
        else { $answer = Invoke-ScanAzRest -Context $Context -Uri $uri }
        if ($answer -isnot [System.Management.Automation.PSCustomObject]) { throw [System.InvalidOperationException]::new('SqlVmList: the answer is not a list.') }
        $value = Get-SqlVmMember -InputObject $answer -Name 'value'
        foreach ($item in @($value | Where-Object { $null -ne $_ })) {
            if ($items.Count -ge $setting.ItemCap) { throw [System.InvalidOperationException]::new('SqlVmList: the list holds more items than the item cap.') }
            $items.Add($item)
        }
        $next = Get-SqlVmMember -InputObject $answer -Name 'nextLink'
        if ($next -isnot [string] -or $next.Length -eq 0) { return , $items.ToArray() }
        $parameters = Get-SqlVmNextPageParameter -NextLink $next -Path $Path
        if ($null -eq $parameters) { throw [System.InvalidOperationException]::new('SqlVmList: a next link leaves the ARM host or the path of the first request.') }
    }
    throw [System.InvalidOperationException]::new('SqlVmList: the list has more pages than the page cap.')
}

function ConvertTo-SqlVmReadCheck {
    <#
    .SYNOPSIS
        What a failed read means: a deadline is timeout, a 403 is the role that the read needs, a 404 is what -Missing says, and any other failure is engine-error,
        with the status and the service code (a closed token) and never the message of the service.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord,
        [Parameter(Mandatory)][string]$What,
        [Parameter(Mandatory)][string]$Missing,
        [Parameter(Mandatory)][string]$MissingSentence,
        [Parameter(Mandatory)][string]$RoleSentence
    )

    $exception = $ErrorRecord.Exception
    if ($exception -is [ScanDeadlineExceeded]) { return (New-SqlVmCheck -Id 'timeout' -State 'unavailable' -Reason 'The deadline passed before the provider could finish its reads.') }
    if ($exception -is [ScanAzRestFailed]) {
        $status = [string]$exception.StatusCode
        if ([string]::Equals($status, '403', [System.StringComparison]::Ordinal)) {
            return (New-SqlVmCheck -Id 'role' -State 'unavailable' -Reason ('The operator may not read {0}: {1} is missing (status 403; granted by the operator and verified; Forge never grants it).' -f $What, $RoleSentence))
        }
        if ([string]::Equals($status, '404', [System.StringComparison]::Ordinal)) { return (New-SqlVmCheck -Id $Missing -State 'unavailable' -Reason $MissingSentence) }
        $code = [string]$exception.ServiceErrorCode
        $codeText = $(if ([regex]::IsMatch($code, '\A[A-Za-z0-9_.-]{1,64}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $code } else { 'none' })
        $statusText = $(if ([regex]::IsMatch($status, '\A[0-9]{3}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $status } else { 'unknown' })
        return (New-SqlVmCheck -Id 'engine-error' -State 'unavailable' -Reason ('The read of {0} failed with the status {1} and the service code {2}.' -f $What, $statusText, $codeText))
    }
    if ($exception -is [System.InvalidOperationException] -and $exception.Message.StartsWith('SqlVmList: ', [System.StringComparison]::Ordinal)) {
        return (New-SqlVmCheck -Id 'engine-error' -State 'unavailable' -Reason ('The read of {0} was not complete: {1}' -f $What, $exception.Message.Substring('SqlVmList: '.Length)))
    }
    New-SqlVmCheck -Id 'engine-error' -State 'unavailable' -Reason ('The read of {0} failed with an error of the type {1}; its message is not copied.' -f $What, $exception.GetType().Name)
}

function Invoke-SqlVmRead {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ApiVersion,
        [Parameter(Mandatory)][string]$What,
        [Parameter(Mandatory)][string]$Missing,
        [Parameter(Mandatory)][string]$MissingSentence,
        [Parameter(Mandatory)][string]$RoleSentence,
        [switch]$List,
        [hashtable]$UriParameter
    )

    try {
        if ($List) { $body = Read-SqlVmList -Context $Context -Path $Path -ApiVersion $ApiVersion -UriParameter $UriParameter }
        else {
            $body = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $Path, $ApiVersion)
            if ($null -eq $body) { throw [System.InvalidOperationException]::new('SqlVmList: the answer is empty.') }
        }
    }
    catch {
        return [pscustomobject]@{ Body = $null; Check = (ConvertTo-SqlVmReadCheck -ErrorRecord $_ -What $What -Missing $Missing -MissingSentence $MissingSentence -RoleSentence $RoleSentence) }
    }
    [pscustomobject]@{ Body = $body; Check = $null }
}

# ---- the recovery point, the mode and the request ----

function Get-SqlVmTier {
    <#
    .SYNOPSIS
        The tier of a recovery point by the derivation of the restore-provider-result schema: the first Valid entry of recoveryPointTierDetails in the order InstantRP
        (snapshot), HardenedRP (vault), ArchivedRP (vault); a Valid entry of another type is unknown; no Valid entry is unavailable.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Point)

    $details = Get-SqlVmPath -InputObject $Point -Path @('properties', 'recoveryPointTierDetails')
    $entries = @($details | Where-Object { $null -ne $_ })
    $valid = @($entries | Where-Object { [string]::Equals([string](Get-SqlVmMember -InputObject $_ -Name 'status'), 'Valid', [System.StringComparison]::Ordinal) })
    foreach ($type in @(@('InstantRP', 'snapshot'), @('HardenedRP', 'vault'), @('ArchivedRP', 'vault'))) {
        foreach ($entry in $valid) {
            if ([string]::Equals([string](Get-SqlVmMember -InputObject $entry -Name 'type'), $type[0], [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Tier = $type[1]; TierNative = $type[0] } }
        }
    }
    foreach ($entry in $valid) {
        $other = Get-SqlVmMember -InputObject $entry -Name 'type'
        if ($other -is [string] -and [regex]::IsMatch($other, '\A[A-Za-z][A-Za-z0-9_-]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return [pscustomobject]@{ Tier = 'unknown'; TierNative = $other } }
    }
    [pscustomobject]@{ Tier = 'unavailable'; TierNative = $null }
}

function Select-SqlVmRestorePoint {
    <#
    .SYNOPSIS
        The recovery point that a request restores from, and the retention check of the window that the vault returns.

    .DESCRIPTION
        With no time: the newest full or differential point (Kind latest). With a time: inside a log range (bounds included) and for a database in full or
        bulk-logged recovery, the log chain (Kind log-chain, the point named for the range); otherwise the nearest full or differential point at or before the time
        (Kind earlier-point). The window is the earliest and the latest instant of the full and differential points and, for a database that the log chain can
        serve, of the log ranges. A time outside it, or no point, is retention unavailable, and the reason names the window (Test-DataRestoreWindow).
        recoveryModel is unverified: a member of the extended info of the protected item that the REST reference lists and no live call has answered; anything but
        the exact words Full and BulkLogged is read as a database that has no log chain.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$Point,
        [AllowNull()][Nullable[datetime]]$At,
        [AllowNull()][AllowEmptyString()][string]$RecoveryModel,
        [Parameter(Mandatory)][string]$ItemId
    )

    $ordinal = [System.StringComparison]::Ordinal
    $invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $logCapable = [string]::Equals($RecoveryModel, 'Full', $ordinal) -or [string]::Equals($RecoveryModel, 'BulkLogged', $ordinal)
    $full = [System.Collections.Generic.List[object]]::new()
    $logs = [System.Collections.Generic.List[object]]::new()
    foreach ($candidate in @($Point | Where-Object { $null -ne $_ })) {
        $name = Get-SqlVmMember -InputObject $candidate -Name 'name'
        if ($name -isnot [string] -or -not [regex]::IsMatch($name, '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z', $invariant)) { continue }
        $properties = Get-SqlVmMember -InputObject $candidate -Name 'properties'
        $type = Get-SqlVmMember -InputObject $properties -Name 'type'
        if ($type -is [string] -and ([string]::Equals($type, 'Full', $ordinal) -or [string]::Equals($type, 'Differential', $ordinal))) {
            $time = ConvertTo-SqlVmInstant -Value (Get-SqlVmMember -InputObject $properties -Name 'recoveryPointTimeInUTC') -AssumeUtc
            if ($null -ne $time) { $full.Add([pscustomobject]@{ Name = $name; Type = $type; Time = $time; Object = $candidate }) }
            continue
        }
        $ranges = Get-SqlVmMember -InputObject $properties -Name 'timeRanges'
        foreach ($range in @($ranges | Where-Object { $null -ne $_ })) {
            $start = ConvertTo-SqlVmInstant -Value (Get-SqlVmMember -InputObject $range -Name 'startTime') -AssumeUtc
            $end = ConvertTo-SqlVmInstant -Value (Get-SqlVmMember -InputObject $range -Name 'endTime') -AssumeUtc
            if ($null -ne $start -and $null -ne $end -and $start -le $end) { $logs.Add([pscustomobject]@{ Name = $name; Start = $start; End = $end; Object = $candidate }) }
        }
    }

    $earliest = $null
    $latest = $null
    $instants = [System.Collections.Generic.List[datetime]]::new()
    foreach ($entry in $full) { $instants.Add($entry.Time) }
    if ($logCapable) {
        foreach ($entry in $logs) {
            $instants.Add($entry.Start)
            $instants.Add($entry.End)
        }
    }
    foreach ($instant in $instants) {
        if ($null -eq $earliest -or $instant -lt $earliest) { $earliest = $instant }
        if ($null -eq $latest -or $instant -gt $latest) { $latest = $instant }
    }
    $none = {
        param($Check)
        [pscustomobject]@{ Kind = 'none'; Check = $Check; PointName = $null; PointId = $null; PointType = $null; CreatedAt = $null; PointObject = $null; Earliest = $earliest; Latest = $latest }
    }

    if ($null -eq $At) {
        $newest = $null
        foreach ($entry in $full) {
            if ($null -eq $newest -or $entry.Time -gt $newest.Time -or ($entry.Time -eq $newest.Time -and [string]::Equals($entry.Type, 'Differential', $ordinal))) { $newest = $entry }
        }
        if ($null -eq $newest) {
            return (& $none (New-SqlVmCheck -Id 'retention' -State 'unavailable' -Reason 'The vault returns no full or differential restore point for this database, so there is no window to restore from (window 0 days).'))
        }
        return [pscustomobject]@{
            Kind = 'latest'; Check = (New-SqlVmCheck -Id 'retention' -State 'pass'); PointName = $newest.Name; PointId = ('{0}/recoveryPoints/{1}' -f $ItemId, $newest.Name)
            PointType = $newest.Type; CreatedAt = $newest.Time; PointObject = $newest.Object; Earliest = $earliest; Latest = $latest
        }
    }

    $requested = ([datetime]$At).ToUniversalTime()
    $window = [timespan]::Zero
    if ($null -ne $earliest -and $null -ne $latest) {
        $window = $latest - $earliest
        if ($window -le [timespan]::Zero) { $window = [timespan]::FromSeconds(1) }
    }
    $check = Test-DataRestoreWindow -RequestedAt $requested -EarliestAt $earliest -LatestAt $latest -Window $window
    if (-not [string]::Equals([string]$check.state, 'pass', $ordinal)) { return (& $none (New-SqlVmCheck -Id 'retention' -State 'unavailable' -Reason ([string]$check.reason))) }

    if ($logCapable) {
        foreach ($entry in $logs) {
            if ($requested -ge $entry.Start -and $requested -le $entry.End) {
                return [pscustomobject]@{
                    Kind = 'log-chain'; Check = (New-SqlVmCheck -Id 'retention' -State 'pass'); PointName = $entry.Name; PointId = ('{0}/recoveryPoints/{1}' -f $ItemId, $entry.Name)
                    PointType = 'Log'; CreatedAt = $requested; PointObject = $entry.Object; Earliest = $earliest; Latest = $latest
                }
            }
        }
    }
    $nearest = $null
    foreach ($entry in $full) {
        if ($entry.Time -gt $requested) { continue }
        if ($null -eq $nearest -or $entry.Time -gt $nearest.Time -or ($entry.Time -eq $nearest.Time -and [string]::Equals($entry.Type, 'Differential', $ordinal))) { $nearest = $entry }
    }
    if ($null -eq $nearest) {
        $text = '{0} has no full or differential restore point at or before it (window {1} days)' -f (Format-SqlVmInstant -Value $requested), $window.TotalDays.ToString('0.##', [System.Globalization.CultureInfo]::InvariantCulture)
        return (& $none (New-SqlVmCheck -Id 'retention' -State 'unavailable' -Reason ('The requested time ' + $text + '.')))
    }
    [pscustomobject]@{
        Kind = 'earlier-point'; Check = (New-SqlVmCheck -Id 'retention' -State 'pass'); PointName = $nearest.Name; PointId = ('{0}/recoveryPoints/{1}' -f $ItemId, $nearest.Name)
        PointType = $nearest.Type; CreatedAt = $nearest.Time; PointObject = $nearest.Object; Earliest = $earliest; Latest = $latest
    }
}

function Resolve-SqlVmMode {
    <#
    .SYNOPSIS
        Whether the restore is a database or files. master, a CDC database and a TDE database whose certificate is not at hand restore as files by default;
        msdb and model restore as a database under another name (every name of this provider is another name); an explicit database restore of master or of a CDC
        database is customer-config, and of a TDE database without options.tdeCertificateAvailable it is key-access. The flags of TDE and CDC are unverified: no
        REST member of a protected item is known to carry them, and an item that holds none is read as plain.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$DatabaseName,
        [AllowNull()][string]$RestoreAs,
        [bool]$Tde = $false,
        [bool]$Cdc = $false,
        [bool]$TdeCertificateAvailable = $false
    )

    $isMaster = [string]::Equals($DatabaseName, 'master', [System.StringComparison]::OrdinalIgnoreCase)
    $keyMissing = $Tde -and -not $TdeCertificateAvailable
    if ([string]::Equals($RestoreAs, 'database', [System.StringComparison]::Ordinal)) {
        if ($isMaster -or $Cdc) {
            $why = $(if ($isMaster) { 'master' } else { 'a CDC database' })
            return [pscustomobject]@{ Mode = $null; KeyProof = $true; Check = (New-SqlVmCheck -Id 'customer-config' -State 'unavailable' -Reason ('options.restoreAs is database, which Azure Backup does not allow for {0}: set options.restoreAs to files and name options.filesPath.' -f $why)) }
        }
        if ($keyMissing) {
            return [pscustomobject]@{ Mode = $null; KeyProof = $false; Check = (New-SqlVmCheck -Id 'key-access' -State 'unavailable' -Reason 'The database is protected by transparent data encryption and options.tdeCertificateAvailable is not true: restore as files (options.restoreAs files), or make the certificate available on the target VM and set options.tdeCertificateAvailable to true.') }
        }
        return [pscustomobject]@{ Mode = 'database'; KeyProof = $true; Check = $null }
    }
    if ([string]::Equals($RestoreAs, 'files', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Mode = 'files'; KeyProof = $true; Check = $null } }
    $mode = $(if ($isMaster -or $Cdc -or $keyMissing) { 'files' } else { 'database' })
    [pscustomobject]@{ Mode = $mode; KeyProof = $true; Check = $null }
}

function New-SqlVmRestoreBody {
    <#
    .SYNOPSIS
        The body of the restore request: the members of the synthetic fixture body (objectType, recoveryType, pointInTime, targetInfo with overwriteOption,
        containerId and databaseName) plus sourceResourceId, which the REST reference lists for a workload restore (unverified: no live call has sent it), and, for
        files, recoveryMode FileRecovery and targetInfo.targetDirectoryForFileRestore (unverified: the two names are from the reference, not from a call).
        It asks for the alternate location and for FailOnConflict, and holds no network member (networkOverrideInRestoreRequest is unknown).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a table in memory.')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][ValidateSet('database', 'files', IgnoreCase = $false)][string]$Mode,
        [Parameter(Mandatory)][string]$SourceVmId,
        [Parameter(Mandatory)][string]$ContainerId,
        [Parameter(Mandatory)][string]$Instance,
        [string]$DatabaseName,
        [string]$FilesPath,
        [AllowNull()][Nullable[datetime]]$PointInTime
    )

    $properties = [ordered]@{
        objectType       = $(if ($null -ne $PointInTime) { 'AzureWorkloadSQLPointInTimeRestoreRequest' } else { 'AzureWorkloadSQLRestoreRequest' })
        recoveryType     = 'AlternateLocation'
        sourceResourceId = $SourceVmId
    }
    if ([string]::Equals($Mode, 'files', [System.StringComparison]::Ordinal)) { $properties['recoveryMode'] = 'FileRecovery' }
    if ($null -ne $PointInTime) { $properties['pointInTime'] = Format-SqlVmInstant -Value ([datetime]$PointInTime) }
    $target = [ordered]@{ overwriteOption = 'FailOnConflict'; containerId = $ContainerId }
    if ([string]::Equals($Mode, 'database', [System.StringComparison]::Ordinal)) { $target['databaseName'] = '{0}/{1}' -f $Instance, $DatabaseName }
    else { $target['targetDirectoryForFileRestore'] = $FilesPath }
    $properties['targetInfo'] = $target
    [ordered]@{ properties = $properties }
}

function Select-SqlVmRestoreJob {
    <#
    .SYNOPSIS
        The restore job that the trigger started: the trigger answers with no body that the wrapper returns, so the job is found by listing the jobs of the vault.
        A candidate is a job of the operation Restore that started at requestedAt or later and, when it names an entity, names the source database; exactly one is
        the job, none is Reason none and several are Reason ambiguous. The id of a job is built from its name by the caller, never taken from the list.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$Job,
        [Parameter(Mandatory)][datetime]$RequestedAt,
        [Parameter(Mandatory)][string]$SourceName
    )

    $ordinal = [System.StringComparison]::Ordinal
    $since = $RequestedAt.ToUniversalTime()
    $candidates = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Job | Where-Object { $null -ne $_ })) {
        $name = Get-SqlVmMember -InputObject $item -Name 'name'
        if ($name -isnot [string] -or -not [regex]::IsMatch($name, '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { continue }
        $properties = Get-SqlVmMember -InputObject $item -Name 'properties'
        $operation = Get-SqlVmMember -InputObject $properties -Name 'operation'
        if ($operation -isnot [string] -or -not [string]::Equals($operation, 'Restore', $ordinal)) { continue }
        $started = ConvertTo-SqlVmInstant -Value (Get-SqlVmMember -InputObject $properties -Name 'startTime') -AssumeUtc
        if ($null -eq $started -or $started -lt $since) { continue }
        $friendly = Get-SqlVmMember -InputObject $properties -Name 'entityFriendlyName'
        if ($null -ne $friendly -and -not [string]::Equals([string]$friendly, $SourceName, $ordinal)) { continue }
        $candidates.Add($item)
    }
    if ($candidates.Count -eq 0) { return [pscustomobject]@{ Job = $null; Reason = 'none' } }
    if ($candidates.Count -gt 1) { return [pscustomobject]@{ Job = $null; Reason = 'ambiguous' } }
    [pscustomobject]@{ Job = $candidates[0]; Reason = $null }
}

# ---- the options, the reads and the checks ----

function Read-SqlVmOption {
    <#
    .SYNOPSIS
        The options of the run, checked with no call: the check that fails (customer-config naming the option, or target-registration for the twin VM) and no value,
        or no check and the value. The target VM is twin-owned: it has to be in this run's twin group, never in the source group, the production group or any other.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [AllowNull()][hashtable]$Options)

    $setting = Get-SqlVmSetting
    $ordinal = [System.StringComparison]::Ordinal
    $fail = {
        param([string]$Id, [string]$Reason)
        [pscustomobject]@{ Check = (New-SqlVmCheck -Id $Id -State 'unavailable' -Reason $Reason); Value = $null }
    }
    $table = $(if ($null -eq $Options) { @{} } else { $Options })

    $twinSubscription = Get-SqlVmPath -InputObject $Context -Path @('Twin', 'SubscriptionId')
    $twinGroup = Get-SqlVmPath -InputObject $Context -Path @('Twin', 'ResourceGroup')
    if ($twinSubscription -isnot [string] -or $twinGroup -isnot [string] -or $twinSubscription.Length -eq 0 -or $twinGroup.Length -eq 0) {
        return (& $fail 'engine-error' 'The context names no twin subscription or no twin group, so there is no twin to restore into.')
    }

    $source = $(if ($table.ContainsKey('sourceResourceId')) { $table['sourceResourceId'] } else { $null })
    if ($source -isnot [string] -or [string]::IsNullOrWhiteSpace($source)) {
        return (& $fail 'customer-config' 'options.sourceResourceId is required: name the protected SQL database, the id of its protected item in the Recovery Services vault, in options.sourceResourceId.')
    }
    $item = ConvertFrom-SqlVmItemId -ResourceId $source
    if ($null -eq $item) {
        return (& $fail 'customer-config' 'options.sourceResourceId is not the id of a protected SQL database: it has to be .../providers/Microsoft.RecoveryServices/vaults/<vault>/backupFabrics/Azure/protectionContainers/<container>/protectedItems/SQLDataBase;<instance>;<database>.')
    }
    if ([string]::Equals($item.Group, $twinGroup, [System.StringComparison]::OrdinalIgnoreCase)) {
        return (& $fail 'customer-config' 'options.sourceResourceId names a protected item in the twin group: the source is a protected item of the vault of the production workload.')
    }

    $target = $(if ($table.ContainsKey('targetVmId')) { $table['targetVmId'] } else { $null })
    if ($target -isnot [string] -or [string]::IsNullOrWhiteSpace($target)) {
        return (& $fail 'target-registration' 'options.targetVmId names no twin VM: name the customer-supplied SQL Server VM of the twin group, registered beforehand with the source vault, in options.targetVmId. Forge never registers a host.')
    }
    $vm = ConvertFrom-SqlVmVirtualMachineId -ResourceId $target
    if ($null -eq $vm) { return (& $fail 'target-registration' 'options.targetVmId is not the id of a virtual machine.') }
    $rule = $null
    try { Assert-DataRestoreWriteTarget -Context $Context -ResourceId $target }
    catch {
        $refusal = $_.Exception.PSObject.Properties['Reason']
        # A refusal always refuses: the rule is the closed token that the exception names, and refused when it names none.
        $rule = 'refused'
        if ($null -ne $refusal -and [regex]::IsMatch([string]$refusal.Value, '\A[a-z0-9][a-z0-9-]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $rule = [string]$refusal.Value }
    }
    if ($null -eq $rule -and -not [string]::Equals($vm.Group, $twinGroup, [System.StringComparison]::OrdinalIgnoreCase)) { $rule = 'outside-twin-group' }
    if ($null -ne $rule) {
        return (& $fail 'target-registration' ("The target VM '{0}' is not in the twin group of this run (rule: {1}): options.targetVmId has to name a customer-supplied VM of the twin group, and Forge restores nothing anywhere else." -f $vm.Name, $rule))
    }

    $restoreAs = $null
    if ($table.ContainsKey('restoreAs')) {
        $value = $table['restoreAs']
        if ($value -isnot [string] -or -not ([string]::Equals($value, 'database', $ordinal) -or [string]::Equals($value, 'files', $ordinal))) {
            return (& $fail 'customer-config' 'options.restoreAs is neither database nor files.')
        }
        $restoreAs = $value
    }
    $filesPath = $null
    if ($table.ContainsKey('filesPath')) {
        if (-not (Test-SqlVmFilesPath -Path $table['filesPath'])) {
            return (& $fail 'customer-config' 'options.filesPath is not an absolute Windows path of plain segments (a drive, then folders; 256 characters at most).')
        }
        $filesPath = [string]$table['filesPath']
    }
    if ([string]::Equals($restoreAs, 'files', $ordinal) -and $null -eq $filesPath) {
        return (& $fail 'customer-config' 'options.filesPath is required when options.restoreAs is files: name the absolute Windows path on the target VM that receives the files.')
    }
    $tdeAvailable = $false
    if ($table.ContainsKey('tdeCertificateAvailable')) {
        if ($table['tdeCertificateAvailable'] -isnot [bool]) { return (& $fail 'customer-config' 'options.tdeCertificateAvailable is not true or false.') }
        $tdeAvailable = [bool]$table['tdeCertificateAvailable']
    }
    $timeout = $setting.DefaultTimeoutMinutes
    if ($table.ContainsKey('timeoutMinutes')) {
        $minutes = $table['timeoutMinutes']
        $isNumber = $minutes -is [int] -or $minutes -is [long] -or $minutes -is [double]
        if (-not $isNumber -or $minutes -lt 1 -or $minutes -gt $setting.MaxTimeoutMinutes -or $minutes -ne [math]::Floor([double]$minutes)) {
            return (& $fail 'customer-config' ('options.timeoutMinutes is not a whole number of minutes from 1 to {0}.' -f $setting.MaxTimeoutMinutes))
        }
        $timeout = [int]$minutes
    }
    $at = $null
    $given = Get-SqlVmPath -InputObject $Context -Path @('Restore', 'RecoveryPoint', 'at')
    if ($null -ne $given) {
        $at = ConvertTo-SqlVmInstant -Value $given
        if ($null -eq $at) { return (& $fail 'customer-config' 'Context.Restore.RecoveryPoint.at is not an ISO 8601 time with Z or an offset, nor a [datetime] of kind Utc or Local.') }
    }
    [pscustomobject]@{
        Check = $null
        Value = [pscustomobject]@{
            SourceId = $source; Item = $item; TargetId = $target; TargetVm = $vm; RestoreAs = $restoreAs; FilesPath = $filesPath
            TdeCertificateAvailable = $tdeAvailable; TimeoutMinutes = $timeout; At = $at; TwinSubscription = $twinSubscription; TwinGroup = $twinGroup
        }
    }
}

function Read-SqlVmSource {
    <#
    .SYNOPSIS
        The six reads of a run, one after the other and the first failure ends them: the vault, the protected item, the source VM that the item names, the target
        VM, the protection containers of the vault (registered machines) and the recovery points of the item. A failure is the check that it means (see
        ConvertTo-SqlVmReadCheck). Every read is a GET.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][pscustomobject]$Option)

    $backup = Get-DataRestoreApiVersion -Service 'sql-vm-restore'
    $vaultVersion = Get-DataRestoreApiVersion -Service 'sql-vm-vault'
    $compute = Get-DataRestoreApiVersion -Service 'compute'
    $operatorRole = 'the Backup Operator role on the vault'

    $vault = Invoke-SqlVmRead -Context $Context -Path $Option.Item.VaultId -ApiVersion $vaultVersion -What 'the vault' -Missing 'customer-config' -MissingSentence 'options.sourceResourceId names a vault that does not exist.' -RoleSentence $operatorRole
    if ($null -ne $vault.Check) { return [pscustomobject]@{ Check = $vault.Check; Data = $null } }
    $item = Invoke-SqlVmRead -Context $Context -Path $Option.SourceId -ApiVersion $backup -What 'the protected item' -Missing 'customer-config' -MissingSentence 'options.sourceResourceId names no protected item in the vault.' -RoleSentence $operatorRole
    if ($null -ne $item.Check) { return [pscustomobject]@{ Check = $item.Check; Data = $null } }

    $sourceVmId = Get-SqlVmPath -InputObject $item.Body -Path @('properties', 'sourceResourceId')
    $sourceVm = ConvertFrom-SqlVmVirtualMachineId -ResourceId $sourceVmId
    if ($null -eq $sourceVm) {
        return [pscustomobject]@{ Check = (New-SqlVmCheck -Id 'customer-config' -State 'unavailable' -Reason 'The protected item of options.sourceResourceId names no source VM (properties.sourceResourceId) that this provider can read.'); Data = $null }
    }
    $source = Invoke-SqlVmRead -Context $Context -Path ([string]$sourceVmId) -ApiVersion $compute -What 'the source VM' -Missing 'customer-config' -MissingSentence 'options.sourceResourceId names a protected item whose source VM does not exist.' -RoleSentence 'the Contributor role on the source VM'
    if ($null -ne $source.Check) { return [pscustomobject]@{ Check = $source.Check; Data = $null } }
    $target = Invoke-SqlVmRead -Context $Context -Path $Option.TargetId -ApiVersion $compute -What 'the target VM' -Missing 'target-registration' -MissingSentence 'options.targetVmId names no virtual machine that exists.' -RoleSentence 'the Contributor role on the target VM'
    if ($null -ne $target.Check) { return [pscustomobject]@{ Check = $target.Check; Data = $null } }
    $containers = Invoke-SqlVmRead -Context $Context -Path ($Option.Item.VaultId + '/backupProtectionContainers') -ApiVersion $backup -What 'the protection containers of the vault' -Missing 'engine-error' -MissingSentence 'The protection containers of the vault cannot be listed.' -RoleSentence $operatorRole -List -UriParameter @{ '$filter' = "backupManagementType eq 'AzureWorkload'" }
    if ($null -ne $containers.Check) { return [pscustomobject]@{ Check = $containers.Check; Data = $null } }
    $points = Invoke-SqlVmRead -Context $Context -Path ($Option.SourceId + '/recoveryPoints') -ApiVersion $backup -What 'the recovery points of the item' -Missing 'customer-config' -MissingSentence 'options.sourceResourceId names an item that has no recovery points to list.' -RoleSentence $operatorRole -List
    if ($null -ne $points.Check) { return [pscustomobject]@{ Check = $points.Check; Data = $null } }

    [pscustomobject]@{
        Check = $null
        Data  = [pscustomobject]@{
            Vault = $vault.Body; Item = $item.Body; SourceVm = $source.Body; SourceVmId = [string]$sourceVmId; TargetVm = $target.Body
            Containers = @($containers.Body); Points = @($points.Body)
        }
    }
}

function Find-SqlVmContainer {
    <#
    .SYNOPSIS
        The container of the vault that is the registration of a VM: its sourceResourceId is the id of the VM (without regard to letter case, never by the name of the
        container) and its registrationStatus is exactly Registered. $null when the VM is not registered with the vault.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()][object[]]$Container, [Parameter(Mandatory)][string]$VmId)

    foreach ($candidate in @($Container | Where-Object { $null -ne $_ })) {
        $properties = Get-SqlVmMember -InputObject $candidate -Name 'properties'
        $registered = Get-SqlVmMember -InputObject $properties -Name 'sourceResourceId'
        $status = Get-SqlVmMember -InputObject $properties -Name 'registrationStatus'
        if ($registered -is [string] -and [string]::Equals($registered, $VmId, [System.StringComparison]::OrdinalIgnoreCase) -and $status -is [string] -and [string]::Equals($status, 'Registered', [System.StringComparison]::Ordinal)) { return $candidate }
    }
    $null
}

function Get-SqlVmOsCheck {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Option, [Parameter(Mandatory)][pscustomobject]$Data)

    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($pair in @(@('source', $Data.SourceVm, (ConvertFrom-SqlVmVirtualMachineId -ResourceId $Data.SourceVmId).Name), @('target', $Data.TargetVm, $Option.TargetVm.Name))) {
        $osType = Get-SqlVmPath -InputObject $pair[1] -Path @('properties', 'storageProfile', 'osDisk', 'osType')
        if (-not ($osType -is [string] -and [string]::Equals($osType, 'Windows', [System.StringComparison]::Ordinal))) { $names.Add(("the {0} VM '{1}'" -f $pair[0], $pair[2])) }
    }
    if ($names.Count -eq 0) { return (New-SqlVmCheck -Id 'os' -State 'pass') }
    New-SqlVmCheck -Id 'os' -State 'unavailable' -Reason ('{0} is not a Windows machine, or its operating system cannot be read: Azure Backup for SQL Server in Azure VMs supports Windows only.' -f ($names -join ' and '))
}

function Get-SqlVmClosedToken {
    <#
    .SYNOPSIS
        A word that the core of the stage-module framework answered with, kept only when it is a closed token (lower-case letters, digits and dashes, 64 at most): check-error otherwise. The
        match is case-sensitive, as every token filter of the program is.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    if ([regex]::IsMatch([string]$Text, '\A[a-z0-9][a-z0-9-]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return [string]$Text }
    'check-error'
}

function Get-SqlVmCoreSentence {
    <#
    .SYNOPSIS
        The sentence of a check that Test-RestorePreflight answered with a token: the token stays in it, the values of the run do not.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Id, [AllowNull()][string]$Token)

    $shown = Get-SqlVmClosedToken -Text $Token
    switch ($Id) {
        'target-group' { return ('The twin group of this run cannot be the restore target ({0}): it has to be an existing group that is not the source CELL group, the production group or the group of the vault.' -f $shown) }
        'private-endpoint' {
            if ($shown -in @('no-private-endpoint', 'private-endpoint-not-approved')) { return ('The vault is closed to the public network and has no approved private endpoint, so the twin cannot reach it ({0}).' -f $shown) }
            return ('The private endpoint of the vault could not be checked ({0}).' -f $shown)
        }
        'private-dns' {
            if ($shown -like 'zone-*' -or $shown -in @('backup-zone-ambiguous', 'twin-network-unknown', 'twin-group-unknown')) { return ('The twin does not resolve the private DNS zones of the vault ({0}): link the private DNS zones of the vault to the twin network beforehand.' -f $shown) }
            return ('The private DNS zones of the vault could not be checked ({0}).' -f $shown)
        }
        'key-access' { return ('The key of the database is not at hand ({0}): options.tdeCertificateAvailable has to be true for a restore as a database.' -f $shown) }
        default { return ('The check {0} could not be completed ({1}).' -f $Id, $shown) }
    }
}

function Get-SqlVmCheckList {
    <#
    .SYNOPSIS
        The ten checks of the descriptor, in its order, after the reads. The core ids go through Test-RestorePreflight once (role three times, one for each scope that a
        role covers); the others (target-registration, csr-constraint, os and retention) are read from what the six reads returned. A core check that ran into the deadline
        turns the whole list into the one check timeout.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Option,
        [Parameter(Mandatory)][pscustomobject]$Data,
        [Parameter(Mandatory)][pscustomobject]$Decision,
        [Parameter(Mandatory)][pscustomobject]$Selection
    )

    $ordinal = [System.StringComparison]::Ordinal
    $setting = Get-SqlVmSetting
    $vaultId = $Option.Item.VaultId
    $roleRows = @(Get-SqlVmRoleTable)
    $scopeId = @{ vault = $vaultId; source = $Data.SourceVmId; twin = $Option.TargetId }
    $sourceLocation = Get-SqlVmMember -InputObject $Data.SourceVm -Name 'location'
    $targetLocation = Get-SqlVmMember -InputObject $Data.TargetVm -Name 'location'

    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $roleRows) { $entries.Add(@{ Id = 'role'; Requirement = @(@{ Scope = $scopeId[$row.Scope]; Action = [string[]]@(Get-SqlVmRoleRequirement -Scope $row.Scope) }) }) }
    $regionEntry = @{ Id = 'region' }
    if ($sourceLocation -is [string]) { $regionEntry['SourceRegion'] = $sourceLocation }
    $entries.Add($regionEntry)
    $entries.Add(@{ Id = 'target-group'; VaultId = $vaultId })
    $entries.Add(@{ Id = 'private-endpoint'; VaultId = $vaultId; Workload = $setting.PreflightWorkload })
    $entries.Add(@{ Id = 'private-dns'; VaultId = $vaultId })
    $entries.Add(@{ Id = 'key-access'; Proof = [bool]$Decision.KeyProof })
    $answers = @((Test-RestorePreflight -Context $Context -Checks $entries.ToArray()).checks)
    foreach ($answer in $answers) {
        if ([string]::Equals([string]$answer.reason, 'timeout', $ordinal)) { return (New-SqlVmCheck -Id 'timeout' -State 'unavailable' -Reason 'The deadline passed before the checks could finish.') }
    }

    $missing = [System.Collections.Generic.List[string]]::new()
    for ($index = 0; $index -lt $roleRows.Count; $index++) {
        if ([string]::Equals($answers[$index].state, 'pass', $ordinal)) { continue }
        $row = $roleRows[$index]
        if ([string]::Equals([string]$answers[$index].reason, 'action-not-granted', $ordinal)) { $missing.Add(('the {0} role on {1}' -f $row.Role, $row.Subject)) }
        else { $missing.Add(('the rights of the operator on {0} (the {1} role), which could not be read ({2})' -f $row.Subject, $row.Role, (Get-SqlVmClosedToken -Text ([string]$answers[$index].reason)))) }
    }
    if ($missing.Count -eq 0) { $role = New-SqlVmCheck -Id 'role' -State 'pass' }
    else { $role = New-SqlVmCheck -Id 'role' -State 'unavailable' -Reason ('The roles of the operator are not verified: {0}. Roles are granted by the operator and verified; Forge never grants them.' -f ($missing -join ' and ')) }

    $sourceRegion = ConvertTo-SqlVmRegion -Text $sourceLocation
    $targetRegion = ConvertTo-SqlVmRegion -Text $targetLocation
    $twinRegion = ConvertTo-SqlVmRegion -Text (Get-SqlVmPath -InputObject $Context -Path @('Twin', 'Region'))
    $coreRegion = $answers[$roleRows.Count]
    if ($null -eq $sourceRegion -or $null -eq $targetRegion) { $region = New-SqlVmCheck -Id 'region' -State 'unavailable' -Reason 'The location of the source VM or of the target VM cannot be read as a region.' }
    elseif (-not [string]::Equals($sourceRegion, $targetRegion, $ordinal)) { $region = New-SqlVmCheck -Id 'region' -State 'unavailable' -Reason ('The target VM is in {0} and the source VM in {1}: Azure Backup restores a SQL database only to a VM of the region of the source.' -f $targetRegion, $sourceRegion) }
    elseif (-not [string]::Equals($coreRegion.state, 'pass', $ordinal)) { $region = New-SqlVmCheck -Id 'region' -State 'unavailable' -Reason ('The source VM is in {0}, not in the region of the twin ({1}) ({2}): a restore stays in one region.' -f $sourceRegion, $(if ($null -ne $twinRegion) { $twinRegion } else { 'unknown' }), (Get-SqlVmClosedToken -Text ([string]$coreRegion.reason))) }
    else { $region = New-SqlVmCheck -Id 'region' -State 'pass' }

    $groupAnswer = $answers[$roleRows.Count + 1]
    $targetGroup = $(if ([string]::Equals($groupAnswer.state, 'pass', $ordinal)) { New-SqlVmCheck -Id 'target-group' -State 'pass' } else { New-SqlVmCheck -Id 'target-group' -State 'unavailable' -Reason (Get-SqlVmCoreSentence -Id 'target-group' -Token ([string]$groupAnswer.reason)) })

    $container = Find-SqlVmContainer -Container $Data.Containers -VmId $Option.TargetId
    $registration = $(if ($null -ne $container) { New-SqlVmCheck -Id 'target-registration' -State 'pass' } else {
            $notRegistered = "The target VM '{0}' is not registered with the source vault as a SQL Server host (no protection container of the AzureWorkload list names it with the status Registered): " +
            'register it with the source vault beforehand, because Forge never registers a host or changes a vault. A registration with another vault is not read by this provider.'
            New-SqlVmCheck -Id 'target-registration' -State 'unavailable' -Reason ($notRegistered -f $Option.TargetVm.Name)
        })

    $endpointAnswer = $answers[$roleRows.Count + 2]
    $endpoint = $(if ([string]::Equals($endpointAnswer.state, 'pass', $ordinal)) { New-SqlVmCheck -Id 'private-endpoint' -State 'pass' } else { New-SqlVmCheck -Id 'private-endpoint' -State 'unavailable' -Reason (Get-SqlVmCoreSentence -Id 'private-endpoint' -Token ([string]$endpointAnswer.reason)) })
    $dnsAnswer = $answers[$roleRows.Count + 3]
    $dns = $(if ([string]::Equals($dnsAnswer.state, 'pass', $ordinal)) { New-SqlVmCheck -Id 'private-dns' -State 'pass' } else { New-SqlVmCheck -Id 'private-dns' -State 'unavailable' -Reason (Get-SqlVmCoreSentence -Id 'private-dns' -Token ([string]$dnsAnswer.reason)) })

    $vaultSubscription = $Option.Item.SubscriptionId
    $csrState = Get-SqlVmPath -InputObject $Data.Vault -Path @('properties', 'restoreSettings', 'crossSubscriptionRestoreSettings', 'crossSubscriptionRestoreState')
    $crossSubscription = -not [string]::Equals($vaultSubscription, $Option.TargetVm.SubscriptionId, [System.StringComparison]::OrdinalIgnoreCase)
    if ($crossSubscription -and -not ($csrState -is [string] -and [string]::Equals($csrState, 'Enabled', $ordinal))) {
        $csr = New-SqlVmCheck -Id 'csr-constraint' -State 'unavailable' -Reason 'The twin is in another subscription than the source vault and the crossSubscriptionRestoreState of the vault is not Enabled, so the vault cannot restore into the twin: the owner of the vault has to enable cross-subscription restore (Forge never changes a vault).'
    }
    else { $csr = New-SqlVmCheck -Id 'csr-constraint' -State 'pass' }

    $keyAnswer = $answers[$roleRows.Count + 4]
    if ([string]::Equals($keyAnswer.state, 'pass', $ordinal)) { $key = New-SqlVmCheck -Id 'key-access' -State 'pass' }
    elseif ($null -ne $Decision.Check -and [string]::Equals($Decision.Check.id, 'key-access', $ordinal)) { $key = $Decision.Check }
    else { $key = New-SqlVmCheck -Id 'key-access' -State 'unavailable' -Reason (Get-SqlVmCoreSentence -Id 'key-access' -Token ([string]$keyAnswer.reason)) }

    # The ten checks, one object each, in the order of the descriptor.
    $role
    $region
    $targetGroup
    $registration
    $endpoint
    $dns
    $csr
    $key
    Get-SqlVmOsCheck -Option $Option -Data $Data
    $Selection.Check
}

function Resolve-SqlVmRestore {
    <#
    .SYNOPSIS
        Everything that is decided before a write: the options, the six reads, the mode, the point and the ten checks. Returns Checks (every check of the run, or the one
        that stopped it) and Plan ($null unless every check passed).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [AllowNull()][hashtable]$Options)

    $stop = {
        param($Check)
        [pscustomobject]@{ Checks = @($Check); Plan = $null }
    }
    $read = Read-SqlVmOption -Context $Context -Options $Options
    if ($null -ne $read.Check) { return (& $stop $read.Check) }
    $option = $read.Value
    $sourced = Read-SqlVmSource -Context $Context -Option $option
    if ($null -ne $sourced.Check) { return (& $stop $sourced.Check) }
    $data = $sourced.Data

    $extended = Get-SqlVmPath -InputObject $data.Item -Path @('properties', 'extendedInfo')
    $recoveryModel = Get-SqlVmMember -InputObject $extended -Name 'recoveryModel'
    $tde = Get-SqlVmMember -InputObject $extended -Name 'isTdeEnabled'
    $cdc = Get-SqlVmMember -InputObject $extended -Name 'isCdcEnabled'
    $arguments = @{ DatabaseName = $option.Item.Database; Tde = ($tde -is [bool] -and $tde); Cdc = ($cdc -is [bool] -and $cdc); TdeCertificateAvailable = $option.TdeCertificateAvailable }
    if ($null -ne $option.RestoreAs) { $arguments['RestoreAs'] = $option.RestoreAs }
    $decision = Resolve-SqlVmMode @arguments
    if ($null -ne $decision.Check -and [string]::Equals($decision.Check.id, 'customer-config', [System.StringComparison]::Ordinal)) { return (& $stop $decision.Check) }
    if ([string]::Equals([string]$decision.Mode, 'files', [System.StringComparison]::Ordinal) -and $null -eq $option.FilesPath) {
        return (& $stop (New-SqlVmCheck -Id 'customer-config' -State 'unavailable' -Reason 'options.filesPath is required: this database restores as files (master, a CDC database or a TDE database without its certificate), so name the absolute Windows path on the target VM that receives them.'))
    }
    $selection = Select-SqlVmRestorePoint -Point $data.Points -At $option.At -RecoveryModel ([string]$recoveryModel) -ItemId $option.SourceId
    $checks = @(Get-SqlVmCheckList -Context $Context -Option $option -Data $data -Decision $decision -Selection $selection)
    if (@($checks | Where-Object { [string]::Equals($_.state, 'unavailable', [System.StringComparison]::Ordinal) }).Count -gt 0) { return [pscustomobject]@{ Checks = $checks; Plan = $null } }

    $container = Find-SqlVmContainer -Container $data.Containers -VmId $option.TargetId
    $containerId = Get-SqlVmMember -InputObject $container -Name 'id'
    if ($containerId -isnot [string] -or $containerId.Length -eq 0) { $containerId = '{0}/backupFabrics/Azure/protectionContainers/{1}' -f $option.Item.VaultId, (Get-SqlVmMember -InputObject $container -Name 'name') }
    $plan = [pscustomobject]@{
        Option = $option; Data = $data; Decision = $decision; Selection = $selection; Mode = $decision.Mode; TargetContainerId = [string]$containerId
        DatabaseName = (Get-SqlVmDatabaseName -SourceName $option.Item.Database -RunId ([string]$Context.RunId))
    }
    [pscustomobject]@{ Checks = $checks; Plan = $plan }
}

# ---- the result ----

function New-SqlVmRecoveryPoint {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Selection)

    if ([string]::Equals($Selection.Kind, 'log-chain', [System.StringComparison]::Ordinal)) { $tier = [pscustomobject]@{ Tier = 'pitr'; TierNative = $null } }
    else { $tier = Get-SqlVmTier -Point $Selection.PointObject }
    $point = [ordered]@{ id = $Selection.PointId; createdAt = (Format-SqlVmInstant -Value $Selection.CreatedAt); tier = $tier.Tier }
    if ($null -ne $tier.TierNative) { $point['tierNative'] = $tier.TierNative }
    $point['consistency'] = 'unknown'
    $point['source'] = (Get-SqlVmSetting).RecoverySource
    [pscustomobject]$point
}

function New-SqlVmPointFinding {
    <#
    .SYNOPSIS
        The one advisory finding of a restore: the type of the recovery point that it read. A number goes in the title, never in a new member.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Selection,
        [AllowNull()][Nullable[datetime]]$At,
        [Parameter(Mandatory)][string]$VmId
    )

    $time = Format-SqlVmInstant -Value $Selection.CreatedAt
    switch ($Selection.Kind) {
        'log-chain' { $title = 'Restored through the log chain to the point in time {0}.' -f $time }
        'earlier-point' { $title = 'Restored from the {0} recovery point of {1}, the nearest at or before the requested time {2} (the log chain was not used).' -f $Selection.PointType, $time, (Format-SqlVmInstant -Value ([datetime]$At)) }
        default { $title = 'Restored from the {0} recovery point of {1}, the newest full or differential point.' -f $Selection.PointType, $time }
    }
    [pscustomobject][ordered]@{ id = 'sql-vm-restore-point-type'; severity = 'info'; category = 'advisory'; title = $title; resourceRef = $VmId }
}

function New-SqlVmWarningsFinding {
    <#
    .SYNOPSIS
        The one finding of a restore job that ended as CompletedWithWarnings (the reading of the azure-backup-restore providers, in both vault-job providers): the restore is reported as
        completed, and the finding says that the warnings are in the job of the vault. It names no value of the service.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$VmId)

    [pscustomobject][ordered]@{
        id = 'sql-vm-job-completed-with-warnings'; severity = 'medium'; category = 'recovery'
        title = 'The restore job of the vault ended as CompletedWithWarnings: the restore is reported as completed and the restored database or files are listed, and the warnings are in the job of the vault, so read them before the data is trusted.'
        resourceRef = $VmId
    }
}

function New-SqlVmCleanupFinding {
    <#
    .SYNOPSIS
        A recovery finding of severity high for an entry of failed[] of the executor, so that a leftover is never silent. Only closed tokens are copied.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Entry, [Parameter(Mandatory)][int]$Index, [Parameter(Mandatory)][string]$VmId)

    $token = {
        param($Value)
        $text = [string]$Value
        if ([regex]::IsMatch($text, '\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $text } else { 'unknown' }
    }
    $kind = & $token (Get-SqlVmMember -InputObject $Entry -Name 'kind')
    $reason = & $token (Get-SqlVmMember -InputObject $Entry -Name 'reason')
    $detail = Get-SqlVmMember -InputObject $Entry -Name 'detail'
    $why = $(if ($null -ne $detail) { '{0}: {1}' -f $reason, (& $token $detail) } else { $reason })
    [pscustomobject][ordered]@{
        id = ('sql-vm-restore-cleanup-failed-{0}' -f $Index); severity = 'high'; category = 'recovery'
        title = ('The cleanup of the ref of the kind {0} did not succeed ({1}): the restored database or files stay on the twin VM until the twin is removed.' -f $kind, $why); resourceRef = $VmId
    }
}

function New-SqlVmResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check,
        [AllowNull()][object]$RecoveryPoint,
        [AllowNull()][object]$RequestedAt,
        [AllowNull()][object]$JobStartedAt,
        [AllowNull()][object]$JobCompletedAt,
        [AllowNull()][object]$DataReadyAt,
        [AllowNull()][AllowEmptyCollection()][object[]]$RestoredRef,
        [AllowNull()][AllowEmptyCollection()][object[]]$CleanupRef,
        [AllowNull()][object]$Failure,
        [AllowNull()][AllowEmptyCollection()][object[]]$Finding
    )

    $setting = Get-SqlVmSetting
    $result = [ordered]@{
        provider       = [pscustomobject][ordered]@{ id = $setting.ProviderId; version = $setting.ProviderVersion; kind = $setting.ProviderKind }
        recoveryPoint  = $RecoveryPoint
        requestedAt    = $RequestedAt
        jobStartedAt   = $JobStartedAt
        jobCompletedAt = $JobCompletedAt
        dataReadyAt    = $DataReadyAt
        restoredRefs   = [object[]]@($RestoredRef | Where-Object { $null -ne $_ })
        cleanupRefs    = [object[]]@($CleanupRef | Where-Object { $null -ne $_ })
    }
    if ($null -ne $Failure) { $result['failure'] = $Failure }
    $findings = [object[]]@($Finding | Where-Object { $null -ne $_ })
    if ($findings.Count -gt 0) { $result['findings'] = $findings }
    $result['preflight'] = [pscustomobject]@{ checks = [object[]]@($Check | Where-Object { $null -ne $_ }) }
    $result['cost'] = [pscustomobject]@{}
    [pscustomobject]$result
}

function Find-SqlVmRestoreJob {
    <#
    .SYNOPSIS
        The restore job that the trigger started, found by listing the jobs of the vault a bounded number of times: the job appears a few seconds after
        the trigger. Returns Job and Reason (none, ambiguous or timeout).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$VaultId,
        [Parameter(Mandatory)][datetime]$RequestedAt,
        [Parameter(Mandatory)][string]$SourceName,
        [Parameter(Mandatory)][datetime]$DeadlineUtc
    )

    $setting = Get-SqlVmSetting
    $backup = Get-DataRestoreApiVersion -Service 'sql-vm-restore'
    $pick = [pscustomobject]@{ Job = $null; Reason = 'none' }
    for ($attempt = 1; $attempt -le $setting.JobLookupAttempts; $attempt++) {
        if ([datetime]::UtcNow -ge $DeadlineUtc) { return [pscustomobject]@{ Job = $null; Reason = 'timeout' } }
        $jobs = Read-SqlVmList -Context $Context -Path ($VaultId + '/backupJobs') -ApiVersion $backup -UriParameter @{ '$filter' = "operation eq 'Restore' and backupManagementType eq 'AzureWorkload'" }
        $pick = Select-SqlVmRestoreJob -Job $jobs -RequestedAt $RequestedAt -SourceName $SourceName
        if ($null -ne $pick.Job -or [string]::Equals($pick.Reason, 'ambiguous', [System.StringComparison]::Ordinal)) { return $pick }
        if ($attempt -lt $setting.JobLookupAttempts) { Start-Sleep -Seconds $setting.JobLookupPauseSeconds }
    }
    $pick
}

function ConvertTo-SqlVmFailure {
    <#
    .SYNOPSIS
        The failure {reason, detail} of an error that stopped a run after its checks passed: timeout for a deadline, role for a refusal of the vault, engine-error for
        anything else. The detail names the phase, the status and the service code (a closed token) and never a message.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord, [Parameter(Mandatory)][string]$Phase)

    $exception = $ErrorRecord.Exception
    $invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    if ($exception -is [ScanDeadlineExceeded]) {
        return [pscustomobject]@{ reason = 'timeout'; detail = ('The deadline passed during {0}; a running restore job is never cancelled.' -f $Phase) }
    }
    if ($exception -is [ScanAzRestFailed]) {
        $status = [string]$exception.StatusCode
        $statusText = $(if ([regex]::IsMatch($status, '\A[0-9]{3}\z', $invariant)) { $status } else { 'unknown' })
        if ([string]::Equals($statusText, '403', [System.StringComparison]::Ordinal)) {
            return [pscustomobject]@{ reason = 'role'; detail = ('The vault refused {0}: the operator lacks the Backup Operator role on the vault (status 403).' -f $Phase) }
        }
        $code = [string]$exception.ServiceErrorCode
        $codeText = $(if ([regex]::IsMatch($code, '\A[A-Za-z0-9_.-]{1,64}\z', $invariant)) { $code } else { 'none' })
        return [pscustomobject]@{ reason = 'engine-error'; detail = ('The service refused {0}: status {1}, service code {2}.' -f $Phase, $statusText, $codeText) }
    }
    if ($exception -is [System.InvalidOperationException] -and $exception.Message.StartsWith('SqlVmList: ', [System.StringComparison]::Ordinal)) {
        return [pscustomobject]@{ reason = 'engine-error'; detail = ('The list read during {0} was not complete: {1}' -f $Phase, $exception.Message.Substring('SqlVmList: '.Length)) }
    }
    [pscustomobject]@{ reason = 'engine-error'; detail = ('The provider stopped on an unexpected error of the type {0} during {1}; its message is not copied.' -f $exception.GetType().Name, $Phase) }
}

# ---- the restore lease: one record of the restore request, so that a second call for one run does not send it again ----

function Save-SqlVmLease {
    <#
    .SYNOPSIS
        Writes the lease of this restore through the module of the azure-backup-restore providers: the state, the instant of the request, the vault and, when it is known, the name of the job. The lease is
        a file of the artifacts folder of the run; a context that has none writes nothing, and the call runs as it did before the lease.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Key,
        [Parameter(Mandatory)][string]$VaultId,
        [Parameter(Mandatory)][string]$State,
        [Parameter(Mandatory)][datetime]$RequestedAt,
        [string]$JobId
    )

    $argument = @{ Context = $Context; Provider = (Get-SqlVmSetting).ProviderId; Key = $Key; State = $State; RequestedAt = $RequestedAt; VaultId = $VaultId }
    if (-not [string]::IsNullOrEmpty($JobId)) { $argument['JobId'] = $JobId }
    [void](Set-RestoreLease @argument)
}

function Get-SqlVmLeaseDecision {
    <#
    .SYNOPSIS
        What the lease of this restore says that a call does: first (no lease, an abandoned one or one of another vault: the request is sent), unknown (requested: a request of this run was sent
        and its job is not known, so the job is looked for and no request is sent) or resume (accepted or completed: the job is known, and the call goes on from it with no request).
        Returns {Mode, Lease}.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Key, [Parameter(Mandatory)][string]$VaultId)

    $first = [pscustomobject]@{ Mode = 'first'; Lease = $null }
    $lease = Get-RestoreLease -Context $Context -Provider (Get-SqlVmSetting).ProviderId -Key $Key
    if ($null -eq $lease -or [string]::Equals($lease.State, 'abandoned', [System.StringComparison]::Ordinal)) { return $first }
    if ($null -ne $lease.VaultId -and -not [string]::Equals($lease.VaultId, $VaultId, [System.StringComparison]::OrdinalIgnoreCase)) { return $first }
    if ([string]::Equals($lease.State, 'requested', [System.StringComparison]::Ordinal) -or $null -eq $lease.JobId) { return [pscustomobject]@{ Mode = 'unknown'; Lease = $lease } }
    [pscustomobject]@{ Mode = 'resume'; Lease = $lease }
}

# ---- the run ----

$setting = Get-SqlVmSetting
$ordinal = [System.StringComparison]::Ordinal
$completed = $false
$failure = $null
$checks = @()
$plan = $null
$point = $null
$finding = $null
$phase = 'the reads of the run'
$requestedAt = $null
$jobStartedAt = $null
$jobCompletedAt = $null
$cleanup = $null
$cleanupError = $false

try {
    Assert-NotSourceCellRg -TwinRg ([string]$Context.Twin.ResourceGroup) -SourceCellRg ([string]$Context.SourceCellRg)
    $resolved = Resolve-SqlVmRestore -Context $Context -Options $Options
    $checks = @($resolved.Checks)
    if ($Preflight) {
        $completed = $true
        return [pscustomobject]@{ checks = $checks }
    }
    if ($null -eq $resolved.Plan) {
        $completed = $true
        return (New-SqlVmResult -Check $checks -RecoveryPoint $null -RequestedAt $null -JobStartedAt $null -JobCompletedAt $null -DataReadyAt $null -RestoredRef @() -CleanupRef @() -Failure $null -Finding @())
    }

    $plan = $resolved.Plan
    $option = $plan.Option
    $vmId = $option.TargetId
    $isDatabase = [string]::Equals($plan.Mode, 'database', $ordinal)
    $point = New-SqlVmRecoveryPoint -Selection $plan.Selection
    $finding = New-SqlVmPointFinding -Selection $plan.Selection -At $option.At -VmId $vmId
    $backup = Get-DataRestoreApiVersion -Service 'sql-vm-restore'
    $restoreUri = '{0}/recoveryPoints/{1}/restore' -f $option.SourceId, $plan.Selection.PointName
    # -WhatIf reads, asks, and writes nothing: no ref and no request.
    if (-not $PSCmdlet.ShouldProcess($restoreUri, 'POST the restore request of the protected database to the twin VM')) {
        $completed = $true
        return (New-SqlVmResult -Check $checks -RecoveryPoint $point -RequestedAt $null -JobStartedAt $null -JobCompletedAt $null -DataReadyAt $null -RestoredRef @() -CleanupRef @() -Failure $null -Finding @())
    }

    $contextDeadline = Get-SqlVmMember -InputObject $Context -Name 'DeadlineUtc'
    if ($contextDeadline -isnot [datetime]) { $contextDeadline = $null }
    $deadline = Get-SqlVmDeadline -ContextDeadline $contextDeadline -TimeoutMinutes $option.TimeoutMinutes -Now ([datetime]::UtcNow)

    # The ref is recorded before the request, so that it exists even when the request times out. A ref of this run that holds the name or the path of this run is
    # the ref of an earlier call of the same context and is reused; no second ref is ever added.
    $proofKey = $(if ($isDatabase) { 'databaseName' } else { 'path' })
    $proofValue = $(if ($isDatabase) { $plan.DatabaseName } else { $option.FilesPath })
    $ref = $null
    foreach ($candidate in @($Context.Restore.CleanupRefs | Where-Object { $null -ne $_ })) {
        $sameKind = [string]::Equals([string](Get-SqlVmMember -InputObject $candidate -Name 'kind'), 'sql-vm-database', $ordinal)
        $sameVm = [string]::Equals([string](Get-SqlVmMember -InputObject $candidate -Name 'resourceId'), $vmId, [System.StringComparison]::OrdinalIgnoreCase)
        $sameRun = [string]::Equals([string](Get-SqlVmMember -InputObject $candidate -Name 'createdByRunId'), [string]$Context.RunId, $ordinal)
        $sameProof = [string]::Equals([string](Get-SqlVmMember -InputObject $candidate -Name $proofKey), [string]$proofValue, $ordinal)
        if ($sameKind -and $sameVm -and $sameRun -and $sameProof) {
            $ref = $candidate
            break
        }
    }
    if ($null -eq $ref) { $ref = Add-RestoreCleanupRef -Context $Context -Kind 'sql-vm-database' -ResourceId $vmId -Proof @{ $proofKey = $proofValue } }

    $jobName = $null
    $known = Get-SqlVmMember -InputObject $ref -Name 'jobId'
    if ($known -is [string] -and [regex]::IsMatch($known, '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $jobName = $known }
    # The lease: what an earlier call for this run did with the request, read from the artifacts folder of the run. A context that has none has no lease and the call
    # runs as it did before. At is the instant of the request that the lease holds, or of the one that this call sends; Failure is the type of an error of a write after the request, which never
    # hides the result.
    $lease = @{ Key = ('{0}|{1}' -f $vmId, $proofValue); VaultId = $option.Item.VaultId; At = $null; Failure = $null }
    $decision = Get-SqlVmLeaseDecision -Context $Context -Key $lease.Key -VaultId $lease.VaultId
    $adoptedRequest = ($null -ne $jobName -or -not [string]::Equals($decision.Mode, 'first', $ordinal))
    $hasAdopted = $null -ne (Get-SqlVmMember -InputObject $ref -Name 'adopted')
    if ($adoptedRequest -or $hasAdopted) {
        if ($ref -is [System.Collections.IDictionary]) { $ref['adopted'] = [bool]$adoptedRequest }
        else { Add-Member -InputObject $ref -NotePropertyName 'adopted' -NotePropertyValue ([bool]$adoptedRequest) -Force }
    }
    if ($null -ne $decision.Lease) {
        $lease.At = $decision.Lease.RequestedAt
        $requestedAt = Format-SqlVmInstant -Value $lease.At
        if ($null -eq $jobName -and [string]::Equals($decision.Mode, 'resume', $ordinal)) { $jobName = [string]$decision.Lease.JobId }
    }
    if ($null -eq $jobName) {
        if ([string]::Equals($decision.Mode, 'first', $ordinal)) {
            $phase = 'the restore request'
            $pointInTime = $(if ([string]::Equals($plan.Selection.Kind, 'log-chain', $ordinal)) { $plan.Selection.CreatedAt } else { $null })
            $body = New-SqlVmRestoreBody -Mode $plan.Mode -SourceVmId $plan.Data.SourceVmId -ContainerId $plan.TargetContainerId -Instance $option.Item.Instance -DatabaseName $plan.DatabaseName -FilesPath ([string]$option.FilesPath) -PointInTime $pointInTime
            $requested = [datetime]::UtcNow
            $lease.At = $requested
            # The lease is written just before the request, so that a call that is repeated for this run finds it; a lease that cannot be written stops the call here, with nothing sent. A refusal that
            # proves the service did not take the request frees the lease for a new one; any other failure leaves it requested, and the next call looks for the job.
            Save-SqlVmLease -Context $Context -Key $lease.Key -VaultId $lease.VaultId -State 'requested' -RequestedAt $requested
            try { $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $restoreUri, $backup) -Method POST -Body $body }
            catch {
                $refusal = $_
                if (Test-RestoreRequestRefused -ErrorRecord $refusal) {
                    try { Save-SqlVmLease -Context $Context -Key $lease.Key -VaultId $lease.VaultId -State 'abandoned' -RequestedAt $requested }
                    catch { $lease.Failure = $_.Exception.GetType().Name }
                }
                throw $refusal
            }
            $requestedAt = Format-SqlVmInstant -Value $requested
        }
        $phase = 'the lookup of the restore job'
        $pick = Find-SqlVmRestoreJob -Context $Context -VaultId $option.Item.VaultId -RequestedAt $lease.At -SourceName $option.Item.Database -DeadlineUtc $deadline
        if ($null -ne $pick.Job) {
            $jobName = [string](Get-SqlVmMember -InputObject $pick.Job -Name 'name')
            try { Save-SqlVmLease -Context $Context -Key $lease.Key -VaultId $lease.VaultId -State 'accepted' -RequestedAt $lease.At -JobId $jobName }
            catch { $lease.Failure = $_.Exception.GetType().Name }
            $startedAt = ConvertTo-SqlVmInstant -Value (Get-SqlVmPath -InputObject $pick.Job -Path @('properties', 'startTime')) -AssumeUtc
            if ($null -ne $startedAt) { $jobStartedAt = Format-SqlVmInstant -Value $startedAt }
        }
        elseif ([string]::Equals($pick.Reason, 'timeout', $ordinal)) { $failure = [pscustomobject]@{ reason = 'timeout'; detail = 'The deadline passed while the restore job was looked for; a running restore job is never cancelled.' } }
        elseif ([string]::Equals($pick.Reason, 'ambiguous', $ordinal)) { $failure = [pscustomobject]@{ reason = 'engine-error'; detail = 'More than one restore job of the vault could be the one that the request started, so none is followed.' } }
        else { $failure = [pscustomobject]@{ reason = 'engine-error'; detail = ('No restore job of the vault that started at or after the request was found in {0} reads.' -f $setting.JobLookupAttempts) } }
    }
    # The job goes into the proof of the ref when it is not there yet, so that a call that is repeated with this context follows it (a call on a new context takes it from the lease).
    if ($null -ne $jobName -and -not [string]::Equals([string]$known, $jobName, $ordinal)) { $null = Set-RestoreCleanupProof -Context $Context -Kind 'sql-vm-database' -ResourceId $vmId -Proof @{ jobId = $jobName } }

    if ($null -eq $failure) {
        $phase = 'the wait for the restore job'
        # Only InProgress and Cancelling are not the end of a job: any other word ends the wait, and only Completed and CompletedWithWarnings are a success (the second adds one finding).
        $isTerminal = {
            param($Job)
            $properties = $Job.PSObject.Properties['properties']
            if ($null -eq $properties -or $null -eq $properties.Value) { return $true }
            $status = $properties.Value.PSObject.Properties['status']
            if ($null -eq $status) { return $true }
            -not ($status.Value -is [string] -and ($status.Value -ceq 'InProgress' -or $status.Value -ceq 'Cancelling'))
        }
        $wait = Wait-DataRestoreResource -ResourceId ('{0}/backupJobs/{1}' -f $option.Item.VaultId, $jobName) -ApiVersion $backup -ReadyWhen $isTerminal -DeadlineUtc $deadline -PollSeconds $setting.PollSeconds
        $jobProperties = Get-SqlVmPath -InputObject $wait.resource -Path @('properties')
        $startedAt = ConvertTo-SqlVmInstant -Value (Get-SqlVmMember -InputObject $jobProperties -Name 'startTime') -AssumeUtc
        if ($null -ne $startedAt) { $jobStartedAt = Format-SqlVmInstant -Value $startedAt }
        $endedAt = ConvertTo-SqlVmInstant -Value (Get-SqlVmMember -InputObject $jobProperties -Name 'endTime') -AssumeUtc
        if ([string]::Equals($wait.state, 'ready', $ordinal)) {
            if ($null -ne $endedAt) { $jobCompletedAt = Format-SqlVmInstant -Value $endedAt }
            $status = [string](Get-SqlVmMember -InputObject $jobProperties -Name 'status')
            $withWarnings = [string]::Equals($status, 'CompletedWithWarnings', $ordinal)
            if ($withWarnings -or [string]::Equals($status, 'Completed', $ordinal)) {
                $dataReadyAt = Format-SqlVmInstant -Value ([datetime]::UtcNow)
                if ($isDatabase) { $restored = [pscustomobject][ordered]@{ kind = 'sql-database'; shape = 'database'; resourceId = $vmId; container = $plan.DatabaseName; restorePointId = $point.id; sourceVaultId = $option.Item.VaultId } }
                else { $restored = [pscustomobject][ordered]@{ kind = 'vm'; shape = 'files'; resourceId = $vmId; prefix = $option.FilesPath; restorePointId = $point.id; sourceVaultId = $option.Item.VaultId } }
                if ($null -ne $lease.At) {
                    try { Save-SqlVmLease -Context $Context -Key $lease.Key -VaultId $lease.VaultId -State 'completed' -RequestedAt $lease.At -JobId $jobName }
                    catch { $lease.Failure = $_.Exception.GetType().Name }
                }
                $completed = $true
                $resultFindings = @($finding)
                if ($withWarnings) { $resultFindings += New-SqlVmWarningsFinding -VmId $vmId }
                return (New-SqlVmResult -Check $checks -RecoveryPoint $point -RequestedAt $requestedAt -JobStartedAt $jobStartedAt -JobCompletedAt $jobCompletedAt -DataReadyAt $dataReadyAt -RestoredRef @($restored) -CleanupRef @($ref) -Failure $null -Finding $resultFindings)
            }
            $shown = $(if ([regex]::IsMatch($status, '\A[A-Za-z][A-Za-z0-9]{0,40}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $status } else { 'unknown' })
            $failure = [pscustomobject]@{ reason = 'engine-error'; detail = ('The restore job ended with the status {0}, so no restored database or files are reported.' -f $shown) }
        }
        elseif ([string]::Equals($wait.state, 'timeout', $ordinal)) { $failure = [pscustomobject]@{ reason = 'timeout'; detail = 'The deadline passed while the restore job was running; a running restore job is never cancelled.' } }
        else { $failure = [pscustomobject]@{ reason = 'engine-error'; detail = ('The restore job could not be followed: {0}' -f [string]$wait.error) } }
    }
}
catch {
    $failure = ConvertTo-SqlVmFailure -ErrorRecord $_ -Phase $phase
    if ($Preflight) {
        $completed = $true
        return [pscustomobject]@{ checks = @(New-SqlVmCheck -Id $failure.reason -State 'unavailable' -Reason $failure.detail) }
    }
}
finally {
    # A call that did not complete (an error, a deadline, a failed job) hands only its current SQL VM ref to the executor, once; a completed restore hands it nothing.
    if (-not $completed) {
        $outstanding = @($Context.Restore.CleanupRefs | Where-Object { $null -ne $_ -and [string]::Equals([string](Get-SqlVmMember -InputObject $_ -Name 'kind'), 'sql-vm-database', $ordinal) -and -not [bool](Get-SqlVmMember -InputObject $_ -Name 'adopted') })
        if ($outstanding.Count -gt 0) {
            try { $cleanup = Invoke-RestoreCleanup -CleanupRefs $outstanding -Context $Context -Confirm:$false }
            catch { $cleanupError = $true }
        }
    }
}

if ($null -eq $failure) { $failure = [pscustomobject]@{ reason = 'engine-error'; detail = 'The provider ended without a result.' } }
$shownVm = $(if ($null -ne $plan) { $plan.Option.TargetId } else { 'unknown' })
$findings = [System.Collections.Generic.List[object]]::new()
if ($null -ne $finding) { $findings.Add($finding) }
$index = 0
if ($null -ne $cleanup) {
    foreach ($entry in @((Get-SqlVmMember -InputObject $cleanup -Name 'failed') | Where-Object { $null -ne $_ })) {
        $index++
        $findings.Add((New-SqlVmCleanupFinding -Entry $entry -Index $index -VmId $shownVm))
    }
}
if ($cleanupError) { $findings.Add((New-SqlVmCleanupFinding -Entry ([pscustomobject]@{ kind = 'sql-vm-database'; reason = 'cleanup-error' }) -Index ($index + 1) -VmId $shownVm)) }
# The refs so far, in reverse order of creation, whether or not the executor removed them (a second pass over a removed resource is skipped).
$left = @($Context.Restore.CleanupRefs | Where-Object { $null -ne $_ -and [string]::Equals([string](Get-SqlVmMember -InputObject $_ -Name 'kind'), 'sql-vm-database', $ordinal) })
[array]::Reverse($left)
New-SqlVmResult -Check $checks -RecoveryPoint $point -RequestedAt $requestedAt -JobStartedAt $jobStartedAt -JobCompletedAt $jobCompletedAt -DataReadyAt $null -RestoredRef @() -CleanupRef $left -Failure $failure -Finding $findings.ToArray()
