#Requires -Version 7.4
#Requires -Modules Pester

# The tests of the provider aks-backup-restore (Azure Backup for AKS into a new private cluster of the twin) and its cleanup handler aks-cluster.
# Nothing here is validated against Azure: no cluster and no Backup vault was available to read, and the namespace Microsoft.KubernetesConfiguration was not
# registered in the environment that was used, so every document of the world below is SYNTHETIC (built from the REST reference and from Microsoft Learn, never from a capture) and
# says so in the title of every test that depends on one. A member of a body that no file of the repository shows is called unverified in the test that
# pins it. Every Azure call goes through the strict fake of az (New-DataRestoreMock) in the scope of ScanEngine.Common; the world below is one stateful
# Reply of it: the vault, its backup instance and recovery points, the twin network, the roles, and what the provider creates.
#
# The handler is always tested through the real Invoke-RestoreCleanup (-Confirm:$false, from $TestDrive), never called directly: the stage-module framework's executor loads the
# file by dot-sourcing it, asks Test-AksClusterProvenance, asks ShouldProcess once for a proven ref and then calls Remove-AksClusterResource.

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'data-service-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:RestoreFolder = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore'
    $script:ProviderPath = Join-Path $script:RestoreFolder 'aks-backup-restore.ps1'
    $script:HandlerPath = Join-Path $script:RestoreFolder 'cleanup' 'aks-cluster.ps1'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'data-service-restore' 'fixtures' 'aks-backup-restore'
    $script:OutcomePath = Join-Path $script:RepoRoot 'tests' 'data-service-restore' 'fixtures' 'api' 'outcome.json'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'restore' 'aks-backup-restore.json'
    $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    $script:RegistryPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'
    $script:CallSetPath = Join-Path $script:FixtureRoot 'callset.json'
    $script:ModuleState = Get-DataRestoreModuleState
    $script:NoAzure = Enter-OfflineEnvironment
    $script:ExitCodeBefore = Get-DataRestoreExitCodeState
    foreach ($name in 'ScanEngine.Common', 'ScanQuery', 'StageOrchestrator', 'RestoreProvider', 'ForgeRunTag', 'RestorePreflight', 'RestoreRole', 'DrPipeline.Common', 'DataServiceRestore.Common') {
        Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop
    }

    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:ArtifactsFolderCount = 0
    $script:Run = 'dr-20261107-0a1b2c3d'
    $script:TwinRg = "rg-forge-vtwin-$script:Run"
    $script:VnetId = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Network/virtualNetworks/vnet-forge-twin"
    $script:NodeSubnet = "$script:VnetId/subnets/snet-forge-nodes"
    $script:PeSubnet = "$script:VnetId/subnets/snet-forge-pe"
    $script:VaultId = "/subscriptions/$script:Sub/resourceGroups/rg-backup-src/providers/Microsoft.DataProtection/backupVaults/bv-forge-src"
    $script:InstanceId = "$script:VaultId/backupInstances/aks-src-0001"
    $script:SourceClusterId = "/subscriptions/$script:Sub/resourceGroups/rg-aks-src/providers/Microsoft.ContainerService/managedClusters/aks-src"
    $script:IdentityId = "/subscriptions/$script:Sub/resourceGroups/rg-forge-identities/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id-forge-aks"
    $script:ClusterName = New-DataRestoreName -Kind 'aks-cluster' -RunId $script:Run
    $script:ClusterId = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.ContainerService/managedClusters/$script:ClusterName"
    $script:StagingName = New-DataRestoreName -Kind 'aks-staging-storage' -RunId $script:Run
    $script:StagingId = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Storage/storageAccounts/$script:StagingName"
    $script:ExtAccountName = New-DataRestoreName -Kind 'aks-extension-storage' -RunId $script:Run
    $script:ExtAccountId = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Storage/storageAccounts/$script:ExtAccountName"
    $script:NodeGroup = "MC_$($script:TwinRg)_$($script:ClusterName)_westus"
    $script:Sentence = 'Azure Files volumes restore only within the same subscription and region'

    function New-TestGuid {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a value in memory.')]
        param([Parameter(Mandatory)][int]$Number)
        ([guid]::new((0x0A000000 + $Number), 0, 0, [byte[]]@(0, 0, 0, 0, 0, 0, 0, [byte]($Number % 256)))).ToString()
    }

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    function Get-LocalPath {
        param([Parameter(Mandatory)][object]$Call)
        ([string]$Call.Path) -replace '^https://management\.azure\.com(?=/)', ''
    }

    function New-Context {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
        param([string]$Region = 'westus', [hashtable]$Option = @{}, [object]$At = $null, [string]$VnetId = '', [string]$ArtifactsDir = '')
        # Every context gets a folder of its own: the lease of a call is a file of it, and $TestDrive lives as long as its block, so one folder for a block would hand the lease of one test to the next.
        # A test that runs a call twice for one run gives both contexts the same folder.
        if ($ArtifactsDir -eq '') {
            $script:ArtifactsFolderCount++
            $ArtifactsDir = Join-Path $TestDrive ('artifacts-{0}' -f $script:ArtifactsFolderCount)
        }
        $arguments = @{ ArtifactsDir = $ArtifactsDir; RunId = $script:Run; Region = $Region; Option = $Option }
        if ($VnetId -ne '') { $arguments['VnetId'] = $VnetId }
        $context = New-DataRestoreTestContext @arguments
        if ($null -ne $At) { $context.Restore.RecoveryPoint = [pscustomobject]@{ at = $At } }
        $context
    }

    function Read-AksFixture {
        param([Parameter(Mandatory)][string]$Name, [hashtable]$Token = @{}, [switch]$Plain, [switch]$Whole)
        $path = $(if ($Plain) { Join-Path $script:FixtureRoot $Name } else { Join-Path $script:FixtureRoot 'synthetic' $Name })
        $text = [System.IO.File]::ReadAllText($path)
        foreach ($key in @($Token.Keys)) { $text = $text.Replace('{{' + $key + '}}', [string]$Token[$key]) }
        $document = ConvertFrom-DataRestoreJson -Text $text
        if ($Plain -or $Whole) { return $document }
        $document['body']
    }

    function New-AksRef {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
        param([string]$Kind = 'aks-cluster', [string]$ResourceId = $script:ClusterId, [string]$RunId = $script:Run)
        [pscustomobject]@{ kind = $Kind; resourceId = $ResourceId; createdByRunId = $RunId }
    }

    # One stateful world on top of the strict fake of az. Everything that no branch of the Reply answers is a violation of the mock and fails the test.
    # The Reply holds no call of a function of this file: a closure does not see them.
    function New-AksWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a fake in memory.')]
        param(
            [Parameter(Mandatory)][pscustomobject]$Context,
            [hashtable]$Setting = @{},
            [switch]$SeedCluster,
            [hashtable]$SeedTag
        )

        $settings = @{
            VaultLocation = 'westus'; InstanceFile = 'backup-instance.json'; VaultPublicAccess = 'Enabled'; VaultConnections = $null
            ClusterStates = @('Succeeded'); ExtensionStates = @('Succeeded'); BindingStates = @('Succeeded'); JobStatuses = @('InProgress', 'Completed')
            ClusterPublic = $false; NoJob = $false; ExtraRestoreJobs = 0; JobStartOffsetSeconds = 0; ExtraJobs = @(); JobIdBase = ''; DeadlineAfterPost = $false; DeadlineAfterJobList = $false
            FailPut = ''; ThrowPut = ''; FailStatus = 500; FailCode = 'InternalServerError'; FailPost = ''; FailDelete = ''; FailGet = ''
            DeadlineAfterPut = ''; KeepNodeGroup = $false; ClusterGetNotFound = $false; FlapAfterDelete = $false
            Assignments = @(); AssignmentsVisible = $true; Permissions = @('*'); CoresLimit = 100; CoresCurrent = 0
            Subnets = @('snet-forge-pe', 'snet-forge-nodes'); VnetLocation = 'westus'; RoleDefinitionsMissing = @()
            ExtensionPrincipalMissing = $false; ClusterPrincipalMissing = $false; VaultPrincipalMissing = $false
            KubernetesVersions = $true; VmSizes = $true
            SourceSubscription = ''; SourceLocation = ''; InstanceDatasourceType = ''; InstanceMissing = $false; VaultMissing = $false; GroupMissing = $false; VnetMissing = $false
            PermissionsNot = @(); PointsEmpty = $false; ExtraPoints = 0; PageSize = 0; NextLinkKind = 'good'; VnetDelegated = $false; VaultPublicAccessAbsent = $false
            ExtensionIdentityStyle = 'aks'; HideCreatedAssignments = $false; PublicAfterRestore = $false
        }
        foreach ($name in @($Setting.Keys)) { $settings[$name] = $Setting[$name] }
        $sub = $script:Sub
        $run = $script:Run
        # A closure sees these locals and not $script: variables, so everything that the Reply needs is copied here.
        $vaultId = $script:VaultId
        $instanceId = $script:InstanceId
        $instanceKey = $script:InstanceId.ToLowerInvariant()
        $twinRg = [string]$Context.Twin.ResourceGroup
        $vnetId = [string]$Context.Twin.VnetId
        $store = @{}
        $puts = [System.Collections.Generic.List[object]]::new()
        $posts = [System.Collections.Generic.List[object]]::new()
        $deletes = [System.Collections.Generic.List[object]]::new()
        $counters = @{ ClusterReads = 0; ExtensionReads = 0; BindingReads = 0; JobReads = 0 }
        $deleted = @{}
        $notFound = Get-DataRestoreMockFailure -Status 404 -Code 'ResourceNotFound'
        $broken = Get-DataRestoreMockFailure -Status 500 -Code 'InternalServerError'
        $forbidden = Get-DataRestoreMockFailure -Status 403 -Code 'AuthorizationFailed'
        $injected = Get-DataRestoreMockFailure -Status ([int]$settings.FailStatus) -Code ([string]$settings.FailCode)
        $principal = @{ Vault = (New-TestGuid 1); Cluster = (New-TestGuid 2); Extension = (New-TestGuid 3); Identity = (New-TestGuid 4) }
        $roleGuid = @{ 'Reader' = (New-TestGuid 101); 'Storage Account Contributor' = (New-TestGuid 102); 'Storage Blob Data Owner' = (New-TestGuid 103); 'Storage Blob Data Contributor' = (New-TestGuid 104); 'Contributor' = (New-TestGuid 105) }
        $runTag = Get-ForgeRunTag -RunId $run -TtlMinutes 480
        if ($null -ne $SeedTag) { $runTag = $SeedTag }

        $vault = Read-AksFixture -Name 'backup-vault.json' -Token @{ vaultPrincipalId = $principal.Vault }
        $vault['location'] = $settings.VaultLocation
        $vault['properties']['publicNetworkAccess'] = $settings.VaultPublicAccess
        if ($settings.VaultPublicAccessAbsent) { $vault['properties'].Remove('publicNetworkAccess') }
        if ($null -ne $settings.VaultConnections) { $vault['properties']['privateEndpointConnections'] = $settings.VaultConnections }
        if ($settings.VaultPrincipalMissing) { $vault['identity'].Remove('principalId') }
        $instance = Read-AksFixture -Name ([string]$settings.InstanceFile)
        $datasource = $instance['properties']['dataSourceInfo']
        if ($settings.SourceSubscription -ne '') { $datasource['resourceID'] = ([string]$datasource['resourceID']).Replace($sub, [string]$settings.SourceSubscription) }
        if ($settings.SourceLocation -ne '') { $datasource['resourceLocation'] = $settings.SourceLocation }
        if ($settings.InstanceDatasourceType -ne '') { $datasource['datasourceType'] = $settings.InstanceDatasourceType; $datasource['resourceType'] = $settings.InstanceDatasourceType }
        $points = Read-AksFixture -Name 'recovery-points.json'
        $allPoints = [System.Collections.Generic.List[object]]::new()
        if (-not $settings.PointsEmpty) { foreach ($point in @($points['value'])) { $allPoints.Add($point) } }
        for ($extra = 1; $extra -le [int]$settings.ExtraPoints; $extra++) {
            $clone = @{ id = "$instanceId/recoveryPoints/rp-extra-$extra"; name = "rp-extra-$extra"; type = 'Microsoft.DataProtection/backupVaults/backupInstances/recoveryPoints'; properties = @{ objectType = 'AzureBackupDiscreteRecoveryPoint'; recoveryPointTime = ([datetime]'2026-10-01T02:00:00Z').AddHours($extra).ToUniversalTime().ToString('o', [System.Globalization.CultureInfo]::InvariantCulture); recoveryPointDataStoresDetails = @(@{ type = 'OperationalStore'; state = 'COMMITTED' }) } }
            $allPoints.Add($clone)
        }
        $jobs = Read-AksFixture -Name 'backup-jobs.json'
        $versions = Read-AksFixture -Name 'kubernetes-versions.json' -Plain
        $sizes = Read-AksFixture -Name 'vm-sizes.json'
        $vaultKey = $script:VaultId.ToLowerInvariant()
        if (-not $settings.VaultMissing) { $store[$vaultKey] = $vault }
        if (-not $settings.InstanceMissing) { $store[$script:InstanceId.ToLowerInvariant()] = $instance }
        foreach ($job in @($jobs['value'])) { $store[([string]$job['id']).ToLowerInvariant()] = $job }
        if (-not $settings.GroupMissing) { $store["/subscriptions/$sub/resourcegroups/$($twinRg.ToLowerInvariant())"] = @{ id = "/subscriptions/$sub/resourceGroups/$twinRg"; name = $twinRg; location = 'westus'; tags = $runTag } }
        $subnets = @(foreach ($name in @($settings.Subnets)) {
                $delegations = @(); if ($settings.VnetDelegated) { $delegations = @(@{ name = 'delegation'; properties = @{ serviceName = 'Microsoft.ContainerInstance/containerGroups' } }) }
                @{ id = "$vnetId/subnets/$name"; name = [string]$name; properties = @{ addressPrefix = '10.0.1.0/24'; delegations = $delegations } }
            })
        if (-not $settings.VnetMissing) { $store[$vnetId.ToLowerInvariant()] = @{ id = $vnetId; name = ($vnetId -split '/')[-1]; type = 'Microsoft.Network/virtualNetworks'; location = $settings.VnetLocation; properties = @{ subnets = $subnets } } }
        if ($SeedCluster) {
            $name = $script:ClusterName
            $store[$script:ClusterId.ToLowerInvariant()] = @{ id = $script:ClusterId; name = $name; location = 'westus'; tags = $runTag; properties = @{ provisioningState = 'Succeeded'; nodeResourceGroup = $script:NodeGroup; apiServerAccessProfile = @{ enablePrivateCluster = $true } } }
            $store["/subscriptions/$sub/resourcegroups/$($script:NodeGroup.ToLowerInvariant())"] = @{ id = "/subscriptions/$sub/resourceGroups/$($script:NodeGroup)"; name = $script:NodeGroup; location = 'westus'; properties = @{ provisioningState = 'Succeeded' } }
        }

        $reply = {
            param($Call)
            if ([int]$Call.Index -gt 700) { throw 'the fake world: more than 700 calls in one test, so a loop does not end' }
            $path = ([string]$Call.Path) -replace '^https://management\.azure\.com(?=/)', ''
            $key = $path.ToLowerInvariant()
            $method = [string]$Call.Method
            $body = $Call.Body
            $filter = ''
            if ($Call.UriParameter -is [System.Collections.IDictionary] -and $Call.UriParameter.Contains('$filter')) { $filter = [string]$Call.UriParameter['$filter'] }
            $refs = @(foreach ($ref in @($Context.Restore.CleanupRefs)) { '{0} {1}' -f $ref.kind, $ref.resourceId })
            if ($settings.FailGet -ne '' -and $method -ceq 'GET' -and $path -match $settings.FailGet) { return $forbidden }

            if ($method -ceq 'PUT') {
                $puts.Add([pscustomobject]@{ Index = $Call.Index; Path = $path; ApiVersion = $Call.ApiVersion; Body = $body; Refs = $refs; Deadline = $Context.DeadlineUtc })
                if ($settings.ThrowPut -ne '' -and $path -match $settings.ThrowPut) { throw [System.InvalidOperationException]::new('a message of the service that must never travel: secret-text') }
                if ($settings.FailPut -ne '' -and $path -match $settings.FailPut) { return $injected }
                $stored = @{ id = $path; name = ($path -split '/')[-1] }
                foreach ($member in 'location', 'tags', 'identity', 'sku', 'kind') { if ($body -is [System.Collections.IDictionary] -and $body.Contains($member)) { $stored[$member] = $body[$member] } }
                $properties = @{}
                if ($body -is [System.Collections.IDictionary] -and $body.Contains('properties')) { foreach ($member in @($body['properties'].Keys)) { $properties[$member] = $body['properties'][$member] } }
                $properties['provisioningState'] = 'Succeeded'
                if ($key -match '/providers/microsoft\.containerservice/managedclusters/[^/]+$') {
                    $properties['nodeResourceGroup'] = 'MC_{0}_{1}_westus' -f $twinRg, $stored['name']
                    if ($settings.ClusterPublic) { $properties['apiServerAccessProfile'] = @{ enablePrivateCluster = $false } }
                    $identity = @{}
                    $given = $(if ($stored.ContainsKey('identity')) { $stored['identity'] } else { $null })
                    if ($given -is [System.Collections.IDictionary] -and [string]$given['type'] -ceq 'UserAssigned') {
                        $assigned = @{}
                        foreach ($identityId in @($given['userAssignedIdentities'].Keys)) { $assigned[$identityId] = @{ principalId = $principal.Identity; clientId = $principal.Identity } }
                        $identity = @{ type = 'UserAssigned'; userAssignedIdentities = $assigned }
                    }
                    else {
                        $identity = @{ type = 'SystemAssigned' }
                        if (-not $settings.ClusterPrincipalMissing) { $identity['principalId'] = $principal.Cluster }
                    }
                    $stored['identity'] = $identity
                    $groupName = [string]$properties['nodeResourceGroup']
                    $store["/subscriptions/$sub/resourcegroups/$($groupName.ToLowerInvariant())"] = @{ id = "/subscriptions/$sub/resourceGroups/$groupName"; name = $groupName; location = 'westus'; properties = @{ provisioningState = 'Succeeded' } }
                }
                if ($key -match '/extensions/[^/]+$') {
                    if ([string]$settings.ExtensionIdentityStyle -ceq 'aks') { if (-not $settings.ExtensionPrincipalMissing) { $properties['aksAssignedIdentity'] = @{ principalId = $principal.Extension; tenantId = 'tenant'; type = 'UserAssigned' } } }
                    else {
                        $stored['identity'] = @{ type = 'SystemAssigned' }
                        if (-not $settings.ExtensionPrincipalMissing) { $stored['identity']['principalId'] = $principal.Extension }
                    }
                }
                $stored['properties'] = $properties
                $store[$key] = $stored
                if ($settings.DeadlineAfterPut -ne '' -and $path -match $settings.DeadlineAfterPut) { $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-5) }
                return $stored
            }

            if ($method -ceq 'POST') {
                if ($key -match '/backupinstances/[^/]+/restore$') {
                    $posts.Add([pscustomobject]@{ Index = $Call.Index; Path = $path; ApiVersion = $Call.ApiVersion; Body = $body; Refs = $refs })
                    if ($settings.FailPost -ne '' -and $path -match $settings.FailPost) { return $injected }
                    $startedAt = [datetime]::UtcNow.AddSeconds([double]$settings.JobStartOffsetSeconds)
                    $count = 1 + [int]$settings.ExtraRestoreJobs
                    $jobIdBase = $(if ($settings.JobIdBase -ne '') { [string]$settings.JobIdBase } else { $vaultId })
                    if (-not $settings.NoJob) {
                        for ($number = 1; $number -le $count; $number++) {
                            $jobName = 'job-restore-{0:0000}' -f $number
                            $store["$vaultKey/backupjobs/$jobName"] = @{ id = "$jobIdBase/backupJobs/$jobName"; name = $jobName; type = 'Microsoft.DataProtection/backupVaults/backupJobs'; properties = @{ operationCategory = 'Restore'; status = 'InProgress'; startTime = $startedAt.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture); dataSourceName = 'aks-src' } }
                        }
                    }
                    foreach ($extraJob in @($settings.ExtraJobs)) {
                        $extraName = [string]$extraJob['Name']
                        $store["$vaultKey/backupjobs/$extraName"] = @{ id = "$vaultId/backupJobs/$extraName"; name = $extraName; type = 'Microsoft.DataProtection/backupVaults/backupJobs'; properties = @{ operationCategory = [string]$extraJob['Category']; status = 'InProgress'; startTime = $startedAt.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture); dataSourceName = 'aks-src' } }
                    }
                    if ($settings.DeadlineAfterPost) { $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-5) }
                    if ($settings.PublicAfterRestore) { foreach ($clusterKey in @($store.Keys | Where-Object { $_ -match '/providers/microsoft\.containerservice/managedclusters/[^/]+$' })) { $store[$clusterKey]['properties']['apiServerAccessProfile'] = @{ enablePrivateCluster = $false } } }
                    return
                }
                return $broken
            }

            if ($method -ceq 'DELETE') {
                $deletes.Add([pscustomobject]@{ Index = $Call.Index; Path = $path; ApiVersion = $Call.ApiVersion })
                if ($settings.FailDelete -ne '' -and $path -match $settings.FailDelete) { return $injected }
                if (-not $store.ContainsKey($key)) { return $notFound }
                $removed = $store[$key]
                [void]$store.Remove($key)
                $deleted[$key] = @{ Reads = 0; Document = $removed }
                if ($key -match '/providers/microsoft\.containerservice/managedclusters/[^/]+$' -and -not $settings.KeepNodeGroup) {
                    $groupName = [string]$removed['properties']['nodeResourceGroup']
                    [void]$store.Remove("/subscriptions/$sub/resourcegroups/$($groupName.ToLowerInvariant())")
                }
                return
            }

            if ($method -ne 'GET') { return $broken }

            $tagsSuffix = '/providers/microsoft.resources/tags/default'
            if ($key.EndsWith($tagsSuffix, [System.StringComparison]::Ordinal)) {
                $owner = $key.Substring(0, $key.Length - $tagsSuffix.Length)
                if (-not $store.ContainsKey($owner)) { return $notFound }
                $document = @{ id = $path; name = 'default'; properties = @{} }
                if ($store[$owner].ContainsKey('tags')) { $document['properties']['tags'] = $store[$owner]['tags'] }
                return $document
            }
            if ($key.EndsWith('/providers/microsoft.authorization/roledefinitions', [System.StringComparison]::Ordinal)) {
                $wanted = [regex]::Match($filter, "^roleName eq '(?<n>[^']+)'$")
                $items = @()
                if ($wanted.Success -and $roleGuid.ContainsKey($wanted.Groups['n'].Value) -and @($settings.RoleDefinitionsMissing) -notcontains $wanted.Groups['n'].Value) {
                    $roleName = $wanted.Groups['n'].Value
                    $items = @(@{ id = "/subscriptions/$sub/providers/Microsoft.Authorization/roleDefinitions/$($roleGuid[$roleName])"; name = $roleGuid[$roleName]; type = 'Microsoft.Authorization/roleDefinitions'; properties = @{ roleName = $roleName; type = 'BuiltInRole'; permissions = @(@{ actions = @('*/read'); notActions = @() }) } })
                }
                return @{ value = $items }
            }
            if ($key.EndsWith('/providers/microsoft.authorization/roleassignments', [System.StringComparison]::Ordinal)) {
                if (-not $settings.AssignmentsVisible) { return @{ value = @() } }
                $scope = $key.Substring(0, $key.Length - '/providers/microsoft.authorization/roleassignments'.Length)
                $who = [regex]::Match($filter, "^principalId eq '(?<p>[^']+)'$")
                $items = [System.Collections.Generic.List[object]]::new()
                foreach ($seeded in @($settings.Assignments)) {
                    $seededScope = [string]$seeded['Scope']
                    if (-not ($scope -eq $seededScope.ToLowerInvariant() -or $scope.StartsWith($seededScope.ToLowerInvariant() + '/', [System.StringComparison]::Ordinal))) { continue }
                    $items.Add(@{ id = "$seededScope/providers/Microsoft.Authorization/roleAssignments/seeded-$($items.Count)"; properties = @{ principalId = [string]$seeded['PrincipalId']; roleDefinitionId = "/subscriptions/$sub/providers/Microsoft.Authorization/roleDefinitions/$($roleGuid[[string]$seeded['Role']])"; scope = $seededScope } })
                }
                foreach ($entry in @($store.Keys | Where-Object { -not $settings.HideCreatedAssignments -and $_.Contains('/providers/microsoft.authorization/roleassignments/') -and $scope.StartsWith($_.Substring(0, $_.IndexOf('/providers/microsoft.authorization/roleassignments/')), [System.StringComparison]::Ordinal) })) {
                    $document = $store[$entry]
                    $items.Add(@{ id = $document['id']; properties = @{ principalId = $document['properties']['principalId']; roleDefinitionId = $document['properties']['roleDefinitionId']; scope = $document['id'].Substring(0, $document['id'].IndexOf('/providers/Microsoft.Authorization')) } })
                }
                $kept = @($items | Where-Object { -not $who.Success -or [string]::Equals([string]$_['properties']['principalId'], $who.Groups['p'].Value, [System.StringComparison]::OrdinalIgnoreCase) })
                return @{ value = $kept }
            }
            if ($key.EndsWith('/providers/microsoft.authorization/permissions', [System.StringComparison]::Ordinal)) { return @{ value = @(@{ actions = @($settings.Permissions); notActions = @($settings.PermissionsNot) }) } }
            if ($key -match '^/subscriptions/[^/]+/providers/microsoft\.compute/locations/[^/]+/usages$') {
                return @{ value = @(@{ name = @{ value = 'cores'; localizedValue = 'Total Regional vCPUs' }; currentValue = $settings.CoresCurrent; limit = $settings.CoresLimit }) }
            }
            if ($key -match '^/subscriptions/[^/]+/providers/microsoft\.compute/locations/[^/]+/vmsizes$') { if ($settings.VmSizes) { return $sizes } else { return $notFound } }
            if ($key -match '^/subscriptions/[^/]+/providers/microsoft\.containerservice/locations/[^/]+/kubernetesversions$') { if ($settings.KubernetesVersions) { return $versions } else { return $notFound } }
            if ($key.EndsWith("$instanceKey/recoverypoints", [System.StringComparison]::Ordinal)) {
                $page = 0
                if ($Call.UriParameter -is [System.Collections.IDictionary] -and $Call.UriParameter.Contains('$skiptoken')) { $page = [int]([string]$Call.UriParameter['$skiptoken'] -replace '\D', '') }
                $size = [int]$settings.PageSize
                if ($size -le 0) { return @{ value = $allPoints.ToArray() } }
                $answer = @{ value = @($allPoints | Select-Object -Skip ($page * $size) -First $size) }
                if (($page + 1) * $size -lt $allPoints.Count) {
                    $following = $page + 1
                    $answer['nextLink'] = switch ($settings.NextLinkKind) {
                        'other-host' { "https://example.invalid$instanceId/recoveryPoints?api-version=$($Call.ApiVersion)&%24skiptoken=page$following" }
                        'other-path' { "https://management.azure.com$vaultId/backupInstances/other-instance/recoveryPoints?api-version=$($Call.ApiVersion)&%24skiptoken=page$following" }
                        'relative' { "$instanceId/recoveryPoints?api-version=$($Call.ApiVersion)&%24skiptoken=page$following" }
                        'http' { "http://management.azure.com$instanceId/recoveryPoints?api-version=$($Call.ApiVersion)&%24skiptoken=page$following" }
                        'other-version' { "https://management.azure.com$instanceId/recoveryPoints?api-version=1999-01-01&%24skiptoken=page$following" }
                        'no-version' { "https://management.azure.com$instanceId/recoveryPoints?%24skiptoken=page$following" }
                        default { "https://management.azure.com$instanceId/recoveryPoints?api-version=$($Call.ApiVersion)&%24skiptoken=page$following" }
                    }
                }
                return $answer
            }
            if ($key -eq "$vaultKey/backupjobs") {
                $below = @($store.Keys | Where-Object { $_.StartsWith("$vaultKey/backupjobs/", [System.StringComparison]::Ordinal) } | Sort-Object | ForEach-Object { $store[$_] })
                if ($settings.DeadlineAfterJobList) { $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-5) }
                return @{ value = $below }
            }
            # An eventual-consistency flap: the first read after a delete is a 404 (which ends the poll of the delete call), the next one finds the resource again.
            if ($settings.FlapAfterDelete -and $deleted.ContainsKey($key)) {
                $deleted[$key].Reads = [int]$deleted[$key].Reads + 1
                if ([int]$deleted[$key].Reads -ge 2) { return $deleted[$key].Document }
                return $notFound
            }
            if (-not $store.ContainsKey($key)) { return $notFound }
            if ($key -match '/providers/microsoft\.containerservice/managedclusters/[^/]+$') {
                if ($settings.ClusterGetNotFound) { return $notFound }
                $position = [math]::Min([int]$counters.ClusterReads, [int](@($settings.ClusterStates).Count - 1))
                $counters.ClusterReads = [int]$counters.ClusterReads + 1
                $copy = @{}
                foreach ($member in @($store[$key].Keys)) { $copy[$member] = $store[$key][$member] }
                $copy['properties'] = @{}
                foreach ($member in @($store[$key]['properties'].Keys)) { $copy['properties'][$member] = $store[$key]['properties'][$member] }
                $copy['properties']['provisioningState'] = [string]@($settings.ClusterStates)[$position]
                return $copy
            }
            if ($key -match '/extensions/[^/]+$' -or $key -match '/trustedaccessrolebindings/[^/]+$') {
                $isExtension = $key -match '/extensions/[^/]+$'
                $states = @(if ($isExtension) { $settings.ExtensionStates } else { $settings.BindingStates })
                $name = $(if ($isExtension) { 'ExtensionReads' } else { 'BindingReads' })
                $position = [math]::Min([int]$counters[$name], [int]($states.Count - 1))
                $counters[$name] = [int]$counters[$name] + 1
                $copy = @{}
                foreach ($member in @($store[$key].Keys)) { $copy[$member] = $store[$key][$member] }
                $copy['properties'] = @{}
                foreach ($member in @($store[$key]['properties'].Keys)) { $copy['properties'][$member] = $store[$key]['properties'][$member] }
                $copy['properties']['provisioningState'] = [string]$states[$position]
                return $copy
            }
            if ($key -match '/backupjobs/[^/]+$') {
                $position = [math]::Min([int]$counters.JobReads, [int](@($settings.JobStatuses).Count - 1))
                $counters.JobReads = [int]$counters.JobReads + 1
                $copy = @{}
                foreach ($member in @($store[$key].Keys)) { $copy[$member] = $store[$key][$member] }
                $copy['properties'] = @{}
                foreach ($member in @($store[$key]['properties'].Keys)) { $copy['properties'][$member] = $store[$key]['properties'][$member] }
                if ($key -match '/backupjobs/job-restore-') {
                    $copy['properties']['status'] = [string]@($settings.JobStatuses)[$position]
                    if ([string]$copy['properties']['status'] -cin @('Completed', 'CompletedWithWarnings', 'Failed', 'Cancelled')) { $copy['properties']['endTime'] = [datetime]::UtcNow.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture) }
                }
                return $copy
            }
            return $store[$key]
        }.GetNewClosure()
        $mock = New-DataRestoreMock -Route @(@{ Pattern = '.'; Reply = $reply })
        [pscustomobject]@{ Mock = $mock; Store = $store; Settings = $settings; Puts = $puts; Posts = $posts; Deletes = $deletes; Counters = $counters; Principal = $principal; RoleGuid = $roleGuid; Context = $Context }
    }

    function Invoke-AksCleanup {
        param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][object[]]$Ref, [switch]$Preview)
        Push-Location -LiteralPath $TestDrive
        try { Invoke-RestoreCleanup -CleanupRefs $Ref -Context $Context -Confirm:$false -WhatIf:$Preview }
        finally { Pop-Location }
    }

    function Get-TagRead {
        param([Parameter(Mandatory)][pscustomobject]$World)
        @(Get-DataRestoreCallLog -Mock $World.Mock -Method GET -PathLike '/providers/Microsoft.Resources/tags/default')
    }

    # One line that says what the executor reported, for the -Because of an assertion that fails.
    function Get-CleanupSummary {
        param([AllowNull()][object]$Result)
        if ($null -eq $Result) { return 'no result' }
        $parts = foreach ($list in 'removed', 'skipped', 'failed', 'wouldRemove') {
            $member = $Result.PSObject.Properties[$list]
            if ($null -eq $member) { continue }
            foreach ($entry in @($member.Value)) {
                $reason = $entry.PSObject.Properties['reason']
                $detail = $entry.PSObject.Properties['detail']
                '{0}:{1}:{2}:{3}' -f $list, $entry.kind, $(if ($reason) { $reason.Value } else { '' }), $(if ($detail) { $detail.Value } else { '' })
            }
        }
        @($parts) -join '; '
    }

    # The calls that the fake saw, one short text each, for the -Because of an assertion that fails.
    function Get-CallSummary {
        param([Parameter(Mandatory)][pscustomobject]$World)
        $calls = foreach ($call in @(Get-DataRestoreCallLog -Mock $World.Mock)) {
            $path = ([string]$call.Path) -replace '^https://management\.azure\.com', ''
            '{0} {1}' -f $call.Method, ($path -replace '^/subscriptions/[^/]+', '')
        }
        @($calls) -join ' | '
    }

    # One run of the provider: a context and a world that agree, with the options of a healthy run unless a test changes them (a $null value takes an option away). Unless a test
    # says what the roles are, the identity of the new cluster (the user-assigned one, or the system-assigned one without options.clusterIdentityId) holds Contributor on the twin group.
    function New-AksRun {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds a fake in memory.')]
        param([hashtable]$Option = @{}, [hashtable]$Setting = @{}, [string]$Region = 'westus', [object]$At = $null, [string]$VnetId = '', [switch]$SeedCluster)
        $options = @{ sourceResourceId = $script:InstanceId; nodeSubnetId = $script:NodeSubnet; clusterIdentityId = $script:IdentityId; pollSeconds = 0 }
        foreach ($name in @($Option.Keys)) { if ($null -eq $Option[$name]) { $options.Remove($name) } else { $options[$name] = $Option[$name] } }
        $settings = @{}
        foreach ($name in @($Setting.Keys)) { $settings[$name] = $Setting[$name] }
        if (-not $settings.ContainsKey('Assignments')) { $settings['Assignments'] = @(Get-ContributorSeed -For $(if ($options.ContainsKey('clusterIdentityId')) { 'cluster-identity' } else { 'cluster-system' })) }
        $context = New-Context -Region $Region -Option $options -At $At -VnetId $VnetId
        $world = New-AksWorld -Context $context -Setting $settings -SeedCluster:$SeedCluster
        [pscustomobject]@{ Context = $context; World = $world; Option = $options }
    }

    # Runs the provider script as the executor does (the script, a context, the options) and keeps what it returned and what it threw.
    function Invoke-AksProvider {
        param([Parameter(Mandatory)][pscustomobject]$Run, [switch]$Preflight, [switch]$Preview, [string]$StagingResidue = '')
        $arguments = @{ Context = $Run.Context; Options = $Run.Option }
        if ($Preflight) { $arguments['Preflight'] = $true }
        if ($Preview) { $arguments['WhatIf'] = $true }
        if ($StagingResidue -ne '') { $arguments['StagingResidueOverride'] = $StagingResidue }
        $output = @()
        $failure = $null
        Push-Location -LiteralPath $TestDrive
        try { $output = @(& $script:ProviderPath @arguments) }
        catch { $failure = $_ }
        finally { Pop-Location }
        [pscustomobject]@{ Output = $output; Error = $failure; Result = $(if ($output.Count -eq 1) { $output[0] } else { $null }) }
    }

    function Get-AksCheck {
        param([Parameter(Mandatory)][AllowNull()][object]$Answer, [Parameter(Mandatory)][string]$Id)
        if ($null -eq $Answer) { return $null }
        @($Answer.checks | Where-Object { $_.id -ceq $Id })[0]
    }

    function Get-WriteCall {
        param([Parameter(Mandatory)][pscustomobject]$World)
        @(Get-DataRestoreCallLog -Mock $World.Mock | Where-Object { $_.Method -cne 'GET' })
    }

    function Get-CheckSummary {
        param([AllowNull()][object]$Answer)
        if ($null -eq $Answer) { return 'no answer' }
        (@($Answer.checks | ForEach-Object { '{0}:{1}:{2}' -f $_.id, $_.state, $_.reason }) -join '; ')
    }

    # What a path of a write is, in one word: the words of the order in which the provider creates and removes things.
    function Get-WriteWord {
        param([Parameter(Mandatory)][string]$Path)
        $local = $Path -replace '^https://management\.azure\.com', ''
        if ($local -match '/providers/Microsoft\.Authorization/roleAssignments/') { return 'roleAssignment' }
        if ($local -match '/trustedAccessRoleBindings/') { return 'binding' }
        if ($local -match '/providers/Microsoft\.KubernetesConfiguration/extensions/') { return 'extension' }
        if ($local -match '/blobServices/default/containers/') { return 'container' }
        if ($local -match '/storageAccounts/stg[^/]*\z') { return 'staging' }
        if ($local -match '/storageAccounts/ste[^/]*\z') { return 'extaccount' }
        if ($local -match '/managedClusters/[^/]+\z') { return 'cluster' }
        if ($local -match '/restore\z') { return 'restore' }
        'other'
    }

    function Get-WriteSummary {
        param([Parameter(Mandatory)][pscustomobject]$World)
        @(Get-WriteCall -World $World | ForEach-Object { '{0} {1}' -f $_.Method, (Get-WriteWord -Path $_.Path) })
    }

    function Get-PutOf {
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Word)
        @($World.Puts | Where-Object { (Get-WriteWord -Path $_.Path) -ceq $Word })
    }

    # The role assignments that the run made, read from the PUT calls of the fake: the scope, the role definition GUID and the principal.
    function Get-RoleGrant {
        param([Parameter(Mandatory)][pscustomobject]$World)
        $grants = foreach ($put in @($World.Puts | Where-Object { $_.Path -match '/providers/Microsoft\.Authorization/roleAssignments/' })) {
            $properties = $put.Body['properties']
            $definition = [string]$properties['roleDefinitionId']
            [pscustomobject]@{ Scope = ($put.Path -replace '/providers/Microsoft\.Authorization/roleAssignments/.*\z', ''); Role = $definition.Substring($definition.LastIndexOf('/') + 1); Principal = [string]$properties['principalId'] }
        }
        @($grants)
    }

    function Get-ContributorSeed {
        param([ValidateSet('cluster-system', 'cluster-identity', 'vault')][string]$For = 'cluster-identity', [string]$Scope = '')
        $principal = switch ($For) { 'cluster-system' { New-TestGuid 2 } 'cluster-identity' { New-TestGuid 4 } 'vault' { New-TestGuid 1 } }
        $at = $(if ($Scope -ne '') { $Scope } else { "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg" })
        @{ Scope = $at; PrincipalId = $principal; Role = 'Contributor' }
    }

    # One call as an entry of callset.json, in the style of the RBAC action map: a leading *, the literal segments from the first /providers/ on, a * for each variable
    # segment (the name of the fixed child 'default' stays), no api-version, no query and no host. A resource group is */resourceGroups/*.
    function ConvertTo-CallPattern {
        param([Parameter(Mandatory)][string]$Path)
        $local = (($Path -replace '^https://management\.azure\.com(?=/)', '') -split '\?')[0]
        $segments = @($local.Split('/') | Where-Object { $_.Length -gt 0 })
        $first = -1
        for ($index = 0; $index -lt $segments.Count; $index++) { if ($segments[$index] -ieq 'providers') { $first = $index; break } }
        if ($first -lt 0) {
            if ($segments.Count -eq 4 -and $segments[0] -ieq 'subscriptions' -and $segments[2] -ieq 'resourceGroups') { return '*/resourceGroups/*' }
            throw "The path is neither a resource group nor a path with a providers segment: $local"
        }
        $pattern = '*/providers/' + $segments[$first + 1]
        $index = $first + 2
        while ($index -lt $segments.Count) {
            if ($segments[$index] -ieq 'providers' -and ($index + 1) -lt $segments.Count) {
                $pattern += '/providers/' + $segments[$index + 1]
                $index += 2
                continue
            }
            $pattern += '/' + $segments[$index]
            if (($index + 1) -lt $segments.Count) { $pattern += $(if ($segments[$index + 1] -ceq 'default') { '/default' } else { '/*' }) }
            $index += 2
        }
        $pattern
    }

    # The distinct calls of a list as entries {method, pathPattern}: each pair once, in the order of its first call. Read the result by plain assignment.
    function Get-CallPatternList {
        param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Call)
        $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($entry in $Call) {
            $pattern = ConvertTo-CallPattern -Path ([string]$entry.Path)
            if ($seen.Add(('{0} {1}' -f $entry.Method, $pattern))) { $list.Add([ordered]@{ method = [string]$entry.Method; pathPattern = $pattern }) }
        }
        , $list.ToArray()
    }

    # One healthy run of the operational tier and the end-of-drill cleanup of what it leaves in cleanupRefs (the account of the extension and the cluster), as the two sections of the call set.
    function Get-AksCallSetRun {
        $run = New-AksRun
        $answer = Invoke-AksProvider -Run $run
        $afterRun = @(Get-DataRestoreCallLog -Mock $run.World.Mock).Count
        $cleanup = Invoke-AksCleanup -Context $run.Context -Ref @($answer.Result.cleanupRefs)
        $all = @(Get-DataRestoreCallLog -Mock $run.World.Mock)
        $restoreCall = @($all | Select-Object -First $afterRun)
        $cleanupCall = @($all | Select-Object -Skip $afterRun)
        $restore = Get-CallPatternList -Call $restoreCall
        $cleaned = Get-CallPatternList -Call $cleanupCall
        [pscustomobject]@{ Run = $run; Answer = $answer; Cleanup = $cleanup; Restore = @($restore); CleanupPattern = @($cleaned) }
    }

    # The conversion of the stage-module framework is the judge of a result: it checks the restore-provider-result schema and says the member that fails. Returns the stage result.
    function Assert-ResultAccepted {
        param([Parameter(Mandatory)][AllowNull()][object]$Result)
        $stage = $null
        $problem = $null
        try { $stage = ConvertTo-RestoreModuleResult -Result $Result }
        catch { $problem = $_ }
        $why = $(if ($null -ne $problem) { 'the conversion refused the result: {0} {1}' -f $problem.FullyQualifiedErrorId, $problem.Exception.Message } else { '' })
        $problem | Should -BeNullOrEmpty -Because $why
        $stage
    }
}

