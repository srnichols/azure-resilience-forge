#Requires -Version 7.4
#Requires -Modules Pester

# The tests of the provider src/scripts/dr-pipeline/stage-modules/restore/azure-sql-restore.ps1 (Azure SQL Database and Managed Instance), its descriptor
# src/manifests/catalog/stage-modules/restore/azure-sql-restore.json and its call set tests/data-service-restore/fixtures/azure-sql-restore/callset.json. The two cleanup
# handlers have their own file (AzureSqlRestore.Handlers.Tests.ps1).
#
# THE PROVIDER RESTS ON DOCUMENTATION ONLY: no SQL server, no database and no managed instance was available to read, so every answer of the service in this
# file is synthetic (built from the REST reference and Microsoft Learn, in tests/data-service-restore/fixtures/azure-sql-restore/) and each test that depends on a shape or a
# word of the service says `synthetic` or `documented` in its title; no test says that a restore was validated against Azure.
#
# What the tests pin:
#   - a check is { id, state, reason }; the pre-flight lists target-group, target-vnet (a server target only), customer-config, role, region, csr-constraint and
#     retention (or pitr-same-server) in that order, each at most once, and every id and reason is one that the descriptor lists;
#   - a latest request restores by geo-restore (createMode Recovery, tier pitr, source geo-backup, consistency application) when the source has geo or geo-zone
#     redundant backup storage and a recoverable database is listed, else the newest long-term retention backup (RestoreLongTermRetentionBackup, tier vault);
#     a point in time restores the newest long-term retention backup at or before it; none at or before it and the time inside the short-term window is
#     unavailable(pitr-same-server); older than both windows is unavailable(retention); neither storage nor policy is unavailable(customer-config);
#   - the target is a NEW logical server in the twin group (public network access Disabled and TLS 1.2 in the request, a Microsoft Entra-only administrator, no
#     password, no firewall rule, the run tags) and a database with the same tags, on the smallest of Basic (up to 2 GB) or S0 that holds the source's maximum size;
#     the restore body has no network member (networkOverrideInRestoreRequest is unknown, so the provider sends none and verifies what was restored);
#   - a ref is recorded before the call that creates its resource, the result lists the refs in reverse creation order, a completed restore removes nothing,
#     and a call that does not complete is cleaned in the finally block through Invoke-RestoreCleanup and returned as unavailable(<reason>) with failure.

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'data-service-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ProviderPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'azure-sql-restore.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'restore' 'azure-sql-restore.json'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'data-service-restore' 'fixtures' 'azure-sql-restore'
    $script:ModuleState = Get-DataRestoreModuleState
    $script:NoAzure = Enter-OfflineEnvironment
    $script:ExitCodeBefore = Get-DataRestoreExitCodeState
    foreach ($name in 'ScanEngine.Common', 'ScanQuery', 'StageOrchestrator', 'RestoreProvider', 'ForgeRunTag') { Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop }
    # The tests ask the module for the names and the api-version that the provider derives; the provider imports it by itself (the bare-session test proves that).
    Import-Module (Join-Path $script:Lib 'DataServiceRestore.Common.psm1') -ErrorAction Stop
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } }

    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:OtherSub = '00000000-0000-0000-0000-000000000003'
    $script:Run = 'dr-20261110-0a1b2c3d'
    $script:Region = 'westus'
    $script:ProdGroup = 'rg-prod-app'
    $script:SourceServerId = "/subscriptions/$script:Sub/resourceGroups/$script:ProdGroup/providers/Microsoft.Sql/servers/sql-prod-001"
    $script:SourceId = "$script:SourceServerId/databases/db-orders"
    $script:MiGroup = 'rg-existing-mi'
    $script:MiId = "/subscriptions/$script:Sub/resourceGroups/$script:MiGroup/providers/Microsoft.Sql/managedInstances/mi-twin-001"
    $script:MiSourceId = "/subscriptions/$script:Sub/resourceGroups/$script:ProdGroup/providers/Microsoft.Sql/managedInstances/mi-prod-001/databases/db-orders"
    $script:ServerName = New-DataRestoreName -Kind 'sql-server' -RunId $script:Run
    $script:DatabaseName = New-DataRestoreName -Kind 'sql-database' -RunId $script:Run
    $script:EndpointName = New-DataRestoreName -Kind 'private-endpoint' -RunId $script:Run
    $script:ApiVersion = Get-DataRestoreApiVersion -Service 'azure-sql-restore'
    $script:ZoneName = 'privatelink', 'database', 'windows', 'net' -join '.'
    $script:LtrPrefix = "/subscriptions/$script:Sub/providers/Microsoft.Sql/locations/$script:Region/longTermRetentionServers/sql-prod-001/longTermRetentionDatabases/db-orders/longTermRetentionBackups/"
    $script:LtrNewest = $script:LtrPrefix + '00000000-0000-0000-0000-000000000000;133000000000000003'
    $script:LtrMiddle = $script:LtrPrefix + '00000000-0000-0000-0000-000000000000;133000000000000002'
    $script:LtrOldest = $script:LtrPrefix + '00000000-0000-0000-0000-000000000000;133000000000000001'
    $script:RecoverableId = "$script:SourceServerId/recoverableDatabases/db-orders"

    # ---- the provider, read once as text and as a tree ----

    function Get-ProviderTree {
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$tokens, [ref]$errors)
        [pscustomobject]@{ Tree = $tree; Errors = @($errors); Text = [System.IO.File]::ReadAllText($script:ProviderPath) }
    }

    # The text of one function of the provider, so that a pure function can be tested by itself: the test dot-sources it in its own scope.
    function Get-ProviderFunctionText {
        param([Parameter(Mandatory)][string]$Name)
        $provider = Get-ProviderTree
        $found = $provider.Tree.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $Name }, $true)
        if ($null -eq $found) { throw "The provider has no function $Name." }
        $found.Extent.Text
    }

    # ---- fixtures and times ----

    function Get-Fixture {
        param([Parameter(Mandatory)][string]$Name)
        ConvertFrom-DataRestoreJson -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name)))
    }

    function ConvertTo-Utc {
        param([Parameter(Mandatory)][string]$Text)
        [datetimeoffset]::ParseExact($Text, "yyyy-MM-dd'T'HH:mm:ssK", [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None).UtcDateTime
    }

    function Format-Utc {
        param([Parameter(Mandatory)][datetime]$Value)
        $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
    }

    # ---- the context and the call of the provider ----

    function New-Ctx {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
        param(
            [hashtable]$Option = @{},
            [string]$At,
            [string]$RunId = $script:Run,
            [string]$SubscriptionId = $script:Sub,
            [string]$Region = $script:Region,
            [string]$SourceCellRg = 'rg-forge-cell-src',
            [string]$ProductionGroup = $script:ProdGroup,
            [int]$TtlMinutes = 480,
            [datetime]$DeadlineUtc
        )
        $arguments = @{ ArtifactsDir = (Join-Path $TestDrive 'artifacts'); RunId = $RunId; SubscriptionId = $SubscriptionId; Region = $Region; SourceCellRg = $SourceCellRg; ProductionGroup = $ProductionGroup; Option = $Option; TtlMinutes = $TtlMinutes }
        if ($PSBoundParameters.ContainsKey('DeadlineUtc')) { $arguments['DeadlineUtc'] = $DeadlineUtc }
        $context = New-DataRestoreTestContext @arguments
        if (-not [string]::IsNullOrEmpty($At)) { $context.Restore.RecoveryPoint = [pscustomobject]@{ at = $At } }
        $context
    }

    # One call of the provider script: the output is kept whole, so that a test can say that it was exactly one object.
    function Invoke-Provider {
        param(
            [Parameter(Mandatory)][pscustomobject]$Context,
            [hashtable]$Option = @{},
            [switch]$Preflight,
            [switch]$Simulate
        )
        $arguments = @{ Context = $Context; Options = $Option }
        if ($Preflight) { $arguments['Preflight'] = $true }
        if ($Simulate) { $arguments['WhatIf'] = $true }
        else { $arguments['Confirm'] = $false }
        $output = @(& $script:ProviderPath @arguments)
        $first = $null
        if ($output.Count -gt 0) { $first = $output[0] }
        [pscustomobject]@{ Output = $output; Count = $output.Count; Result = $first }
    }

    # ---- a stateful fake of the SQL, Network and Private DNS services on top of the strict fake of az ----
    # Docs answer a GET (the fixtures, which a test may change), Store keeps what a PUT wrote, Puts records every PUT with the cleanup refs of the context at the
    # moment of the call (so that a test can see that a ref came first), Settings steers the answers (the state of the connection, the reads that a database
    # stays Restoring, a public access that the service reports), Faults and Hooks inject a failure or an action by method and path. Everything is keyed by the
    # lower-cased path. The reply holds all of its logic: a closure does not see the functions of this file.

    function New-SqlWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a fake in memory.')]
        param(
            [Parameter(Mandatory)][pscustomobject]$Context,
            [string]$TwinSubscription = $script:Sub,
            [string[]]$Subnet = @('snet-forge-pe', 'snet-forge-vm')
        )

        $twinGroup = [string]$Context.Twin.ResourceGroup
        $twinKey = ('/subscriptions/{0}/resourceGroups/{1}' -f $TwinSubscription, $twinGroup).ToLowerInvariant()
        $vnetId = [string]$Context.Twin.VnetId
        $world = [pscustomobject]@{
            Context  = $Context
            Docs     = @{}
            Pages    = @{}
            Perms    = @{}
            Store    = @{}
            Puts     = [System.Collections.Generic.List[object]]::new()
            Faults   = [System.Collections.Generic.List[hashtable]]::new()
            Hooks    = [System.Collections.Generic.List[hashtable]]::new()
            DbReads  = @{}
            Settings = @{
                ConnectionStatus = 'Approved'; PeStates = @('Succeeded'); PeReads = 0; RestoringReads = 1; DbStatus = ''; OmitStatus = $false; ServerState = 'Ready'; ServerPublic = ''
                FirewallRules = @(); NetworkRules = @(); GraphRows = 1; NoOperations = $false; OperationOffsets = @(1); TwinGroupMissing = $false; PendingReads = 0; MeId = [guid]::NewGuid().ToString()
            }
            Mock     = $null
        }
        $failure = @{}
        foreach ($status in 400, 403, 404, 409, 500) { $failure[$status] = Get-DataRestoreMockFailure -Status $status -Code 'SyntheticFailure' }

        $sourceKey = $script:SourceId.ToLowerInvariant()
        $world.Docs[$sourceKey] = Get-Fixture -Name 'synthetic-source-database.json'
        $world.Docs["$sourceKey/backupshorttermretentionpolicies/default"] = Get-Fixture -Name 'synthetic-short-term-policy.json'
        $world.Docs["$sourceKey/backuplongtermretentionpolicies/default"] = Get-Fixture -Name 'synthetic-long-term-policy.json'
        $world.Docs[($script:LtrPrefix.TrimEnd('/')).ToLowerInvariant()] = Get-Fixture -Name 'synthetic-ltr-backups.json'
        $world.Docs[($script:SourceServerId + '/recoverableDatabases').ToLowerInvariant()] = Get-Fixture -Name 'synthetic-recoverable-databases.json'
        $world.Docs[("/subscriptions/$TwinSubscription/providers/Microsoft.Sql/locations/$script:Region/capabilities").ToLowerInvariant()] = Get-Fixture -Name 'synthetic-capabilities.json'
        $subnets = @(foreach ($name in $Subnet) { @{ id = "$vnetId/subnets/$name"; name = $name; properties = @{ addressPrefix = '10.0.1.0/24'; delegations = @() } } })
        $world.Docs[$vnetId.ToLowerInvariant()] = @{ id = $vnetId; name = ($vnetId -split '/')[-1]; type = 'Microsoft.Network/virtualNetworks'; location = $script:Region; properties = @{ subnets = $subnets } }
        $world.Docs[$script:MiId.ToLowerInvariant()] = Get-Fixture -Name 'synthetic-managed-instance.json'
        $world.Docs[$script:MiSourceId.ToLowerInvariant()] = Get-Fixture -Name 'synthetic-managed-database.json'
        $world.Docs[('/subscriptions/{0}/providers/Microsoft.Sql/locations/{1}/longTermRetentionManagedInstances/mi-prod-001/longTermRetentionDatabases/db-orders/longTermRetentionManagedInstanceBackups' -f $script:Sub, $script:Region).ToLowerInvariant()] = Get-Fixture -Name 'synthetic-managed-ltr-backups.json'

        $runId = [string]$Context.RunId
        $sourceId = $script:SourceId
        $reply = {
            param($Call)
            $path = [string]$Call.Path
            $key = $path.ToLowerInvariant()
            $method = [string]$Call.Method
            foreach ($fault in $world.Faults) {
                if ($fault.Method -ceq $method -and $key -match $fault.Pattern -and [int]$fault.Times -gt 0) {
                    $fault.Times = [int]$fault.Times - 1
                    return $failure[[int]$fault.Status]
                }
            }
            foreach ($hook in $world.Hooks) { if ($hook.Method -ceq $method -and $key -match $hook.Pattern) { & $hook.Action $world.Context } }

            if ($key -ceq 'https://graph.microsoft.com/v1.0/me') { return @{ id = $world.Settings.MeId } }
            if ($method -ceq 'POST' -and $key.EndsWith('/providers/microsoft.resourcegraph/resources', [System.StringComparison]::Ordinal)) {
                $rows = @()
                for ($index = 1; $index -le [int]$world.Settings.GraphRows; $index++) { $rows += @{ id = $(if ($index -eq 1) { $sourceId } else { $sourceId + [string]$index }); name = 'db-orders'; resourceGroup = 'rg-prod-app' } }
                return @{ data = @($rows); resultTruncated = 'false' }
            }
            if ($method -ceq 'DELETE') {
                if (-not $world.Store.ContainsKey($key)) { return $failure[404] }
                $world.Store.Remove($key)
                foreach ($child in @($world.Store.Keys | Where-Object { $_.StartsWith($key + '/', [System.StringComparison]::Ordinal) })) { $world.Store.Remove($child) }
                return $null
            }
            if ($method -ceq 'PUT') {
                $refs = @(foreach ($ref in @($world.Context.Restore.CleanupRefs)) { '{0} {1}' -f $ref.kind, $ref.resourceId })
                $world.Puts.Add([pscustomobject]@{ Index = $Call.Index; Path = $path; ApiVersion = $Call.ApiVersion; Body = $Call.Body; Refs = $refs; At = [datetime]::UtcNow })
                $body = $Call.Body
                $stored = @{ id = $path; name = ($path -split '/')[-1] }
                foreach ($name in 'location', 'tags', 'sku') { if ($body -is [System.Collections.IDictionary] -and $body.Contains($name)) { $stored[$name] = $body[$name] } }
                $properties = @{}
                if ($body -is [System.Collections.IDictionary] -and $body.Contains('properties')) { foreach ($name in @($body['properties'].Keys)) { $properties[$name] = $body['properties'][$name] } }
                if ($key -match '/databases/[^/]+$') { $properties['status'] = 'Restoring' }
                elseif ($key -match '/providers/microsoft\.sql/servers/[^/]+$') { $properties['state'] = [string]$world.Settings.ServerState }
                else { $properties['provisioningState'] = 'Succeeded' }
                $stored['properties'] = $properties
                $world.Store[$key] = $stored
                return $stored
            }
            if ($method -cne 'GET') { return $failure[500] }

            $tagsSuffix = '/providers/microsoft.resources/tags/default'
            if ($key.EndsWith($tagsSuffix, [System.StringComparison]::Ordinal)) {
                $owner = $key.Substring(0, $key.Length - $tagsSuffix.Length)
                if ($owner -ceq $twinKey) {
                    if ($world.Settings.TwinGroupMissing) { return $failure[404] }
                    return @{ id = $path; name = 'default'; properties = @{ tags = @{ drillId = $runId } } }
                }
                if (-not $world.Store.ContainsKey($owner)) { return $failure[404] }
                $document = @{ id = $path; name = 'default'; properties = @{} }
                if ($world.Store[$owner].ContainsKey('tags')) { $document['properties']['tags'] = $world.Store[$owner]['tags'] }
                return $document
            }
            if ($key.EndsWith('/providers/microsoft.authorization/permissions', [System.StringComparison]::Ordinal)) {
                $scope = $key.Substring(0, $key.Length - '/providers/microsoft.authorization/permissions'.Length)
                if ($world.Perms.ContainsKey($scope)) { return @{ value = @($world.Perms[$scope]) } }
                return @{ value = @(@{ actions = @('*'); notActions = @() }) }
            }
            if ($world.Pages.ContainsKey($key)) {
                $pages = @($world.Pages[$key])
                $index = 0
                if ($Call.UriParameter -is [System.Collections.IDictionary] -and $Call.UriParameter.Contains('$skiptoken')) { $index = [int]$Call.UriParameter['$skiptoken'] }
                $page = @{ value = $pages[$index] }
                if ($index -lt $pages.Count - 1) { $page['nextLink'] = 'https://management.azure.com' + $path + '?api-version=2023-08-01&$skiptoken=' + [string]($index + 1) }
                return $page
            }
            if ($world.Store.ContainsKey($key)) {
                $doc = $world.Store[$key]
                $copy = @{}
                foreach ($name in $doc.Keys) { $copy[$name] = $doc[$name] }
                $properties = @{}
                foreach ($name in $doc['properties'].Keys) { $properties[$name] = $doc['properties'][$name] }
                if ($key -match '/databases/[^/]+$') {
                    $reads = [int]$world.DbReads[$key]
                    $world.DbReads[$key] = $reads + 1
                    $properties['status'] = $(if ($world.Settings.DbStatus -ne '') { $world.Settings.DbStatus } elseif ($reads -lt [int]$world.Settings.RestoringReads) { 'Restoring' } else { 'Online' })
                    if ($world.Settings.OmitStatus) { [void]$properties.Remove('status') }
                }
                elseif ($key -match '/providers/microsoft\.sql/servers/[^/]+$') {
                    if ($world.Settings.ServerPublic -ne '') { $properties['publicNetworkAccess'] = $world.Settings.ServerPublic }
                    $connections = @()
                    foreach ($storedKey in @($world.Store.Keys)) {
                        if ($storedKey -notmatch '/providers/microsoft\.network/privateendpoints/[^/]+$') { continue }
                        $endpoint = $world.Store[$storedKey]
                        foreach ($connection in @($endpoint['properties']['privateLinkServiceConnections'])) {
                            if ([string]$connection['properties']['privateLinkServiceId'] -ieq [string]$doc['id']) {
                                $connectionStatus = [string]$world.Settings.ConnectionStatus
                                if ([int]$world.Settings.PendingReads -gt 0) { $connectionStatus = 'Pending'; $world.Settings.PendingReads = [int]$world.Settings.PendingReads - 1 }
                                $connections += @{
                                    id         = ([string]$doc['id'] + '/privateEndpointConnections/' + [string]$endpoint['name'])
                                    name       = [string]$endpoint['name']
                                    properties = @{ privateEndpoint = @{ id = [string]$endpoint['id'] }; privateLinkServiceConnectionState = @{ status = $connectionStatus; description = '' } }
                                }
                            }
                        }
                    }
                    $properties['privateEndpointConnections'] = $connections
                }
                elseif ($key -match '/privateendpoints/[^/]+$') {
                    $states = @($world.Settings.PeStates)
                    $position = [math]::Min([int]$world.Settings.PeReads, [int]($states.Count - 1))
                    $world.Settings.PeReads = [int]$world.Settings.PeReads + 1
                    $properties['provisioningState'] = [string]$states[$position]
                }
                $copy['properties'] = $properties
                return $copy
            }
            if ($world.Docs.ContainsKey($key)) { return $world.Docs[$key] }
            foreach ($listed in 'firewallrules', 'virtualnetworkrules') {
                if ($key.EndsWith('/' + $listed, [System.StringComparison]::Ordinal)) {
                    $owner = $key.Substring(0, $key.Length - $listed.Length - 1)
                    if (-not $world.Store.ContainsKey($owner)) { return $failure[404] }
                    return @{ value = @($(if ($listed -ceq 'firewallrules') { $world.Settings.FirewallRules } else { $world.Settings.NetworkRules })) }
                }
            }
            if ($key.EndsWith('/operations', [System.StringComparison]::Ordinal)) {
                $owner = $key.Substring(0, $key.Length - '/operations'.Length)
                if (-not $world.Store.ContainsKey($owner)) { return $failure[404] }
                if ($world.Settings.NoOperations) { return @{ value = @() } }
                $created = @($world.Puts | Where-Object { $_.Path.ToLowerInvariant() -ceq $owner } | Select-Object -Last 1)
                $origin = $(if ($created.Count -gt 0) { $created[0].At } else { [datetime]::UtcNow.AddSeconds(-1) })
                $number = 0
                $records = @(foreach ($offset in @($world.Settings.OperationOffsets)) {
                        $number++
                        $begin = $origin.AddSeconds([double]$offset)
                        @{ id = $path + '/' + [string]$number; name = [string]$number; properties = @{ databaseName = ($owner -split '/')[-1]; operation = 'CREATE'; operationFriendlyName = 'CREATE DATABASE'; percentComplete = 100; state = 'Succeeded'; startTime = $begin.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) } }
                    })
                return @{ value = $records }
            }
            foreach ($listed in 'virtualnetworklinks') {
                if ($key.EndsWith('/' + $listed, [System.StringComparison]::Ordinal)) {
                    $below = @($world.Store.Keys | Where-Object { $_.StartsWith($key + '/', [System.StringComparison]::Ordinal) -and $_.IndexOf('/', $key.Length + 1) -lt 0 } | Sort-Object | ForEach-Object { $world.Store[$_] })
                    return @{ value = $below }
                }
            }
            $failure[404]
        }.GetNewClosure()
        $world.Mock = New-DataRestoreMock -Route @(@{ Pattern = '.'; Reply = $reply })
        $world
    }

    function Add-WorldFault {
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Pattern, [Parameter(Mandatory)][int]$Status, [int]$Times = 1)
        $World.Faults.Add(@{ Method = $Method; Pattern = $Pattern; Status = $Status; Times = $Times })
    }

    function Add-WorldHook {
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Pattern, [Parameter(Mandatory)][scriptblock]$Action)
        $World.Hooks.Add(@{ Method = $Method; Pattern = $Pattern; Action = $Action })
    }

    function Set-WorldDoc {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it changes a fake in memory.')]
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][object]$Document)
        $World.Docs[$Path.ToLowerInvariant()] = $Document
    }

    function Get-WorldDoc {
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Path)
        $World.Docs[$Path.ToLowerInvariant()]
    }

    function Get-Put {
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Like)
        , @($World.Puts | Where-Object { $_.Path -like $Like })
    }

    function Get-ServerPut { param([Parameter(Mandatory)][pscustomobject]$World) $found = @($World.Puts | Where-Object { $_.Path -match '/providers/Microsoft\.Sql/servers/[^/]+$' }); $found[0] }
    function Get-DatabasePut { param([Parameter(Mandatory)][pscustomobject]$World) $found = @($World.Puts | Where-Object { $_.Path -match '/databases/[^/]+$' }); $found[0] }

    # A full run on a fresh context with the provider script: the world, the context and what the call answered.
    function Invoke-Restore {
        param(
            [hashtable]$Option = @{},
            [string]$At,
            [scriptblock]$Prepare,
            [switch]$Simulate,
            [switch]$Preflight,
            [pscustomobject]$Context,
            [pscustomobject]$World
        )
        if (-not $Option.ContainsKey('sourceResourceId')) { $Option['sourceResourceId'] = $script:SourceId }
        if (-not $Option.ContainsKey('adminObjectId')) { $Option['adminObjectId'] = [guid]::NewGuid().ToString() }
        if ($null -eq $Context) { $Context = New-Ctx -Option $Option -At $At }
        if ($null -eq $World) { $World = New-SqlWorld -Context $Context }
        if ($null -ne $Prepare) { & $Prepare $World $Context }
        $arguments = @{ Context = $Context; Option = $Option; Preflight = $Preflight; Simulate = $Simulate }
        $call = Invoke-Provider @arguments
        [pscustomobject]@{ Context = $Context; World = $World; Call = $call; Result = $call.Result; Option = $Option }
    }

    function Get-CheckId { param([Parameter(Mandatory)][object]$Checks) , @($Checks | ForEach-Object { [string]$_.id }) }

    function Get-Check {
        param([Parameter(Mandatory)][object]$Checks, [Parameter(Mandatory)][string]$Id)
        $found = @($Checks | Where-Object { [string]$_.id -ceq $Id })
        if ($found.Count -eq 0) { return $null }
        $found[0]
    }

    # What a test changes in the answers of the service.
    function Set-SourceProperty {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it changes a fake in memory.')]
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Name, [AllowNull()][object]$Value)
        (Get-WorldDoc -World $World -Path $script:SourceId)['properties'][$Name] = $Value
    }

    function Set-LtrBackup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it changes a fake in memory.')]
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Time)
        $items = @(foreach ($instant in $Time) {
                $stamp = (ConvertTo-Utc -Text $instant).Ticks
                @{ id = ($script:LtrPrefix + '00000000-0000-0000-0000-000000000000;' + $stamp); name = ('00000000-0000-0000-0000-000000000000;' + $stamp); properties = @{ backupTime = $instant; backupExpirationTime = '2036-01-01T00:00:00Z'; databaseName = 'db-orders'; serverName = 'sql-prod-001' } }
            })
        Set-WorldDoc -World $World -Path $script:LtrPrefix.TrimEnd('/') -Document @{ value = $items }
    }

    function Set-NoGeo {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it changes a fake in memory.')]
        param([Parameter(Mandatory)][pscustomobject]$World)
        Set-SourceProperty -World $World -Name 'currentBackupStorageRedundancy' -Value 'Local'
        Set-SourceProperty -World $World -Name 'requestedBackupStorageRedundancy' -Value 'Local'
    }

    function Set-Recoverable {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it changes a fake in memory.')]
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][AllowEmptyCollection()][hashtable[]]$Item)
        Set-WorldDoc -World $World -Path ($script:SourceServerId + '/recoverableDatabases') -Document @{ value = @($Item) }
    }

    function Get-RefText {
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Ref)
        , @($Ref | ForEach-Object { '{0} {1}' -f $_.kind, $_.resourceId })
    }

    function Get-TwinId {
        param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Tail)
        '/subscriptions/{0}/resourceGroups/{1}/providers/{2}' -f $script:Sub, $Context.Twin.ResourceGroup, $Tail
    }

    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'restore-provider-result.schema.json'
    $script:SchemaText = [System.IO.File]::ReadAllText($script:SchemaPath)
    function Test-ResultSchema {
        param([Parameter(Mandatory)][object]$Result)
        [bool](Test-Json -Json (ConvertTo-Json -InputObject $Result -Depth 20) -Schema $script:SchemaText -ErrorAction SilentlyContinue)
    }
}

