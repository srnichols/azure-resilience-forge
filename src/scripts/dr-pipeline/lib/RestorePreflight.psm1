#Requires -Version 7.4

<#
.SYNOPSIS
    The restore pre-flight of the stage-module framework: the checks that a restore provider runs before it creates anything.

.DESCRIPTION
    Test-RestorePreflight answers {checks[{id, state, reason}]} for a list of checks, in the order of the input. A check is an id or
    @{ Id = ...; ...inputs }. state is pass or unavailable (the restore-provider-result contract preflight shape), reason is $null for a pass and, for an
    unavailable check, a token that names the missing item (the id of the check is the item, for example unavailable(private-dns)).

    The function never throws for a check: an exception inside a check is unavailable with the reason check-error (timeout when the
    deadline of the context has passed), and nothing of the message of the service reaches the answer. It reads only: GET calls through
    Invoke-ScanAzRest and the Resource Graph query of Invoke-ScanAzGraph, and nothing else; it creates nothing and sends no write.

    The eight core ids are private-endpoint, private-dns, target-group, target-vnet, key-access, role, quota and region. Each fails
    closed: a missing answer, an unknown word or an answer that cannot be read is never a pass. An id that is not a core id and carries a
    Test script block is the extension point of a later group; a core id never takes one.

    The matching of the role check is the ordinal glob of Azure RBAC (a star matches any text, a slash included, and letters compare
    without regard to case); scripts/Grant-ForgeScanRbac.ps1 holds the same rule for the scan roles and a test keeps the two equal.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports, no -Force: a test that mocks az in the scope of ScanEngine.Common keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanQuery.psm1')
Import-Module (Join-Path $PSScriptRoot 'RestoreProvider.psm1')

$script:CoreCheckId = [System.Collections.Generic.HashSet[string]]::new([string[]]@('private-endpoint', 'private-dns', 'target-group', 'target-vnet', 'key-access', 'role', 'quota', 'region'), [System.StringComparer]::Ordinal)
$script:TokenPattern = '\A[a-z0-9][a-z0-9-]{0,63}\z'
$script:SegmentPattern = '\A[A-Za-z0-9._-]{1,90}\z'
$script:GuidPattern = '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z'
$script:ActionPattern = '\A[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)+\z'
$script:RegionPattern = '\A[a-z0-9]{2,40}\z'
$script:VaultApiVersion = '2026-07-01'
$script:ZoneLinkApiVersion = '2024-06-01'
$script:PermissionsApiVersion = '2022-04-01'
$script:UsagesApiVersion = '2026-04-01'
$script:TagsApiVersion = '2021-04-01'
$script:BlobZoneName = 'privatelink.blob.core.windows.net'
$script:QueueZoneName = 'privatelink.queue.core.windows.net'
$script:BackupZonePattern = '\Aprivatelink\.[a-z0-9]{1,20}\.backup\.windowsazure\.com\z'
$script:ZoneQuery = "resources | where type =~ 'microsoft.network/privatednszones' | where name =~ '$($script:BlobZoneName)' or name =~ '$($script:QueueZoneName)' or name matches regex @'^privatelink\.[a-z0-9]+\.backup\.windowsazure\.com$' | project id, name, resourceGroup"

function Get-PreflightMember {
    # A member of a dictionary or of an object by name, $null when it has none. An array comes back whole.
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

function Get-PreflightList {
    # The members of an array member, one by one (wrap the call in @() for a list); one value is a list of one and no value is an empty list.
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    $value = Get-PreflightMember -InputObject $InputObject -Name $Name
    if ($null -eq $value) { return }
    @($value)
}

function Get-PreflightText {
    # The text of a member when it is a string with something in it, $null otherwise.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    $value = Get-PreflightMember -InputObject $InputObject -Name $Name
    if ($value -is [string] -and -not [string]::IsNullOrWhiteSpace($value)) { return $value }
    $null
}

function ConvertTo-PreflightCheck {
    # A $null reason is a pass. The reason is an [object] because a $null bound to a [string] parameter becomes an empty string.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [AllowNull()][object]$Reason
    )

    $pass = $null -eq $Reason -or ($Reason -is [string] -and $Reason.Length -eq 0)
    [pscustomobject]@{ id = $Id; state = $(if ($pass) { 'pass' } else { 'unavailable' }); reason = $(if ($pass) { $null } else { [string]$Reason }) }
}

