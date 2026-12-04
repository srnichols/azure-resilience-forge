#Requires -Version 7.4

# Restore provider mysql-flex-restore: an Azure Database for MySQL flexible server, NATIVE point-in-time restore only. A restore always
# creates a NEW server in the region of the source; Azure Backup long-term retention for MySQL is a preview that is paused and is never used, and no
# call goes to Microsoft.DataProtection or Microsoft.RecoveryServices. The restored server is accepted only when it is VNet-integrated into a delegated subnet of
# the twin; the provider asks for that subnet in the request, reads the restored server back and fails closed. It writes nothing toward the source,
# never reads, writes or deletes a firewall rule, changes no setting of the restored server to make it private, and registers no namespace.
#
# Nothing here is validated against Azure: no MySQL server was available to read and the namespace was not registered in the environment that was used.
# Every shape of the request rests on the REST reference and on Microsoft Learn.
#
# Removal is not this script's job: it calls the cleanup executor (Invoke-RestoreCleanup) only in the finally block, for what an incomplete call created.
# The refs of a completed restore stay in cleanupRefs for Stages 3 to 5 and for the end-of-drill cleanup of the driver.
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' 'lib'
foreach ($moduleName in @('ScanEngine.Common', 'ForgeRunTag', 'DrPipeline.Common', 'RestoreProvider', 'RestorePreflight', 'DataServiceRestore.Common')) {
    Import-Module (Join-Path $libDir "$moduleName.psm1") -ErrorAction Stop
}
if ($null -eq $Options) { $Options = @{} }

# ---- the constants (one block each; the tests pin them) ----

$providerId = 'mysql-flex-restore'
$providerVersion = '1.0.0'
$serverKind = 'mysql-server'
$zoneKind = 'private-dns-zone'
$sourceType = 'Microsoft.DBforMySQL/flexibleServers'
$zoneSuffix = '.mysql.database.azure.com'
# What a restore does with a source on public access (documented, Learn: restore moves a server from public access to private access). The value is the one of
# providers.mysql-flex-restore.publicSourceRestoresPrivate in the recorded manifest of the live reads; the script never reads the manifest.
$PublicSourceRestoresPrivate = 'yes'
$vaultedSentence = 'Azure Backup long-term retention for MySQL is a preview that is currently paused; only native point-in-time restore is used'
$defaultPollSeconds = 30
$defaultTimeoutMinutes = 360
$maxPollSeconds = 3600
$maxTimeoutMinutes = 1440
$maxRetentionDays = 35

# The calls of the provider, the Azure action of each and the scope kind (vault, source or twin): the one table that the role pre-flight, the descriptor and the
# role action map are written from.
$callTable = @(
    [pscustomobject]@{ call = 'read the source server and its restore window'; action = 'Microsoft.DBforMySQL/flexibleServers/read'; scope = 'source' }
    [pscustomobject]@{ call = 'restore into the new server (PUT)'; action = 'Microsoft.DBforMySQL/flexibleServers/write'; scope = 'twin' }
    [pscustomobject]@{ call = 'read the restored server: the wait, the tags and the privacy check'; action = 'Microsoft.DBforMySQL/flexibleServers/read'; scope = 'twin' }
    [pscustomobject]@{ call = 'replace the tags of the restored server (PATCH)'; action = 'Microsoft.DBforMySQL/flexibleServers/write'; scope = 'twin' }
    [pscustomobject]@{ call = 'join the delegated subnet'; action = 'Microsoft.Network/virtualNetworks/subnets/join/action'; scope = 'twin' }
    [pscustomobject]@{ call = 'create the private DNS zone'; action = 'Microsoft.Network/privateDnsZones/write'; scope = 'twin' }
    [pscustomobject]@{ call = 'link the zone to the twin network'; action = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks/write'; scope = 'twin' }
    [pscustomobject]@{ call = 'remove the restored server (the cleanup handler)'; action = 'Microsoft.DBforMySQL/flexibleServers/delete'; scope = 'twin' }
)

# The findings of the provider (restore-provider-result finding: id, severity, category, title, remediation).
$findingTable = @{
    publicSource  = [pscustomobject]@{
        id          = 'mysql-flex-restore-public-source'
        severity    = 'medium'
        category    = 'configuration'
        title       = 'The source MySQL flexible server uses public access; the restore was placed in the delegated subnet of the twin'
        remediation = 'Move production servers to private access (VNet integration). Forge never changes a source server, a setting of it or a firewall rule.'
    }
    cleanupFailed = [pscustomobject]@{ id = 'mysql-flex-restore-cleanup-failed'; severity = 'high'; category = 'recovery'; title = 'A resource that this run created could not be removed' }
}

# ---- small readers (strict mode: a member that is absent is $null) ----

function Get-FlexMember {
    param($InputObject, [Parameter(Mandatory)][string]$Name)
    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [ValueType]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $member = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $member) { return $member.Value }
    $null
}

function Get-FlexPath {
    param($InputObject, [Parameter(Mandatory)][string[]]$Path)
    $current = $InputObject
    foreach ($name in $Path) {
        $current = Get-FlexMember -InputObject $current -Name $name
        if ($null -eq $current) { return $null }
    }
    $current
}

function Get-FlexNow { [datetime]::UtcNow }

