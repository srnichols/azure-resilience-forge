#Requires -Version 7.4

# Restore provider cosmos-restore: an Azure Cosmos DB account on continuous backup is restored to a point in time into a NEW account of the
# twin group. Everything it reads or writes is Azure Resource Manager: no key, no connection string, no data-plane call, no database or container is read.
# The restore request itself says publicNetworkAccess Disabled and disableLocalAuth true (an omitted publicNetworkAccess restores as Enabled); the restored
# account is re-read, local authentication is switched off by one PATCH when the restore left it on (before any private endpoint exists), the private access
# comes from the shared module and a wait for an Approved connection, and Test-RestoredResourcePrivate decides. A restore that is not private did not complete.
# Every ref is recorded before the call that creates its resource; the finally block removes what this call created through the cleanup executor and only
# when the call did not complete. Nothing in this file removes a resource itself and no role is granted: the operator holds CosmosRestoreOperator on the
# restorable account and the write and delete rights on the twin group, and the pre-flight verifies them (granted by the operator and verified; Forge never grants it).
# unverified: nothing here is validated against Azure. No account on continuous backup was available to read, so every member of a continuous backup
# policy and of a restorable account, the shape of the database list and the permissions read at the restorable account come from the REST reference and
# from Learn, and the tests that rest on them say synthetic or unverified.
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$libDir = Join-Path $PSScriptRoot '..' '..' 'lib'
foreach ($moduleName in 'ScanEngine.Common', 'ForgeRunTag', 'RestoreProvider', 'RestorePreflight', 'DrPipeline.Common', 'DataServiceRestore.Common') {
    Import-Module -Name (Join-Path $libDir "$moduleName.psm1") -ErrorAction Stop
}

$providerId = 'cosmos-restore'
$providerVersion = '1.0.0'
$accountType = 'Microsoft.DocumentDB/databaseAccounts'
$accountKind = 'cosmos-account'
$apiGroup = @('Sql', 'MongoDB', 'Gremlin', 'Table')
$pollSecondsDefault = 30
$timeoutMinutesDefault = 360
$localAuthReads = 20
$costUnit = 'GB-restored'
$dataSizeMember = 'dataSizeInGb'

# The calls that a -WhatIf run says it would make, in the order of the run; each one is a finding cosmos-restore-plan-<n>.
$plannedCall = @(
    'What if: restore the source Cosmos DB account to a point in time into one new account in the twin group, with public network access off and local authentication off in the request.'
    'What if: switch local authentication of the restored account off with one update, only when the restore leaves it on.'
    'What if: create the private DNS zone and its link in the twin group when the group holds none, then a private endpoint for the restored account and its zone group.'
    'What if: wait for the connection of the private endpoint to be Approved, read the restored account again and accept the restore only if it is private.'
)

# Every call of the provider with the Azure action that it needs and the kind of scope that grants it (source: the restorable account; twin: the twin group).
# A row that is Verified is checked by the role pre-flight; the cleanup call is the one that the cleanup executor makes through the handler.
$actionTable = @(
    [ordered]@{ Call = 'read the source account'; Action = 'Microsoft.DocumentDB/databaseAccounts/read'; Scope = 'source'; Verified = $false }
    [ordered]@{ Call = 'read the restorable account'; Action = 'Microsoft.DocumentDB/locations/restorableDatabaseAccounts/read'; Scope = 'source'; Verified = $true }
    [ordered]@{ Call = 'create the restored account (the restore action)'; Action = 'Microsoft.DocumentDB/locations/restorableDatabaseAccounts/restore/action'; Scope = 'source'; Verified = $true }
    [ordered]@{ Call = 'create the restored account (the write)'; Action = 'Microsoft.DocumentDB/databaseAccounts/write'; Scope = 'twin'; Verified = $true }
    [ordered]@{ Call = 'switch local authentication off'; Action = 'Microsoft.DocumentDB/databaseAccounts/write'; Scope = 'twin'; Verified = $true }
    [ordered]@{ Call = 'read the restored account'; Action = 'Microsoft.DocumentDB/databaseAccounts/read'; Scope = 'twin'; Verified = $false }
    [ordered]@{ Call = 'remove the restored account (the cleanup executor)'; Action = 'Microsoft.DocumentDB/databaseAccounts/delete'; Scope = 'twin'; Verified = $true }
)
$sourceAction = [string[]]@($actionTable | Where-Object { $_.Verified -and $_.Scope -ceq 'source' } | ForEach-Object { $_.Action } | Select-Object -Unique)
$twinAction = [string[]]@($actionTable | Where-Object { $_.Verified -and $_.Scope -ceq 'twin' } | ForEach-Object { $_.Action } | Select-Object -Unique)

function Get-CosmosMember {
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

function Get-CosmosPath {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string[]]$Path
    )

    $node = $InputObject
    foreach ($name in $Path) {
        $node = Get-CosmosMember -InputObject $node -Name $name
        if ($null -eq $node) { return $null }
    }
    $node
}

function Get-CosmosList {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string[]]$Path
    )

    $value = Get-CosmosPath -InputObject $InputObject -Path $Path
    if ($null -eq $value) { return }
    @($value)
}

function ConvertTo-CosmosRegion {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Text)

    if ($Text -isnot [string] -or [string]::IsNullOrWhiteSpace($Text)) { return $null }
    if (-not [regex]::IsMatch($Text, '\A[\x20-\x7E]+\z')) { return $null }
    $region = $Text.ToLowerInvariant().Replace(' ', '')
    if (-not [regex]::IsMatch($region, '\A[a-z0-9]{2,40}\z')) { return $null }
    $region
}

function ConvertTo-CosmosInstant {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        return $Value.ToUniversalTime()
    }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    if ($Value -isnot [string]) { return $null }
    if (-not [regex]::IsMatch($Value, '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]{1,7})?(?:Z|[+-][0-9]{2}:[0-9]{2})\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
    $parsed = [datetimeoffset]::MinValue
    if (-not [datetimeoffset]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) { return $null }
    $parsed.UtcDateTime
}

function Format-CosmosInstant {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Value)

    $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-CosmosWholeSecond {
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][datetime]$Value)

    $utc = $Value.ToUniversalTime()
    [datetime]::new($utc.Ticks - ($utc.Ticks % [timespan]::TicksPerSecond), [System.DateTimeKind]::Utc)
}