function ConvertFrom-PreflightId {
    # An Azure scope id as its parts, or $null when it is not one: /subscriptions/<guid>[/resourceGroups/<name>[/providers/<namespace>/<type>/<name>[/<type>/<name>]...]].
    # Every segment is ASCII (letters, digits, dot, underscore, hyphen), so no query, ampersand, percent sign, space, line feed or dot-dot passes.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string] -or $Value.Length -gt 800) { return $null }
    $parts = $Value.Split('/')
    if ($parts.Count -lt 3 -or $parts[0].Length -ne 0) { return $null }
    for ($index = 1; $index -lt $parts.Count; $index++) {
        if (-not [regex]::IsMatch($parts[$index], $script:SegmentPattern) -or $parts[$index].Trim('.').Length -eq 0) { return $null }
    }
    if (-not [string]::Equals($parts[1], 'subscriptions', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    if (-not [regex]::IsMatch($parts[2], $script:GuidPattern)) { return $null }
    $types = [System.Collections.Generic.List[string]]::new()
    $names = [System.Collections.Generic.List[string]]::new()
    $result = [pscustomobject]@{ Subscription = $parts[2]; ResourceGroup = $null; Namespace = $null; Type = $types; Name = $names }
    if ($parts.Count -eq 3) { return $result }
    if ($parts.Count -lt 5 -or -not [string]::Equals($parts[3], 'resourceGroups', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $result.ResourceGroup = $parts[4]
    if ($parts.Count -eq 5) { return $result }
    if ($parts.Count -lt 9 -or -not [string]::Equals($parts[5], 'providers', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    $result.Namespace = $parts[6]
    if (($parts.Count - 7) % 2 -ne 0) { return $null }
    for ($index = 7; $index -lt $parts.Count; $index += 2) {
        $types.Add($parts[$index])
        $names.Add($parts[$index + 1])
    }
    $result
}

function Test-PreflightResourceType {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][pscustomobject]$Parts,
        [Parameter(Mandatory)][string]$Namespace,
        [Parameter(Mandatory)][string]$Type
    )

    if ($null -eq $Parts -or $null -eq $Parts.Namespace -or $Parts.Type.Count -ne 1) { return $false }
    [string]::Equals($Parts.Namespace, $Namespace, [System.StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($Parts.Type[0], $Type, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-PreflightTwin {
    # The twin as the context gives it: the members of Context.Twin first, the older members of the context second.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $twin = Get-PreflightMember -InputObject $Context -Name 'Twin'
    $subscription = Get-PreflightText -InputObject $twin -Name 'SubscriptionId'
    if ($null -eq $subscription) { $subscription = Get-PreflightText -InputObject $Context -Name 'SubscriptionId' }
    $group = Get-PreflightText -InputObject $twin -Name 'ResourceGroup'
    if ($null -eq $group) { $group = Get-PreflightText -InputObject $Context -Name 'TwinRg' }
    $region = Get-PreflightText -InputObject $twin -Name 'Region'
    if ($null -eq $region) { $region = Get-PreflightText -InputObject $Context -Name 'Region' }
    [pscustomobject]@{ SubscriptionId = $subscription; ResourceGroup = $group; Region = $region; VnetId = (Get-PreflightText -InputObject $twin -Name 'VnetId') }
}

function ConvertTo-PreflightRegion {
    # A region as the service writes it (lower case, no spaces), or $null when the text cannot be one.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text) -or -not [regex]::IsMatch($Text, '\A[\x20-\x7E]+\z')) { return $null }
    $region = $Text.ToLowerInvariant().Replace(' ', '')
    if (-not [regex]::IsMatch($region, $script:RegionPattern)) { return $null }
    $region
}

function Test-PreflightActionCovered {
    # Azure RBAC matching: an action is covered when a role action matches it and no not-action does. * matches any text, / included; letters compare
    # ordinally without regard to case (a regex with IgnoreCase would also fold the Kelvin sign into k). The rule of Test-RoleCoversAction of the core-security group.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowEmptyCollection()][string[]]$RoleAction,
        [AllowEmptyCollection()][string[]]$NotAction,
        [Parameter(Mandatory)][string]$Action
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
            else {
                return $false
            }
        }
        while ($patternIndex -lt $Pattern.Length -and $Pattern[$patternIndex] -eq [char]'*') { $patternIndex++ }
        $patternIndex -eq $Pattern.Length
    }
    foreach ($excluded in $NotAction) {
        if (& $matchesGlob $excluded $Action) { return $false }
    }
    foreach ($allowed in $RoleAction) {
        if (& $matchesGlob $allowed $Action) { return $true }
    }
    $false
}

function Test-PreflightNotFound {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    $exception -is [ScanAzRestFailed] -and [string]::Equals([string]$exception.StatusCode, '404', [System.StringComparison]::Ordinal)
}

function Invoke-PreflightRead {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ApiVersion
    )

    Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $Path, $ApiVersion) -Method GET
}

function Get-PreflightVault {
    # Reads the vault of a check. Returns {Reason, Vault}: Reason is the token for a vault that cannot be read for a reason of the check itself
    # (no id, an id that is not a vault id, a vault that is not there); any other failure of the read is thrown.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [AllowNull()][object]$Entry
    )

    $id = Get-PreflightText -InputObject $Entry -Name 'VaultId'
    if ($null -eq $id) { return [pscustomobject]@{ Reason = 'vault-id-missing'; Vault = $null } }
    $parts = ConvertFrom-PreflightId -Value $id
    if (-not (Test-PreflightResourceType -Parts $parts -Namespace 'Microsoft.RecoveryServices' -Type 'vaults') -or $null -eq $parts.ResourceGroup) {
        return [pscustomobject]@{ Reason = 'vault-id-invalid'; Vault = $null }
    }
    try { $vault = Invoke-PreflightRead -Context $Context -Path $id -ApiVersion $script:VaultApiVersion }
    catch {
        if (Test-PreflightNotFound -ErrorRecord $_) { return [pscustomobject]@{ Reason = 'vault-not-found'; Vault = $null } }
        throw
    }
    if ($null -eq $vault) { throw [System.InvalidOperationException]::new('The vault answer is empty.') }
    [pscustomobject]@{ Reason = $null; Vault = $vault }
}

function Get-PreflightVaultNetwork {
    # What a vault says about its network: whether public access is denied (only the exact words Enabled and Disabled are read) and its private endpoint connections.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Vault)

    $properties = Get-PreflightMember -InputObject $Vault -Name 'properties'
    $public = Get-PreflightMember -InputObject $properties -Name 'publicNetworkAccess'
    if ($public -isnot [string] -or -not ([string]::Equals($public, 'Enabled', [System.StringComparison]::Ordinal) -or [string]::Equals($public, 'Disabled', [System.StringComparison]::Ordinal))) { throw [System.InvalidOperationException]::new('The vault does not say whether public network access is enabled.') }
    $connections = @(Get-PreflightList -InputObject $properties -Name 'privateEndpointConnections')
    $approved = 0
    foreach ($connection in $connections) {
        $state = Get-PreflightMember -InputObject (Get-PreflightMember -InputObject $connection -Name 'properties') -Name 'privateLinkServiceConnectionState'
        $status = Get-PreflightMember -InputObject $state -Name 'status'
        if ($status -is [string] -and [string]::Equals($status, 'Approved', [System.StringComparison]::Ordinal)) { $approved++ }
    }
    [pscustomobject]@{ PublicDenied = [string]::Equals($public, 'Disabled', [System.StringComparison]::Ordinal); Connections = $connections.Count; Approved = $approved }
}

function Test-PreflightPrivateEndpoint {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [AllowNull()][object]$Entry)

    $read = Get-PreflightVault -Context $Context -Entry $Entry
    if ($null -ne $read.Reason) { return $read.Reason }
    $network = Get-PreflightVaultNetwork -Vault $read.Vault
    if (-not $network.PublicDenied) { return $null }
    # With public access denied and no private endpoint, restores fail for every workload except Virtual Machines.
    $workload = Get-PreflightMember -InputObject $Entry -Name 'Workload'
    if ($workload -is [string] -and [string]::Equals($workload, 'vm', [System.StringComparison]::Ordinal)) { return $null }
    if ($network.Approved -gt 0) { return $null }
    if ($network.Connections -gt 0) { return 'private-endpoint-not-approved' }
    'no-private-endpoint'
}

function Get-PreflightZoneRow {
    # The zones that count: the rows of the Resource Graph answer with an ASCII name that is one of the three kinds and an id that is the id of that zone.
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$SubscriptionId)

    $graph = Invoke-ScanAzGraph -Context $Context -Query $script:ZoneQuery -SubscriptionId $SubscriptionId
    if ($graph.Truncated) { throw [System.InvalidOperationException]::new('The zone query did not return every row.') }
    $zones = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($row in $graph.Rows) {
        $name = Get-PreflightMember -InputObject $row -Name 'name'
        $id = Get-PreflightMember -InputObject $row -Name 'id'
        if ($name -isnot [string] -or -not [regex]::IsMatch($name, '\A[\x21-\x7E]+\z')) { continue }
        $parts = ConvertFrom-PreflightId -Value $id
        if (-not (Test-PreflightResourceType -Parts $parts -Namespace 'Microsoft.Network' -Type 'privateDnsZones') -or $null -eq $parts.ResourceGroup) { continue }
        if (-not [string]::Equals($parts.Name[0], $name, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $lower = $name.ToLowerInvariant()
        $kind = $(if ([string]::Equals($lower, $script:BlobZoneName, [System.StringComparison]::Ordinal)) { 'blob' } elseif ([string]::Equals($lower, $script:QueueZoneName, [System.StringComparison]::Ordinal)) { 'queue' } elseif ($lower -cmatch $script:BackupZonePattern) { 'backup' } else { $null })
        if ($null -ne $kind) { $zones.Add([pscustomobject]@{ Kind = $kind; Name = $lower; Id = $id }) }
    }
    , $zones.ToArray()
}

function Test-PreflightZoneLinked {
    # True when the virtual network is linked to the zone and the link is complete. A zone that is gone (404) is not linked; a list with a next page is not read.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$ZoneId, [Parameter(Mandatory)][string]$VnetId)

    try { $answer = Invoke-PreflightRead -Context $Context -Path ('{0}/virtualNetworkLinks' -f $ZoneId) -ApiVersion $script:ZoneLinkApiVersion }
    catch {
        if (Test-PreflightNotFound -ErrorRecord $_) { return $false }
        throw
    }
    if (-not [string]::IsNullOrEmpty([string](Get-PreflightMember -InputObject $answer -Name 'nextLink'))) { throw [System.InvalidOperationException]::new('A list of virtual network links has a next page.') }
    foreach ($link in @(Get-PreflightList -InputObject $answer -Name 'value')) {
        $properties = Get-PreflightMember -InputObject $link -Name 'properties'
        $linked = Get-PreflightMember -InputObject (Get-PreflightMember -InputObject $properties -Name 'virtualNetwork') -Name 'id'
        $state = Get-PreflightMember -InputObject $properties -Name 'virtualNetworkLinkState'
        if ($linked -is [string] -and [string]::Equals($linked, $VnetId, [System.StringComparison]::OrdinalIgnoreCase) -and $state -is [string] -and [string]::Equals($state, 'Completed', [System.StringComparison]::Ordinal)) { return $true }
    }
    $false
}

function Test-PreflightPrivateDnsZone {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [AllowNull()][object]$Entry)

    $read = Get-PreflightVault -Context $Context -Entry $Entry
    if ($null -ne $read.Reason) { return $read.Reason }
    $network = Get-PreflightVaultNetwork -Vault $read.Vault
    # The zones matter for a vault that is reached through an approved private endpoint with public access denied; the other cases are the private-endpoint check's.
    if (-not $network.PublicDenied -or $network.Approved -eq 0) { return $null }
    $twin = Get-PreflightTwin -Context $Context
    if ($null -eq $twin.VnetId) { return 'twin-network-unknown' }
    if ($null -eq $twin.SubscriptionId) { return 'twin-group-unknown' }
    $zones = Get-PreflightZoneRow -Context $Context -SubscriptionId $twin.SubscriptionId
    $backupName = Get-PreflightText -InputObject $Entry -Name 'BackupZone'
    foreach ($kind in @('backup', 'blob', 'queue')) {
        $candidates = @($zones | Where-Object { [string]::Equals($_.Kind, $kind, [System.StringComparison]::Ordinal) })
        if ([string]::Equals($kind, 'backup', [System.StringComparison]::Ordinal)) {
            if ($null -ne $backupName) { $candidates = @($candidates | Where-Object { [string]::Equals($_.Name, $backupName, [System.StringComparison]::OrdinalIgnoreCase) }) }
            elseif (@($candidates | ForEach-Object { $_.Name } | Sort-Object -Unique).Count -gt 1) { return 'backup-zone-ambiguous' }
        }
        if ($candidates.Count -eq 0) { return "zone-missing-$kind" }
        $linked = $false
        foreach ($zone in $candidates) {
            if (Test-PreflightZoneLinked -Context $Context -ZoneId $zone.Id -VnetId $twin.VnetId) { $linked = $true; break }
        }
        if (-not $linked) { return "zone-not-linked-$kind" }
    }
    $null
}

function Test-PreflightTargetGroup {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [AllowNull()][object]$Entry)

    $twin = Get-PreflightTwin -Context $Context
    $group = Get-PreflightText -InputObject $Entry -Name 'ResourceGroup'
    if ($null -eq $group) { $group = $twin.ResourceGroup }
    if ($null -eq $group) { return 'twin-group-unknown' }
    if ($null -eq (Get-PreflightText -InputObject $Context -Name 'SourceCellRg')) { return 'source-group-unknown' }
    $vaultGroup = $null
    $vaultId = Get-PreflightText -InputObject $Entry -Name 'VaultId'
    if ($null -ne $vaultId) { $vaultGroup = (ConvertFrom-PreflightId -Value $vaultId).ResourceGroup }
    $protected = Get-RestoreProtectedGroup -Context $Context -ProtectedResourceGroup @($vaultGroup)
    $name = $group.Trim().ToLowerInvariant()
    if ([string]::Equals($name, $protected[0], [System.StringComparison]::Ordinal)) { return 'source-group' }
    if (@($protected | Where-Object { [string]::Equals($_, $name, [System.StringComparison]::Ordinal) }).Count -gt 0) { return 'protected-group' }
    if (-not [regex]::IsMatch($group, $script:SegmentPattern) -or $group.Trim('.').Length -eq 0) { return 'group-invalid' }
    if ($null -eq $twin.SubscriptionId -or -not [regex]::IsMatch($twin.SubscriptionId, $script:GuidPattern)) { return 'twin-group-unknown' }
    try { $null = Invoke-PreflightRead -Context $Context -Path ('/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Resources/tags/default' -f $twin.SubscriptionId, $group) -ApiVersion $script:TagsApiVersion }
    catch {
        if (Test-PreflightNotFound -ErrorRecord $_) { return 'group-not-found' }
        throw
    }
    $null
}

function Test-PreflightTargetVnet {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $twin = Get-PreflightTwin -Context $Context
    if ($null -eq $twin.VnetId) { return 'twin-network-unknown' }
    $parts = ConvertFrom-PreflightId -Value $twin.VnetId
    if (-not (Test-PreflightResourceType -Parts $parts -Namespace 'Microsoft.Network' -Type 'virtualNetworks') -or $null -eq $parts.ResourceGroup) { return 'twin-network-invalid' }
    if ($null -eq $twin.ResourceGroup -or $null -eq $twin.SubscriptionId) { return 'twin-group-unknown' }
    $inGroup = [string]::Equals($parts.ResourceGroup, $twin.ResourceGroup.Trim(), [System.StringComparison]::OrdinalIgnoreCase)
    $inSubscription = [string]::Equals($parts.Subscription, $twin.SubscriptionId.Trim(), [System.StringComparison]::OrdinalIgnoreCase)
    if (-not $inGroup -or -not $inSubscription) { return 'network-outside-twin-group' }
    $null
}

function Test-PreflightKeyAccess {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Entry)

    $proof = Get-PreflightMember -InputObject $Entry -Name 'Proof'
    if ($proof -is [bool] -and $proof) { return $null }
    'no-proof'
}

