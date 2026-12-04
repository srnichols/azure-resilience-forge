#Requires -Version 7.4

# The shared world of the stage integration tests of the protection-posture group: what PostureStageIntegration.Tests.ps1 runs the eight real modules over (the gate and
# telemetry tests and the fixture drill that use it too are not part of this repository yet). Dot-source it AFTER tests/protection-posture/_common.ps1 and
# tests/protection-posture/fixtures/restore-readiness/PostureTestSupport.ps1 (the fake az and the reply builders). It defines functions only and changes nothing when it
# is loaded. Every id, name and subscription is made up (the all-zero subscription ids of PostureTestSupport.ps1); the data is synthetic, built from the shapes that the
# fixtures show (reader/vault-api/*, restore-readiness/item-row.json and recovery-points.json).
#
# A world is one hashtable: the vaults of a subscription with their facts, the protected items, the recovery points, the evidence account, the failed backup jobs, a
# switch that denies every read (HTTP 403) and the replies that the fake az gives. The real libraries and the real scripts run over it: nothing here replaces a
# function of a library, so a fact word that the real Get-VaultFacts never writes cannot be fed through it (Use-PostureWorldFactsDouble is the one door for that).
#
#   Build-PostureWorld                a new, empty world
#   Add-PostureWorldVault             a vault (a Recovery Services vault or a Backup vault) with the facts of its spec; the defaults are the CLEAN world
#   Add-PostureWorldItem              a protected VM item of a vault (a Resource Graph row and the reply of its recovery point list)
#   Add-PostureWorldJob               a failed backup job row (the inventory reads it)
#   Add-PostureWorldEvidence          the container list of an evidence storage account (air-gap-pattern)
#   Deny-PostureWorld                 every call is answered 403 (a denied read)
#   Build-PostureWorldAzState         the State for Install-PostureFakeAz: the router of the world, the calls and the violations
#   Build-PostureWorldContext         the StageContext of one run (New-StageContext, no stub, no hand-built object)
#   Get-PostureWorldRow               the profile rows of the eight modules for a CELL type, a profile file and the options of a test
#   Invoke-PostureProtectRun          the run: rows, context, Invoke-StageModules over the real folder, the gate decision and the applied overrides
#   Invoke-PostureModuleRun           one module of the eight over a world (optionally with a planted facts answer), for the word tests
#   Get-PostureWorldFacts             the real facts of a world as a copy that a test may change; Edit-PostureWorldFact changes one member of it
#   Use-PostureWorldFactsDouble       a global Get-VaultFacts that answers what a test plants, with forwarders for the other three shared functions
#   Build-PostureWorldOverride        an override whose dates come from the clock of the run
#   Get-PostureWorldColumnDecision    the decision that the columns of the StageModuleResults entries give (what the telemetry shows)
#   Get-PostureGateCase               the rows R01 to R16 of the gate matrix (the world, the profile, the answer that each must give)
#   Build-PostureOneVaultWorld, Build-PostureGateWorld, Build-PostureWrapperRoot, Build-PostureRowOverride
#                                     the worlds, the root of wrapper scripts and the overrides of those rows
#   Invoke-PostureGateCase            one row of the matrix, once: the run, the decision, the report and the columns (the gate test and the fixture drill call it)
#   Build-PostureFullWorld            a world in which every read of the eight modules happens (the call set that a live read checks against)

function Get-PostureWorldModuleId {
    <# The eight modules of the protection-posture group in the order of a run (ordinal by id). The protect folder of master holds the modules of other groups too; none of them is a row here. #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    [string[]]@('air-gap-pattern', 'recoverability-inventory', 'restore-readiness', 'vault-cmk', 'vault-immutability', 'vault-network', 'vault-resource-guard', 'vault-soft-delete')
}

function Get-PostureWorldRepoRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', '..'))
}

function Build-PostureWorld {
    <#
    .SYNOPSIS
        A new, empty world. The members hold the data of the world; Sync-PostureWorld (called by every Add function) turns it into the replies of the fake az.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $root = Get-PostureWorldRepoRoot
    $support = Join-Path $root 'tests' 'protection-posture' 'fixtures' 'restore-readiness'
    @{
        Vault                 = [System.Collections.Generic.List[object]]::new()
        Item                  = [System.Collections.Generic.List[object]]::new()
        Job                   = [System.Collections.Generic.List[object]]::new()
        PointReply            = @{}
        ProxyReply            = @{}
        ContainerReply        = @{}
        VaultGetReply         = @{}
        KeyVaultRow           = [System.Collections.Generic.List[object]]::new()
        SubscriptionContinued = $false
        DenyAll               = $false
        DenyReply             = (New-PostureFailReply -Phrase 'Forbidden' -Code 'AuthorizationFailed')
        # The virtual networks of the twin group: none (the one read that the context of a standalone call makes).
        VnetReply             = (New-PostureRestReply -Body ([ordered]@{ value = @() }))
        # The replies that the router gives, rebuilt by Sync-PostureWorld.
        VaultListRow          = @()
        InventoryRow          = @()
        SubscriptionReply     = $null
        ItemRowText           = [System.IO.File]::ReadAllText((Join-Path $support 'item-row.json'))
        PointList             = (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $support 'recovery-points.json')))).lists
    }
}

function Get-PostureWorldVaultSpec {
    <#
    .SYNOPSIS
        The spec of a vault of the CLEAN world: immutability Locked, a Resource Guard in another subscription of the caller, soft delete always on for 14 days, public access
        disabled with one approved private endpoint, a geo-redundant vault with Cross Region and Cross Subscription Restore enabled, a platform-managed key.
    .DESCRIPTION
        Immutability $null leaves the member out of the answer (the facts library reads it as Disabled, evidence absent). Guard is None, same-subscription,
        different-subscription, different-tenant-inferred or unknown (a guard in a subscription that the caller cannot see, with a subscription list that has a continuation).
        SoftDelete is AlwaysOn, On or Off (a Recovery Services vault writes AlwaysON, Enabled or Disabled). PublicAccess and ApprovedEndpoints are for a Recovery Services vault only.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([hashtable]$Override = @{})

    $spec = @{
        Name              = 'rsv-world-1'
        Kind              = 'RecoveryServices'
        Region            = 'westus'
        Subscription      = 'vault'
        Immutability      = 'Locked'
        SoftDelete        = 'AlwaysOn'
        RetentionDays     = 14
        PublicAccess      = 'Disabled'
        ApprovedEndpoints = 1
        Redundancy        = 'GeoRedundant'
        CrossRegion       = 'Enabled'
        CrossSubscription = 'Enabled'
        Guard             = 'different-subscription'
        KeyUri            = ''
    }
    foreach ($key in $Override.Keys) { $spec[[string]$key] = $Override[$key] }
    $spec
}