function Test-CosmosNumber {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [double]$Minimum, [double]$Maximum)

    if ($Value -isnot [int] -and $Value -isnot [long] -and $Value -isnot [double] -and $Value -isnot [decimal]) { return $false }
    $number = [double]$Value
    if ([double]::IsNaN($number) -or [double]::IsInfinity($number)) { return $false }
    $number -ge $Minimum -and $number -le $Maximum
}

function Get-CosmosProblem {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Detail)

    [pscustomobject]@{ Problem = [pscustomobject]@{ Reason = $Reason; Detail = $Detail } }
}

function Get-CosmosCheck {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Id, [AllowNull()][string]$Reason)

    if ([string]::IsNullOrEmpty($Reason)) { return [pscustomobject][ordered]@{ id = $Id; state = 'pass'; reason = $null } }
    [pscustomobject][ordered]@{ id = $Id; state = 'unavailable'; reason = $Reason }
}

function Add-CosmosCheck {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$List,
        [Parameter(Mandatory)][pscustomobject]$Check
    )

    for ($index = 0; $index -lt $List.Count; $index++) {
        if ($List[$index].id -cne $Check.id) { continue }
        if ($Check.state -ceq 'pass') { return }
        if ($List[$index].state -ceq 'pass') { $List[$index] = $Check; return }
        $List[$index] = Get-CosmosCheck -Id $Check.id -Reason ('{0}; {1}' -f $List[$index].reason, $Check.reason)
        return
    }
    $List.Add($Check)
}

function Get-CosmosFinding {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Title,
        [string]$Severity = 'info',
        [string]$Category = 'advisory',
        [string]$ResourceRef
    )

    $finding = [ordered]@{ id = $Id; severity = $Severity; category = $Category; title = $Title }
    if (-not [string]::IsNullOrEmpty($ResourceRef)) { $finding['resourceRef'] = $ResourceRef }
    [pscustomobject]$finding
}

function Get-CosmosTierDay {
    [CmdletBinding()]
    param([AllowNull()][object]$Tier)

    if ($Tier -isnot [string]) { return $null }
    switch -CaseSensitive ($Tier) {
        'Continuous7Days' { return 7 }
        'Continuous30Days' { return 30 }
        'Continuous35Days' { return 35 }
        default { return $null }
    }
}

function Get-CosmosEarliestRestore {
    [CmdletBinding()]
    [OutputType([datetime])]
    param(
        [Parameter(Mandatory)][datetime]$Now,
        [Parameter(Mandatory)][int]$Days,
        [AllowEmptyCollection()][datetime[]]$Since = @()
    )

    $earliest = $Now.ToUniversalTime().AddDays(-$Days)
    foreach ($instant in $Since) {
        if ($instant.ToUniversalTime() -gt $earliest) { $earliest = $instant.ToUniversalTime() }
    }
    $earliest
}

function Get-CosmosSetting {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Api,
        [AllowNull()][object]$DisableTtl,
        [AllowNull()][object]$Database,
        [AllowNull()][object]$PollSeconds,
        [AllowNull()][object]$TimeoutMinutes,
        [AllowNull()][object]$PointAt
    )

    $setting = [ordered]@{ Problem = $null; Api = 'Sql'; DisableTtl = $true; Database = $null; PollSeconds = $pollSecondsDefault; TimeoutMinutes = $timeoutMinutesDefault; At = $null }
    if ($null -ne $Api) {
        if ($Api -is [string] -and $apiGroup -ccontains $Api) { $setting['Api'] = $Api }
        else { $setting['Problem'] = 'options.api must be one of Sql, MongoDB, Gremlin or Table (an API for Cassandra account is not restored)' }
    }
    if ($null -ne $DisableTtl) {
        if ($DisableTtl -is [bool]) { $setting['DisableTtl'] = $DisableTtl }
        elseif ($null -eq $setting['Problem']) { $setting['Problem'] = 'options.disableTtl must be true or false' }
    }
    if ($null -ne $Database) {
        $names = @($Database)
        $valid = $Database -isnot [string] -and $names.Count -gt 0
        foreach ($name in $names) {
            if ($name -isnot [string] -or -not [regex]::IsMatch($name, '\A[^\x00-\x1F\x7F/\\#?]{1,255}\z')) { $valid = $false }
        }
        if ($valid) { $setting['Database'] = [string[]]$names }
        elseif ($null -eq $setting['Problem']) { $setting['Problem'] = 'options.databasesToRestore must be a list of database names (or be left out to restore the whole account)' }
    }
    if ($null -ne $PollSeconds) {
        if (Test-CosmosNumber -Value $PollSeconds -Minimum 0.01 -Maximum 3600) { $setting['PollSeconds'] = [double]$PollSeconds }
        elseif ($null -eq $setting['Problem']) { $setting['Problem'] = 'options.pollSeconds must be a number from 0.01 to 3600' }
    }
    if ($null -ne $TimeoutMinutes) {
        # The range is open at 0: the smallest number above 0 is the minimum.
        if (Test-CosmosNumber -Value $TimeoutMinutes -Minimum ([double]::Epsilon) -Maximum 1440) { $setting['TimeoutMinutes'] = [double]$TimeoutMinutes }
        elseif ($null -eq $setting['Problem']) { $setting['Problem'] = 'options.timeoutMinutes must be a number above 0 and at most 1440' }
    }
    if ($null -ne $PointAt) {
        $at = ConvertTo-CosmosInstant -Value $PointAt
        if ($null -ne $at) { $setting['At'] = Get-CosmosWholeSecond -Value $at }
        elseif ($null -eq $setting['Problem']) { $setting['Problem'] = 'Context.Restore.RecoveryPoint.at must be an ISO 8601 time with Z or an offset' }
    }
    [pscustomobject]$setting
}