function Get-PreflightRequirement {
    # The requirements of a role check as {Scope, Action[]}, or a token when the check does not hold a valid one.
    [CmdletBinding()]
    param([AllowNull()][object]$Entry)

    $given = @(Get-PreflightList -InputObject $Entry -Name 'Requirement')
    if ($given.Count -eq 0) {
        $scope = Get-PreflightMember -InputObject $Entry -Name 'Scope'
        $single = [pscustomobject]@{ Scope = $scope; Action = @(Get-PreflightList -InputObject $Entry -Name 'Action') }
        if ($null -eq $scope -and $single.Action.Count -eq 0) { return 'role-requirement-missing' }
        $given = @($single)
    }
    $requirements = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($item in $given) {
        $scope = Get-PreflightMember -InputObject $item -Name 'Scope'
        $actions = @(Get-PreflightList -InputObject $item -Name 'Action')
        if ($actions.Count -eq 0) { return 'role-requirement-missing' }
        if ($null -eq (ConvertFrom-PreflightId -Value $scope)) { return 'role-requirement-invalid' }
        foreach ($action in $actions) {
            if ($action -isnot [string] -or -not [regex]::IsMatch($action, $script:ActionPattern)) { return 'role-requirement-invalid' }
        }
        $requirements.Add([pscustomobject]@{ Scope = $scope; Action = [string[]]@($actions) })
    }
    , $requirements.ToArray()
}