function ConvertTo-PostureWorldVaultRow {
    # The Resource Graph row of a vault, as the real Get-VaultFacts reads it (the paths of the documented properties and of the row in reader/vault-api/vaults.json).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Spec, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$SubscriptionId)

    if ($Spec.Kind -ceq 'Backup') {
        $security = [ordered]@{}
        if ($null -ne $Spec.Immutability) { $security['immutabilitySettings'] = [ordered]@{ state = $Spec.Immutability } }
        $security['softDeleteSettings'] = [ordered]@{ state = $Spec.SoftDelete; retentionDurationInDays = $Spec.RetentionDays }
        if (-not [string]::IsNullOrEmpty($Spec.KeyUri)) { $security['encryptionSettings'] = [ordered]@{ state = 'Enabled'; keyVaultProperties = [ordered]@{ keyUri = $Spec.KeyUri } } }
        $properties = [ordered]@{
            provisioningState = 'Succeeded'
            securitySettings  = $security
            storageSettings   = @([ordered]@{ datastoreType = 'VaultStore'; type = $Spec.Redundancy })
            featureSettings   = [ordered]@{
                crossRegionRestoreSettings       = [ordered]@{ state = $Spec.CrossRegion }
                crossSubscriptionRestoreSettings = [ordered]@{ state = $Spec.CrossSubscription }
            }
        }
        $type = 'microsoft.dataprotection/backupvaults'
    }
    else {
        $softDelete = switch -CaseSensitive ([string]$Spec.SoftDelete) { 'AlwaysOn' { 'AlwaysON' } 'On' { 'Enabled' } default { 'Disabled' } }
        $security = [ordered]@{ multiUserAuthorization = $(if ($Spec.Guard -ceq 'None') { 'Disabled' } else { 'Enabled' }) }
        if ($null -ne $Spec.Immutability) { $security['immutabilitySettings'] = [ordered]@{ state = $Spec.Immutability } }
        $security['softDeleteSettings'] = [ordered]@{ softDeleteState = $softDelete; enhancedSecurityState = 'Enabled'; softDeleteRetentionPeriodInDays = $Spec.RetentionDays }
        $connection = [System.Collections.Generic.List[object]]::new()
        for ($index = 0; $index -lt [int]$Spec.ApprovedEndpoints; $index++) {
            $connection.Add([ordered]@{ properties = [ordered]@{ privateLinkServiceConnectionState = [ordered]@{ status = 'Approved' } } })
        }
        $properties = [ordered]@{
            provisioningState          = 'Succeeded'
            publicNetworkAccess        = $Spec.PublicAccess
            privateEndpointConnections = [object[]]$connection.ToArray()
            redundancySettings         = [ordered]@{ standardTierStorageRedundancy = $Spec.Redundancy; crossRegionRestore = $Spec.CrossRegion }
            restoreSettings            = [ordered]@{ crossSubscriptionRestoreSettings = [ordered]@{ crossSubscriptionRestoreState = $Spec.CrossSubscription } }
            securitySettings           = $security
        }
        if (-not [string]::IsNullOrEmpty($Spec.KeyUri)) { $properties['encryption'] = [ordered]@{ keyVaultProperties = [ordered]@{ keyUri = $Spec.KeyUri }; infrastructureEncryption = 'Enabled' } }
        $type = 'microsoft.recoveryservices/vaults'
    }
    [pscustomobject][ordered]@{ id = $Id; name = $Spec.Name; type = $type; location = $Spec.Region; subscriptionId = $SubscriptionId; properties = [pscustomobject]$properties }
}

function Sync-PostureWorld {
    # Rebuilds the replies of the world from its data: the subscription list and the rows of the Graph queries.
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][hashtable]$World)

    $subscription = Get-PostureTestSubscription
    $list = @(foreach ($name in @('vault', 'workload', 'twin', 'guard')) { [ordered]@{ subscriptionId = $subscription[$name]; displayName = "example $name"; state = 'Enabled' } })
    $body = [ordered]@{ value = $list }
    if ($World.SubscriptionContinued) { $body['nextLink'] = 'https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=page-two' }
    $World.SubscriptionReply = New-PostureRestReply -Body $body
    $World.VaultListRow = [object[]]@($World.Vault | ForEach-Object { $_.Row })
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $World.Item) { $rows.Add($entry.Row) }
    foreach ($job in $World.Job) { $rows.Add($job) }
    $World.InventoryRow = [object[]]$rows.ToArray()
}

function Add-PostureWorldVault {
    <#
    .SYNOPSIS
        Adds a vault to the world: its Graph row, its Resource Guard proxy list and its ARM document. Returns the entry {Id, Name, SubscriptionId, Spec, Row}.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$World, [hashtable]$Spec = (Get-PostureWorldVaultSpec))

    $subscription = Get-PostureTestSubscription
    $subscriptionId = $subscription[[string]$Spec.Subscription]
    $kind = if ($Spec.Kind -ceq 'Backup') { 'bvault' } else { 'rsv' }
    $id = New-PostureTestResourceId -Kind $kind -Name ([string]$Spec.Name) -Subscription $subscriptionId
    $row = ConvertTo-PostureWorldVaultRow -Spec $Spec -Id $id -SubscriptionId $subscriptionId
    # The proxy list is the one that the posture test support builds from a vault with a resourceGuard fact; a guard that is 'unknown' sits in a subscription that the caller
    # cannot list, and the subscription list has a continuation, so that nobody can say whether it is another tenant.
    $guard = if ($Spec.Guard -ceq 'unknown') { 'different-tenant-inferred' } else { [string]$Spec.Guard }
    $state = if ($Spec.Guard -ceq 'None') { 'None' } else { 'Enabled' }
    $shadow = [pscustomobject]@{ id = $id; subscriptionId = $subscriptionId; facts = [pscustomobject]@{ resourceGuard = [pscustomobject]@{ state = $state; isolation = $guard } } }
    $World.ProxyReply[$id.ToLowerInvariant()] = New-PostureProxyReply -Vault $shadow
    if ($Spec.Guard -ceq 'unknown') { $World.SubscriptionContinued = $true }
    $World.VaultGetReply[$id.ToLowerInvariant()] = New-PostureRestReply -Body ([ordered]@{ id = $id; name = $Spec.Name; type = $row.type; location = $Spec.Region; properties = $row.properties })
    $entry = [pscustomobject]@{ Id = $id; Name = [string]$Spec.Name; SubscriptionId = $subscriptionId; Spec = $Spec; Row = $row }
    $World.Vault.Add($entry)
    Sync-PostureWorld -World $World
    $entry
}

function Add-PostureWorldItem {
    <#
    .SYNOPSIS
        Adds a protected VM item to a vault of the world (by the name of the vault): the Resource Graph row, and the reply of its recovery point list. Points is a name of
        recovery-points.json (vault-and-snapshot, vault-only, snapshot-only, ...) or forbidden, server-error or not-json. Source names the subscription of the VM that it
        protects. NonVm marks an item that is not an Azure VM item (the vault-network count and the air-gap items see it; the VM query of restore-readiness does not).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][hashtable]$World,
        [Parameter(Mandatory)][string]$VaultName,
        [Parameter(Mandatory)][string]$Name,
        [string]$Source = 'workload',
        [string]$Points = 'vault-and-snapshot',
        [string]$Protection = 'ProtectionConfigured',
        [switch]$NonVm
    )

    $vault = @($World.Vault | Where-Object { [string]::Equals($_.Name, $VaultName, [System.StringComparison]::Ordinal) })[0]
    if ($null -eq $vault) { throw "the world has no vault named '$VaultName'" }
    $subscription = Get-PostureTestSubscription
    $itemId = New-PostureTestResourceId -Kind item -Name $Name -Subscription $vault.SubscriptionId -VaultName $VaultName
    $vmId = New-PostureTestResourceId -Kind vm -Name $Name -Subscription $subscription[$Source] -ResourceGroup 'rg-source-example'
    $text = $World.ItemRowText.Replace('{itemId}', $itemId).Replace('{vmName}', $Name).Replace('{sourceResourceId}', $vmId)
    $row = (ConvertFrom-Json -InputObject $text).row
    $row.properties.currentProtectionState = $Protection
    if ($NonVm) { $row.properties.backupManagementType = 'AzureWorkload' }
    $reply = switch -CaseSensitive ($Points) {
        'forbidden' { New-PostureFailReply -Phrase 'Forbidden' -Code 'AuthorizationFailed' }
        'server-error' { New-PostureFailReply -Phrase 'Internal Server Error' -Code 'InternalServerError' }
        'not-json' { @{ ExitCode = 0; Output = @('this is not json') } }
        default { New-PostureRestReply -Body $World.PointList.$Points }
    }
    $World.PointReply[$itemId] = $reply
    $entry = [pscustomobject]@{ Id = $itemId; Vault = $vault.Id; VaultKey = $vault.Id.ToLowerInvariant(); Name = $Name; Row = $row; NonVm = [bool]$NonVm; SourceId = $vmId }
    $World.Item.Add($entry)
    Sync-PostureWorld -World $World
    $entry
}

