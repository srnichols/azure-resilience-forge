#Requires -Version 7.4

# Restore provider postgres-flex-restore: a point-in-time restore of an Azure Database for PostgreSQL flexible server into the twin.
# It resolves the source server, runs the pre-flight (the checks customer-config, target-group, role, region, retention and target-vnet; reads only), and, when every check
# passes, restores the source into a delegated subnet of the twin network, switches the restored server to Microsoft Entra authentication only, and reads it back.
# Forge accepts a restored server only when it is VNet-integrated into a delegated subnet of the twin: a public-access source is unavailable(target-vnet), and no
# firewall rule is read, written or deleted anywhere. Nothing that this script writes lies outside the twin group, and the source is never written.
# The whole body runs in try/catch/finally: what a call created and could not complete is removed by the finally through the cleanup executor of the stage-module framework, and the
# result is returned and never thrown. The refs of a completed restore stay in cleanupRefs for the end-of-drill cleanup of the driver; this script deletes nothing then.
# Every member of a REST body that the repository and Microsoft Learn give no source for is labelled unverified: where it is built, and a live validation would settle each one.
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
foreach ($name in 'ScanEngine.Common', 'ForgeRunTag', 'RestoreProvider', 'RestorePreflight', 'DrPipeline.Common', 'DataServiceRestore.Common') {
    Import-Module (Join-Path $PSScriptRoot '..' '..' 'lib' "$name.psm1") -ErrorAction Stop
}

$providerId = 'postgres-flex-restore'
$providerVersion = '1.0.0'
$apiService = 'postgres-flex-restore'
$flexibleKind = 'postgres-server'
$zoneKind = 'private-dns-zone'
$serverType = 'Microsoft.DBforPostgreSQL/flexibleServers'
$pointFormat = "yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'"
$invariant = [System.Globalization.CultureInfo]::InvariantCulture

# The one table of the calls of this provider: the call, the Azure action that it needs and the scope that the action is granted at (source: the server that is restored from;
# twin: the group of the twin). The role pre-flight, the identityRoles of the descriptor and the role action map are all written from it.
$callTable = @(
    [pscustomobject]@{ Call = 'read the source server and its restore window'; Action = 'Microsoft.DBforPostgreSQL/flexibleServers/read'; Scope = 'source' }
    [pscustomobject]@{ Call = 'read the tags of the twin group and of a server (the proof of a run)'; Action = 'Microsoft.Resources/tags/read'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'read the twin virtual network'; Action = 'Microsoft.Network/virtualNetworks/read'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'join the delegated subnet of the twin'; Action = 'Microsoft.Network/virtualNetworks/subnets/join/action'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'list and read the private DNS zones of the twin group'; Action = 'Microsoft.Network/privateDnsZones/read'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'write a private DNS zone'; Action = 'Microsoft.Network/privateDnsZones/write'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'delete a private DNS zone (the cleanup)'; Action = 'Microsoft.Network/privateDnsZones/delete'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'read the virtual network links of a zone'; Action = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks/read'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'write the virtual network link of a zone'; Action = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks/write'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'delete the virtual network link of a zone (the cleanup)'; Action = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks/delete'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'restore the server, replace its tags and switch its authentication (PUT and PATCH)'; Action = 'Microsoft.DBforPostgreSQL/flexibleServers/write'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'read the restored server'; Action = 'Microsoft.DBforPostgreSQL/flexibleServers/read'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'delete the restored server (the cleanup)'; Action = 'Microsoft.DBforPostgreSQL/flexibleServers/delete'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'write the Microsoft Entra administrator'; Action = 'Microsoft.DBforPostgreSQL/flexibleServers/administrators/write'; Scope = 'twin' }
    [pscustomobject]@{ Call = 'read the Microsoft Entra administrator'; Action = 'Microsoft.DBforPostgreSQL/flexibleServers/administrators/read'; Scope = 'twin' }
)

$publicSourceSentence = 'Forge accepts a restored PostgreSQL flexible server only when it is VNet-integrated into a delegated subnet of the twin. Azure restores a public-access PostgreSQL flexible server only as a public-access server, so this source cannot be restored private; move the production servers to private access (VNet integration), which Forge never does itself.'
$plannedCall = @(
    'Would create a tagged private DNS zone and its virtual network link in the twin group, unless the group holds a zone that is linked to the twin network.'
    'Would restore the source server to a new server in the twin group, into the delegated subnet of the twin network.'
    'Would switch the restored server to Microsoft Entra authentication only and make the resolved principal its administrator.'
    'Would read the restored server back and check that it is private, tagged for the run and without password authentication.'
)

function Get-PostgresMember {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [ValueType]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-PostgresPath {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string[]]$Path)

    $node = $InputObject
    foreach ($step in $Path) {
        $node = Get-PostgresMember -InputObject $node -Name $step
        if ($null -eq $node) { return $null }
    }
    , $node
}