function ConvertTo-FlexInstant {
    # An instant as UTC from a [datetime] of kind Utc or Local (never Unspecified: it could be read hours off) or from ISO 8601 text with Z or an offset;
    # $null for anything else.
    param($Value)
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        return $Value.ToUniversalTime()
    }
    if ($Value -isnot [string]) { return $null }
    if ($Value -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,7})?(Z|[+-][0-9]{2}:[0-9]{2})\z') { return $null }
    $parsed = [datetime]::MinValue
    if ([datetime]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) { return $parsed.ToUniversalTime() }
    $null
}

function Format-FlexInstant {
    param([Parameter(Mandatory)][datetime]$Value)
    $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-FlexDeadline {
    # The earlier of the deadline of the context, read now (a step can move it while the call waits), and the deadline of this call (its start plus options.timeoutMinutes): the form of
    # Get-AksDeadline. A wait calls it immediately before it starts, so a deadline that moves after an earlier write is seen by the next wait.
    param([Parameter(Mandatory)][datetime]$Own)
    $contextDeadline = ConvertTo-FlexInstant -Value $Context.DeadlineUtc
    if ($null -ne $contextDeadline -and $contextDeadline -lt $Own) { return $contextDeadline }
    $Own
}

function Test-FlexNumber {
    param($Value, [double]$Minimum, [double]$Maximum)
    $isNumber = $Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal] -or $Value -is [single]
    if (-not $isNumber) { return $false }
    $number = [double]$Value
    if ([double]::IsNaN($number) -or [double]::IsInfinity($number)) { return $false }
    $number -ge $Minimum -and $number -le $Maximum
}

function New-FlexCheck {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object in memory; nothing outside the script changes.')]
    param([Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][ValidateSet('pass', 'unavailable', IgnoreCase = $false)][string]$State, [string]$Reason)
    [pscustomobject][ordered]@{ id = $Id; state = $State; reason = $(if ($State -ceq 'pass') { $null } else { $Reason }) }
}

function ConvertTo-FlexCheck {
    # The check of a module or of Test-RestorePreflight as the restore-provider-result contract check: id, state and reason only.
    param($Check)
    $state = [string](Get-FlexMember -InputObject $Check -Name 'state')
    $reason = Get-FlexMember -InputObject $Check -Name 'reason'
    New-FlexCheck -Id ([string](Get-FlexMember -InputObject $Check -Name 'id')) -State $(if ($state -ceq 'pass') { 'pass' } else { 'unavailable' }) -Reason $(if ($reason -is [string] -and $reason.Length -gt 0) { $reason } else { 'unspecified' })
}

function Get-FlexFailureDetail {
    # What a person may read of a failure: the id of the error and, when the service answered, the status and the service code. Never a message, a url or a body.
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)
    $errorId = $ErrorRecord.FullyQualifiedErrorId
    if ($errorId -isnot [string] -or $errorId -cnotmatch '\A[A-Za-z0-9_.,-]{1,64}\z') { $errorId = 'unknown' }
    $status = Get-FlexMember -InputObject $ErrorRecord.Exception -Name 'StatusCode'
    $code = Get-FlexMember -InputObject $ErrorRecord.Exception -Name 'ServiceErrorCode'
    $text = 'The restore did not complete: {0}' -f $errorId
    if ($status -is [int]) {
        $text += ' (status {0}' -f $status
        if ($code -is [string] -and $code -cmatch '\A[A-Za-z0-9_.-]{1,64}\z') { $text += ', service code {0}' -f $code }
        $text += ')'
    }
    $text + '.'
}

function Get-FlexTagValue {
    # The value of a tag by its exact name, as text: a date that ConvertFrom-Json turned into a [datetime] is written back as the instant that it is.
    param($Tags, [Parameter(Mandatory)][string]$Name)
    # The names go through ForEach-Object: .Name on the properties of an object with none ("tags": {}) is an error under strict mode.
    $names = @(if ($Tags -is [System.Collections.IDictionary]) { $Tags.Keys } elseif ($null -ne $Tags) { $Tags.PSObject.Properties | ForEach-Object { $_.Name } })
    foreach ($candidate in $names) {
        if (-not [string]::Equals([string]$candidate, $Name, [System.StringComparison]::Ordinal)) { continue }
        $value = $(if ($Tags -is [System.Collections.IDictionary]) { $Tags[$candidate] } else { $Tags.PSObject.Properties[$candidate].Value })
        if ($value -is [datetime]) { return (Format-FlexInstant -Value $value) }
        return [string]$value
    }
    $null
}