function Add-PostureWorldJob {
    <# A failed backup job row of a vault, as the inventory query selects it (the operation Backup and the status Failed, in the spelling of the service). #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$World, [Parameter(Mandatory)][string]$VaultName, [Parameter(Mandatory)][string]$ItemName)

    $vault = @($World.Vault | Where-Object { [string]::Equals($_.Name, $VaultName, [System.StringComparison]::Ordinal) })[0]
    if ($null -eq $vault) { throw "the world has no vault named '$VaultName'" }
    $row = [pscustomobject][ordered]@{
        id         = "$($vault.Id)/backupJobs/job-$ItemName"
        name       = "job-$ItemName"
        type       = 'microsoft.recoveryservices/vaults/backupjobs'
        location   = $vault.Spec.Region
        properties = [pscustomobject][ordered]@{ operation = 'Backup'; status = 'Failed'; entityFriendlyName = $ItemName; backupManagementType = 'AzureIaasVM'; startTime = '2026-11-12T01:00:00Z' }
    }
    $World.Job.Add($row)
    Sync-PostureWorld -World $World
    $row
}

function Add-PostureWorldEvidence {
    <#
    .SYNOPSIS
        Adds the evidence storage account of air-gap-pattern with the reply of its container list: List is a name of air-gap/containers.json, or forbidden. Returns the account id.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][hashtable]$World, [Parameter(Mandatory)][string]$List)

    $subscription = Get-PostureTestSubscription
    $accountId = New-PostureTestResourceId -Kind storage -Name 'stevidence001' -Subscription $subscription['other']
    $containers = (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path (Get-PostureWorldRepoRoot) 'tests' 'protection-posture' 'fixtures' 'air-gap' 'containers.json')))).lists
    $World.ContainerReply[$accountId] = if ($List -ceq 'forbidden') { New-PostureFailReply -Phrase 'Forbidden' -Code 'AuthorizationFailed' } else { New-PostureRestReply -Body $containers.$List }
    $accountId
}

function Deny-PostureWorld {
    <# Every call of the world is answered 403: a caller with no role at all. #>
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][hashtable]$World)

    $World.DenyAll = $true
}

function Build-PostureWorldRouter {
    <#
    .SYNOPSIS
        The handler of the fake az for a world: it answers the Resource Graph queries by the text that they hold and the GET calls by their path, and returns $null for
        anything else (which the fake records as unanswered, so a call that the world does not know fails the test).
    .DESCRIPTION
        The script block is a closure over the world and calls no function of the test: code that the fake az runs cannot see them. It holds plain lookups only.
    #>
    [CmdletBinding()]
    [OutputType([scriptblock])]
    param([Parameter(Mandatory)][hashtable]$World)

    $data = $World
    ({
            param($call)
            if ($data.DenyAll) { return $data.DenyReply }
            $graph = {
                param($rows)
                $list = @($rows)
                @{ ExitCode = 0; Output = @((ConvertTo-Json -InputObject ([ordered]@{ count = $list.Count; data = $list; totalRecords = $list.Count; resultTruncated = 'false' }) -Depth 30 -Compress)) }
            }
            $graphUrl = 'https://management.azure.com/providers/Microsoft.ResourceGraph/resources?api-version=2022-10-01'
            if ([string]::Equals($call.Method, 'POST', [System.StringComparison]::Ordinal) -and [string]::Equals($call.Url, $graphUrl, [System.StringComparison]::Ordinal)) {
                $query = [string](ConvertFrom-Json -InputObject $call.Body).query
                $lower = $query.ToLowerInvariant()
                if ($lower.Contains('microsoft.keyvault/vaults')) { return (& $graph $data.KeyVaultRow.ToArray()) }
                if ($lower.Contains('backuppolicies')) { return (& $graph @()) }
                if ($lower.Contains('backupjobs')) { return (& $graph $data.InventoryRow) }
                if ($lower -match '\A\s*resources\b') {
                    $wanted = [regex]::Matches($query, "'(?<id>/subscriptions/[^']+)'")
                    if ($lower.Contains('id in~') -and $wanted.Count -gt 0) {
                        $keys = @($wanted | ForEach-Object { $_.Groups['id'].Value.ToLowerInvariant() })
                        return (& $graph @($data.VaultListRow | Where-Object { $keys -contains ([string]$_.id).ToLowerInvariant() }))
                    }
                    return (& $graph $data.VaultListRow)
                }
                $vaultMatch = [regex]::Match($query, "startswith '(?<id>/subscriptions/[^']+)/'", [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
                if ($vaultMatch.Success) {
                    $key = $vaultMatch.Groups['id'].Value.ToLowerInvariant()
                    $mine = @($data.Item | Where-Object { $_.VaultKey -ceq $key })
                    if ($lower.Contains('summarize')) { return (& $graph @([ordered]@{ items = $mine.Count; nonVm = @($mine | Where-Object { $_.NonVm }).Count })) }
                    # restore-readiness asks for the Azure VM items only (backupManagementType =~ AzureIaasVM); air-gap-pattern asks for every item that has an Azure source (in~).
                    if ($query.Contains("=~ 'AzureIaasVM'")) { $mine = @($mine | Where-Object { -not $_.NonVm }) }
                    return (& $graph @($mine | ForEach-Object { $_.Row }))
                }
                return $null
            }
            if ([string]::Equals($call.Method, 'GET', [System.StringComparison]::Ordinal)) {
                $proxy = [regex]::Match($call.Url, '\Ahttps://management\.azure\.com(?<id>/subscriptions/[^?]+)/backupResourceGuardProxies\?api-version=[0-9a-z.-]+\z')
                if ($proxy.Success) { return $data.ProxyReply[$proxy.Groups['id'].Value.ToLowerInvariant()] }
                if ([string]::Equals($call.Url, 'https://management.azure.com/subscriptions?api-version=2022-12-01', [System.StringComparison]::Ordinal)) { return $data.SubscriptionReply }
                $point = [regex]::Match($call.Url, '\Ahttps://management\.azure\.com(?<item>/subscriptions/[^?]+)/recoveryPoints\?api-version=2026-10-01\z')
                if ($point.Success) { return $data.PointReply[$point.Groups['item'].Value] }
                $container = [regex]::Match($call.Url, '\Ahttps://management\.azure\.com(?<account>/subscriptions/[^?]+)/blobServices/default/containers\?api-version=2025-01-01\z')
                if ($container.Success -and $data.ContainerReply.ContainsKey($container.Groups['account'].Value)) { return $data.ContainerReply[$container.Groups['account'].Value] }
                $vnet = [regex]::Match($call.Url, '\A(?:https://management\.azure\.com)?/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Network/virtualNetworks\?api-version=[0-9a-z.-]+\z')
                if ($vnet.Success) { return $data.VnetReply }
                $vault = [regex]::Match($call.Url, '\A(?:https://management\.azure\.com)?(?<id>/subscriptions/[^?]+/providers/Microsoft\.(?:RecoveryServices/vaults|DataProtection/backupVaults)/[^/?]+)\?api-version=2026-07-01\z')
                if ($vault.Success) { return $data.VaultGetReply[$vault.Groups['id'].Value.ToLowerInvariant()] }
            }
            $null
        }.GetNewClosure())
}

function Build-PostureWorldAzState {
    <# The State that Install-PostureFakeAz takes: the calls, the violations, the unanswered calls and the router of the world. #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][hashtable]$World)

    @{
        Calls      = [System.Collections.Generic.List[object]]::new()
        Violations = [System.Collections.Generic.List[string]]::new()
        Unanswered = [System.Collections.Generic.List[string]]::new()
        Handler    = (Build-PostureWorldRouter -World $World)
    }
}

function Build-PostureWorldContext {
    <#
    .SYNOPSIS
        The StageContext of one run, built by the real New-StageContext. The run is in the subscription of the vaults (the placeholder source group, so that the real
        Get-VaultFacts reads every vault of the subscription), with a twin network id of the twin group so that the context makes no read of its own. -RunId names the run
        (a fresh one by default; the driver hook needs the shape dr-yyyymmdd-xxxxxxxx).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ArtifactsDir,
        [string]$CellType = 'validation-twin',
        [object]$Manifest,
        [string]$Region = 'westus',
        [string]$SourceGroup = 'posture-scope',
        [string]$RunId = ('pw-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
    )

    $subscription = (Get-PostureTestSubscription)['vault']
    $arguments = @{
        Stage          = 'protect'
        RunId          = $RunId
        SubscriptionId = $subscription
        Region         = $Region
        SourceCellRg   = $SourceGroup
        TwinRg         = 'rg-twin-example'
        CellType       = $CellType
        ArtifactsDir   = $ArtifactsDir
        DeadlineUtc    = [datetime]::UtcNow.AddMinutes(10)
        Stage1Result   = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "/subscriptions/$subscription/resourceGroups/rg-twin-example/providers/Microsoft.Network/virtualNetworks/vnet-example" } } }
    }
    if ($PSBoundParameters.ContainsKey('Manifest') -and $null -ne $Manifest) { $arguments['Manifest'] = $Manifest }
    New-StageContext @arguments
}