function Get-CosmosDocument {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Service
    )

    $uri = '{0}?api-version={1}' -f $Id, (Get-DataRestoreApiVersion -Service $Service)
    $unreadable = { param($Reason, $Detail) [pscustomobject]@{ Exists = $false; Body = $null; Problem = [pscustomobject]@{ Reason = $Reason; Detail = $Detail } } }
    try { $body = Invoke-ScanAzRest -Context $Context -Uri $uri -Method GET }
    catch {
        if (-not [string]::Equals($_.FullyQualifiedErrorId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) { throw }
        $status = Get-CosmosMember -InputObject $_.Exception -Name 'StatusCode'
        if ($status -is [int] -and $status -eq 404) { return [pscustomobject]@{ Exists = $false; Body = $null; Problem = $null } }
        $statusText = $(if ($status -is [int]) { [string]$status } else { 'unknown' })
        $reason = $(if ($status -is [int] -and ($status -eq 401 -or $status -eq 403)) { 'role' } else { 'engine-error' })
        return (& $unreadable $reason ('A read of Azure Resource Manager failed with the status {0}.' -f $statusText))
    }
    if ($null -eq $body) { return (& $unreadable 'engine-error' 'A read of Azure Resource Manager answered nothing.') }
    [pscustomobject]@{ Exists = $true; Body = $body; Problem = $null }
}

function Get-CosmosSourceApi {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Account, [AllowNull()][object]$Restorable)

    foreach ($capability in @(Get-CosmosList -InputObject $Account -Path @('properties', 'capabilities'))) {
        $name = Get-CosmosMember -InputObject $capability -Name 'name'
        if ($name -isnot [string]) { continue }
        switch -CaseSensitive ($name) {
            'EnableCassandra' { return 'Cassandra' }
            'EnableGremlin' { return 'Gremlin' }
            'EnableTable' { return 'Table' }
            'EnableMongo' { return 'MongoDB' }
        }
    }
    $apiType = Get-CosmosPath -InputObject $Restorable -Path @('properties', 'apiType')
    if ($apiType -is [string]) {
        switch -CaseSensitive ($apiType) {
            'Cassandra' { return 'Cassandra' }
            { $_ -ceq 'Gremlin' -or $_ -ceq 'GremlinV2' } { return 'Gremlin' }
            'Table' { return 'Table' }
            'MongoDB' { return 'MongoDB' }
            'Sql' { return 'Sql' }
        }
    }
    $kind = Get-CosmosMember -InputObject $Account -Name 'kind'
    if ($kind -is [string] -and $kind -ceq 'MongoDB') { return 'MongoDB' }
    if ($kind -is [string] -and $kind -ceq 'GlobalDocumentDB') { return 'Sql' }
    $null
}

function Get-CosmosSourceFact {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Setting,
        [Parameter(Mandatory)][pscustomobject]$Source
    )

    if ($null -ne $Setting.Problem) { return (Get-CosmosProblem -Reason 'customer-config' -Detail $Setting.Problem) }
    if ($Source.state -cne 'pass') { return (Get-CosmosProblem -Reason 'customer-config' -Detail ([string]$Source.reason)) }
    $sourceId = [string]$Source.resourceId
    $read = Get-CosmosDocument -Context $Context -Id $sourceId -Service 'cosmos-restore'
    if ($null -ne $read.Problem) { return [pscustomobject]@{ Problem = $read.Problem } }
    if (-not $read.Exists) { return (Get-CosmosProblem -Reason 'customer-config' -Detail 'The source account that options.sourceResourceId names does not exist.') }
    $account = $read.Body

    $backupType = Get-CosmosPath -InputObject $account -Path @('properties', 'backupPolicy', 'type')
    if ($backupType -isnot [string] -or $backupType -cne 'Continuous') {
        $detail = 'point-in-time restore needs continuous backup; Forge never changes a backup mode'
        if ($backupType -isnot [string] -or $backupType -cne 'Periodic') { $detail = 'the source account does not say that it uses continuous backup (properties.backupPolicy.type): ' + $detail }
        return (Get-CosmosProblem -Reason 'customer-config' -Detail $detail)
    }
    $tier = Get-CosmosPath -InputObject $account -Path @('properties', 'backupPolicy', 'continuousModeProperties', 'tier')
    $days = Get-CosmosTierDay -Tier $tier
    if ($null -eq $days) { return (Get-CosmosProblem -Reason 'customer-config' -Detail 'the continuous backup tier of the source account is not Continuous7Days, Continuous30Days or Continuous35Days, so the restore window is unknown') }
    if ((Get-CosmosSourceApi -Account $account -Restorable $null) -ceq 'Cassandra') { return (Get-CosmosProblem -Reason 'customer-config' -Detail 'an API for Cassandra account is not restored by this provider') }
    $instanceId = Get-CosmosPath -InputObject $account -Path @('properties', 'instanceId')
    if ($instanceId -isnot [string] -or -not [regex]::IsMatch($instanceId, '\A[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\z')) { return (Get-CosmosProblem -Reason 'customer-config' -Detail 'the source account names no instance id (properties.instanceId)') }
    $region = ConvertTo-CosmosRegion -Text (Get-CosmosMember -InputObject $account -Name 'location')
    $subscription = [regex]::Match($sourceId, '\A/subscriptions/(?<id>[^/]+)/', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase).Groups['id'].Value
    if ($null -eq $region -or $subscription.Length -eq 0) { return (Get-CosmosProblem -Reason 'customer-config' -Detail 'the source account names no region or no subscription') }

    $restorableId = '/subscriptions/{0}/providers/Microsoft.DocumentDB/locations/{1}/restorableDatabaseAccounts/{2}' -f $subscription, $region, $instanceId
    $restorableRead = Get-CosmosDocument -Context $Context -Id $restorableId -Service 'cosmos-restore'
    if ($null -ne $restorableRead.Problem) { return [pscustomobject]@{ Problem = $restorableRead.Problem } }
    if (-not $restorableRead.Exists) { return (Get-CosmosProblem -Reason 'customer-config' -Detail 'the source account has no restorable database account: it is not on continuous backup, or its backup is not ready') }
    $restorable = $restorableRead.Body
    $api = Get-CosmosSourceApi -Account $account -Restorable $restorable
    if ($api -ceq 'Cassandra') { return (Get-CosmosProblem -Reason 'customer-config' -Detail 'an API for Cassandra account is not restored by this provider') }
    if ($null -ne $api -and $api -cne $Setting.Api) {
        return (Get-CosmosProblem -Reason 'customer-config' -Detail ('options.api is {0} but the source account uses the API {1}' -f $Setting.Api, $api))
    }

    $locations = [System.Collections.Generic.List[string]]::new()
    foreach ($location in @(Get-CosmosList -InputObject $restorable -Path @('properties', 'restorableLocations'))) {
        $name = Get-CosmosMember -InputObject $location -Name 'locationName'
        if ($null -ne (ConvertTo-CosmosRegion -Text $name)) { $locations.Add([string]$name) }
    }
    $since = [System.Collections.Generic.List[datetime]]::new()
    foreach ($value in @((Get-CosmosPath -InputObject $account -Path @('systemData', 'createdAt')), (Get-CosmosPath -InputObject $restorable -Path @('properties', 'creationTime')), (Get-CosmosPath -InputObject $restorable -Path @('properties', 'oldestRestorableTime')))) {
        $instant = ConvertTo-CosmosInstant -Value $value
        if ($null -ne $instant) { $since.Add($instant) }
    }
    $size = Get-CosmosPath -InputObject $restorable -Path @('properties', $dataSizeMember)
    [pscustomobject]@{
        Problem      = $null
        SourceId     = $sourceId
        Tier         = [string]$tier
        Days         = [int]$days
        RestorableId = $restorableId
        Location     = [string[]]$locations.ToArray()
        Since        = [datetime[]]$since.ToArray()
        SizeGb       = $(if (Test-CosmosNumber -Value $size -Minimum 0 -Maximum 1e12) { [double]$size } else { $null })
    }
}