function Get-PostgresMemberName {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$InputObject)

    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [ValueType]) { return }
    if ($InputObject -is [System.Collections.IDictionary]) { foreach ($key in @($InputObject.Keys)) { [string]$key }; return }
    foreach ($property in $InputObject.PSObject.Properties) { $property.Name }
}

function ConvertFrom-PostgresInstant {
    [CmdletBinding()]
    [OutputType([datetime])]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        return $Value.ToUniversalTime()
    }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    if ($Value -isnot [string]) { return $null }
    $shape = '^(?<stem>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.(?<fraction>[0-9]{1,9}))?(?<zone>Z|[+-][0-9]{2}:[0-9]{2})\z'
    $match = [regex]::Match($Value, $shape, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    if (-not $match.Success) { return $null }
    $fraction = $match.Groups['fraction'].Value
    if ($fraction.Length -gt 7) { $fraction = $fraction.Substring(0, 7) }
    $text = $match.Groups['stem'].Value + $(if ($fraction.Length -gt 0) { '.' + $fraction } else { '' }) + $match.Groups['zone'].Value
    $parsed = [datetimeoffset]::MinValue
    if (-not [datetimeoffset]::TryParse($text, $invariant, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $null }
    $parsed.UtcDateTime
}

function Format-PostgresInstant {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Value)

    $Value.ToUniversalTime().ToString($pointFormat, $invariant)
}

function Test-PostgresNumber {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][double]$Minimum, [Parameter(Mandatory)][double]$Maximum)

    if ($Value -isnot [int] -and $Value -isnot [long] -and $Value -isnot [double]) { return $false }
    $number = [double]$Value
    -not [double]::IsNaN($number) -and $number -ge $Minimum -and $number -le $Maximum
}

function New-PostgresCheck {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][ValidateSet('pass', 'unavailable')][string]$State,
        [AllowNull()][string]$Reason = $null
    )

    [pscustomobject][ordered]@{ id = $Id; state = $State; reason = $(if ($State -ceq 'pass') { $null } else { $Reason }) }
}

function ConvertTo-PostgresCheck {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Check)

    $state = [string](Get-PostgresMember -InputObject $Check -Name 'state')
    if ($state -ceq 'pass') { return (New-PostgresCheck -Id ([string](Get-PostgresMember -InputObject $Check -Name 'id')) -State 'pass') }
    $reason = [string](Get-PostgresMember -InputObject $Check -Name 'reason')
    if ([string]::IsNullOrEmpty($reason)) { $reason = 'unspecified' }
    New-PostgresCheck -Id ([string](Get-PostgresMember -InputObject $Check -Name 'id')) -State 'unavailable' -Reason $reason
}

function Set-PostgresCheck {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It changes a list in memory.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.Generic.List[object]]$Checks, [Parameter(Mandatory)][pscustomobject]$Check)

    for ($index = 0; $index -lt $Checks.Count; $index++) {
        if ([string]::Equals($Checks[$index].id, $Check.id, [System.StringComparison]::Ordinal)) { $Checks[$index] = $Check; return }
    }
    $Checks.Add($Check)
}

function Get-PostgresSetting {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Options)

    $setting = [pscustomobject]@{ Reason = $null; PollSeconds = 30.0; TimeoutMinutes = 360.0; Zone = $null; SourceOption = @{}; AdminOption = @{}; NetworkOption = @{} }
    if ($Options.ContainsKey('sourceResourceId')) { $setting.SourceOption['sourceResourceId'] = $Options['sourceResourceId'] }
    if ($Options.ContainsKey('adminObjectId')) { $setting.AdminOption['adminObjectId'] = $Options['adminObjectId'] }
    if ($Options.ContainsKey('pollSeconds')) {
        if (-not (Test-PostgresNumber -Value $Options['pollSeconds'] -Minimum 0 -Maximum 3600)) { $setting.Reason = 'options.pollSeconds must be a number from 0 to 3600.'; return $setting }
        $setting.PollSeconds = [double]$Options['pollSeconds']
    }
    if ($Options.ContainsKey('timeoutMinutes')) {
        # The range is open at 0: the smallest number above 0 is the minimum.
        if (-not (Test-PostgresNumber -Value $Options['timeoutMinutes'] -Minimum ([double]::Epsilon) -Maximum 1440)) { $setting.Reason = 'options.timeoutMinutes must be a number above 0 and at most 1440.'; return $setting }
        $setting.TimeoutMinutes = [double]$Options['timeoutMinutes']
    }
    if ($Options.ContainsKey('zone')) {
        if ($Options['zone'] -isnot [string] -or $Options['zone'] -cnotmatch '^[123]\z') { $setting.Reason = 'options.zone must be the text 1, 2 or 3.'; return $setting }
        $setting.Zone = [string]$Options['zone']
    }
    if ($Options.ContainsKey('delegatedSubnetId')) {
        if ($Options['delegatedSubnetId'] -isnot [string] -or [string]::IsNullOrWhiteSpace($Options['delegatedSubnetId'])) { $setting.Reason = 'options.delegatedSubnetId must be the id of a subnet of the twin network, as text.'; return $setting }
        $setting.NetworkOption['delegatedSubnetId'] = [string]$Options['delegatedSubnetId']
    }
    $setting
}