function Test-PreflightRole {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [AllowNull()][object]$Entry)

    $requirements = Get-PreflightRequirement -Entry $Entry
    if ($requirements -is [string]) { return $requirements }
    $readable = Get-PreflightMember -InputObject $Entry -Name 'PermissionsReadOnResource'
    if ($null -ne $readable -and $readable -isnot [bool]) { return 'role-requirement-invalid' }
    if ($readable -is [bool] -and -not $readable) { return 'probe-unavailable' }
    foreach ($requirement in $requirements) {
        try { $answer = Invoke-PreflightRead -Context $Context -Path ('{0}/providers/Microsoft.Authorization/permissions' -f $requirement.Scope) -ApiVersion $script:PermissionsApiVersion }
        catch {
            if ($_.Exception -is [ScanAzRestFailed] -or $_.Exception -is [ScanAzRestRefused]) { return 'probe-unavailable' }
            throw
        }
        if ($null -eq $answer -or $null -eq (Get-PreflightMember -InputObject $answer -Name 'value')) { return 'probe-unavailable' }
        $entries = @(Get-PreflightList -InputObject $answer -Name 'value')
        foreach ($action in $requirement.Action) {
            $covered = $false
            foreach ($permission in $entries) {
                $allowed = [string[]]@(@(Get-PreflightList -InputObject $permission -Name 'actions') | ForEach-Object { [string]$_ })
                $excluded = [string[]]@(@(Get-PreflightList -InputObject $permission -Name 'notActions') | ForEach-Object { [string]$_ })
                if (Test-PreflightActionCovered -RoleAction $allowed -NotAction $excluded -Action $action) { $covered = $true; break }
            }
            if (-not $covered) { return 'action-not-granted' }
        }
    }
    $null
}