function Build-PostureWorldManifest {
    <# A manifest that names the backup provider of the source (spec.source.backupProvider), the member that every module reads. #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Provider)

    [pscustomobject]@{ spec = [pscustomobject]@{ source = [pscustomobject]@{ backupProvider = $Provider } } }
}

function Get-PostureWorldRow {
    <#
    .SYNOPSIS
        The profile rows of the eight modules, from the real Resolve-StageProfile (the descriptors of the catalog, an optional profile file of fixtures/profiles) and
        the options of a test. Call it inside @(): the rows come back one by one.
    .DESCRIPTION
        -Option maps a module id to the options to set on its row (a clock-dependent override, the vault limit). -HistoryPath names the drill history of the inventory.
        useTwinContext is false on restore-readiness and air-gap-pattern unless -TwinContext is given: that is what a standalone call and a live run do, and
        the context of a run is in the subscription of the vaults, so the twin would read as a twin in the subscription of the vault. The rows of the modules of other groups
        are never part of the answer.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [string]$CellType = 'validation-twin',
        [object]$Manifest,
        [string]$ProfilePath,
        [hashtable]$Option = @{},
        [string]$HistoryPath,
        [switch]$TwinContext
    )

    $arguments = @{ Manifest = $(if ($PSBoundParameters.ContainsKey('Manifest') -and $null -ne $Manifest) { $Manifest } else { [pscustomobject]@{} }); CellType = $CellType; Stage = 'protect' }
    if (-not [string]::IsNullOrEmpty($ProfilePath)) { $arguments['ProfilePath'] = $ProfilePath }
    $id = Get-PostureWorldModuleId
    $rows = @(Resolve-StageProfile @arguments | Where-Object { $id -ccontains $_.id })
    foreach ($row in $rows) {
        if (-not $TwinContext -and (@('restore-readiness', 'air-gap-pattern') -ccontains $row.id)) { $row.options['useTwinContext'] = $false }
        if ($row.id -ceq 'recoverability-inventory' -and -not [string]::IsNullOrEmpty($HistoryPath)) { $row.options['drillHistoryPath'] = $HistoryPath }
        if ($Option.ContainsKey($row.id)) { foreach ($name in $Option[$row.id].Keys) { $row.options[[string]$name] = $Option[$row.id][$name] } }
    }
    $rows
}

function Read-PostureWorldArtifact {
    # posture/<module-id>.json of a run, parsed, or $null when the module wrote none.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$ArtifactsDir, [Parameter(Mandatory)][string]$ModuleId)

    $path = Join-Path (Join-Path $ArtifactsDir 'posture') ($ModuleId + '.json')
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path))
}

function Get-PostureWorldApplied {
    # The overrides that the modules applied, read from their artifacts (what Get-PostureGateDecision -Applied takes). Call it inside @().
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][string]$ArtifactsDir, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Result)

    foreach ($result in $Result) {
        $artifact = Read-PostureWorldArtifact -ArtifactsDir $ArtifactsDir -ModuleId ([string]$result.module.id)
        if ($null -eq $artifact) { continue }
        foreach ($override in @($artifact.overrides)) { if ($null -ne $override) { $override } }
    }
}

function Invoke-PostureProtectRun {
    <#
    .SYNOPSIS
        One run of the protect stage over a world: the real Resolve-StageProfile rows, the real StageContext, the real Invoke-StageModules over the real folder of the eight
        scripts (or a wrapper root), and the decision of Get-PostureGateDecision over the same results with the overrides that the artifacts hold.
    .DESCRIPTION
        The fake az must be installed (Install-PostureFakeAz with Build-PostureWorldAzState) and the libraries imported (StageOrchestrator, StageProfile, ProtectionPosture).
        -Row replaces the rows that the profile gives (a profile that a test builds by hand). -ModuleRoot names another folder of scripts. Nothing is written outside
        ArtifactsDir.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ArtifactsDir,
        [string]$CellType = 'validation-twin',
        [string]$ProfilePath,
        [object]$Manifest,
        [hashtable]$Option = @{},
        [string]$HistoryPath,
        [switch]$TwinContext,
        [AllowEmptyCollection()][object[]]$Row,
        [string]$ModuleRoot
    )

    $rowArgument = @{ CellType = $CellType; Option = $Option; TwinContext = $TwinContext }
    if ($PSBoundParameters.ContainsKey('Manifest') -and $null -ne $Manifest) { $rowArgument['Manifest'] = $Manifest }
    if (-not [string]::IsNullOrEmpty($ProfilePath)) { $rowArgument['ProfilePath'] = $ProfilePath }
    if (-not [string]::IsNullOrEmpty($HistoryPath)) { $rowArgument['HistoryPath'] = $HistoryPath }
    $rows = @(if ($PSBoundParameters.ContainsKey('Row')) { $Row } else { Get-PostureWorldRow @rowArgument })
    $contextArgument = @{ ArtifactsDir = $ArtifactsDir; CellType = $CellType }
    if ($PSBoundParameters.ContainsKey('Manifest') -and $null -ne $Manifest) { $contextArgument['Manifest'] = $Manifest }
    $context = Build-PostureWorldContext @contextArgument
    $folder = if (-not [string]::IsNullOrEmpty($ModuleRoot)) { $ModuleRoot } else { Join-Path (Get-PostureWorldRepoRoot) 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' }
    $run = Invoke-StageModules -Stage protect -ModuleRoot $folder -Profile $rows -Context $context
    $results = @($run.results)
    $applied = @(Get-PostureWorldApplied -ArtifactsDir $ArtifactsDir -Result $results)
    $decision = Get-PostureGateDecision -Results $results -Profile $rows -Applied $applied
    [pscustomobject]@{ Row = $rows; Context = $context; ArtifactsDir = $ArtifactsDir; Run = $run; Result = $results; Applied = $applied; Decision = $decision }
}