function Get-PostgresPoint {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $recoveryPoint = Get-PostgresPath -InputObject $Context -Path @('Restore', 'RecoveryPoint')
    $at = Get-PostgresMember -InputObject $recoveryPoint -Name 'at'
    if ($null -eq $at) { return [pscustomobject]@{ Valid = $true; Latest = $true; Instant = $null } }
    $instant = ConvertFrom-PostgresInstant -Value $at
    [pscustomobject]@{ Valid = ($null -ne $instant); Latest = $false; Instant = $instant }
}

function Get-PostgresStatus {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if (-not [string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) { return $null }
    $status = Get-PostgresMember -InputObject $ErrorRecord.Exception -Name 'StatusCode'
    if ($status -is [int]) { return $status }
    $null
}

function Get-PostgresResource {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$ResourceId)

    $uri = '{0}?api-version={1}' -f $ResourceId, (Get-DataRestoreApiVersion -Service $apiService)
    try { $body = Invoke-ScanAzRest -Context $Context -Uri $uri -Method GET }
    catch {
        $status = Get-PostgresStatus -ErrorRecord $_
        if ($status -eq 404) { return [pscustomobject]@{ Exists = $false; Body = $null; Status = 404 } }
        if ($null -ne $status) { return [pscustomobject]@{ Exists = $false; Body = $null; Status = $status } }
        throw
    }
    [pscustomobject]@{ Exists = $true; Body = $body; Status = 200 }
}

function Get-PostgresConfiguration {
    # The check customer-config: the options, the time, the source, the source read and the administrator. Fills the plan; returns the unavailable check, or nothing.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][pscustomobject]$Setting, [Parameter(Mandatory)][pscustomobject]$Plan)

    if ($null -ne $Setting.Reason) { return (New-PostgresCheck -Id 'customer-config' -State 'unavailable' -Reason $Setting.Reason) }
    $point = Get-PostgresPoint -Context $Context
    if (-not $point.Valid) { return (New-PostgresCheck -Id 'customer-config' -State 'unavailable' -Reason 'Context.Restore.RecoveryPoint.at is not an ISO 8601 time with a zone (Z or an offset), so the point in time to restore cannot be read.') }
    $Plan.Latest = $point.Latest
    $Plan.Instant = $point.Instant
    $source = Resolve-DataRestoreSource -Context $Context -Options $Setting.SourceOption -ResourceType $serverType
    if ([string]$source.state -cne 'pass') { return (ConvertTo-PostgresCheck -Check $source) }
    $Plan.SourceId = [string]$source.resourceId
    $read = Get-PostgresResource -Context $Context -ResourceId $Plan.SourceId
    if (-not $read.Exists) {
        $reason = 'The source server could not be read (status {0}): check options.sourceResourceId and the Reader role on the source server.' -f $read.Status
        return (New-PostgresCheck -Id 'customer-config' -State 'unavailable' -Reason $reason)
    }
    $Plan.Source = $read.Body
    $admin = Resolve-RestoreAdminPrincipal -Options $Setting.AdminOption -Context $Context
    if ([string]$admin.state -cne 'pass') { return (ConvertTo-PostgresCheck -Check $admin) }
    $Plan.AdminObjectId = [string]$admin.objectId
    $null
}

function Get-PostgresRetention {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Plan)

    $latest = [datetime]::UtcNow
    $earliest = ConvertFrom-PostgresInstant -Value (Get-PostgresPath -InputObject $Plan.Source -Path @('properties', 'backup', 'earliestRestoreDate'))
    $days = Get-PostgresPath -InputObject $Plan.Source -Path @('properties', 'backup', 'backupRetentionDays')
    $window = [timespan]::Zero
    if (Test-PostgresNumber -Value $days -Minimum 1 -Maximum 3650) { $window = [timespan]::FromDays([double]$days) }
    elseif ($null -ne $earliest) { $window = $latest - $earliest }
    $requested = $(if ($Plan.Latest) { $latest } else { $Plan.Instant })
    ConvertTo-PostgresCheck -Check (Test-DataRestoreWindow -RequestedAt $requested -EarliestAt $earliest -LatestAt $latest -Window $window)
}