function Test-PreflightNumber {
    # True for a number that a JSON answer holds (an integer or a fraction); false for text, a boolean, null, a list and anything else.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal] -or $Value -is [System.Numerics.BigInteger]
}

function Get-PreflightUsage {
    # The headroom (limit minus current value) of the usage counters, by name without regard to letter case. A counter whose limit or current value is not a number has the headroom $null:
    # it is listed, and the check that needs it fails closed. A counter that is not listed has no entry.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, object]])]
    param([Parameter(Mandatory)][object]$Answer)

    $headroom = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($row in @(Get-PreflightList -InputObject $Answer -Name 'value')) {
        $name = Get-PreflightMember -InputObject (Get-PreflightMember -InputObject $row -Name 'name') -Name 'value'
        if ($name -isnot [string]) { continue }
        $limit = Get-PreflightMember -InputObject $row -Name 'limit'
        $current = Get-PreflightMember -InputObject $row -Name 'currentValue'
        $headroom[$name] = $(if ((Test-PreflightNumber -Value $limit) -and (Test-PreflightNumber -Value $current)) { [double]$limit - [double]$current } else { $null })
    }
    $headroom
}

function Test-PreflightQuota {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [AllowNull()][object]$Entry)

    $vcpu = Get-PreflightMember -InputObject $Entry -Name 'Vcpu'
    if ($null -eq $vcpu) { return 'vcpu-missing' }
    if (($vcpu -isnot [int] -and $vcpu -isnot [long]) -or $vcpu -lt 1) { return 'vcpu-invalid' }
    $twin = Get-PreflightTwin -Context $Context
    $regionText = Get-PreflightText -InputObject $Entry -Name 'Region'
    if ($null -eq $regionText) { $regionText = $twin.Region }
    if ($null -eq $regionText) { return 'region-unknown' }
    $region = ConvertTo-PreflightRegion -Text $regionText
    if ($null -eq $region) { return 'region-invalid' }
    $family = Get-PreflightText -InputObject $Entry -Name 'Family'
    if ($null -ne $family -and -not [regex]::IsMatch($family, '\A[A-Za-z0-9_]{1,64}\z')) { return 'family-unknown' }
    $known = Get-PreflightMember -InputObject $Entry -Name 'QuotaName'
    if ($null -ne $known) {
        $names = [string[]]@(@(Get-PreflightList -InputObject $Entry -Name 'QuotaName') | ForEach-Object { [string]$_ })
        if (@($names | Where-Object { [string]::Equals($_, 'cores', [System.StringComparison]::Ordinal) }).Count -eq 0) { return 'quota-names-unknown' }
        if ($null -ne $family -and @($names | Where-Object { [string]::Equals($_, $family, [System.StringComparison]::OrdinalIgnoreCase) }).Count -eq 0) { return 'family-unknown' }
    }
    if ($null -eq $twin.SubscriptionId -or -not [regex]::IsMatch($twin.SubscriptionId, $script:GuidPattern)) { return 'twin-group-unknown' }
    $answer = Invoke-PreflightRead -Context $Context -Path ('/subscriptions/{0}/providers/Microsoft.Compute/locations/{1}/usages' -f $twin.SubscriptionId, $region) -ApiVersion $script:UsagesApiVersion
    if ($null -eq $answer) { throw [System.InvalidOperationException]::new('The usages answer is empty.') }
    $headroom = Get-PreflightUsage -Answer $answer
    if (-not $headroom.ContainsKey('cores')) { return 'quota-unknown' }
    if ($null -eq $headroom['cores']) { throw [System.InvalidOperationException]::new('The counter cores has no limit and current value that are numbers.') }
    if ($headroom['cores'] -lt $vcpu) { return 'quota-insufficient-cores' }
    if ($null -ne $family) {
        if (-not $headroom.ContainsKey($family)) { return 'family-unknown' }
        if ($null -eq $headroom[$family]) { throw [System.InvalidOperationException]::new('The counter of the family has no limit and current value that are numbers.') }
        if ($headroom[$family] -lt $vcpu) { return 'quota-insufficient-family' }
    }
    $null
}