AfterAll {
    Restore-DataRestoreExitCodeState -State $script:ExitCodeBefore
    Exit-OfflineEnvironment -State $script:NoAzure
    Remove-DataRestoreModuleSince -State $script:ModuleState
}

Describe 'the aks-cluster handler, through the real Invoke-RestoreCleanup' {

    BeforeEach {
        Mock Start-Sleep -ModuleName RestoreProvider { }
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
    }

    Context 'the file' {

        It 'is one file of function definitions only: the two functions of the kind and one helper that reads, no other top-level statement' {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:HandlerPath, [ref]$null, [ref]$null)
            $statements = @($tree.EndBlock.Statements)
            $statements.Count | Should -BeGreaterThan 0
            foreach ($statement in $statements) { $statement | Should -BeOfType ([System.Management.Automation.Language.FunctionDefinitionAst]) }
            (@($statements | ForEach-Object { $_.Name } | Sort-Object) -join ',') | Should -BeExactly 'Read-AksCleanupResource,Remove-AksClusterResource,Test-AksClusterProvenance'
            $null -eq $tree.ParamBlock | Should -BeTrue
            @($tree.UsingStatements).Count | Should -Be 0
        }

        It 'is ASCII text' {
            $bytes = [System.IO.File]::ReadAllBytes($script:HandlerPath)
            @($bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0
        }

        It 'imports the shared module in the body of each of its two functions, with no -Force and no -Global' {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:HandlerPath, [ref]$null, [ref]$null)
            foreach ($name in 'Remove-AksClusterResource', 'Test-AksClusterProvenance') {
                $function = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $name }, $true))[0]
                $imports = @($function.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Import-Module' }, $true) | Where-Object { $_.Extent.Text -match 'DataServiceRestore\.Common\.psm1' })
                $imports.Count | Should -Be 1 -Because "$name imports the shared module once"
                $imports[0].Extent.Text | Should -Not -Match '(?i)-Force|-Global'
                $imports[0].Extent.Text | Should -Match "Join-Path \`$PSScriptRoot '\.\.' '\.\.' '\.\.' 'lib' 'DataServiceRestore\.Common\.psm1'"
            }
        }

        It 'holds no string constant equal to DELETE in any letter case, no Remove-Az command, no loop, no wait and no api-version literal' {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:HandlerPath, [ref]$null, [ref]$null)
            $words = @($tree.FindAll({ param($node) ($node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) -and $node.Value.Trim() -ieq 'DELETE' }, $true))
            $words.Count | Should -Be 0
            $commands = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
            @($commands | Where-Object { $_ -like 'Remove-Az*' -or $_ -in @('az', 'Start-Sleep', 'Wait-Job', 'Wait-Process') }).Count | Should -Be 0
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.LoopStatementAst] }, $true)).Count | Should -Be 0
            $versions = @($tree.FindAll({ param($node) ($node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) -and $node.Value -match '\d{4}-\d{2}-\d{2}' }, $true))
            $versions.Count | Should -Be 0
        }

        It 'throws only fixed messages: no thrown message is an expandable string or a format, so a failure names no id and no group' {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:HandlerPath, [ref]$null, [ref]$null)
            $throws = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.ThrowStatementAst] }, $true))
            $throws.Count | Should -BeGreaterThan 0
            foreach ($statement in $throws) {
                $strings = @($statement.FindAll({ param($node) $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] -or ($node -is [System.Management.Automation.Language.BinaryExpressionAst] -and $node.Operator -eq [System.Management.Automation.Language.TokenKind]::Format) }, $true))
                $strings.Count | Should -Be 0 -Because "the throw at line $($statement.Extent.StartLineNumber) holds a variable or a format"
            }
        }

        It 'uses the api-version of the ContainerService family: the one of the key deleteSurface of the recorded manifest of the live reads, which is not the Data Protection version' {
            if (Skip-WhenNoRecording -Path $script:OutcomePath) { return }
            $outcome = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:OutcomePath)) -AsHashtable
            $entry = @($outcome['providers']['aks-backup-restore']['deleteSurface'] | Where-Object { $_['kind'] -ceq 'aks-cluster' })
            $entry.Count | Should -Be 1
            (Get-DataRestoreApiVersion -Service 'aks-cluster') | Should -BeExactly ([string]$entry[0]['apiVersion'])
            (Get-DataRestoreApiVersion -Service 'aks-cluster') | Should -Not -BeExactly (Get-DataRestoreApiVersion -Service 'aks-backup-restore')
        }
    }

    Context 'a removal (synthetic cluster and node resource group)' {

        It 'removes a cluster of this run: the proof, the node resource group read before the delete, one DELETE at the ContainerService version, then a plain read of the cluster and of the node group' {
            $context = New-Context
            $world = New-AksWorld -Context $context -SeedCluster
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef)
            $result.removed.Count | Should -Be 1 -Because ((Get-CleanupSummary -Result $result) + ' calls: ' + (Get-CallSummary -World $world))
            $result.failed.Count | Should -Be 0 -Because (Get-CleanupSummary -Result $result)
            $result.removed[0].kind | Should -BeExactly 'aks-cluster'
            $result.removed[0].reason | Should -BeExactly 'deleted'
            $deletes = @($world.Deletes)
            $deletes.Count | Should -Be 1
            $deletes[0].Path | Should -BeExactly $script:ClusterId
            $deletes[0].ApiVersion | Should -BeExactly (Get-DataRestoreApiVersion -Service 'aks-cluster')
            $clusterReads = @(Get-DataRestoreCallLog -Mock $world.Mock -Method GET | Where-Object { (Get-LocalPath -Call $_) -ceq $script:ClusterId })
            $clusterReads.Count | Should -BeGreaterThan 2
            $clusterReads[0].Index | Should -BeLessThan $deletes[0].Index -Because 'the node resource group is read before the delete'
            $clusterReads[0].ApiVersion | Should -BeExactly (Get-DataRestoreApiVersion -Service 'aks-cluster')
            $groupReads = @(Get-DataRestoreCallLog -Mock $world.Mock -Method GET | Where-Object { (Get-LocalPath -Call $_) -ceq "/subscriptions/$script:Sub/resourceGroups/$script:NodeGroup" })
            $groupReads.Count | Should -Be 1
            $groupReads[0].Index | Should -BeGreaterThan $deletes[0].Index -Because 'the node resource group is read back after the delete completed'
            $groupReads[0].ApiVersion | Should -BeExactly (Get-DataRestoreApiVersion -Service 'resources')
            $clusterReads[-1].Index | Should -BeLessThan $groupReads[0].Index
            $store = $world.Store
            $store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeFalse
            $store.ContainsKey("/subscriptions/$script:Sub/resourcegroups/$($script:NodeGroup.ToLowerInvariant())") | Should -BeFalse
            @(Get-DataRestoreCallLog -Mock $world.Mock | Where-Object { $_.Method -cne 'GET' -and $_.Method -cne 'DELETE' }).Count | Should -Be 0
        }

        It 'reads the tags exactly twice for one removal, once for the executor and once inside the delete wrapper: the handler reads none of its own' {
            $context = New-Context
            $world = New-AksWorld -Context $context -SeedCluster
            [void](Invoke-AksCleanup -Context $context -Ref @(New-AksRef))
            @(Get-TagRead -World $world).Count | Should -Be 2
        }

        It 'sends exactly one DELETE and it lies in the twin group' {
            $context = New-Context
            $world = New-AksWorld -Context $context -SeedCluster
            [void](Invoke-AksCleanup -Context $context -Ref @(New-AksRef))
            $world.Deletes.Count | Should -Be 1
            Assert-OnlyTwinWrites -Mock $world.Mock -Context $context
        }

        It 'answers skipped when the cluster read before the delete is a 404, and sends no DELETE' {
            $context = New-Context
            $world = New-AksWorld -Context $context -SeedCluster -Setting @{ ClusterGetNotFound = $true }
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef)
            $result.skipped.Count | Should -Be 1 -Because (Get-CleanupSummary -Result $result)
            $result.skipped[0].reason | Should -BeExactly 'not-found'
            $result.removed.Count | Should -Be 0
            $result.failed.Count | Should -Be 0
            $world.Deletes.Count | Should -Be 0
        }

        It 'answers skipped for a cluster that the tags API does not know (the executor never calls Remove-)' {
            $context = New-Context
            $world = New-AksWorld -Context $context
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef)
            $result.skipped.Count | Should -Be 1
            $result.skipped[0].reason | Should -BeExactly 'not-found'
            $world.Deletes.Count | Should -Be 0
        }

        It 'reports a node resource group that still exists after the delete as failed (handler-error) and never as removed' {
            $context = New-Context
            $world = New-AksWorld -Context $context -SeedCluster -Setting @{ KeepNodeGroup = $true }
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef)
            $result.removed.Count | Should -Be 0
            $result.failed.Count | Should -Be 1
            $result.failed[0].reason | Should -BeExactly 'handler-error'
            $world.Deletes.Count | Should -Be 1
        }

        It 'reports a cluster that the read after its delete finds again as failed (handler-error), and never reads the node resource group' {
            $context = New-Context
            $world = New-AksWorld -Context $context -SeedCluster -Setting @{ FlapAfterDelete = $true }
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef)
            $result.removed.Count | Should -Be 0 -Because (Get-CleanupSummary -Result $result)
            $result.failed.Count | Should -Be 1
            $result.failed[0].reason | Should -BeExactly 'handler-error'
            $world.Deletes.Count | Should -Be 1
            @(Get-DataRestoreCallLog -Mock $world.Mock -Method GET | Where-Object { (Get-LocalPath -Call $_) -ceq "/subscriptions/$script:Sub/resourceGroups/$script:NodeGroup" }).Count | Should -Be 0
        }

        It 'fails before any delete when the cluster document names no node resource group, because the read-back could not be made' {
            $context = New-Context
            $world = New-AksWorld -Context $context -SeedCluster
            [void]$world.Store[$script:ClusterId.ToLowerInvariant()]['properties'].Remove('nodeResourceGroup')
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef)
            $result.removed.Count | Should -Be 0
            $result.failed.Count | Should -Be 1
            $result.failed[0].reason | Should -BeExactly 'handler-error'
            $world.Deletes.Count | Should -Be 0
        }

        It 'fails before any delete when the node resource group name is not a plain group name' {
            $context = New-Context
            $world = New-AksWorld -Context $context -SeedCluster
            $world.Store[$script:ClusterId.ToLowerInvariant()]['properties']['nodeResourceGroup'] = 'MC_x/../y'
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef)
            $result.failed.Count | Should -Be 1
            $world.Deletes.Count | Should -Be 0
        }

        It 'makes a second pass over a removed cluster all skipped, with no second DELETE' {
            $context = New-Context
            $world = New-AksWorld -Context $context -SeedCluster
            [void](Invoke-AksCleanup -Context $context -Ref @(New-AksRef))
            $second = Invoke-AksCleanup -Context $context -Ref @(New-AksRef)
            $second.removed.Count | Should -Be 0 -Because (Get-CleanupSummary -Result $second)
            $second.failed.Count | Should -Be 0 -Because (Get-CleanupSummary -Result $second)
            $second.skipped.Count | Should -Be 1 -Because (Get-CleanupSummary -Result $second)
            $world.Deletes.Count | Should -Be 1
        }

        It 'lists a proven cluster in wouldRemove under -WhatIf and sends no DELETE and no read of the cluster itself' {
            $context = New-Context
            $world = New-AksWorld -Context $context -SeedCluster
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef) -Preview
            $result.wouldRemove.Count | Should -Be 1
            $result.removed.Count | Should -Be 0
            $world.Deletes.Count | Should -Be 0
            @(Get-DataRestoreCallLog -Mock $world.Mock -Method GET | Where-Object { (Get-LocalPath -Call $_) -ceq $script:ClusterId }).Count | Should -Be 0
            $world.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeTrue
        }
    }

    Context 'what it refuses: the entry is failed, and nothing is deleted and no node resource group is read' {

        It 'refuses <Name>' -ForEach @(
            @{ Name = 'a cluster with no run tag'; Tag = @{ other = 'x' }; Reason = 'not-proven' }
            @{ Name = 'a cluster that carries the run tag of another run'; Tag = @{ drillId = 'dr-20261107-ffffffff' }; Reason = 'not-proven' }
        ) {
            $context = New-Context
            $world = New-AksWorld -Context $context -SeedCluster -SeedTag $Tag
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef)
            $result.failed.Count | Should -Be 1
            $result.failed[0].reason | Should -BeExactly $Reason
            $result.removed.Count | Should -Be 0
            $world.Deletes.Count | Should -Be 0
            @(Get-DataRestoreCallLog -Mock $world.Mock -Method GET | Where-Object { (Get-LocalPath -Call $_) -ceq "/subscriptions/$script:Sub/resourceGroups/$script:NodeGroup" }).Count | Should -Be 0
        }

        It 'refuses the source cluster of <Name> (synthetic ids outside the twin group): not proven, and not even its tags are read' -ForEach @(
            @{ Name = 'the production group'; Group = 'rg-prod-app'; Detail = 'source-protected' }
            @{ Name = 'another group of the twin subscription'; Group = 'rg-aks-src'; Detail = 'outside-twin-group' }
        ) {
            $context = New-Context
            $world = New-AksWorld -Context $context
            $id = "/subscriptions/$script:Sub/resourceGroups/$Group/providers/Microsoft.ContainerService/managedClusters/aks-src"
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef -ResourceId $id)
            $result.failed.Count | Should -Be 1
            $result.failed[0].reason | Should -BeExactly 'not-proven'
            $result.failed[0].detail | Should -BeExactly $Detail
            $world.Deletes.Count | Should -Be 0
            @(Get-TagRead -World $world).Count | Should -Be 0
        }

        It 'refuses the id of the twin resource group itself (a group-level id) and sends nothing that writes' {
            $context = New-Context
            $world = New-AksWorld -Context $context
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef -ResourceId "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg")
            $result.failed.Count | Should -Be 1
            $result.failed[0].reason | Should -BeExactly 'not-proven'
            $result.failed[0].detail | Should -BeExactly 'group-level'
            $world.Deletes.Count | Should -Be 0
        }

        It 'refuses a ref of the kind aks-cluster whose id is a storage account of the twin: the type is not the kind, and nothing is deleted' {
            $context = New-Context
            $world = New-AksWorld -Context $context
            $store = $world.Store
            $store[$script:StagingId.ToLowerInvariant()] = @{ id = $script:StagingId; name = $script:StagingName; tags = (Get-ForgeRunTag -RunId $script:Run -TtlMinutes 480); properties = @{} }
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef -ResourceId $script:StagingId)
            $result.failed.Count | Should -Be 1
            $result.removed.Count | Should -Be 0
            $world.Deletes.Count | Should -Be 0
        }

        It 'refuses <Name> before its first read when Remove-AksClusterResource is called directly, which the executor never does for an unproven ref: the guard of the handler itself' -ForEach @(
            @{ Name = 'a cluster of the production group'; Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-prod-app/providers/Microsoft.ContainerService/managedClusters/aks-src" }
            @{ Name = 'a cluster of another group of the twin subscription'; Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-aks-src/providers/Microsoft.ContainerService/managedClusters/aks-src" }
            @{ Name = 'the twin resource group itself'; Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d" }
        ) {
            $context = New-Context
            $world = New-AksWorld -Context $context
            $call = { param($Path, $Ref, $Context) . $Path; Remove-AksClusterResource -Ref $Ref -Context $Context -Confirm:$false }
            $failure = Get-Failure -Script { & $call $script:HandlerPath (New-AksRef -ResourceId $Id) $context }
            $null -ne $failure | Should -BeTrue -Because 'the call must be refused'
            $failure.FullyQualifiedErrorId | Should -BeExactly 'DataRestoreWriteRefused'
            @(Get-DataRestoreCallLog -Mock $world.Mock).Count | Should -Be 0 -Because (Get-CallSummary -World $world)
        }

        It 'asks ShouldProcess itself when it is called directly: under -WhatIf it reads nothing and deletes nothing, and answers nothing' {
            $context = New-Context
            $world = New-AksWorld -Context $context -SeedCluster
            $call = { param($Path, $Ref, $Context) . $Path; Remove-AksClusterResource -Ref $Ref -Context $Context -WhatIf }
            $answer = & $call $script:HandlerPath (New-AksRef) $context
            $null -eq $answer | Should -BeTrue
            @(Get-DataRestoreCallLog -Mock $world.Mock).Count | Should -Be 0 -Because (Get-CallSummary -World $world)
            $world.Deletes.Count | Should -Be 0
        }
    }

    Context 'the storage-account handler of the stage-module framework that the two accounts of this provider rely on (nothing is copied here)' {

        It 'resolves the kind storage-account to the handler file of the stage-module framework, proves an account by its run tag and removes it through the one delete call' {
            Test-Path -LiteralPath (Join-Path $script:RestoreFolder 'cleanup' 'storage-account.ps1') -PathType Leaf | Should -BeTrue
            $context = New-Context
            $world = New-AksWorld -Context $context
            $store = $world.Store
            $store[$script:StagingId.ToLowerInvariant()] = @{ id = $script:StagingId; name = $script:StagingName; tags = (Get-ForgeRunTag -RunId $script:Run -TtlMinutes 480); properties = @{} }
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef -Kind 'storage-account' -ResourceId $script:StagingId)
            $result.failed.Count | Should -Be 0 -Because (Get-CleanupSummary -Result $result)
            $result.removed.Count | Should -Be 1 -Because (Get-CleanupSummary -Result $result)
            $result.removed[0].kind | Should -BeExactly 'storage-account'
            $world.Deletes.Count | Should -Be 1
            $world.Deletes[0].Path | Should -BeExactly $script:StagingId
        }

        It 'refuses an account that carries the tag of another run: failed, and no DELETE' {
            $context = New-Context
            $world = New-AksWorld -Context $context
            $store = $world.Store
            $store[$script:StagingId.ToLowerInvariant()] = @{ id = $script:StagingId; name = $script:StagingName; tags = @{ drillId = 'dr-20261107-ffffffff' }; properties = @{} }
            $result = Invoke-AksCleanup -Context $context -Ref @(New-AksRef -Kind 'storage-account' -ResourceId $script:StagingId)
            $result.failed.Count | Should -Be 1
            $result.failed[0].reason | Should -BeExactly 'not-proven'
            $world.Deletes.Count | Should -Be 0
        }
    }
}