function Test-FlexRunTag {
    # Whether the server carries the tags that this run sent, and no run marker (a name Get-ForgeRunTag writes, in any letter case) that this run did not send.
    # forge-expires-utc is the instant of the pass that wrote it, and a resumed pass would write a later one: it counts when Test-ForgeRunTag accepts the set.
    param($Server, [Parameter(Mandatory)][System.Collections.IDictionary]$Expected, [Parameter(Mandatory)][string]$RunId)
    $tags = Get-FlexMember -InputObject $Server -Name 'tags'
    $seen = @{}
    foreach ($key in $Expected.Keys) {
        $actual = Get-FlexTagValue -Tags $tags -Name ([string]$key)
        if ($null -eq $actual) { return $false }
        $isExpiry = [string]::Equals([string]$key, 'forge-expires-utc', [System.StringComparison]::Ordinal)
        if (-not $isExpiry -and -not [string]::Equals($actual, [string]$Expected[$key], [System.StringComparison]::Ordinal)) { return $false }
        $seen[[string]$key] = $actual
    }
    if (-not (Test-ForgeRunTag -RunTag $seen -RunId $RunId)) { return $false }
    $names = @(if ($tags -is [System.Collections.IDictionary]) { $tags.Keys } elseif ($null -ne $tags) { $tags.PSObject.Properties | ForEach-Object { $_.Name } })
    foreach ($name in $names) {
        $isMarker = [regex]::IsMatch([string]$name, '\A(?i:drillid|forge-.+)\z')
        $sent = @($Expected.Keys | Where-Object { [string]::Equals([string]$_, [string]$name, [System.StringComparison]::Ordinal) }).Count -gt 0
        if ($isMarker -and -not $sent) { return $false }
    }
    $true
}

function Test-FlexServerReady {
    # The state word by its documented spelling only: a word of another letter case is not Ready, compared ordinally.
    param($Server)
    $state = Get-FlexPath -InputObject $Server -Path @('properties', 'state')
    $state -is [string] -and [string]::Equals($state, 'Ready', [System.StringComparison]::Ordinal)
}

# ---- the request: what the context asks for ----

function Get-FlexRequest {
    # The restore that the context and the options ask for: { Problem, Reason, At, Zone, PollSeconds, TimeoutMinutes } where a Problem is the reason of a
    # customer-config check that names what is wrong.
    $point = Get-FlexMember -InputObject $Context.Restore -Name 'RecoveryPoint'
    $request = [ordered]@{ Problem = $null; At = $null; Zone = $null; PollSeconds = $defaultPollSeconds; TimeoutMinutes = $defaultTimeoutMinutes }
    $tier = Get-FlexMember -InputObject $point -Name 'tier'
    if ($null -ne $tier) {
        if ($tier -is [string] -and [string]::Equals($tier, 'vault', [System.StringComparison]::Ordinal)) { $request.Problem = $vaultedSentence; return $request }
        if ($tier -isnot [string] -or ($tier -cne 'pitr' -and $tier -cne 'unknown')) {
            $request.Problem = 'Context.Restore.RecoveryPoint.tier is not a tier that a native point-in-time restore can use: only pitr is'
            return $request
        }
    }
    $at = Get-FlexMember -InputObject $point -Name 'at'
    if ($null -ne $at) {
        $instant = ConvertTo-FlexInstant -Value $at
        if ($null -eq $instant) {
            $request.Problem = 'Context.Restore.RecoveryPoint.at is not an ISO 8601 time with Z or an offset'
            return $request
        }
        $request.At = $instant
    }
    $zone = $Options['zone']
    if ($null -ne $zone) {
        if ($zone -isnot [string] -or $zone -cnotmatch '\A[1-3]\z') { $request.Problem = 'options.zone is not 1, 2 or 3'; return $request }
        $request.Zone = $zone
    }
    $poll = $Options['pollSeconds']
    if ($null -ne $poll) {
        if (-not (Test-FlexNumber -Value $poll -Minimum 0 -Maximum $maxPollSeconds)) { $request.Problem = 'options.pollSeconds is not a number from 0 to 3600'; return $request }
        $request.PollSeconds = [double]$poll
    }
    $timeout = $Options['timeoutMinutes']
    if ($null -ne $timeout) {
        if (-not (Test-FlexNumber -Value $timeout -Minimum 0.0001 -Maximum $maxTimeoutMinutes)) { $request.Problem = 'options.timeoutMinutes is not a number above 0 and at most 1440'; return $request }
        $request.TimeoutMinutes = [double]$timeout
    }
    $request
}

function Get-FlexSource {
    # The source server: { Check (customer-config), Id, Server }. One read, and a 404 is a source that is not there.
    $named = @{ sourceResourceId = $Options['sourceResourceId'] }
    $resolved = Resolve-DataRestoreSource -Context $Context -Options $named -ResourceType $sourceType
    if ($resolved.state -cne 'pass') { return [pscustomobject]@{ Check = (ConvertTo-FlexCheck -Check $resolved); Id = $null; Server = $null } }
    $sourceId = [string]$resolved.resourceId
    $apiVersion = Get-DataRestoreApiVersion -Service 'mysql-flex-restore'
    try { $server = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $sourceId, $apiVersion) -Method GET }
    catch {
        $status = Get-FlexMember -InputObject $_.Exception -Name 'StatusCode'
        if ($_.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -and $status -is [int] -and $status -eq 404) {
            return [pscustomobject]@{ Check = (New-FlexCheck -Id 'customer-config' -State 'unavailable' -Reason 'The source server that options.sourceResourceId names does not exist.'); Id = $sourceId; Server = $null }
        }
        throw
    }
    [pscustomobject]@{ Check = (New-FlexCheck -Id 'customer-config' -State 'pass'); Id = $sourceId; Server = $server }
}