function Get-PostgresPreflight {
    # The six checks, in this order, from reads only. When customer-config is unavailable the others cannot be judged (they need the source) and are left out.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][pscustomobject]$Setting)

    $plan = [pscustomobject]@{ Checks = [System.Collections.Generic.List[object]]::new(); SourceId = $null; Source = $null; AdminObjectId = $null; Instant = $null; Latest = $true }
    $configuration = Get-PostgresConfiguration -Context $Context -Setting $Setting -Plan $plan
    if ($null -ne $configuration) { $plan.Checks.Add($configuration); return $plan }
    $plan.Checks.Add((New-PostgresCheck -Id 'customer-config' -State 'pass'))
    $twinScope = '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup
    $requirement = @(
        @{ Scope = $twinScope; Action = @($callTable | Where-Object { $_.Scope -ceq 'twin' } | ForEach-Object { $_.Action } | Sort-Object -Unique) }
        @{ Scope = $plan.SourceId; Action = @($callTable | Where-Object { $_.Scope -ceq 'source' } | ForEach-Object { $_.Action } | Sort-Object -Unique) }
    )
    $location = Get-PostgresMember -InputObject $plan.Source -Name 'location'
    $core = Test-RestorePreflight -Context $Context -Checks @('target-group', @{ Id = 'role'; Requirement = $requirement }, @{ Id = 'region'; SourceRegion = [string]$location }, 'target-vnet')
    $byId = @{}
    foreach ($check in @($core.checks)) { $byId[[string]$check.id] = ConvertTo-PostgresCheck -Check $check }
    $plan.Checks.Add($byId['target-group'])
    $plan.Checks.Add($byId['role'])
    $plan.Checks.Add($byId['region'])
    $plan.Checks.Add((Get-PostgresRetention -Plan $plan))
    $delegated = Get-PostgresPath -InputObject $plan.Source -Path @('properties', 'network', 'delegatedSubnetResourceId')
    if ($delegated -isnot [string] -or [string]::IsNullOrWhiteSpace($delegated)) { $plan.Checks.Add((New-PostgresCheck -Id 'target-vnet' -State 'unavailable' -Reason $publicSourceSentence)) }
    else { $plan.Checks.Add($byId['target-vnet']) }
    $plan
}

function Invoke-PostgresWrite {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ResourceId,
        [Parameter(Mandatory)][ValidateSet('PUT', 'PATCH')][string]$Method,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Body
    )

    Assert-DataRestoreWriteTarget -Context $Context -ResourceId $ResourceId
    $uri = '{0}?api-version={1}' -f $ResourceId, (Get-DataRestoreApiVersion -Service $apiService)
    [void](Invoke-ScanAzRest -Context $Context -Uri $uri -Method $Method -Body $Body)
}

function Add-PostgresRef {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It records a ref in the context, which changes nothing in Azure.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$ResourceId, [switch]$Adopted)

    $recorded = $null
    foreach ($ref in @($Context.Restore.CleanupRefs)) {
        if ([string]::Equals([string](Get-PostgresMember -InputObject $ref -Name 'kind'), $flexibleKind, [System.StringComparison]::Ordinal) -and
            [string]::Equals([string](Get-PostgresMember -InputObject $ref -Name 'resourceId'), $ResourceId, [System.StringComparison]::OrdinalIgnoreCase)) { $recorded = $ref; break }
    }
    if ($null -eq $recorded) {
        [void](Add-RestoreCleanupRef -Context $Context -Kind $flexibleKind -ResourceId $ResourceId)
        $recorded = @($Context.Restore.CleanupRefs | Where-Object { [string]::Equals([string](Get-PostgresMember -InputObject $_ -Name 'kind'), $flexibleKind, [System.StringComparison]::Ordinal) -and [string]::Equals([string](Get-PostgresMember -InputObject $_ -Name 'resourceId'), $ResourceId, [System.StringComparison]::OrdinalIgnoreCase) })[0]
    }
    $hasAdopted = $null -ne (Get-PostgresMember -InputObject $recorded -Name 'adopted')
    if ($Adopted -or $hasAdopted) { [void](Set-RestoreCleanupProof -Context $Context -Kind $flexibleKind -ResourceId $ResourceId -Proof @{ adopted = [bool]$Adopted }) }
}

function Get-PostgresOwnRef {
    # The refs of this run that this script is answerable for, in reverse order of creation.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $own = [System.Collections.Generic.List[object]]::new()
    foreach ($ref in @($Context.Restore.CleanupRefs)) {
        $kind = [string](Get-PostgresMember -InputObject $ref -Name 'kind')
        $runId = [string](Get-PostgresMember -InputObject $ref -Name 'createdByRunId')
        $isOwn = [string]::Equals($runId, [string]$Context.RunId, [System.StringComparison]::Ordinal) -and ([string]::Equals($kind, $flexibleKind, [System.StringComparison]::Ordinal) -or [string]::Equals($kind, $zoneKind, [System.StringComparison]::Ordinal))
        if ($isOwn) { $own.Add($ref) }
    }
    $list = $own.ToArray()
    [array]::Reverse($list)
    $list
}