Describe 'the provider aks-backup-restore: the plan and the pre-flight (synthetic world, built from the REST reference and Microsoft Learn: nothing here is validated against Azure)' {

    BeforeEach {
        Mock Start-Sleep -ModuleName RestoreProvider { }
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
        Mock Start-Sleep -ModuleName RestoreRole { }
    }

    Context 'a healthy synthetic world' {

        It 'answers one check for each prerequisite of the descriptor, in one order, all passing, and sends nothing but reads' {
            $run = New-AksRun
            $answer = Invoke-AksProvider -Run $run -Preflight
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            @($answer.Output).Count | Should -Be 1
            ((@($answer.Result.checks | ForEach-Object { $_.id })) -join ',') | Should -BeExactly 'customer-config,retention,region,target-group,target-vnet,quota,private-endpoint,private-dns,csr-constraint,role'
            @($answer.Result.checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0 -Because (Get-CheckSummary -Answer $answer.Result)
            @($answer.Result.checks | Where-Object { $null -ne $_.reason }).Count | Should -Be 0
            @(Get-WriteCall -World $run.World).Count | Should -Be 0
        }

        It 'makes no Resource Graph query of its own, reads no extension type and registers no namespace' {
            $run = New-AksRun
            [void](Invoke-AksProvider -Run $run -Preflight)
            $calls = @(Get-DataRestoreCallLog -Mock $run.World.Mock)
            $calls.Count | Should -BeGreaterThan 0
            @($calls | Where-Object { $_.Path -match '(?i)ResourceGraph|extensionTypes|/register\z|resourceGroups/[^/]+\z' }).Count | Should -Be 0
            @($run.World.Mock.Violations).Count | Should -Be 0
        }

        It 'reads the source, the vault and the recovery points at the Data Protection version and the twin network at the private-access version, and holds no api-version of its own' {
            $run = New-AksRun
            [void](Invoke-AksProvider -Run $run -Preflight)
            $dataProtection = Get-DataRestoreApiVersion -Service 'aks-backup-restore'
            $instanceRead = @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET | Where-Object { (Get-LocalPath -Call $_) -ceq $script:InstanceId })
            $instanceRead.Count | Should -Be 1
            $instanceRead[0].ApiVersion | Should -BeExactly $dataProtection
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET | Where-Object { (Get-LocalPath -Call $_) -ceq $script:VaultId })[0].ApiVersion | Should -BeExactly $dataProtection
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET -PathLike '/recoveryPoints')[0].ApiVersion | Should -BeExactly $dataProtection
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET | Where-Object { (Get-LocalPath -Call $_) -ceq $script:VnetId })[0].ApiVersion | Should -BeExactly (Get-DataRestoreApiVersion -Service 'private-access')
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET -PathLike '/vmSizes')[0].ApiVersion | Should -BeExactly (Get-DataRestoreApiVersion -Service 'compute')
        }
    }

    Context 'the options and the source (customer-config)' {

        It 'is unavailable(customer-config) and names options.sourceResourceId for <Name>, with no call at all' -ForEach @(
            @{ Name = 'a backup instance that is not named'; Value = $null }
            @{ Name = 'a source that is not a text'; Value = 42 }
            @{ Name = 'a source that is a backup vault and not an instance'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-backup-src/providers/Microsoft.DataProtection/backupVaults/bv-forge-src' }
            @{ Name = 'a source with a query'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-backup-src/providers/Microsoft.DataProtection/backupVaults/bv-forge-src/backupInstances/aks-src-0001?x=1' }
            @{ Name = 'a source with a dot segment'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-backup-src/providers/Microsoft.DataProtection/backupVaults/bv-forge-src/backupInstances/../aks-src-0001' }
            @{ Name = 'a source with a space'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-backup-src/providers/Microsoft.DataProtection/backupVaults/bv-forge-src/backupInstances/aks src' }
            @{ Name = 'a source in the twin group'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.DataProtection/backupVaults/bv-forge-src/backupInstances/aks-src-0001' }
            @{ Name = 'the id of a SQL server'; Value = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-backup-src/providers/Microsoft.Sql/servers/sql-src' }
        ) {
            $run = New-AksRun -Option @{ sourceResourceId = $Value }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'customer-config'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match 'options\.sourceResourceId'
            @($answer.Result.checks).Count | Should -Be 1
            @(Get-DataRestoreCallLog -Mock $run.World.Mock).Count | Should -Be 0
        }

        It 'is unavailable(customer-config) and names the option for <Name>, with no call at all' -ForEach @(
            @{ Name = 'a backup vault id of another vault'; Option = @{ backupVaultId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-backup-src/providers/Microsoft.DataProtection/backupVaults/bv-other' }; Names = 'options.backupVaultId' }
            @{ Name = 'a backup vault id that is not a vault'; Option = @{ backupVaultId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-backup-src/providers/Microsoft.Sql/servers/sql-src' }; Names = 'options.backupVaultId' }
            @{ Name = 'a VM size that is not a text'; Option = @{ nodeVmSize = 42 }; Names = 'options.nodeVmSize' }
            @{ Name = 'includeAzureFiles as the text true'; Option = @{ includeAzureFiles = 'true' }; Names = 'options.includeAzureFiles' }
            @{ Name = 'pollSeconds below 0'; Option = @{ pollSeconds = -1 }; Names = 'options.pollSeconds' }
            @{ Name = 'pollSeconds above 3600'; Option = @{ pollSeconds = 3601 }; Names = 'options.pollSeconds' }
            @{ Name = 'pollSeconds that is text'; Option = @{ pollSeconds = 'x' }; Names = 'options.pollSeconds' }
            @{ Name = 'timeoutMinutes of 0'; Option = @{ timeoutMinutes = 0 }; Names = 'options.timeoutMinutes' }
            @{ Name = 'timeoutMinutes above a day'; Option = @{ timeoutMinutes = 1441 }; Names = 'options.timeoutMinutes' }
            @{ Name = 'timeoutMinutes that is a fraction'; Option = @{ timeoutMinutes = 1.5 }; Names = 'options.timeoutMinutes' }
            @{ Name = 'a cluster identity that is a virtual machine'; Option = @{ clusterIdentityId = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-x/providers/Microsoft.Compute/virtualMachines/vm-x' }; Names = 'options.clusterIdentityId' }
            @{ Name = 'a cluster identity that is a word'; Option = @{ clusterIdentityId = 'system-assigned' }; Names = 'options.clusterIdentityId' }
        ) {
            $run = New-AksRun -Option $Option
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'customer-config'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match ([regex]::Escape($Names))
            @($answer.Result.checks).Count | Should -Be 1
            @(Get-DataRestoreCallLog -Mock $run.World.Mock).Count | Should -Be 0
        }

        It 'accepts a backup vault id that is the vault of the instance, in another letter case, and a user-assigned identity id' {
            $run = New-AksRun -Option @{ backupVaultId = $script:VaultId.ToUpperInvariant() }
            $answer = Invoke-AksProvider -Run $run -Preflight
            (Get-AksCheck -Answer $answer.Result -Id 'customer-config').state | Should -BeExactly 'pass' -Because (Get-CheckSummary -Answer $answer.Result)
        }

        It 'is unavailable(customer-config) and names options.sourceResourceId when the instance does not exist, after one read of it' {
            $run = New-AksRun -Setting @{ InstanceMissing = $true }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'customer-config'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match 'options\.sourceResourceId'
            @($answer.Result.checks).Count | Should -Be 1
            @(Get-DataRestoreCallLog -Mock $run.World.Mock).Count | Should -Be 1
        }

        It 'is unavailable(customer-config) when the read of the instance is refused (a 403), and says the status and the service code but no message' {
            $run = New-AksRun -Setting @{ FailGet = 'backupInstances/aks-src-0001\z' }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'customer-config'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match '403'
            $check.reason | Should -Match 'AuthorizationFailed'
        }

        It 'is unavailable(customer-config) when the instance protects something that is not a cluster' {
            $run = New-AksRun -Setting @{ InstanceDatasourceType = 'Microsoft.Compute/disks' }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'customer-config'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match 'Kubernetes'
        }

        It 'is unavailable(customer-config) when the vault of the instance does not exist' {
            $run = New-AksRun -Setting @{ VaultMissing = $true }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'customer-config'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match 'vault'
        }

        It 'reads Context.Restore.RecoveryPoint.at strictly: <Name> is unavailable(customer-config) naming it' -ForEach @(
            @{ Name = 'a word'; At = 'yesterday' }
            @{ Name = 'a date without a time'; At = '2026-11-05' }
            @{ Name = 'a time without a zone'; At = '2026-11-05T02:00:00' }
            @{ Name = 'a time with a space for the T'; At = '2026-11-05 02:00:00Z' }
            @{ Name = 'a number'; At = 42 }
            @{ Name = 'a date of kind Unspecified'; At = [datetime]'2026-11-05T02:00:00' }
        ) {
            $run = New-AksRun -At $At
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'customer-config'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match 'Context\.Restore\.RecoveryPoint\.at'
        }

        It 'reads Context.Restore.RecoveryPoint.at as <Name> and passes the retention check' -ForEach @(
            @{ Name = 'a UTC time'; At = '2026-11-05T02:00:00Z' }
            @{ Name = 'a time with an offset'; At = '2026-11-05T03:00:00+01:00' }
            @{ Name = 'a time with seven fractional digits'; At = '2026-11-05T02:00:00.1234567Z' }
            @{ Name = 'a date of kind Utc'; At = [datetime]::SpecifyKind([datetime]'2026-11-05T02:00:00', [System.DateTimeKind]::Utc) }
        ) {
            $run = New-AksRun -At $At
            $answer = Invoke-AksProvider -Run $run -Preflight
            (Get-AksCheck -Answer $answer.Result -Id 'customer-config').state | Should -BeExactly 'pass' -Because (Get-CheckSummary -Answer $answer.Result)
            (Get-AksCheck -Answer $answer.Result -Id 'retention').state | Should -BeExactly 'pass' -Because (Get-CheckSummary -Answer $answer.Result)
        }
    }

    Context 'the retention window and the paging of the recovery points' {

        It 'takes a requested time of <At> as <State>, the window being the oldest recovery point to one reading of the UTC clock' -ForEach @(
            @{ At = '2026-11-01T01:59:59Z'; State = 'unavailable'; Words = 'is before the earliest restore point 2026-11-01T02:00:00Z' }
            @{ At = '2026-11-01T02:00:00Z'; State = 'pass'; Words = '' }
            @{ At = '2026-11-08T02:00:00Z'; State = 'pass'; Words = '' }
            @{ At = '2026-10-01T00:00:00Z'; State = 'unavailable'; Words = 'is before the earliest restore point' }
            @{ At = '2999-01-01T00:00:00Z'; State = 'unavailable'; Words = 'is after the latest restore point' }
        ) {
            $run = New-AksRun -At $At
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'retention'
            $check.state | Should -BeExactly $State -Because (Get-CheckSummary -Answer $answer.Result)
            if ($Words -ne '') { $check.reason | Should -Match ([regex]::Escape($Words)) }
        }

        It 'is unavailable(retention) when the instance has no recovery point at all, and says that the window is unknown' {
            $run = New-AksRun -Setting @{ PointsEmpty = $true }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'retention'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match 'unknown'
        }

        It 'follows a next link of the ARM host under the path of the first request, as a uri parameter and not as an ampersand in the url, and reads every page' {
            $run = New-AksRun -Setting @{ PageSize = 2 }
            $answer = Invoke-AksProvider -Run $run -Preflight
            (Get-AksCheck -Answer $answer.Result -Id 'retention').state | Should -BeExactly 'pass' -Because (Get-CheckSummary -Answer $answer.Result)
            $reads = @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET -PathLike '/recoveryPoints')
            $reads.Count | Should -Be 2
            $reads[1].UriParameter.ContainsKey('$skiptoken') | Should -BeTrue
            $reads[1].UriParameter['$skiptoken'] | Should -BeExactly 'page1'
            $reads[1].Path | Should -Not -Match '&|%'
            $reads[1].ApiVersion | Should -BeExactly $reads[0].ApiVersion
        }

        It 'refuses a next link with <Name>: unavailable(retention), after the one read of the first page' -ForEach @(
            @{ Name = 'another host'; Kind = 'other-host' }
            @{ Name = 'another path'; Kind = 'other-path' }
            @{ Name = 'no host at all (a relative link)'; Kind = 'relative' }
            @{ Name = 'the scheme http'; Kind = 'http' }
            @{ Name = 'another api-version'; Kind = 'other-version' }
            @{ Name = 'no api-version'; Kind = 'no-version' }
        ) {
            $run = New-AksRun -Setting @{ PageSize = 2; NextLinkKind = $Kind }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'retention'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match 'recovery points'
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET -PathLike '/recoveryPoints').Count | Should -Be 1
        }

        It 'stops at 20 pages: a list of 28 pages of one item is unavailable(retention) after exactly 20 reads' {
            $run = New-AksRun -Setting @{ PageSize = 1; ExtraPoints = 24 }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'retention'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET -PathLike '/recoveryPoints').Count | Should -Be 20
        }

        It 'stops at 1000 items: a list of <Total> recovery points on one page is <State>' -ForEach @(
            @{ Total = 1000; Extra = 996; State = 'pass' }
            @{ Total = 1001; Extra = 997; State = 'unavailable' }
        ) {
            $run = New-AksRun -Setting @{ ExtraPoints = $Extra }
            $answer = Invoke-AksProvider -Run $run -Preflight
            (Get-AksCheck -Answer $answer.Result -Id 'retention').state | Should -BeExactly $State -Because (Get-CheckSummary -Answer $answer.Result)
        }
    }

    Context 'the region: the operational tier needs the twin in the region of the backups, and the paired region is never accepted' {

        It 'is unavailable(region) with region-mismatch for a twin in <Name>' -ForEach @(
            @{ Name = 'another region'; Region = 'northeurope' }
            @{ Name = 'the paired region of the vault (West US pairs with East US)'; Region = 'eastus' }
        ) {
            $run = New-AksRun -Region $Region
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'region'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -BeExactly 'region-mismatch'
        }

        It 'compares regions as words of one spelling: a vault in <Vault>, a source cluster in <Source> and a twin in <Twin> is <State>' -ForEach @(
            @{ Vault = 'West US'; Source = 'West US'; Twin = 'westus'; State = 'pass' }
            @{ Vault = 'WESTUS'; Source = 'WESTUS'; Twin = 'westus'; State = 'pass' }
            @{ Vault = 'West US 3'; Source = 'West US 3'; Twin = 'westus3'; State = 'pass' }
            @{ Vault = 'West US 3'; Source = 'West US 3'; Twin = 'westus'; State = 'unavailable' }
            @{ Vault = 'westus'; Source = 'West US'; Twin = 'westus'; State = 'pass' }
            @{ Vault = 'West US'; Source = 'westus'; Twin = 'westus'; State = 'pass' }
        ) {
            $run = New-AksRun -Region $Twin -Setting @{ VaultLocation = $Vault; SourceLocation = $Source }
            $answer = Invoke-AksProvider -Run $run -Preflight
            (Get-AksCheck -Answer $answer.Result -Id 'region').state | Should -BeExactly $State -Because (Get-CheckSummary -Answer $answer.Result)
        }

        It 'is unavailable(region) when the cluster that the instance protects lies in another region than its vault' {
            $run = New-AksRun -Setting @{ SourceLocation = 'eastus' }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'region'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -BeExactly 'region-mismatch'
        }

        It 'is unavailable(target-group) when the twin group does not exist' {
            $run = New-AksRun -Setting @{ GroupMissing = $true }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'target-group'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -BeExactly 'group-not-found'
        }
    }

    Context 'the nodes: a subnet of the twin network, a size of the region, and the vCPU quota' {

        It 'is unavailable(target-vnet) when options.nodeSubnetId is not given, and says that the twin has no compute subnet' {
            $run = New-AksRun -Option @{ nodeSubnetId = $null }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'target-vnet'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match 'options\.nodeSubnetId'
            $check.reason | Should -Match 'compute subnet'
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET | Where-Object { (Get-LocalPath -Call $_) -ceq $script:VnetId }).Count | Should -Be 0 -Because 'with no option there is no discovery of a subnet'
        }

        It 'is unavailable(target-vnet) for the subnet <Name>' -ForEach @(
            @{ Name = 'of the private-endpoint kind (its name ends -pe)'; Subnet = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Network/virtualNetworks/vnet-forge-twin/subnets/snet-forge-pe' }
            @{ Name = 'of another virtual network'; Subnet = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Network/virtualNetworks/vnet-other/subnets/snet-forge-nodes' }
            @{ Name = 'that the twin network does not have'; Subnet = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Network/virtualNetworks/vnet-forge-twin/subnets/snet-missing' }
            @{ Name = 'that is the virtual network and not a subnet'; Subnet = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Network/virtualNetworks/vnet-forge-twin' }
            @{ Name = 'with a query'; Subnet = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Network/virtualNetworks/vnet-forge-twin/subnets/snet-forge-nodes?x=1' }
            @{ Name = 'that is not an id'; Subnet = 'snet-forge-nodes' }
            @{ Name = 'that is not a text'; Subnet = 42 }
        ) {
            $run = New-AksRun -Option @{ nodeSubnetId = $Subnet }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'target-vnet'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match 'options\.nodeSubnetId'
        }

        It 'qualifies a subnet by its exact id without regard to letter case, and does not test a delegation' {
            $run = New-AksRun -Option @{ nodeSubnetId = $script:NodeSubnet.ToUpperInvariant() } -Setting @{ VnetDelegated = $true }
            $answer = Invoke-AksProvider -Run $run -Preflight
            (Get-AksCheck -Answer $answer.Result -Id 'target-vnet').state | Should -BeExactly 'pass' -Because (Get-CheckSummary -Answer $answer.Result)
        }

        It 'is unavailable(target-vnet) when the twin network lies in another region than the twin, or does not exist' -ForEach @(
            @{ Name = 'another region'; Setting = @{ VnetLocation = 'eastus' } }
            @{ Name = 'no network'; Setting = @{ VnetMissing = $true } }
        ) {
            $run = New-AksRun -Setting $Setting
            $answer = Invoke-AksProvider -Run $run -Preflight
            (Get-AksCheck -Answer $answer.Result -Id 'target-vnet').state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
        }

        It 'is unavailable(target-vnet) with the reason of the stage-module framework when the context holds no twin network: a network outside the twin group is never taken into a context, whatever subnet the option names' {
            Mock Get-TwinVnetList -ModuleName StageOrchestrator { [pscustomobject]@{ value = @() } }
            $outside = "/subscriptions/$script:Sub/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/vnet-forge-twin"
            $run = New-AksRun -VnetId $outside -Option @{ nodeSubnetId = "$outside/subnets/snet-forge-nodes" }
            $run.Context.Twin.VnetId | Should -BeNullOrEmpty
            Should -Invoke Get-TwinVnetList -ModuleName StageOrchestrator -Exactly 1 -Scope It
            Should -Invoke Get-TwinVnetList -ModuleName StageOrchestrator -Exactly 1 -Scope It -ParameterFilter { $SubscriptionId -ceq $script:Sub -and $ResourceGroup -ceq $script:TwinRg }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'target-vnet'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -BeExactly 'twin-network-unknown'
        }

        It 'checks the vCPU quota at the boundary: the default size is <Cores> cores, a limit of <Limit> with <Current> in use is <State>' -ForEach @(
            @{ Cores = 2; Limit = 2; Current = 0; State = 'pass' }
            @{ Cores = 2; Limit = 2; Current = 1; State = 'unavailable' }
            @{ Cores = 2; Limit = 1; Current = 0; State = 'unavailable' }
            @{ Cores = 2; Limit = 3; Current = 1; State = 'pass' }
        ) {
            $run = New-AksRun -Setting @{ CoresLimit = $Limit; CoresCurrent = $Current }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'quota'
            $check.state | Should -BeExactly $State -Because (Get-CheckSummary -Answer $answer.Result)
            if ($State -ceq 'unavailable') { $check.reason | Should -BeExactly 'quota-insufficient-cores' }
        }

        It 'takes the cores of options.nodeVmSize from the sizes of the region: the size with 4 cores needs a limit of 4' -ForEach @(
            @{ Limit = 4; State = 'pass' }
            @{ Limit = 3; State = 'unavailable' }
        ) {
            $run = New-AksRun -Option @{ nodeVmSize = 'Standard_D4s_v5' } -Setting @{ CoresLimit = $Limit }
            $answer = Invoke-AksProvider -Run $run -Preflight
            (Get-AksCheck -Answer $answer.Result -Id 'quota').state | Should -BeExactly $State -Because (Get-CheckSummary -Answer $answer.Result)
        }

        It 'is unavailable(quota) and names options.nodeVmSize for a size that the region does not list' {
            $run = New-AksRun -Option @{ nodeVmSize = 'Standard_Nothing_v9' }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'quota'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match 'options\.nodeVmSize'
        }

        It 'is unavailable(quota) when the sizes of the region cannot be read, and never guesses a number of cores' {
            $run = New-AksRun -Setting @{ VmSizes = $false }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'quota'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match 'sizes'
        }
    }

    Context 'the vault: private access and the Azure Files rule' {

        It 'passes private-endpoint and private-dns for a vault that allows public access, and for a vault that does not say (unverified: the member)' -ForEach @(
            @{ Name = 'public access enabled'; Setting = @{ VaultPublicAccess = 'Enabled' } }
            @{ Name = 'no publicNetworkAccess member'; Setting = @{ VaultPublicAccessAbsent = $true } }
        ) {
            $run = New-AksRun -Setting $Setting
            $answer = Invoke-AksProvider -Run $run -Preflight
            (Get-AksCheck -Answer $answer.Result -Id 'private-endpoint').state | Should -BeExactly 'pass' -Because (Get-CheckSummary -Answer $answer.Result)
            (Get-AksCheck -Answer $answer.Result -Id 'private-dns').state | Should -BeExactly 'pass'
        }

        It 'is unavailable(private-endpoint) for a vault that denies public access and has <Name>' -ForEach @(
            @{ Name = 'no private endpoint'; Connections = @(); Reason = 'no-private-endpoint' }
            @{ Name = 'a pending private endpoint only'; Connections = @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'Pending' } } }); Reason = 'private-endpoint-not-approved' }
        ) {
            $run = New-AksRun -Setting @{ VaultPublicAccess = 'Disabled'; VaultConnections = $Connections }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'private-endpoint'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -BeExactly $Reason
        }

        It 'is unavailable(private-dns) with the reason private-dns-not-evaluated for a vault that denies public access behind an approved endpoint, because no zone of a Backup vault can be resolved by this provider (the rule of the azure-backup-restore providers; a gap of the stage-module framework pre-flight)' {
            $run = New-AksRun -Setting @{ VaultPublicAccess = 'Disabled'; VaultConnections = @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'Approved' } } }) }
            $answer = Invoke-AksProvider -Run $run -Preflight
            (Get-AksCheck -Answer $answer.Result -Id 'private-endpoint').state | Should -BeExactly 'pass' -Because (Get-CheckSummary -Answer $answer.Result)
            $dns = Get-AksCheck -Answer $answer.Result -Id 'private-dns'
            $dns.state | Should -BeExactly 'unavailable'
            $dns.reason | Should -BeExactly 'private-dns-not-evaluated'
        }

        It 'fails closed with the reason vault-network-unreadable on both checks for the value <Name> of publicNetworkAccess, which is neither Enabled nor Disabled, with or without an approved endpoint (the rule of the azure-backup-restore providers)' -ForEach @(
            @{ Name = 'SecuredByPerimeter'; Value = 'SecuredByPerimeter' }
            @{ Name = 'enabled in lower case'; Value = 'enabled' }
            @{ Name = 'DISABLED in capitals'; Value = 'DISABLED' }
            @{ Name = 'an empty text'; Value = '' }
            @{ Name = 'a number'; Value = 1 }
        ) {
            foreach ($connections in @($null, @(@{ properties = @{ privateLinkServiceConnectionState = @{ status = 'Approved' } } }))) {
                $run = New-AksRun -Setting @{ VaultPublicAccess = $Value; VaultConnections = $connections }
                $answer = Invoke-AksProvider -Run $run -Preflight
                $check = Get-AksCheck -Answer $answer.Result -Id 'private-endpoint'
                $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
                $check.reason | Should -BeExactly 'vault-network-unreadable'
                $dns = Get-AksCheck -Answer $answer.Result -Id 'private-dns'
                $dns.state | Should -BeExactly 'unavailable'
                $dns.reason | Should -BeExactly 'vault-network-unreadable'
            }
        }

        It 'states the Azure Files rule as one sentence in the pre-flight reason when the twin lies in another subscription than the source cluster and options.includeAzureFiles is true (the default)' {
            $other = New-TestGuid 900
            $run = New-AksRun -Setting @{ InstanceFile = 'backup-instance-azure-files.json'; SourceSubscription = $other }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'csr-constraint'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -BeExactly $script:Sentence
        }

        It 'applies the Azure Files rule to another region of the source cluster as well' {
            $run = New-AksRun -Setting @{ InstanceFile = 'backup-instance-azure-files.json'; SourceLocation = 'eastus' }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'csr-constraint'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -BeExactly $script:Sentence
        }

        It 'passes the Azure Files rule when the exclusion is asked for, when the backup holds no Azure Files volume, and when the twin is in the subscription and region of the source cluster' -ForEach @(
            @{ Name = 'includeAzureFiles false'; File = 'backup-instance-azure-files.json'; Option = @{ includeAzureFiles = $false }; Other = $true }
            @{ Name = 'a backup of disks only'; File = 'backup-instance.json'; Option = @{}; Other = $true }
            @{ Name = 'the same subscription and region'; File = 'backup-instance-azure-files.json'; Option = @{}; Other = $false }
        ) {
            $setting = @{ InstanceFile = $File }
            if ($Other) { $setting['SourceSubscription'] = (New-TestGuid 901) }
            $run = New-AksRun -Option $Option -Setting $setting
            $answer = Invoke-AksProvider -Run $run -Preflight
            (Get-AksCheck -Answer $answer.Result -Id 'csr-constraint').state | Should -BeExactly 'pass' -Because (Get-CheckSummary -Answer $answer.Result)
        }
    }

    Context 'the roles that the operator holds, and the identity of the vault (role)' {

        It 'verifies the actions of the restore at the vault and the writes at the twin group: one read of the permissions at each scope' {
            $run = New-AksRun
            $answer = Invoke-AksProvider -Run $run -Preflight
            (Get-AksCheck -Answer $answer.Result -Id 'role').state | Should -BeExactly 'pass' -Because (Get-CheckSummary -Answer $answer.Result)
            $reads = @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET -PathLike '/providers/Microsoft.Authorization/permissions')
            $scopes = @($reads | ForEach-Object { (Get-LocalPath -Call $_) -replace '/providers/Microsoft\.Authorization/permissions\z', '' })
            $scopes | Should -Contain $script:VaultId
            $scopes | Should -Contain "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg"
        }

        It 'is unavailable(role) when the operator lacks <Action>, which the pre-flight verifies' -ForEach @(
            @{ Action = 'Microsoft.DataProtection/backupVaults/backupInstances/restore/action' }
            @{ Action = 'Microsoft.DataProtection/backupVaults/backupInstances/recoveryPoints/read' }
            @{ Action = 'Microsoft.ContainerService/managedClusters/write' }
            @{ Action = 'Microsoft.ContainerService/managedClusters/delete' }
            @{ Action = 'Microsoft.KubernetesConfiguration/extensions/write' }
            @{ Action = 'Microsoft.ContainerService/managedClusters/trustedAccessRoleBindings/write' }
            @{ Action = 'Microsoft.DataProtection/backupVaults/backupJobs/read' }
            @{ Action = 'Microsoft.Storage/storageAccounts/write' }
            @{ Action = 'Microsoft.Storage/storageAccounts/blobServices/containers/write' }
        ) {
            $run = New-AksRun -Setting @{ PermissionsNot = @($Action) }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'role'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -BeExactly 'action-not-granted'
        }

        It 'puts the missing action of the operator before the identity of the vault: the verdict of the core check comes first' {
            $run = New-AksRun -Setting @{ VaultPrincipalMissing = $true; PermissionsNot = @('Microsoft.ContainerService/managedClusters/write') }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'role'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -BeExactly 'action-not-granted'
        }

        It 'is unavailable(role) when the vault has no system-assigned identity, because the roles of the restore are given to that identity' {
            $run = New-AksRun -Setting @{ VaultPrincipalMissing = $true }
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'role'
            $check.state | Should -BeExactly 'unavailable' -Because (Get-CheckSummary -Answer $answer.Result)
            $check.reason | Should -Match 'identity'
        }
    }

    Context 'the staging residue of a vault-tier restore (stagingResidue)' {

        It 'holds the constant StagingResidue and pins it to the key of the recorded manifest, so that a later change of the manifest fails this test and not a run' {
            if (Skip-WhenNoRecording -Path $script:OutcomePath) { return }
            $outcome = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:OutcomePath)) -AsHashtable
            $outcome['providers']['aks-backup-restore']['stagingResidue'] | Should -BeExactly 'residue'
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$null, [ref]$null)
            $assignments = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.Left.VariablePath.UserPath -ceq 'StagingResidue' }, $true))
            $assignments.Count | Should -Be 1
            $assignments[0].Right.Extent.Text.Trim("'") | Should -BeExactly ([string]$outcome['providers']['aks-backup-restore']['stagingResidue'])
        }

        It 'answers unavailable(customer-config) naming stagingResidue for a vault-tier point (the point at 2026-11-03 is in the vault only) before any other check, and an operational point is not blocked' -ForEach @(
            @{ At = '2026-11-03T12:00:00Z'; State = 'unavailable' }
            @{ At = '2026-11-05T12:00:00Z'; State = 'pass' }
            @{ At = $null; State = 'pass' }
        ) {
            $run = New-AksRun -At $At
            $answer = Invoke-AksProvider -Run $run -Preflight
            $check = Get-AksCheck -Answer $answer.Result -Id 'customer-config'
            $check.state | Should -BeExactly $State -Because (Get-CheckSummary -Answer $answer.Result)
            if ($State -ceq 'unavailable') {
                $check.reason | Should -Match 'stagingResidue'
                @($answer.Result.checks).Count | Should -Be 1
            }
            @(Get-WriteCall -World $run.World).Count | Should -Be 0
        }

        It 'lets a vault-tier point through the plan when the test-only parameter says none, which is the branch that the manifest may take later' {
            $run = New-AksRun -At '2026-11-03T12:00:00Z'
            $answer = Invoke-AksProvider -Run $run -Preflight -StagingResidue 'none'
            (Get-AksCheck -Answer $answer.Result -Id 'customer-config').state | Should -BeExactly 'pass' -Because (Get-CheckSummary -Answer $answer.Result)
        }

        It 'keeps one synthetic fixture for each value of the constant: the residue one holds the recorded value and says what is expected, the none one the other branch' {
            $residue = Read-AksFixture -Name 'staging-residue-residue.json' -Whole
            $none = Read-AksFixture -Name 'staging-residue-none.json' -Whole
            if (Skip-WhenNoRecording -Path $script:OutcomePath) { return }
            $outcome = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:OutcomePath)) -AsHashtable
            $residue['stagingResidue'] | Should -BeExactly $outcome['providers']['aks-backup-restore']['stagingResidue']
            $residue['expect']['vaultTier']['reason'] | Should -BeExactly 'customer-config'
            $residue['expect']['vaultTier']['creates'] | Should -BeFalse
            $none['stagingResidue'] | Should -BeExactly 'none'
            $none['expect']['vaultTier']['creates'] | Should -BeTrue
        }
    }

    Context 'through the executor of the stage-module framework: Invoke-RestoreProvider and ConvertTo-RestoreModuleResult' {

        It 'returns a partial result that the conversion accepts, with the first unavailable check as the reason, no recovery point, no ref and no write, when the pre-flight fails' {
            $run = New-AksRun -Option @{ nodeSubnetId = $null }
            $plan = [pscustomobject]@{ chosen = 'aks-backup-restore'; chosenKind = 'native'; skipped = @() }
            Push-Location -LiteralPath $TestDrive
            try { $result = Invoke-RestoreProvider -Plan $plan -Context $run.Context -ProviderRoot $script:RestoreFolder }
            finally { Pop-Location }
            $result.recoveryPoint | Should -BeNullOrEmpty
            @($result.cleanupRefs).Count | Should -Be 0
            @($result.restoredRefs).Count | Should -Be 0
            (Get-AksCheck -Answer $result.preflight -Id 'target-vnet').state | Should -BeExactly 'unavailable'
            $stage = ConvertTo-RestoreModuleResult -Result $result
            $stage.coverage.state | Should -BeExactly 'unavailable'
            $stage.coverage.reason | Should -BeExactly 'target-vnet'
            @(Get-WriteCall -World $run.World).Count | Should -Be 0
        }
    }
}