function Get-PostureWorldFacts {
    <#
    .SYNOPSIS
        The real Get-VaultFacts over the world (the fake az is installed for the call), as a deep copy that a test may change (a JSON round trip): the shape that the real library
        writes, with one word changed by Edit-PostureWorldFact, is how a test builds a facts answer for Use-PostureWorldFactsDouble.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The facts of a vault are what the interface table calls them (PIF-1, Get-VaultFacts).')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$World, [Parameter(Mandatory)][string]$ArtifactsDir)

    # Install-PostureFakeAz puts the previous az back from its TEXT, and the text of a fake does not hold the state that the fake holds (its closure): a fake installed inside another
    # one would leave the outer fake dead. So the facts are read while no fake az is installed.
    $current = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $current -and ([string]$current.Definition).Contains('$fake.Calls')) { throw 'A fake az is installed: read the facts before the fake of the test is installed, a nested fake kills the outer one.' }
    $state = Build-PostureWorldAzState -World $World
    $saved = Install-PostureFakeAz -State $state
    try {
        $context = Build-PostureWorldContext -ArtifactsDir $ArtifactsDir
        $facts = Get-VaultFacts -Context $context -Options @{}
    }
    finally { Uninstall-PostureFakeAz -Saved $saved }
    if ($state.Unanswered.Count -gt 0) { throw ('the world did not answer: ' + ($state.Unanswered -join ' | ')) }
    ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $facts -Depth 20) -Depth 20
}

function Edit-PostureWorldFact {
    <# Sets the member at Path (member names, and list positions as integers) of a facts copy to Value, adding the member when it is not there. #>
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][pscustomobject]$Facts, [Parameter(Mandatory)][object[]]$Path, [AllowNull()][object]$Value)

    $node = $Facts
    for ($index = 0; $index -lt $Path.Count - 1; $index++) { $node = if ($Path[$index] -is [int]) { $node[$Path[$index]] } else { $node.($Path[$index]) } }
    $last = [string]$Path[$Path.Count - 1]
    if ($null -ne $node.PSObject.Properties[$last]) { $node.$last = $Value } else { Add-Member -InputObject $node -NotePropertyName $last -NotePropertyValue $Value }
}

function Invoke-PostureModuleRun {
    <#
    .SYNOPSIS
        One of the eight modules over a world, through the real orchestrator (a CELL type that switches all eight on, the row of the module with its options). -Facts plants the
        answer of Get-VaultFacts (a facts copy, an exception to throw, or $null) through the double, for the run only; -BaselineSetting changes settings of the baseline in the same run.
        Returns Run (Invoke-PostureProtectRun), Result (the one stage-module result), Artifact (posture/<id>.json parsed, or $null) and FactsCall (what the double was asked).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ModuleId,
        [Parameter(Mandatory)][string]$ArtifactsDir,
        [hashtable]$Option = @{},
        [object]$Manifest,
        [AllowNull()][object]$Facts,
        [hashtable]$BaselineSetting,
        [string]$HistoryPath,
        [switch]$TwinContext
    )

    $log = [System.Collections.Generic.List[object]]::new()
    $rowArgument = @{ CellType = 'forensic'; Option = @{ $ModuleId = $Option }; TwinContext = $TwinContext }
    if (-not [string]::IsNullOrEmpty($HistoryPath)) { $rowArgument['HistoryPath'] = $HistoryPath }
    $runArgument = @{ ArtifactsDir = $ArtifactsDir; CellType = 'forensic' }
    if ($PSBoundParameters.ContainsKey('Manifest') -and $null -ne $Manifest) { $rowArgument['Manifest'] = $Manifest; $runArgument['Manifest'] = $Manifest }
    $runArgument['Row'] = @(Get-PostureWorldRow @rowArgument | Where-Object { $_.id -ceq $ModuleId })
    $double = $PSBoundParameters.ContainsKey('Facts')
    if ($double) {
        $doubleArgument = @{ Answer = $Facts; CallLog = $log }
        if ($PSBoundParameters.ContainsKey('BaselineSetting')) { $doubleArgument['BaselineSetting'] = $BaselineSetting }
        Use-PostureWorldFactsDouble @doubleArgument
    }
    try { $run = Invoke-PostureProtectRun @runArgument }
    finally { if ($double) { Remove-PostureWorldFactsDouble } }
    [pscustomobject]@{ Run = $run; Result = @($run.Result)[0]; Artifact = (Read-PostureWorldArtifact -ArtifactsDir $ArtifactsDir -ModuleId $ModuleId); FactsCall = $log }
}

function Build-PostureWorldOverride {
    <# An override of the run: the approval is ApprovedDaysAgo days before now and the expiry ExpiresInDays after it, both computed from the clock (a snapshot holds no date). #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][string]$CheckId,
        [Parameter(Mandatory)][string]$VaultId,
        [int]$ApprovedDaysAgo = 1,
        [int]$ExpiresInDays = 30
    )

    $format = "yyyy-MM-dd'T'HH:mm:ss'Z'"
    $now = [datetime]::UtcNow
    @{
        checkId       = $CheckId
        vaultId       = $VaultId
        reason        = 'accepted until the vault is replaced'
        approvedBy    = 'owner'
        approvedAtUtc = $now.AddDays(-$ApprovedDaysAgo).ToString($format, [System.Globalization.CultureInfo]::InvariantCulture)
        expiresUtc    = $now.AddDays($ExpiresInDays).ToString($format, [System.Globalization.CultureInfo]::InvariantCulture)
    }
}

function Get-PostureWorldForwarder {
    <#
    .SYNOPSIS
        The forwarders to the real functions of the libraries, with the parameters of the real functions declared (so that every argument, a switch with a colon included, is
        bound the way the caller wrote it): Get-VaultFacts of VaultFacts, and Read-PostureBaseline, New-PostureFinding and Resolve-PostureOverride of ProtectionPosture.
        -BaselineChange is a JSON object of settings that Read-PostureBaseline sets on the baseline that it returns.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string]$BaselineChange = '')

    $change = $BaselineChange.Replace("'", "''")
    $readBaseline = @"
[CmdletBinding()]
param([Parameter(Mandatory)][string]`$Path)
`$baseline = ProtectionPosture\Read-PostureBaseline @PSBoundParameters
`$change = '$change'
if (`$change.Length -gt 0) { foreach (`$property in (ConvertFrom-Json -InputObject `$change).PSObject.Properties) { `$baseline.settings.(`$property.Name) = `$property.Value } }
`$baseline
"@
    $getFacts = @'
[CmdletBinding()]
param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{})
VaultFacts\Get-VaultFacts @PSBoundParameters
'@
    $newFinding = @'
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Check, [Parameter(Mandatory)][pscustomobject]$Vault, [Parameter(Mandatory)][pscustomobject]$Baseline, [switch]$Preview, [string]$Detail)
ProtectionPosture\New-PostureFinding @PSBoundParameters
'@
    $resolveOverride = @'