function Invoke-FlexPreflight {
    # The checks, in the order target-group, target-vnet, customer-config, role, region, retention. The ones that need the source are left out when the
    # source is not known; nothing is written.
    param([Parameter(Mandatory)][datetime]$Now, [Parameter(Mandatory)]$Request)
    $twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup
    $byId = @{}
    $source = [pscustomobject]@{ Check = $null; Id = $null; Server = $null }
    if ($null -ne $Request.Problem) { $byId['customer-config'] = New-FlexCheck -Id 'customer-config' -State 'unavailable' -Reason $Request.Problem }
    else {
        $source = Get-FlexSource
        $byId['customer-config'] = $source.Check
    }
    $location = Get-FlexMember -InputObject $source.Server -Name 'location'
    $requirement = [System.Collections.Generic.List[object]]::new()
    if ($null -ne $source.Id) { $requirement.Add(@{ Scope = $source.Id; Action = [string[]]@($callTable | Where-Object { $_.scope -ceq 'source' } | ForEach-Object { $_.action } | Select-Object -Unique) }) }
    $requirement.Add(@{ Scope = $twinGroupId; Action = [string[]]@($callTable | Where-Object { $_.scope -ceq 'twin' } | ForEach-Object { $_.action } | Select-Object -Unique) })
    $entries = [System.Collections.Generic.List[object]]::new()
    $entries.Add('target-group')
    $entries.Add('target-vnet')
    $entries.Add(@{ Id = 'role'; Requirement = $requirement.ToArray() })
    if ($null -ne $source.Server) { $entries.Add(@{ Id = 'region'; SourceRegion = $location }) }
    foreach ($check in @((Test-RestorePreflight -Context $Context -Checks $entries.ToArray()).checks)) { $byId[[string]$check.id] = ConvertTo-FlexCheck -Check $check }
    if ($null -ne $source.Server) {
        $earliest = ConvertTo-FlexInstant -Value (Get-FlexPath -InputObject $source.Server -Path @('properties', 'backup', 'earliestRestoreDate'))
        $days = Get-FlexPath -InputObject $source.Server -Path @('properties', 'backup', 'backupRetentionDays')
        $window = [timespan]::Zero
        if (($days -is [int] -or $days -is [long]) -and $days -ge 1 -and $days -le $maxRetentionDays) { $window = [timespan]::FromDays([double]$days) }
        elseif ($null -ne $earliest -and $Now -gt $earliest) { $window = $Now - $earliest }
        $requested = $(if ($null -ne $Request.At) { $Request.At } else { $Now })
        $byId['retention'] = ConvertTo-FlexCheck -Check (Test-DataRestoreWindow -RequestedAt $requested -EarliestAt $earliest -LatestAt $Now -Window $window)
    }
    $ordered = [System.Collections.Generic.List[object]]::new()
    foreach ($id in 'target-group', 'target-vnet', 'customer-config', 'role', 'region', 'retention') { if ($byId.ContainsKey($id)) { $ordered.Add($byId[$id]) } }
    [pscustomobject]@{ Checks = $ordered.ToArray(); Source = $source }
}

function Get-FlexOwnRef {
    # The cleanup refs of this run that belong to this provider, in the order of creation: the server and a zone that this run created or adopted.
    param([Parameter(Mandatory)][string]$ServerId)
    $own = [System.Collections.Generic.List[object]]::new()
    foreach ($ref in @($Context.Restore.CleanupRefs)) {
        if (-not [string]::Equals([string]$ref.createdByRunId, [string]$Context.RunId, [System.StringComparison]::Ordinal)) { continue }
        $isServer = [string]::Equals([string]$ref.kind, $serverKind, [System.StringComparison]::Ordinal) -and [string]::Equals([string]$ref.resourceId, $ServerId, [System.StringComparison]::OrdinalIgnoreCase)
        $isZone = [string]::Equals([string]$ref.kind, $zoneKind, [System.StringComparison]::Ordinal) -and ([string]$ref.resourceId).EndsWith($zoneSuffix, [System.StringComparison]::OrdinalIgnoreCase)
        if ($isServer -or $isZone) { $own.Add($ref) }
    }
    $own.ToArray()
}

function New-FlexResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object in memory; nothing outside the script changes.')]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check,
        $Point = $null,
        $RequestedAt = $null,
        $JobStartedAt = $null,
        $DataReadyAt = $null,
        [object[]]$RestoredRef = @(),
        [object[]]$CleanupRef = @(),
        $Failure = $null,
        [object[]]$Measurement = @(),
        [object[]]$Finding = @()
    )
    $result = [ordered]@{
        provider       = [pscustomobject]@{ id = $providerId; version = $providerVersion; kind = 'native' }
        recoveryPoint  = $Point
        requestedAt    = $RequestedAt
        jobStartedAt   = $JobStartedAt
        jobCompletedAt = $null
        dataReadyAt    = $DataReadyAt
        restoredRefs   = @($RestoredRef)
        cleanupRefs    = @($CleanupRef)
    }
    if ($null -ne $Failure) { $result['failure'] = $Failure }
    $result['measurements'] = @($Measurement)
    $result['findings'] = @($Finding)
    $result['preflight'] = [pscustomobject]@{ checks = @($Check) }
    $result['cost'] = [pscustomobject]@{}
    [pscustomobject]$result
}