Describe 'the provider aks-backup-restore: the creation, the roles and the restore (synthetic world: nothing here is validated against Azure)' {

    BeforeEach {
        Mock Start-Sleep -ModuleName RestoreProvider { }
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
        Mock Start-Sleep -ModuleName RestoreRole { }
    }

    Context 'a completed restore of the newest point of the operational tier' {

        It 'returns a result that the conversion of the stage-module framework accepts: the point, its tier words, the timings in order and the one restored ref of the kind aks-cluster (sourceVaultId and restorePointId)' {
            $before = [datetime]::UtcNow.AddSeconds(-1)
            $run = New-AksRun
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $result = $answer.Result
            $stage = Assert-ResultAccepted -Result $result
            $stage.coverage.state | Should -BeExactly 'complete'
            $result.provider.id | Should -BeExactly 'aks-backup-restore'
            $result.provider.kind | Should -BeExactly 'native'
            $result.provider.version | Should -BeExactly '1.0.0'
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            $result.recoveryPoint.id | Should -BeExactly "$script:InstanceId/recoveryPoints/rp-0004"
            $result.recoveryPoint.createdAt | Should -BeExactly '2026-11-08T02:00:00Z'
            $result.recoveryPoint.tier | Should -BeExactly 'snapshot'
            $result.recoveryPoint.tierNative | Should -BeExactly 'OperationalStore'
            $result.recoveryPoint.consistency | Should -BeExactly 'unknown'
            $result.recoveryPoint.source | Should -BeExactly 'azure-backup'
            @($result.restoredRefs).Count | Should -Be 1
            $ref = $result.restoredRefs[0]
            $ref.kind | Should -BeExactly 'aks-cluster'
            $ref.shape | Should -BeExactly 'container'
            $ref.resourceId | Should -BeExactly $script:ClusterId
            $ref.restorePointId | Should -BeExactly "$script:InstanceId/recoveryPoints/rp-0004"
            $ref.sourceVaultId | Should -BeExactly $script:VaultId
            $requested = [datetime]::Parse($result.requestedAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
            $started = [datetime]::Parse($result.jobStartedAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
            $completed = [datetime]::Parse($result.jobCompletedAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
            $ready = [datetime]::Parse($result.dataReadyAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
            $requested | Should -BeGreaterThan $before
            $started | Should -BeGreaterOrEqual $requested.AddSeconds(-1)
            $completed | Should -BeGreaterOrEqual $started
            $ready | Should -BeGreaterOrEqual $completed.AddSeconds(-1)
            @($result.findings).Count | Should -Be 0
            @($result.preflight.checks).Count | Should -Be 10
            @($result.preflight.checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
        }

        It 'reports the platform times of the restore job as measurements after the conversion of the stage-module framework: the job start and end of the vault job and the time of the recovery point are platform, the request and the data-ready time are the clock of Forge' {
            $run = New-AksRun
            $answer = Invoke-AksProvider -Run $run
            $stage = Assert-ResultAccepted -Result $answer.Result
            $byName = @{}
            foreach ($measurement in @($stage.measurements)) { $byName[[string]$measurement.name] = $measurement }
            foreach ($name in 'restore.job.started', 'restore.job.completed', 'restore.job.duration', 'restore.recoverypoint.created', 'restore.recoverypoint.age') {
                $byName.ContainsKey($name) | Should -BeTrue -Because "the measurement $name"
                $byName[$name].source | Should -BeExactly 'platform'
            }
            foreach ($name in 'restore.requested', 'restore.data.ready') {
                $byName.ContainsKey($name) | Should -BeTrue -Because "the measurement $name"
                $byName[$name].source | Should -BeExactly 'forge-timer'
            }
            $byName['restore.job.started'].value | Should -BeExactly $answer.Result.jobStartedAt
            $byName['restore.job.completed'].value | Should -BeExactly $answer.Result.jobCompletedAt
            $byName['restore.recoverypoint.created'].value | Should -BeExactly '2026-11-08T02:00:00Z'
        }

        It 'lists everything that it created in cleanupRefs, in reverse creation order, each with the run id, and leaves the cluster and the account of the extension standing' {
            $run = New-AksRun
            $answer = Invoke-AksProvider -Run $run
            $result = $answer.Result
            (@($result.cleanupRefs | ForEach-Object { $_.kind }) -join ',') | Should -BeExactly 'storage-account,aks-cluster'
            (@($result.cleanupRefs | ForEach-Object { $_.resourceId }) -join ',') | Should -BeExactly "$script:ExtAccountId,$script:ClusterId"
            @($result.cleanupRefs | Where-Object { $_.createdByRunId -cne $script:Run }).Count | Should -Be 0
            $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeTrue
            $run.World.Store.ContainsKey($script:ExtAccountId.ToLowerInvariant()) | Should -BeTrue
            @($run.World.Deletes | Where-Object { (Get-WriteWord -Path $_.Path) -cne 'roleAssignment' }).Count | Should -Be 0 -Because 'after a completed restore only the temporaries and the roles are removed by the call'
        }

        It 'writes in one order: the cluster, the account of the extension, its container, the extension, the Trusted Access binding, the roles one by one, the restore, then the roles are revoked innermost first' {
            $run = New-AksRun
            [void](Invoke-AksProvider -Run $run)
            $expected = @('PUT cluster', 'PUT extaccount', 'PUT container', 'PUT extension', 'PUT binding', 'PUT roleAssignment', 'PUT roleAssignment', 'PUT roleAssignment', 'POST restore', 'DELETE roleAssignment', 'DELETE roleAssignment', 'DELETE roleAssignment')
            (Get-WriteSummary -World $run.World) -join '|' | Should -BeExactly ($expected -join '|') -Because (Get-CallSummary -World $run.World)
            $puts = @($run.World.Puts | Where-Object { $_.Path -match 'roleAssignments' } | ForEach-Object { $_.Path })
            $deletes = @($run.World.Deletes | ForEach-Object { $_.Path })
            [array]::Reverse($puts)
            $deletes -join '|' | Should -BeExactly ($puts -join '|') -Because 'nested helper calls revoke the innermost assignment first'
        }

        It 'writes only to the twin group, except the restore trigger, which is the one write that leaves the twin and goes to the instance that options.sourceResourceId names' {
            $run = New-AksRun
            [void](Invoke-AksProvider -Run $run)
            Assert-OnlyTwinWrites -Mock $run.World.Mock -Context $run.Context -AllowedCall @(@{ Name = 'restore-trigger'; Method = 'POST'; PathPattern = ([regex]::Escape($script:InstanceId) + '/restore\z') })
            $writes = @(Get-WriteCall -World $run.World)
            @($writes | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 1
            @($writes | Where-Object { $_.Path -match '(?i)aks-src|rg-aks-src|rg-backup-src|bv-forge-src' -and $_.Method -cne 'POST' }).Count | Should -Be 0 -Because 'nothing is written toward the source cluster, its group or the vault'
            @($writes | Where-Object { $_.Path -match '(?i)/resourceGroups/[^/]+\z' }).Count | Should -Be 0 -Because 'no resource group is created or deleted'
            @(Get-DataRestoreCallLog -Mock $run.World.Mock | Where-Object { $_.Path -match '(?i)/register\z|extensionTypes' }).Count | Should -Be 0
        }

        It 'records the ref of each account and of the cluster BEFORE the call that creates it, and tags each with the run tags, the staging role only on a staging account' {
            $run = New-AksRun
            [void](Invoke-AksProvider -Run $run)
            foreach ($case in @(@{ Word = 'cluster'; Kind = 'aks-cluster'; Id = $script:ClusterId }, @{ Word = 'extaccount'; Kind = 'storage-account'; Id = $script:ExtAccountId })) {
                $put = (Get-PutOf -World $run.World -Word $case.Word)[0]
                @($put.Refs) | Should -Contain ('{0} {1}' -f $case.Kind, $case.Id) -Because "the ref of $($case.Word) exists when its create call arrives"
                $put.Body['tags']['drillId'] | Should -BeExactly $script:Run
                $put.Body['tags'].ContainsKey('forge-role') | Should -BeFalse
                $put.Body['tags'].ContainsKey('forge-ttl-minutes') | Should -BeTrue
            }
        }

        It 'creates the cluster private, with local accounts off, Microsoft Entra with Azure RBAC, one node pool of one node in the subnet that options.nodeSubnetId names, and the default Kubernetes version of the region' {
            $run = New-AksRun
            [void](Invoke-AksProvider -Run $run)
            $put = (Get-PutOf -World $run.World -Word 'cluster')[0]
            $put.ApiVersion | Should -BeExactly (Get-DataRestoreApiVersion -Service 'aks-cluster')
            $body = $put.Body
            $body['location'] | Should -BeExactly 'westus'
            $properties = $body['properties']
            $properties['apiServerAccessProfile']['enablePrivateCluster'] | Should -BeTrue
            $properties['disableLocalAccounts'] | Should -BeTrue
            $properties['aadProfile']['managed'] | Should -BeTrue
            $properties['aadProfile']['enableAzureRBAC'] | Should -BeTrue
            @($properties['agentPoolProfiles']).Count | Should -Be 1
            $pool = @($properties['agentPoolProfiles'])[0]
            $pool['count'] | Should -Be 1
            $pool['vnetSubnetID'] | Should -BeExactly $script:NodeSubnet
            $pool['vmSize'] | Should -BeExactly 'Standard_B2s' -Because 'the smallest size with 2 cores and 4096 MB of the synthetic sizes'
            $properties['kubernetesVersion'] | Should -BeExactly '1.36.5' -Because 'the highest patch of the minor version that the region flags as the default'
            $body['identity']['type'] | Should -BeExactly 'UserAssigned'
            @($body['identity']['userAssignedIdentities'].Keys) | Should -Be @($script:IdentityId)
        }

        It 'takes the size of options.nodeVmSize when it is given' {
            $run = New-AksRun -Option @{ nodeVmSize = 'Standard_D4s_v5' }
            [void](Invoke-AksProvider -Run $run)
            @((Get-PutOf -World $run.World -Word 'cluster')[0].Body['properties']['agentPoolProfiles'])[0]['vmSize'] | Should -BeExactly 'Standard_D4s_v5'
        }

        It 'creates the cluster with a system-assigned identity when options.clusterIdentityId is absent, and the Contributor role of that identity is then verified by a read' {
            $run = New-AksRun -Option @{ clusterIdentityId = $null }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $body = (Get-PutOf -World $run.World -Word 'cluster')[0].Body
            $body['identity']['type'] | Should -BeExactly 'SystemAssigned'
            $body['identity'].ContainsKey('userAssignedIdentities') | Should -BeFalse
            $answer.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET -PathLike '/providers/Microsoft.Authorization/roleAssignments').Count | Should -BeGreaterThan 0
        }

        It 'installs the Backup Extension and the Trusted Access binding on the NEW cluster, with the account of the extension, and never on the source cluster' {
            $run = New-AksRun
            [void](Invoke-AksProvider -Run $run)
            $extension = (Get-PutOf -World $run.World -Word 'extension')[0]
            $extension.Path | Should -BeExactly "$script:ClusterId/providers/Microsoft.KubernetesConfiguration/extensions/azure-aks-backup"
            $extension.ApiVersion | Should -BeExactly (Get-DataRestoreApiVersion -Service 'aks-extension')
            $extension.Body['properties']['extensionType'] | Should -BeExactly 'microsoft.dataprotection.kubernetes'
            $extension.Body['properties']['scope']['cluster']['releaseNamespace'] | Should -BeExactly 'dataprotection-microsoft'
            $extension.Body['properties']['configurationSettings']['storageAccount'] | Should -BeExactly $script:ExtAccountName
            $extension.Body['properties']['configurationSettings']['storageAccountResourceGroup'] | Should -BeExactly $script:TwinRg
            $binding = (Get-PutOf -World $run.World -Word 'binding')[0]
            $binding.Path | Should -BeExactly "$script:ClusterId/trustedAccessRoleBindings/forge-backup-vault"
            $binding.ApiVersion | Should -BeExactly (Get-DataRestoreApiVersion -Service 'aks-cluster')
            $binding.Body['properties']['sourceResourceId'] | Should -BeExactly $script:VaultId
            @($binding.Body['properties']['roles']) | Should -Be @('Microsoft.DataProtection/backupVaults/backup-operator')
        }

        It 'creates the account of the extension as its design says: StorageV2, locally redundant, no public blobs, no shared key, TLS 1.2, HTTPS only, OAuth by default, and one named constant for the network access (Disabled)' {
            $run = New-AksRun
            [void](Invoke-AksProvider -Run $run)
            $put = (Get-PutOf -World $run.World -Word 'extaccount')[0]
            $put.ApiVersion | Should -BeExactly (Get-DataRestoreApiVersion -Service 'storage')
            $put.Body['kind'] | Should -BeExactly 'StorageV2'
            $put.Body['sku']['name'] | Should -BeExactly 'Standard_LRS'
            $settings = $put.Body['properties']
            $settings['allowBlobPublicAccess'] | Should -BeFalse
            $settings['allowSharedKeyAccess'] | Should -BeFalse
            $settings['minimumTlsVersion'] | Should -BeExactly 'TLS1_2'
            $settings['supportsHttpsTrafficOnly'] | Should -BeTrue
            $settings['defaultToOAuthAuthentication'] | Should -BeTrue
            $settings['publicNetworkAccess'] | Should -BeExactly 'Disabled'
            (Get-PutOf -World $run.World -Word 'container')[0].Path | Should -BeExactly "$script:ExtAccountId/blobServices/default/containers/aks-backup"
        }

        It 'sends the restore to the instance, from the point, to the NEW cluster, with the criteria of the cluster and no member that names a network (the request carries none: unverified)' {
            $run = New-AksRun
            [void](Invoke-AksProvider -Run $run)
            $post = @($run.World.Posts)[0]
            $post.Path | Should -BeExactly "$script:InstanceId/restore"
            $post.ApiVersion | Should -BeExactly (Get-DataRestoreApiVersion -Service 'aks-backup-restore')
            $body = $post.Body
            $body['objectType'] | Should -BeExactly 'AzureBackupRecoveryPointBasedRestoreRequest'
            $body['recoveryPointId'] | Should -BeExactly 'rp-0004'
            $body['sourceDataStoreType'] | Should -BeExactly 'OperationalStore'
            $target = $body['restoreTargetInfo']
            $target['objectType'] | Should -BeExactly 'ItemLevelRestoreTargetInfo'
            $target['recoveryOption'] | Should -BeExactly 'FailIfExists'
            $target['restoreLocation'] | Should -BeExactly 'westus'
            $target['datasourceInfo']['resourceID'] | Should -BeExactly $script:ClusterId
            $target['datasourceInfo']['resourceName'] | Should -BeExactly $script:ClusterName
            @($target['restoreCriteria'])[0]['objectType'] | Should -BeExactly 'KubernetesClusterRestoreCriteria'
            @($target['restoreCriteria'])[0].ContainsKey('excludedVolumeTypes') | Should -BeFalse
            $text = ConvertTo-Json -InputObject $body -Depth 20 -Compress
            $text | Should -Not -Match '(?i)subnet|vnet|virtualnetwork|network'
            $text | Should -Not -Match '(?i)aks-src'
        }

        It 'takes requestedAt as one reading of its own UTC clock immediately before the trigger, and finds the job of this restore among the jobs of the vault by its category and its start time' {
            $run = New-AksRun
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $jobReads = @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET | Where-Object { $_.Path -match '/backupJobs/' })
            $jobReads.Count | Should -BeGreaterThan 0
            @($jobReads | Where-Object { $_.Path -notmatch 'job-restore-0001' }).Count | Should -Be 0 -Because 'the old restore job and the backup job of the vault are not the job of this restore'
            $listCall = @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET | Where-Object { (Get-LocalPath -Call $_) -ceq "$script:VaultId/backupJobs" })
            $listCall.Count | Should -BeGreaterThan 0
            $listCall[0].Index | Should -BeGreaterThan @($run.World.Posts)[0].Index
        }
    }

    Context 'the roles that the run gives through the helper, and those that it only verifies' {

        It 'gives Reader to the identity of the vault on the new cluster and on the snapshot group, and Storage Blob Data Contributor to the identity of the extension on its account, one scope for each call' {
            $run = New-AksRun
            [void](Invoke-AksProvider -Run $run)
            $grants = @(Get-RoleGrant -World $run.World)
            $grants.Count | Should -Be 3
            $reader = New-TestGuid 101
            $blob = New-TestGuid 104
            $summary = @($grants | ForEach-Object { '{0}|{1}|{2}' -f $_.Role, $_.Principal, $_.Scope })
            $summary | Should -Contain ('{0}|{1}|{2}' -f $reader, (New-TestGuid 1), $script:ClusterId)
            $summary | Should -Contain ('{0}|{1}|/subscriptions/{2}/resourceGroups/{3}' -f $reader, (New-TestGuid 1), $script:Sub, $script:TwinRg)
            $summary | Should -Contain ('{0}|{1}|{2}' -f $blob, (New-TestGuid 3), $script:ExtAccountId)
        }

        It 'never asks for Contributor, never gives a role to anyone but the vault and the extension, and reads each role by name at run time' {
            $run = New-AksRun
            [void](Invoke-AksProvider -Run $run)
            $grants = @(Get-RoleGrant -World $run.World)
            @($grants | Where-Object { $_.Role -ceq (New-TestGuid 105) }).Count | Should -Be 0
            @($grants | Where-Object { $_.Principal -cne (New-TestGuid 1) -and $_.Principal -cne (New-TestGuid 3) }).Count | Should -Be 0
            $filters = @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET -PathLike '/providers/Microsoft.Authorization/roleDefinitions' | ForEach-Object { [string]$_.UriParameter['$filter'] })
            $filters | Should -Contain "roleName eq 'Reader'"
            $filters | Should -Contain "roleName eq 'Storage Blob Data Contributor'"
            $filters | Should -Contain "roleName eq 'Contributor'" -Because 'Contributor is read by name to be verified, never requested'
        }

        It 'verifies the Contributor role of the new cluster identity on the snapshot group with one read of that principal''s assignments, and ends unavailable(role) naming it when it is not there' {
            $run = New-AksRun -Setting @{ Assignments = @() }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'role'
            $answer.Result.failure.detail | Should -Match 'Contributor'
            $answer.Result.failure.detail | Should -Match 'snapshot'
            $reads = @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET -PathLike '/providers/Microsoft.Authorization/roleAssignments')
            $reads.Count | Should -BeGreaterThan 0
            $reads[0].UriParameter['$filter'] | Should -BeExactly ("principalId eq '{0}'" -f (New-TestGuid 4))
            @(Get-RoleGrant -World $run.World).Count | Should -Be 0 -Because 'nothing is granted before the verification passes, and Contributor is never requested'
            @(Get-PutOf -World $run.World -Word 'extension').Count | Should -Be 0
            (Get-WriteSummary -World $run.World) -join '|' | Should -BeExactly 'PUT cluster|DELETE cluster'
            $stage = Assert-ResultAccepted -Result $answer.Result
            $stage.coverage.reason | Should -BeExactly 'role'
        }

        It 'says in plain words what a system-assigned cluster means: no Contributor can exist for an identity that the run creates, so the call ends unavailable(role)' {
            $run = New-AksRun -Option @{ clusterIdentityId = $null } -Setting @{ Assignments = @() }
            $answer = Invoke-AksProvider -Run $run
            $answer.Result.failure.reason | Should -BeExactly 'role'
            $answer.Result.failure.detail | Should -Match 'Contributor'
        }

        It 'verifies the Contributor assignment of the cluster identity by its principal, its role and its scope: one <Case> counts as <Verdict>' -ForEach @(
            @{ Case = 'made on the subscription of the twin (above the group)'; Seed = 'subscription'; Verdict = 'held'; Accepted = $true }
            @{ Case = 'made on the twin group itself'; Seed = 'group'; Verdict = 'held'; Accepted = $true }
            @{ Case = 'made on another group of the subscription'; Seed = 'other-group'; Verdict = 'absent'; Accepted = $false }
            @{ Case = 'made for another principal'; Seed = 'other-principal'; Verdict = 'absent'; Accepted = $false }
            @{ Case = 'of another role'; Seed = 'other-role'; Verdict = 'absent'; Accepted = $false }
        ) {
            $assignment = Get-ContributorSeed
            switch ($Seed) {
                'subscription' { $assignment['Scope'] = "/subscriptions/$script:Sub" }
                'other-group' { $assignment['Scope'] = "/subscriptions/$script:Sub/resourceGroups/rg-other" }
                'other-principal' { $assignment['PrincipalId'] = New-TestGuid 77 }
                'other-role' { $assignment['Role'] = 'Reader' }
            }
            $run = New-AksRun -Setting @{ Assignments = @($assignment) }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $failed = $null -ne $answer.Result.PSObject.Properties['failure']
            $failed | Should -Be (-not $Accepted) -Because (Get-CallSummary -World $run.World)
            if (-not $Accepted) { $answer.Result.failure.reason | Should -BeExactly 'role' }
        }

        It 'ends unavailable(role) when the extension has no identity that the run can read, after the extension was created, and removes what it created' {
            $run = New-AksRun -Setting @{ ExtensionPrincipalMissing = $true }
            $answer = Invoke-AksProvider -Run $run
            $answer.Result.failure.reason | Should -BeExactly 'role'
            (Get-WriteSummary -World $run.World) -join '|' | Should -BeExactly 'PUT cluster|PUT extaccount|PUT container|PUT extension|PUT binding|DELETE extaccount|DELETE cluster'
        }

        It 'reads the identity of the extension from identity.principalId when the answer carries it there (unverified: which member the service uses)' {
            $run = New-AksRun -Setting @{ ExtensionIdentityStyle = 'system' }
            $answer = Invoke-AksProvider -Run $run
            $answer.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            (Get-RoleGrant -World $run.World | Where-Object { $_.Principal -ceq (New-TestGuid 3) }).Count | Should -Be 1
        }

        It 'ends unavailable(role) when a role that the helper may give is not listed by name, with no assignment made for it' {
            $run = New-AksRun -Setting @{ RoleDefinitionsMissing = @('Reader') }
            $answer = Invoke-AksProvider -Run $run
            $answer.Result.failure.reason | Should -BeExactly 'role'
            $answer.Result.failure.detail | Should -Match 'Reader'
            @(Get-RoleGrant -World $run.World).Count | Should -Be 0
        }

        It 'ends unavailable(role) and revokes the assignment that never became visible, within the propagation budget of the helper' {
            $run = New-AksRun -Setting @{ HideCreatedAssignments = $true }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'role'
            @(Get-RoleGrant -World $run.World).Count | Should -Be 1
            @($run.World.Deletes | Where-Object { (Get-WriteWord -Path $_.Path) -ceq 'roleAssignment' }).Count | Should -Be 1 -Because 'the helper revokes in its finally'
            @($run.World.Posts).Count | Should -Be 0
        }

        It 'ends unavailable(timeout), and not unavailable(role), when the deadline passes while a role assignment is being made, and revokes the assignment and removes what it created' {
            $run = New-AksRun -Setting @{ DeadlineAfterPut = 'roleAssignments' }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'timeout' -Because (Get-CallSummary -World $run.World)
            $answer.Result.failure.detail | Should -Match 'did not become usable'
            @($run.World.Deletes | Where-Object { (Get-WriteWord -Path $_.Path) -ceq 'roleAssignment' }).Count | Should -Be 1 -Because 'the helper revokes in its finally'
            $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeFalse
            $stage = Assert-ResultAccepted -Result $answer.Result
            $stage.coverage.reason | Should -BeExactly 'timeout'
        }

        It 'ends unavailable(engine-error) saying that a role assignment could not be revoked when the revoke of the helper fails, and reports the resource that was not removed' {
            $run = New-AksRun -Setting @{ FailDelete = 'roleAssignments' }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'engine-error' -Because (Get-CallSummary -World $run.World)
            $answer.Result.failure.detail | Should -Match 'could not be revoked'
            @($answer.Result.findings | Where-Object { $_.id -ceq 'aks-cleanup-failed' }).Count | Should -BeGreaterThan 0
            [void](Assert-ResultAccepted -Result $answer.Result)
        }

        It 'gives the helper a global WhatIf preference to refuse: the helper itself throws RestoreRoleInvalid, so a provider has to keep away from it under -WhatIf' {
            $run = New-AksRun
            $failure = $null
            $global:WhatIfPreference = $true
            try { [void](Invoke-WithRestoreRole -PrincipalId (New-TestGuid 1) -Scope "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg" -RoleDefinition @{ Id = (New-TestGuid 101) } -Probe { $true } -Context $run.Context -ScriptBlock { 1 }) }
            catch { $failure = $_ }
            finally { $global:WhatIfPreference = $false }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleInvalid'
            @(Get-WriteCall -World $run.World).Count | Should -Be 0
        }
    }

    Context 'the vault tier, which the recorded manifest blocks (stagingResidue: residue) and the other branch of the constant builds (tested through the parameter that only tests set)' {

        It 'blocks a vault-tier request before any create, in the main run as in the pre-flight, and reaches no role call' {
            $run = New-AksRun -At '2026-11-03T12:00:00Z' -Setting @{ Assignments = @((Get-ContributorSeed), (Get-ContributorSeed -For vault)) }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'customer-config'
            $answer.Result.failure.detail | Should -Match 'stagingResidue'
            $answer.Result.recoveryPoint | Should -BeNullOrEmpty
            @($answer.Result.cleanupRefs).Count | Should -Be 0
            @(Get-WriteCall -World $run.World).Count | Should -Be 0
            [void](Assert-ResultAccepted -Result $answer.Result)
        }

        It 'creates the staging account FIRST, tagged with the run tags and forge-role restore-staging, restores from the vault store with the staging criteria, and removes the staging account (and only it) before it returns' {
            $run = New-AksRun -At '2026-11-03T12:00:00Z' -Setting @{ Assignments = @((Get-ContributorSeed), (Get-ContributorSeed -For vault)) }
            $answer = Invoke-AksProvider -Run $run -StagingResidue 'none'
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $result = $answer.Result
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
            [void](Assert-ResultAccepted -Result $result)
            $summary = Get-WriteSummary -World $run.World
            $summary[0] | Should -BeExactly 'PUT staging'
            $summary[-1] | Should -BeExactly 'DELETE staging'
            @($summary | Where-Object { $_ -ceq 'DELETE staging' }).Count | Should -Be 1
            @($summary | Where-Object { $_ -match '^DELETE' -and $_ -cne 'DELETE staging' -and $_ -cne 'DELETE roleAssignment' }).Count | Should -Be 0
            $put = (Get-PutOf -World $run.World -Word 'staging')[0]
            $put.Body['tags']['forge-role'] | Should -BeExactly 'restore-staging'
            $put.Body['tags']['drillId'] | Should -BeExactly $script:Run
            @($put.Refs) | Should -Contain ('storage-account {0}' -f $script:StagingId)
            $result.recoveryPoint.tier | Should -BeExactly 'vault'
            $result.recoveryPoint.tierNative | Should -BeExactly 'VaultStore'
            $body = @($run.World.Posts)[0].Body
            $body['sourceDataStoreType'] | Should -BeExactly 'VaultStore'
            $criteria = @($body['restoreTargetInfo']['restoreCriteria'])[0]
            $criteria['objectType'] | Should -BeExactly 'KubernetesClusterVaultTierRestoreCriteria'
            $criteria['stagingResourceGroupId'] | Should -BeExactly "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg"
            $criteria['stagingStorageAccountId'] | Should -BeExactly $script:StagingId
            $run.World.Store.ContainsKey($script:StagingId.ToLowerInvariant()) | Should -BeFalse
            $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeTrue
            (@($result.cleanupRefs | ForEach-Object { $_.resourceId }) -join ',') | Should -BeExactly "$script:ExtAccountId,$script:ClusterId,$script:StagingId" -Because 'reverse creation order, the removed temporary included'
            $stagingRef = @($result.cleanupRefs | Where-Object { $_.resourceId -ceq $script:StagingId })
            $second = Invoke-AksCleanup -Context $run.Context -Ref @($stagingRef)
            $second.skipped.Count | Should -Be 1 -Because 'a second pass over the removed account is skipped'
            $second.removed.Count | Should -Be 0
        }

        It 'gives the vault identity the two Storage roles on the staging account and the extension identity Storage Blob Data Contributor on both accounts, and no Reader role (a vault point reads no snapshot)' {
            $run = New-AksRun -At '2026-11-03T12:00:00Z' -Setting @{ Assignments = @((Get-ContributorSeed), (Get-ContributorSeed -For vault)) }
            [void](Invoke-AksProvider -Run $run -StagingResidue 'none')
            $summary = @(Get-RoleGrant -World $run.World | ForEach-Object { '{0}|{1}|{2}' -f $_.Role, $_.Principal, $_.Scope })
            $summary.Count | Should -Be 4
            $summary | Should -Contain ('{0}|{1}|{2}' -f (New-TestGuid 102), (New-TestGuid 1), $script:StagingId)
            $summary | Should -Contain ('{0}|{1}|{2}' -f (New-TestGuid 103), (New-TestGuid 1), $script:StagingId)
            $summary | Should -Contain ('{0}|{1}|{2}' -f (New-TestGuid 104), (New-TestGuid 3), $script:StagingId)
            $summary | Should -Contain ('{0}|{1}|{2}' -f (New-TestGuid 104), (New-TestGuid 3), $script:ExtAccountId)
            @(Get-RoleGrant -World $run.World | Where-Object { $_.Role -ceq (New-TestGuid 101) }).Count | Should -Be 0
        }

        It 'is unavailable(role) in the pre-flight when the identity of the vault does not hold Contributor on the staging group, and passes when it does' -ForEach @(
            @{ Held = $false; State = 'unavailable' }
            @{ Held = $true; State = 'pass' }
        ) {
            $seeds = @(Get-ContributorSeed)
            if ($Held) { $seeds += (Get-ContributorSeed -For vault) }
            $run = New-AksRun -At '2026-11-03T12:00:00Z' -Setting @{ Assignments = $seeds }
            $answer = Invoke-AksProvider -Run $run -Preflight -StagingResidue 'none'
            $check = Get-AksCheck -Answer $answer.Result -Id 'role'
            $check.state | Should -BeExactly $State -Because (Get-CheckSummary -Answer $answer.Result)
            if (-not $Held) { $check.reason | Should -Match 'Contributor' }
        }

        It 'reports a failed removal of the staging account as a recovery finding of severity high, and the restore stays complete' {
            $run = New-AksRun -At '2026-11-03T12:00:00Z' -Setting @{ Assignments = @((Get-ContributorSeed), (Get-ContributorSeed -For vault)); FailDelete = 'storageAccounts/stg[0-9a-f]{10}\z' }
            $answer = Invoke-AksProvider -Run $run -StagingResidue 'none'
            $result = $answer.Result
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            $finding = @($result.findings | Where-Object { $_.category -ceq 'recovery' -and $_.severity -ceq 'high' })
            $finding.Count | Should -Be 1
            $finding[0].title | Should -Match 'storage-account'
            [void](Assert-ResultAccepted -Result $result)
            $run.World.Store.ContainsKey($script:StagingId.ToLowerInvariant()) | Should -BeTrue -Because 'the removal failed in this world'
        }
    }
}

Describe 'the provider aks-backup-restore: the job, the Azure Files rule, a failure after each create, privacy, -WhatIf and a resumed call (synthetic world: nothing here is validated against Azure)' {

    BeforeEach {
        Mock Start-Sleep -ModuleName RestoreProvider { }
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
        Mock Start-Sleep -ModuleName RestoreRole { }
    }

    Context 'the restore job' {

        It 'waits through the states of the job and completes when it is Completed, reading only the job that started after the request' {
            $run = New-AksRun -Setting @{ JobStatuses = @('InProgress', 'InProgress', 'Completed') }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET | Where-Object { $_.Path -match 'job-restore-0001$' }).Count | Should -Be 3
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET | Where-Object { $_.Path -match 'job-old-restore|job-backup-nightly' }).Count | Should -Be 0
        }

        It 'takes CompletedWithWarnings as a completed restore (coverage complete) and says so in one recovery finding of severity medium, aks-job-completed-with-warnings' {
            $run = New-AksRun -Setting @{ JobStatuses = @('CompletedWithWarnings') }
            $answer = Invoke-AksProvider -Run $run
            $answer.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            $finding = @($answer.Result.findings | Where-Object { $_.category -ceq 'recovery' -and $_.severity -ceq 'medium' })
            $finding.Count | Should -Be 1
            $finding[0].id | Should -BeExactly 'aks-job-completed-with-warnings'
            @($answer.Result.findings).Count | Should -Be 1
            @($answer.Result.restoredRefs).Count | Should -Be 1
            $stage = Assert-ResultAccepted -Result $answer.Result
            $stage.coverage.state | Should -BeExactly 'complete'
        }

        It 'ends unavailable(engine-error) naming the status when the job ends <Status>, and removes everything that it created, the roles first' -ForEach @(
            @{ Status = 'Failed' }
            @{ Status = 'Cancelled' }
        ) {
            $run = New-AksRun -Setting @{ JobStatuses = @('InProgress', $Status) }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'engine-error'
            $answer.Result.failure.detail | Should -Match $Status
            @($answer.Result.restoredRefs).Count | Should -Be 0
            (Get-WriteSummary -World $run.World)[-3..-1] -join '|' | Should -BeExactly 'DELETE roleAssignment|DELETE extaccount|DELETE cluster'
            $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeFalse
            $stage = Assert-ResultAccepted -Result $answer.Result
            $stage.coverage.reason | Should -BeExactly 'engine-error'
        }

        It 'ends unavailable(engine-error) saying <Words> when the restore leaves <Name>' -ForEach @(
            @{ Name = 'no job to find'; Setting = @{ NoJob = $true }; Words = 'No restore job of the vault started after the request' }
            @{ Name = 'two jobs that started after the request'; Setting = @{ ExtraRestoreJobs = 1 }; Words = 'More than one restore job of the vault started after the request' }
            @{ Name = 'only a job that started before the request'; Setting = @{ JobStartOffsetSeconds = -3600 }; Words = 'No restore job of the vault started after the request' }
            @{ Name = 'a restore job whose id is not under the vault'; Setting = @{ JobIdBase = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-backup-src/providers/Microsoft.DataProtection/backupVaults/bv-other' }; Words = 'is not a job of the vault' }
        ) {
            $run = New-AksRun -Setting $Setting
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'engine-error'
            $answer.Result.failure.detail | Should -Match ([regex]::Escape($Words))
            $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeFalse
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET | Where-Object { $_.Path -match 'bv-other' }).Count | Should -Be 0
        }

        It 'ignores a job of another category that started after the request, and reads the one restore job and not the other' {
            $run = New-AksRun -Setting @{ ExtraJobs = @(@{ Name = 'job-backup-0002'; Category = 'Backup' }) }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET | Where-Object { $_.Path -match 'job-backup-0002$' }).Count | Should -Be 0
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -Method GET | Where-Object { $_.Path -match 'job-restore-0001$' }).Count | Should -BeGreaterThan 0
        }

        It 'ends unavailable(timeout) when the deadline passes while the job runs, says that the job is not cancelled, and removes what it created' {
            $run = New-AksRun -Setting @{ JobStatuses = @('InProgress'); DeadlineAfterJobList = $true }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'timeout' -Because (Get-CallSummary -World $run.World)
            $answer.Result.failure.detail | Should -Match 'not cancelled'
            $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeFalse
            $stage = Assert-ResultAccepted -Result $answer.Result
            $stage.coverage.reason | Should -BeExactly 'timeout'
        }

        It 'ends unavailable(timeout) when the deadline passes before the jobs of the vault can be read, and says that they could not be read' {
            $run = New-AksRun -Setting @{ DeadlineAfterPost = $true }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'timeout' -Because (Get-CallSummary -World $run.World)
            $answer.Result.failure.detail | Should -Match 'backup jobs of the vault could not be read'
            $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeFalse
        }
    }

    Context 'the Azure Files rule' {

        It 'ends unavailable(csr-constraint) with the sentence in the pre-flight reason and in the failure, and creates nothing, when the twin lies in another subscription than the source cluster' {
            $run = New-AksRun -Setting @{ InstanceFile = 'backup-instance-azure-files.json'; SourceSubscription = (New-TestGuid 900) }
            $answer = Invoke-AksProvider -Run $run
            $answer.Result.failure.reason | Should -BeExactly 'csr-constraint'
            $answer.Result.failure.detail | Should -BeExactly $script:Sentence
            (Get-AksCheck -Answer $answer.Result.preflight -Id 'csr-constraint').reason | Should -BeExactly $script:Sentence
            @(Get-WriteCall -World $run.World).Count | Should -Be 0
        }

        It 'restores the disk volumes and the cluster resources and records the exclusion as a recovery finding of severity medium that starts with the sentence, when options.includeAzureFiles is false and the rule applies' {
            $run = New-AksRun -Option @{ includeAzureFiles = $false } -Setting @{ InstanceFile = 'backup-instance-azure-files.json'; SourceSubscription = (New-TestGuid 900) }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
            $criteria = @(@($run.World.Posts)[0].Body['restoreTargetInfo']['restoreCriteria'])[0]
            @($criteria['excludedVolumeTypes']) | Should -Be @('AzureFileShareSMB')
            $finding = @($answer.Result.findings | Where-Object { $_.category -ceq 'recovery' -and $_.severity -ceq 'medium' })
            $finding.Count | Should -Be 1
            $finding[0].title | Should -Match ('^' + [regex]::Escape($script:Sentence))
            [void](Assert-ResultAccepted -Result $answer.Result)
        }

        It 'excludes the Azure Files volumes too when the option says so in the same subscription and region, and says so without the sentence' {
            $run = New-AksRun -Option @{ includeAzureFiles = $false } -Setting @{ InstanceFile = 'backup-instance-azure-files.json' }
            $answer = Invoke-AksProvider -Run $run
            $answer.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @(@(@($run.World.Posts)[0].Body['restoreTargetInfo']['restoreCriteria'])[0]['excludedVolumeTypes']) | Should -Be @('AzureFileShareSMB')
            $finding = @($answer.Result.findings | Where-Object { $_.category -ceq 'recovery' -and $_.severity -ceq 'medium' })
            $finding.Count | Should -Be 1
            $finding[0].title | Should -Not -Match ('^' + [regex]::Escape($script:Sentence))
        }

        It 'restores the Azure Files volumes with the rest, with no exclusion and no finding, in the same subscription and region' {
            $run = New-AksRun -Setting @{ InstanceFile = 'backup-instance-azure-files.json' }
            $answer = Invoke-AksProvider -Run $run
            $answer.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @(@($run.World.Posts)[0].Body['restoreTargetInfo']['restoreCriteria'])[0].ContainsKey('excludedVolumeTypes') | Should -BeFalse
            @($answer.Result.findings).Count | Should -Be 0
        }

        It 'records no exclusion and no finding for a backup that holds no Azure Files volume, whatever the option says' {
            $run = New-AksRun -Option @{ includeAzureFiles = $false }
            $answer = Invoke-AksProvider -Run $run
            $answer.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @(@($run.World.Posts)[0].Body['restoreTargetInfo']['restoreCriteria'])[0].ContainsKey('excludedVolumeTypes') | Should -BeFalse
            @($answer.Result.findings).Count | Should -Be 0
        }
    }

    Context 'a call that the pre-flight stops creates nothing' {

        It 'is unavailable(<Reason>) and creates nothing: no group, no account, no cluster' -ForEach @(
            @{ Reason = 'target-vnet'; Option = @{ nodeSubnetId = $null }; Setting = @{} }
            @{ Reason = 'quota'; Option = @{}; Setting = @{ CoresLimit = 1 } }
            @{ Reason = 'region'; Option = @{}; Setting = @{ VaultLocation = 'eastus'; SourceLocation = 'eastus' } }
            @{ Reason = 'retention'; Option = @{}; Setting = @{ PointsEmpty = $true } }
            @{ Reason = 'customer-config'; Option = @{ sourceResourceId = $null }; Setting = @{} }
            @{ Reason = 'role'; Option = @{}; Setting = @{ PermissionsNot = @('Microsoft.ContainerService/managedClusters/write') } }
            @{ Reason = 'private-endpoint'; Option = @{}; Setting = @{ VaultPublicAccess = 'Disabled' } }
        ) {
            $run = New-AksRun -Option $Option -Setting $Setting
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly $Reason
            $answer.Result.recoveryPoint | Should -BeNullOrEmpty
            $answer.Result.requestedAt | Should -BeNullOrEmpty
            @($answer.Result.cleanupRefs).Count | Should -Be 0
            @($answer.Result.restoredRefs).Count | Should -Be 0
            @(Get-WriteCall -World $run.World).Count | Should -Be 0
            $stage = Assert-ResultAccepted -Result $answer.Result
            $stage.coverage.reason | Should -BeExactly $Reason
        }

        It 'refuses to run in the source CELL group: Assert-NotSourceCellRg is called before any call' {
            $run = New-AksRun
            $run.Context.SourceCellRg = $run.Context.Twin.ResourceGroup
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -Not -BeNullOrEmpty
            @(Get-DataRestoreCallLog -Mock $run.World.Mock).Count | Should -Be 0
        }
    }

    Context 'a failure after each create call: the finally passes the executor the refs created so far, in reverse creation order' {

        It 'ends unavailable(engine-error) with the service code in the detail when the call fails after <Name>, and sends <Deleted>' -ForEach @(
            @{ Name = 'the cluster create'; Put = 'managedClusters/aks-[0-9a-f]{10}\z'; Post = ''; Refs = 'cluster'; Deleted = '' }
            @{ Name = 'the account of the extension'; Put = 'storageAccounts/ste[0-9a-f]{10}\z'; Post = ''; Refs = 'extaccount|cluster'; Deleted = 'DELETE cluster' }
            @{ Name = 'its container'; Put = '/containers/'; Post = ''; Refs = 'extaccount|cluster'; Deleted = 'DELETE extaccount|DELETE cluster' }
            @{ Name = 'the extension'; Put = '/extensions/'; Post = ''; Refs = 'extaccount|cluster'; Deleted = 'DELETE extaccount|DELETE cluster' }
            @{ Name = 'the Trusted Access binding'; Put = '/trustedAccessRoleBindings/'; Post = ''; Refs = 'extaccount|cluster'; Deleted = 'DELETE extaccount|DELETE cluster' }
            @{ Name = 'the restore trigger'; Put = ''; Post = '/restore\z'; Refs = 'extaccount|cluster'; Deleted = 'DELETE roleAssignment|DELETE roleAssignment|DELETE roleAssignment|DELETE extaccount|DELETE cluster' }
        ) {
            $setting = @{ FailStatus = 503; FailCode = 'ServiceUnavailable' }
            if ($Put -ne '') { $setting['FailPut'] = $Put }
            if ($Post -ne '') { $setting['FailPost'] = $Post }
            $run = New-AksRun -Setting $setting
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'engine-error'
            $answer.Result.failure.detail | Should -Match 'ServiceUnavailable'
            $answer.Result.failure.detail | Should -Match '503'
            (@($answer.Result.cleanupRefs | ForEach-Object { Get-WriteWord -Path $_.resourceId }) -join '|') | Should -BeExactly $Refs
            $sent = @(Get-WriteSummary -World $run.World | Where-Object { $_ -match '^DELETE' })
            ($sent -join '|') | Should -BeExactly $Deleted -Because (Get-CallSummary -World $run.World)
            @($answer.Result.restoredRefs).Count | Should -Be 0
            $stage = Assert-ResultAccepted -Result $answer.Result
            $stage.coverage.reason | Should -BeExactly 'engine-error'
        }

        It 'ends unavailable(engine-error) with the registration code in the detail, and does not register a namespace, when a create call is refused because the namespace is not registered' {
            $run = New-AksRun -Setting @{ FailPut = '/extensions/'; FailStatus = 409; FailCode = 'MissingSubscriptionRegistration' }
            $answer = Invoke-AksProvider -Run $run
            $answer.Result.failure.reason | Should -BeExactly 'engine-error'
            $answer.Result.failure.detail | Should -Match 'MissingSubscriptionRegistration'
            @(Get-DataRestoreCallLog -Mock $run.World.Mock | Where-Object { $_.Path -match '(?i)/register|extensionTypes|providers/Microsoft\.KubernetesConfiguration\?' }).Count | Should -Be 0
            $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeFalse
        }

        It 'creates the staging account first and removes it with the rest when the call fails after it, in the vault-tier branch' {
            $run = New-AksRun -At '2026-11-03T12:00:00Z' -Setting @{ Assignments = @((Get-ContributorSeed), (Get-ContributorSeed -For vault)); FailPut = 'managedClusters/aks-[0-9a-f]{10}\z' }
            $answer = Invoke-AksProvider -Run $run -StagingResidue 'none'
            $answer.Result.failure.reason | Should -BeExactly 'engine-error'
            (@($answer.Result.cleanupRefs | ForEach-Object { Get-WriteWord -Path $_.resourceId }) -join '|') | Should -BeExactly 'cluster|staging'
            (@(Get-WriteSummary -World $run.World | Where-Object { $_ -match '^DELETE' }) -join '|') | Should -BeExactly 'DELETE staging'
        }

        It 'ends unavailable(timeout) with the refs, and does not throw, when the deadline passes <When>' -ForEach @(
            @{ When = 'while the cluster is created (the wait ends)'; After = 'managedClusters/aks-[0-9a-f]{10}\z'; Deleted = 'DELETE cluster' }
            @{ When = 'before the next call after the container (the call is refused)'; After = '/containers/'; Deleted = 'DELETE extaccount|DELETE cluster' }
        ) {
            $run = New-AksRun -Setting @{ DeadlineAfterPut = $After }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "a deadline is an unavailable(timeout), never an exception: $($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'timeout'
            (@(Get-WriteSummary -World $run.World | Where-Object { $_ -match '^DELETE' }) -join '|') | Should -BeExactly $Deleted
            $stage = Assert-ResultAccepted -Result $answer.Result
            $stage.coverage.reason | Should -BeExactly 'timeout'
        }
        It 'ends unavailable(engine-error) naming the type of an error that no branch names, never its message, and does not throw, when it stops the run after <Name>; the refs stay in cleanupRefs and what was created is removed' -ForEach @(
            @{ Name = 'the cluster create'; Put = 'managedClusters/aks-[0-9a-f]{10}\z'; Refs = 'cluster'; Deleted = '' }
            @{ Name = 'the account of the extension'; Put = 'storageAccounts/ste[0-9a-f]{10}\z'; Refs = 'extaccount|cluster'; Deleted = 'DELETE cluster' }
            @{ Name = 'its container'; Put = '/containers/'; Refs = 'extaccount|cluster'; Deleted = 'DELETE extaccount|DELETE cluster' }
        ) {
            $run = New-AksRun -Setting @{ ThrowPut = $Put }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "an error is an unavailable(engine-error), never an exception: $($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'engine-error'
            $answer.Result.failure.detail | Should -Match '\(id [A-Za-z0-9_.-]+, type [A-Za-z0-9_]+\)'
            $answer.Result.failure.detail | Should -Not -Match 'secret-text'
            (ConvertTo-Json -InputObject $answer.Result -Depth 12) | Should -Not -Match 'secret-text'
            (@($answer.Result.cleanupRefs | ForEach-Object { Get-WriteWord -Path $_.resourceId }) -join '|') | Should -BeExactly $Refs
            (@(Get-WriteSummary -World $run.World | Where-Object { $_ -match '^DELETE' }) -join '|') | Should -BeExactly $Deleted -Because (Get-CallSummary -World $run.World)
            @($answer.Result.restoredRefs).Count | Should -Be 0
            $stage = Assert-ResultAccepted -Result $answer.Result
            $stage.coverage.reason | Should -BeExactly 'engine-error'
        }

        It 'ends as it would have ended, and does not throw, when the executor itself throws in the finally: the failure of the run is kept, the refs stay in cleanupRefs and no message travels' {
            Mock Invoke-RestoreCleanup { throw 'the executor refused the context: secret-text' }
            $run = New-AksRun -Setting @{ JobStatuses = @('InProgress', 'Failed') }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "the executor is guarded: $($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'engine-error'
            $answer.Result.failure.detail | Should -Match 'Failed'
            (ConvertTo-Json -InputObject $answer.Result -Depth 12) | Should -Not -Match 'secret-text'
            (@($answer.Result.cleanupRefs | ForEach-Object { Get-WriteWord -Path $_.resourceId }) -join '|') | Should -BeExactly 'extaccount|cluster'
            $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeTrue -Because 'the executor removed nothing, so the cluster is still there for the end-of-drill cleanup'
            $stage = Assert-ResultAccepted -Result $answer.Result
            $stage.coverage.reason | Should -BeExactly 'engine-error'
        }

        It 'reports every ref that the finally passed the executor as the finding aks-cleanup-failed with the word cleanup-error, in the order of cleanupRefs, when the executor itself throws: the cleanup did not run, and the result says so' {
            Mock Invoke-RestoreCleanup { throw 'the executor refused the context: secret-text' }
            $run = New-AksRun -Setting @{ JobStatuses = @('InProgress', 'Failed') }
            $answer = Invoke-AksProvider -Run $run
            $answer.Error | Should -BeNullOrEmpty -Because "the executor is guarded: $($answer.Error)"
            $answer.Result.failure.reason | Should -BeExactly 'engine-error'
            $refs = @($answer.Result.cleanupRefs)
            $refs.Count | Should -Be 2
            $found = @($answer.Result.findings | Where-Object { $_.id -ceq 'aks-cleanup-failed' })
            $found.Count | Should -Be $refs.Count -Because 'one finding for every ref that was handed to the executor'
            @($found | ForEach-Object { $_.resourceRef }) | Should -Be @($refs | ForEach-Object { $_.resourceId })
            foreach ($finding in $found) {
                $finding.severity | Should -BeExactly 'high'
                $finding.category | Should -BeExactly 'recovery'
            }
            @($found | ForEach-Object { $_.title }) | Should -Be @($refs | ForEach-Object { 'A resource of this run that was to be removed ({0}) was not removed: cleanup-error.' -f $_.kind })
            (ConvertTo-Json -InputObject $answer.Result -Depth 12) | Should -Not -Match 'secret-text'
            Should -Invoke Invoke-RestoreCleanup -Times 1 -Exactly
            $stage = Assert-ResultAccepted -Result $answer.Result
            $stage.coverage.reason | Should -BeExactly 'engine-error'
        }
    }

    Context 'privacy: a cluster whose API server is public fails closed' {

        It 'ends unavailable(private-endpoint) when the new cluster is public once it is ready, before the extension is installed, and removes the cluster' {
            $run = New-AksRun -Setting @{ ClusterPublic = $true }
            $answer = Invoke-AksProvider -Run $run
            $answer.Result.failure.reason | Should -BeExactly 'private-endpoint'
            @(Get-PutOf -World $run.World -Word 'extension').Count | Should -Be 0
            (Get-WriteSummary -World $run.World) -join '|' | Should -BeExactly 'PUT cluster|DELETE cluster'
            $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeFalse
        }

        It 'ends unavailable(private-endpoint) when the restored cluster is public after the job, and removes it with the rest, the restored ref being none' {
            $run = New-AksRun -Setting @{ PublicAfterRestore = $true }
            $answer = Invoke-AksProvider -Run $run
            $answer.Result.failure.reason | Should -BeExactly 'private-endpoint'
            @($answer.Result.restoredRefs).Count | Should -Be 0
            $run.World.Store.ContainsKey($script:ClusterId.ToLowerInvariant()) | Should -BeFalse
            (Get-WriteSummary -World $run.World)[-2..-1] -join '|' | Should -BeExactly 'DELETE extaccount|DELETE cluster'
        }
    }

    Context '-WhatIf and -Preflight: no write, and the helper that changes real things is never reached' {

        It 'is reached by a normal run, which a default-throwing mock of the helper proves, so the two tests below mean something' {
            Mock Invoke-WithRestoreRole { throw 'the helper was reached' }
            $run = New-AksRun
            $answer = Invoke-AksProvider -Run $run
            $reached = ($null -ne $answer.Error -and "$($answer.Error)" -match 'the helper was reached') -or ($null -ne $answer.Result -and $null -ne $answer.Result.PSObject.Properties['failure'])
            $reached | Should -BeTrue -Because ("the mock must intercept the call of the provider: error [{0}], calls {1}" -f $answer.Error, (Get-CallSummary -World $run.World))
        }

        It 'makes no write and does not reach the helper under -WhatIf, and returns the planned calls as advisory findings aks-backup-restore-plan-1, -2 and so on of severity info, and no other finding' {
            Mock Invoke-WithRestoreRole { throw 'the helper was reached' }
            $run = New-AksRun
            $answer = Invoke-AksProvider -Run $run -Preview
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            @(Get-WriteCall -World $run.World).Count | Should -Be 0
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -PathLike '/providers/Microsoft.Authorization/roleAssignments' -Method 'PUT').Count | Should -Be 0
            $result = $answer.Result
            $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            @($result.restoredRefs).Count | Should -Be 0
            @($result.cleanupRefs).Count | Should -Be 0
            $advisory = @($result.findings | Where-Object { $_.category -ceq 'advisory' })
            $advisory.Count | Should -BeGreaterThan 4
            @($result.findings).Count | Should -Be $advisory.Count -Because 'no other finding is added under -WhatIf'
            (@($advisory | ForEach-Object { $_.id }) -join ',') | Should -BeExactly ((1..$advisory.Count | ForEach-Object { 'aks-backup-restore-plan-' + $_ }) -join ',')
            @($advisory | Where-Object { $_.severity -cne 'info' }).Count | Should -Be 0
            @($advisory | Where-Object { $_.title -cnotmatch '\AWhat if: ' }).Count | Should -Be 0
            $text = (@($advisory | ForEach-Object { $_.title }) -join ' ')
            $text | Should -Match 'cluster'
            $text | Should -Match 'extension'
            $text | Should -Match 'restore'
            $text | Should -Not -Match 'staging'
            [void](Assert-ResultAccepted -Result $result)
        }

        It 'plans the staging account first, one step more, for a vault-tier point under -WhatIf' {
            Mock Invoke-WithRestoreRole { throw 'the helper was reached' }
            $operational = Invoke-AksProvider -Run (New-AksRun) -Preview
            $run = New-AksRun -At '2026-11-03T12:00:00Z' -Setting @{ Assignments = @((Get-ContributorSeed), (Get-ContributorSeed -For vault)) }
            $answer = Invoke-AksProvider -Run $run -Preview -StagingResidue 'none'
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            @(Get-WriteCall -World $run.World).Count | Should -Be 0
            $advisory = @($answer.Result.findings | Where-Object { $_.category -ceq 'advisory' })
            $advisory.Count | Should -Be (@($operational.Result.findings).Count + 1)
            $advisory[0].id | Should -BeExactly 'aks-backup-restore-plan-1'
            $advisory[0].title | Should -Match 'staging'
            [void](Assert-ResultAccepted -Result $answer.Result)
        }

        It 'makes no write and does not reach the helper under -Preflight' {
            Mock Invoke-WithRestoreRole { throw 'the helper was reached' }
            $run = New-AksRun
            $answer = Invoke-AksProvider -Run $run -Preflight
            $answer.Error | Should -BeNullOrEmpty -Because "$($answer.Error)"
            @(Get-WriteCall -World $run.World).Count | Should -Be 0
            @(Get-DataRestoreCallLog -Mock $run.World.Mock -PathLike '/providers/Microsoft.Authorization/roleDefinitions').Count | Should -Be 0 -Because 'a pre-flight of an operational point reads no role by name'
        }
    }

    Context 'a resumed call for the same run' {

        It 'adopts the cluster and the account that the first call made (the proof is the run tag): one cluster, no second ref, no second create' {
            $run = New-AksRun
            $first = Invoke-AksProvider -Run $run
            $first.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
            $refsAfterFirst = @($run.Context.Restore.CleanupRefs).Count
            $second = Invoke-AksProvider -Run $run
            $second.Error | Should -BeNullOrEmpty -Because "$($second.Error)"
            $second.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty -Because (Get-CallSummary -World $run.World)
            @(Get-PutOf -World $run.World -Word 'cluster').Count | Should -Be 1 -Because 'the second call adopts the cluster of this run'
            @(Get-PutOf -World $run.World -Word 'extaccount').Count | Should -Be 1
            @($run.Context.Restore.CleanupRefs).Count | Should -Be $refsAfterFirst
            @($run.World.Store.Keys | Where-Object { $_ -match '/managedclusters/[^/]+$' }).Count | Should -Be 1
        }

        It 'does not adopt a cluster of the name of this run that carries another run tag, and creates nothing more' {
            $run = New-AksRun -SeedCluster -Setting @{}
            $run.World.Store[$script:ClusterId.ToLowerInvariant()]['tags'] = @{ drillId = 'dr-20261107-ffffffff' }
            $answer = Invoke-AksProvider -Run $run
            $answer.Result.failure.reason | Should -BeExactly 'engine-error'
            @(Get-PutOf -World $run.World -Word 'cluster').Count | Should -Be 0
            @($run.World.Deletes).Count | Should -Be 0 -Because 'a resource that is not proven this run''s is not removed either'
        }
    }
}