function Select-CosmosLocation {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowEmptyCollection()][string[]]$Location = @(), [AllowNull()][string]$TwinRegion)

    $twin = ConvertTo-CosmosRegion -Text $TwinRegion
    foreach ($name in $Location) {
        if ($null -ne $twin -and [string]::Equals((ConvertTo-CosmosRegion -Text $name), $twin, [System.StringComparison]::Ordinal)) {
            return [pscustomobject]@{ Spelled = $name; SourceRegion = $name }
        }
    }
    # No restorable location is the twin's: hand the core region check the first one, so that it answers region-mismatch and nothing is created.
    if ($Location.Count -gt 0) { return [pscustomobject]@{ Spelled = $null; SourceRegion = $Location[0] } }
    [pscustomobject]@{ Spelled = $null; SourceRegion = $null }
}

function Test-CosmosActionCovered {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowEmptyCollection()][string[]]$RoleAction,
        [AllowEmptyCollection()][string[]]$NotAction,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Action
    )

    if ([string]::IsNullOrEmpty($Action)) { return $false }
    $matchesGlob = {
        param([string]$Pattern, [string]$Text)
        $patternIndex = 0
        $textIndex = 0
        $starIndex = -1
        $markIndex = 0
        while ($textIndex -lt $Text.Length) {
            if ($patternIndex -lt $Pattern.Length -and $Pattern[$patternIndex] -eq [char]'*') {
                $starIndex = $patternIndex
                $markIndex = $textIndex
                $patternIndex++
            }
            elseif ($patternIndex -lt $Pattern.Length -and [string]::Equals([string]$Pattern[$patternIndex], [string]$Text[$textIndex], [System.StringComparison]::OrdinalIgnoreCase)) {
                $patternIndex++
                $textIndex++
            }
            elseif ($starIndex -ge 0) {
                $patternIndex = $starIndex + 1
                $markIndex++
                $textIndex = $markIndex
            }
            else { return $false }
        }
        while ($patternIndex -lt $Pattern.Length -and $Pattern[$patternIndex] -eq [char]'*') { $patternIndex++ }
        $patternIndex -eq $Pattern.Length
    }
    foreach ($excluded in $NotAction) { if (& $matchesGlob $excluded $Action) { return $false } }
    foreach ($allowed in $RoleAction) { if (& $matchesGlob $allowed $Action) { return $true } }
    $false
}

# The core role check of the stage-module framework cannot take the id of a restorable account (it has no resource group) nor an action that holds a star, so the permissions of the
# caller at the restorable account are read here, with the same rule of the role actions and the same two tokens.
function Test-CosmosPermission {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Scope,
        [Parameter(Mandatory)][string[]]$Action
    )

    $uri = '{0}/providers/Microsoft.Authorization/permissions?api-version={1}' -f $Scope, (Get-DataRestoreApiVersion -Service 'authorization')
    try { $answer = Invoke-ScanAzRest -Context $Context -Uri $uri -Method GET }
    catch {
        if ($_.FullyQualifiedErrorId -ceq 'ScanAzRestFailed' -or $_.FullyQualifiedErrorId -ceq 'ScanAzRestRefused') { return 'probe-unavailable' }
        throw
    }
    $entries = Get-CosmosMember -InputObject $answer -Name 'value'
    if ($null -eq $entries) { return 'probe-unavailable' }
    foreach ($needed in $Action) {
        $covered = $false
        foreach ($permission in @($entries)) {
            $allowed = [string[]]@(@(Get-CosmosList -InputObject $permission -Path @('actions')) | ForEach-Object { [string]$_ })
            $excluded = [string[]]@(@(Get-CosmosList -InputObject $permission -Path @('notActions')) | ForEach-Object { [string]$_ })
            if (Test-CosmosActionCovered -RoleAction $allowed -NotAction $excluded -Action $needed) { $covered = $true; break }
        }
        if (-not $covered) { return 'action-not-granted' }
    }
    $null
}

function Get-CosmosCoreCheck {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Check, [Parameter(Mandatory)][string]$Sentence)

    if ($Check.state -ceq 'pass') { return (Get-CosmosCheck -Id $Check.id -Reason $null) }
    Get-CosmosCheck -Id $Check.id -Reason ('{0} ({1})' -f $Sentence, $Check.reason)
}

function Get-CosmosRoleReason {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][string]$SourceToken, [AllowNull()][string]$TwinToken)

    $parts = [System.Collections.Generic.List[string]]::new()
    if (-not [string]::IsNullOrEmpty($SourceToken)) {
        $parts.Add(('the role CosmosRestoreOperator (the restore action and the two read actions of a restorable account) is not verified at the restorable account of the source ({0}); it is granted by the operator, never by Forge, and never at a resource group' -f $SourceToken))
    }
    if (-not [string]::IsNullOrEmpty($TwinToken)) {
        $parts.Add(('the right to write and to delete a Cosmos DB account in the twin group is not verified ({0}); it is granted by the operator and verified, and Forge never grants it' -f $TwinToken))
    }
    if ($parts.Count -eq 0) { return $null }
    $parts -join '; '
}