function Test-PostgresTagsRight {
    # Whether the tags of the server belong to the run, judged by Test-ForgeRunTag of the stage-module framework: the drillId and the forge-drill-id of the run, no other run's, and the TTL tags. Invoke-ScanAzRest
    # reads an answer with ConvertFrom-Json, which turns an ISO 8601 text (the expiry tag) into a date: it is written back in the format of the tag before the judgment.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Actual, [Parameter(Mandatory)][string]$RunId)

    $tags = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($name in @(Get-PostgresMemberName -InputObject $Actual)) {
        $value = Get-PostgresMember -InputObject $Actual -Name $name
        if ($value -is [datetime]) { $value = $value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", $invariant) }
        $tags[$name] = $value
    }
    Test-ForgeRunTag -RunTag $tags -RunId $RunId
}

function Test-PostgresAuthSwitched {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Document)

    $auth = Get-PostgresPath -InputObject $Document -Path @('properties', 'authConfig')
    $directory = [string](Get-PostgresMember -InputObject $auth -Name 'activeDirectoryAuth')
    $password = [string](Get-PostgresMember -InputObject $auth -Name 'passwordAuth')
    [string]::Equals($directory, 'Enabled', [System.StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($password, 'Disabled', [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-PostgresPrivacyReason {
    # Why the restored server is not private in the subnet that was asked for, a token, or nothing when it is.
    [CmdletBinding()]
    param([AllowNull()][object]$Document, [Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$SubnetId)

    $verdict = Test-RestoredResourcePrivate -Resource $Document -Kind $flexibleKind -Context $Context
    if (-not $verdict.private) { return [string]$verdict.reason }
    $placed = Get-PostgresPath -InputObject $Document -Path @('properties', 'network', 'delegatedSubnetResourceId')
    if ($placed -isnot [string] -or -not [string]::Equals($placed, $SubnetId, [System.StringComparison]::OrdinalIgnoreCase)) { return 'subnet-mismatch' }
    $null
}

function Get-PostgresDeadline {
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $deadline = $Run.TimeoutAt
    $fromContext = Get-PostgresMember -InputObject $Run.Context -Name 'DeadlineUtc'
    if ($fromContext -is [datetime] -and $fromContext.Kind -ne [System.DateTimeKind]::Unspecified -and $fromContext.ToUniversalTime() -lt $deadline) { $deadline = $fromContext.ToUniversalTime() }
    $deadline
}

function Stop-PostgresRun {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It records the failure of the run in memory.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run, [Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Detail)

    $Run.Failure = [pscustomobject][ordered]@{ reason = $Reason; detail = $Detail }
}

function ConvertTo-PostgresFailure {
    # The failure of an error that nothing handled: the id of the error and a status or a service code only, never a message, a body or an id.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if ([string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) {
        return [pscustomobject][ordered]@{ reason = 'timeout'; detail = 'The deadline of the run passed before the restore was complete.' }
    }
    if ([string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) {
        $status = Get-PostgresStatus -ErrorRecord $ErrorRecord
        $code = [string](Get-PostgresMember -InputObject $ErrorRecord.Exception -Name 'ServiceErrorCode')
        if ($code -cnotmatch '^[A-Za-z0-9._-]{1,64}\z') { $code = 'none' }
        $detail = 'A call of the restore failed with the status {0} and the service code {1}.' -f $(if ($null -ne $status) { [string]$status } else { 'unknown' }), $code
        return [pscustomobject][ordered]@{ reason = 'engine-error'; detail = $detail }
    }
    [pscustomobject][ordered]@{ reason = 'engine-error'; detail = ('The restore stopped on an error of the type {0}.' -f $ErrorRecord.Exception.GetType().Name) }
}

function Wait-PostgresServer {
    # The shared wait for the state Ready; the deadline is read again at each call, so that a shorter deadline of the context counts.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run, [Parameter(Mandatory)][string]$ResourceId, [switch]$Administrator)

    $serverReady = {
        param($Answer)
        $properties = $Answer.PSObject.Properties['properties']
        if ($null -eq $properties -or $null -eq $properties.Value) { return $false }
        $state = $properties.Value.PSObject.Properties['state']
        if ($null -eq $state) { return $false }
        [string]::Equals([string]$state.Value, 'Ready', [System.StringComparison]::Ordinal)
    }
    $present = { param($Answer) $null -ne $Answer }
    $ready = $(if ($Administrator) { $present } else { $serverReady })
    $answer = Wait-DataRestoreResource -ResourceId $ResourceId -ApiVersion (Get-DataRestoreApiVersion -Service $apiService) -ReadyWhen $ready -DeadlineUtc (Get-PostgresDeadline -Run $Run) -PollSeconds $Run.Setting.PollSeconds
    if ([string]$answer.state -ceq 'ready') { return $answer }
    if ([string]$answer.state -ceq 'timeout') { Stop-PostgresRun -Run $Run -Reason 'timeout' -Detail 'The restored server was not ready before the deadline of the run.' }
    else { Stop-PostgresRun -Run $Run -Reason 'engine-error' -Detail ('The restored server did not become ready. {0}' -f [string]$answer.error) }
    $null
}

function Update-PostgresTag {
    # One corrective write that replaces the tags with those of the run, then the same wait and a read; the answer is the server document, or nothing after a stop.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The caller asked ShouldProcess once for the whole restore.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    Invoke-PostgresWrite -Context $Run.Context -ResourceId $Run.ServerId -Method PATCH -Body @{ tags = $Run.RunTag }
    $ready = Wait-PostgresServer -Run $Run -ResourceId $Run.ServerId
    if ($null -eq $ready) { return $null }
    if (-not (Test-PostgresTagsRight -Actual (Get-PostgresMember -InputObject $ready.resource -Name 'tags') -RunId $Run.Context.RunId)) {
        Stop-PostgresRun -Run $Run -Reason 'engine-error' -Detail 'The restored server does not carry the tags of the run after one corrective write, so Forge cannot prove that it is the run''s.'
        return $null
    }
    $ready.resource
}

function Set-PostgresAuthentication {
    # Password authentication off and Microsoft Entra authentication on (unverified: the members of authConfig come from the REST reference), then the administrator.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The caller asked ShouldProcess once for the whole restore.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run, [Parameter(Mandatory)][object]$Document)

    $context = $Run.Context
    $tenant = [string](Get-PostgresPath -InputObject $Document -Path @('properties', 'authConfig', 'tenantId'))
    $knownTenant = $tenant -cmatch '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\z' -and $tenant.Replace('-', '').Trim('0').Length -gt 0
    if (-not (Test-PostgresAuthSwitched -Document $Document)) {
        $auth = [ordered]@{ activeDirectoryAuth = 'Enabled'; passwordAuth = 'Disabled' }
        if ($knownTenant) { $auth['tenantId'] = $tenant }
        Invoke-PostgresWrite -Context $context -ResourceId $Run.ServerId -Method PATCH -Body @{ properties = @{ authConfig = $auth } }
        $ready = Wait-PostgresServer -Run $Run -ResourceId $Run.ServerId
        if ($null -eq $ready) { return }
        if (-not (Test-PostgresAuthSwitched -Document $ready.resource)) {
            Stop-PostgresRun -Run $Run -Reason 'engine-error' -Detail 'The restored server still allows password authentication after the switch, so it is not left standing.'
            return
        }
    }
    $adminId = '{0}/administrators/{1}' -f $Run.ServerId, $Run.Plan.AdminObjectId
    $existing = Get-PostgresResource -Context $context -ResourceId $adminId
    if ($existing.Exists) { return }
    $properties = @{}
    if ($knownTenant) { $properties['tenantId'] = $tenant }
    try { Invoke-PostgresWrite -Context $context -ResourceId $adminId -Method PUT -Body @{ properties = $properties } }
    catch {
        if ((Get-PostgresStatus -ErrorRecord $_) -eq 400) {
            Stop-PostgresRun -Run $Run -Reason 'customer-config' -Detail 'The service refused the administrator that options.adminObjectId names or resolves to (status 400).'
            return
        }
        throw
    }
    [void](Wait-PostgresServer -Run $Run -ResourceId $adminId -Administrator)
}

function Invoke-PostgresRestore {
    # The creation phase. A handled stop is recorded in the run and returns; anything else is thrown to the catch of the caller, which records it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The caller asked ShouldProcess once for the whole restore.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $context = $Run.Context
    $plan = $Run.Plan
    $network = New-DataRestoreFlexibleNetwork -Context $context -Kind $flexibleKind -Options $Run.Setting.NetworkOption -WhatIf:$WhatIfPreference
    if ([string]$network.state -cne 'pass') { Set-PostgresCheck -Checks $plan.Checks -Check (ConvertTo-PostgresCheck -Check $network); return }
    $Run.SubnetId = [string]$network.delegatedSubnetId
    $zoneId = [string]$network.privateDnsZoneId
    $Run.RunTag = Get-ForgeRunTag -RunId $context.RunId -TtlMinutes $context.Extension.TtlMinutes

    $existing = Get-PostgresResource -Context $context -ResourceId $Run.ServerId
    if (-not $existing.Exists -and $existing.Status -ne 404) {
        Stop-PostgresRun -Run $Run -Reason 'engine-error' -Detail ('The server of this run could not be read before the restore request (status {0}).' -f $existing.Status)
        return
    }
    if ($existing.Exists) {
        $proof = Test-DataRestoreRunProvenance -Ref ([pscustomobject]@{ kind = $flexibleKind; resourceId = $Run.ServerId; createdByRunId = $context.RunId }) -Context $context
        if (-not $proof.proven) { Stop-PostgresRun -Run $Run -Reason 'engine-error' -Detail 'A server of the name of this run exists and this run did not create it, so it is neither adopted nor removed.'; return }
        Add-PostgresRef -Context $context -ResourceId $Run.ServerId -Adopted
        $Run.RequestedAt = [datetime]::UtcNow
    }
    else {
        Add-PostgresRef -Context $context -ResourceId $Run.ServerId
        $Run.RequestedAt = [datetime]::UtcNow
        $moment = $(if ($plan.Latest) { $Run.RequestedAt } else { $plan.Instant })
        $properties = [ordered]@{
            createMode             = 'PointInTimeRestore'
            sourceServerResourceId = $plan.SourceId
            pointInTimeUTC         = (Format-PostgresInstant -Value $moment)
            network                = [ordered]@{ delegatedSubnetResourceId = $Run.SubnetId; privateDnsZoneArmResourceId = $zoneId }
        }
        if ($null -ne $Run.Setting.Zone) { $properties['availabilityZone'] = $Run.Setting.Zone }
        Invoke-PostgresWrite -Context $context -ResourceId $Run.ServerId -Method PUT -Body ([ordered]@{ location = [string]$context.Twin.Region; tags = $Run.RunTag; properties = $properties })
    }
    $Run.Started = $true

    $ready = Wait-PostgresServer -Run $Run -ResourceId $Run.ServerId
    if ($null -eq $ready) { return }
    $Run.ReadyAt = [datetime]::UtcNow
    $document = $ready.resource
    $reason = Get-PostgresPrivacyReason -Document $document -Context $context -SubnetId $Run.SubnetId
    if ($null -ne $reason) { Stop-PostgresRun -Run $Run -Reason 'target-vnet' -Detail ('The restored server is not private in the delegated subnet of the twin ({0}), so it is not left standing.' -f $reason); return }
    if (-not (Test-PostgresTagsRight -Actual (Get-PostgresMember -InputObject $document -Name 'tags') -RunId $context.RunId)) {
        $document = Update-PostgresTag -Run $Run
        if ($null -eq $document) { return }
    }
    Set-PostgresAuthentication -Run $Run -Document $document
    if ($null -ne $Run.Failure) { return }

    $final = Get-PostgresResource -Context $context -ResourceId $Run.ServerId
    if (-not $final.Exists) { Stop-PostgresRun -Run $Run -Reason 'engine-error' -Detail 'The restored server could not be read back after the writes.'; return }
    $reason = Get-PostgresPrivacyReason -Document $final.Body -Context $context -SubnetId $Run.SubnetId
    if ($null -ne $reason) { Stop-PostgresRun -Run $Run -Reason 'target-vnet' -Detail ('The restored server is not private in the delegated subnet of the twin ({0}), so it is not left standing.' -f $reason); return }
    if (-not (Test-PostgresTagsRight -Actual (Get-PostgresMember -InputObject $final.Body -Name 'tags') -RunId $context.RunId) -or -not (Test-PostgresAuthSwitched -Document $final.Body)) {
        Stop-PostgresRun -Run $Run -Reason 'engine-error' -Detail 'The restored server does not show the tags of the run and Microsoft Entra authentication only after the writes.'
        return
    }
    $created = ConvertFrom-PostgresInstant -Value (Get-PostgresPath -InputObject $final.Body -Path @('systemData', 'createdAt'))
    if ($null -ne $created) { $Run.JobStartedAt = $created }
    $Run.DataReadyAt = [datetime]::UtcNow
    $Run.Completed = $true
}

function New-PostgresFinding {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Severity, [Parameter(Mandatory)][string]$Category, [Parameter(Mandatory)][string]$Title, [string]$ResourceId, [string]$Remediation)

    $finding = [ordered]@{ id = $Id; severity = $Severity; category = $Category; title = $Title }
    if (-not [string]::IsNullOrEmpty($ResourceId)) { $finding['resourceRef'] = $ResourceId }
    if (-not [string]::IsNullOrEmpty($Remediation)) { $finding['remediation'] = $Remediation }
    [pscustomobject]$finding
}

function New-PostgresResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Run)

    $unavailable = @($Run.Plan.Checks | Where-Object { $_.state -ceq 'unavailable' }).Count -gt 0
    $started = $Run.Started -and -not $unavailable
    $moment = $(if ($Run.Plan.Latest) { $Run.RequestedAt } else { $Run.Plan.Instant })
    $recoveryPoint = $null
    if ($started) {
        $recoveryPoint = [pscustomobject][ordered]@{
            id          = '{0}/restorePoints/{1}' -f $Run.Plan.SourceId, $moment.ToString("yyyyMMdd'T'HHmmss'Z'", $invariant)
            createdAt   = (Format-PostgresInstant -Value $moment)
            tier        = 'pitr'
            consistency = 'unknown'
            source      = 'pitr'
        }
    }
    $measurements = [System.Collections.Generic.List[object]]::new()
    if ($Run.Completed) {
        $readyText = Format-PostgresInstant -Value $Run.ReadyAt
        $measurements.Add([pscustomobject][ordered]@{ name = 'restore.job.completed'; value = $readyText; unit = 'utc'; source = 'forge-timer'; observedAt = $readyText })
        $measurements.Add([pscustomobject][ordered]@{ name = 'restore.job.duration'; value = [math]::Round(($Run.ReadyAt - $Run.RequestedAt).TotalSeconds, 3); unit = 's'; source = 'forge-timer'; observedAt = $readyText })
    }
    $result = [ordered]@{
        provider       = [pscustomobject][ordered]@{ id = $providerId; version = $providerVersion; kind = 'native' }
        recoveryPoint  = $recoveryPoint
        requestedAt    = $(if ($started) { Format-PostgresInstant -Value $Run.RequestedAt } else { $null })
        jobStartedAt   = $(if ($started -and $null -ne $Run.JobStartedAt) { Format-PostgresInstant -Value $Run.JobStartedAt } else { $null })
        jobCompletedAt = $null
        dataReadyAt    = $(if ($Run.Completed) { Format-PostgresInstant -Value $Run.DataReadyAt } else { $null })
        restoredRefs   = @($(if ($Run.Completed) { [pscustomobject][ordered]@{ kind = $flexibleKind; shape = 'database'; resourceId = $Run.ServerId } }))
        cleanupRefs    = @(Get-PostgresOwnRef -Context $Run.Context)
    }
    if ($null -ne $Run.Failure) { $result['failure'] = $Run.Failure }
    $result['measurements'] = $measurements.ToArray()
    $result['findings'] = @($Run.Finding)
    $result['preflight'] = [pscustomobject][ordered]@{ checks = @($Run.Plan.Checks) }
    $result['cost'] = [pscustomobject]@{}
    [pscustomobject]$result
}

Assert-NotSourceCellRg -TwinRg $Context.TwinRg -SourceCellRg $Context.SourceCellRg

$setting = Get-PostgresSetting -Options $Options
$plan = Get-PostgresPreflight -Context $Context -Setting $setting
if ($Preflight) { return [pscustomobject]@{ checks = @($plan.Checks) } }

$serverId = '/subscriptions/{0}/resourceGroups/{1}/providers/{2}/{3}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup, $serverType, (New-DataRestoreName -Kind $flexibleKind -RunId $Context.RunId)
$run = [pscustomobject]@{
    Context = $Context; Setting = $setting; Plan = $plan; ServerId = $serverId; RunTag = $null; TimeoutAt = [datetime]::UtcNow.AddMinutes($setting.TimeoutMinutes)
    SubnetId = $null; Started = $false; Completed = $false; Failure = $null; RequestedAt = $null; ReadyAt = $null; DataReadyAt = $null; JobStartedAt = $null
    Finding = [System.Collections.Generic.List[object]]::new()
}
if (@($plan.Checks | Where-Object { $_.state -ceq 'unavailable' }).Count -gt 0) { return (New-PostgresResult -Run $run) }
if (-not $PSCmdlet.ShouldProcess($serverId, 'Restore the source PostgreSQL flexible server by point in time into the twin group')) {
    $number = 0
    foreach ($sentence in $plannedCall) { $number++; $run.Finding.Add((New-PostgresFinding -Id ('{0}-plan-{1}' -f $providerId, $number) -Severity 'info' -Category 'advisory' -Title $sentence)) }
    return (New-PostgresResult -Run $run)
}

try { Invoke-PostgresRestore -Run $run }
catch { $run.Failure = ConvertTo-PostgresFailure -ErrorRecord $_ }
finally {
    $refs = @(Get-PostgresOwnRef -Context $Context | Where-Object { -not [bool](Get-PostgresMember -InputObject $_ -Name 'adopted') })
    if (-not $run.Completed -and $refs.Count -gt 0 -and @($plan.Checks | Where-Object { $_.state -ceq 'unavailable' }).Count -eq 0) {
        $left = @()
        try { $left = @((Invoke-RestoreCleanup -CleanupRefs $refs -Context $Context -Confirm:$false).failed) }
        catch { $left = @($refs | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'cleanup-error' } }) }
        $number = 0
        foreach ($entry in $left) {
            $number++
            $title = 'The {0} that the restore created was not removed ({1}).' -f [string]$entry.kind, [string]$entry.reason
            $run.Finding.Add((New-PostgresFinding -Id ('{0}-leftover-{1}' -f $providerId, $number) -Severity 'high' -Category 'recovery' -Title $title -ResourceId ([string]$entry.resourceId) -Remediation 'Check its tags and remove it by hand, or let the cleanup of the end of the drill or the sweeper remove it.'))
        }
    }
}
if (-not $run.Completed -and $null -eq $run.Failure -and @($plan.Checks | Where-Object { $_.state -ceq 'unavailable' }).Count -eq 0) {
    Stop-PostgresRun -Run $run -Reason 'engine-error' -Detail 'The restore stopped before it was complete.'
}
New-PostgresResult -Run $run