AfterAll {
    & (Get-Module RestoreProvider) { Remove-Variable -Name CleanupDeleteTiming -Scope Script -ErrorAction SilentlyContinue }
    Restore-DataRestoreExitCodeState -State $script:ExitCodeBefore
    Exit-OfflineEnvironment -State $script:NoAzure
    Remove-DataRestoreModuleSince -State $script:ModuleState
}

Describe 'the provider script: the rules that a scan reads from its tree' {

    BeforeAll {
        $script:P = Get-ProviderTree
        function Get-CommandNode {
            param([Parameter(Mandatory)][scriptblock]$Where)
            , @($script:P.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object { & $Where $_ })
        }
        function Test-InFinally {
            param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Node)
            $parent = $Node.Parent
            while ($null -ne $parent) {
                if ($parent -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $parent.Finally -and $parent.Finally.Extent.StartOffset -le $Node.Extent.StartOffset -and $parent.Finally.Extent.EndOffset -ge $Node.Extent.EndOffset) { return $true }
                $parent = $parent.Parent
            }
            $false
        }
    }

    It 'exists, parses, is ASCII, and holds no GUID literal, no tab and no api-version literal (every version comes from Get-DataRestoreApiVersion)' {
        Test-Path -LiteralPath $script:ProviderPath | Should -BeTrue
        $script:P.Errors.Count | Should -Be 0
        [regex]::IsMatch($script:P.Text, '[^\x09\x0A\x0D\x20-\x7E]') | Should -BeFalse
        [regex]::IsMatch($script:P.Text, '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}') | Should -BeFalse
        [regex]::IsMatch($script:P.Text, '[0-9]{4}-[0-9]{2}-[0-9]{2}') | Should -BeFalse
        $script:P.Text | Should -Not -Match '\t'
    }

    It 'takes Context, Options and Preflight, declares SupportsShouldProcess, and has no parameter that could hold a password, a key or a token' {
        $block = $script:P.Tree.ParamBlock
        $names = @($block.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $names | Should -Be @('Context', 'Options', 'Preflight')
        $binding = @($block.Attributes | Where-Object { $_.TypeName.Name -ceq 'CmdletBinding' })
        $binding.Count | Should -Be 1
        @($binding[0].NamedArguments | Where-Object { $_.ArgumentName -ceq 'SupportsShouldProcess' }).Count | Should -Be 1
        foreach ($name in $names) { $name | Should -Not -Match '(?i)pass|secret|key|token|credential|login' }
    }

    It 'imports the modules that it calls at its top, by the lib folder of its own file, plainly (no -Force, no -Global), and never inside a function' {
        $imports = Get-CommandNode -Where { param($call) $call.GetCommandName() -ceq 'Import-Module' }
        $imports.Count | Should -BeGreaterThan 0
        $wanted = 'ScanEngine.Common', 'ForgeRunTag', 'RestoreProvider', 'RestorePreflight', 'DrPipeline.Common', 'DataServiceRestore.Common'
        foreach ($name in $wanted) { @($imports | Where-Object { $_.Extent.Text -match ("'" + [regex]::Escape($name) + "\.psm1'") }).Count | Should -Be 1 -Because "the module $name is imported once" }
        foreach ($import in $imports) {
            $import.Extent.Text | Should -Not -Match '-Force|-Global'
            $import.Extent.Text | Should -Match 'PSScriptRoot'
            $function = $import.Parent
            while ($null -ne $function -and $function -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $function = $function.Parent }
            $null -eq $function | Should -BeTrue -Because 'an import inside a function would load the module for that call only'
        }
    }

    It 'has no DELETE string constant in any letter case, no Remove-Az command, no second delete path and no tag proof of its own' {
        $strings = @($script:P.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))
        foreach ($string in $strings) { [string]$string.Value | Should -Not -Match '(?i)\A\s*delete\s*\z' }
        $names = @(Get-CommandNode -Where { $true } | ForEach-Object { $_.GetCommandName() })
        @($names | Where-Object { $_ -like 'Remove-*' }).Count | Should -Be 0
        @($names | Where-Object { $_ -in @('Invoke-CleanupDelete', 'Invoke-DataRestoreArmDelete', 'Test-RunTagProvenance') }).Count | Should -Be 0
        $table = $script:P.Tree.Find({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$script:SqlCalls' }, $true)
        $table | Should -Not -BeNullOrEmpty
        $outside = $script:P.Text.Remove($table.Extent.StartOffset, $table.Extent.EndOffset - $table.Extent.StartOffset)
        $outside | Should -Not -Match '(?i)tags/default|drillId' -Because 'the tag proof is the executor''s and the wrapper''s; the one place that names the tags path is the table of calls, as a pattern'
        $comparisons = @($script:P.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.BinaryExpressionAst] -and $node.Extent.Text -match 'createdByRunId' }, $true))
        $comparisons.Count | Should -Be 0
        $methodCalls = Get-CommandNode -Where { param($call) $call.GetCommandName() -ceq 'Invoke-ScanAzRest' -and $call.Extent.Text -match '(?i)-Method\s+''?(DELETE|PATCH|POST)' }
        $methodCalls.Count | Should -Be 0
    }

    It 'calls Invoke-RestoreCleanup only in a finally clause, at least once, and asks no confirmation of the operator for it' {
        $cleanup = Get-CommandNode -Where { param($call) $call.GetCommandName() -ceq 'Invoke-RestoreCleanup' }
        $cleanup.Count | Should -BeGreaterThan 0
        foreach ($call in $cleanup) {
            (Test-InFinally -Node $call) | Should -BeTrue
            $call.Extent.Text | Should -Match '-Confirm:\$false'
        }
    }

    It 'has no Write-Host, no empty catch, no loop that sleeps, no role helper and no call that creates a role assignment' {
        $names = @(Get-CommandNode -Where { $true } | ForEach-Object { $_.GetCommandName() })
        $names | Should -Not -Contain 'Write-Host'
        $names | Should -Not -Contain 'Start-Sleep'
        @($names | Where-Object { $_ -match 'Role|Grant' }).Count | Should -Be 0
        $catches = @($script:P.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] }, $true))
        foreach ($catch in $catches) { $catch.Body.Statements.Count | Should -BeGreaterThan 0 }
    }

    It 'sends every write through one function, Invoke-SqlPut, whose first act is Assert-DataRestoreWriteTarget, and nothing else sends a body' {
        $puts = Get-CommandNode -Where { param($call) $call.GetCommandName() -ceq 'Invoke-ScanAzRest' -and $call.Extent.Text -match '-Method\s+PUT' }
        $puts.Count | Should -Be 1
        $function = $puts[0].Parent
        while ($null -ne $function -and $function -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $function = $function.Parent }
        $function.Name | Should -BeExactly 'Invoke-SqlPut'
        $guard = @($function.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Assert-DataRestoreWriteTarget' }, $true))
        $guard.Count | Should -BeGreaterThan 0
        $guard[0].Extent.StartOffset | Should -BeLessThan $puts[0].Extent.StartOffset
        $bodyCalls = Get-CommandNode -Where { param($call) $call.GetCommandName() -ceq 'Invoke-ScanAzRest' -and $call.Extent.Text -match '-Body' }
        $bodyCalls.Count | Should -Be 1
    }

    It 'reads each option with a literal key, passes no whole Options table to another function, and reads exactly the options that the descriptor lists' {
        $variables = @($script:P.Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -ceq 'Options' }, $true))
        $keys = [System.Collections.Generic.List[string]]::new()
        foreach ($variable in $variables) {
            $parent = $variable.Parent
            if ($parent -is [System.Management.Automation.Language.ParameterAst]) { continue }
            $parent | Should -BeOfType ([System.Management.Automation.Language.IndexExpressionAst]) -Because 'Options is only read by key'
            $parent.Index | Should -BeOfType ([System.Management.Automation.Language.StringConstantExpressionAst])
            $keys.Add([string]$parent.Index.Value)
        }
        $descriptor = Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json
        $listed = @($descriptor.options.schema.properties.PSObject.Properties.Name | Sort-Object)
        @($keys | Sort-Object -Unique) | Should -Be $listed
    }

    It 'asks Assert-NotSourceCellRg before any call of Azure: a context whose twin group is the source CELL group stops the script with nothing sent' {
        $context = New-Ctx
        $context.SourceCellRg = [string]$context.TwinRg
        $world = New-SqlWorld -Context $context
        { Invoke-Provider -Context $context -Option @{ sourceResourceId = $script:SourceId } } | Should -Throw '*SAFETY GUARD*'
        @(Get-DataRestoreCallLog -Mock $world.Mock).Count | Should -Be 0
        { Invoke-Provider -Context $context -Option @{ sourceResourceId = $script:SourceId } -Preflight } | Should -Throw '*SAFETY GUARD*'
        @(Get-DataRestoreCallLog -Mock $world.Mock).Count | Should -Be 0
    }
}

Describe 'the pre-flight' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
    }

    It 'answers exactly one object with a checks list, in the order of its checks, each check once with the members id, state and reason only, and sends only reads' {
        $run = Invoke-Restore -Preflight
        $run.Call.Count | Should -Be 1
        @($run.Result.PSObject.Properties.Name) | Should -Be @('checks')
        $ids = Get-CheckId -Checks $run.Result.checks
        $ids | Should -Be @('target-group', 'target-vnet', 'customer-config', 'role', 'region', 'csr-constraint', 'retention')
        foreach ($check in $run.Result.checks) {
            @($check.PSObject.Properties.Name) | Should -Be @('id', 'state', 'reason')
            $check.state | Should -BeExactly 'pass'
            $check.reason | Should -BeNullOrEmpty
        }
        @(Get-DataRestoreCallLog -Mock $run.World.Mock | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        $run.World.Puts.Count | Should -Be 0
        @($run.Context.Restore.CleanupRefs).Count | Should -Be 0
        Assert-OnlyTwinWrites -Mock $run.World.Mock -Context $run.Context
    }

    It 'asks Resource Graph for the source when no option names one, and takes the one resource that it finds' {
        $option = @{ sourceResourceId = $null; adminObjectId = [guid]::NewGuid().ToString() }
        $context = New-Ctx -Option $option
        $world = New-SqlWorld -Context $context
        $run = Invoke-Restore -Option $option -Preflight -Context $context -World $world
        (Get-Check -Checks $run.Result.checks -Id 'customer-config').state | Should -BeExactly 'pass'
        $graph = @(Get-DataRestoreCallLog -Mock $world.Mock -Method 'POST')
        $graph.Count | Should -Be 1
        $graph[0].Path | Should -Match '/providers/Microsoft\.ResourceGraph/resources$'
    }

    It 'is unavailable(customer-config) and names options.sourceResourceId when Resource Graph finds none or several' {
        foreach ($rows in 0, 2) {
            $option = @{ sourceResourceId = $null; adminObjectId = [guid]::NewGuid().ToString() }
            $context = New-Ctx -Option $option
            $world = New-SqlWorld -Context $context
            $world.Settings.GraphRows = $rows
            $run = Invoke-Restore -Option $option -Preflight -Context $context -World $world
            $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -Match 'options\.sourceResourceId'
            (Get-Check -Checks $run.Result.checks -Id 'role') | Should -BeNullOrEmpty -Because 'nothing that needs the source is judged without it'
            @(Get-DataRestoreCallLog -Mock $world.Mock -Method 'GET' -PathLike 'sql-prod-001').Count | Should -Be 0
        }
    }

    It 'is unavailable(target-group) with the reason of the core check when the twin group is not there' {
        $run = Invoke-Restore -Preflight -Prepare { param($world) $world.Settings.TwinGroupMissing = $true }
        $check = Get-Check -Checks $run.Result.checks -Id 'target-group'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly 'group-not-found'
    }

    It 'is unavailable(target-vnet) when the twin network has no subnet whose name ends -pe, or several, and a pass with one: the same answer as New-DataRestorePrivateAccess gives on the same network' -ForEach @(
        @{ Shape = 'none'; Subnets = @('snet-forge-vm', 'snet-other'); Expected = 'unavailable' }
        @{ Shape = 'one'; Subnets = @('snet-forge-pe', 'snet-forge-vm'); Expected = 'pass' }
        @{ Shape = 'several'; Subnets = @('snet-a-pe', 'snet-b-pe'); Expected = 'unavailable' }
        @{ Shape = 'one, in capitals (the rule is case-sensitive, as in the module)'; Subnets = @('snet-forge-PE', 'snet-forge-vm'); Expected = 'unavailable' }
        @{ Shape = 'one, next to one in capitals'; Subnets = @('snet-forge-pe', 'snet-other-PE'); Expected = 'pass' }
    ) {
        $context = New-Ctx -Option @{ sourceResourceId = $script:SourceId }
        $world = New-SqlWorld -Context $context -Subnet $Subnets
        $run = Invoke-Restore -Option @{ sourceResourceId = $script:SourceId } -Preflight -Context $context -World $world
        $check = Get-Check -Checks $run.Result.checks -Id 'target-vnet'
        $check.state | Should -BeExactly $Expected
        if ($Expected -ceq 'unavailable') { $check.reason | Should -Match '-pe' }

        $moduleContext = New-Ctx
        [void](New-SqlWorld -Context $moduleContext -Subnet $Subnets)
        $target = "/subscriptions/$script:Sub/resourceGroups/$($moduleContext.Twin.ResourceGroup)/providers/Microsoft.Sql/servers/$script:ServerName"
        $moduleCheck = New-DataRestorePrivateAccess -Context $moduleContext -TargetResourceId $target -Kind 'sql-server' -Confirm:$false
        $moduleCheck.state | Should -BeExactly $Expected -Because 'the pre-flight and the module share one rule for the endpoint subnet'
    }

    It 'is unavailable(target-vnet) when the twin network does not exist' {
        $run = Invoke-Restore -Preflight -Prepare { param($world, $context) $world.Docs.Remove($context.Twin.VnetId.ToLowerInvariant()) }
        (Get-Check -Checks $run.Result.checks -Id 'target-vnet').state | Should -BeExactly 'unavailable'
    }

    It 'is unavailable(role) when an action is missing at the twin group or at the source, and when the permissions cannot be read; the source is then never read' -ForEach @(
        @{ Where = 'twin'; Reason = 'action-not-granted' }
        @{ Where = 'source'; Reason = 'action-not-granted' }
        @{ Where = 'probe'; Reason = 'probe-unavailable' }
    ) {
        $run = Invoke-Restore -Preflight -Prepare {
            param($world, $context)
            $twinScope = ('/subscriptions/{0}/resourceGroups/{1}' -f $script:Sub, $context.Twin.ResourceGroup).ToLowerInvariant()
            if ($Where -ceq 'twin') { $world.Perms[$twinScope] = @(@{ actions = @('Microsoft.Resources/tags/read'); notActions = @() }) }
            if ($Where -ceq 'source') { $world.Perms[$script:SourceId.ToLowerInvariant()] = @(@{ actions = @('Microsoft.Sql/servers/databases/read'); notActions = @() }) }
            if ($Where -ceq 'probe') { Add-WorldFault -World $world -Method 'GET' -Pattern 'permissions$' -Status 403 -Times 10 }
        }
        $check = Get-Check -Checks $run.Result.checks -Id 'role'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly $Reason
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'GET' | Where-Object { $_.Path -like '*/databases/db-orders*' -and $_.Path -notlike '*/providers/Microsoft.Authorization/permissions' }).Count | Should -Be 0
        (Get-Check -Checks $run.Result.checks -Id 'retention') | Should -BeNullOrEmpty
    }

    It 'is satisfied by the actions that the descriptor lists as the roles of the identity, scope by scope (the descriptor and the pre-flight say the same; the table test below says it action by action)' {
        $descriptor = Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json
        $twinActions = @($descriptor.identityRoles | Where-Object { $_.scope -ceq 'twin-rg' } | ForEach-Object { $_.actions } | ForEach-Object { $_ })
        $sourceActions = @($descriptor.identityRoles | Where-Object { $_.scope -ceq 'source' } | ForEach-Object { $_.actions } | ForEach-Object { $_ })
        $twinActions.Count | Should -BeGreaterThan 0
        $sourceActions.Count | Should -BeGreaterThan 0
        $all = Invoke-Restore -Preflight -Prepare {
            param($world, $context)
            $world.Perms[('/subscriptions/{0}/resourceGroups/{1}' -f $script:Sub, $context.Twin.ResourceGroup).ToLowerInvariant()] = @(@{ actions = $twinActions; notActions = @() })
            $world.Perms[$script:SourceId.ToLowerInvariant()] = @(@{ actions = $sourceActions; notActions = @() })
            $world.Perms[('/subscriptions/{0}' -f $script:Sub)] = @(@{ actions = $sourceActions; notActions = @() })
        }
        (Get-Check -Checks $all.Result.checks -Id 'role').state | Should -BeExactly 'pass'
    }

    It 'is unavailable(customer-config) and names the option for an option that is not valid: <Name>' -ForEach @(
        @{ Name = 'targetKind'; Value = 'cluster' }
        @{ Name = 'targetKind'; Value = 7 }
        @{ Name = 'targetKind'; Value = 'Managed-Instance' }
        @{ Name = 'targetKind'; Value = 'SQL-SERVER' }
        @{ Name = 'sku'; Value = 'S 3' }
        @{ Name = 'sku'; Value = 5 }
        @{ Name = 'adminObjectId'; Value = 'not-a-guid' }
        @{ Name = 'pollSeconds'; Value = 0 }
        @{ Name = 'pollSeconds'; Value = 3601 }
        @{ Name = 'pollSeconds'; Value = 'x' }
        @{ Name = 'timeoutMinutes'; Value = 0 }
        @{ Name = 'timeoutMinutes'; Value = 1441 }
        @{ Name = 'timeoutMinutes'; Value = 'x' }
    ) {
        $option = @{ $Name = $Value }
        $run = Invoke-Restore -Option $option -Preflight
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match ('options\.' + $Name)
    }

    It 'says that options.sku is no service objective name, before it says anything of the capabilities, for a name of a wrong shape: <Case>' -ForEach @(
        @{ Case = 'a new line at the end'; Value = "S3`n" }
        @{ Case = 'a space inside'; Value = 'S 3' }
        @{ Case = 'a digit first'; Value = '3S' }
        @{ Case = 'a name of 33 characters'; Value = ('S' * 33) }
        @{ Case = 'a number'; Value = 5 }
    ) {
        $run = Invoke-Restore -Option @{ sku = $Value } -Preflight
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.sku is not the name of a service objective\.'
    }

    It 'reads a name of one to 32 characters in options.sku as a name and leaves the answer to the capabilities: <Length>' -ForEach @(
        @{ Length = 1 }
        @{ Length = 32 }
    ) {
        $run = Invoke-Restore -Option @{ sku = ('S' * $Length) } -Preflight
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Not -Match 'is not the name of a service objective'
        $check.reason | Should -Match 'does not offer'
    }

    It 'is unavailable(customer-config) and says that options.targetManagedInstanceId needs targetKind managed-instance: <Case>' -ForEach @(
        @{ Case = 'no targetKind'; Kind = '' }
        @{ Case = 'targetKind sql-server'; Kind = 'sql-server' }
    ) {
        $option = @{ targetManagedInstanceId = $script:MiId }
        if ($Kind.Length -gt 0) { $option['targetKind'] = $Kind }
        $run = Invoke-Restore -Option $option -Preflight
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.targetManagedInstanceId is given, but options\.targetKind is not managed-instance\.'
    }

    It 'is unavailable(customer-config) and says that the source cannot be seen when the source database cannot be read, and adds no retention check' {
        $run = Invoke-Restore -Preflight -Prepare { param($world) [void]$world.Docs.Remove($script:SourceId.ToLowerInvariant()) }
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'The source database that options\.sourceResourceId names does not exist, or the operator cannot see it\.'
        (Get-Check -Checks $run.Result.checks -Id 'retention') | Should -BeNullOrEmpty
    }

    It 'accepts the bounds of pollSeconds (1 and 3600) and of timeoutMinutes (1 and 1440)' -ForEach @(
        @{ Name = 'pollSeconds'; Value = 1 }
        @{ Name = 'pollSeconds'; Value = 3600 }
        @{ Name = 'timeoutMinutes'; Value = 1 }
        @{ Name = 'timeoutMinutes'; Value = 1440 }
    ) {
        $run = Invoke-Restore -Option @{ $Name = $Value } -Preflight
        (Get-Check -Checks $run.Result.checks -Id 'customer-config').state | Should -BeExactly 'pass'
    }

    It 'takes exactly the range that the descriptor schema states for <Name>: its minimum and its maximum are accepted and one beyond each is refused (the schema says <Minimum> to <Maximum>)' -ForEach @(
        @{ Name = 'pollSeconds'; Minimum = 1; Maximum = 3600 }
        @{ Name = 'timeoutMinutes'; Minimum = 1; Maximum = 1440 }
    ) {
        $schema = ([System.IO.File]::ReadAllText($script:DescriptorPath) | ConvertFrom-Json).options.schema.properties.$Name
        $schema.type | Should -BeExactly 'integer'
        $schema.minimum | Should -Be $Minimum
        $schema.maximum | Should -Be $Maximum
        foreach ($value in @([int]$schema.minimum, [int]$schema.maximum)) {
            $accepted = Invoke-Restore -Option @{ $Name = $value } -Preflight
            (Get-Check -Checks $accepted.Result.checks -Id 'customer-config').state | Should -BeExactly 'pass' -Because "$Name = $value lies inside the schema"
        }
        foreach ($value in @(([int]$schema.minimum - 1), ([int]$schema.maximum + 1))) {
            $refused = Invoke-Restore -Option @{ $Name = $value } -Preflight
            $check = Get-Check -Checks $refused.Result.checks -Id 'customer-config'
            $check.state | Should -BeExactly 'unavailable' -Because "$Name = $value lies outside the schema"
            $check.reason | Should -Match ('options\.' + $Name)
        }
    }

    It 'resolves the administrator from the signed-in principal when options.adminObjectId is absent, and is unavailable(customer-config) naming it when that cannot be read' {
        $context = New-Ctx -Option @{ sourceResourceId = $script:SourceId }
        $world = New-SqlWorld -Context $context
        $run = Invoke-Restore -Option @{ sourceResourceId = $script:SourceId; adminObjectId = $null } -Preflight -Context $context -World $world
        (Get-Check -Checks $run.Result.checks -Id 'customer-config').state | Should -BeExactly 'pass'
        @(Get-DataRestoreCallLog -Mock $world.Mock -PathLike 'graph.microsoft.com').Count | Should -Be 1
        $broken = New-Ctx -Option @{ sourceResourceId = $script:SourceId }
        $brokenWorld = New-SqlWorld -Context $broken
        Add-WorldFault -World $brokenWorld -Method 'GET' -Pattern 'graph\.microsoft\.com' -Status 403 -Times 5
        $failed = Invoke-Restore -Option @{ sourceResourceId = $script:SourceId; adminObjectId = $null } -Preflight -Context $broken -World $brokenWorld
        $check = Get-Check -Checks $failed.Result.checks -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.adminObjectId'
    }

    It 'is unavailable(csr-constraint) when the twin is in another subscription than the source (long-term retention and geo-restore stay in the source subscription), and not for the same one in another letter case' {
        $option = @{ sourceResourceId = $script:SourceId; adminObjectId = [guid]::NewGuid().ToString() }
        $other = New-Ctx -Option $option -SubscriptionId $script:OtherSub
        $otherWorld = New-SqlWorld -Context $other -TwinSubscription $script:OtherSub
        $run = Invoke-Restore -Option $option -Preflight -Context $other -World $otherWorld
        $check = Get-Check -Checks $run.Result.checks -Id 'csr-constraint'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'subscription'

        $twinSub = '00000000-0000-0000-0000-00000000000a'
        $upperId = $script:SourceId.Replace($script:Sub, $twinSub.ToUpperInvariant())
        $sameOption = @{ sourceResourceId = $upperId; adminObjectId = [guid]::NewGuid().ToString() }
        $same = New-Ctx -Option $sameOption -SubscriptionId $twinSub
        $sameWorld = New-SqlWorld -Context $same -TwinSubscription $twinSub
        foreach ($key in @($sameWorld.Docs.Keys | Where-Object { $_.Contains($script:Sub) })) {
            $sameWorld.Docs[$key.Replace($script:Sub, $twinSub)] = $sameWorld.Docs[$key]
        }
        $sameRun = Invoke-Restore -Option $sameOption -Preflight -Context $same -World $sameWorld
        (Get-Check -Checks $sameRun.Result.checks -Id 'csr-constraint').state | Should -BeExactly 'pass'
    }

    It 'is unavailable(region) with the token of the core check when the source database is in another region than the twin, even where a geo-restore would be possible; <Spelled> is the same region as westus (documented: the service spells it with capitals and a space)' -ForEach @(
        @{ Spelled = 'West US'; Expected = 'pass' }
        @{ Spelled = 'westus'; Expected = 'pass' }
        @{ Spelled = 'WESTUS'; Expected = 'pass' }
        @{ Spelled = 'west us 3'; Expected = 'unavailable' }
        @{ Spelled = 'eastus'; Expected = 'unavailable' }
        @{ Spelled = "west`tus"; Expected = 'unavailable' }
    ) {
        $run = Invoke-Restore -Preflight -Prepare {
            param($world)
            $doc = Get-WorldDoc -World $world -Path $script:SourceId
            $doc['location'] = $Spelled
        }
        $check = Get-Check -Checks $run.Result.checks -Id 'region'
        $check.state | Should -BeExactly $Expected
        if ($Expected -ceq 'unavailable' -and $Spelled -ceq 'eastus') { $check.reason | Should -BeExactly 'region-mismatch' }
    }

    It 'answers a real run whose pre-flight is unavailable with the failing check and no failure: nothing is written or recorded, and the coverage names the check: <Case>' -ForEach @(
        @{ Case = 'region'; Wanted = 'region' }
        @{ Case = 'role'; Wanted = 'role' }
        @{ Case = 'target-vnet'; Wanted = 'target-vnet' }
    ) {
        $run = Invoke-Restore -Prepare {
            param($world, $context)
            if ($Wanted -ceq 'region') { (Get-WorldDoc -World $world -Path $script:SourceId)['location'] = 'eastus' }
            if ($Wanted -ceq 'role') { $world.Perms[$script:SourceId.ToLowerInvariant()] = @(@{ actions = @('Microsoft.Sql/servers/databases/read'); notActions = @() }) }
            if ($Wanted -ceq 'target-vnet') { $world.Docs.Remove($context.Twin.VnetId.ToLowerInvariant()) }
        }
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $run.World.Puts.Count | Should -Be 0
        @($run.Result.restoredRefs).Count | Should -Be 0
        @($run.Result.cleanupRefs).Count | Should -Be 0
        @($run.Context.Restore.CleanupRefs).Count | Should -Be 0
        (Get-Check -Checks $run.Result.preflight.checks -Id $Wanted).state | Should -BeExactly 'unavailable'
        (ConvertTo-RestoreModuleResult -Result $run.Result).coverage.reason | Should -BeExactly $Wanted
        (Test-ResultSchema -Result $run.Result) | Should -BeTrue
    }
}