function Invoke-CosmosPreflight {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Setting,
        [Parameter(Mandatory)][pscustomobject]$Source,
        [Parameter(Mandatory)][datetime]$Now
    )

    $checks = [System.Collections.Generic.List[object]]::new()
    $fact = Get-CosmosSourceFact -Context $Context -Setting $Setting -Source $Source
    $known = $null -eq $fact.Problem
    if ($known) { Add-CosmosCheck -List $checks -Check (Get-CosmosCheck -Id 'customer-config' -Reason $null) }
    else { Add-CosmosCheck -List $checks -Check (Get-CosmosCheck -Id $fact.Problem.Reason -Reason $fact.Problem.Detail) }

    $selected = $null
    $twinRegion = Get-CosmosPath -InputObject $Context -Path @('Twin', 'Region')
    if ($known) {
        $requestedAt = $Setting.At
        if ($null -eq $requestedAt) { $requestedAt = Get-CosmosWholeSecond -Value $Now }
        $earliest = Get-CosmosEarliestRestore -Now $Now -Days $fact.Days -Since $fact.Since
        $window = Test-DataRestoreWindow -RequestedAt $requestedAt -EarliestAt $earliest -LatestAt $Now -Window ([timespan]::FromDays($fact.Days))
        Add-CosmosCheck -List $checks -Check (Get-CosmosCheck -Id 'retention' -Reason $(if ($window.state -ceq 'pass') { $null } else { [string]$window.reason }))
        $selected = Select-CosmosLocation -Location $fact.Location -TwinRegion $twinRegion
    }

    $twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f (Get-CosmosPath -InputObject $Context -Path @('Twin', 'SubscriptionId')), (Get-CosmosPath -InputObject $Context -Path @('Twin', 'ResourceGroup'))
    $coreEntry = [System.Collections.Generic.List[object]]::new()
    if ($known) {
        $region = @{ Id = 'region' }
        if ($null -ne $selected.SourceRegion) { $region['SourceRegion'] = $selected.SourceRegion }
        $coreEntry.Add($region)
    }
    $coreEntry.Add('target-group')
    $coreEntry.Add('target-vnet')
    $coreEntry.Add(@{ Id = 'role'; Requirement = @(@{ Scope = $twinGroupId; Action = $twinAction }) })
    $core = Test-RestorePreflight -Context $Context -Checks $coreEntry.ToArray()
    $byId = @{}
    foreach ($check in $core.checks) { $byId[$check.id] = $check }

    $sentence = @{
        'region'       = 'a Cosmos DB account is restored only to a region in which its source existed, and the twin region is not one of them'
        'target-group' = 'the twin resource group does not qualify as the target of a restore'
        'target-vnet'  = 'the twin virtual network does not qualify'
    }
    foreach ($id in 'region', 'target-group', 'target-vnet') {
        if ($byId.ContainsKey($id)) { Add-CosmosCheck -List $checks -Check (Get-CosmosCoreCheck -Check $byId[$id] -Sentence $sentence[$id]) }
    }
    $sourceToken = $null
    if ($known) { $sourceToken = Test-CosmosPermission -Context $Context -Scope $fact.RestorableId -Action $sourceAction }
    $twinToken = $null
    if ($byId['role'].state -cne 'pass') { $twinToken = [string]$byId['role'].reason }
    Add-CosmosCheck -List $checks -Check (Get-CosmosCheck -Id 'role' -Reason (Get-CosmosRoleReason -SourceToken $sourceToken -TwinToken $twinToken))

    [pscustomobject]@{ Checks = $checks.ToArray(); Fact = $fact; Selected = $selected }
}

function Get-CosmosRestoreBody {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][hashtable]$Tag, [Parameter(Mandatory)][pscustomobject]$Plan)

    $restore = [ordered]@{
        restoreMode           = 'PointInTime'
        restoreSource         = $Plan.RestorableId
        restoreTimestampInUtc = (Format-CosmosInstant -Value $Plan.RestoreAt)
        restoreWithTtlDisabled = $Plan.DisableTtl
    }
    if ($null -ne $Plan.Database) {
        # unverified: the entry of the list (the REST reference names databaseName and, for a SQL or MongoDB database, collectionNames).
        switch -CaseSensitive ($Plan.Api) {
            'Gremlin' { $restore['gremlinDatabasesToRestore'] = @(foreach ($name in $Plan.Database) { [ordered]@{ databaseName = $name } }) }
            'Table' { $restore['tablesToRestore'] = [string[]]$Plan.Database }
            default { $restore['databasesToRestore'] = @(foreach ($name in $Plan.Database) { [ordered]@{ databaseName = $name } }) }
        }
    }
    [ordered]@{
        location   = $Plan.Spelled
        tags       = $Tag
        properties = [ordered]@{
            createMode               = 'Restore'
            databaseAccountOfferType = 'Standard'
            publicNetworkAccess      = 'Disabled'
            disableLocalAuth         = $true
            locations                = @([ordered]@{ locationName = $Plan.Spelled; failoverPriority = 0 })
            restoreParameters        = $restore
        }
    }
}

function Add-CosmosCleanupRefOnce {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Kind,
        [Parameter(Mandatory)][string]$ResourceId,
        [switch]$Adopted
    )

    $recorded = $null
    foreach ($ref in @($Context.Restore.CleanupRefs)) {
        if ([string]::Equals([string](Get-CosmosMember -InputObject $ref -Name 'kind'), $Kind, [System.StringComparison]::Ordinal) -and
            [string]::Equals([string](Get-CosmosMember -InputObject $ref -Name 'resourceId'), $ResourceId, [System.StringComparison]::OrdinalIgnoreCase)) { $recorded = $ref; break }
    }
    if ($null -eq $recorded) {
        [void](Add-RestoreCleanupRef -Context $Context -Kind $Kind -ResourceId $ResourceId)
        $recorded = @($Context.Restore.CleanupRefs | Where-Object { [string]::Equals([string](Get-CosmosMember -InputObject $_ -Name 'kind'), $Kind, [System.StringComparison]::Ordinal) -and [string]::Equals([string](Get-CosmosMember -InputObject $_ -Name 'resourceId'), $ResourceId, [System.StringComparison]::OrdinalIgnoreCase) })[0]
    }
    $hasAdopted = $null -ne (Get-CosmosMember -InputObject $recorded -Name 'adopted')
    if ($Adopted -or $hasAdopted) { [void](Set-RestoreCleanupProof -Context $Context -Kind $Kind -ResourceId $ResourceId -Proof @{ adopted = [bool]$Adopted }) }
}