function New-FlexMeasurement {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object in memory; nothing outside the script changes.')]
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)]$Value, [Parameter(Mandatory)][string]$Unit, [Parameter(Mandatory)][datetime]$ObservedAt)
    [pscustomobject][ordered]@{ name = $Name; value = $Value; unit = $Unit; source = 'forge-timer'; observedAt = (Format-FlexInstant -Value $ObservedAt) }
}

function New-FlexPoint {
    # The recovery point of a native point-in-time restore: no object of the service names it, so its id is made up under the source.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Builds an object in memory; nothing outside the script changes.')]
    param([Parameter(Mandatory)][string]$SourceId, [Parameter(Mandatory)][datetime]$At)
    [pscustomobject][ordered]@{
        id          = ('{0}/restorePoints/{1}' -f $SourceId, $At.ToUniversalTime().ToString("yyyyMMdd'T'HHmmss'Z'", [System.Globalization.CultureInfo]::InvariantCulture))
        createdAt   = (Format-FlexInstant -Value $At)
        tier        = 'pitr'
        consistency = 'unknown'
        source      = 'pitr'
    }
}

function Merge-FlexCheck {
    # Puts a check into the list of the state: it takes the place of the check of the same id, or is added at the end.
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)]$Check)
    $list = @($State.Checks)
    if (@($list | Where-Object { $_.id -ceq $Check.id }).Count -eq 0) { $State.Checks = $list + @($Check); return }
    $State.Checks = @($list | ForEach-Object { if ($_.id -ceq $Check.id) { $Check } else { $_ } })
}

function Get-FlexPlan {
    # The answer of -WhatIf: the checks and the calls that a run would send. It is no restore-provider-result result, because nothing was restored.
    param([Parameter(Mandatory)][object[]]$Check, [Parameter(Mandatory)][string]$ServerId, [Parameter(Mandatory)][string]$TwinGroupId)
    [pscustomobject]@{
        whatIf       = $true
        checks       = @($Check)
        plannedCalls = @(
            [pscustomobject]@{ method = 'PUT'; resourceId = ('{0}/providers/Microsoft.Network/privateDnsZones' -f $TwinGroupId); description = 'a private DNS zone and its link to the twin network, only when the twin group holds no linked zone that ends in the zone suffix of MySQL' }
            [pscustomobject]@{ method = 'PUT'; resourceId = $ServerId; description = 'the restore request: a new server in the delegated subnet of the twin' }
            [pscustomobject]@{ method = 'PATCH'; resourceId = $ServerId; description = 'replace the tags, only when a tag of another run survived the restore' }
        )
    }
}

function Add-FlexServerRef {
    # Records the ref of the server once. The scalar adopted proof is present only when an existing resource was adopted from an earlier call.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It records a ref in the context and changes nothing in Azure.')]
    param([Parameter(Mandatory)][string]$ServerId, [switch]$Adopted)
    $recorded = @($Context.Restore.CleanupRefs | Where-Object { [string]$_.kind -ceq $serverKind -and [string]::Equals([string]$_.resourceId, $ServerId, [System.StringComparison]::OrdinalIgnoreCase) })
    if ($recorded.Count -eq 0) {
        $null = Add-RestoreCleanupRef -Context $Context -Kind $serverKind -ResourceId $ServerId
        $recorded = @($Context.Restore.CleanupRefs | Where-Object { [string]$_.kind -ceq $serverKind -and [string]::Equals([string]$_.resourceId, $ServerId, [System.StringComparison]::OrdinalIgnoreCase) })
    }
    if ($recorded.Count -eq 1) {
        $hasAdopted = $null -ne (Get-FlexMember -InputObject $recorded[0] -Name 'adopted')
        if ($Adopted -or $hasAdopted) { [void](Set-RestoreCleanupProof -Context $Context -Kind $serverKind -ResourceId $ServerId -Proof @{ adopted = [bool]$Adopted }) }
        return $recorded[0]
    }
    $null
}

function Send-FlexRestore {
    # The one PUT: the ref of the server is recorded before the call that creates it, so that it exists even when the call times out.
    param(
        [Parameter(Mandatory)][string]$ServerId,
        [Parameter(Mandatory)][string]$ApiVersion,
        [Parameter(Mandatory)][string]$SourceId,
        [Parameter(Mandatory)][datetime]$PointInstant,
        [Parameter(Mandatory)][hashtable]$Tag,
        [Parameter(Mandatory)]$Network,
        $Zone = $null
    )
    [void](Add-FlexServerRef -ServerId $ServerId)
    $body = [ordered]@{
        location   = [string]$Context.Twin.Region
        tags       = $Tag
        properties = [ordered]@{
            createMode             = 'PointInTimeRestore'
            sourceServerResourceId = $SourceId
            restorePointInTime     = (Format-FlexInstant -Value $PointInstant)
            network                = [ordered]@{ delegatedSubnetResourceId = [string]$Network.delegatedSubnetId; privateDnsZoneResourceId = [string]$Network.privateDnsZoneId }
        }
    }
    if ($null -ne $Zone) { $body.properties['availabilityZone'] = $Zone }
    Assert-DataRestoreWriteTarget -Context $Context -ResourceId $ServerId
    [void](Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $ServerId, $ApiVersion) -Method PUT -Body $body)
}