function Test-PreflightRegion {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [AllowNull()][object]$Entry)

    $twin = Get-PreflightTwin -Context $Context
    if ($null -eq $twin.Region) { return 'twin-region-unknown' }
    $twinRegion = ConvertTo-PreflightRegion -Text $twin.Region
    if ($null -eq $twinRegion) { return 'twin-region-unknown' }
    $sourceText = Get-PreflightText -InputObject $Entry -Name 'SourceRegion'
    if ($null -eq $sourceText) {
        $read = Get-PreflightVault -Context $Context -Entry $Entry
        if ($null -ne $read.Reason) { return $(if ([string]::Equals($read.Reason, 'vault-id-missing', [System.StringComparison]::Ordinal)) { 'source-region-unknown' } else { $read.Reason }) }
        $sourceText = Get-PreflightText -InputObject $read.Vault -Name 'location'
    }
    $sourceRegion = ConvertTo-PreflightRegion -Text $sourceText
    if ($null -eq $sourceRegion) { return 'source-region-unknown' }
    if (-not [string]::Equals($sourceRegion, $twinRegion, [System.StringComparison]::Ordinal)) { return 'region-mismatch' }
    $null
}

function Get-PreflightExtensionReason {
    # Runs the Test script block of an id that nobody owns, once, with the context and the entry. Only an answer that is plainly a pass or an unavailable passes;
    # an unavailable answer keeps its reason when that is a token and gets check-failed otherwise.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [AllowNull()][object]$Entry, [Parameter(Mandatory)][scriptblock]$Test)

    $answers = @(& $Test $Context $Entry)
    if ($answers.Count -ne 1) { return 'check-error' }
    $answer = $answers[0]
    if ($answer -is [bool]) { return $(if ($answer) { $null } else { 'check-failed' }) }
    if ($answer -is [System.Collections.IDictionary] -or $answer -is [System.Management.Automation.PSCustomObject]) {
        $state = Get-PreflightMember -InputObject $answer -Name 'state'
        if ($state -is [string] -and [string]::Equals($state, 'pass', [System.StringComparison]::Ordinal)) { return $null }
        if ($state -is [string] -and [string]::Equals($state, 'unavailable', [System.StringComparison]::Ordinal)) {
            $reason = Get-PreflightMember -InputObject $answer -Name 'reason'
            return $(if ($reason -is [string] -and [regex]::IsMatch($reason, $script:TokenPattern)) { $reason } else { 'check-failed' })
        }
    }
    'check-error'
}