[CmdletBinding()]
param([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Findings, [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Overrides, [datetime]$NowUtc)
ProtectionPosture\Resolve-PostureOverride @PSBoundParameters
'@
    @{
        'Get-VaultFacts'          = [scriptblock]::Create($getFacts)
        'Read-PostureBaseline'    = [scriptblock]::Create($readBaseline)
        'New-PostureFinding'      = [scriptblock]::Create($newFinding)
        'Resolve-PostureOverride' = [scriptblock]::Create($resolveOverride)
    }
}

function Use-PostureWorldFactsDouble {
    <#
    .SYNOPSIS
        Defines, in the session state of StageOrchestrator (the one that runs every module script), a Get-VaultFacts that answers $Answer (or throws it, when it is an exception)
        and records each call in -CallLog, and a forwarder to the real function for each of the other three shared functions. Remove-PostureWorldFactsDouble ends the double.
    .DESCRIPTION
        The scripts resolve the four shared functions by name and import the real libraries when any of them is not a function, and an import into the scope of a script shadows
        a double of one name that stands further out. So all four are defined, and in the one scope that a script looks into first: the forwarders call the real functions of
        ProtectionPosture (a module-qualified call, which needs no import). This is the one door for a fact word that the real Get-VaultFacts never writes (an unknown coverage
        state, a fact in another spelling): nothing else of a library is replaced. Nothing is defined in the scope of the test or in the global scope, so the test still calls
        the real Get-VaultFacts, and a script that runs without a double imports the real libraries, as it does in production; what such an import leaves in the session state
        of StageOrchestrator is replaced by the double (and, at the end, by forwarders to the real functions: Remove-PostureWorldFactsDouble), so that the double is always the one
        that is called and nothing is ever deleted.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Answer,
        [System.Collections.Generic.List[object]]$CallLog = ([System.Collections.Generic.List[object]]::new()),
        [hashtable]$BaselineSetting
    )

    $orchestrator = Get-Module -Name 'StageOrchestrator'
    if ($null -eq $orchestrator) { throw 'StageOrchestrator is not loaded: nothing would run the module scripts that the double is for.' }
    $planted = $Answer
    $log = $CallLog
    $facts = {
        [CmdletBinding()]
        param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{})
        $log.Add([pscustomobject]@{ RunId = $Context.RunId; Option = $Options })
        if ($planted -is [System.Exception]) { throw $planted }
        $planted
    }.GetNewClosure()
    # -BaselineSetting changes members of the settings of the baseline that the real Read-PostureBaseline gave (a setting of the shipped baseline in another value or form).
    $change = if ($null -ne $BaselineSetting -and $BaselineSetting.Count -gt 0) { ConvertTo-Json -InputObject $BaselineSetting -Compress -Depth 5 } else { '' }
    $body = Get-PostureWorldForwarder -BaselineChange $change
    $body['Get-VaultFacts'] = $facts
    & $orchestrator {
        param([hashtable]$Body)
        foreach ($name in $Body.Keys) { Set-Item -LiteralPath "Function:\script:$name" -Value $Body[$name] }
    } $body
}

function Remove-PostureWorldFactsDouble {
    <#
    .SYNOPSIS
        Ends the double: the four names of the session state of StageOrchestrator call the real functions again (the forwarders of Get-PostureWorldForwarder).
    .DESCRIPTION
        Nothing is deleted. A Remove-Item of a function name from inside that session state is looked up outward and takes the entry of the global scope too, which is where
        the real function that the test calls stands (the test then finds no Get-VaultFacts at all): so the double is replaced, never removed, and a script that finds a function
        by the name does not import a second copy of the library.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([void])]
    param()

    $orchestrator = Get-Module -Name 'StageOrchestrator'
    if ($null -eq $orchestrator) { return }
    $body = Get-PostureWorldForwarder
    & $orchestrator {
        param([hashtable]$Body)
        foreach ($name in $Body.Keys) { Set-Item -LiteralPath "Function:\script:$name" -Value $Body[$name] }
    } $body
}

function Get-PostureWorldColumnDecision {
    <#
    .SYNOPSIS
        The decision that the columns of the StageModuleResults entries give: mode, required, the coverage state and the finding counts. It cannot see an applied override
        (the columns hold no finding), so an applied override is the one case in which it differs from Get-PostureGateDecision.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Entry)

    $incomplete = @('partial', 'skipped', 'unavailable')
    if (@($Entry).Count -eq 0) { return [pscustomobject]@{ decision = 'warn'; reasons = [string[]]@('no-module-ran') } }
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Entry) { $rows.Add($item) }
    $rows.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.id, [string]$right.id) })
    $blocking = [System.Collections.Generic.List[string]]::new()
    $warning = [System.Collections.Generic.List[string]]::new()
    foreach ($row in $rows) {
        $isGate = [string]::Equals([string]$row.mode, 'gate', [System.StringComparison]::Ordinal)
        $high = [int]$row.findingCounts.critical + [int]$row.findingCounts.high
        $found = $high + [int]$row.findingCounts.medium + [int]$row.findingCounts.low
        $gap = $incomplete -ccontains [string]$row.coverage.state
        $blocked = $false
        if ($isGate -and $high -gt 0) { $blocking.Add('gate-finding:' + $row.id); $blocked = $true }
        if ($isGate -and [bool]$row.required -and $gap) { $blocking.Add('required-incomplete:' + $row.id); $blocked = $true }
        if ($blocked) { continue }
        if ($found -gt 0) { $warning.Add('advisory-finding:' + $row.id) }
        if ($gap) { $warning.Add('coverage-incomplete:' + $row.id) }
    }
    $decision = if ($blocking.Count -gt 0) { 'block' } elseif ($warning.Count -gt 0) { 'warn' } else { 'pass' }
    [pscustomobject]@{ decision = $decision; reasons = [string[]]@(@($blocking) + @($warning)) }
}