function Wait-FlexServer {
    # The server once it answers Ready (a documented state; unverified: that no other state precedes it in a restore), or the failure that ends the wait.
    param([Parameter(Mandatory)][string]$ServerId, [Parameter(Mandatory)][string]$ApiVersion, [Parameter(Mandatory)][datetime]$Deadline, [Parameter(Mandatory)][double]$PollSeconds)
    $ready = Wait-DataRestoreResource -ResourceId $ServerId -ApiVersion $ApiVersion -ReadyWhen { param($Answer) Test-FlexServerReady -Server $Answer } -DeadlineUtc $Deadline -PollSeconds $PollSeconds
    if ($ready.state -ceq 'timeout') { return [pscustomobject]@{ Server = $null; Failure = [pscustomobject]@{ reason = 'timeout'; detail = 'The server was not ready before the deadline.' } } }
    if ($ready.state -cne 'ready') { return [pscustomobject]@{ Server = $null; Failure = [pscustomobject]@{ reason = 'engine-error'; detail = [string]$ready.error } } }
    [pscustomobject]@{ Server = $ready.resource; Failure = $null }
}

function Confirm-FlexRunTag {
    # A MySQL restore inherits the tags of the source (Learn): the run tags must be there and no run marker of another run may survive. One corrective write (a PATCH)
    # replaces the tags and the server is read again; what is still wrong ends the run, and the server is never removed, because it is not proven this run's.
    param(
        [Parameter(Mandatory)]$Server,
        [Parameter(Mandatory)][hashtable]$Tag,
        [Parameter(Mandatory)][string]$ServerId,
        [Parameter(Mandatory)][string]$ApiVersion,
        [Parameter(Mandatory)][datetime]$OwnDeadline,
        [Parameter(Mandatory)][double]$PollSeconds
    )
    if (Test-FlexRunTag -Server $Server -Expected $Tag -RunId $Context.RunId) { return [pscustomobject]@{ Server = $Server; Failure = $null } }
    Assert-DataRestoreWriteTarget -Context $Context -ResourceId $ServerId
    [void](Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $ServerId, $ApiVersion) -Method PATCH -Body @{ tags = $Tag })
    $again = Wait-FlexServer -ServerId $ServerId -ApiVersion $ApiVersion -Deadline (Get-FlexDeadline -Own $OwnDeadline) -PollSeconds $PollSeconds
    if ($null -ne $again.Failure) { return $again }
    if (-not (Test-FlexRunTag -Server $again.Server -Expected $Tag -RunId $Context.RunId)) {
        return [pscustomobject]@{ Server = $null; Failure = [pscustomobject]@{ reason = 'engine-error'; detail = 'The restored server does not carry the tags of this run after one corrective write, so it cannot be proven this run''s.' } }
    }
    $again
}

function Get-FlexPrivacyFailure {
    # The failure of a restored server that is not VNet-integrated into the delegated subnet that the request named (fail-closed), or $null.
    param([Parameter(Mandatory)]$Server, [Parameter(Mandatory)][string]$SubnetId)
    $verdict = Test-RestoredResourcePrivate -Resource $Server -Kind $serverKind -Context $Context
    if (-not $verdict.private) { return [pscustomobject]@{ reason = 'target-vnet'; detail = ('The restored server is not VNet-integrated into a delegated subnet of the twin: {0}.' -f $verdict.reason) } }
    # The check above accepts any subnet of the twin network: the server must also be in the delegated subnet that the request named.
    $restoredSubnet = Get-FlexPath -InputObject $Server -Path @('properties', 'network', 'delegatedSubnetResourceId')
    if ($restoredSubnet -isnot [string] -or -not [string]::Equals($restoredSubnet, $SubnetId, [System.StringComparison]::OrdinalIgnoreCase)) {
        return [pscustomobject]@{ reason = 'target-vnet'; detail = 'The restored server is not in the delegated subnet that the request named.' }
    }
    $null
}

function Get-FlexSuccess {
    # What a completed restore adds to the result: the restored ref, the timings, the measurements (forge-timer where the service names no time) and the findings.
    param(
        [Parameter(Mandatory)]$Server,
        [Parameter(Mandatory)][string]$ServerId,
        [Parameter(Mandatory)][string]$SourceId,
        [Parameter(Mandatory)][datetime]$RequestedAt,
        [Parameter(Mandatory)][datetime]$DataReadyAt,
        [Parameter(Mandatory)][bool]$SourceIsPublic
    )
    $createdAt = ConvertTo-FlexInstant -Value (Get-FlexPath -InputObject $Server -Path @('systemData', 'createdAt'))
    $measurement = [System.Collections.Generic.List[object]]::new()
    if ($null -eq $createdAt) { $measurement.Add((New-FlexMeasurement -Name 'restore.job.started' -Value (Format-FlexInstant -Value $RequestedAt) -Unit 'utc' -ObservedAt $DataReadyAt)) }
    $measurement.Add((New-FlexMeasurement -Name 'restore.job.completed' -Value (Format-FlexInstant -Value $DataReadyAt) -Unit 'utc' -ObservedAt $DataReadyAt))
    $measurement.Add((New-FlexMeasurement -Name 'restore.job.duration' -Value ([math]::Round(($DataReadyAt - $RequestedAt).TotalSeconds, 3)) -Unit 's' -ObservedAt $DataReadyAt))
    $finding = [System.Collections.Generic.List[object]]::new()
    if ($SourceIsPublic) {
        $row = $findingTable['publicSource']
        $finding.Add([pscustomobject][ordered]@{ id = $row.id; severity = $row.severity; category = $row.category; title = $row.title; resourceRef = $SourceId; remediation = $row.remediation })
    }
    @{
        Server       = [pscustomobject]@{ kind = $serverKind; shape = 'database'; resourceId = $ServerId }
        SourceId     = $SourceId
        JobStartedAt = $(if ($null -ne $createdAt) { Format-FlexInstant -Value $createdAt } else { $null })
        DataReadyAt  = Format-FlexInstant -Value $DataReadyAt
        Measurement  = $measurement.ToArray()
        Finding      = $finding.ToArray()
    }
}