function Get-PreflightEntryId {
    # The id of an entry (an id string, or a dictionary or an object with an Id that is a string), or $null when the entry holds none that is a token.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Entry)

    $id = $(if ($Entry -is [string]) { $Entry } else { Get-PreflightMember -InputObject $Entry -Name 'Id' })
    if ($id -is [string] -and [regex]::IsMatch($id, $script:TokenPattern)) { return $id }
    $null
}

function Get-PreflightReason {
    # The reason of one entry: $null for a pass, a token for an unavailable check. An exception of a check is never thrown out of here.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Id, [AllowNull()][object]$Entry)

    $test = $(if ($Entry -isnot [string]) { Get-PreflightMember -InputObject $Entry -Name 'Test' } else { $null })
    try {
        if ($script:CoreCheckId.Contains($Id)) {
            if ($null -ne $test) { return 'core-id-reserved' }
            if ([string]::Equals($Id, 'private-endpoint', [System.StringComparison]::Ordinal)) { return (Test-PreflightPrivateEndpoint -Context $Context -Entry $Entry) }
            if ([string]::Equals($Id, 'private-dns', [System.StringComparison]::Ordinal)) { return (Test-PreflightPrivateDnsZone -Context $Context -Entry $Entry) }
            if ([string]::Equals($Id, 'target-group', [System.StringComparison]::Ordinal)) { return (Test-PreflightTargetGroup -Context $Context -Entry $Entry) }
            if ([string]::Equals($Id, 'target-vnet', [System.StringComparison]::Ordinal)) { return (Test-PreflightTargetVnet -Context $Context) }
            if ([string]::Equals($Id, 'key-access', [System.StringComparison]::Ordinal)) { return (Test-PreflightKeyAccess -Entry $Entry) }
            if ([string]::Equals($Id, 'role', [System.StringComparison]::Ordinal)) { return (Test-PreflightRole -Context $Context -Entry $Entry) }
            if ([string]::Equals($Id, 'quota', [System.StringComparison]::Ordinal)) { return (Test-PreflightQuota -Context $Context -Entry $Entry) }
            if ([string]::Equals($Id, 'region', [System.StringComparison]::Ordinal)) { return (Test-PreflightRegion -Context $Context -Entry $Entry) }
        }
        if ($null -eq $test) { return 'check-unknown' }
        if ($test -isnot [scriptblock]) { return 'check-invalid' }
        Get-PreflightExtensionReason -Context $Context -Entry $Entry -Test $test
    }
    catch {
        if ($_.Exception -is [ScanDeadlineExceeded]) { return 'timeout' }
        'check-error'
    }
}