function Get-PostureGateCase {
    <#
    .SYNOPSIS
        The rows of the gate matrix (R01 to R16, with the variants a, b), one hashtable each: the CELL type, the profile file of fixtures/profiles ('' for the
        default), the world (Build-PostureGateWorld), the provider of the manifest, the override of the row, whether every read is denied, the module whose wrapper throws, whether
        the profile is empty, and the answer that the row must give: the word of the orchestrator, the decision and the reasons in their order. Derived is false where the columns
        of the telemetry cannot give the decision (an applied override).
    #>
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param()

    [hashtable[]]@(
        @{ Row = 'R01'; Label = 'the default profile (all advisory) over the clean world'; ProfileFile = ''; Cell = 'validation-twin'; World = 'clean'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $false; Outcome = 'passed'; Decision = 'pass'; Reason = @(); Derived = $true }
        @{ Row = 'R02a'; Label = 'the clean world with a guard whose isolation is unknown (a subscription list with a continuation): an info finding only'; ProfileFile = ''; Cell = 'validation-twin'; World = 'info-guard-unknown'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $false; Outcome = 'passed'; Decision = 'pass'; Reason = @(); Derived = $true }
        @{ Row = 'R02b'; Label = 'the clean world with a guard inferred in another tenant, air-gap-pattern on: an info finding only'; ProfileFile = ''; Cell = 'forensic'; World = 'info-guard-tenant'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $false; Outcome = 'passed'; Decision = 'pass'; Reason = @(); Derived = $true }
        @{ Row = 'R03'; Label = 'the default profile, public access Enabled (low)'; ProfileFile = ''; Cell = 'validation-twin'; World = 'public-enabled'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $false; Outcome = 'passed'; Decision = 'warn'; Reason = @('advisory-finding:vault-network'); Derived = $true }
        @{ Row = 'R04'; Label = 'vault-immutability in gate, immutability Disabled (high)'; ProfileFile = 'gate-immutability.json'; Cell = 'validation-twin'; World = 'immutability-disabled'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $false; Outcome = 'failed'; Decision = 'block'; Reason = @('gate-finding:vault-immutability'); Derived = $true }
        @{ Row = 'R05'; Label = 'the default profile (advisory), the same Disabled vault'; ProfileFile = ''; Cell = 'validation-twin'; World = 'immutability-disabled'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $false; Outcome = 'passed'; Decision = 'warn'; Reason = @('advisory-finding:vault-immutability'); Derived = $true }
        @{ Row = 'R06'; Label = 'vault-immutability in gate, immutability Unlocked (medium only)'; ProfileFile = 'gate-immutability.json'; Cell = 'validation-twin'; World = 'immutability-unlocked'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $false; Outcome = 'passed'; Decision = 'warn'; Reason = @('advisory-finding:vault-immutability'); Derived = $true }
        @{ Row = 'R07'; Label = 'a valid override (an approval of 1 day ago, an expiry in 30 days) of vault-immutability.state in gate, immutability Disabled'; ProfileFile = 'gate-immutability.json'; Cell = 'validation-twin'; World = 'immutability-disabled'; Provider = ''; Override = 'valid'; Deny = $false; Throw = ''; Empty = $false; Outcome = 'passed'; Decision = 'warn'; Reason = @('override:vault-immutability.state'); Derived = $false }
        @{ Row = 'R07b'; Label = 'the same override with a window of exactly 90 days (the longest that is valid)'; ProfileFile = 'gate-immutability.json'; Cell = 'validation-twin'; World = 'immutability-disabled'; Provider = ''; Override = 'window-90'; Deny = $false; Throw = ''; Empty = $false; Outcome = 'passed'; Decision = 'warn'; Reason = @('override:vault-immutability.state'); Derived = $false }
        @{ Row = 'R08a'; Label = 'the same override expired yesterday'; ProfileFile = 'gate-immutability.json'; Cell = 'validation-twin'; World = 'immutability-disabled'; Provider = ''; Override = 'expired'; Deny = $false; Throw = ''; Empty = $false; Outcome = 'failed'; Decision = 'block'; Reason = @('gate-finding:vault-immutability'); Derived = $true }
        @{ Row = 'R08b'; Label = 'the same override with a window of 91 days'; ProfileFile = 'gate-immutability.json'; Cell = 'validation-twin'; World = 'immutability-disabled'; Provider = ''; Override = 'window-91'; Deny = $false; Throw = ''; Empty = $false; Outcome = 'failed'; Decision = 'block'; Reason = @('gate-finding:vault-immutability'); Derived = $true }
        @{ Row = 'R09'; Label = 'vault-immutability in gate and required, every read denied (403): the inventory is unavailable(rbac) and the six other modules unavailable(no-vaults-found), the preflight row that hides the denial'; ProfileFile = 'gate-immutability-required.json'; Cell = 'validation-twin'; World = 'clean'; Provider = ''; Override = ''; Deny = $true; Throw = ''; Empty = $false; Outcome = 'failed'; Decision = 'block'; Reason = @('required-incomplete:vault-immutability', 'coverage-incomplete:recoverability-inventory', 'coverage-incomplete:restore-readiness', 'coverage-incomplete:vault-cmk', 'coverage-incomplete:vault-network', 'coverage-incomplete:vault-resource-guard', 'coverage-incomplete:vault-soft-delete'); Derived = $true }
        @{ Row = 'R10'; Label = 'vault-network in gate and required, a manifest with the backup provider mars: every module not-applicable, nothing read'; ProfileFile = 'gate-required-network.json'; Cell = 'validation-twin'; World = 'clean'; Provider = 'mars'; Override = ''; Deny = $false; Throw = ''; Empty = $false; Outcome = 'passed'; Decision = 'pass'; Reason = @(); Derived = $true }
        @{ Row = 'R11'; Label = 'vault-resource-guard in gate and required (weight 0), two vaults and maxVaults 1: partial(vault-limit)'; ProfileFile = 'gate-required-guard-limit.json'; Cell = 'validation-twin'; World = 'clean-two'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $false; Outcome = 'failed'; Decision = 'block'; Reason = @('required-incomplete:vault-resource-guard'); Derived = $true }
        @{ Row = 'R12'; Label = 'the default mode (advisory), the same two vaults and maxVaults 1'; ProfileFile = 'advisory-guard-limit.json'; Cell = 'validation-twin'; World = 'clean-two'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $false; Outcome = 'passed'; Decision = 'warn'; Reason = @('coverage-incomplete:vault-resource-guard'); Derived = $true }
        @{ Row = 'R13'; Label = 'vault-soft-delete in gate, a Backup vault in a preview region (westus) with soft delete Off: the cap lowers the finding to medium'; ProfileFile = 'gate-soft-delete.json'; Cell = 'validation-twin'; World = 'backup-preview-off'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $false; Outcome = 'passed'; Decision = 'warn'; Reason = @('advisory-finding:vault-soft-delete'); Derived = $true }
        @{ Row = 'R13b'; Label = 'the same profile and vault in a GA region (australiaeast): the finding is high'; ProfileFile = 'gate-soft-delete.json'; Cell = 'validation-twin'; World = 'backup-ga-off'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $false; Outcome = 'failed'; Decision = 'block'; Reason = @('gate-finding:vault-soft-delete'); Derived = $true }
        @{ Row = 'R14'; Label = 'no result at all (an empty profile)'; ProfileFile = ''; Cell = 'validation-twin'; World = 'clean'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $true; Outcome = 'passed'; Decision = 'warn'; Reason = @('no-module-ran'); Derived = $true }
        @{ Row = 'R15'; Label = 'every module switched off: seven skipped(disabled) results'; ProfileFile = 'all-disabled.json'; Cell = 'validation-twin'; World = 'clean'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $false; Outcome = 'passed'; Decision = 'warn'; Reason = @('coverage-incomplete:recoverability-inventory', 'coverage-incomplete:restore-readiness', 'coverage-incomplete:vault-cmk', 'coverage-incomplete:vault-immutability', 'coverage-incomplete:vault-network', 'coverage-incomplete:vault-resource-guard', 'coverage-incomplete:vault-soft-delete'); Derived = $true }
        @{ Row = 'R16'; Label = 'the default profile through a root of scripts where vault-network throws: unavailable(engine-error) while the rest run'; ProfileFile = ''; Cell = 'validation-twin'; World = 'clean'; Provider = ''; Override = ''; Deny = $false; Throw = 'vault-network'; Empty = $false; Outcome = 'passed'; Decision = 'warn'; Reason = @('coverage-incomplete:vault-network'); Derived = $true }
    )
}

function Get-PostureFullCase {
    <# The case of the world that holds every read of the eight modules (Build-PostureFullWorld): the forensic CELL type, so that air-gap-pattern is on. It has no answer to compare with; its calls are the call set. #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    @{ Row = 'FULL'; Label = 'the world that holds every read of the eight modules'; ProfileFile = ''; Cell = 'forensic'; World = 'full'; Provider = ''; Override = ''; Deny = $false; Throw = ''; Empty = $false }
}

function Build-PostureOneVaultWorld {
    # A world with one vault of the clean world (a Recovery Services vault, or a Backup vault), the changes of -Override on its spec.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string]$Kind = 'RecoveryServices', [hashtable]$Override = @{})

    $merged = @{ Kind = $Kind; Name = $(if ($Kind -ceq 'Backup') { 'bv-world-1' } else { 'rsv-world-1' }) }
    foreach ($key in $Override.Keys) { $merged[[string]$key] = $Override[$key] }
    $world = Build-PostureWorld
    $null = Add-PostureWorldVault -World $world -Spec (Get-PostureWorldVaultSpec -Override $merged)
    $world
}