# ---- the run ----

$state = @{ Completed = $false; Failure = $null; Checks = @(); Success = $null; Plan = $null; Cleanup = $null; CleanupError = $false; Point = $null; RequestedAt = $null; ServerId = $null; SourceId = $null; Baseline = @() }

function Invoke-FlexRestore {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][hashtable]$State)

    $twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup
    $serverId = '{0}/providers/{1}/{2}' -f $twinGroupId, $sourceType, (New-DataRestoreName -Kind $serverKind -RunId $Context.RunId)
    $State.ServerId = $serverId
    $State.Baseline = @(Get-FlexOwnRef -ServerId $serverId)

    # The source CELL guard first. A refusal is an unavailable target-group and nothing is read.
    try { Assert-NotSourceCellRg -TwinRg $Context.Twin.ResourceGroup -SourceCellRg $Context.SourceCellRg }
    catch {
        $State.Checks = @(New-FlexCheck -Id 'target-group' -State 'unavailable' -Reason 'The twin resource group is the source CELL group, and nothing is read or written there.')
        return $null
    }

    $request = Get-FlexRequest
    $pre = Invoke-FlexPreflight -Now (Get-FlexNow) -Request $request
    $State.Checks = @($pre.Checks)
    if ($Preflight) { return $null }
    if (@($pre.Checks | Where-Object { $_.state -ceq 'unavailable' }).Count -gt 0) { return $null }

    $apiVersion = Get-DataRestoreApiVersion -Service 'mysql-flex-restore'
    $sourceId = [string]$pre.Source.Id
    $State.SourceId = $sourceId
    $sourceNetwork = Get-FlexPath -InputObject $pre.Source.Server -Path @('properties', 'network')
    $sourceIsPublic = [string]::IsNullOrEmpty([string](Get-FlexMember -InputObject $sourceNetwork -Name 'delegatedSubnetResourceId'))

    # -WhatIf returns the planned calls and makes no write; the network function is not reached before this.
    if (-not $PSCmdlet.ShouldProcess($serverId, 'Restore the MySQL flexible server by point in time into the twin')) {
        $State.Plan = Get-FlexPlan -Check $pre.Checks -ServerId $serverId -TwinGroupId $twinGroupId
        return $null
    }

    # a public-access source is restored into the delegated subnet of the twin only when the documented value says that a restore can do it.
    if ($sourceIsPublic -and $PublicSourceRestoresPrivate -cne 'yes') {
        Merge-FlexCheck -State $State -Check (New-FlexCheck -Id 'target-vnet' -State 'unavailable' -Reason 'Forge accepts a restored flexible server only when it is VNet-integrated into a delegated subnet of the twin, and the source server uses public access: move production servers to private access (VNet integration).')
        return $null
    }

    $ownDeadline = (Get-FlexNow).AddMinutes($request.TimeoutMinutes)

    # The delegated subnet and the private DNS zone of the twin; it adds its own ref before it creates a zone and a link, and creates no subnet.
    $network = New-DataRestoreFlexibleNetwork -Context $Context -Kind $serverKind -Options @{ delegatedSubnetId = $Options['delegatedSubnetId'] } -WhatIf:$WhatIfPreference
    if ($network.state -cne 'pass') {
        Merge-FlexCheck -State $State -Check (ConvertTo-FlexCheck -Check $network)
        return $null
    }

    $tags = Get-ForgeRunTag -RunId $Context.RunId -TtlMinutes $Context.Extension.TtlMinutes
    $existing = Test-DataRestoreRunProvenance -Ref ([pscustomobject]@{ kind = $serverKind; resourceId = $serverId; createdByRunId = $Context.RunId }) -Context $Context
    if ($existing.exists -and -not $existing.proven) {
        $State.Failure = [pscustomobject]@{ reason = 'engine-error'; detail = 'A server of the name of this run exists and this run did not create it, so it is neither adopted nor changed.' }
        return $null
    }
    $requestedAt = Get-FlexNow
    $State.RequestedAt = $requestedAt
    $State.Point = $(if ($null -ne $request.At) { $request.At } else { $requestedAt })
    if (-not $existing.exists) { Send-FlexRestore -ServerId $serverId -ApiVersion $apiVersion -SourceId $sourceId -PointInstant $State.Point -Tag $tags -Network $network -Zone $request.Zone }
    else {
        # The server is the earlier call's: record its adopted ref and extend the entry baseline with only refs adopted during network resolution, so a new zone remains removable.
        [void](Add-FlexServerRef -ServerId $serverId -Adopted)
        $State.Baseline = @($State.Baseline) + @(Get-FlexOwnRef -ServerId $serverId | Where-Object { [bool](Get-FlexMember -InputObject $_ -Name 'adopted') })
    }

    $waited = Wait-FlexServer -ServerId $serverId -ApiVersion $apiVersion -Deadline (Get-FlexDeadline -Own $ownDeadline) -PollSeconds $request.PollSeconds
    if ($null -eq $waited.Failure) { $waited = Confirm-FlexRunTag -Server $waited.Server -Tag $tags -ServerId $serverId -ApiVersion $apiVersion -OwnDeadline $ownDeadline -PollSeconds $request.PollSeconds }
    if ($null -ne $waited.Failure) { $State.Failure = $waited.Failure; return $null }
    $dataReadyAt = Get-FlexNow
    $State.Failure = Get-FlexPrivacyFailure -Server $waited.Server -SubnetId ([string]$network.delegatedSubnetId)
    if ($null -ne $State.Failure) { return $null }

    $State.Success = Get-FlexSuccess -Server $waited.Server -ServerId $serverId -SourceId $sourceId -RequestedAt $requestedAt -DataReadyAt $dataReadyAt -SourceIsPublic $sourceIsPublic
    $State.Completed = $true
    $null
}