Describe 'the provider script: rules on its own text (the file is read and parsed, nothing is run)' {

    BeforeAll {
        $script:ProviderTree = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$null, [ref]$null)
        $script:ProviderText = [System.IO.File]::ReadAllText($script:ProviderPath)
    }

    BeforeEach {
        Mock Start-Sleep -ModuleName RestoreProvider { }
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
        Mock Start-Sleep -ModuleName RestoreRole { }
    }

    It 'is ASCII text and parses without an error' {
        $bytes = [System.IO.File]::ReadAllBytes($script:ProviderPath)
        @($bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$null, [ref]$errors)
        @($errors).Count | Should -Be 0
    }

    It 'calls Invoke-RestoreCleanup, and only inside the finally block of a try statement' {
        $calls = @($script:ProviderTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-RestoreCleanup' }, $true))
        $calls.Count | Should -BeGreaterThan 0
        foreach ($call in $calls) {
            $inFinally = $false
            for ($parent = $call.Parent; $null -ne $parent; $parent = $parent.Parent) {
                if ($parent -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $parent.Finally -and $call.Extent.StartOffset -ge $parent.Finally.Extent.StartOffset -and $call.Extent.EndOffset -le $parent.Finally.Extent.EndOffset) { $inFinally = $true }
            }
            $inFinally | Should -BeTrue -Because "the call at line $($call.Extent.StartLineNumber) is not inside a finally block"
        }
    }

    It 'holds no string constant equal to DELETE in any letter case, no Remove- command and no delete wrapper of the stage-module framework or of the shared module: the one delete path is the executor' {
        $words = @($script:ProviderTree.FindAll({ param($node) ($node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) -and $node.Value.Trim() -ieq 'DELETE' }, $true))
        $words.Count | Should -Be 0
        $commands = @($script:ProviderTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        $commands.Count | Should -BeGreaterThan 0
        @($commands | Where-Object { $_ -like 'Remove-*' -or $_ -in @('Invoke-CleanupDelete', 'Invoke-DataRestoreArmDelete', 'az') }).Count | Should -Be 0
    }

    It 'holds no api-version literal: no string that is a date version, and every api-version query is built from a format placeholder' {
        $strings = @($script:ProviderTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))
        @($strings | Where-Object { $_.Value -match '\d{4}-\d{2}-\d{2}' }).Count | Should -Be 0
        $queries = @($strings | Where-Object { $_.Value -match 'api-version=' })
        $queries.Count | Should -BeGreaterThan 0
        @($queries | Where-Object { $_.Value -notmatch 'api-version=\{\d\}' }).Count | Should -Be 0
    }

    It 'holds no GUID literal but the all-zero one, no Write-Host, no empty catch, and no Resource Graph query, registration of a namespace or route of the extension types' {
        $guid = '(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b'
        @([regex]::Matches($script:ProviderText, $guid) | Where-Object { $_.Value -ne '00000000-0000-0000-0000-000000000000' }).Count | Should -Be 0
        $commands = @($script:ProviderTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        @($commands | Where-Object { $_ -ieq 'Write-Host' -or $_ -ieq 'Invoke-ScanAzGraph' -or $_ -like 'Register-*' }).Count | Should -Be 0
        @($script:ProviderTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] -and $node.Body.Statements.Count -eq 0 }, $true)).Count | Should -Be 0
        $strings = @($script:ProviderTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))
        @($strings | Where-Object { $_.Value -match '(?i)extensionTypes|aks-extension-types|/register|ResourceGraph' }).Count | Should -Be 0
    }

    It 'holds nothing that depends on the culture or the time zone of the machine: no ToLower, ToUpper or ToLocalTime call, no culture-bound string comparison, and only the date styles AssumeUniversal and RoundtripKind' {
        $calls = @($script:ProviderTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and @('ToLower', 'ToUpper', 'ToLocalTime') -ccontains $node.Member.Value }, $true))
        $calls.Count | Should -Be 0
        $members = @($script:ProviderTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.MemberExpressionAst] -and $node -isnot [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Expression -is [System.Management.Automation.Language.TypeExpressionAst] -and $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true))
        $members.Count | Should -BeGreaterThan 0
        @($members | Where-Object { $_.Expression.TypeName.FullName -match 'StringComparison$' -and $_.Member.Value -match '^CurrentCulture' }).Count | Should -Be 0
        $styles = @($members | Where-Object { $_.Expression.TypeName.FullName -match 'DateTimeStyles$' } | ForEach-Object { $_.Member.Value } | Sort-Object -Unique)
        ($styles -join ',') | Should -BeExactly 'AssumeUniversal,RoundtripKind'
    }

    It 'reads each option with a literal key and never passes $Options whole: the keys are the eight options of the descriptor and no other' {
        $uses = @($script:ProviderTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -ieq 'Options' }, $true))
        $uses.Count | Should -BeGreaterThan 0
        $keys = [System.Collections.Generic.List[string]]::new()
        foreach ($use in $uses) {
            if ($use.Parent -is [System.Management.Automation.Language.ParameterAst]) { continue }
            $indexed = $use.Parent -is [System.Management.Automation.Language.IndexExpressionAst] -and [object]::ReferenceEquals($use.Parent.Target, $use) -and $use.Parent.Index -is [System.Management.Automation.Language.StringConstantExpressionAst]
            $indexed | Should -BeTrue -Because "line $($use.Extent.StartLineNumber): $($use.Parent.Extent.Text)"
            $keys.Add($use.Parent.Index.Value)
        }
        (@($keys | Sort-Object -Unique) -join ',') | Should -BeExactly 'backupVaultId,clusterIdentityId,includeAzureFiles,nodeSubnetId,nodeVmSize,pollSeconds,sourceResourceId,timeoutMinutes'
    }

    It 'holds the Azure Files sentence as exactly one string constant, the value of $AzureFilesSentence, and it is the one sentence of the provider, with no full stop' {
        $sentence = $script:Sentence
        $sentence | Should -BeExactly 'Azure Files volumes restore only within the same subscription and region'
        $found = @($script:ProviderTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -ceq $sentence }, $true))
        $found.Count | Should -Be 1
        $found[0].Parent | Should -BeOfType ([System.Management.Automation.Language.CommandExpressionAst])
        $assignment = $found[0].Parent.Parent
        $assignment | Should -BeOfType ([System.Management.Automation.Language.AssignmentStatementAst])
        $assignment.Left.VariablePath.UserPath | Should -BeExactly 'AzureFilesSentence'
    }

    It 'asks Assert-DataRestoreWriteTarget for each PUT before it is sent: a refusal stops the run before any write and ends it as unavailable(engine-error) naming the id of the refusal and not its message' {
        Mock Assert-DataRestoreWriteTarget { throw [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('the write target was refused'), 'DataRestoreWriteRefused', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null) }
        $run = New-AksRun
        $answer = Invoke-AksProvider -Run $run
        $answer.Error | Should -BeNullOrEmpty -Because "a refusal is an unavailable(engine-error), never an exception: $($answer.Error)"
        $answer.Result.failure.reason | Should -BeExactly 'engine-error'
        $answer.Result.failure.detail | Should -Match 'id DataRestoreWriteRefused'
        $answer.Result.failure.detail | Should -Not -Match 'the write target was refused'
        @(Get-WriteCall -World $run.World).Count | Should -Be 0
        [void](Assert-ResultAccepted -Result $answer.Result)
    }

    It 'refuses a restore trigger that is not addressed to the restore of the instance that options.sourceResourceId names (any letter case is the same path) and an instance id of another type: the guard of the one write that leaves the twin, loaded from the file by its AST' {
        $wanted = 'Test-AksSameText', 'ConvertFrom-AksResourceId', 'Test-AksResourceType', 'Assert-AksRestoreTarget'
        $definitions = @($script:ProviderTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $wanted -ccontains $node.Name }, $true) | ForEach-Object { $_.Extent.Text })
        $definitions.Count | Should -Be 4
        $guard = [scriptblock]::Create('param($Path, $Plan)' + "`n" + '$InstanceType = ''Microsoft.DataProtection/backupVaults/backupInstances''' + "`n" + ($definitions -join "`n") + "`nAssert-AksRestoreTarget -Path `$Path -Plan `$Plan")
        $plan = [pscustomobject]@{ Option = [pscustomobject]@{ SourceId = $script:InstanceId } }
        { & $guard ($script:InstanceId + '/restore') $plan } | Should -Not -Throw
        { & $guard (($script:InstanceId + '/restore').ToUpperInvariant()) $plan } | Should -Not -Throw
        foreach ($path in @(($script:VaultId + '/restore'), ($script:InstanceId + '/restore/x'), ($script:InstanceId + '/'), ($script:SourceClusterId + '/restore'), $script:InstanceId)) {
            { & $guard $path $plan } | Should -Throw -ErrorId 'AksRestoreTargetRefused' -Because "the path $path"
        }
        $vaultPlan = [pscustomobject]@{ Option = [pscustomobject]@{ SourceId = $script:VaultId } }
        { & $guard ($script:VaultId + '/restore') $vaultPlan } | Should -Throw -ErrorId 'AksRestoreTargetRefused' -Because 'the id is a vault and not an instance'
    }

    It 'sends a write only from two places, the PUT of Invoke-AksPut and the one POST of the restore trigger, and Invoke-AksRestoreAndWait calls Assert-AksRestoreTarget before that POST' {
        $send = @($script:ProviderTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-ScanAzRest' -and $node.Extent.Text -match '-Method\s+(PUT|POST|PATCH|DELETE)\b' }, $true))
        $owner = { param($node) for ($parent = $node.Parent; $null -ne $parent; $parent = $parent.Parent) { if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $parent.Name } } }
        (@($send | ForEach-Object { '{0} {1}' -f (& $owner $_), ($_.Extent.Text -replace '(?s).*-Method\s+(\w+).*', '$1') } | Sort-Object) -join ',') | Should -BeExactly 'Invoke-AksPut PUT,Invoke-AksRestoreAndWait POST'
        $trigger = @($script:ProviderTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-AksRestoreAndWait' }, $true))
        $trigger.Count | Should -Be 1
        $guards = @($trigger[0].FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Assert-AksRestoreTarget' }, $true))
        $guards.Count | Should -Be 1
        $post = @($send | Where-Object { $_.Extent.Text -match '-Method\s+POST\b' })
        $post.Count | Should -Be 1
        $guards[0].Extent.StartOffset | Should -BeLessThan $post[0].Extent.StartOffset
    }
}

Describe 'the pure helpers of the provider, by their own contract (each one loaded from the file by its AST: nothing else of the script is defined and nothing is run)' {

    BeforeAll {
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$null, [ref]$null)
        $constants = 'ArmHost', 'DetailLimit'
        $functions = 'Test-AksSameText', 'ConvertTo-AksRegion', 'ConvertTo-AksInstant', 'ConvertFrom-AksResourceId', 'ConvertFrom-AksNextLink', 'Get-AksFailure'
        $assignments = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $constants -ccontains $node.Left.VariablePath.UserPath }, $true) | ForEach-Object { $_.Extent.Text })
        $definitions = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $functions -ccontains $node.Name }, $true) | ForEach-Object { $_.Extent.Text })
        if ($assignments.Count -ne $constants.Count -or $definitions.Count -ne $functions.Count) { throw 'the provider no longer holds the constants and the helpers that these tests load by name' }
        $script:HelperPrefix = ($assignments -join "`n") + "`n" + ($definitions -join "`n") + "`n"

        # One statement of the provider's own helpers, run in a scope of its own that holds only those definitions.
        function Invoke-AksHelper {
            param([Parameter(Mandatory)][string]$Statement, [object[]]$Argument = @())
            & ([scriptblock]::Create($script:HelperPrefix + $Statement)) @Argument
        }

        # A valid resource id of exactly this length: nested children whose names are the longest that a segment may have.
        function Get-AksLongId {
            param([Parameter(Mandatory)][int]$Length)
            $id = "/subscriptions/$script:Sub/resourceGroups/rg-x/providers/Microsoft.Test/t0/" + ('n' * 253)
            $pair = 1
            while (($id.Length + 5) -lt $Length) {
                $room = $Length - $id.Length - 4
                $id += "/t$pair/" + ('n' * [math]::Min(253, $room))
                $pair++
            }
            $id
        }
    }

    It 'compares text by ordinal letters, so that the culture of the machine changes no answer: the Turkish dotted and dotless i included' {
        $turkish = $null
        try { $turkish = [System.Globalization.CultureInfo]::GetCultureInfo('tr-TR') }
        catch { $turkish = $null }
        if ($null -eq $turkish) { Set-ItResult -Skipped -Because 'this runtime has no culture data for tr-TR'; return }
        $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $turkish
            $same = Invoke-AksHelper -Statement 'Test-AksSameText -Left $args[0] -Right $args[1]' -Argument @('MICROSOFT.CONTAINERSERVICE/MANAGEDCLUSTERS', 'microsoft.containerservice/managedclusters')
            $other = Invoke-AksHelper -Statement 'Test-AksSameText -Left $args[0] -Right $args[1]' -Argument @('MICROSOFT.CONTAINERSERVICE', 'microsoft.containerservices')
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved }
        $same | Should -BeTrue
        $other | Should -BeFalse
    }

    It 'writes a region as the service does, from <Case>' -ForEach @(
        @{ Case = 'the lower case word'; Text = 'westus'; Written = 'westus' }
        @{ Case = 'the display name with a space'; Text = 'West US'; Written = 'westus' }
        @{ Case = 'upper case with spaces and a digit'; Text = 'WEST US 3'; Written = 'westus3' }
        @{ Case = 'the shortest word, of 2 characters'; Text = 'ab'; Written = 'ab' }
        @{ Case = 'a word of 1 character, which is none'; Text = 'a'; Written = '' }
        @{ Case = 'the longest word, of 40 characters'; Text = ('a' * 40); Written = ('a' * 40) }
        @{ Case = 'a word of 41 characters, which is none'; Text = ('a' * 41); Written = '' }
        @{ Case = 'a dash, which no region has'; Text = 'west-us'; Written = '' }
        @{ Case = 'a character that is not ASCII'; Text = ('west' + [char]0x00FC + 's'); Written = '' }
        @{ Case = 'blank text'; Text = '   '; Written = '' }
    ) {
        $value = Invoke-AksHelper -Statement 'ConvertTo-AksRegion -Value $args[0]' -Argument @($Text)
        if ($Written -ceq '') { $value | Should -BeNullOrEmpty } else { $value | Should -BeExactly $Written }
    }

    It 'writes no region for a value that is not text' {
        Invoke-AksHelper -Statement 'ConvertTo-AksRegion -Value $args[0]' -Argument @(42) | Should -BeNullOrEmpty
        Invoke-AksHelper -Statement 'ConvertTo-AksRegion -Value $null' | Should -BeNullOrEmpty
    }

    It 'reads a time that a service answers as UTC: <Case>' -ForEach @(
        @{ Case = 'text with Z'; Text = '2026-11-10T02:00:00Z'; Utc = '2026-11-10T02:00:00.0000000Z' }
        @{ Case = 'text with a positive offset'; Text = '2026-11-10T04:00:00+02:00'; Utc = '2026-11-10T02:00:00.0000000Z' }
        @{ Case = 'text with a negative offset'; Text = '2026-11-10T02:00:00-08:00'; Utc = '2026-11-10T10:00:00.0000000Z' }
        @{ Case = 'text with no zone, which is UTC and never the local time of the machine'; Text = '2026-11-10T02:00:00'; Utc = '2026-11-10T02:00:00.0000000Z' }
    ) {
        $value = Invoke-AksHelper -Statement 'ConvertTo-AksInstant -Value $args[0]' -Argument @($Text)
        $value.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $value.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture) | Should -BeExactly $Utc
    }

    It 'reads a date of no kind as UTC, a local date as the same instant, an offset date as its UTC time, and nothing else as a time' {
        $unspecified = [datetime]::SpecifyKind([datetime]'2026-11-10T02:00:00', [System.DateTimeKind]::Unspecified)
        $local = [datetime]::SpecifyKind([datetime]'2026-11-10T02:00:00', [System.DateTimeKind]::Local)
        $offset = [datetimeoffset]::new(2026, 11, 10, 4, 0, 0, [timespan]::FromHours(2))
        $first = Invoke-AksHelper -Statement 'ConvertTo-AksInstant -Value $args[0]' -Argument @($unspecified)
        $first.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $first.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture) | Should -BeExactly '2026-11-10T02:00:00.0000000Z'
        $second = Invoke-AksHelper -Statement 'ConvertTo-AksInstant -Value $args[0]' -Argument @($local)
        $second.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $second | Should -Be $local.ToUniversalTime()
        $third = Invoke-AksHelper -Statement 'ConvertTo-AksInstant -Value $args[0]' -Argument @($offset)
        $third.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture) | Should -BeExactly '2026-11-10T02:00:00.0000000Z'
        foreach ($bad in @('not a time', '', 42)) { Invoke-AksHelper -Statement 'ConvertTo-AksInstant -Value $args[0]' -Argument @($bad) | Should -BeNullOrEmpty -Because "the value $bad" }
    }

    It 'reads an Azure resource id of at most 2048 characters: one of <Length> characters is <Verdict>' -ForEach @(
        @{ Length = 2048; Verdict = 'read' }
        @{ Length = 2049; Verdict = 'refused' }
    ) {
        $id = Get-AksLongId -Length $Length
        $id.Length | Should -Be $Length
        $parts = Invoke-AksHelper -Statement 'ConvertFrom-AksResourceId -ResourceId $args[0]' -Argument @($id)
        if ($Verdict -ceq 'read') {
            $parts.Subscription | Should -BeExactly $script:Sub
            $parts.Group | Should -BeExactly 'rg-x'
            $parts.Type | Should -Match '^Microsoft\.Test/t0/t1/'
        }
        else { $parts | Should -BeNullOrEmpty }
    }

    It 'reads a segment of an id only when it has from 1 to 253 characters of the set of the service: <Case> is <Verdict>' -ForEach @(
        @{ Case = 'a name of 253 characters'; Name = ('n' * 253); Verdict = 'read' }
        @{ Case = 'a name of 254 characters'; Name = ('n' * 254); Verdict = 'refused' }
        @{ Case = 'a name with dots, parentheses, dashes and underscores'; Name = 'rg.x_(1)-y'; Verdict = 'read' }
        @{ Case = 'a name with a semicolon'; Name = 'rg;x'; Verdict = 'refused' }
        @{ Case = 'a name with a space'; Name = 'rg x'; Verdict = 'refused' }
        @{ Case = 'a name with a percent sign'; Name = 'rg%41'; Verdict = 'refused' }
        @{ Case = 'a name of dots only'; Name = '..'; Verdict = 'refused' }
    ) {
        $id = "/subscriptions/$script:Sub/resourceGroups/$Name/providers/Microsoft.Test/things/thing-1"
        $parts = Invoke-AksHelper -Statement 'ConvertFrom-AksResourceId -ResourceId $args[0]' -Argument @($id)
        if ($Verdict -ceq 'read') { $parts.Group | Should -BeExactly $Name } else { $parts | Should -BeNullOrEmpty }
    }

    It 'reads the fixed words of an id in any letter case, and refuses an id that is <Case>' -ForEach @(
        @{ Case = 'one whose subscription is not a GUID'; Id = '/subscriptions/not-a-guid/resourceGroups/rg-x/providers/Microsoft.Test/things/thing-1' }
        @{ Case = 'one with no providers segment'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-x/things/thing-1/more/x' }
        @{ Case = 'one with a type and no name'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-x/providers/Microsoft.Test/things' }
        @{ Case = 'text that is not an id'; Id = 'thing-1' }
    ) {
        $good = '/SUBSCRIPTIONS/' + $script:Sub + '/RESOURCEGROUPS/rg-x/PROVIDERS/Microsoft.Test/things/thing-1'
        $parts = Invoke-AksHelper -Statement 'ConvertFrom-AksResourceId -ResourceId $args[0]' -Argument @($good)
        $parts.Name | Should -BeExactly 'thing-1'
        $parts.Type | Should -BeExactly 'Microsoft.Test/things'
        Invoke-AksHelper -Statement 'ConvertFrom-AksResourceId -ResourceId $args[0]' -Argument @($Id) | Should -BeNullOrEmpty
    }

    It 'follows a next link only on the ARM host, over https, with no user name and no port, under the first path and with the api-version of the first request: <Case> is <Verdict>' -ForEach @(
        @{ Case = 'a link that qualifies'; Link = 'https://management.azure.com/first/path/items?api-version=2024-09-01&%24skiptoken=p2'; Verdict = 'followed' }
        @{ Case = 'another api-version'; Link = 'https://management.azure.com/first/path/items?api-version=2099-01-01&%24skiptoken=p2'; Verdict = 'refused' }
        @{ Case = 'no api-version'; Link = 'https://management.azure.com/first/path/items?%24skiptoken=p2'; Verdict = 'refused' }
        @{ Case = 'a user name'; Link = 'https://user@management.azure.com/first/path/items?api-version=2024-09-01&%24skiptoken=p2'; Verdict = 'refused' }
        @{ Case = 'a port'; Link = 'https://management.azure.com:8443/first/path/items?api-version=2024-09-01&%24skiptoken=p2'; Verdict = 'refused' }
        @{ Case = 'a parameter with no value'; Link = 'https://management.azure.com/first/path/items?api-version=2024-09-01&flag'; Verdict = 'refused' }
    ) {
        $follow = Invoke-AksHelper -Statement 'ConvertFrom-AksNextLink -NextLink $args[0] -FirstPath $args[1] -ApiVersion $args[2]' -Argument @($Link, '/first/path/items', '2024-09-01')
        if ($Verdict -ceq 'followed') {
            $follow.Path | Should -BeExactly '/first/path/items'
            $follow.UriParameter['$skiptoken'] | Should -BeExactly 'p2'
            $follow.UriParameter.ContainsKey('api-version') | Should -BeFalse
        }
        else { $follow | Should -BeNullOrEmpty }
    }

    It 'cuts the detail of a failure at DetailLimit characters, keeps the reason, and leaves a shorter detail as it is' {
        $limit = [int](Invoke-AksHelper -Statement '$DetailLimit')
        $limit | Should -BeGreaterThan 0
        $long = Invoke-AksHelper -Statement 'Get-AksFailure -Reason ''engine-error'' -Detail $args[0]' -Argument @(('d' * ($limit + 100)))
        $long.reason | Should -BeExactly 'engine-error'
        $long.detail.Length | Should -Be $limit
        $exact = Invoke-AksHelper -Statement 'Get-AksFailure -Reason ''engine-error'' -Detail $args[0]' -Argument @(('d' * $limit))
        $exact.detail.Length | Should -Be $limit
        (Invoke-AksHelper -Statement 'Get-AksFailure -Reason ''role'' -Detail $args[0]' -Argument @('short text')).detail | Should -BeExactly 'short text'
    }
}

Describe 'the descriptor aks-backup-restore.json (the stage-descriptor contract), synthetic world for the runs it is compared with' {

    BeforeAll {
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -AsHashtable
        $script:Registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:RegistryPath)) -AsHashtable
    }

    BeforeEach {
        Mock Start-Sleep -ModuleName RestoreProvider { }
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
        Mock Start-Sleep -ModuleName RestoreRole { }
    }

    It 'validates against the stage-descriptor schema of stage-module-descriptor.schema.json' {
        $schemaText = [System.IO.File]::ReadAllText($script:DescriptorSchemaPath)
        $errors = $null
        $valid = Test-Json -Json $script:DescriptorText -Schema $schemaText -ErrorAction SilentlyContinue -ErrorVariable errors
        $valid | Should -BeTrue -Because (@($errors | ForEach-Object { $_.ToString() }) -join '; ')
    }

    It 'carries the table of the descriptor: a restore provider of group data-service-restore, tier P3, native, general availability, in development, for containers, with no score weight and no egress' {
        $d = $script:Descriptor
        $d['id'] | Should -BeExactly 'aks-backup-restore'
        $d['tier'] | Should -BeExactly 'P3'
        $d['group'] | Should -BeExactly 'data-service-restore'
        $d['status'] | Should -BeExactly 'in-development'
        $d['stage'] | Should -BeExactly 'restore'
        $d['class'] | Should -BeExactly 'restore-provider'
        $d['maturity'] | Should -BeExactly 'ga'
        $d['native'] | Should -BeTrue
        @($d['appliesTo']) -join ',' | Should -BeExactly 'container'
        $d['verdictSource'] | Should -BeExactly 'control-plane'
        $d['weight'] | Should -Be 0
        @($d['egress']).Count | Should -Be 0
        @($d['retires']).Count | Should -Be 0
        $d['billing']['model'] | Should -BeExactly 'episodic'
        $d['billing']['unit'] | Should -BeExactly 'restore'
        $d['billing']['notes'] | Should -Match 'node'
        $d['implementation']['script'] | Should -BeExactly 'aks-backup-restore.ps1'
        Test-Path -LiteralPath (Join-Path $script:RestoreFolder ([string]$d['implementation']['script'])) -PathType Leaf | Should -BeTrue
    }

    It 'lists docs as exactly the four surface ids, and never a sentence' {
        @($script:Descriptor['docs']) -join ',' | Should -BeExactly 'S01,S05,S06,S12'
    }

    It 'is disabled, advisory and not required in every one of the five CELL types (a cluster bills node VMs until it is removed)' {
        $cells = $script:Descriptor['defaults']['byCellType']
        (@($cells.Keys | Sort-Object) -join ',') | Should -BeExactly 'analytics,forensic,recovery-twin-ephemeral,recovery-twin-persistent,validation-twin'
        foreach ($name in @($cells.Keys)) {
            $cells[$name]['enabled'] | Should -BeFalse -Because $name
            $cells[$name]['mode'] | Should -BeExactly 'advisory' -Because $name
            $cells[$name]['required'] | Should -BeFalse -Because $name
        }
    }

    It 'ends the displayName with the qualifier (the qualifier is 44 characters with its space), has at most 60 characters, and shortens the base name and never the qualifier' {
        $name = [string]$script:Descriptor['displayName']
        $qualifier = ' (Azure Files: same subscription and region)'
        $qualifier.Length | Should -Be 44
        $name.EndsWith($qualifier, [System.StringComparison]::Ordinal) | Should -BeTrue
        $name.Length | Should -BeLessOrEqual 60
        ($name.Length - $qualifier.Length) | Should -BeGreaterThan 0
        ($name.Length - $qualifier.Length) | Should -BeLessOrEqual 16
    }

    It 'lists one prerequisite for each check of the pre-flight, in the order of the checks, with their kinds and a description each' {
        $run = New-AksRun
        $answer = Invoke-AksProvider -Run $run -Preflight
        $checks = @($answer.Result.checks | ForEach-Object { $_.id })
        $ids = @($script:Descriptor['prerequisites'] | ForEach-Object { $_['id'] } | Where-Object { $_ -cne 'backup-provider' })
        ($ids -join ',') | Should -BeExactly ($checks -join ',')
        $kinds = @{ 'backup-provider' = 'customer-config'; 'role' = 'rbac'; 'region' = 'region'; 'quota' = 'quota'; 'target-vnet' = 'network'; 'private-endpoint' = 'network'; 'private-dns' = 'network'; 'target-group' = 'customer-config'; 'retention' = 'customer-config'; 'customer-config' = 'customer-config'; 'csr-constraint' = 'customer-config' }
        foreach ($prerequisite in @($script:Descriptor['prerequisites'])) {
            $prerequisite['kind'] | Should -BeExactly $kinds[[string]$prerequisite['id']] -Because $prerequisite['id']
            ([string]$prerequisite['description']).Length | Should -BeGreaterThan 20 -Because $prerequisite['id']
        }
    }

    It 'starts the description of csr-constraint with the Azure Files sentence and then lists the other documented limits' {
        $description = [string](@($script:Descriptor['prerequisites'] | Where-Object { $_['id'] -ceq 'csr-constraint' })[0]['description'])
        $description.StartsWith($script:Sentence, [System.StringComparison]::Ordinal) | Should -BeTrue
        $description | Should -Match 'SMB shares only, publicly reachable shares only, at most 25,000 files'
    }

    It 'names both Contributor roles in the description of role, with the agreed words, and says what the system-assigned identity means' {
        $description = [string](@($script:Descriptor['prerequisites'] | Where-Object { $_['id'] -ceq 'role' })[0]['description'])
        $description | Should -Match ([regex]::Escape('granted by the operator and verified; Forge never grants it'))
        ([regex]::Matches($description, 'Contributor')).Count | Should -BeGreaterOrEqual 2
        $description | Should -Match 'snapshot'
        $description | Should -Match 'staging'
        $description | Should -Match 'options\.clusterIdentityId'
    }

    It 'lists the reasons beyond the prerequisites as timeout and engine-error, and every reason that the provider can return is a prerequisite or one of them and is in the canonical registry' {
        @($script:Descriptor['reasons']) -join ',' | Should -BeExactly 'timeout,engine-error'
        $registry = @($script:Registry['unavailableReasons'])
        $allowed = @(@($script:Descriptor['prerequisites'] | ForEach-Object { $_['id'] }) + @($script:Descriptor['reasons']))
        foreach ($reason in @($allowed | Where-Object { $_ -cne 'backup-provider' })) { $registry | Should -Contain $reason }
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$null, [ref]$null)
        $emitted = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        $tokenParameter = @{ 'Get-AksFailure' = 'Reason'; 'ConvertTo-AksCheck' = 'Id'; 'Get-AksPlanFailure' = 'Id' }
        foreach ($call in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $tokenParameter.ContainsKey([string]$node.GetCommandName()) }, $true))) {
            $elements = @($call.CommandElements)
            for ($position = 0; $position -lt $elements.Count - 1; $position++) {
                $element = $elements[$position]
                if ($element -is [System.Management.Automation.Language.CommandParameterAst] -and $element.ParameterName -ieq $tokenParameter[[string]$call.GetCommandName()] -and $elements[$position + 1] -is [System.Management.Automation.Language.StringConstantExpressionAst]) { [void]$emitted.Add($elements[$position + 1].Value) }
            }
        }
        $emitted.Count | Should -BeGreaterThan 8
        foreach ($reason in @($emitted)) { $allowed | Should -Contain $reason }
    }

    It 'lists the eight options in a closed typed schema, with the documented defaults and no remediation default, and the provider reads those eight' {
        $options = $script:Descriptor['options']
        $options['defaults'].ContainsKey('remediation') | Should -BeFalse
        $options['defaults']['pollSeconds'] | Should -Be 30
        $options['defaults']['timeoutMinutes'] | Should -Be 360
        $options['defaults']['includeAzureFiles'] | Should -BeTrue
        $schema = $options['schema']
        $schema['type'] | Should -BeExactly 'object'
        $schema['additionalProperties'] | Should -BeFalse
        (@($schema['properties'].Keys | Sort-Object) -join ',') | Should -BeExactly 'backupVaultId,clusterIdentityId,includeAzureFiles,nodeSubnetId,nodeVmSize,pollSeconds,sourceResourceId,timeoutMinutes'
        foreach ($name in 'sourceResourceId', 'backupVaultId', 'nodeVmSize', 'nodeSubnetId', 'clusterIdentityId') { $schema['properties'][$name]['type'] | Should -BeExactly 'string' -Because $name }
        $schema['properties']['includeAzureFiles']['type'] | Should -BeExactly 'boolean'
        $schema['properties']['pollSeconds']['type'] | Should -BeExactly 'number'
        $schema['properties']['timeoutMinutes']['type'] | Should -BeExactly 'integer'
    }

    It 'agrees with the pre-flight of the provider on the typed options, but for the one minimum that the schema fixes (pollSeconds 1 in the schema, 0 in the script, so that tests poll fast): <Name> is <SchemaVerdict> for the schema and <ProviderVerdict> for the check customer-config' -ForEach @(
        @{ Name = 'pollSeconds 0'; Option = @{ pollSeconds = 0 }; Schema = $false; Provider = $true; SchemaVerdict = 'invalid'; ProviderVerdict = 'valid' }
        @{ Name = 'pollSeconds 1'; Option = @{ pollSeconds = 1 }; Schema = $true; Provider = $true; SchemaVerdict = 'valid'; ProviderVerdict = 'valid' }
        @{ Name = 'pollSeconds 3600'; Option = @{ pollSeconds = 3600 }; Schema = $true; Provider = $true; SchemaVerdict = 'valid'; ProviderVerdict = 'valid' }
        @{ Name = 'pollSeconds 3601'; Option = @{ pollSeconds = 3601 }; Schema = $false; Provider = $false; SchemaVerdict = 'invalid'; ProviderVerdict = 'invalid' }
        @{ Name = 'pollSeconds -1'; Option = @{ pollSeconds = -1 }; Schema = $false; Provider = $false; SchemaVerdict = 'invalid'; ProviderVerdict = 'invalid' }
        @{ Name = 'pollSeconds as text'; Option = @{ pollSeconds = 'ten' }; Schema = $false; Provider = $false; SchemaVerdict = 'invalid'; ProviderVerdict = 'invalid' }
        @{ Name = 'timeoutMinutes 1'; Option = @{ timeoutMinutes = 1 }; Schema = $true; Provider = $true; SchemaVerdict = 'valid'; ProviderVerdict = 'valid' }
        @{ Name = 'timeoutMinutes 1440'; Option = @{ timeoutMinutes = 1440 }; Schema = $true; Provider = $true; SchemaVerdict = 'valid'; ProviderVerdict = 'valid' }
        @{ Name = 'timeoutMinutes 0'; Option = @{ timeoutMinutes = 0 }; Schema = $false; Provider = $false; SchemaVerdict = 'invalid'; ProviderVerdict = 'invalid' }
        @{ Name = 'timeoutMinutes 1441'; Option = @{ timeoutMinutes = 1441 }; Schema = $false; Provider = $false; SchemaVerdict = 'invalid'; ProviderVerdict = 'invalid' }
        @{ Name = 'timeoutMinutes 1.5'; Option = @{ timeoutMinutes = 1.5 }; Schema = $false; Provider = $false; SchemaVerdict = 'invalid'; ProviderVerdict = 'invalid' }
        @{ Name = 'includeAzureFiles false'; Option = @{ includeAzureFiles = $false }; Schema = $true; Provider = $true; SchemaVerdict = 'valid'; ProviderVerdict = 'valid' }
        @{ Name = 'includeAzureFiles as text'; Option = @{ includeAzureFiles = 'no' }; Schema = $false; Provider = $false; SchemaVerdict = 'invalid'; ProviderVerdict = 'invalid' }
        @{ Name = 'an empty nodeVmSize'; Option = @{ nodeVmSize = '' }; Schema = $false; Provider = $false; SchemaVerdict = 'invalid'; ProviderVerdict = 'invalid' }
    ) {
        $schemaText = ConvertTo-Json -InputObject $script:Descriptor['options']['schema'] -Depth 20
        $bySchema = Test-Json -Json (ConvertTo-Json -InputObject $Option -Depth 5) -Schema $schemaText -ErrorAction SilentlyContinue
        $bySchema | Should -Be $Schema -Because 'the schema'
        $run = New-AksRun -Option $Option
        $answer = Invoke-AksProvider -Run $run -Preflight
        $check = Get-AksCheck -Answer $answer.Result -Id 'customer-config'
        ($check.state -ceq 'pass') | Should -Be $Provider -Because ('the check customer-config: ' + (Get-CheckSummary -Answer $answer.Result))
    }

    It 'pins the maxima of the script to the maxima of its schema, and the minimum of pollSeconds to 1 in the schema (the operator''s contract) and of timeoutMinutes to above 0' {
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$null, [ref]$null)
        $constant = @{}
        foreach ($assignment in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and @('MaxPollSeconds', 'MaxTimeoutMinutes') -ccontains $node.Left.VariablePath.UserPath }, $true))) {
            $constant[$assignment.Left.VariablePath.UserPath] = [double]$assignment.Right.Expression.Value
        }
        $constant.Count | Should -Be 2
        $property = $script:Descriptor['options']['schema']['properties']
        $property['pollSeconds']['maximum'] | Should -Be $constant['MaxPollSeconds']
        $property['pollSeconds']['minimum'] | Should -Be 1
        $property['timeoutMinutes']['maximum'] | Should -Be $constant['MaxTimeoutMinutes']
        $property['timeoutMinutes']['minimum'] | Should -Be 1 -Because 'an integer above 0'
    }

    It 'lists identityRoles that the role helper accepts: no role of its refusal list, only the scopes twin-rg, storage and vault, a reason each, and the Contributor roles are none of them' {
        $roles = @($script:Descriptor['identityRoles'])
        $roles.Count | Should -BeGreaterThan 0
        $refused = @('Owner', 'Contributor', 'User Access Administrator', 'Role Based Access Control Administrator', 'Security Admin')
        foreach ($role in $roles) {
            $refused | Should -Not -Contain $role['name']
            @('twin-rg', 'storage', 'vault') | Should -Contain $role['scope']
            $role['kind'] | Should -BeExactly 'builtin'
            ([string]$role['reason']).Length | Should -BeGreaterThan 20
        }
        $plan = @(Get-RestoreRolePlan -Descriptor @($script:Descriptor) -EnabledProviderId @('aks-backup-restore'))
        $plan.Count | Should -Be $roles.Count
        @($plan | Where-Object { $_.Role -ceq 'Reader' })[0].Lifetime | Should -BeExactly 'run'
        @($roles | Where-Object { $_['scope'] -ceq 'vault' }).Count | Should -Be 1 -Because 'the restore trigger needs one standing role of the customer on the vault, which the pre-flight verifies'
    }

    It 'lists, for the helper, exactly the roles that the runs give through it (both tiers) with the scope kind that each is given at, and never one at a scope kind that it does not list' {
        $operational = New-AksRun
        [void](Invoke-AksProvider -Run $operational)
        $vaultTier = New-AksRun -At '2026-11-03T12:00:00Z' -Setting @{ Assignments = @((Get-ContributorSeed), (Get-ContributorSeed -For vault)) }
        [void](Invoke-AksProvider -Run $vaultTier -StagingResidue 'none')
        $given = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($run in @($operational, $vaultTier)) {
            $nameOf = @{}
            foreach ($roleName in @($run.World.RoleGuid.Keys)) { $nameOf[[string]$run.World.RoleGuid[$roleName]] = $roleName }
            foreach ($grant in @(Get-RoleGrant -World $run.World)) {
                $scopeKind = $(if ($grant.Scope -match '/storageAccounts/[^/]+\z') { 'storage' } else { 'twin-rg' })
                [void]$given.Add(('{0}|{1}' -f $nameOf[$grant.Role], $scopeKind))
            }
        }
        $listed = @($script:Descriptor['identityRoles'] | Where-Object { $_['scope'] -cne 'vault' } | ForEach-Object { '{0}|{1}' -f $_['name'], $_['scope'] })
        (@($given | Sort-Object) -join ';') | Should -BeExactly (@($listed | Sort-Object) -join ';')
    }
}