function Get-CosmosDeadline {
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][double]$Minutes)

    $deadline = [datetime]::UtcNow.AddMinutes($Minutes)
    $given = Get-CosmosMember -InputObject $Context -Name 'DeadlineUtc'
    if ($given -is [datetime] -and $given.Kind -ne [System.DateTimeKind]::Unspecified -and $given.ToUniversalTime() -lt $deadline) { $deadline = $given.ToUniversalTime() }
    $deadline
}

function Get-CosmosResult {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Part)

    foreach ($name in 'Restored', 'Refs', 'Check', 'Finding') {
        if (-not $Part.ContainsKey($name) -or $null -eq $Part[$name]) { $Part[$name] = @() }
    }
    $result = [ordered]@{
        provider       = [pscustomobject]@{ id = $providerId; version = $providerVersion; kind = 'native' }
        recoveryPoint  = $Part['RecoveryPoint']
        requestedAt    = $Part['RequestedAt']
        jobStartedAt   = $Part['JobStartedAt']
        jobCompletedAt = $Part['JobCompletedAt']
        dataReadyAt    = $Part['DataReadyAt']
        restoredRefs   = @($Part['Restored'])
        cleanupRefs    = @($Part['Refs'])
    }
    if ($null -ne $Part['Failure']) { $result['failure'] = $Part['Failure'] }
    if (@($Part['Finding']).Count -gt 0) { $result['findings'] = @($Part['Finding']) }
    $result['preflight'] = [pscustomobject]@{ checks = @($Part['Check']) }
    $result['cost'] = $Part['Cost']
    [pscustomobject]$result
}