function Build-PostureGateWorld {
    # The world that a row of Get-PostureGateCase names.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Name)

    switch -CaseSensitive ($Name) {
        'clean' { Build-PostureOneVaultWorld }
        'clean-two' {
            $world = Build-PostureOneVaultWorld
            $null = Add-PostureWorldVault -World $world -Spec (Get-PostureWorldVaultSpec -Override @{ Name = 'rsv-world-2' })
            $world
        }
        'info-guard-unknown' { Build-PostureOneVaultWorld -Override @{ Guard = 'unknown' } }
        'info-guard-tenant' { Build-PostureOneVaultWorld -Override @{ Guard = 'different-tenant-inferred' } }
        'public-enabled' { Build-PostureOneVaultWorld -Override @{ PublicAccess = 'Enabled' } }
        'immutability-disabled' { Build-PostureOneVaultWorld -Override @{ Immutability = 'Disabled' } }
        'immutability-unlocked' { Build-PostureOneVaultWorld -Override @{ Immutability = 'Unlocked' } }
        'backup-preview-off' { Build-PostureOneVaultWorld -Kind 'Backup' -Override @{ Region = 'westus'; SoftDelete = 'Off' } }
        'backup-ga-off' { Build-PostureOneVaultWorld -Kind 'Backup' -Override @{ Region = 'australiaeast'; SoftDelete = 'Off' } }
        'full' { Build-PostureFullWorld }
        default { throw "the gate matrix has no world named '$Name'" }
    }
}

function Build-PostureWrapperRoot {
    <# A root of wrapper scripts: each forwards -Context, -Options and -Preflight to the real script of its module by its absolute path, and the one named by ThrowId throws in its body. #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Directory, [string]$ThrowId = '')

    $folder = Join-Path (Get-PostureWorldRepoRoot) 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect'
    $null = New-Item -ItemType Directory -Path $Directory -Force
    foreach ($id in (Get-PostureWorldModuleId)) {
        $real = (Join-Path $folder "$id.ps1").Replace("'", "''")
        $head = "[CmdletBinding()]`r`nparam([Parameter(Mandatory)][pscustomobject]`$Context, [hashtable]`$Options = @{}, [switch]`$Preflight)`r`nif (`$Preflight) { & '$real' -Context `$Context -Options `$Options -Preflight; return }`r`n"
        $tail = if ($id -ceq $ThrowId) { "throw 'a module that throws'`r`n" } else { "& '$real' -Context `$Context -Options `$Options`r`n" }
        [System.IO.File]::WriteAllText((Join-Path $Directory "$id.ps1"), $head + $tail, [System.Text.UTF8Encoding]::new($false))
    }
    $Directory
}

function Build-PostureRowOverride {
    # The override of a row of the matrix, built from the clock of the run (a window is the days from the approval to the expiry).
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$VaultId)

    $arguments = switch -CaseSensitive ($Kind) {
        'valid' { @{ ApprovedDaysAgo = 1; ExpiresInDays = 30 } }
        'window-90' { @{ ApprovedDaysAgo = 1; ExpiresInDays = 89 } }
        'window-91' { @{ ApprovedDaysAgo = 1; ExpiresInDays = 90 } }
        'expired' { @{ ApprovedDaysAgo = 30; ExpiresInDays = -1 } }
        default { throw "the gate matrix has no override named '$Kind'" }
    }
    Build-PostureWorldOverride -CheckId 'vault-immutability.state' -VaultId $VaultId @arguments
}

function Invoke-PostureGateCase {
    <#
    .SYNOPSIS
        One row of the gate matrix, once: the world, the run of the real orchestrator over the real scripts under a fake az, the decision of Get-PostureGateDecision with the
        overrides that the artifacts hold, the report of Get-ProtectionPosture over the same results, and the decision that the columns of the real reduction give.
    .DESCRIPTION
        The fake az is installed for the run and put back in a finally. The caller asserts on Az (Calls, Violations, Unanswered). The libraries (StageOrchestrator, StageProfile,
        ProtectionPosture) must be imported and Send-ValidationTelemetry.ps1 dot-sourced. Each call gets its own RunId (the facts memo is keyed by RunId alone). Nothing is
        written outside ArtifactsDir.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Case, [Parameter(Mandatory)][string]$ArtifactsDir)

    $root = Get-PostureWorldRepoRoot
    $world = Build-PostureGateWorld -Name $Case.World
    if ($Case.Deny) { Deny-PostureWorld -World $world }
    $az = Build-PostureWorldAzState -World $world
    $saved = Install-PostureFakeAz -State $az
    try {
        $arguments = @{ ArtifactsDir = $ArtifactsDir; CellType = $Case.Cell; HistoryPath = (Join-Path $root 'tests' 'protection-posture' 'fixtures' 'inventory' 'history' 'empty-array.json') }
        if ($Case.ProfileFile.Length -gt 0) { $arguments['ProfilePath'] = Join-Path $root 'tests' 'protection-posture' 'fixtures' 'profiles' $Case.ProfileFile }
        if ($Case.Provider.Length -gt 0) { $arguments['Manifest'] = Build-PostureWorldManifest -Provider $Case.Provider }
        if ($Case.Override.Length -gt 0) { $arguments['Option'] = @{ 'vault-immutability' = @{ overrides = @(Build-PostureRowOverride -Kind $Case.Override -VaultId $world.Vault[0].Id) } } }
        if ($Case.Empty) { $arguments['Row'] = @() }
        if ($Case.Throw.Length -gt 0) { $arguments['ModuleRoot'] = Build-PostureWrapperRoot -Directory (Join-Path $ArtifactsDir 'wrapper') -ThrowId $Case.Throw }
        # A world with an evidence account (the full world) gives air-gap-pattern its option, and the twin read is on.
        if ($world.ContainsKey('EvidenceAccount')) {
            $arguments['Option'] = @{ 'air-gap-pattern' = @{ evidenceStorageAccountId = $world.EvidenceAccount } }
            $arguments['TwinContext'] = $true
        }
        $run = Invoke-PostureProtectRun @arguments
        $scope = [pscustomobject]@{ subscriptionId = (Get-PostureTestSubscription)['vault'] }
        $report = Get-ProtectionPosture -Scope $scope -Context $run.Context -ModuleResults $run.Result -Profile $run.Row
        $entry = @($run.Result | ForEach-Object { ConvertTo-StageModuleSummary -Result $_ })
        [pscustomobject]@{ World = $world; Run = $run; Report = $report; Entry = $entry; Column = (Get-PostureWorldColumnDecision -Entry $entry); Az = $az }
    }
    finally { Uninstall-PostureFakeAz -Saved $saved }
}

function Build-PostureFullWorld {
    <#
    .SYNOPSIS
        A world in which every read of the eight modules happens: a Recovery Services vault with a customer-managed key (and its key vault), a protected VM item and a workload item,
        a failed backup job, a Backup vault, and the evidence storage account of air-gap-pattern (the EvidenceAccount member, the option of that module). Its calls are the call set
        that a live read checks against.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $world = Build-PostureWorld
    $null = Add-PostureWorldVault -World $world -Spec (Get-PostureWorldVaultSpec -Override @{ KeyUri = 'https://kv-example-1.vault.azure.net/keys/key-example/00000000000000000000000000000001' })
    $world.KeyVaultRow.Add([pscustomobject]@{ enableSoftDelete = $true; enablePurgeProtection = $true })
    $null = Add-PostureWorldVault -World $world -Spec (Get-PostureWorldVaultSpec -Override @{ Name = 'bv-world-1'; Kind = 'Backup'; Region = 'australiaeast' })
    $null = Add-PostureWorldItem -World $world -VaultName 'rsv-world-1' -Name 'vm-one'
    $null = Add-PostureWorldItem -World $world -VaultName 'rsv-world-1' -Name 'workload-one' -NonVm
    $null = Add-PostureWorldJob -World $world -VaultName 'rsv-world-1' -ItemName 'vm-one'
    $world['EvidenceAccount'] = Add-PostureWorldEvidence -World $world -List 'none-protected'
    $world
}