Describe 'the choice of the recovery point (synthetic answers of the service: documented shapes, no live proof)' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
    }

    It 'restores a latest request by geo-restore when the source has geo-redundant backup storage and a recoverable database is listed: createMode Recovery from the recoverable database, tier pitr, source geo-backup, consistency application' {
        $run = Invoke-Restore
        $run.Call.Count | Should -Be 1
        $body = (Get-DatabasePut -World $run.World).Body
        $body['properties']['createMode'] | Should -BeExactly 'Recovery'
        $body['properties']['sourceDatabaseId'] | Should -BeExactly $script:RecoverableId
        $body['properties'].ContainsKey('longTermRetentionBackupResourceId') | Should -BeFalse
        $point = $run.Result.recoveryPoint
        @($point.PSObject.Properties.Name) | Should -Be @('id', 'createdAt', 'tier', 'consistency', 'source')
        $point.id | Should -BeExactly $script:RecoverableId
        $point.createdAt | Should -BeExactly '2026-11-10T11:00:00Z'
        $point.tier | Should -BeExactly 'pitr'
        $point.source | Should -BeExactly 'geo-backup'
        $point.consistency | Should -BeExactly 'application'
    }

    It 'treats geo-zone-redundant storage as geo, in any letter case, and local or zone-redundant storage as not geo' -ForEach @(
        @{ Storage = 'GeoZone'; Mode = 'Recovery' }
        @{ Storage = 'geo'; Mode = 'Recovery' }
        @{ Storage = 'GEO'; Mode = 'Recovery' }
        @{ Storage = 'Zone'; Mode = 'RestoreLongTermRetentionBackup' }
        @{ Storage = 'Local'; Mode = 'RestoreLongTermRetentionBackup' }
    ) {
        $run = Invoke-Restore -Prepare {
            param($world)
            Set-SourceProperty -World $world -Name 'currentBackupStorageRedundancy' -Value $Storage
            Set-SourceProperty -World $world -Name 'requestedBackupStorageRedundancy' -Value $Storage
        }
        (Get-DatabasePut -World $run.World).Body['properties']['createMode'] | Should -BeExactly $Mode
    }

    It 'reads the requested storage redundancy when the current one is absent, and takes neither as no geo storage' {
        $requested = Invoke-Restore -Prepare {
            param($world)
            $properties = (Get-WorldDoc -World $world -Path $script:SourceId)['properties']
            $properties.Remove('currentBackupStorageRedundancy')
        }
        (Get-DatabasePut -World $requested.World).Body['properties']['createMode'] | Should -BeExactly 'Recovery'
        $neither = Invoke-Restore -Prepare {
            param($world)
            $properties = (Get-WorldDoc -World $world -Path $script:SourceId)['properties']
            $properties.Remove('currentBackupStorageRedundancy')
            $properties.Remove('requestedBackupStorageRedundancy')
        }
        (Get-DatabasePut -World $neither.World).Body['properties']['createMode'] | Should -BeExactly 'RestoreLongTermRetentionBackup'
    }

    It 'restores the newest long-term retention backup of a latest request without geo storage: createMode RestoreLongTermRetentionBackup from the backup, tier vault, source long-term-retention, consistency unknown, and the newest by its time and not by its place in the list' {
        $run = Invoke-Restore -Prepare { param($world) Set-NoGeo -World $world }
        $body = (Get-DatabasePut -World $run.World).Body
        $body['properties']['createMode'] | Should -BeExactly 'RestoreLongTermRetentionBackup'
        $body['properties']['longTermRetentionBackupResourceId'] | Should -BeExactly $script:LtrNewest
        $body['properties'].ContainsKey('sourceDatabaseId') | Should -BeFalse
        $point = $run.Result.recoveryPoint
        $point.id | Should -BeExactly $script:LtrNewest
        $point.createdAt | Should -BeExactly '2026-10-27T00:00:00Z'
        $point.tier | Should -BeExactly 'vault'
        $point.source | Should -BeExactly 'long-term-retention'
        $point.consistency | Should -BeExactly 'unknown'
    }

    It 'does not offer a long-term retention backup that has expired: the newest one that has not is restored, and with only expired ones the answer is unavailable(retention)' {
        $make = {
            param([string]$Time, [string]$Expires)
            $stamp = (ConvertTo-Utc -Text $Time).Ticks
            @{ id = ($script:LtrPrefix + '00000000-0000-0000-0000-000000000000;' + $stamp); name = ('00000000-0000-0000-0000-000000000000;' + $stamp); properties = @{ backupTime = $Time; backupExpirationTime = $Expires; databaseName = 'db-orders'; serverName = 'sql-prod-001' } }
        }
        $older = & $make '2026-10-13T00:00:00Z' '2036-01-01T00:00:00Z'
        $newestExpired = & $make '2026-10-20T00:00:00Z' '2026-11-01T00:00:00Z'
        $run = Invoke-Restore -Prepare {
            param($world)
            Set-NoGeo -World $world
            Set-WorldDoc -World $world -Path $script:LtrPrefix.TrimEnd('/') -Document @{ value = @($newestExpired, $older) }
        }
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($run.Result.restoredRefs)[0].restorePointId | Should -BeExactly $older['id'] -Because 'the newer backup has expired and is not offered'
        $none = Invoke-Restore -Preflight -Prepare {
            param($world)
            Set-NoGeo -World $world
            Set-WorldDoc -World $world -Path $script:LtrPrefix.TrimEnd('/') -Document @{ value = @($newestExpired, (& $make '2026-10-13T00:00:00Z' '2026-10-30T00:00:00Z')) }
        }
        $check = Get-Check -Checks $none.Result.checks -Id 'retention'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match '(?i)no eligible|none is listed|long-term retention'
    }

    It 'falls back to the newest long-term retention backup when the source has geo storage and no recoverable database of its name is listed' {
        $run = Invoke-Restore -Prepare { param($world) Set-Recoverable -World $world -Item @(@{ id = ($script:SourceServerId + '/recoverableDatabases/db-other'); name = 'db-other'; properties = @{ lastAvailableBackupDate = '2026-11-10T10:00:00Z' } }) }
        (Get-DatabasePut -World $run.World).Body['properties']['createMode'] | Should -BeExactly 'RestoreLongTermRetentionBackup'
        $run.Result.recoveryPoint.id | Should -BeExactly $script:LtrNewest
    }

    It 'is unavailable(customer-config) and names what the customer would enable when the source has neither geo storage nor a long-term retention policy: Forge changes nothing' {
        $run = Invoke-Restore -Preflight -Prepare {
            param($world)
            Set-NoGeo -World $world
            Set-LtrBackup -World $world -Time @()
            $policy = Get-WorldDoc -World $world -Path ($script:SourceId + '/backupLongTermRetentionPolicies/default')
            $policy['properties'] = @{ weeklyRetention = 'PT0S'; monthlyRetention = 'PT0S'; yearlyRetention = 'PT0S'; weekOfYear = 0 }
        }
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match '(?i)geo-redundant'
        $check.reason | Should -Match '(?i)long-term retention'
        (Get-Check -Checks $run.Result.checks -Id 'retention') | Should -BeNullOrEmpty
        @(Get-DataRestoreCallLog -Mock $run.World.Mock | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'is unavailable(retention) and names what is missing when a policy or geo storage exists and no eligible point is listed yet (the first long-term retention backup can take up to seven days)' -ForEach @(
        @{ Case = 'a long-term retention policy and no backup'; Geo = $false }
        @{ Case = 'geo storage, no recoverable database and no backup'; Geo = $true }
    ) {
        $run = Invoke-Restore -Preflight -Prepare {
            param($world)
            if (-not $Geo) { Set-NoGeo -World $world }
            Set-LtrBackup -World $world -Time @()
            Set-Recoverable -World $world -Item @()
            if ($Geo) {
                $policy = Get-WorldDoc -World $world -Path ($script:SourceId + '/backupLongTermRetentionPolicies/default')
                $policy['properties'] = @{ weeklyRetention = 'PT0S'; monthlyRetention = 'PT0S'; yearlyRetention = 'PT0S'; weekOfYear = 0 }
            }
        }
        $check = Get-Check -Checks $run.Result.checks -Id 'retention'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match '(?i)recoverable database|long-term retention backup'
        (Get-Check -Checks $run.Result.checks -Id 'customer-config').state | Should -BeExactly 'pass'
    }

    It 'restores a point in time from the newest long-term retention backup at or before it, the bound included and a second before excluded: <At>' -ForEach @(
        @{ At = '2026-10-28T00:00:00Z'; Backup = 'LtrNewest' }
        @{ At = '2026-10-27T00:00:00Z'; Backup = 'LtrNewest' }
        @{ At = '2026-10-26T23:59:59Z'; Backup = 'LtrMiddle' }
        @{ At = '2026-10-13T00:00:00Z'; Backup = 'LtrOldest' }
        @{ At = '2026-10-28T02:00:00+02:00'; Backup = 'LtrNewest' }
    ) {
        $run = Invoke-Restore -At $At
        $expected = (Get-Variable -Name $Backup -Scope Script -ValueOnly)
        $body = (Get-DatabasePut -World $run.World).Body
        $body['properties']['createMode'] | Should -BeExactly 'RestoreLongTermRetentionBackup'
        $body['properties']['longTermRetentionBackupResourceId'] | Should -BeExactly $expected
        $run.Result.recoveryPoint.id | Should -BeExactly $expected
        $run.Result.recoveryPoint.tier | Should -BeExactly 'vault'
    }

    It 'is unavailable(pitr-same-server) for a time in the short-term window that no long-term retention backup covers (Azure SQL Database restores a point in time only onto the source server): the first instant of the window included, a second before it excluded' -ForEach @(
        @{ At = '2026-10-05T00:00:00Z'; Id = 'pitr-same-server' }
        @{ At = '2026-10-01T00:00:00Z'; Id = 'pitr-same-server' }
        @{ At = '2026-09-30T23:59:59Z'; Id = 'retention' }
    ) {
        $run = Invoke-Restore -At $At -Preflight -Prepare {
            param($world)
            Set-SourceProperty -World $world -Name 'earliestRestoreDate' -Value '2026-10-01T00:00:00Z'
            Set-LtrBackup -World $world -Time @('2026-10-13T00:00:00Z', '2026-10-27T00:00:00Z')
        }
        $check = Get-Check -Checks $run.Result.checks -Id $Id
        $check.state | Should -BeExactly 'unavailable'
        if ($Id -ceq 'pitr-same-server') { $check.reason | Should -Match '(?i)source server' }
        $other = $(if ($Id -ceq 'retention') { 'pitr-same-server' } else { 'retention' })
        (Get-Check -Checks $run.Result.checks -Id $other) | Should -BeNullOrEmpty
        @(Get-DataRestoreCallLog -Mock $run.World.Mock | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'is unavailable(retention) and names both windows for a time older than the short-term window and than every long-term retention backup, and says that none is listed when none is' {
        $run = Invoke-Restore -At '2026-09-01T00:00:00Z' -Preflight -Prepare {
            param($world)
            Set-SourceProperty -World $world -Name 'earliestRestoreDate' -Value '2026-10-01T00:00:00Z'
            Set-LtrBackup -World $world -Time @('2026-10-13T00:00:00Z', '2026-10-27T00:00:00Z')
        }
        $check = Get-Check -Checks $run.Result.checks -Id 'retention'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match '2026-10-01T00:00:00Z'
        $check.reason | Should -Match '2026-10-13T00:00:00Z'
        $none = Invoke-Restore -At '2026-09-01T00:00:00Z' -Preflight -Prepare {
            param($world)
            Set-SourceProperty -World $world -Name 'earliestRestoreDate' -Value '2026-10-01T00:00:00Z'
            Set-LtrBackup -World $world -Time @()
        }
        $noneCheck = Get-Check -Checks $none.Result.checks -Id 'retention'
        $noneCheck.state | Should -BeExactly 'unavailable'
        $noneCheck.reason | Should -Match '(?i)no long-term retention backup'
    }

    It 'is unavailable(retention) for a time after now, even when a backup is older than it, and for a short-term window that the service does not state' {
        $future = Invoke-Restore -At (Format-Utc -Value ([datetime]::UtcNow.AddDays(1))) -Preflight
        (Get-Check -Checks $future.Result.checks -Id 'retention').state | Should -BeExactly 'unavailable'
        (Get-Check -Checks $future.Result.checks -Id 'retention').reason | Should -Match '(?i)after'
        $unknown = Invoke-Restore -At '2026-10-05T00:00:00Z' -Preflight -Prepare {
            param($world)
            Set-LtrBackup -World $world -Time @('2026-10-13T00:00:00Z')
            (Get-WorldDoc -World $world -Path $script:SourceId)['properties'].Remove('earliestRestoreDate')
        }
        (Get-Check -Checks $unknown.Result.checks -Id 'retention').state | Should -BeExactly 'unavailable'
    }

    It 'names a window of one day when the service states neither the earliest restore point nor a short-term retention policy' {
        $run = Invoke-Restore -At '2026-10-05T00:00:00Z' -Preflight -Prepare {
            param($world)
            $doc = Get-WorldDoc -World $world -Path $script:SourceId
            [void]$doc['properties'].Remove('earliestRestoreDate')
            [void]$world.Docs.Remove(($script:SourceId + '/backupShortTermRetentionPolicies/default').ToLowerInvariant())
        }
        $check = Get-Check -Checks $run.Result.checks -Id 'retention'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'window 1 days'
    }

    It 'reads Context.Restore.RecoveryPoint.at as ISO 8601 text with Z or an offset, or a UTC or local date time, and is unavailable(customer-config) naming it for anything else: <Case>' -ForEach @(
        @{ Case = 'text with no zone'; Value = '2026-10-28T00:00:00'; Valid = $false }
        @{ Case = 'text that is not a time'; Value = 'yesterday'; Valid = $false }
        @{ Case = 'a number'; Value = 20261028; Valid = $false }
        @{ Case = 'a date time of unspecified kind'; Value = [datetime]::SpecifyKind([datetime]'2026-10-28T00:00:00', [System.DateTimeKind]::Unspecified); Valid = $false }
        @{ Case = 'a UTC date time'; Value = [datetime]::SpecifyKind([datetime]'2026-10-28T00:00:00', [System.DateTimeKind]::Utc); Valid = $true }
        @{ Case = 'text with fractional seconds and Z'; Value = '2026-10-28T00:00:00.5Z'; Valid = $true }
    ) {
        $option = @{ sourceResourceId = $script:SourceId; adminObjectId = [guid]::NewGuid().ToString() }
        $context = New-Ctx -Option $option
        $context.Restore.RecoveryPoint = [pscustomobject]@{ at = $Value }
        $world = New-SqlWorld -Context $context
        $run = Invoke-Restore -Option $option -Preflight -Context $context -World $world
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        if ($Valid) { $check.state | Should -BeExactly 'pass' }
        else {
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -Match 'Context\.Restore\.RecoveryPoint\.at'
        }
    }

    It 'takes a recovery point whose member at is empty, or no recovery point, as a latest request' {
        $option = @{ sourceResourceId = $script:SourceId; adminObjectId = [guid]::NewGuid().ToString() }
        foreach ($value in $null, '') {
            $context = New-Ctx -Option $option
            $context.Restore.RecoveryPoint = [pscustomobject]@{ at = $value }
            $world = New-SqlWorld -Context $context
            $run = Invoke-Restore -Option $option -Context $context -World $world
            (Get-DatabasePut -World $run.World).Body['properties']['createMode'] | Should -BeExactly 'Recovery'
        }
    }
}

Describe 'the target: a new server, a database, and what they are asked to be (synthetic capabilities: documented shapes, no live proof)' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
    }

    It 'creates a NEW server of the name that the run derives, in the twin group and the twin region, hardened in the request: public network access Disabled, TLS 1.2, a Microsoft Entra-only administrator, no password, no login, no firewall rule' {
        $admin = [guid]::NewGuid().ToString()
        $run = Invoke-Restore -Option @{ adminObjectId = $admin }
        $put = Get-ServerPut -World $run.World
        $put.Path | Should -BeExactly (Get-TwinId -Context $run.Context -Tail "Microsoft.Sql/servers/$script:ServerName")
        $put.ApiVersion | Should -BeExactly $script:ApiVersion
        $put.Body['location'] | Should -BeExactly 'westus'
        $properties = $put.Body['properties']
        $properties['publicNetworkAccess'] | Should -BeExactly 'Disabled'
        $properties['minimalTlsVersion'] | Should -BeExactly '1.2'
        $properties['administrators']['administratorType'] | Should -BeExactly 'ActiveDirectory'
        $properties['administrators']['sid'] | Should -BeExactly $admin
        $properties['administrators']['azureADOnlyAuthentication'] | Should -BeTrue
        $properties.ContainsKey('administratorLogin') | Should -BeFalse
        $properties.ContainsKey('administratorLoginPassword') | Should -BeFalse
        ConvertTo-Json -InputObject $put.Body -Depth 10 -Compress | Should -Not -Match '(?i)password|secret|firewall|ipRule'
        @($run.World.Puts | Where-Object { $_.Path -match '(?i)firewallRules|virtualNetworkRules' }).Count | Should -Be 0
        Assert-NoSecretInResult -Result $run.Result
    }

    It 'creates the database below that server with the name of the run and the same tags as the server, and sends no member about the network in the restore request (networkOverrideInRestoreRequest is unknown, so it verifies what was restored)' {
        $run = Invoke-Restore
        $server = Get-ServerPut -World $run.World
        $database = Get-DatabasePut -World $run.World
        $database.Path | Should -BeExactly (Get-TwinId -Context $run.Context -Tail "Microsoft.Sql/servers/$script:ServerName/databases/$script:DatabaseName")
        $database.ApiVersion | Should -BeExactly $script:ApiVersion
        $database.Body['location'] | Should -BeExactly 'westus'
        $tags = $database.Body['tags']
        $tags['drillId'] | Should -BeExactly $script:Run
        $tags['forge-ttl-minutes'] | Should -Be 480
        [string]$tags['forge-expires-utc'] | Should -Match '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z'
        foreach ($name in @($tags.Keys)) { [string]$server.Body['tags'][$name] | Should -BeExactly ([string]$tags[$name]) }
        $properties = $database.Body['properties']
        $properties['requestedBackupStorageRedundancy'] | Should -BeExactly 'Local'
        foreach ($name in 'publicNetworkAccess', 'privateEndpointConnections', 'virtualNetworkRules', 'firewallRules', 'ipRules', 'restrictOutboundNetworkAccess') { $properties.ContainsKey($name) | Should -BeFalse }
        ConvertTo-Json -InputObject $database.Body -Depth 10 -Compress | Should -Not -Match '(?i)network|firewall|endpoint|password'
    }

    It 'writes the run tags with the TTL of the context, not another' -ForEach @(
        @{ Ttl = 60 }
        @{ Ttl = 1440 }
    ) {
        $option = @{ sourceResourceId = $script:SourceId; adminObjectId = [guid]::NewGuid().ToString() }
        $context = New-Ctx -Option $option -TtlMinutes $Ttl
        $run = Invoke-Restore -Option $option -Context $context
        (Get-ServerPut -World $run.World).Body['tags']['forge-ttl-minutes'] | Should -Be $Ttl
        (Get-DatabasePut -World $run.World).Body['tags']['forge-ttl-minutes'] | Should -Be $Ttl
    }

    It 'chooses the smallest of Basic (up to 2 GB) or S0 that holds the source maximum size: the limit and one byte past it, on both bounds' -ForEach @(
        @{ Bytes = 2147483648; Objective = 'Basic'; Tier = 'Basic'; Capacity = 5 }
        @{ Bytes = 2147483649; Objective = 'Standard'; Tier = 'Standard'; Capacity = 10 }
        @{ Bytes = 268435456000; Objective = 'Standard'; Tier = 'Standard'; Capacity = 10 }
        @{ Bytes = 1; Objective = 'Basic'; Tier = 'Basic'; Capacity = 5 }
    ) {
        $run = Invoke-Restore -Prepare { param($world) Set-SourceProperty -World $world -Name 'maxSizeBytes' -Value $Bytes }
        $sent = (Get-DatabasePut -World $run.World).Body['sku']
        $sent['name'] | Should -BeExactly $Objective
        $sent['tier'] | Should -BeExactly $Tier
        $sent['capacity'] | Should -Be $Capacity
    }

    It 'is unavailable(customer-config) and names options.sku for a source that no default holds: 250 GB and one byte, a source with no maximum size, a size that is not a number' -ForEach @(
        @{ Case = 'one byte past S0'; Bytes = 268435456001 }
        @{ Case = 'no maximum size'; Bytes = $null }
        @{ Case = 'a negative size'; Bytes = -5 }
        @{ Case = 'a text size'; Bytes = 'big' }
    ) {
        $run = Invoke-Restore -Preflight -Prepare { param($world) Set-SourceProperty -World $world -Name 'maxSizeBytes' -Value $Bytes }
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        if ($Case -ceq 'one byte past S0') { $check.reason | Should -Match 'options\.sku' }
        @(Get-DataRestoreCallLog -Mock $run.World.Mock | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'takes the service objective that options.sku names when the capabilities list it, holds the size and the edition rule, and refuses it otherwise: <Case>' -ForEach @(
        @{ Case = 'S3 for a source of 300 GB'; Sku = 'S3'; Bytes = 322122547200; Tier = 'Standard'; Ok = $true; Name = 'Standard'; Capacity = 100 }
        @{ Case = 'S3 for a source of 2 TB'; Sku = 'S3'; Bytes = 2199023255552; Tier = 'Standard'; Ok = $false; Name = ''; Capacity = 0 }
        @{ Case = 'a disabled objective'; Sku = 'S4'; Bytes = 1073741824; Tier = 'Standard'; Ok = $false; Name = ''; Capacity = 0 }
        @{ Case = 'an objective that the location does not offer'; Sku = 'ZZ9'; Bytes = 1073741824; Tier = 'Standard'; Ok = $false; Name = ''; Capacity = 0 }
        @{ Case = 'the name of an objective in another letter case (a name is taken as the service lists it)'; Sku = 's3'; Bytes = 322122547200; Tier = 'Standard'; Ok = $false; Name = ''; Capacity = 0 }
        @{ Case = 'a general purpose objective of 1 TB for a source of 300 GB'; Sku = 'GP_Gen5_2'; Bytes = 322122547200; Tier = 'Standard'; Ok = $true; Name = 'GP_Gen5'; Capacity = 2 }
        @{ Case = 'a Hyperscale source restored to Hyperscale'; Sku = 'HS_Gen5_2'; Bytes = 1099511627776; Tier = 'Hyperscale'; Ok = $true; Name = 'HS_Gen5'; Capacity = 2 }
        @{ Case = 'a Hyperscale source restored to S0 (a Hyperscale database restores only to Hyperscale)'; Sku = 'S0'; Bytes = 1099511627776; Tier = 'Hyperscale'; Ok = $false; Name = ''; Capacity = 0 }
    ) {
        $run = Invoke-Restore -Option @{ sku = $Sku } -Preflight -Prepare {
            param($world)
            Set-SourceProperty -World $world -Name 'maxSizeBytes' -Value $Bytes
            $doc = Get-WorldDoc -World $world -Path $script:SourceId
            $doc['sku']['tier'] = $Tier
            $doc['properties']['currentSku']['tier'] = $Tier
        }
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        if ($Ok) {
            $check.state | Should -BeExactly 'pass'
            $full = Invoke-Restore -Option @{ sku = $Sku } -Prepare {
                param($world)
                Set-SourceProperty -World $world -Name 'maxSizeBytes' -Value $Bytes
                $doc = Get-WorldDoc -World $world -Path $script:SourceId
                $doc['sku']['tier'] = $Tier
                $doc['properties']['currentSku']['tier'] = $Tier
            }
            $sku = (Get-DatabasePut -World $full.World).Body['sku']
            $sku['name'] | Should -BeExactly $Name
            $sku['capacity'] | Should -Be $Capacity
        }
        else {
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -Match 'options\.sku'
        }
    }

    It 'needs options.sku for a Hyperscale source, and names Hyperscale' {
        $run = Invoke-Restore -Preflight -Prepare {
            param($world)
            $doc = Get-WorldDoc -World $world -Path $script:SourceId
            $doc['sku']['tier'] = 'Hyperscale'
            $doc['properties']['currentSku']['tier'] = 'Hyperscale'
        }
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.sku'
        $check.reason | Should -Match 'Hyperscale'
    }

    It 'refuses an options.sku that holds the size but is not Hyperscale for a Hyperscale source, and says why' {
        $run = Invoke-Restore -Option @{ sku = 'S0' } -Preflight -Prepare {
            param($world)
            Set-SourceProperty -World $world -Name 'maxSizeBytes' -Value 1073741824
            $doc = Get-WorldDoc -World $world -Path $script:SourceId
            $doc['sku']['tier'] = 'Hyperscale'
            $doc['properties']['currentSku']['tier'] = 'Hyperscale'
        }
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.sku names a service objective that is not Hyperscale, and a Hyperscale database restores only to Hyperscale\.'
    }

    It 'reads the tier of the source from properties.currentSku when the database has no sku of its own: a Hyperscale source needs options.sku' {
        $run = Invoke-Restore -Preflight -Prepare {
            param($world)
            $doc = Get-WorldDoc -World $world -Path $script:SourceId
            [void]$doc.Remove('sku')
            $doc['properties']['currentSku']['tier'] = 'Hyperscale'
        }
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'Hyperscale'
    }

    It 'reads the sizes of the capabilities in their own units and skips an edition, an objective, or a size, that the service marks Disabled in any letter case: <Case>' -ForEach @(
        @{ Case = 'an unknown unit makes the size unreadable'; Edit = 'unit'; Status = ''; Expected = 'unavailable' }
        @{ Case = 'the only size is disabled'; Edit = 'size'; Status = 'Disabled'; Expected = 'unavailable' }
        @{ Case = 'the only size is disabled, in lower case'; Edit = 'size'; Status = 'disabled'; Expected = 'unavailable' }
        @{ Case = 'the objective is disabled'; Edit = 'objective'; Status = 'Disabled'; Expected = 'unavailable' }
        @{ Case = 'the objective is disabled, in lower case'; Edit = 'objective'; Status = 'disabled'; Expected = 'unavailable' }
        @{ Case = 'the edition is disabled'; Edit = 'edition'; Status = 'Disabled'; Expected = 'unavailable' }
        @{ Case = 'the edition is disabled, in capitals'; Edit = 'edition'; Status = 'DISABLED'; Expected = 'unavailable' }
        @{ Case = 'the edition, the objective and the size are available'; Edit = 'objective'; Status = 'Available'; Expected = 'pass' }
    ) {
        $run = Invoke-Restore -Preflight -Prepare {
            param($world)
            Set-SourceProperty -World $world -Name 'maxSizeBytes' -Value 3221225472
            $capabilities = Get-WorldDoc -World $world -Path ("/subscriptions/$script:Sub/providers/Microsoft.Sql/locations/$script:Region/capabilities")
            $standard = @($capabilities['supportedServerVersions'][0]['supportedEditions'] | Where-Object { $_['name'] -ceq 'Standard' })[0]
            $s0 = @($standard['supportedServiceLevelObjectives'] | Where-Object { $_['name'] -ceq 'S0' })[0]
            switch ($Edit) {
                'unit' { $s0['supportedMaxSizes'][0]['maxValue']['unit'] = 'Furlongs' }
                'size' { $s0['supportedMaxSizes'][0]['status'] = $Status }
                'objective' { $s0['status'] = $Status }
                'edition' { $standard['status'] = $Status }
            }
        }
        (Get-Check -Checks $run.Result.checks -Id 'customer-config').state | Should -BeExactly $Expected
    }
}

Describe 'the refs, the private access and what a completed restore leaves behind' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
    }

    It 'records every ref before the call that creates its resource, and no ref for the link or the zone group (they go with their zone and their endpoint)' {
        $run = Invoke-Restore
        $serverId = Get-TwinId -Context $run.Context -Tail "Microsoft.Sql/servers/$script:ServerName"
        $databaseId = "$serverId/databases/$script:DatabaseName"
        $zoneId = Get-TwinId -Context $run.Context -Tail "Microsoft.Network/privateDnsZones/$script:ZoneName"
        $endpointId = Get-TwinId -Context $run.Context -Tail "Microsoft.Network/privateEndpoints/$script:EndpointName"
        $puts = @($run.World.Puts)
        $puts.Count | Should -Be 6
        $paths = @($puts | ForEach-Object { $_.Path })
        $paths[0] | Should -BeExactly $serverId
        $paths[1] | Should -BeExactly $databaseId
        $paths[2] | Should -BeExactly $zoneId
        $paths[3] | Should -Match '/virtualNetworkLinks/link-'
        $paths[4] | Should -BeExactly $endpointId
        $paths[5] | Should -BeExactly "$endpointId/privateDnsZoneGroups/default"
        $puts[0].Refs | Should -Be @("sql-server $serverId")
        $puts[1].Refs | Should -Be @("sql-server $serverId", "sql-database $databaseId")
        $puts[2].Refs | Should -Be @("sql-server $serverId", "sql-database $databaseId", "private-dns-zone $zoneId")
        $puts[3].Refs | Should -Be $puts[2].Refs
        $puts[4].Refs | Should -Be @("sql-server $serverId", "sql-database $databaseId", "private-dns-zone $zoneId", "private-endpoint $endpointId")
        $puts[5].Refs | Should -Be $puts[4].Refs
    }

    It 'returns the database and the server as restored refs (shape database; restorePointId only on the database and only because the service names a point; no sourceVaultId) and every created resource as a cleanup ref in reverse creation order' {
        $run = Invoke-Restore
        $result = $run.Result
        $serverId = Get-TwinId -Context $run.Context -Tail "Microsoft.Sql/servers/$script:ServerName"
        $restored = @($result.restoredRefs)
        $restored.Count | Should -Be 2
        @($restored[0].PSObject.Properties.Name) | Should -Be @('kind', 'shape', 'resourceId', 'restorePointId')
        $restored[0].kind | Should -BeExactly 'sql-database'
        $restored[0].shape | Should -BeExactly 'database'
        $restored[0].resourceId | Should -BeExactly "$serverId/databases/$script:DatabaseName"
        $restored[0].restorePointId | Should -BeExactly $script:RecoverableId
        @($restored[1].PSObject.Properties.Name) | Should -Be @('kind', 'shape', 'resourceId')
        $restored[1].kind | Should -BeExactly 'sql-server'
        $restored[1].shape | Should -BeExactly 'database'
        $restored[1].resourceId | Should -BeExactly $serverId
        $refs = @($result.cleanupRefs)
        @($refs | ForEach-Object { $_.kind }) | Should -Be @('private-endpoint', 'private-dns-zone', 'sql-database', 'sql-server')
        foreach ($ref in $refs) {
            @($ref.PSObject.Properties.Name) | Should -Be @('kind', 'resourceId', 'createdByRunId')
            $ref.createdByRunId | Should -BeExactly $script:Run
        }
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $result.provider.id | Should -BeExactly 'azure-sql-restore'
        $result.provider.kind | Should -BeExactly 'native'
        Assert-NoSecretInResult -Result $result
    }

    It 'sets restorePointId to the long-term retention backup when the restore comes from one' {
        $run = Invoke-Restore -Prepare { param($world) Set-NoGeo -World $world }
        @($run.Result.restoredRefs)[0].restorePointId | Should -BeExactly $script:LtrNewest
        @($run.Result.restoredRefs)[1].PSObject.Properties['restorePointId'] | Should -BeNullOrEmpty
    }

    It 'removes nothing after a completed, verified private restore: no DELETE, and the refs stay for the stages that read the data' {
        $run = Invoke-Restore
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE').Count | Should -Be 0
        @($run.World.Store.Keys).Count | Should -Be 6
        @($run.Context.Restore.CleanupRefs).Count | Should -Be 4
        $run.Result.preflight.checks.Count | Should -Be 7
        foreach ($check in $run.Result.preflight.checks) { $check.state | Should -BeExactly 'pass' }
    }

    It 'does not list a private DNS zone that another owner created and linked to the twin network: it is reused and left alone' {
        $run = Invoke-Restore -Prepare {
            param($world, $context)
            $zoneId = Get-TwinId -Context $context -Tail "Microsoft.Network/privateDnsZones/$script:ZoneName"
            $world.Store[$zoneId.ToLowerInvariant()] = @{ id = $zoneId; name = $script:ZoneName; location = 'global'; properties = @{ provisioningState = 'Succeeded' } }
            $linkId = "$zoneId/virtualNetworkLinks/link-existing"
            $world.Store[$linkId.ToLowerInvariant()] = @{ id = $linkId; name = 'link-existing'; location = 'global'; properties = @{ virtualNetwork = @{ id = $context.Twin.VnetId }; provisioningState = 'Succeeded' } }
        }
        @($run.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('private-endpoint', 'sql-database', 'sql-server')
        @($run.World.Puts | Where-Object { $_.Path -match '/privateDnsZones/[^/]+$' }).Count | Should -Be 0
    }

    It 'fails closed when the connection ends Rejected: the call did not complete, so everything created is removed through the executor, in reverse order, and the result is unavailable(private-endpoint) with a failure and no restored ref' {
        $run = Invoke-Restore -Prepare { param($world) $world.Settings.ConnectionStatus = 'Rejected' }
        $result = $run.Result
        $result.failure.reason | Should -BeExactly 'private-endpoint'
        $result.failure.detail | Should -Match '(?i)reject'
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('private-endpoint', 'private-dns-zone', 'sql-database', 'sql-server')
        $deleted = @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE' | ForEach-Object { $_.Path })
        $serverId = Get-TwinId -Context $run.Context -Tail "Microsoft.Sql/servers/$script:ServerName"
        $zoneId = Get-TwinId -Context $run.Context -Tail "Microsoft.Network/privateDnsZones/$script:ZoneName"
        $endpointId = Get-TwinId -Context $run.Context -Tail "Microsoft.Network/privateEndpoints/$script:EndpointName"
        $deleted | Should -Be @($endpointId, "$zoneId/virtualNetworkLinks/link-$($script:ServerName.Substring(4))", $zoneId, "$serverId/databases/$script:DatabaseName", $serverId)
        @($run.World.Store.Keys).Count | Should -Be 0
        Assert-OnlyTwinWrites -Mock $run.World.Mock -Context $run.Context
        Assert-NoSecretInResult -Result $result
    }

    It 'is unavailable(private-endpoint) when the connection is still not Approved at the deadline, and everything that the run created is removed' {
        $run = Invoke-Restore -Prepare {
            param($world)
            $world.Settings.ConnectionStatus = 'Pending'
            Add-WorldHook -World $world -Method 'PUT' -Pattern 'privatednszonegroups/default$' -Action { param($Context) $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(1.5) }
        }
        $run.Result.failure.reason | Should -BeExactly 'private-endpoint'
        $run.Result.failure.detail | Should -Match '(?i)approved'
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE').Count | Should -BeGreaterThan 3
        @($run.World.Store.Keys).Count | Should -Be 0
    }

    It 'waits for a connection that is Pending at first and Approved a little later: the restore completes after the extra reads (the wait holds it back, not only the verdict of the final read)' {
        $run = Invoke-Restore -Option @{ pollSeconds = 7 } -Prepare { param($world) $world.Settings.PendingReads = 2 }
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($run.Result.restoredRefs).Count | Should -Be 2
        @($run.World.Store.Keys).Count | Should -Be 6
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE').Count | Should -Be 0
        Should -Invoke Start-Sleep -ModuleName DataServiceRestore.Common -ParameterFilter { $Milliseconds -eq 7000 } -Times 2
    }

    It 'fails closed when the connection ends Disconnected, without waiting for the deadline: the detail says disconnected and everything that the run created is removed' {
        $run = Invoke-Restore -Prepare {
            param($world)
            $world.Settings.ConnectionStatus = 'Disconnected'
            Add-WorldHook -World $world -Method 'PUT' -Pattern 'privatednszonegroups/default$' -Action { param($Context) $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(1.5) }
        }
        $run.Result.failure.reason | Should -BeExactly 'private-endpoint'
        $run.Result.failure.detail | Should -Match '(?i)disconnected'
        @($run.Result.restoredRefs).Count | Should -Be 0
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE').Count | Should -Be 5
        @($run.World.Store.Keys).Count | Should -Be 0
    }

    It 'fails closed with the reason that the private access gives when a private DNS zone that this run did not create is not linked to the twin network, and removes what it created' {
        $run = Invoke-Restore -Prepare {
            param($world, $context)
            $zoneId = Get-TwinId -Context $context -Tail "Microsoft.Network/privateDnsZones/$script:ZoneName"
            $world.Store[$zoneId.ToLowerInvariant()] = @{ id = $zoneId; name = $script:ZoneName; location = 'global'; properties = @{ provisioningState = 'Succeeded' } }
        }
        $run.Result.failure.reason | Should -BeExactly 'private-dns'
        @($run.Result.restoredRefs).Count | Should -Be 0
        @($run.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('sql-database', 'sql-server')
        @($run.World.Store.Keys).Count | Should -Be 1 -Because 'only the zone of the other owner is left'
    }

    It 'says that the connection did not become Approved, with the way that the wait ended, when the wait fails and the server cannot be read again: no state of the connection is guessed' {
        $run = Invoke-Restore -Prepare {
            param($world)
            Add-WorldHook -World $world -Method 'PUT' -Pattern 'privatednszonegroups/default$' -Action {
                $world.Faults.Add(@{ Method = 'GET'; Pattern = '/providers/microsoft\.sql/servers/[^/]+$'; Status = 500; Times = 2 })
            }.GetNewClosure()
        }
        $run.Result.failure.reason | Should -BeExactly 'private-endpoint'
        $run.Result.failure.detail | Should -Match '^The private endpoint connection did not become Approved: '
        $run.Result.failure.detail | Should -Match 'status 500'
        @($run.Result.restoredRefs).Count | Should -Be 0
        @($run.World.Store.Keys).Count | Should -Be 0
    }

    It 'fails closed when the restored server is not private on the final read: <Case>' -ForEach @(
        @{ Case = 'public network access is enabled'; Public = 'Enabled'; Firewall = @(); Network = @(); Reason = 'public-access-not-disabled' }
        @{ Case = 'a firewall rule exists'; Public = ''; Firewall = @(@{ name = 'rule' }); Network = @(); Reason = 'ip-rule-present' }
        @{ Case = 'a virtual network rule exists'; Public = ''; Firewall = @(); Network = @(@{ name = 'rule' }); Reason = 'network-rule-present' }
    ) {
        $run = Invoke-Restore -Prepare {
            param($world)
            $world.Settings.ServerPublic = $Public
            $world.Settings.FirewallRules = $Firewall
            $world.Settings.NetworkRules = $Network
        }
        $run.Result.failure.reason | Should -BeExactly 'private-endpoint'
        $run.Result.failure.detail | Should -Match ([regex]::Escape($Reason))
        @($run.Result.restoredRefs).Count | Should -Be 0
        @($run.World.Store.Keys).Count | Should -Be 0
        $run.World.Puts.Count | Should -Be 6
    }

    It 'never changes a firewall rule or a setting of the restored server to make it private: a server that is not private is removed, not repaired' {
        $run = Invoke-Restore -Prepare { param($world) $world.Settings.ServerPublic = 'Enabled' }
        @($run.World.Puts | Where-Object { $_.Path -match '(?i)firewallRules|virtualNetworkRules' }).Count | Should -Be 0
        @(Get-DataRestoreCallLog -Mock $run.World.Mock | Where-Object { $_.Method -ceq 'PATCH' -or $_.Method -ceq 'POST' -and $_.Path -notmatch 'ResourceGraph' }).Count | Should -Be 0
        @($run.World.Puts | Where-Object { $_.Path -match '/providers/Microsoft\.Sql/servers/[^/]+$' }).Count | Should -Be 1
    }
}

Describe 'a call that does not complete: the finally block, the executor and the result' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
    }

    It 'calls the executor with exactly the refs created so far when a create call fails: <Where>' -ForEach @(
        @{ Where = 'the server'; Pattern = '/providers/microsoft\.sql/servers/[^/]+$'; Kinds = @('sql-server'); Removed = @() }
        @{ Where = 'the database'; Pattern = '/databases/[^/]+$'; Kinds = @('sql-database', 'sql-server'); Removed = @('server') }
        @{ Where = 'the zone'; Pattern = '/privatednszones/[^/]+$'; Kinds = @('private-dns-zone', 'sql-database', 'sql-server'); Removed = @('database', 'server') }
        @{ Where = 'the endpoint'; Pattern = '/privateendpoints/[^/]+$'; Kinds = @('private-endpoint', 'private-dns-zone', 'sql-database', 'sql-server'); Removed = @('link', 'zone', 'database', 'server') }
    ) {
        $run = Invoke-Restore -Prepare { param($world) Add-WorldFault -World $world -Method 'PUT' -Pattern $Pattern -Status 500 -Times 1 }
        $result = $run.Result
        $result.failure.reason | Should -BeExactly 'engine-error'
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be $Kinds
        $serverId = Get-TwinId -Context $run.Context -Tail "Microsoft.Sql/servers/$script:ServerName"
        $zoneId = Get-TwinId -Context $run.Context -Tail "Microsoft.Network/privateDnsZones/$script:ZoneName"
        $table = @{ server = $serverId; database = "$serverId/databases/$script:DatabaseName"; zone = $zoneId; link = "$zoneId/virtualNetworkLinks/link-$($script:ServerName.Substring(4))" }
        $deleted = @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE' | ForEach-Object { $_.Path })
        $deleted.Count | Should -Be $Removed.Count
        if ($Removed.Count -gt 0) { $deleted | Should -Be @($Removed | ForEach-Object { $table[$_] }) }
        @($run.World.Store.Keys).Count | Should -Be 0
        Assert-OnlyTwinWrites -Mock $run.World.Mock -Context $run.Context
        Assert-NoSecretInResult -Result $result
    }

    It 'returns a leftover as a recovery finding of the severity high and removes the rest: a database that cannot be removed does not stop the removal of the server' {
        $run = Invoke-Restore -Prepare {
            param($world)
            $world.Settings.ConnectionStatus = 'Rejected'
            Add-WorldFault -World $world -Method 'DELETE' -Pattern '/databases/[^/]+$' -Status 409 -Times 20
        }
        $result = $run.Result
        $result.failure.reason | Should -BeExactly 'private-endpoint'
        $findings = @($result.findings)
        $findings.Count | Should -Be 1
        $findings[0].severity | Should -BeExactly 'high'
        $findings[0].category | Should -BeExactly 'recovery'
        $findings[0].title | Should -Match 'sql-database'
        $findings[0].resourceRef | Should -BeExactly (Get-TwinId -Context $run.Context -Tail "Microsoft.Sql/servers/$script:ServerName/databases/$script:DatabaseName")
        @($result.cleanupRefs).Count | Should -Be 4
        $serverId = Get-TwinId -Context $run.Context -Tail "Microsoft.Sql/servers/$script:ServerName"
        $deleted = @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE' | ForEach-Object { $_.Path })
        $databaseAt = [array]::IndexOf($deleted, "$serverId/databases/$script:DatabaseName")
        $serverAt = [array]::IndexOf($deleted, $serverId)
        $databaseAt | Should -BeGreaterOrEqual 0 -Because 'the removal of the database was tried'
        $serverAt | Should -BeGreaterThan $databaseAt -Because 'a database that cannot be removed does not stop the removal of the server (the fake removes the databases of a server with it, as the service does)'
        @($run.World.Store.Keys | Where-Object { $_ -match '/providers/microsoft\.sql/servers/[^/]+$' }).Count | Should -Be 0
    }

    It 'returns a recovery finding of the severity high for every ref when the executor itself cannot run, keeps the failure of the restore, and removes nothing' {
        $run = Invoke-Restore -Prepare {
            param($world)
            $world.Settings.ConnectionStatus = 'Rejected'
            Add-WorldHook -World $world -Method 'PUT' -Pattern 'privatednszonegroups/default$' -Action { param($Context) $Context.SourceCellRg = '' }
        }
        $result = $run.Result
        $result.failure.reason | Should -BeExactly 'private-endpoint'
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE').Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 4
        $findings = @($result.findings)
        $findings.Count | Should -Be 4
        foreach ($finding in $findings) {
            $finding.id | Should -BeExactly 'cleanup-not-run'
            $finding.severity | Should -BeExactly 'high'
            $finding.category | Should -BeExactly 'recovery'
            $finding.title | Should -Match '^The cleanup could not run \('
            $finding.title | Should -Not -Match 'SourceCellRg'
        }
        @($findings | ForEach-Object { $_.resourceRef } | Sort-Object) | Should -Be @($result.cleanupRefs | ForEach-Object { $_.resourceId } | Sort-Object)
        (Test-ResultSchema -Result $result) | Should -BeTrue
    }

    It 'returns unavailable(timeout) with the refs created so far when the deadline passes during the restore, and still cleans them up: the executor works on a deadline of its own' {
        $run = Invoke-Restore -Prepare {
            param($world)
            Add-WorldHook -World $world -Method 'PUT' -Pattern '/databases/[^/]+$' -Action { param($Context) $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }
        }
        $result = $run.Result
        $result.failure.reason | Should -BeExactly 'timeout'
        @($result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('sql-database', 'sql-server')
        @($result.restoredRefs).Count | Should -Be 0
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE').Count | Should -Be 2
        @($run.World.Store.Keys).Count | Should -Be 0
    }

    It 'returns the pre-flight with a check that says timeout, and no write, when the deadline has passed before the first call' {
        $option = @{ sourceResourceId = $script:SourceId; adminObjectId = [guid]::NewGuid().ToString() }
        $context = New-Ctx -Option $option -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-5))
        $world = New-SqlWorld -Context $context
        $real = Invoke-Restore -Option $option -Context $context -World $world
        $world.Puts.Count | Should -Be 0
        @($real.Result.cleanupRefs).Count | Should -Be 0
        @($real.Result.preflight.checks | Where-Object { $_.state -ceq 'unavailable' -and $_.reason -ceq 'timeout' }).Count | Should -BeGreaterThan 0
        @(Get-DataRestoreCallLog -Mock $world.Mock).Count | Should -Be 0
        $pre = Invoke-Restore -Option $option -Context $context -World $world -Preflight
        @($pre.Result.checks | Where-Object { $_.state -ceq 'unavailable' -and $_.reason -ceq 'timeout' }).Count | Should -BeGreaterThan 0
    }

    It 'returns unavailable(timeout) as a failure, with no write, when the deadline passes between two reads of the source, and the pre-flight ends with a check that says timeout' {
        $prepare = {
            param($world)
            Add-WorldHook -World $world -Method 'GET' -Pattern '/databases/db-orders$' -Action { param($Context) $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }
        }
        $real = Invoke-Restore -Prepare $prepare
        $real.Result.failure.reason | Should -BeExactly 'timeout'
        $real.World.Puts.Count | Should -Be 0
        @($real.Result.cleanupRefs).Count | Should -Be 0
        $pre = Invoke-Restore -Prepare $prepare -Preflight
        $last = @($pre.Result.checks)[-1]
        $last.state | Should -BeExactly 'unavailable'
        $last.id | Should -BeExactly 'timeout'
    }

    It 'returns unavailable(engine-error) as a failure, with no write, when a read of the pre-flight fails with a 500, and the pre-flight ends with a check that says check-error (the token that the stage-module framework uses for an error inside a check)' {
        $prepare = {
            param($world)
            Add-WorldFault -World $world -Method 'GET' -Pattern '/databases/db-orders$' -Status 500 -Times 1
        }
        $real = Invoke-Restore -Prepare $prepare
        $real.Result.failure.reason | Should -BeExactly 'engine-error'
        $real.Result.failure.detail | Should -Match 'status 500, service code SyntheticFailure\z'
        $real.World.Puts.Count | Should -Be 0
        @($real.Result.restoredRefs).Count | Should -Be 0
        @($real.Result.cleanupRefs).Count | Should -Be 0
        (ConvertTo-RestoreModuleResult -Result $real.Result).coverage.reason | Should -BeExactly 'engine-error'
        (Test-ResultSchema -Result $real.Result) | Should -BeTrue
        $pre = Invoke-Restore -Prepare $prepare -Preflight
        $last = @($pre.Result.checks)[-1]
        $last.state | Should -BeExactly 'unavailable'
        $last.id | Should -BeExactly 'check-error'
        $last.reason | Should -Match 'status 500, service code SyntheticFailure'
    }

    It 'maps a status 400 on the write of the administrator to unavailable(customer-config) that names options.adminObjectId, and any other failure of that write to unavailable(engine-error): status <Status>' -ForEach @(
        @{ Status = 400; Reason = 'customer-config' }
        @{ Status = 403; Reason = 'engine-error' }
        @{ Status = 409; Reason = 'engine-error' }
        @{ Status = 500; Reason = 'engine-error' }
    ) {
        $run = Invoke-Restore -Prepare { param($world) Add-WorldFault -World $world -Method 'PUT' -Pattern '/providers/microsoft\.sql/servers/[^/]+$' -Status $Status -Times 1 }
        $result = $run.Result
        $result.failure.reason | Should -BeExactly $Reason
        if ($Reason -ceq 'customer-config') { $result.failure.detail | Should -Match 'options\.adminObjectId' }
        else { $result.failure.detail | Should -Not -Match 'adminObjectId' }
        $result.failure.detail | Should -Not -Match '(?i)password|secret|token'
        $run.World.Puts.Count | Should -Be 0
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('sql-server')
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE').Count | Should -Be 0 -Because 'the server was never created'
        (Test-ResultSchema -Result $result) | Should -BeTrue
        Assert-NoSecretInResult -Result $result
    }

    It 'maps a status 400 on any other write to unavailable(engine-error): only the write of the administrator is the customer''s to correct: <Where>' -ForEach @(
        @{ Where = 'the database'; Pattern = '/databases/[^/]+$' }
        @{ Where = 'the zone'; Pattern = '/privatednszones/[^/]+$' }
    ) {
        $run = Invoke-Restore -Prepare { param($world) Add-WorldFault -World $world -Method 'PUT' -Pattern $Pattern -Status 400 -Times 1 }
        $run.Result.failure.reason | Should -BeExactly 'engine-error'
        $run.Result.failure.detail | Should -Match 'status 400'
        $run.Result.failure.detail | Should -Not -Match 'adminObjectId'
    }

    It 'ends the wait at once when the restored database reports a state that cannot become Online, and removes what the run created: <StatusWord>' -ForEach @(
        @{ StatusWord = 'Suspect' }
        @{ StatusWord = 'Inaccessible' }
        @{ StatusWord = 'EmergencyMode' }
    ) {
        $run = Invoke-Restore -Prepare {
            param($world)
            $world.Settings.DbStatus = $StatusWord
            Add-WorldHook -World $world -Method 'PUT' -Pattern '/databases/[^/]+$' -Action { param($Context) $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(1.5) }
        }
        $run.Result.failure.reason | Should -BeExactly 'engine-error'
        @($run.Result.restoredRefs).Count | Should -Be 0
        @($run.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('sql-database', 'sql-server')
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE').Count | Should -Be 2
        @($run.World.Store.Keys).Count | Should -Be 0
    }

    It 'goes on waiting when a read of the database names no status, and ends at the deadline with the failure timeout and everything that the run created removed' {
        $run = Invoke-Restore -Prepare {
            param($world)
            $world.Settings.OmitStatus = $true
            Add-WorldHook -World $world -Method 'PUT' -Pattern '/databases/[^/]+$' -Action { param($Context) $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(1.5) }
        }
        $run.Result.failure.reason | Should -BeExactly 'timeout'
        @($run.Result.restoredRefs).Count | Should -Be 0
        @($run.World.Store.Keys).Count | Should -Be 0
    }

    It 'does not take an undocumented spelling of a state for a healthy one: the wait ends at the deadline and everything that the run created is removed: <Case>' -ForEach @(
        @{ Case = 'the server state ready'; Setting = 'ServerState'; Word = 'ready'; HookPattern = '/providers/microsoft\.sql/servers/[^/]+$'; Expected = 'timeout'; Removed = 1 }
        @{ Case = 'the database status ONLINE'; Setting = 'DbStatus'; Word = 'ONLINE'; HookPattern = '/databases/[^/]+$'; Expected = 'timeout'; Removed = 2 }
        @{ Case = 'the connection state approved'; Setting = 'ConnectionStatus'; Word = 'approved'; HookPattern = 'privatednszonegroups/default$'; Expected = 'private-endpoint'; Removed = 5 }
    ) {
        $run = Invoke-Restore -Prepare {
            param($world)
            $world.Settings[$Setting] = $Word
            Add-WorldHook -World $world -Method 'PUT' -Pattern $HookPattern -Action { param($Context) $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(1.5) }
        }
        $run.Result.failure.reason | Should -BeExactly $Expected
        @($run.Result.restoredRefs).Count | Should -Be 0
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE').Count | Should -Be $Removed
        @($run.World.Store.Keys).Count | Should -Be 0
    }

    It 'passes pollSeconds to the wait: a restore that stays Restoring for three reads sleeps three times for that long' {
        $run = Invoke-Restore -Option @{ pollSeconds = 7 } -Prepare { param($world) $world.Settings.RestoringReads = 4 }
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        Should -Invoke Start-Sleep -ModuleName DataServiceRestore.Common -ParameterFilter { $Milliseconds -eq 7000 } -Times 3
        Should -Invoke Start-Sleep -ModuleName DataServiceRestore.Common -ParameterFilter { $Milliseconds -gt 7000 } -Times 0 -Exactly
        $default = Invoke-Restore -Prepare { param($world) $world.Settings.RestoringReads = 2 }
        $default.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        Should -Invoke Start-Sleep -ModuleName DataServiceRestore.Common -ParameterFilter { $Milliseconds -eq 30000 } -Times 1
    }

    It 'makes no write and lists no ref under -WhatIf, answers a valid result that says what would be done, and reads only' {
        $run = Invoke-Restore -Simulate
        $run.Call.Count | Should -Be 1
        $run.World.Puts.Count | Should -Be 0
        @(Get-DataRestoreCallLog -Mock $run.World.Mock | Where-Object { $_.Method -cne 'GET' }).Count | Should -Be 0
        @($run.Context.Restore.CleanupRefs).Count | Should -Be 0
        @($run.Result.restoredRefs).Count | Should -Be 0
        @($run.Result.cleanupRefs).Count | Should -Be 0
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $plan = @($run.Result.findings | Where-Object { $_.title -match '^What if' })
        $plan.Count | Should -BeGreaterThan 0
        foreach ($finding in $plan) { $finding.severity | Should -BeExactly 'info' }
        ($plan | ForEach-Object { $_.title }) -join ' ' | Should -Match 'Recovery'
        @($run.Result.findings | ForEach-Object { $_.id }) | Should -Be @('azure-sql-restore-plan-1', 'azure-sql-restore-plan-2', 'azure-sql-restore-plan-3')
        foreach ($finding in @($run.Result.findings)) { $finding.category | Should -BeExactly 'advisory' }
    }

    It 'returns no plan finding for a restore that is made, completed or not: the findings that name the planned steps exist only under -WhatIf' {
        $done = Invoke-Restore
        @($done.Result.findings).Count | Should -Be 0
        $failed = Invoke-Restore -Prepare { param($world) $world.Settings.ConnectionStatus = 'Rejected' }
        @($failed.Result.findings | Where-Object { $_.id -like '*-plan-*' }).Count | Should -Be 0
        $unavailable = Invoke-Restore -Prepare { param($world) [void]$world.Docs.Remove($script:SourceId.ToLowerInvariant()) }
        @($unavailable.Result.findings).Count | Should -Be 0
    }

    It 'adopts the server and the database that the proof says this run created, and returns the same refs, when the same run id runs again' {
        $first = Invoke-Restore
        $second = New-Ctx -Option $first.Option
        $first.World.Context = $second
        $again = Invoke-Restore -Option $first.Option -Context $second -World $first.World
        $first.World.Puts.Count | Should -Be 6 -Because 'nothing is written a second time'
        @($again.Result.cleanupRefs | Where-Object { [bool]$_.adopted }).Count | Should -Be 4
        @($again.Result.cleanupRefs | ForEach-Object { '{0} {1}' -f $_.kind, $_.resourceId }) | Should -Be @($first.Result.cleanupRefs | ForEach-Object { '{0} {1}' -f $_.kind, $_.resourceId })
        @($again.Result.restoredRefs | ForEach-Object { $_.resourceId }) | Should -Be @($first.Result.restoredRefs | ForEach-Object { $_.resourceId })
        $again.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @(Get-DataRestoreCallLog -Mock $first.World.Mock -Method 'DELETE').Count | Should -Be 0
        @($second.Restore.CleanupRefs).Count | Should -Be 4
    }

    It 'treats a resource of the name of this run that is gone when the proof reads it as absent, and creates it' {
        $run = Invoke-Restore -Prepare {
            param($world, $context)
            $serverId = Get-TwinId -Context $context -Tail "Microsoft.Sql/servers/$script:ServerName"
            Set-WorldDoc -World $world -Path $serverId -Document @{ id = $serverId; name = $script:ServerName; properties = @{ state = 'Ready' } }
        }
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($run.World.Puts | Where-Object { $_.Path -match '/providers/Microsoft\.Sql/servers/[^/]+$' }).Count | Should -Be 1
    }

    It 'refuses a database of its name that this run did not create, after it adopted the server that it did create: no write, the server is the only ref, and the failure says target-group' {
        $first = Invoke-Restore
        $databaseKey = (Get-TwinId -Context $first.Context -Tail "Microsoft.Sql/servers/$script:ServerName/databases/$script:DatabaseName").ToLowerInvariant()
        $first.World.Store[$databaseKey]['tags'] = @{}
        $second = New-Ctx -Option $first.Option
        $first.World.Context = $second
        $again = Invoke-Restore -Option $first.Option -Context $second -World $first.World
        $again.Result.failure.reason | Should -BeExactly 'target-group'
        $again.Result.failure.detail | Should -Match 'A database of the name that this run derives exists and this run did not create it'
        $first.World.Puts.Count | Should -Be 6 -Because 'nothing is written a second time'
        @($again.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('sql-server')
        @($again.Result.restoredRefs).Count | Should -Be 0
    }

    It 'takes requestedAt of a resumed run from the creation date of the database that it adopts, and from the clock when that date lies in the future: <Case>' -ForEach @(
        @{ Case = 'a creation date in the past'; Created = '2026-11-10T11:30:00Z'; Past = $true }
        @{ Case = 'a creation date in the future'; Created = '2099-01-01T00:00:00Z'; Past = $false }
    ) {
        $first = Invoke-Restore
        $databaseKey = (Get-TwinId -Context $first.Context -Tail "Microsoft.Sql/servers/$script:ServerName/databases/$script:DatabaseName").ToLowerInvariant()
        $first.World.Store[$databaseKey]['properties']['creationDate'] = $Created
        $first.World.Settings.NoOperations = $true
        $second = New-Ctx -Option $first.Option
        $first.World.Context = $second
        $before = [datetime]::UtcNow
        $again = Invoke-Restore -Option $first.Option -Context $second -World $first.World
        if ($Past) { $again.Result.requestedAt | Should -BeExactly $Created }
        else {
            $again.Result.requestedAt | Should -Not -BeExactly $Created
            (ConvertTo-Utc -Text $again.Result.requestedAt) | Should -BeGreaterOrEqual $before.AddSeconds(-1)
        }
        $started = @($again.Result.measurements | Where-Object { $_.name -ceq 'restore.job.started' })
        $started.Count | Should -Be 1
        $started[0].value | Should -BeExactly $again.Result.requestedAt
    }

    It 'refuses a server of its name that this run did not create: nothing is written, no ref is recorded, nothing is removed, and the result is unavailable(target-group)' {
        $run = Invoke-Restore -Prepare {
            param($world, $context)
            $serverId = Get-TwinId -Context $context -Tail "Microsoft.Sql/servers/$script:ServerName"
            $world.Store[$serverId.ToLowerInvariant()] = @{ id = $serverId; name = $script:ServerName; tags = @{}; properties = @{ state = 'Ready' } }
        }
        $run.Result.failure.reason | Should -BeExactly 'target-group'
        $run.World.Puts.Count | Should -Be 0
        @($run.Context.Restore.CleanupRefs).Count | Should -Be 0
        @($run.Result.cleanupRefs).Count | Should -Be 0
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE').Count | Should -Be 0
    }

    It 'asks Assert-DataRestoreWriteTarget before it records a ref or sends a write: a twin group that is also the production group is refused with nothing recorded' {
        $option = @{ sourceResourceId = $script:SourceId; adminObjectId = [guid]::NewGuid().ToString() }
        $context = New-Ctx -Option $option -ProductionGroup ('rg-forge-vtwin-' + $script:Run)
        $world = New-SqlWorld -Context $context
        $run = Invoke-Restore -Option $option -Context $context -World $world
        $run.Result.failure.reason | Should -BeExactly 'engine-error'
        $run.Result.failure.detail | Should -Match 'source-protected'
        $world.Puts.Count | Should -Be 0
        @($context.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'never writes toward the source: every write lies in the twin group, and none names the source server, its group or a point-in-time restore' {
        $run = Invoke-Restore
        Assert-OnlyTwinWrites -Mock $run.World.Mock -Context $run.Context
        foreach ($call in @(Get-DataRestoreCallLog -Mock $run.World.Mock | Where-Object { $_.Method -cne 'GET' })) {
            $call.Path | Should -Not -Match 'sql-prod-001|rg-prod-app'
            if ($null -ne $call.Body) { ConvertTo-Json -InputObject $call.Body -Depth 10 -Compress | Should -Not -Match 'PointInTimeRestore' }
        }
        foreach ($put in $run.World.Puts) { $put.Path | Should -Match "/resourceGroups/$([regex]::Escape($run.Context.Twin.ResourceGroup))/" }
    }
}

Describe 'the result: the restore-provider-result schema, the measurements and the times' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
    }

    It 'reads the schema (a text that Test-Json cannot read accepts everything): an empty object is refused' {
        [bool](Test-Json -Json '{}' -Schema $script:SchemaText -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'answers one result that the restore-provider-result schema accepts and that ConvertTo-RestoreModuleResult turns into a stage result with complete coverage' {
        $run = Invoke-Restore
        $run.Call.Count | Should -Be 1
        (Test-ResultSchema -Result $run.Result) | Should -BeTrue
        $stage = ConvertTo-RestoreModuleResult -Result $run.Result
        $stage.coverage.state | Should -BeExactly 'complete'
        $stage.module.id | Should -BeExactly 'azure-sql-restore'
    }

    It 'answers results that the schema accepts for a call that did not complete, for a pre-flight that is unavailable and for -WhatIf' {
        $failed = Invoke-Restore -Prepare { param($world) $world.Settings.ConnectionStatus = 'Rejected' }
        (Test-ResultSchema -Result $failed.Result) | Should -BeTrue
        (ConvertTo-RestoreModuleResult -Result $failed.Result).coverage.reason | Should -BeExactly 'private-endpoint'
        $unavailable = Invoke-Restore -At '2026-09-01T00:00:00Z' -Prepare { param($world) Set-LtrBackup -World $world -Time @('2026-10-13T00:00:00Z') }
        (Test-ResultSchema -Result $unavailable.Result) | Should -BeTrue
        $unavailable.Result.recoveryPoint | Should -BeNullOrEmpty
        $unavailable.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because 'an unavailable pre-flight is told by its check and not by a failure'
        $unavailable.World.Puts.Count | Should -Be 0
        foreach ($name in 'requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt') { $unavailable.Result.$name | Should -BeNullOrEmpty }
        @($unavailable.Result.restoredRefs).Count | Should -Be 0
        @($unavailable.Result.cleanupRefs).Count | Should -Be 0
        (ConvertTo-RestoreModuleResult -Result $unavailable.Result).coverage.state | Should -BeExactly 'unavailable'
        (ConvertTo-RestoreModuleResult -Result $unavailable.Result).coverage.reason | Should -BeExactly 'retention'
        $planned = Invoke-Restore -Simulate
        (Test-ResultSchema -Result $planned.Result) | Should -BeTrue
    }

    It 'takes requestedAt from the clock once, just before the restore request: after the server was created and before the database was' {
        $before = [datetime]::UtcNow
        $run = Invoke-Restore
        $requested = ConvertTo-Utc -Text $run.Result.requestedAt
        $server = Get-ServerPut -World $run.World
        $database = Get-DatabasePut -World $run.World
        $requested | Should -BeGreaterOrEqual $server.At.AddSeconds(-1) -Because 'a second of rounding to whole seconds is allowed'
        $requested | Should -BeLessOrEqual $database.At.AddSeconds(1)
        $requested | Should -BeGreaterOrEqual $before.AddSeconds(-1)
        $run.Result.requestedAt | Should -Match '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z'
    }

    It 'reads requestedAt before the creating call and not after it: a database request that takes 1.5 seconds to be answered does not move it' {
        $run = Invoke-Restore -Prepare {
            param($world)
            Add-WorldHook -World $world -Method 'PUT' -Pattern '/databases/[^/]+$' -Action { Start-Sleep -Milliseconds 1500 }
        }
        $requested = ConvertTo-Utc -Text $run.Result.requestedAt
        $database = Get-DatabasePut -World $run.World
        $requested | Should -BeLessOrEqual $database.At.AddSeconds(-1) -Because 'the clock is read before the request is sent, and the request was answered 1.5 seconds later'
    }

    It 'gives the platform start of the database operation as jobStartedAt, leaves jobCompletedAt to the timer, and keeps the times in order' {
        $run = Invoke-Restore
        $result = $run.Result
        $database = Get-DatabasePut -World $run.World
        $result.jobStartedAt | Should -BeExactly (Format-Utc -Value $database.At.AddSeconds(1)) -Because 'the operations record of the fake starts one second after the request, in whole seconds: the platform time, not the clock of the script'
        $result.jobCompletedAt | Should -BeNullOrEmpty
        (ConvertTo-Utc -Text $result.dataReadyAt) | Should -BeGreaterOrEqual (ConvertTo-Utc -Text $result.requestedAt)
        $stage = ConvertTo-RestoreModuleResult -Result $result
        $measures = @($stage.measurements)
        @($measures | ForEach-Object { $_.name } | Group-Object | Where-Object { $_.Count -gt 1 }).Count | Should -Be 0
        $byName = @{}
        foreach ($measure in $measures) { $byName[$measure.name] = $measure }
        $byName['restore.requested'].source | Should -BeExactly 'forge-timer'
        $byName['restore.job.started'].source | Should -BeExactly 'platform'
        $byName['restore.job.completed'].source | Should -BeExactly 'forge-timer'
        $byName['restore.data.ready'].source | Should -BeExactly 'forge-timer'
        $byName['restore.job.duration'].source | Should -BeExactly 'forge-timer'
        $byName['restore.job.duration'].unit | Should -BeExactly 's'
        $byName['restore.recoverypoint.created'].source | Should -BeExactly 'platform'
        $byName['restore.recoverypoint.created'].value | Should -BeExactly '2026-11-10T11:00:00Z'
        $byName['restore.recoverypoint.age'].source | Should -BeExactly 'platform'
        $byName['restore.recoverypoint.age'].value | Should -BeGreaterThan 0
    }

    It 'takes the earliest start of the operation records that lie near the request, and none for a record that is far from it: <Case>' -ForEach @(
        @{ Case = 'a stale record, a later one and one from the far future'; Offsets = @(-900, 40, 7200); Seconds = 40 }
        @{ Case = 'three records near the request'; Offsets = @(30, 5, 12); Seconds = 5 }
        @{ Case = 'only a stale record'; Offsets = @(-900); Seconds = $null }
        @{ Case = 'only a record from the far future'; Offsets = @(7200); Seconds = $null }
    ) {
        $run = Invoke-Restore -Prepare { param($world) $world.Settings.OperationOffsets = $Offsets }
        $database = Get-DatabasePut -World $run.World
        if ($null -eq $Seconds) { $run.Result.jobStartedAt | Should -BeNullOrEmpty }
        else { $run.Result.jobStartedAt | Should -BeExactly (Format-Utc -Value $database.At.AddSeconds($Seconds)) }
    }

    It 'times the job with the timer, and still completes, when the operations of the database cannot be read' {
        $run = Invoke-Restore -Prepare { param($world) Add-WorldFault -World $world -Method 'GET' -Pattern '/operations$' -Status 500 -Times 5 }
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($run.Result.restoredRefs).Count | Should -Be 2
        $run.Result.jobStartedAt | Should -BeNullOrEmpty
        $started = @($run.Result.measurements | Where-Object { $_.name -ceq 'restore.job.started' })
        $started.Count | Should -Be 1
        $started[0].source | Should -BeExactly 'forge-timer'
    }

    It 'times the job with the timer for both ends, source forge-timer, when the service gives no operation record' {
        $run = Invoke-Restore -Prepare { param($world) $world.Settings.NoOperations = $true }
        $run.Result.jobStartedAt | Should -BeNullOrEmpty
        $run.Result.jobCompletedAt | Should -BeNullOrEmpty
        $stage = ConvertTo-RestoreModuleResult -Result $run.Result
        $byName = @{}
        foreach ($measure in @($stage.measurements)) { $byName[$measure.name] = $measure }
        $byName['restore.job.started'].source | Should -BeExactly 'forge-timer'
        $byName['restore.job.completed'].source | Should -BeExactly 'forge-timer'
        $byName['restore.job.duration'].source | Should -BeExactly 'forge-timer'
    }
}

Describe 'a managed instance as the target (unverified: the REST shapes of a managed instance rest on the reference only)' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
        $script:MiOption = { param([hashtable]$Extra = @{}) $option = @{ sourceResourceId = $script:MiSourceId; targetKind = 'managed-instance'; targetManagedInstanceId = $script:MiId }; foreach ($key in $Extra.Keys) { $option[$key] = $Extra[$key] }; $option }
        $script:MiDatabaseId = "$script:MiId/databases/$script:DatabaseName"
    }

    It 'lists the pre-flight without the twin network (no endpoint is made), and needs no administrator' {
        $run = Invoke-Restore -Option (& $script:MiOption @{ adminObjectId = $null }) -Preflight
        $ids = Get-CheckId -Checks $run.Result.checks
        $ids | Should -Be @('target-group', 'customer-config', 'role', 'region', 'csr-constraint', 'retention')
        foreach ($check in $run.Result.checks) { $check.state | Should -BeExactly 'pass' }
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -PathLike 'graph.microsoft.com').Count | Should -Be 0
    }

    It 'restores a latest request by PointInTimeRestore onto the instance: no server, no zone, no endpoint, the database is the only ref, no restorePointId, a point id that is made from the source and the instant' {
        $option = & $script:MiOption @{ adminObjectId = $null }
        $before = [datetime]::UtcNow
        $run = Invoke-Restore -Option $option
        $run.World.Puts.Count | Should -Be 1
        $put = $run.World.Puts[0]
        $put.Path | Should -BeExactly $script:MiDatabaseId
        $put.ApiVersion | Should -BeExactly $script:ApiVersion
        $properties = $put.Body['properties']
        $properties['createMode'] | Should -BeExactly 'PointInTimeRestore'
        $properties['sourceDatabaseId'] | Should -BeExactly $script:MiSourceId
        (ConvertTo-Utc -Text $properties['restorePointInTime']) | Should -BeGreaterOrEqual $before.AddSeconds(-1)
        $put.Body['tags']['drillId'] | Should -BeExactly $script:Run
        $put.Body['location'] | Should -BeExactly 'westus'
        @($run.Result.restoredRefs).Count | Should -Be 1
        $run.Result.restoredRefs[0].kind | Should -BeExactly 'sql-database'
        $run.Result.restoredRefs[0].resourceId | Should -BeExactly $script:MiDatabaseId
        $run.Result.restoredRefs[0].PSObject.Properties['restorePointId'] | Should -BeNullOrEmpty
        @($run.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('sql-database')
        $run.Result.recoveryPoint.id | Should -Match ([regex]::Escape($script:MiSourceId) + '/restorePoints/[0-9]{8}T[0-9]{6}Z\z')
        $run.Result.recoveryPoint.tier | Should -BeExactly 'pitr'
        $run.Result.recoveryPoint.source | Should -BeExactly 'pitr'
        $run.Result.recoveryPoint.consistency | Should -BeExactly 'unknown'
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -PathLike 'graph.microsoft.com').Count | Should -Be 0
        @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'DELETE').Count | Should -Be 0
        Assert-OnlyTwinWrites -Mock $run.World.Mock -Context $run.Context -AllowedCall @(@{ Name = 'managed-instance-database'; Method = 'PUT'; PathPattern = '/managedInstances/[^/]+/databases/[^/]+\z' })
        (Test-ResultSchema -Result $run.Result) | Should -BeTrue
    }

    It 'restores a point in time inside the short-term window by PointInTimeRestore at that time, and a time older than the window from the long-term retention backup at or before it, and is unavailable(retention) for one that no backup covers' {
        $inside = Invoke-Restore -Option (& $script:MiOption @{ adminObjectId = $null }) -At '2026-11-05T10:00:00Z'
        $inside.World.Puts[0].Body['properties']['createMode'] | Should -BeExactly 'PointInTimeRestore'
        $inside.World.Puts[0].Body['properties']['restorePointInTime'] | Should -BeExactly '2026-11-05T10:00:00Z'
        $older = Invoke-Restore -Option (& $script:MiOption @{ adminObjectId = $null }) -At '2026-10-25T00:00:00Z'
        $body = $older.World.Puts[0].Body['properties']
        $body['createMode'] | Should -BeExactly 'RestoreLongTermRetentionBackup'
        $body['longTermRetentionBackupResourceId'] | Should -Match 'longTermRetentionManagedInstanceBackups/'
        $none = Invoke-Restore -Option (& $script:MiOption @{ adminObjectId = $null }) -At '2026-09-01T00:00:00Z' -Preflight
        (Get-Check -Checks $none.Result.checks -Id 'retention').state | Should -BeExactly 'unavailable'
    }

    It 'is unavailable(target-group) for an instance that does not exist, is not ready, is in another subscription, or is in a protected group, and unavailable(region) for one in another region' -ForEach @(
        @{ Case = 'missing'; Id = 'target-group' }
        @{ Case = 'not ready'; Id = 'target-group' }
        @{ Case = 'an undocumented spelling of Ready'; Id = 'target-group' }
        @{ Case = 'another subscription'; Id = 'target-group' }
        @{ Case = 'the production group'; Id = 'target-group' }
        @{ Case = 'another region'; Id = 'region' }
    ) {
        $option = & $script:MiOption @{ adminObjectId = $null }
        if ($Case -ceq 'another subscription') { $option['targetManagedInstanceId'] = $script:MiId.Replace($script:Sub, $script:OtherSub) }
        if ($Case -ceq 'the production group') { $option['targetManagedInstanceId'] = $script:MiId.Replace($script:MiGroup, $script:ProdGroup) }
        $run = Invoke-Restore -Option $option -Preflight -Prepare {
            param($world)
            $instance = Get-WorldDoc -World $world -Path $script:MiId
            switch ($Case) {
                'missing' { $world.Docs.Remove($script:MiId.ToLowerInvariant()) }
                'not ready' { $instance['properties']['state'] = 'Creating' }
                'an undocumented spelling of Ready' { $instance['properties']['state'] = 'ready' }
                'another region' { $instance['location'] = 'eastus' }
                'another subscription' { $world.Docs[$script:MiId.Replace($script:Sub, $script:OtherSub).ToLowerInvariant()] = $instance }
                'the production group' { $world.Docs[$script:MiId.Replace($script:MiGroup, $script:ProdGroup).ToLowerInvariant()] = $instance }
            }
        }
        $check = Get-Check -Checks $run.Result.checks -Id $Id
        $check.state | Should -BeExactly 'unavailable'
        if ($Id -ceq 'target-group') { $check.reason | Should -Match '(?i)managed instance' }
        $run.World.Puts.Count | Should -Be 0
    }

    It 'is unavailable(customer-config) and names the option when the kind of the source and the kind of the target do not fit: a SQL Database cannot be restored onto an instance, and a managed-instance database needs one' {
        $database = Invoke-Restore -Option @{ sourceResourceId = $script:SourceId; targetKind = 'managed-instance'; targetManagedInstanceId = $script:MiId } -Preflight
        $first = Get-Check -Checks $database.Result.checks -Id 'customer-config'
        $first.state | Should -BeExactly 'unavailable'
        $first.reason | Should -Match 'options\.(sourceResourceId|targetKind)'
        $managed = Invoke-Restore -Option @{ sourceResourceId = $script:MiSourceId } -Preflight
        $second = Get-Check -Checks $managed.Result.checks -Id 'customer-config'
        $second.state | Should -BeExactly 'unavailable'
        $second.reason | Should -Match 'options\.(sourceResourceId|targetKind)'
        $noInstance = Invoke-Restore -Option @{ sourceResourceId = $script:MiSourceId; targetKind = 'managed-instance' } -Preflight
        (Get-Check -Checks $noInstance.Result.checks -Id 'customer-config').reason | Should -Match 'options\.targetManagedInstanceId'
    }

    It 'is unavailable(customer-config) and names options.targetManagedInstanceId for an id that is no managed instance of a subscription and a group: <Case>' -ForEach @(
        @{ Case = 'a new line at the end'; Tail = "`n" }
        @{ Case = 'a space at the end'; Tail = ' ' }
        @{ Case = 'a slash at the end'; Tail = '/' }
        @{ Case = 'a database below the instance'; Tail = '/databases/db-orders' }
    ) {
        $option = & $script:MiOption @{ adminObjectId = $null; targetManagedInstanceId = ($script:MiId + $Tail) }
        $run = Invoke-Restore -Option $option -Preflight
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.targetManagedInstanceId is not the id of a SQL managed instance\.'
    }

    It 'reads the region of the instance the way the service spells it, and is unavailable(region) when it is another region or no region name: <Case>' -ForEach @(
        @{ Case = 'spelled with a space and capitals'; Location = 'West US'; Expected = 'pass' }
        @{ Case = 'in capitals'; Location = 'WESTUS'; Expected = 'pass' }
        @{ Case = 'another region in similar words'; Location = 'West US 3'; Expected = 'unavailable' }
        @{ Case = 'a text that is no region'; Location = 'west/us'; Expected = 'unavailable' }
        @{ Case = 'a number'; Location = 7; Expected = 'unavailable' }
    ) {
        $run = Invoke-Restore -Option (& $script:MiOption @{ adminObjectId = $null }) -Preflight -Prepare {
            param($world)
            (Get-WorldDoc -World $world -Path $script:MiId)['location'] = $Location
        }
        (Get-Check -Checks $run.Result.checks -Id 'region').state | Should -BeExactly $Expected
    }

    It 'restores a latest request from the newest long-term retention backup when the service names no earliest restore point for the managed database' {
        $run = Invoke-Restore -Option (& $script:MiOption @{ adminObjectId = $null }) -Prepare {
            param($world)
            $doc = Get-WorldDoc -World $world -Path $script:MiSourceId
            [void]$doc['properties'].Remove('earliestRestorePoint')
        }
        $run.World.Puts.Count | Should -Be 1
        $properties = $run.World.Puts[0].Body['properties']
        $properties['createMode'] | Should -BeExactly 'RestoreLongTermRetentionBackup'
        $properties['longTermRetentionBackupResourceId'] | Should -Match 'longTermRetentionManagedInstanceBackups/'
    }

    It 'is unavailable(retention) and says that the managed-instance database has no restore point and no backup for a latest request when it has neither' {
        $run = Invoke-Restore -Option (& $script:MiOption @{ adminObjectId = $null }) -Preflight -Prepare {
            param($world)
            $doc = Get-WorldDoc -World $world -Path $script:MiSourceId
            [void]$doc['properties'].Remove('earliestRestorePoint')
            Set-WorldDoc -World $world -Path ('/subscriptions/{0}/providers/Microsoft.Sql/locations/{1}/longTermRetentionManagedInstances/mi-prod-001/longTermRetentionDatabases/db-orders/longTermRetentionManagedInstanceBackups' -f $script:Sub, $script:Region) -Document @{ value = @() }
        }
        $check = Get-Check -Checks $run.Result.checks -Id 'retention'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'The managed-instance database has no restore point in its short-term window and no long-term retention backup is listed\.'
    }

    It 'is unavailable(customer-config) and says that options.sku does not apply to a managed instance' {
        $run = Invoke-Restore -Option (& $script:MiOption @{ adminObjectId = $null; sku = 'S0' }) -Preflight
        $check = Get-Check -Checks $run.Result.checks -Id 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.sku applies to a database on a new server and not to a managed instance\.'
    }

    It 'reads the start of the short-term window from earliestRestoreDate when the database has no earliestRestorePoint' {
        $run = Invoke-Restore -Option (& $script:MiOption @{ adminObjectId = $null }) -At '2026-11-05T10:00:00Z' -Prepare {
            param($world)
            $doc = Get-WorldDoc -World $world -Path $script:MiSourceId
            [void]$doc['properties'].Remove('earliestRestorePoint')
            $doc['properties']['earliestRestoreDate'] = '2026-11-03T12:00:00Z'
        }
        $run.World.Puts.Count | Should -Be 1
        $run.World.Puts[0].Body['properties']['createMode'] | Should -BeExactly 'PointInTimeRestore'
        $run.World.Puts[0].Body['properties']['restorePointInTime'] | Should -BeExactly '2026-11-05T10:00:00Z'
    }

    It 'says under -WhatIf what it would restore onto the instance, in one finding of the severity info, and makes no write' {
        $run = Invoke-Restore -Option (& $script:MiOption @{ adminObjectId = $null }) -Simulate
        $run.World.Puts.Count | Should -Be 0
        $findings = @($run.Result.findings)
        $findings.Count | Should -Be 1
        $findings[0].id | Should -BeExactly 'azure-sql-restore-plan-1'
        $findings[0].severity | Should -BeExactly 'info'
        $findings[0].category | Should -BeExactly 'advisory'
        $findings[0].title | Should -Match ('^What if: restore the database ' + [regex]::Escape($script:DatabaseName) + ' onto the managed instance by createMode PointInTimeRestore from the point 20')
    }

    It 'is unavailable(role) when the operator lacks the write right on the instance, which the customer grants and Forge only verifies' {
        $run = Invoke-Restore -Option (& $script:MiOption @{ adminObjectId = $null }) -Preflight -Prepare { param($world) $world.Perms[$script:MiId.ToLowerInvariant()] = @(@{ actions = @('Microsoft.Sql/managedInstances/read'); notActions = @() }) }
        $check = Get-Check -Checks $run.Result.checks -Id 'role'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly 'action-not-granted'
    }

    It 'removes nothing and returns the one ref when the creation of the database fails, and removes the database through the executor, and only the database, when a later call does not complete; it never writes to the instance itself' {
        $option = & $script:MiOption @{ adminObjectId = $null }
        $failed = Invoke-Restore -Option $option -Prepare { param($world) Add-WorldFault -World $world -Method 'PUT' -Pattern '/databases/[^/]+$' -Status 500 -Times 1 }
        $failed.Result.failure.reason | Should -BeExactly 'engine-error'
        @($failed.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('sql-database')
        @(Get-DataRestoreCallLog -Mock $failed.World.Mock -Method 'DELETE').Count | Should -Be 0 -Because 'the database was never created'
        $late = Invoke-Restore -Option $option -Prepare {
            param($world)
            Add-WorldHook -World $world -Method 'PUT' -Pattern '/databases/[^/]+$' -Action { param($Context) $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }
        }
        $late.Result.failure.reason | Should -BeExactly 'timeout'
        $deleted = @(Get-DataRestoreCallLog -Mock $late.World.Mock -Method 'DELETE' | ForEach-Object { $_.Path })
        $deleted | Should -Be @($script:MiDatabaseId)
        @($late.World.Store.Keys).Count | Should -Be 0
        foreach ($call in @(Get-DataRestoreCallLog -Mock $late.World.Mock | Where-Object { $_.Method -cne 'GET' })) { $call.Path | Should -Not -BeExactly $script:MiId }
    }
}

Describe 'the small functions of the provider, on made-up input' {

    BeforeAll {
        foreach ($name in 'Get-SqlMember', 'ConvertTo-SqlInstant', 'ConvertTo-SqlRegion', 'ConvertTo-SqlByteCount', 'Get-SqlDeadline', 'ConvertTo-SqlNextRequest', 'Get-SqlReason', 'Get-SqlFailureDetail') {
            . ([scriptblock]::Create((Get-ProviderFunctionText -Name $name)))
        }
        $tokenAssignment = (Get-ProviderTree).Tree.Find({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$script:TokenPattern' }, $true)
        if ($null -eq $tokenAssignment) { throw 'The provider has no assignment of $script:TokenPattern.' }
        . ([scriptblock]::Create($tokenAssignment.Extent.Text))
    }

    It 'reads ISO 8601 text with Z or an offset as a UTC time, strictly: <Text>' -ForEach @(
        @{ Text = '2026-10-28T00:00:00Z'; Expected = '2026-10-28T00:00:00Z' }
        @{ Text = '2026-10-28T02:00:00+02:00'; Expected = '2026-10-28T00:00:00Z' }
        @{ Text = '2026-10-27T22:00:00-02:00'; Expected = '2026-10-28T00:00:00Z' }
        @{ Text = '2026-10-28T00:00:00.1234567Z'; Expected = '2026-10-28T00:00:00Z' }
        @{ Text = '2026-10-28T00:00:00'; Expected = '' }
        @{ Text = '2026-10-28'; Expected = '' }
        @{ Text = '2026-10-28 00:00:00Z'; Expected = '' }
        @{ Text = ' 2026-10-28T00:00:00Z'; Expected = '' }
        @{ Text = '2026-10-28T00:00:00Z '; Expected = '' }
        @{ Text = "2026-10-28T00:00:00Z`n"; Expected = '' }
        @{ Text = '2026-13-28T00:00:00Z'; Expected = '' }
        @{ Text = '2026-10-28T25:00:00Z'; Expected = '' }
        @{ Text = '2026-10-28t00:00:00z'; Expected = '' }
        @{ Text = ''; Expected = '' }
        @{ Text = 'yesterday'; Expected = '' }
    ) {
        $instant = ConvertTo-SqlInstant -Value $Text
        if ($Expected -ceq '') { $null -eq $instant | Should -BeTrue }
        else {
            $instant | Should -BeOfType ([datetime])
            $instant.Kind | Should -Be ([System.DateTimeKind]::Utc)
            $instant.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) | Should -BeExactly $Expected
        }
    }

    It 'reads a date time of kind Utc or Local, and a date time offset, and refuses one of unspecified kind and a value that is no time' {
        $utc = [datetime]::SpecifyKind([datetime]'2026-10-28T00:00:00', [System.DateTimeKind]::Utc)
        (ConvertTo-SqlInstant -Value $utc) | Should -Be $utc
        $local = [datetime]::SpecifyKind([datetime]'2026-10-28T00:00:00', [System.DateTimeKind]::Local)
        (ConvertTo-SqlInstant -Value $local) | Should -Be $local.ToUniversalTime()
        (ConvertTo-SqlInstant -Value ([datetimeoffset]::new(2026, 10, 28, 2, 0, 0, [timespan]::FromHours(2)))) | Should -Be $utc
        $null -eq (ConvertTo-SqlInstant -Value ([datetime]::SpecifyKind([datetime]'2026-10-28T00:00:00', [System.DateTimeKind]::Unspecified))) | Should -BeTrue
        foreach ($value in $null, 20261028, $true, @('2026-10-28T00:00:00Z'), [pscustomobject]@{}) { $null -eq (ConvertTo-SqlInstant -Value $value) | Should -BeTrue }
    }

    It 'normalises a region the way the service spells it and the way the context does, and refuses what is no region: <Text>' -ForEach @(
        @{ Text = 'West US'; Expected = 'westus' }
        @{ Text = 'westus'; Expected = 'westus' }
        @{ Text = 'WESTUS'; Expected = 'westus' }
        @{ Text = 'west us 3'; Expected = 'westus3' }
        @{ Text = 'West  US'; Expected = 'westus' }
        @{ Text = "west`tus"; Expected = '' }
        @{ Text = "west`nus"; Expected = '' }
        @{ Text = "west$([char]0xA0)us"; Expected = '' }
        @{ Text = "westus`n"; Expected = '' }
        @{ Text = 'west/us'; Expected = '' }
        @{ Text = ''; Expected = '' }
        @{ Text = ' '; Expected = '' }
    ) {
        $region = ConvertTo-SqlRegion -Text $Text
        if ($Expected -ceq '') { $null -eq $region | Should -BeTrue }
        else { $region | Should -BeExactly $Expected }
        $null -eq (ConvertTo-SqlRegion -Text $null) | Should -BeTrue
    }

    It 'turns a size of the capabilities into bytes by its own unit, and refuses a unit, a limit or a shape that it does not know: <Case>' -ForEach @(
        @{ Case = 'two gigabytes'; Size = @{ limit = 2; unit = 'Gigabytes' }; Expected = 2147483648 }
        @{ Case = 'a hundred megabytes'; Size = @{ limit = 100; unit = 'Megabytes' }; Expected = 104857600 }
        @{ Case = 'one terabyte'; Size = @{ limit = 1; unit = 'Terabytes' }; Expected = 1099511627776 }
        @{ Case = 'a unit in another letter case'; Size = @{ limit = 2; unit = 'gigabytes' }; Expected = 2147483648 }
        @{ Case = 'half a gigabyte'; Size = @{ limit = 0.5; unit = 'Gigabytes' }; Expected = 536870912 }
        @{ Case = 'a unit that is not known'; Size = @{ limit = 2; unit = 'Furlongs' }; Expected = $null }
        @{ Case = 'a negative limit'; Size = @{ limit = -1; unit = 'Gigabytes' }; Expected = $null }
        @{ Case = 'a limit that is text'; Size = @{ limit = 'two'; unit = 'Gigabytes' }; Expected = $null }
        @{ Case = 'a limit that is not a number'; Size = @{ limit = [double]::NaN; unit = 'Gigabytes' }; Expected = $null }
        @{ Case = 'a limit that is infinite'; Size = @{ limit = [double]::PositiveInfinity; unit = 'Gigabytes' }; Expected = $null }
        @{ Case = 'no limit'; Size = @{ unit = 'Gigabytes' }; Expected = $null }
        @{ Case = 'no unit'; Size = @{ limit = 2 }; Expected = $null }
        @{ Case = 'no size'; Size = $null; Expected = $null }
    ) {
        $bytes = ConvertTo-SqlByteCount -Size $Size
        if ($null -eq $Expected) { $null -eq $bytes | Should -BeTrue }
        else { $bytes | Should -Be $Expected }
    }

    It 'ends a wait at the earlier of the deadline of the context and the start plus timeoutMinutes, in UTC' {
        $started = [datetime]::SpecifyKind([datetime]'2026-11-10T12:00:00', [System.DateTimeKind]::Utc)
        $later = [pscustomobject]@{ DeadlineUtc = $started.AddHours(10) }
        $earlier = [pscustomobject]@{ DeadlineUtc = $started.AddMinutes(30) }
        $none = [pscustomobject]@{ DeadlineUtc = $null }
        (Get-SqlDeadline -Context $later -Started $started -TimeoutMinutes 360) | Should -Be $started.AddMinutes(360)
        (Get-SqlDeadline -Context $earlier -Started $started -TimeoutMinutes 360) | Should -Be $started.AddMinutes(30)
        (Get-SqlDeadline -Context $none -Started $started -TimeoutMinutes 5) | Should -Be $started.AddMinutes(5)
        (Get-SqlDeadline -Context $none -Started $started -TimeoutMinutes 5).Kind | Should -Be ([System.DateTimeKind]::Utc)
        (Get-SqlDeadline -Context ([pscustomobject]@{ DeadlineUtc = $started.AddMinutes(360) }) -Started $started -TimeoutMinutes 360) | Should -Be $started.AddMinutes(360)
    }

    It 'follows a next link only on the Resource Manager host, over https, on the path of the list, with the same api-version, and hands the other query parameters over separately: <Case>' -ForEach @(
        @{ Case = 'the list itself with a skip token'; Link = 'https://management.azure.com/subscriptions/s/providers/Microsoft.Sql/list?api-version=2023-08-01&$skiptoken=abc'; Ok = $true }
        @{ Case = 'the host in capitals'; Link = 'https://MANAGEMENT.AZURE.COM/subscriptions/s/providers/Microsoft.Sql/list?api-version=2023-08-01&$skiptoken=abc'; Ok = $true }
        @{ Case = 'another host'; Link = 'https://other.example/subscriptions/s/providers/Microsoft.Sql/list?api-version=2023-08-01&$skiptoken=abc'; Ok = $false }
        @{ Case = 'a host that only starts like the Resource Manager host'; Link = 'https://management.azure.com.other.example/subscriptions/s/providers/Microsoft.Sql/list?api-version=2023-08-01&$skiptoken=abc'; Ok = $false }
        @{ Case = 'user information in front of the host'; Link = 'https://user@management.azure.com/subscriptions/s/providers/Microsoft.Sql/list?api-version=2023-08-01&$skiptoken=abc'; Ok = $false }
        @{ Case = 'http'; Link = 'http://management.azure.com/subscriptions/s/providers/Microsoft.Sql/list?api-version=2023-08-01&$skiptoken=abc'; Ok = $false }
        @{ Case = 'another port'; Link = 'https://management.azure.com:8443/subscriptions/s/providers/Microsoft.Sql/list?api-version=2023-08-01&$skiptoken=abc'; Ok = $false }
        @{ Case = 'another path'; Link = 'https://management.azure.com/subscriptions/s/providers/Microsoft.Sql/other?api-version=2023-08-01&$skiptoken=abc'; Ok = $false }
        @{ Case = 'a sibling path that starts like the list'; Link = 'https://management.azure.com/subscriptions/s/providers/Microsoft.Sql/list2?api-version=2023-08-01&$skiptoken=abc'; Ok = $false }
        @{ Case = 'another api-version'; Link = 'https://management.azure.com/subscriptions/s/providers/Microsoft.Sql/list?api-version=2020-01-01&$skiptoken=abc'; Ok = $false }
        @{ Case = 'no api-version'; Link = 'https://management.azure.com/subscriptions/s/providers/Microsoft.Sql/list?$skiptoken=abc'; Ok = $false }
        @{ Case = 'a query parameter given twice'; Link = 'https://management.azure.com/subscriptions/s/providers/Microsoft.Sql/list?api-version=2023-08-01&$skiptoken=a&$skiptoken=b'; Ok = $false }
        @{ Case = 'a fragment'; Link = 'https://management.azure.com/subscriptions/s/providers/Microsoft.Sql/list?api-version=2023-08-01&$skiptoken=a#x'; Ok = $false }
        @{ Case = 'an encoded character in the path'; Link = 'https://management.azure.com/subscriptions/s/providers/Microsoft.Sql/list%28?api-version=2023-08-01&$skiptoken=abc'; Ok = $false }
        @{ Case = 'an encoded character in a path below the list'; Link = 'https://management.azure.com/subscriptions/s/providers/Microsoft.Sql/list/a%20b?api-version=2023-08-01&$skiptoken=abc'; Ok = $false }
        @{ Case = 'text that is no address'; Link = 'not a link'; Ok = $false }
    ) {
        $next = ConvertTo-SqlNextRequest -Link $Link -Path '/subscriptions/s/providers/Microsoft.Sql/list' -ApiVersion '2023-08-01'
        if (-not $Ok) { $null -eq $next | Should -BeTrue }
        else {
            $next.Uri | Should -BeExactly '/subscriptions/s/providers/Microsoft.Sql/list?api-version=2023-08-01'
            $next.Parameter['$skiptoken'] | Should -BeExactly 'abc'
            @($next.Parameter.Keys).Count | Should -Be 1
        }
    }

    It 'tells a failure by its id, its closed reason, its status and its service code, each only in the shape of a token, and never by its message: <Case>' -ForEach @(
        @{ Case = 'all four'; Id = 'ScanAzRestFailed'; Reason = 'engine-error'; Status = 500; Code = 'InternalServerError'; Expected = 'ScanAzRestFailed (engine-error), status 500, service code InternalServerError' }
        @{ Case = 'the id only'; Id = 'SqlProblem'; Reason = ''; Status = $null; Code = ''; Expected = 'SqlProblem' }
        @{ Case = 'an id with a space'; Id = 'has a space'; Reason = ''; Status = $null; Code = ''; Expected = 'error' }
        @{ Case = 'an id with a new line at the end'; Id = "SqlProblem`n"; Reason = ''; Status = $null; Code = ''; Expected = 'error' }
        @{ Case = 'a reason with a new line at the end'; Id = 'SqlProblem'; Reason = "engine-error`n"; Status = $null; Code = ''; Expected = 'SqlProblem' }
        @{ Case = 'a reason in capitals'; Id = 'SqlProblem'; Reason = 'Engine-Error'; Status = $null; Code = ''; Expected = 'SqlProblem' }
        @{ Case = 'a code with a new line at the end'; Id = 'SqlProblem'; Reason = ''; Status = 409; Code = "Conflict`n"; Expected = 'SqlProblem, status 409' }
        @{ Case = 'a code with a space'; Id = 'SqlProblem'; Reason = ''; Status = 409; Code = 'not ok'; Expected = 'SqlProblem, status 409' }
        @{ Case = 'a code of 64 characters'; Id = 'SqlProblem'; Reason = ''; Status = $null; Code = ('a' * 64); Expected = ('SqlProblem, service code ' + ('a' * 64)) }
        @{ Case = 'a code of 65 characters'; Id = 'SqlProblem'; Reason = ''; Status = $null; Code = ('a' * 65); Expected = 'SqlProblem' }
    ) {
        $exception = [ScanAzRestFailed]::new(1, $Status, $Code, [string[]]@(), 'message with sentinel-body-4f9c1e')
        if ($Reason.Length -gt 0) { $exception.Data['Reason'] = $Reason }
        $record = [System.Management.Automation.ErrorRecord]::new($exception, $Id, [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
        $detail = Get-SqlFailureDetail -ErrorRecord $record
        $detail | Should -BeExactly $Expected
        $detail | Should -Not -Match 'sentinel'
    }
}

Describe 'a list that pages: the next link, the page cap of 20 and the item cap' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
        $script:ListKey = $script:SourceServerId + '/recoverableDatabases'
        $script:Other = { param([int]$Index) @{ id = ($script:SourceServerId + "/recoverableDatabases/db-other-$Index"); name = "db-other-$Index"; properties = @{ lastAvailableBackupDate = '2026-11-10T10:00:00Z' } } }
    }

    It 'reads the pages of a list through its next link, and finds the recoverable database on the second page' {
        $run = Invoke-Restore -Prepare {
            param($world)
            $world.Pages[$script:ListKey.ToLowerInvariant()] = @(
                @(& $script:Other 1),
                @(@{ id = $script:RecoverableId; name = 'db-orders'; properties = @{ lastAvailableBackupDate = '2026-11-10T11:00:00Z' } })
            )
        }
        (Get-DatabasePut -World $run.World).Body['properties']['createMode'] | Should -BeExactly 'Recovery'
        $reads = @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method 'GET' -PathLike '/recoverableDatabases' | Where-Object { $_.Path -match '/recoverableDatabases$' })
        $reads.Count | Should -Be 2
        $reads[1].UriParameter['$skiptoken'] | Should -BeExactly '1'
        $reads[1].ApiVersion | Should -BeExactly $script:ApiVersion
        @($reads[0].UriParameter.Keys).Count | Should -Be 0
    }

    It 'finds the newest long-term retention backup when it is on the last page' {
        $run = Invoke-Restore -Prepare {
            param($world)
            $key = $script:LtrPrefix.TrimEnd('/').ToLowerInvariant()
            Set-LtrBackup -World $world -Time @('2026-10-13T00:00:00Z', '2026-10-20T00:00:00Z', '2026-10-27T00:00:00Z')
            $items = @((Get-WorldDoc -World $world -Path $script:LtrPrefix.TrimEnd('/'))['value'])
            $world.Docs.Remove($key)
            $world.Pages[$key] = @(@($items[0]), @($items[1]), @($items[2]))
            Set-NoGeo -World $world
        }
        $run.Result.recoveryPoint.createdAt | Should -BeExactly '2026-10-27T00:00:00Z'
    }

    It 'reads 20 pages and refuses the 21st: the list is not complete, so the source has no point that is known to be the newest (unavailable(retention) that says so)' -ForEach @(
        @{ Pages = 20; Expected = 'pass' }
        @{ Pages = 21; Expected = 'unavailable' }
    ) {
        $run = Invoke-Restore -Preflight -Prepare {
            param($world)
            $world.Pages[$script:ListKey.ToLowerInvariant()] = @(1..$Pages | ForEach-Object { , @(& $script:Other $_) })
        }
        $check = Get-Check -Checks $run.Result.checks -Id 'retention'
        if ($Expected -ceq 'pass') { $null -eq $check -or $check.state -ceq 'pass' | Should -BeTrue }
        else {
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -Match '(?i)page'
        }
    }

    It 'refuses a next link to another host without calling it, and a list of more than 2000 items' -ForEach @(
        @{ Case = 'another host' }
        @{ Case = 'too many items' }
    ) {
        $run = Invoke-Restore -Preflight -Prepare {
            param($world)
            $key = $script:ListKey.ToLowerInvariant()
            if ($Case -ceq 'another host') { $world.Docs[$key] = @{ value = @(& $script:Other 1); nextLink = 'https://other.example/anything?api-version=2023-08-01' } }
            else { $world.Docs[$key] = @{ value = @(1..2001 | ForEach-Object { & $script:Other $_ }) } }
        }
        (Get-Check -Checks $run.Result.checks -Id 'retention').state | Should -BeExactly 'unavailable'
        @(Get-DataRestoreCallLog -Mock $run.World.Mock | Where-Object { $_.Path -match 'other\.example' }).Count | Should -Be 0
    }

    It 'treats an answer with no value member as a list that cannot be read, not as an empty one' {
        $run = Invoke-Restore -Preflight -Prepare { param($world) $world.Docs[$script:ListKey.ToLowerInvariant()] = @{ note = 'nothing' } }
        (Get-Check -Checks $run.Result.checks -Id 'retention').state | Should -BeExactly 'unavailable'
    }
}

Describe 'the descriptor' {

    BeforeAll {
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText
        $script:DescriptorSchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
    }

    It 'validates against the descriptor schema (and the schema reads: a descriptor without its id is refused)' {
        [bool](Test-Json -Json $script:DescriptorText -Schema $script:DescriptorSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        $broken = ConvertFrom-Json -InputObject $script:DescriptorText
        $broken.PSObject.Properties.Remove('id')
        [bool](Test-Json -Json (ConvertTo-Json -InputObject $broken -Depth 20) -Schema $script:DescriptorSchemaText -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'carries the skeleton that the descriptors of the six providers share, and the facts of this one' {
        $d = $script:Descriptor
        $d.id | Should -BeExactly 'azure-sql-restore'
        $d.group | Should -BeExactly 'data-service-restore'
        $d.stage | Should -BeExactly 'restore'
        $d.class | Should -BeExactly 'restore-provider'
        $d.maturity | Should -BeExactly 'ga'
        $d.tier | Should -BeExactly 'P2'
        $d.native | Should -BeTrue
        $d.status | Should -BeExactly 'in-development'
        @($d.appliesTo) | Should -Be @('database')
        $d.verdictSource | Should -BeExactly 'control-plane'
        $d.weight | Should -Be 0
        @($d.egress).Count | Should -Be 0
        @($d.retires).Count | Should -Be 0
        $d.billing.model | Should -BeExactly 'episodic'
        $d.billing.unit | Should -BeExactly 'restore'
        $d.billing.notes | Should -Match '(?i)billed'
        $d.implementation.script | Should -BeExactly 'azure-sql-restore.ps1'
        @($d.docs) | Should -Be @('S01', 'S05', 'S06', 'S12')
        $d.displayName | Should -Not -Match '\)\s*$' -Because 'this descriptor has no qualifier'
        $script:DescriptorText | Should -Not -Match '(?i)limits'
    }

    It 'enables the provider as a gate that is not required in the validation twin, the ephemeral recovery twin and the forensic CELL, and disables it in the other two' {
        $cells = $script:Descriptor.defaults.byCellType
        foreach ($name in 'validation-twin', 'recovery-twin-ephemeral', 'forensic') {
            $cells.$name.enabled | Should -BeTrue
            $cells.$name.mode | Should -BeExactly 'gate'
            $cells.$name.required | Should -BeFalse
        }
        foreach ($name in 'recovery-twin-persistent', 'analytics') {
            $cells.$name.enabled | Should -BeFalse
            $cells.$name.mode | Should -BeExactly 'advisory'
            $cells.$name.required | Should -BeFalse
        }
    }

    It 'lists the eight prerequisites with their kinds, a description each, and ids that the canonical registry of the stage modules knows (the canonical reasons and the core ids of the pre-flight)' {
        $kinds = @{ 'backup-provider' = 'customer-config'; 'role' = 'rbac'; 'region' = 'region'; 'target-group' = 'customer-config'; 'target-vnet' = 'network'; 'retention' = 'customer-config'; 'customer-config' = 'customer-config'; 'csr-constraint' = 'customer-config'; 'pitr-same-server' = 'customer-config' }
        $prerequisites = @($script:Descriptor.prerequisites)
        @($prerequisites | ForEach-Object { $_.id } | Sort-Object) | Should -Be @($kinds.Keys | Sort-Object)
        $registry = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json') -Raw | ConvertFrom-Json
        $core = 'private-endpoint', 'private-dns', 'target-group', 'target-vnet', 'key-access', 'role', 'quota', 'region'
        foreach ($prerequisite in $prerequisites) {
            $prerequisite.kind | Should -BeExactly $kinds[$prerequisite.id]
            $prerequisite.description.Length | Should -BeGreaterThan 20
            (@($registry.unavailableReasons) -ccontains $prerequisite.id -or $core -ccontains $prerequisite.id -or $prerequisite.id -ceq 'backup-provider') | Should -BeTrue
        }
        (@($prerequisites | Where-Object { $_.id -ceq 'pitr-same-server' })[0]).description | Should -Match '(?i)source server'
        (@($prerequisites | Where-Object { $_.id -ceq 'role' })[0]).description | Should -Match '(?i)operator'
        (@($prerequisites | Where-Object { $_.id -ceq 'region' })[0]).description | Should -Match '(?i)same region'
    }

    It 'lists the reasons beyond the prerequisites, each canonical and none a prerequisite' {
        $registry = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json') -Raw | ConvertFrom-Json
        $reasons = @($script:Descriptor.reasons)
        @($reasons | Sort-Object) | Should -Be @('engine-error', 'private-dns', 'private-endpoint', 'timeout')
        $ids = @($script:Descriptor.prerequisites | ForEach-Object { $_.id })
        foreach ($reason in $reasons) {
            (@($registry.unavailableReasons) -ccontains $reason) | Should -BeTrue
            ($ids -ccontains $reason) | Should -BeFalse
        }
    }

    It 'lists the options that the provider reads, with their defaults, in a closed schema with one typed property each, and no remediation' {
        $options = $script:Descriptor.options
        $options.schema.additionalProperties | Should -BeFalse
        $properties = $options.schema.properties
        @($properties.PSObject.Properties.Name | Sort-Object) | Should -Be @('adminObjectId', 'pollSeconds', 'sku', 'sourceResourceId', 'targetKind', 'targetManagedInstanceId', 'timeoutMinutes')
        $properties.sourceResourceId.type | Should -BeExactly 'string'
        $properties.sku.type | Should -BeExactly 'string'
        $properties.adminObjectId.type | Should -BeExactly 'string'
        $properties.targetManagedInstanceId.type | Should -BeExactly 'string'
        $properties.targetKind.type | Should -BeExactly 'string'
        @($properties.targetKind.enum) | Should -Be @('sql-server', 'managed-instance')
        $properties.pollSeconds.type | Should -BeExactly 'integer'
        $properties.pollSeconds.minimum | Should -Be 1
        $properties.pollSeconds.maximum | Should -Be 3600
        $properties.timeoutMinutes.type | Should -BeExactly 'integer'
        $properties.timeoutMinutes.minimum | Should -Be 1
        $properties.timeoutMinutes.maximum | Should -Be 1440
        @($options.defaults.PSObject.Properties.Name | Sort-Object) | Should -Be @('pollSeconds', 'timeoutMinutes')
        $options.defaults.pollSeconds | Should -Be 30
        $options.defaults.timeoutMinutes | Should -Be 360
        $script:DescriptorText | Should -Not -Match 'remediation'
    }

    It 'lists roles of the identity that the role helper of the stage-module framework accepts (no privileged role, no wildcard, no Authorization write, ASCII names), one for the twin group and one for the source, with explicit actions' {
        Import-Module (Join-Path $script:Lib 'RestoreRole.psm1') -ErrorAction Stop
        $plan = @(Get-RestoreRolePlan -Descriptor @($script:Descriptor) -EnabledProviderId @('azure-sql-restore'))
        $plan.Count | Should -Be 2
        @($plan | ForEach-Object { $_.Scope } | Sort-Object) | Should -Be @('source', 'twin-rg')
        foreach ($role in @($script:Descriptor.identityRoles)) {
            $role.kind | Should -BeExactly 'custom'
            @($role.actions).Count | Should -BeGreaterThan 3
            $role.reason | Should -Not -BeNullOrEmpty
        }
        @($script:Descriptor.identityRoles | ForEach-Object { $_.actions } | ForEach-Object { $_ } | Where-Object { $_ -match '\*' -or ($_ -match '^Microsoft\.Authorization/' -and $_ -notmatch '/read\z') }).Count | Should -Be 0
    }
}

Describe 'the call set, the table of calls and the roles that they need' {

    BeforeAll {
        $script:ArmPrefix = '^/subscriptions/[^/]+(?:/resourceGroups/[^/]+)?(?=/providers/)'
        function Get-CallPattern {
            param([Parameter(Mandatory)][string]$Path)
            $local = $Path -replace '^https://management\.azure\.com(?=/)', ''
            if ($local -match '^[A-Za-z][A-Za-z0-9+.-]*://') { return $null }
            # The tag proof and the permissions probe are asked of any scope, and the action map names them without one, as the RBAC action map does.
            $scopeFree = [regex]::Match($local, '/providers/Microsoft\.(?:Authorization/permissions|Resources/tags/default)\z')
            if ($scopeFree.Success) { return '*' + $scopeFree.Value }
            $prefix = ''
            if ([regex]::IsMatch($local, $script:ArmPrefix)) { $prefix = '*'; $local = [regex]::Replace($local, $script:ArmPrefix, '') }
            $segments = $local.TrimStart('/').Split('/')
            $out = [System.Collections.Generic.List[string]]::new()
            for ($index = 0; $index -lt $segments.Count; $index++) {
                $position = $index - 2
                if ($position -ge 0 -and ($position % 2) -eq 1 -and $segments[$index] -cnotin @('default', 'current')) { $out.Add('*') } else { $out.Add($segments[$index]) }
            }
            $prefix + '/' + ($out -join '/')
        }
        function Get-FirstCallPattern {
            param([Parameter(Mandatory)][object[]]$Call)
            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            $list = [System.Collections.Generic.List[string]]::new()
            foreach ($entry in $Call) {
                $pattern = Get-CallPattern -Path ([string]$entry.Path)
                if ($null -eq $pattern) { continue }
                $text = '{0} {1}' -f $entry.Method, $pattern
                if ($seen.Add($text)) { $list.Add($text) }
            }
            , $list.ToArray()
        }
        function Get-ProviderCallTable {
            $provider = Get-ProviderTree
            $assignment = $provider.Tree.Find({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$script:SqlCalls' }, $true)
            if ($null -eq $assignment) { throw 'The provider has no table $script:SqlCalls.' }
            , @(& ([scriptblock]::Create($assignment.Right.Extent.Text)))
        }
        function Get-ProviderCleanupAction {
            $provider = Get-ProviderTree
            $assignment = $provider.Tree.Find({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left.Extent.Text -ceq '$script:SqlCleanupActions' }, $true)
            if ($null -eq $assignment) { throw 'The provider has no table $script:SqlCleanupActions.' }
            & ([scriptblock]::Create($assignment.Right.Extent.Text))
        }
        # What the executor and the handlers of the cleanup call, by pattern, and the action that each call needs (the removal itself is no call of this script: its
        # actions are in SqlCleanupActions, and the reads that the proof and the wait make are covered by the read actions of the same resource types).
        $script:CleanupActionOf = [ordered]@{
            'DELETE */providers/Microsoft.Sql/servers/*'                                                 = 'Microsoft.Sql/servers/delete'
            'DELETE */providers/Microsoft.Sql/servers/*/databases/*'                                     = 'Microsoft.Sql/servers/databases/delete'
            'DELETE */providers/Microsoft.Network/privateEndpoints/*'                                    = 'Microsoft.Network/privateEndpoints/delete'
            'DELETE */providers/Microsoft.Network/privateDnsZones/*'                                     = 'Microsoft.Network/privateDnsZones/delete'
            'DELETE */providers/Microsoft.Network/privateDnsZones/*/virtualNetworkLinks/*'               = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks/delete'
            'GET */providers/Microsoft.Resources/tags/default'                                           = 'Microsoft.Resources/tags/read'
            'GET */providers/Microsoft.Sql/servers/*'                                                    = 'Microsoft.Sql/servers/read'
            'GET */providers/Microsoft.Sql/servers/*/databases/*'                                        = 'Microsoft.Sql/servers/databases/read'
            'GET */providers/Microsoft.Network/privateEndpoints/*'                                       = 'Microsoft.Network/privateEndpoints/read'
            'GET */providers/Microsoft.Network/privateDnsZones/*'                                        = 'Microsoft.Network/privateDnsZones/read'
            'GET */providers/Microsoft.Network/privateDnsZones/*/virtualNetworkLinks'                    = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks/read'
            'GET */providers/Microsoft.Network/privateDnsZones/*/virtualNetworkLinks/*'                  = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks/read'
        }
        function Invoke-CleanupOf {
            param([Parameter(Mandatory)][pscustomobject]$Run)
            $context = New-Ctx -Option $Run.Option
            Push-Location $TestDrive
            try { [void](Invoke-RestoreCleanup -CleanupRefs @($Run.Result.cleanupRefs) -Context $context -Confirm:$false) }
            finally { Pop-Location }
        }
    }

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
    }

    It 'holds one constant table of the calls: a name, a group, a method, a pattern, an Azure action and a scope kind for each, the names unique, no DELETE (the removal is the executor''s) and the patterns without a query, an api-version or a host' {
        $rows = Get-ProviderCallTable
        $rows.Count | Should -BeGreaterThan 25
        $names = @($rows | ForEach-Object { $_.Name })
        @($names | Select-Object -Unique).Count | Should -Be $names.Count
        foreach ($row in $rows) {
            @($row.Keys | Sort-Object) | Should -Be @('Action', 'Group', 'Method', 'Name', 'Pattern', 'Scope', 'Verify')
            $row.Group | Should -BeIn @('restore', 'managed-instance')
            $row.Method | Should -BeIn @('GET', 'PUT', 'POST')
            $row.Scope | Should -BeIn @('source', 'twin')
            $row.Verify | Should -BeOfType ([bool])
            $row.Action | Should -Match '\A[A-Za-z]+\.[A-Za-z]+(/[A-Za-z]+)+\z'
            $row.Pattern | Should -Not -Match '[?]|api-version|://'
            $row.Pattern | Should -Match '\A(\*)?/providers/'
        }
        $keys = @($rows | ForEach-Object { '{0} {1} {2} {3}' -f $_.Group, $_.Method, $_.Pattern, $_.Scope })
        @($keys | Select-Object -Unique).Count | Should -Be $keys.Count -Because 'a call is listed once for each scope that needs its action (the read of a database is the source''s and the twin''s)'
    }

    It 'commits the call set of a completed run, of the resumed run that adopts what it created, and of the cleanup, each pattern once in the order of its first call, and the runs still make exactly those calls' {
        $option = @{ sourceResourceId = $null; adminObjectId = [guid]::NewGuid().ToString() }
        $first = Invoke-Restore -Option $option
        $first.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $second = New-Ctx -Option $option
        $first.World.Context = $second
        $again = Invoke-Restore -Option $option -Context $second -World $first.World
        $again.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $restore = Get-FirstCallPattern -Call @(Get-DataRestoreCallLog -Mock $first.World.Mock)
        $before = @(Get-DataRestoreCallLog -Mock $first.World.Mock).Count
        Invoke-CleanupOf -Run $again
        $cleanup = Get-FirstCallPattern -Call @(Get-DataRestoreCallLog -Mock $first.World.Mock | Select-Object -Skip $before)
        $file = Get-Content -LiteralPath (Join-Path $script:FixtureDir 'callset.json') -Raw | ConvertFrom-Json
        @($file.PSObject.Properties.Name | Sort-Object) | Should -Be @('cleanup', 'restore')
        foreach ($section in 'restore', 'cleanup') {
            foreach ($entry in @($file.$section)) {
                @($entry.PSObject.Properties.Name | Sort-Object) | Should -Be @('method', 'pathPattern')
                $entry.pathPattern | Should -Not -Match '[?]|api-version|://'
            }
        }
        $inFile = @($file.restore | ForEach-Object { '{0} {1}' -f $_.method, $_.pathPattern })
        @($inFile | Select-Object -Unique).Count | Should -Be $inFile.Count
        $inFile | Should -Be $restore
        $cleanupInFile = @($file.cleanup | ForEach-Object { '{0} {1}' -f $_.method, $_.pathPattern })
        @($cleanupInFile | Select-Object -Unique).Count | Should -Be $cleanupInFile.Count
        $cleanupInFile | Should -Be $cleanup
        @(Compare-Object -ReferenceObject $inFile -DifferenceObject $restore).Count | Should -Be 0
    }

    It 'has a row of the table for every pattern of the restore section of the call set and no row of the group restore that the call set does not hold' {
        $rows = Get-ProviderCallTable
        $file = Get-Content -LiteralPath (Join-Path $script:FixtureDir 'callset.json') -Raw | ConvertFrom-Json
        $inFile = @($file.restore | ForEach-Object { '{0} {1}' -f $_.method, $_.pathPattern } | Sort-Object)
        $inTable = @($rows | Where-Object { $_.Group -ceq 'restore' } | ForEach-Object { '{0} {1}' -f $_.Method, $_.Pattern } | Sort-Object -Unique)
        $inTable | Should -Be $inFile -Because 'the table lists every call of the restore section'
    }

    It 'gives every call of the cleanup section an action, and the removals are exactly the actions of SqlCleanupActions for the twin group: nothing is removed that no role covers' {
        $file = Get-Content -LiteralPath (Join-Path $script:FixtureDir 'callset.json') -Raw | ConvertFrom-Json
        $inFile = @($file.cleanup | ForEach-Object { '{0} {1}' -f $_.method, $_.pathPattern } | Sort-Object)
        $inFile | Should -Be @($script:CleanupActionOf.Keys | Sort-Object) -Because 'the map of the test and the committed cleanup section list the same calls'
        $removals = @($script:CleanupActionOf.Keys | Where-Object { $_.StartsWith('DELETE ', [System.StringComparison]::Ordinal) } | ForEach-Object { $script:CleanupActionOf[$_] } | Sort-Object)
        $removals | Should -Be @((Get-ProviderCleanupAction)['twin'] | Sort-Object)
        $descriptor = Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json
        $twinActions = @($descriptor.identityRoles | Where-Object { $_.scope -ceq 'twin-rg' } | ForEach-Object { $_.actions } | ForEach-Object { $_ })
        foreach ($key in $script:CleanupActionOf.Keys) { $twinActions | Should -Contain $script:CleanupActionOf[$key] -Because "the call $key" }
    }

    It 'gives the managed-instance path the calls of its own group and no others: what its restore adds to the call set is the group managed-instance, and what its cleanup adds is the removal of the database that SqlCleanupActions names' {
        $rows = Get-ProviderCallTable
        $option = @{ sourceResourceId = $script:MiSourceId; targetKind = 'managed-instance'; targetManagedInstanceId = $script:MiId; adminObjectId = $null }
        $run = Invoke-Restore -Option $option
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $restoreCalls = @(Get-DataRestoreCallLog -Mock $run.World.Mock)
        Invoke-CleanupOf -Run $run
        $cleanupCalls = @(Get-DataRestoreCallLog -Mock $run.World.Mock | Select-Object -Skip $restoreCalls.Count)
        $file = Get-Content -LiteralPath (Join-Path $script:FixtureDir 'callset.json') -Raw | ConvertFrom-Json
        $known = @(($file.restore + $file.cleanup) | ForEach-Object { '{0} {1}' -f $_.method, $_.pathPattern })
        $observed = Get-FirstCallPattern -Call $restoreCalls
        $extra = @($observed | Where-Object { $known -cnotcontains $_ } | Sort-Object)
        $group = @($rows | Where-Object { $_.Group -ceq 'managed-instance' } | ForEach-Object { '{0} {1}' -f $_.Method, $_.Pattern } | Sort-Object -Unique)
        $extra | Should -Be $group
        $cleanupPatterns = Get-FirstCallPattern -Call $cleanupCalls
        $added = @($cleanupPatterns | Where-Object { ($known + $observed) -cnotcontains $_ } | Sort-Object)
        $added | Should -Be @('DELETE */providers/Microsoft.Sql/managedInstances/*/databases/*')
        (Get-ProviderCleanupAction)['managed'] | Should -Be @('Microsoft.Sql/managedInstances/databases/delete')
    }

    It 'derives the roles of the descriptor from the table: the actions of the rows of scope twin and of the removals are the actions of the role for the twin group, and those of the rows of scope source (outside the managed-instance group) are the actions of the role for the source, and nothing else' {
        $rows = Get-ProviderCallTable
        $descriptor = Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json
        $removals = @((Get-ProviderCleanupAction)['twin'])
        foreach ($pair in @(@('twin', 'twin-rg'), @('source', 'source'))) {
            $fromTable = @($rows | Where-Object { $_.Scope -ceq $pair[0] -and $_.Group -cne 'managed-instance' } | ForEach-Object { $_.Action })
            if ($pair[0] -ceq 'twin') { $fromTable += $removals }
            $fromTable = @($fromTable | Sort-Object -Unique)
            $fromDescriptor = @($descriptor.identityRoles | Where-Object { $_.scope -ceq $pair[1] } | ForEach-Object { $_.actions } | ForEach-Object { $_ } | Sort-Object -Unique)
            $fromDescriptor | Should -Be $fromTable -Because "the role of the scope $($pair[1])"
        }
    }

    It 'asks the role pre-flight for the actions of the rows that the table marks Verify and for the removals, scope by scope, and for nothing less: the descriptor roles satisfy it, and dropping any verified action makes it unavailable(role)' {
        $rows = Get-ProviderCallTable
        $removals = @((Get-ProviderCleanupAction)['twin'])
        $twinActions = @((@($rows | Where-Object { $_.Scope -ceq 'twin' -and $_.Group -cne 'managed-instance' } | ForEach-Object { $_.Action }) + $removals) | Sort-Object -Unique)
        $sourceActions = @($rows | Where-Object { $_.Scope -ceq 'source' -and $_.Group -cne 'managed-instance' } | ForEach-Object { $_.Action } | Sort-Object -Unique)
        $verified = @((@($rows | Where-Object { $_.Verify -eq $true -and $_.Group -cne 'managed-instance' } | ForEach-Object { $_.Action }) + $removals) | Sort-Object -Unique)
        $verified.Count | Should -BeGreaterThan 10
        $unverified = @(($twinActions + $sourceActions) | Where-Object { $verified -cnotcontains $_ } | Sort-Object -Unique)
        $unverified | Should -Be @('Microsoft.Authorization/permissions/read', 'Microsoft.ResourceGraph/resources/read') -Because 'the probe and the Graph query are not verified: the probe is the check, and the query is made only when no option names the source'
        $all = Invoke-Restore -Preflight -Prepare {
            param($world, $context)
            $world.Perms[('/subscriptions/{0}/resourceGroups/{1}' -f $script:Sub, $context.Twin.ResourceGroup).ToLowerInvariant()] = @(@{ actions = $twinActions; notActions = @() })
            $world.Perms[$script:SourceId.ToLowerInvariant()] = @(@{ actions = $sourceActions; notActions = @() })
            $world.Perms[('/subscriptions/{0}' -f $script:Sub)] = @(@{ actions = $sourceActions; notActions = @() })
        }
        (Get-Check -Checks $all.Result.checks -Id 'role').state | Should -BeExactly 'pass'
        foreach ($action in $verified) {
            $run = Invoke-Restore -Preflight -Prepare {
                param($world, $context)
                $world.Perms[('/subscriptions/{0}/resourceGroups/{1}' -f $script:Sub, $context.Twin.ResourceGroup).ToLowerInvariant()] = @(@{ actions = @($twinActions | Where-Object { $_ -cne $action }); notActions = @() })
                $world.Perms[$script:SourceId.ToLowerInvariant()] = @(@{ actions = @($sourceActions | Where-Object { $_ -cne $action }); notActions = @() })
                $world.Perms[('/subscriptions/{0}' -f $script:Sub)] = @(@{ actions = @($sourceActions | Where-Object { $_ -cne $action }); notActions = @() })
            }
            (Get-Check -Checks $run.Result.checks -Id 'role').state | Should -BeExactly 'unavailable' -Because "the action $action is verified"
        }
    }
}

Describe 'the provider in a bare session' {

    BeforeAll {
        # The first case, for the provider: a module that the test has imported is visible to every scope and hides a missing import, so this case runs the pre-flight
        # in a child pwsh that has only the fake of az, the orchestrator (for the context) and the helpers of the tests. The child answers from the fixtures.
        $script:ChildScript = @'
param([Parameter(Mandatory)][string]$RepoRoot, [Parameter(Mandatory)][string]$OutputPath)
$ErrorActionPreference = 'Stop'
$result = [ordered]@{ Error = ''; LibLoadedBefore = -1; Ids = ''; States = ''; Count = -1; Violations = -1 }
try {
    . (Join-Path $RepoRoot 'tests' 'data-service-restore' '_common.ps1')
    $lib = Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    Import-Module (Join-Path $lib 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $lib 'StageOrchestrator.psm1') -ErrorAction Stop
    $fixtures = Join-Path $RepoRoot 'tests' 'data-service-restore' 'fixtures' 'azure-sql-restore'
    $sub = '00000000-0000-0000-0000-000000000000'
    $run = 'dr-20261110-0a1b2c3d'
    $sourceId = "/subscriptions/$sub/resourceGroups/rg-prod-app/providers/Microsoft.Sql/servers/sql-prod-001/databases/db-orders"
    $option = @{ sourceResourceId = $sourceId; adminObjectId = [guid]::NewGuid().ToString() }
    $context = New-DataRestoreTestContext -ArtifactsDir (Split-Path -Parent $OutputPath) -RunId $run -Option $option
    $docs = @{}
    $docs[$sourceId.ToLowerInvariant()] = 'synthetic-source-database.json'
    $docs[($sourceId + '/backupShortTermRetentionPolicies/default').ToLowerInvariant()] = 'synthetic-short-term-policy.json'
    $docs[($sourceId + '/backupLongTermRetentionPolicies/default').ToLowerInvariant()] = 'synthetic-long-term-policy.json'
    $docs["/subscriptions/$sub/providers/microsoft.sql/locations/westus/longtermretentionservers/sql-prod-001/longtermretentiondatabases/db-orders/longtermretentionbackups"] = 'synthetic-ltr-backups.json'
    $docs["/subscriptions/$sub/resourcegroups/rg-prod-app/providers/microsoft.sql/servers/sql-prod-001/recoverabledatabases"] = 'synthetic-recoverable-databases.json'
    $docs["/subscriptions/$sub/providers/microsoft.sql/locations/westus/capabilities"] = 'synthetic-capabilities.json'
    $vnetId = [string]$context.Twin.VnetId
    $twinKey = "/subscriptions/$sub/resourceGroups/$($context.Twin.ResourceGroup)".ToLowerInvariant()
    $notFound = Get-DataRestoreMockFailure -Status 404 -Code 'ResourceNotFound'
    $reply = {
        param($Call)
        $key = ([string]$Call.Path).ToLowerInvariant()
        if ($key.EndsWith('/providers/microsoft.resources/tags/default')) { return @{ id = [string]$Call.Path; name = 'default'; properties = @{ tags = @{ drillId = $run } } } }
        if ($key.EndsWith('/providers/microsoft.authorization/permissions')) { return @{ value = @(@{ actions = @('*'); notActions = @() }) } }
        if ($key -ceq $vnetId.ToLowerInvariant()) { return @{ id = $vnetId; name = 'vnet'; properties = @{ subnets = @(@{ id = "$vnetId/subnets/snet-forge-pe"; name = 'snet-forge-pe'; properties = @{} }) } } }
        if ($docs.ContainsKey($key)) { return (ConvertFrom-DataRestoreJson -Text ([System.IO.File]::ReadAllText((Join-Path $fixtures $docs[$key])))) }
        $notFound
    }.GetNewClosure()
    $state = [pscustomobject]@{ Calls = [System.Collections.Generic.List[object]]::new(); Violations = [System.Collections.Generic.List[string]]::new(); Routes = [System.Collections.Generic.List[object]]::new() }
    $state.Routes.Add((New-DataRestoreMockRoute -Entry @{ Pattern = '.'; Reply = $reply }))
    $global:DsrHandle = (Get-Command -Name Invoke-DataRestoreMockRequest -CommandType Function).ScriptBlock
    $global:DsrState = $state
    function global:az { & $global:DsrHandle $global:DsrState @($args | ForEach-Object { "$_" }) }
    $result.LibLoadedBefore = @(Get-Module | Where-Object { $_.Name -in @('RestoreProvider', 'DataServiceRestore.Common', 'ForgeRunTag', 'RestorePreflight', 'DrPipeline.Common') }).Count
    $provider = Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'azure-sql-restore.ps1'
    $answer = @(& $provider -Context $context -Options $option -Preflight)
    $result.Count = $answer.Count
    $result.Ids = (@($answer[0].checks | ForEach-Object { [string]$_.id }) -join ',')
    $result.States = (@($answer[0].checks | ForEach-Object { [string]$_.state }) -join ',')
    $result.Violations = $state.Violations.Count
}
catch { $result.Error = [string]$_.Exception.Message }
[System.IO.File]::WriteAllText($OutputPath, (ConvertTo-Json -InputObject $result), [System.Text.UTF8Encoding]::new($false))
'@
    }

    It 'imports every module that it calls by itself: the pre-flight answers all seven checks in a session that has loaded none of them' {
        $work = Join-Path $TestDrive 'child'
        [void](New-Item -ItemType Directory -Path $work -Force)
        $childPath = Join-Path $work 'child.ps1'
        $outputPath = Join-Path $work 'output.json'
        [System.IO.File]::WriteAllText($childPath, $script:ChildScript, [System.Text.UTF8Encoding]::new($false))
        $exitCode = Get-DataRestoreExitCodeState
        try { $text = (& (Get-Process -Id $PID).Path -NoProfile -File $childPath -RepoRoot $script:RepoRoot -OutputPath $outputPath 2>&1 | Out-String) }
        finally { Restore-DataRestoreExitCodeState -State $exitCode }
        Test-Path -LiteralPath $outputPath | Should -BeTrue -Because "the child wrote no result: $text"
        $child = Get-Content -LiteralPath $outputPath -Raw | ConvertFrom-Json
        $child.Error | Should -BeNullOrEmpty
        $child.LibLoadedBefore | Should -Be 0
        $child.Count | Should -Be 1
        $child.Ids | Should -BeExactly 'target-group,target-vnet,customer-config,role,region,csr-constraint,retention'
        $child.States | Should -BeExactly 'pass,pass,pass,pass,pass,pass,pass'
        $child.Violations | Should -Be 0
    }
}

# ---- END OF FILE ----