try { [void](Invoke-FlexRestore -State $state) }
catch {
    $reason = $(if ($_.FullyQualifiedErrorId -ceq 'ScanDeadlineExceeded') { 'timeout' } else { 'engine-error' })
    $state.Failure = [pscustomobject]@{ reason = $reason; detail = $(if ($reason -ceq 'timeout') { 'The deadline of the run passed before a call could be sent.' } else { Get-FlexFailureDetail -ErrorRecord $_ }) }
}
finally {
    # The only place that calls the executor: for what an incomplete call of THIS run created (the refs that a completed earlier pass left are not touched).
    # A plan, a pre-flight and a refused guard created nothing.
    if (-not $state.Completed -and -not $Preflight -and $null -eq $state.Plan -and $null -ne $state.ServerId) {
        $before = @($state.Baseline | Where-Object { [bool](Get-FlexMember -InputObject $_ -Name 'adopted') } | ForEach-Object { '{0}|{1}' -f $_.kind, $_.resourceId })
        $created = @(Get-FlexOwnRef -ServerId $state.ServerId | Where-Object { -not [bool](Get-FlexMember -InputObject $_ -Name 'adopted') -and $before -cnotcontains ('{0}|{1}' -f $_.kind, $_.resourceId) })
        if ($created.Count -gt 0) {
            [array]::Reverse($created)
            try { $state.Cleanup = Invoke-RestoreCleanup -CleanupRefs $created -Context $Context -WhatIf:$WhatIfPreference -Confirm:$false }
            catch { $state.CleanupError = $true }
        }
    }
}

# ---- the answer: one object ----

if ($Preflight) { [pscustomobject]@{ checks = @($state.Checks) }; return }
if ($null -ne $state.Plan) { $state.Plan; return }
$ownNow = @(Get-FlexOwnRef -ServerId $state.ServerId)
[array]::Reverse($ownNow)
if ($state.Completed) {
    $success = $state.Success
    New-FlexResult -Check $state.Checks -Point (New-FlexPoint -SourceId $success.SourceId -At $state.Point) -RequestedAt (Format-FlexInstant -Value $state.RequestedAt) -JobStartedAt $success.JobStartedAt -DataReadyAt $success.DataReadyAt -RestoredRef @($success.Server) -CleanupRef $ownNow -Measurement $success.Measurement -Finding $success.Finding
    return
}
if ($null -eq $state.Failure) {
    # The pre-flight is unavailable (or the guard refused, or the network is not there): the restore did not start, and no recovery point or timing is claimed.
    New-FlexResult -Check $state.Checks -CleanupRef $ownNow
    return
}
$finding = [System.Collections.Generic.List[object]]::new()
$row = $findingTable['cleanupFailed']
if ($null -ne $state.Cleanup) {
    foreach ($entry in @($state.Cleanup.failed)) {
        $finding.Add([pscustomobject][ordered]@{ id = ('{0}-{1}' -f $row.id, $entry.kind); severity = $row.severity; category = $row.category; title = ('{0}: {1} ({2})' -f $row.title, $entry.kind, $entry.reason); resourceRef = [string]$entry.resourceId })
    }
}
elseif ($state.CleanupError) {
    foreach ($ref in $ownNow) {
        $finding.Add([pscustomobject][ordered]@{ id = ('{0}-{1}' -f $row.id, $ref.kind); severity = $row.severity; category = $row.category; title = ('{0}: {1} (executor-error)' -f $row.title, $ref.kind); resourceRef = [string]$ref.resourceId })
    }
}
$failedPoint = $null
$failedRequestedAt = $null
if ($null -ne $state.Point -and $null -ne $state.SourceId) {
    $failedPoint = New-FlexPoint -SourceId $state.SourceId -At $state.Point
    $failedRequestedAt = Format-FlexInstant -Value $state.RequestedAt
}
New-FlexResult -Check $state.Checks -Point $failedPoint -RequestedAt $failedRequestedAt -CleanupRef $ownNow -Failure $state.Failure -Finding $finding.ToArray()