Describe 'the call set callset.json: every call of a healthy run and of its end-of-drill cleanup, in the style of the RBAC action map (synthetic world)' {

    BeforeEach {
        Mock Start-Sleep -ModuleName RestoreProvider { }
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { }
        Mock Start-Sleep -ModuleName RestoreRole { }
    }

    It 'turns a call into its pattern: a leading star, the literal segments from the first providers segment on, a star for each variable segment, no host, no query and no api-version (a proof on made-up paths)' -ForEach @(
        @{ Path = '/subscriptions/s/resourceGroups/g/providers/Microsoft.Compute/locations/westus/vmSizes'; Pattern = '*/providers/Microsoft.Compute/locations/*/vmSizes' }
        @{ Path = '/subscriptions/s/resourceGroups/g/providers/Microsoft.Resources/tags/default'; Pattern = '*/providers/Microsoft.Resources/tags/default' }
        @{ Path = '/subscriptions/s/providers/Microsoft.Authorization/roleDefinitions'; Pattern = '*/providers/Microsoft.Authorization/roleDefinitions' }
        @{ Path = '/subscriptions/s/resourceGroups/g/providers/Microsoft.ContainerService/managedClusters/c/providers/Microsoft.KubernetesConfiguration/extensions/e'; Pattern = '*/providers/Microsoft.ContainerService/managedClusters/*/providers/Microsoft.KubernetesConfiguration/extensions/*' }
        @{ Path = 'https://management.azure.com/subscriptions/s/resourceGroups/g/providers/Microsoft.Storage/storageAccounts/a/blobServices/default/containers/b?api-version=2026-09-01'; Pattern = '*/providers/Microsoft.Storage/storageAccounts/*/blobServices/default/containers/*' }
        @{ Path = '/subscriptions/s/resourceGroups/g'; Pattern = '*/resourceGroups/*' }
    ) {
        ConvertTo-CallPattern -Path $Path | Should -BeExactly $Pattern
    }

    It 'refuses a path that is neither a resource group nor a path with a providers segment, so that a call is never written as a pattern that means something else' {
        { ConvertTo-CallPattern -Path '/subscriptions/s' } | Should -Throw
    }

    It 'is an object of two arrays, restore and cleanup, whose entries are {method, pathPattern} with a leading star and nothing of a host, a query or an api-version, each pair once' {
        $file = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:CallSetPath)) -AsHashtable
        (@($file.Keys | Sort-Object) -join ',') | Should -BeExactly 'cleanup,restore'
        foreach ($section in 'restore', 'cleanup') {
            $entries = @($file[$section])
            $entries.Count | Should -BeGreaterThan 0 -Because $section
            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($entry in $entries) {
                (@($entry.Keys | Sort-Object) -join ',') | Should -BeExactly 'method,pathPattern'
                @('GET', 'PUT', 'POST', 'DELETE') | Should -Contain $entry['method']
                ([string]$entry['pathPattern']).StartsWith('*/') | Should -BeTrue
                ([string]$entry['pathPattern']) | Should -Not -Match '[?]|api-version|https?:'
                $seen.Add(('{0} {1}' -f $entry['method'], $entry['pathPattern'])) | Should -BeTrue -Because "a pair twice in $section"
            }
        }
    }

    It 'equals the calls of the run as a set: no call of the run is missing from the file and the file holds no call that the run does not make' {
        $callSet = Get-AksCallSetRun
        $callSet.Answer.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $file = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:CallSetPath)) -AsHashtable
        foreach ($pair in @(@('restore', $callSet.Restore), @('cleanup', $callSet.CleanupPattern))) {
            $wanted = @($file[$pair[0]] | ForEach-Object { '{0} {1}' -f $_['method'], $_['pathPattern'] })
            $made = @($pair[1] | ForEach-Object { '{0} {1}' -f $_['method'], $_['pathPattern'] })
            @($made | Where-Object { $wanted -cnotcontains $_ }) -join "`n" | Should -BeExactly '' -Because "calls of the $($pair[0]) that the file lacks"
            @($wanted | Where-Object { $made -cnotcontains $_ }) -join "`n" | Should -BeExactly '' -Because "entries of the $($pair[0]) that no call makes"
        }
    }

    It 'equals the calls of the run in order: each pattern stands at the place of its first call' {
        $callSet = Get-AksCallSetRun
        $file = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:CallSetPath)) -AsHashtable
        (@($file['restore'] | ForEach-Object { '{0} {1}' -f $_['method'], $_['pathPattern'] }) -join "`n") | Should -BeExactly (@($callSet.Restore | ForEach-Object { '{0} {1}' -f $_['method'], $_['pathPattern'] }) -join "`n")
        (@($file['cleanup'] | ForEach-Object { '{0} {1}' -f $_['method'], $_['pathPattern'] }) -join "`n") | Should -BeExactly (@($callSet.CleanupPattern | ForEach-Object { '{0} {1}' -f $_['method'], $_['pathPattern'] }) -join "`n")
    }

    It 'shows in the restore section that the restore trigger is the only write that leaves the twin: every other write is on a cluster, an account or a role assignment of the twin' {
        $file = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:CallSetPath)) -AsHashtable
        $writes = @($file['restore'] | Where-Object { $_['method'] -cne 'GET' })
        $writes.Count | Should -BeGreaterThan 5
        $leaving = @($writes | Where-Object { $_['pathPattern'] -match 'Microsoft\.DataProtection' })
        $leaving.Count | Should -Be 1
        $leaving[0]['method'] | Should -BeExactly 'POST'
        $leaving[0]['pathPattern'] | Should -BeExactly '*/providers/Microsoft.DataProtection/backupVaults/*/backupInstances/*/restore'
        foreach ($write in @($writes | Where-Object { $_ -ne $leaving[0] })) {
            $write['pathPattern'] | Should -Match '^\*/providers/(Microsoft\.ContainerService/managedClusters|Microsoft\.Storage/storageAccounts|Microsoft\.Authorization/roleAssignments)/' -Because $write['pathPattern']
        }
    }

    It 'shows in the cleanup section only what the executor and the two handlers send: reads, and one DELETE of the account of the extension and one of the cluster' {
        $file = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:CallSetPath)) -AsHashtable
        @($file['cleanup'] | Where-Object { $_['method'] -cnotin @('GET', 'DELETE') }).Count | Should -Be 0
        (@($file['cleanup'] | Where-Object { $_['method'] -ceq 'DELETE' } | ForEach-Object { $_['pathPattern'] }) -join ',') | Should -BeExactly '*/providers/Microsoft.Storage/storageAccounts/*,*/providers/Microsoft.ContainerService/managedClusters/*'
    }
}