# The end of a run that an error stopped (nothing is thrown): the deadline is a timeout, a failed call to Azure Resource Manager names its status and its service
# code, and any other error names the type of its exception. Never the message, a body or an id: for an exception thrown as an object the error id IS its message.
function ConvertTo-CosmosExit {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if ([string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) {
        return [pscustomobject]@{ Reason = 'timeout'; Detail = 'The deadline passed before the restore finished.'; Listed = $false }
    }
    if ([string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) {
        $status = Get-CosmosMember -InputObject $ErrorRecord.Exception -Name 'StatusCode'
        $code = [string](Get-CosmosMember -InputObject $ErrorRecord.Exception -Name 'ServiceErrorCode')
        if ($code -cnotmatch '^[A-Za-z0-9._-]{1,64}\z') { $code = 'none' }
        $detail = 'A call to Azure Resource Manager failed with the status {0} and the service code {1}.' -f $(if ($status -is [int]) { [string]$status } else { 'unknown' }), $code
        return [pscustomobject]@{ Reason = 'engine-error'; Detail = $detail; Listed = $false }
    }
    [pscustomobject]@{ Reason = 'engine-error'; Detail = ('The restore stopped on an error of the type {0}.' -f $ErrorRecord.Exception.GetType().Name); Listed = $false }
}

# ---- the run ----

$twinGroup = [string](Get-CosmosPath -InputObject $Context -Path @('Twin', 'ResourceGroup'))
Assert-NotSourceCellRg -TwinRg $twinGroup -SourceCellRg ([string](Get-CosmosMember -InputObject $Context -Name 'SourceCellRg'))

$setting = Get-CosmosSetting -Api $Options['api'] -DisableTtl $Options['disableTtl'] -Database $Options['databasesToRestore'] -PollSeconds $Options['pollSeconds'] -TimeoutMinutes $Options['timeoutMinutes'] -PointAt (Get-CosmosPath -InputObject $Context -Path @('Restore', 'RecoveryPoint', 'at'))

$exit = $null
$owns = $false
$completed = $false
$whatIf = $false
$cleanup = $null
$pre = $null
$part = @{}
try {
    do {
        $source = Resolve-DataRestoreSource -Context $Context -Options $Options -ResourceType $accountType
        $pre = Invoke-CosmosPreflight -Context $Context -Setting $setting -Source $source -Now ([datetime]::UtcNow)
        if ($Preflight) { return [pscustomobject]@{ checks = @($pre.Checks) } }
        $unavailable = @($pre.Checks | Where-Object { $_.state -ceq 'unavailable' })
        if ($unavailable.Count -gt 0) { $exit = [pscustomobject]@{ Reason = $unavailable[0].id; Detail = $unavailable[0].reason; Listed = $true }; break }

        $fact = $pre.Fact
        $accountName = New-DataRestoreName -Kind $accountKind -RunId $Context.RunId
        $accountId = '/subscriptions/{0}/resourceGroups/{1}/providers/{2}/{3}' -f $Context.Twin.SubscriptionId, $twinGroup, $accountType, $accountName
        Assert-DataRestoreWriteTarget -Context $Context -ResourceId $accountId
        if (-not $PSCmdlet.ShouldProcess($accountId, 'Restore the Cosmos DB account into the twin group')) { $whatIf = $true; break }

        $accountRef = [pscustomobject]@{ kind = $accountKind; resourceId = $accountId; createdByRunId = $Context.RunId }
        $existing = Test-DataRestoreRunProvenance -Ref $accountRef -Context $Context
        if ($existing.exists -and -not $existing.proven) {
            $exit = [pscustomobject]@{ Reason = 'target-group'; Detail = 'an account of the name of this run exists in the twin group and this run did not create it, or that could not be proven, so it is neither adopted nor changed'; Listed = $false }
            break
        }

        $owns = $true
        $cosmosApi = Get-DataRestoreApiVersion -Service 'cosmos-restore'
        $accountUri = '{0}?api-version={1}' -f $accountId, $cosmosApi
        $deadline = Get-CosmosDeadline -Context $Context -Minutes $setting.TimeoutMinutes
        $restoreAt = $setting.At
        Add-CosmosCleanupRefOnce -Context $Context -Kind $accountKind -ResourceId $accountId -Adopted:$existing.exists
        $requestedAt = [datetime]::UtcNow
        if ($null -eq $restoreAt) { $restoreAt = Get-CosmosWholeSecond -Value $requestedAt }
        if (-not $existing.exists) {
            $plan = [pscustomobject]@{
                RestorableId = $fact.RestorableId
                RestoreAt    = $restoreAt
                DisableTtl   = $setting.DisableTtl
                Api          = $setting.Api
                Database     = $setting.Database
                Spelled      = $pre.Selected.Spelled
            }
            $tag = Get-ForgeRunTag -RunId $Context.RunId -TtlMinutes $Context.Extension.TtlMinutes
            [void](Invoke-ScanAzRest -Context $Context -Uri $accountUri -Method PUT -Body (Get-CosmosRestoreBody -Tag $tag -Plan $plan))
        }

        $accountReady = {
            param($Body)
            $member = { param($Node, [string]$Name) if ($null -eq $Node) { return $null }; $found = $Node.PSObject.Properties[$Name]; if ($null -eq $found) { return $null }; $found.Value }
            $properties = & $member $Body 'properties'
            if ((& $member $properties 'provisioningState') -cne 'Succeeded') { return $false }
            foreach ($location in @(& $member $properties 'locations')) {
                if ($null -eq $location) { continue }
                $state = & $member $location 'provisioningState'
                if ($null -ne $state -and $state -cne 'Succeeded') { return $false }
            }
            $true
        }
        $wait = Wait-DataRestoreResource -ResourceId $accountId -ApiVersion $cosmosApi -ReadyWhen $accountReady -DeadlineUtc $deadline -PollSeconds $setting.PollSeconds
        if ($wait.state -cne 'ready') {
            $reason = $(if ($wait.state -ceq 'timeout') { 'timeout' } else { 'engine-error' })
            $exit = [pscustomobject]@{ Reason = $reason; Detail = ('The restored account did not reach the provisioning state Succeeded: {0}.' -f $wait.state); Listed = $false }
            break
        }
        $jobCompletedAt = [datetime]::UtcNow
        $account = $wait.resource

        $switched = $false
        if ((Get-CosmosPath -InputObject $account -Path @('properties', 'disableLocalAuth')) -isnot [bool] -or -not (Get-CosmosPath -InputObject $account -Path @('properties', 'disableLocalAuth'))) {
            Assert-DataRestoreWriteTarget -Context $Context -ResourceId $accountId
            [void](Invoke-ScanAzRest -Context $Context -Uri $accountUri -Method PATCH -Body @{ properties = @{ disableLocalAuth = $true } })
            $switched = $true
            $localAuthOff = {
                param($Body)
                $member = { param($Node, [string]$Name) if ($null -eq $Node) { return $null }; $found = $Node.PSObject.Properties[$Name]; if ($null -eq $found) { return $null }; $found.Value }
                $properties = & $member $Body 'properties'
                (& $member $properties 'disableLocalAuth') -ceq $true -and (& $member $properties 'provisioningState') -ceq 'Succeeded'
            }
            $localAuthDeadline = [datetime]::UtcNow.AddSeconds($setting.PollSeconds * $localAuthReads)
            if ($deadline -lt $localAuthDeadline) { $localAuthDeadline = $deadline }
            $off = Wait-DataRestoreResource -ResourceId $accountId -ApiVersion $cosmosApi -ReadyWhen $localAuthOff -DeadlineUtc $localAuthDeadline -PollSeconds $setting.PollSeconds
            if ($off.state -cne 'ready') {
                $reason = $(if ([datetime]::UtcNow -ge $deadline) { 'timeout' } else { 'engine-error' })
                $exit = [pscustomobject]@{ Reason = $reason; Detail = 'Local authentication of the restored account is still on after one update, so the account is not used.'; Listed = $false }
                break
            }
            $account = $off.resource
        }

        $access = New-DataRestorePrivateAccess -Context $Context -TargetResourceId $accountId -Kind $accountKind -GroupId $setting.Api -WhatIf:$WhatIfPreference
        if ($access.state -cne 'pass') { $exit = [pscustomobject]@{ Reason = [string]$access.id; Detail = [string]$access.reason; Listed = $false }; break }

        $expectedEndpoint = [string]$access.privateEndpointId
        $connectionApproved = {
            param($Body)
            $member = { param($Node, [string]$Name) if ($null -eq $Node) { return $null }; $found = $Node.PSObject.Properties[$Name]; if ($null -eq $found) { return $null }; $found.Value }
            $properties = & $member $Body 'properties'
            foreach ($connection in @(& $member $properties 'privateEndpointConnections')) {
                if ($null -eq $connection) { continue }
                $detail = & $member $connection 'properties'
                $endpoint = & $member (& $member $detail 'privateEndpoint') 'id'
                $status = & $member (& $member $detail 'privateLinkServiceConnectionState') 'status'
                if ($status -ceq 'Approved' -and $endpoint -is [string] -and [string]::Equals($endpoint, $expectedEndpoint, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
            }
            $false
        }.GetNewClosure()
        $approved = Wait-DataRestoreResource -ResourceId $accountId -ApiVersion $cosmosApi -ReadyWhen $connectionApproved -DeadlineUtc $deadline -PollSeconds $setting.PollSeconds
        if ($approved.state -cne 'ready') {
            $exit = [pscustomobject]@{ Reason = 'private-endpoint'; Detail = ('The private endpoint connection of the restored account was not Approved: {0}.' -f $approved.state); Listed = $false }
            break
        }
        $account = $approved.resource
        $private = Test-RestoredResourcePrivate -Resource $account -Kind $accountKind -Context $Context
        if (-not $private.private) {
            $exit = [pscustomobject]@{ Reason = 'private-endpoint'; Detail = ('The restored account is not private: {0}.' -f $private.reason); Listed = $false }
            break
        }
        $dataReadyAt = [datetime]::UtcNow

        if ($existing.exists) {
            $platformAt = ConvertTo-CosmosInstant -Value (Get-CosmosPath -InputObject $account -Path @('properties', 'restoreParameters', 'restoreTimestampInUtc'))
            if ($null -ne $platformAt) { $restoreAt = Get-CosmosWholeSecond -Value $platformAt }
        }
        $jobStartedAt = ConvertTo-CosmosInstant -Value (Get-CosmosPath -InputObject $account -Path @('systemData', 'createdAt'))
        if ($null -eq $jobStartedAt) { $jobStartedAt = $requestedAt }
        $completed = $true
        $part = @{
            RestoreAt = $restoreAt; RequestedAt = $requestedAt; JobStartedAt = $jobStartedAt; JobCompletedAt = $jobCompletedAt; DataReadyAt = $dataReadyAt
            AccountId = $accountId; Switched = $switched; Latest = ($null -eq $setting.At)
        }
    } while ($false)
}
catch { $exit = ConvertTo-CosmosExit -ErrorRecord $_ }
finally {
    if ($owns -and -not $completed) {
        $pending = [System.Collections.Generic.List[object]]::new(@($Context.Restore.CleanupRefs | Where-Object { -not [bool](Get-CosmosMember -InputObject $_ -Name 'adopted') }))
        $pending.Reverse()
        if ($pending.Count -gt 0) {
            # An executor that throws must not turn the run into a throw: every ref is then reported, with the word cleanup-error.
            try { $cleanup = Invoke-RestoreCleanup -CleanupRefs $pending.ToArray() -Context $Context -Confirm:$false -WhatIf:$WhatIfPreference }
            catch { $cleanup = [pscustomobject]@{ failed = @($pending.ToArray() | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'cleanup-error' } }) } }
        }
    }
}

$checks = [System.Collections.Generic.List[object]]::new()
if ($null -ne $pre) { foreach ($check in $pre.Checks) { Add-CosmosCheck -List $checks -Check $check } }
$refs = [System.Collections.Generic.List[object]]::new(@($Context.Restore.CleanupRefs))
$refs.Reverse()
$findings = [System.Collections.Generic.List[object]]::new()

if ($null -ne $exit) {
    if (-not $exit.Listed) { Add-CosmosCheck -List $checks -Check (Get-CosmosCheck -Id $exit.Reason -Reason $exit.Detail) }
    if ($Preflight) { return [pscustomobject]@{ checks = @($checks.ToArray()) } }
    if ($null -ne $cleanup) {
        foreach ($entry in @($cleanup.failed)) {
            $findings.Add((Get-CosmosFinding -Id 'cosmos-restore-cleanup-failed' -Severity 'high' -Category 'recovery' -ResourceRef ([string]$entry.resourceId) -Title ('The cleanup of a {0} that this run created did not complete: {1}.' -f $entry.kind, $entry.reason)))
        }
    }
    $failure = $null
    if ($owns) { $failure = [pscustomobject]@{ reason = $exit.Reason; detail = $exit.Detail } }
    return (Get-CosmosResult -Part @{ Check = $checks; Failure = $failure; Finding = $findings; Refs = @($refs.ToArray()); Cost = [pscustomobject]@{} })
}

if ($whatIf) {
    $planNumber = 0
    foreach ($planSentence in $plannedCall) { $planNumber++; $findings.Add((Get-CosmosFinding -Id ('{0}-plan-{1}' -f $providerId, $planNumber) -Title $planSentence)) }
    return (Get-CosmosResult -Part @{ Check = $checks; Finding = $findings; Refs = @(); Cost = [pscustomobject]@{} })
}

$fact = $pre.Fact
$restoredId = [string]$part['AccountId']
$restorePointId = '{0}/restorePoints/{1}' -f $fact.RestorableId, ((Format-CosmosInstant -Value $part['RestoreAt']) -replace '[-:]', '')
$selection = $(if ($part['Latest']) { 'the latest point: the clock of the orchestrator was read at the request' } else { 'the point that the context asks for' })
$switchText = $(if ($part['Switched']) { 'switched off by one update after the restore' } else { 'off in the restore request' })
$findings.Add((Get-CosmosFinding -Id 'cosmos-restore-backup-mode' -Title ('The source account uses continuous backup, tier {0}: a restore reaches back {1} days.' -f $fact.Tier, $fact.Days)))
$findings.Add((Get-CosmosFinding -Id 'cosmos-restore-restore-timestamp' -Title ('The restore timestamp is {0} UTC ({1}).' -f (Format-CosmosInstant -Value $part['RestoreAt']), $selection)))
$findings.Add((Get-CosmosFinding -Id 'cosmos-restore-private-networking' -ResourceRef $restoredId -Title 'The restored account has public network access disabled, no IP rule and no virtual network rule, and an approved private endpoint connection in the twin network.'))
$findings.Add((Get-CosmosFinding -Id 'cosmos-restore-account-state' -ResourceRef $restoredId -Title ('The restored account is Succeeded and local authentication is {0}.' -f $switchText)))
Add-CosmosCheck -List $checks -Check (Get-CosmosCheck -Id 'private-endpoint' -Reason $null)
$cost = [ordered]@{ unit = $costUnit }
if ($null -ne $fact.SizeGb) { $cost['meteredUnits'] = $fact.SizeGb }
Get-CosmosResult -Part @{
    RecoveryPoint  = [pscustomobject][ordered]@{ id = $restorePointId; createdAt = (Format-CosmosInstant -Value $part['RestoreAt']); tier = 'pitr'; consistency = 'unknown'; source = 'pitr' }
    RequestedAt    = (Format-CosmosInstant -Value $part['RequestedAt'])
    JobStartedAt   = (Format-CosmosInstant -Value $part['JobStartedAt'])
    JobCompletedAt = (Format-CosmosInstant -Value $part['JobCompletedAt'])
    DataReadyAt    = (Format-CosmosInstant -Value $part['DataReadyAt'])
    Restored       = @([pscustomobject][ordered]@{ kind = $accountKind; shape = 'database'; resourceId = $restoredId })
    Refs           = @($refs.ToArray())
    Check          = $checks
    Finding        = $findings
    Cost           = [pscustomobject]$cost
}