function Test-RestorePreflight {
    <#
    .SYNOPSIS
        Runs the checks of a restore before it creates anything and answers {checks[{id, state, reason}]} in the order of the input.

    .DESCRIPTION
        Never throws for a check and sends only reads: a check that errors is unavailable with the reason check-error, and a deadline that has passed is
        unavailable with the reason timeout. See the module help for the core ids and the extension point.

    .PARAMETER Context
        The restore context: SourceCellRg, SubscriptionId, DeadlineUtc, Twin{SubscriptionId, ResourceGroup, Region, VnetId} and Restore.RestoredRefs.

    .PARAMETER Checks
        Ids, or dictionaries and objects with an Id and the inputs of the check.

    .EXAMPLE
        Test-RestorePreflight -Context $context -Checks @('target-vnet', @{ Id = 'quota'; Vcpu = 4 })
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Checks
    )

    $answers = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($entry in $Checks) {
        $id = Get-PreflightEntryId -Entry $entry
        if ($null -eq $id) {
            $answers.Add((ConvertTo-PreflightCheck -Id 'invalid-check' -Reason 'check-invalid'))
            continue
        }
        $answers.Add((ConvertTo-PreflightCheck -Id $id -Reason (Get-PreflightReason -Context $Context -Id $id -Entry $entry)))
    }
    [pscustomobject]@{ checks = $answers.ToArray() }
}

Export-ModuleMember -Function Test-RestorePreflight