Describe 'the fixtures of this provider (all synthetic)' {

    It 'keeps the Kubernetes versions of the folder byte for byte equal to the recorded capture of the live reads' {
        $committed = Join-Path $script:RepoRoot 'tests' 'data-service-restore' 'fixtures' 'api' 'aks-backup-restore' 'kubernetes-versions.json'
        if (Skip-WhenNoRecording -Path $committed) { return }
        (Get-FileHash -LiteralPath (Join-Path $script:FixtureRoot 'kubernetes-versions.json') -Algorithm SHA256).Hash | Should -BeExactly (Get-FileHash -LiteralPath $committed -Algorithm SHA256).Hash
    }

    It 'says in every synthetic document that it is synthetic, and holds no value that the leak check of the redactor finds once the all-zero subscription id is replaced' {
        $files = @(Get-ChildItem -LiteralPath $script:FixtureRoot -Recurse -File -Filter '*.json')
        $files.Count | Should -BeGreaterThan 8
        foreach ($file in $files) {
            $text = [System.IO.File]::ReadAllText($file.FullName)
            [void](ConvertFrom-Json -InputObject $text -AsHashtable)
            if ($file.FullName -like '*\synthetic\*') { $text | Should -Match '(?i)synthetic' -Because "$($file.Name) says so" }
            $replaced = $text.Replace('00000000-0000-0000-0000-000000000000', '<guid-1>')
            (@(Get-FixtureLeak -Text $replaced) -join ',') | Should -BeExactly '' -Because $file.Name
        }
    }

    It 'proves that the leak check can fail: another GUID and a host-shaped text are found in a made-up document' {
        @(Get-FixtureLeak -Text '{"id":"00000000-0000-0000-0000-00000000000b"}') | Should -Contain 'GUID'
        @(Get-FixtureLeak -Text '{"host":"made-up.database.windows.net"}') | Should -Contain 'Azure or Microsoft host'
    }
}
