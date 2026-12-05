#Requires -Version 7.4
#Requires -Modules Pester

# The tests of the restore provider cosmos-restore (src/scripts/dr-pipeline/stage-modules/restore/cosmos-restore.ps1).
# Everything rests on documentation: no account on continuous backup was available to read, so no restorable account exists here and
# nothing restores Cosmos DB live. The continuous-backup source account, the restorable account, the restored account and the permissions answers are
# SYNTHETIC (tests/data-service-restore/fixtures/cosmos-restore/synthetic-*.json, built from the REST reference and Learn, never from a capture), and a test whose
# expected value rests on one of them says synthetic, documented or unverified in its name. The periodic account is synthetic too, with the shape of a real
# answer. Every Azure call goes through the strict fake of az (New-DataRestoreMock) in the scope of ScanEngine.Common; a stateful
# fake of Azure Resource Manager (New-CosmosWorld) answers the reads and keeps what the writes put. Nothing reaches Azure.

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'data-service-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:RestoreDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore'
    $script:Provider = Join-Path $script:RestoreDir 'cosmos-restore.ps1'
    $script:HandlerFile = Join-Path $script:RestoreDir 'cleanup' 'cosmos-account.ps1'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'data-service-restore' 'fixtures' 'cosmos-restore'
    $script:ModuleState = Get-DataRestoreModuleState
    $script:NoAzure = Enter-OfflineEnvironment
    $script:ExitCodeBefore = Get-DataRestoreExitCodeState
    foreach ($name in 'ScanEngine.Common', 'ScanQuery', 'StageOrchestrator', 'RestoreProvider', 'ForgeRunTag', 'RestorePreflight') { Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop }
    Import-Module (Join-Path $script:Lib 'DataServiceRestore.Common.psm1') -ErrorAction Stop
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } }

    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:Run = 'dr-20261107-0a1b2c3d'
    $script:TwinRg = "rg-forge-vtwin-$script:Run"
    $script:ProdRg = 'rg-prod-app'
    $script:InstanceId = [guid]::new(1, 2, 3, [byte[]]@(4, 5, 6, 7, 8, 9, 10, 11)).ToString()
    $script:SourceId = "/subscriptions/$script:Sub/resourceGroups/$script:ProdRg/providers/Microsoft.DocumentDB/databaseAccounts/cosmos-src-synthetic"
    $script:RestorableId = "/subscriptions/$script:Sub/providers/Microsoft.DocumentDB/locations/westus/restorableDatabaseAccounts/$script:InstanceId"
    $script:TwinGroupId = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg"
    $script:AccountName = New-DataRestoreName -Kind 'cosmos-account' -RunId $script:Run
    $script:AccountId = "$script:TwinGroupId/providers/Microsoft.DocumentDB/databaseAccounts/$script:AccountName"
    $script:PeName = New-DataRestoreName -Kind 'private-endpoint' -RunId $script:Run
    $script:PeId = "$script:TwinGroupId/providers/Microsoft.Network/privateEndpoints/$script:PeName"
    $script:ZoneName = (@('privatelink', 'documents', 'azure', 'com') -join '.')
    $script:ZoneId = "$script:TwinGroupId/providers/Microsoft.Network/privateDnsZones/$script:ZoneName"
    $script:CosmosApi = Get-DataRestoreApiVersion -Service 'cosmos-restore'
    $script:Utc = [System.Globalization.CultureInfo]::InvariantCulture

    # The pure helpers of the provider, taken from its syntax tree so that their exact bounds are tested without the clock.
    $script:ProviderAst = [System.Management.Automation.Language.Parser]::ParseFile($script:Provider, [ref]$null, [ref]$null)
    $extracted = foreach ($name in 'Get-CosmosMember', 'Get-CosmosPath', 'ConvertTo-CosmosRegion', 'ConvertTo-CosmosInstant', 'Format-CosmosInstant', 'Get-CosmosWholeSecond', 'Test-CosmosNumber', 'Get-CosmosTierDay', 'Get-CosmosEarliestRestore', 'Test-CosmosActionCovered', 'Select-CosmosLocation', 'Get-CosmosRestoreBody') {
        $wanted = $name
        $definition = $script:ProviderAst.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq $wanted }, $true)
        if ($null -eq $definition) { throw "The provider defines no function $name." }
        $definition.Extent.Text
    }
    . ([scriptblock]::Create(($extracted -join "`n")))

    function Format-Z {
        param([Parameter(Mandatory)][datetime]$Value)
        $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", $script:Utc)
    }

    function Get-Prop {
        param([AllowNull()][object]$Object, [Parameter(Mandatory)][string]$Name)
        if ($null -eq $Object) { return $null }
        if ($Object -is [System.Collections.IDictionary]) { if ($Object.Contains($Name)) { return , $Object[$Name] } return $null }
        $property = $Object.PSObject.Properties[$Name]
        if ($null -eq $property) { return $null }
        , $property.Value
    }

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    function Read-Fixture {
        param([Parameter(Mandatory)][string]$Name, [hashtable]$Replace = @{})
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name))
        foreach ($key in $Replace.Keys) { $text = $text.Replace('{' + $key + '}', [string]$Replace[$key]) }
        ConvertFrom-DataRestoreJson -Text $text
    }

    function Get-Source {
        param([string]$Name = 'synthetic-source-continuous.json', [datetime]$Created = [datetime]::UtcNow.AddDays(-60))
        Read-Fixture -Name $Name -Replace @{ instanceId = $script:InstanceId; creationTime = (Format-Z $Created) }
    }

    function Get-Restorable {
        param([datetime]$Created = [datetime]::UtcNow.AddDays(-60))
        Read-Fixture -Name 'synthetic-restorable-account.json' -Replace @{ instanceId = $script:InstanceId; creationTime = (Format-Z $Created) }
    }

    function New-Context {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
        param([hashtable]$Option = @{ sourceResourceId = $script:SourceId }, [string]$Region = 'westus', [string]$RunId = $script:Run)
        New-DataRestoreTestContext -ArtifactsDir (Join-Path $TestDrive 'artifacts') -Option $Option -Region $Region -RunId $RunId
    }

    # A stateful fake of Azure Resource Manager on top of the strict fake of az: the twin network, the source account, the restorable account, the permissions
    # of the caller, the restored account (it follows what the request says, as the documentation describes: an omitted publicNetworkAccess restores as
    # Enabled) with its provisioning states, the private DNS zone, its link, the private endpoint with its connection and the zone group. Every call is
    # logged with the cleanup refs of the context at that moment; a call that no known resource shape explains is listed in Unexpected.
    function New-CosmosWorld {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a fake in memory.')]
        param(
            [Parameter(Mandatory)][pscustomobject]$Context,
            [AllowNull()][object]$Source,
            [AllowNull()][object]$Restorable,
            [hashtable]$Setting = @{},
            [hashtable[]]$Resource = @(),
            [string[]]$Subnet = @('snet-forge-pe', 'snet-forge-vm'),
            [string]$SourceId = $script:SourceId
        )

        $settings = @{
            CreateReads = 1; FailProvisioning = $false; NeverReady = $false; HonourLocalAuth = $true; PatchHonoured = $true; ConnectionStatus = 'Approved'
            FailRequest = ''; FailCode = 'InternalServerError'; ForcePublic = $false; IpRule = $false; VnetRule = $false; ForeignEndpoint = $false; SourceStatus = 0; RestorableStatus = 0
            RestorablePermission = (Read-Fixture -Name 'synthetic-permissions-restore-operator.json')
            TwinPermission = (Read-Fixture -Name 'synthetic-permissions-account-write.json')
            RestorablePermissionStatus = 0; TwinPermissionStatus = 0; SourceDelayMilliseconds = 0; CreatedAt = (Format-Z ([datetime]::UtcNow))
        }
        foreach ($key in $Setting.Keys) { $settings[$key] = $Setting[$key] }
        $accountId = "/subscriptions/$($Context.Twin.SubscriptionId)/resourceGroups/$($Context.Twin.ResourceGroup)/providers/Microsoft.DocumentDB/databaseAccounts/$(New-DataRestoreName -Kind 'cosmos-account' -RunId $Context.RunId)"
        $template = Read-Fixture -Name 'synthetic-restored-account.json' -Replace @{ accountId = $accountId; accountName = ($accountId -split '/')[-1]; createdAt = $settings.CreatedAt }
        $vnetId = [string]$Context.Twin.VnetId
        $twinKey = "/subscriptions/$($Context.Twin.SubscriptionId)/resourceGroups/$($Context.Twin.ResourceGroup)".ToLowerInvariant()
        $sourceKey = $SourceId.ToLowerInvariant()
        $restorableKey = $script:RestorableId.ToLowerInvariant()

        $store = @{}
        $subnets = foreach ($name in $Subnet) { @{ id = "$vnetId/subnets/$name"; name = $name; properties = @{ addressPrefix = '10.0.1.0/24'; delegations = @() } } }
        $store[$vnetId.ToLowerInvariant()] = @{ id = $vnetId; name = ($vnetId -split '/')[-1]; type = 'Microsoft.Network/virtualNetworks'; location = 'westus'; properties = @{ subnets = @($subnets) } }
        foreach ($item in $Resource) { $store[([string]$item['id']).ToLowerInvariant()] = $item }
        $log = [System.Collections.Generic.List[object]]::new()
        $unexpected = [System.Collections.Generic.List[string]]::new()
        $state = @{ CreateReadsLeft = 0; UpdatingLeft = 0 }
        $notFound = Get-DataRestoreMockFailure -Status 404 -Code 'ResourceNotFound'
        $broken = Get-DataRestoreMockFailure -Status 500 -Code 'InternalServerError'
        $sourceDocument = $Source
        $restorableDocument = $Restorable

        $reply = {
            param($Call)
            $path = ([string]$Call.Path) -replace '^https://management\.azure\.com(?=/)', ''
            $key = $path.ToLowerInvariant()
            $method = [string]$Call.Method
            $refs = @(foreach ($ref in @($Context.Restore.CleanupRefs)) { '{0} {1}' -f $ref.kind, $ref.resourceId })
            $log.Add([pscustomobject]@{ Index = $Call.Index; Method = $method; Path = $path; ApiVersion = [string]$Call.ApiVersion; Body = $Call.Body; Refs = $refs; Resource = [string]$Call.Resource })
            if ($settings.FailRequest -ne '' -and ('{0} {1}' -f $method, $path) -match $settings.FailRequest) { return @{ DataRestoreMockFail = @{ Status = 500; Code = $settings.FailCode } } }
            $known = $key -match '/databaseaccounts/[^/]+\z' -or $key -match '/privatednszones(/[^/]+)?\z' -or $key -match '/virtualnetworklinks(/[^/]+)?\z' -or $key -match '/privateendpoints/[^/]+(/privatednszonegroups/default)?\z' -or $key -match '/virtualnetworks/[^/]+\z'
            if ($method -ceq 'GET') {
                $tagsSuffix = '/providers/microsoft.resources/tags/default'
                if ($key.EndsWith($tagsSuffix, [System.StringComparison]::Ordinal)) {
                    $owner = $key.Substring(0, $key.Length - $tagsSuffix.Length)
                    if ($owner -ceq $twinKey) { return @{ id = $path; name = 'default'; properties = @{ tags = @{} } } }
                    if (-not $store.ContainsKey($owner)) { return $notFound }
                    $document = @{ id = $path; name = 'default'; properties = @{} }
                    if ($store[$owner].Contains('tags')) { $document['properties']['tags'] = $store[$owner]['tags'] }
                    return $document
                }
                $permissionsSuffix = '/providers/microsoft.authorization/permissions'
                if ($key.EndsWith($permissionsSuffix, [System.StringComparison]::Ordinal)) {
                    $scope = $key.Substring(0, $key.Length - $permissionsSuffix.Length)
                    if ($scope -ceq $restorableKey) {
                        if ($settings.RestorablePermissionStatus -ne 0) { return @{ DataRestoreMockFail = @{ Status = $settings.RestorablePermissionStatus; Code = 'Denied' } } }
                        return $settings.RestorablePermission
                    }
                    if ($scope -ceq $twinKey) {
                        if ($settings.TwinPermissionStatus -ne 0) { return @{ DataRestoreMockFail = @{ Status = $settings.TwinPermissionStatus; Code = 'Denied' } } }
                        return $settings.TwinPermission
                    }
                    $unexpected.Add(('permissions at {0}' -f $path))
                    return $notFound
                }
                if ($key -ceq $sourceKey) {
                    if ($settings.SourceDelayMilliseconds -gt 0) { [System.Threading.Thread]::Sleep([int]$settings.SourceDelayMilliseconds) }
                    if ($settings.SourceStatus -ne 0) { return @{ DataRestoreMockFail = @{ Status = $settings.SourceStatus; Code = 'Refused' } } }
                    if ($null -eq $sourceDocument) { return $notFound }
                    return $sourceDocument
                }
                if ($key -ceq $restorableKey) {
                    if ($settings.RestorableStatus -ne 0) { return @{ DataRestoreMockFail = @{ Status = $settings.RestorableStatus; Code = 'Refused' } } }
                    if ($null -eq $restorableDocument) { return $notFound }
                    return $restorableDocument
                }
                if ($store.ContainsKey($key)) {
                    $stored = $store[$key]
                    if ($key -match '/databaseaccounts/[^/]+\z') {
                        $copy = [ordered]@{}
                        foreach ($name in @($stored.Keys)) { $copy[$name] = $stored[$name] }
                        $properties = [ordered]@{}
                        foreach ($name in @($stored['properties'].Keys)) { $properties[$name] = $stored['properties'][$name] }
                        $provisioning = 'Succeeded'
                        if ($settings.FailProvisioning) { $provisioning = 'Failed' }
                        elseif ($settings.NeverReady) { $provisioning = 'Creating' }
                        elseif ($state.CreateReadsLeft -gt 0) { $state.CreateReadsLeft = $state.CreateReadsLeft - 1; $provisioning = 'Creating' }
                        elseif ($state.UpdatingLeft -gt 0) { $state.UpdatingLeft = $state.UpdatingLeft - 1; $provisioning = 'Updating' }
                        $properties['provisioningState'] = $provisioning
                        $properties['locations'] = @(foreach ($location in @($stored['properties']['locations'])) {
                                $row = [ordered]@{}
                                foreach ($name in @($location.Keys)) { $row[$name] = $location[$name] }
                                $row['provisioningState'] = $provisioning
                                $row
                            })
                        $copy['properties'] = $properties
                        return $copy
                    }
                    return $stored
                }
                foreach ($listed in 'privatednszones', 'virtualnetworklinks') {
                    if ($key.EndsWith('/' + $listed, [System.StringComparison]::Ordinal)) {
                        $below = @($store.Keys | Where-Object { $_.StartsWith($key + '/', [System.StringComparison]::Ordinal) -and $_.IndexOf('/', $key.Length + 1) -lt 0 } | Sort-Object | ForEach-Object { $store[$_] })
                        return @{ value = $below }
                    }
                }
                if (-not $known) { $unexpected.Add(('GET {0}' -f $path)) }
                return $notFound
            }
            if ($method -ceq 'PUT' -or $method -ceq 'PATCH') {
                $body = $Call.Body
                if (-not $known) { $unexpected.Add(('{0} {1}' -f $method, $path)); return $broken }
                if ($key -match '/databaseaccounts/[^/]+\z') {
                    $bodyProperties = $body['properties']
                    if ($method -ceq 'PATCH') {
                        if (-not $store.ContainsKey($key)) { return $notFound }
                        if ($settings.PatchHonoured -and $bodyProperties.Contains('disableLocalAuth')) { $store[$key]['properties']['disableLocalAuth'] = $bodyProperties['disableLocalAuth'] }
                        $state.UpdatingLeft = 1
                        return $store[$key]
                    }
                    $document = [ordered]@{}
                    foreach ($name in @($template.Keys)) { $document[$name] = $template[$name] }
                    $properties = [ordered]@{}
                    foreach ($name in @($template['properties'].Keys)) { $properties[$name] = $template['properties'][$name] }
                    $properties['publicNetworkAccess'] = $(if ($bodyProperties.Contains('publicNetworkAccess')) { $bodyProperties['publicNetworkAccess'] } else { 'Enabled' })
                    if ($settings.ForcePublic) { $properties['publicNetworkAccess'] = 'Enabled' }
                    $properties['disableLocalAuth'] = [bool]($settings.HonourLocalAuth -and $bodyProperties.Contains('disableLocalAuth') -and $bodyProperties['disableLocalAuth'] -eq $true)
                    $properties['restoreParameters'] = $bodyProperties['restoreParameters']
                    $properties['locations'] = @(foreach ($location in @($bodyProperties['locations'])) { [ordered]@{ locationName = $location['locationName']; failoverPriority = $location['failoverPriority']; isZoneRedundant = $false; provisioningState = 'Creating' } })
                    if ($settings.IpRule) { $properties['ipRules'] = @(@{ ipAddressOrRange = '192.0.2.1' }) }
                    if ($settings.VnetRule) { $properties['virtualNetworkRules'] = @(@{ id = ($vnetId + '/subnets/snet-forge-vm') }) }
                    $document['id'] = $path
                    $document['name'] = ($path -split '/')[-1]
                    $document['location'] = $body['location']
                    $document['tags'] = $body['tags']
                    $document['properties'] = $properties
                    $store[$key] = $document
                    $state.CreateReadsLeft = [int]$settings.CreateReads
                    return $document
                }
                $properties = @{}
                if ($body -is [System.Collections.IDictionary] -and $body.Contains('properties')) { foreach ($name in @($body['properties'].Keys)) { $properties[$name] = $body['properties'][$name] } }
                $properties['provisioningState'] = 'Succeeded'
                $stored = @{ id = $path; name = ($path -split '/')[-1]; properties = $properties }
                foreach ($name in 'location', 'tags') { if ($body -is [System.Collections.IDictionary] -and $body.Contains($name)) { $stored[$name] = $body[$name] } }
                $store[$key] = $stored
                if ($key -match '/privateendpoints/[^/]+\z') {
                    foreach ($connection in @($properties['privateLinkServiceConnections'])) {
                        $target = [string]$connection['properties']['privateLinkServiceId']
                        if ($store.ContainsKey($target.ToLowerInvariant())) {
                            $endpointId = $(if ($settings.ForeignEndpoint) { $path -replace '/privateEndpoints/[^/]+\z', '/privateEndpoints/pe-of-another-run' } else { $path })
                            $entry = @{ id = ($target + '/privateEndpointConnections/connection-1'); name = 'connection-1'; properties = @{ privateEndpoint = @{ id = $endpointId }; privateLinkServiceConnectionState = @{ status = [string]$settings.ConnectionStatus; actionsRequired = 'None' }; provisioningState = 'Succeeded' } }
                            $store[$target.ToLowerInvariant()]['properties']['privateEndpointConnections'] = @($entry)
                        }
                    }
                }
                return $stored
            }
            if ($method -ceq 'DELETE') {
                if (-not $known) { $unexpected.Add(('DELETE {0}' -f $path)); return $broken }
                if (-not $store.ContainsKey($key)) { return $notFound }
                $store.Remove($key)
                foreach ($child in @($store.Keys | Where-Object { $_.StartsWith($key + '/', [System.StringComparison]::Ordinal) })) { $store.Remove($child) }
                return $null
            }
            $unexpected.Add(('{0} {1}' -f $method, $path))
            $broken
        }.GetNewClosure()
        $mock = New-DataRestoreMock -Route @(@{ Pattern = '.'; Reply = $reply })
        [pscustomobject]@{ Mock = $mock; Store = $store; Settings = $settings; Log = $log; Unexpected = $unexpected; State = $state; Context = $Context; AccountId = $accountId }
    }

    # What the provider does for one scenario: the context, the world, one call of the script, the output and the error.
    function Invoke-Cosmos {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Cosmos is the name of the service.')]
        param([hashtable]$Spec = @{})

        $option = @{ sourceResourceId = $script:SourceId }
        if ($Spec.ContainsKey('Option')) { foreach ($key in $Spec['Option'].Keys) { $option[$key] = $Spec['Option'][$key] } }
        $region = $(if ($Spec.ContainsKey('Region')) { [string]$Spec['Region'] } else { 'westus' })
        $context = $(if ($Spec.ContainsKey('Context')) { $Spec['Context'] } else { New-Context -Option $option -Region $region })
        if ($Spec.ContainsKey('DeadlineSeconds')) { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds([double]$Spec['DeadlineSeconds']) }
        else { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(240) } # a wait that never ends (a regression) ends as a timeout and the test fails on its own assertion instead of hanging for the default 360 minutes
        $at = $(if ($Spec.ContainsKey('At')) { $Spec['At'] } else { Format-Z ([datetime]::UtcNow.AddDays(-2)) })
        if ($null -ne $at) { $context.Restore.RecoveryPoint = [pscustomobject]@{ selection = 'at'; at = $at } }
        $source = $(if ($Spec.ContainsKey('Source')) { $Spec['Source'] } else { Get-Source })
        $restorable = $(if ($Spec.ContainsKey('Restorable')) { $Spec['Restorable'] } else { Get-Restorable })
        $setting = $(if ($Spec.ContainsKey('Setting')) { $Spec['Setting'] } else { @{} })
        $world = $(if ($Spec.ContainsKey('World')) { $Spec['World'] } else { New-CosmosWorld -Context $context -Source $source -Restorable $restorable -Setting $setting -Resource $(if ($Spec.ContainsKey('Resource')) { $Spec['Resource'] } else { @() }) -Subnet $(if ($Spec.ContainsKey('Subnet')) { $Spec['Subnet'] } else { @('snet-forge-pe', 'snet-forge-vm') }) -SourceId $option['sourceResourceId'] })
        $arguments = @{ Context = $context; Options = $option }
        if ($Spec['Mode'] -ceq 'preflight') { $arguments['Preflight'] = $true }
        if ($Spec['Mode'] -ceq 'whatif') { $arguments['WhatIf'] = $true }
        $output = @()
        $failure = $null
        try { $output = @(& $script:Provider @arguments) }
        catch { $failure = $_ }
        $result = $null
        if ($output.Count -eq 1) { $result = $output[0] }
        [pscustomobject]@{ Output = $output; Result = $result; Error = $failure; World = $world; Context = $context; Option = $option }
    }

    function Get-Check {
        param([Parameter(Mandatory)][object]$Result, [Parameter(Mandatory)][string]$Id)
        $checks = $(if ($null -ne (Get-Prop $Result 'preflight')) { @($Result.preflight.checks) } else { @($Result.checks) })
        @($checks | Where-Object { $_.id -ceq $Id }) | Select-Object -First 1
    }

    function Get-Writes {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'It answers the list of the writes of a run.')]
        param([Parameter(Mandatory)][object]$World, [string]$Method = '')
        , @($World.Log.ToArray() | Where-Object { $_.Method -cne 'GET' -and ($Method -eq '' -or $_.Method -ceq $Method) })
    }

    function Get-AccountPut {
        param([Parameter(Mandatory)][object]$World)
        @($World.Log.ToArray() | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/databaseAccounts/[^/]+\z' }) | Select-Object -First 1
    }

    # The two documents of a source account of one API (unverified: how a source account says its API).
    function Get-ApiSpec {
        param([Parameter(Mandatory)][string]$Api)
        $source = Get-Source
        $restorable = Get-Restorable
        switch ($Api) {
            'MongoDB' { $source['kind'] = 'MongoDB'; $restorable['properties']['apiType'] = 'MongoDB' }
            'Gremlin' { $source['properties']['capabilities'] = @(@{ name = 'EnableGremlin' }); $restorable['properties']['apiType'] = 'Gremlin' }
            'Table' { $source['properties']['capabilities'] = @(@{ name = 'EnableTable' }); $restorable['properties']['apiType'] = 'Table' }
        }
        @{ Source = $source; Restorable = $restorable; Option = @{ api = $Api } }
    }

    function Get-Deleted {
        param([Parameter(Mandatory)][object]$World)
        , @($World.Log.ToArray() | Where-Object { $_.Method -ceq 'DELETE' } | ForEach-Object { $_.Path })
    }
}

AfterAll {
    & (Get-Module RestoreProvider) { Remove-Variable -Name CleanupDeleteTiming -Scope Script -ErrorAction SilentlyContinue }
    Restore-DataRestoreExitCodeState -State $script:ExitCodeBefore
    Exit-OfflineEnvironment -State $script:NoAzure
    Remove-DataRestoreModuleSince -State $script:ModuleState
}

Describe 'cosmos-restore helpers (pure functions taken from the provider)' {

    Context 'the region words' {

        It 'writes <Text> as <Expected>' -ForEach @(
            @{ Text = 'West US'; Expected = 'westus' }
            @{ Text = 'westus'; Expected = 'westus' }
            @{ Text = 'WESTUS'; Expected = 'westus' }
            @{ Text = 'west us 3'; Expected = 'westus3' }
            @{ Text = 'West  US'; Expected = 'westus' }
        ) {
            ConvertTo-CosmosRegion -Text $Text | Should -BeExactly $Expected
        }

        It 'refuses a text that is no region: <Why>' -ForEach @(
            @{ Why = 'a control character'; Text = "west`tus" }
            @{ Why = 'a line break'; Text = "west`nus" }
            @{ Why = 'a non-ASCII letter'; Text = ('west' + [char]0x00FC + 's') }
            @{ Why = 'a zero-width space'; Text = ('west' + [char]0x200B + 'us') }
            @{ Why = 'an empty text'; Text = '' }
            @{ Why = 'blanks only'; Text = '   ' }
            @{ Why = 'a dash'; Text = 'west-us' }
            @{ Why = 'one letter'; Text = 'w' }
            @{ Why = 'a text of 41 letters'; Text = ('a' * 41) }
        ) {
            ConvertTo-CosmosRegion -Text $Text | Should -BeNullOrEmpty
        }

        It 'refuses what is not a text' {
            ConvertTo-CosmosRegion -Text $null | Should -BeNullOrEmpty
            ConvertTo-CosmosRegion -Text 5 | Should -BeNullOrEmpty
        }

        It 'picks the restorable location that is the twin region and returns it as the restorable account spells it, whatever the letter case' {
            $selected = Select-CosmosLocation -Location @('East US', 'West US') -TwinRegion 'westus'
            $selected.Spelled | Should -BeExactly 'West US'
            $selected.SourceRegion | Should -BeExactly 'West US'
            (Select-CosmosLocation -Location @('west us') -TwinRegion 'WestUS').Spelled | Should -BeExactly 'west us'
        }

        It 'hands the first restorable location to the region check when none is the twin region, so that it can only answer a mismatch' {
            $selected = Select-CosmosLocation -Location @('East US', 'West US 2') -TwinRegion 'westus'
            $selected.Spelled | Should -BeNullOrEmpty
            $selected.SourceRegion | Should -BeExactly 'East US'
        }

        It 'does not take West US 2 for West US' {
            (Select-CosmosLocation -Location @('West US 2') -TwinRegion 'westus').Spelled | Should -BeNullOrEmpty
        }

        It 'names no region when the restorable account lists none' {
            $selected = Select-CosmosLocation -Location @() -TwinRegion 'westus'
            $selected.Spelled | Should -BeNullOrEmpty
            $selected.SourceRegion | Should -BeNullOrEmpty
        }
    }

    Context 'the instants' {

        It 'reads <Text> as <Expected>' -ForEach @(
            @{ Text = '2026-11-07T08:00:00Z'; Expected = '2026-11-07T08:00:00Z' }
            @{ Text = '2026-11-07T10:00:00+02:00'; Expected = '2026-11-07T08:00:00Z' }
            @{ Text = '2026-11-07T08:00:00.1234567Z'; Expected = '2026-11-07T08:00:00Z' }
            @{ Text = '2026-11-07T03:00:00-05:00'; Expected = '2026-11-07T08:00:00Z' }
        ) {
            Format-CosmosInstant -Value (ConvertTo-CosmosInstant -Value $Text) | Should -BeExactly $Expected
        }

        It 'refuses a text with no zone and a text that is no instant: <Text>' -ForEach @(
            @{ Text = '2026-11-07T08:00:00' }
            @{ Text = '2026-11-07' }
            @{ Text = 'yesterday' }
            @{ Text = '' }
            @{ Text = '2026-11-07 08:00:00Z' }
            @{ Text = '2026-13-07T08:00:00Z' }
        ) {
            ConvertTo-CosmosInstant -Value $Text | Should -BeNullOrEmpty
        }

        It 'reads a UTC and a local [datetime], and refuses one of unspecified kind' {
            $utc = [datetime]::new(2026, 11, 7, 8, 0, 0, [System.DateTimeKind]::Utc)
            (ConvertTo-CosmosInstant -Value $utc).Kind | Should -Be ([System.DateTimeKind]::Utc)
            Format-CosmosInstant -Value (ConvertTo-CosmosInstant -Value $utc.ToLocalTime()) | Should -BeExactly '2026-11-07T08:00:00Z'
            ConvertTo-CosmosInstant -Value ([datetime]::new(2026, 11, 7, 8, 0, 0, [System.DateTimeKind]::Unspecified)) | Should -BeNullOrEmpty
            Format-CosmosInstant -Value (ConvertTo-CosmosInstant -Value ([datetimeoffset]::new(2026, 11, 7, 10, 0, 0, [timespan]::FromHours(2)))) | Should -BeExactly '2026-11-07T08:00:00Z'
        }

        It 'cuts a time down to the whole second and never rounds up' {
            $value = [datetime]::new(2026, 11, 7, 8, 0, 59, 999, [System.DateTimeKind]::Utc)
            Format-CosmosInstant -Value (Get-CosmosWholeSecond -Value $value) | Should -BeExactly '2026-11-07T08:00:59Z'
            (Get-CosmosWholeSecond -Value $value).Kind | Should -Be ([System.DateTimeKind]::Utc)
        }
    }

    Context 'the continuous backup tiers and the restore window (documented: Continuous7Days, Continuous30Days and Continuous35Days; unverified: the members that carry them)' {

        It 'knows <Tier> as <Days> days' -ForEach @(
            @{ Tier = 'Continuous7Days'; Days = 7 }
            @{ Tier = 'Continuous30Days'; Days = 30 }
            @{ Tier = 'Continuous35Days'; Days = 35 }
        ) {
            Get-CosmosTierDay -Tier $Tier | Should -Be $Days
        }

        It 'knows no other tier: <Tier>' -ForEach @(
            @{ Tier = 'continuous30days' }
            @{ Tier = 'Continuous14Days' }
            @{ Tier = 'Periodic' }
            @{ Tier = '' }
            @{ Tier = $null }
        ) {
            Get-CosmosTierDay -Tier $Tier | Should -BeNullOrEmpty
        }

        It 'puts the earliest restore point exactly <Days> days before the clock when the account is older than the tier' -ForEach @(
            @{ Days = 7 }, @{ Days = 30 }, @{ Days = 35 }
        ) {
            $now = [datetime]::new(2026, 11, 11, 12, 0, 0, [System.DateTimeKind]::Utc)
            $earliest = Get-CosmosEarliestRestore -Now $now -Days $Days -Since @([datetime]::new(2020, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc))
            $earliest | Should -Be $now.AddDays(-$Days)
            ($now - $earliest).TotalSeconds | Should -Be ($Days * 86400)
            $earliest.Kind | Should -Be ([System.DateTimeKind]::Utc)
        }

        It 'puts the earliest restore point at the creation of the account when that is later than the tier bound, and at the latest of several creation times' {
            $now = [datetime]::new(2026, 11, 11, 12, 0, 0, [System.DateTimeKind]::Utc)
            $created = $now.AddDays(-10)
            Get-CosmosEarliestRestore -Now $now -Days 30 -Since @($created) | Should -Be $created
            Get-CosmosEarliestRestore -Now $now -Days 30 -Since @($now.AddDays(-20), $created, $now.AddDays(-40)) | Should -Be $created
            Get-CosmosEarliestRestore -Now $now -Days 30 | Should -Be $now.AddDays(-30)
        }

        It 'moves the earliest point by exactly one second when a creation time moves by one second' {
            $now = [datetime]::new(2026, 11, 11, 12, 0, 0, [System.DateTimeKind]::Utc)
            $created = $now.AddDays(-10)
            ((Get-CosmosEarliestRestore -Now $now -Days 30 -Since @($created.AddSeconds(1))) - (Get-CosmosEarliestRestore -Now $now -Days 30 -Since @($created))).TotalSeconds | Should -Be 1
            ((Get-CosmosEarliestRestore -Now $now.AddSeconds(1) -Days 30) - (Get-CosmosEarliestRestore -Now $now -Days 30)).TotalSeconds | Should -Be 1
        }

        It 'accepts the earliest point itself and refuses one second before it, through the window check of the shared module' {
            $now = [datetime]::new(2026, 11, 11, 12, 0, 0, [System.DateTimeKind]::Utc)
            $earliest = Get-CosmosEarliestRestore -Now $now -Days 30
            (Test-DataRestoreWindow -RequestedAt $earliest -EarliestAt $earliest -LatestAt $now -Window ([timespan]::FromDays(30))).state | Should -BeExactly 'pass'
            (Test-DataRestoreWindow -RequestedAt $earliest.AddSeconds(-1) -EarliestAt $earliest -LatestAt $now -Window ([timespan]::FromDays(30))).state | Should -BeExactly 'unavailable'
        }
    }

    Context 'the permissions rule of the roles' {

        It 'covers an action by a plain entry, by a star and not by another action: <Why>' -ForEach @(
            @{ Why = 'plain'; Allowed = @('Microsoft.DocumentDB/databaseAccounts/write'); Not = @(); Action = 'Microsoft.DocumentDB/databaseAccounts/write'; Covered = $true }
            @{ Why = 'another letter case'; Allowed = @('microsoft.documentdb/DATABASEACCOUNTS/write'); Not = @(); Action = 'Microsoft.DocumentDB/databaseAccounts/write'; Covered = $true }
            @{ Why = 'a star at the end'; Allowed = @('Microsoft.DocumentDB/*'); Not = @(); Action = 'Microsoft.DocumentDB/databaseAccounts/write'; Covered = $true }
            @{ Why = 'the star of everything'; Allowed = @('*'); Not = @(); Action = 'Microsoft.DocumentDB/databaseAccounts/delete'; Covered = $true }
            @{ Why = 'a star in the middle'; Allowed = @('Microsoft.DocumentDB/*/write'); Not = @(); Action = 'Microsoft.DocumentDB/databaseAccounts/write'; Covered = $true }
            @{ Why = 'another action'; Allowed = @('Microsoft.DocumentDB/databaseAccounts/read'); Not = @(); Action = 'Microsoft.DocumentDB/databaseAccounts/write'; Covered = $false }
            @{ Why = 'a not-action that removes it'; Allowed = @('Microsoft.DocumentDB/*'); Not = @('Microsoft.DocumentDB/databaseAccounts/delete'); Action = 'Microsoft.DocumentDB/databaseAccounts/delete'; Covered = $false }
            @{ Why = 'a not-action of another action'; Allowed = @('Microsoft.DocumentDB/*'); Not = @('Microsoft.DocumentDB/databaseAccounts/delete'); Action = 'Microsoft.DocumentDB/databaseAccounts/write'; Covered = $true }
            @{ Why = 'no role action at all'; Allowed = @(); Not = @(); Action = 'Microsoft.DocumentDB/databaseAccounts/write'; Covered = $false }
            @{ Why = 'an empty action'; Allowed = @('*'); Not = @(); Action = ''; Covered = $false }
            @{ Why = 'a prefix of the action'; Allowed = @('Microsoft.DocumentDB/databaseAccounts'); Not = @(); Action = 'Microsoft.DocumentDB/databaseAccounts/write'; Covered = $false }
        ) {
            Test-CosmosActionCovered -RoleAction $Allowed -NotAction $Not -Action $Action | Should -Be $Covered
        }
    }
}

Describe 'cosmos-restore: what it restores (the customer-config check)' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { [System.Threading.Thread]::Sleep(2) }
    }

    It 'asks the questions of the pre-flight in the order of its checks and writes nothing: customer-config, retention, region, target-group, target-vnet, role' {
        $run = Invoke-Cosmos @{ Mode = 'preflight' }
        $run.Error | Should -BeNullOrEmpty
        $run.Output.Count | Should -Be 1
        @($run.Result.PSObject.Properties.Name) | Should -Be @('checks')
        @($run.Result.checks | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'retention', 'region', 'target-group', 'target-vnet', 'role')
        @($run.Result.checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
        (Get-Writes $run.World).Count | Should -Be 0
        @($run.World.Unexpected).Count | Should -Be 0
    }

    It 'writes nothing and removes nothing in a pre-flight even when the context already holds refs of the run (a resumed run)' {
        $context = New-Context
        $world = New-CosmosWorld -Context $context -Source (Get-Source) -Restorable (Get-Restorable) -Resource @(@{ id = $script:AccountId; name = $script:AccountName; tags = @{ drillId = $script:Run }; properties = @{ provisioningState = 'Succeeded'; locations = @() } })
        [void](Add-RestoreCleanupRef -Context $context -Kind 'cosmos-account' -ResourceId $script:AccountId)
        $run = Invoke-Cosmos @{ Mode = 'preflight'; Context = $context; World = $world }
        $run.Error | Should -BeNullOrEmpty
        (Get-Writes $world).Count | Should -Be 0
        @($context.Restore.CleanupRefs).Count | Should -Be 1
        $world.Store.ContainsKey($script:AccountId.ToLowerInvariant()) | Should -BeTrue
    }

    It 'restores nothing from a source on periodic backup (a synthetic account) and says that Forge never changes a backup mode' {
        $run = Invoke-Cosmos @{ Source = (Read-Fixture -Name 'synthetic-periodic-account.json') }
        $run.Error | Should -BeNullOrEmpty
        $check = Get-Check $run.Result 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly 'point-in-time restore needs continuous backup; Forge never changes a backup mode'
        $run.Result.recoveryPoint | Should -BeNullOrEmpty
        foreach ($name in 'requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt') { $run.Result.$name | Should -BeNullOrEmpty }
        @($run.Result.restoredRefs).Count | Should -Be 0
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        (Get-Writes $run.World).Count | Should -Be 0
        @($run.World.Log | Where-Object { $_.Path -match 'restorableDatabaseAccounts' }).Count | Should -Be 0
    }

    It 'restores nothing from an API for Cassandra account, found by its capability (unverified: the capability name EnableCassandra)' {
        $run = Invoke-Cosmos @{ Source = (Get-Source -Name 'synthetic-source-cassandra.json') }
        $check = Get-Check $run.Result 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'Cassandra'
        (Get-Writes $run.World).Count | Should -Be 0
    }

    It 'restores nothing from an API for Cassandra account, found by the API type of its restorable account (unverified: the member apiType)' {
        $restorable = Get-Restorable
        $restorable['properties']['apiType'] = 'Cassandra'
        $run = Invoke-Cosmos @{ Restorable = $restorable }
        $check = Get-Check $run.Result 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'Cassandra'
        (Get-Writes $run.World).Count | Should -Be 0
    }

    It 'names options.api when it is not the API of the source (unverified: the API is read from the capabilities, the kind and the API type)' {
        $run = Invoke-Cosmos @{ Option = @{ api = 'MongoDB' } }
        $check = Get-Check $run.Result 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'options\.api is MongoDB but the source account uses the API Sql'
        (Get-Writes $run.World).Count | Should -Be 0
    }

    It 'refuses an option that cannot be read and names it: <Name>' -ForEach @(
        @{ Name = 'options.api'; Option = @{ api = 'Cassandra' } }
        @{ Name = 'options.api'; Option = @{ api = 'sql' } }
        @{ Name = 'options.disableTtl'; Option = @{ disableTtl = 'false' } }
        @{ Name = 'options.disableTtl'; Option = @{ disableTtl = 0 } }
        @{ Name = 'options.databasesToRestore'; Option = @{ databasesToRestore = 'db1' } }
        @{ Name = 'options.databasesToRestore'; Option = @{ databasesToRestore = @() } }
        @{ Name = 'options.databasesToRestore'; Option = @{ databasesToRestore = @('ok', '') } }
        @{ Name = 'options.databasesToRestore'; Option = @{ databasesToRestore = @('a/b') } }
        @{ Name = 'options.databasesToRestore'; Option = @{ databasesToRestore = @(5) } }
        @{ Name = 'options.pollSeconds'; Option = @{ pollSeconds = 0 } }
        @{ Name = 'options.pollSeconds'; Option = @{ pollSeconds = 0.009 } }
        @{ Name = 'options.pollSeconds'; Option = @{ pollSeconds = -1 } }
        @{ Name = 'options.pollSeconds'; Option = @{ pollSeconds = 3601 } }
        @{ Name = 'options.pollSeconds'; Option = @{ pollSeconds = '30' } }
        @{ Name = 'options.pollSeconds'; Option = @{ pollSeconds = $true } }
        @{ Name = 'options.timeoutMinutes'; Option = @{ timeoutMinutes = 0 } }
        @{ Name = 'options.timeoutMinutes'; Option = @{ timeoutMinutes = -5 } }
        @{ Name = 'options.timeoutMinutes'; Option = @{ timeoutMinutes = 20161 } }
        @{ Name = 'options.timeoutMinutes'; Option = @{ timeoutMinutes = 1441 } }
        @{ Name = 'options.timeoutMinutes'; Option = @{ timeoutMinutes = '60' } }
        @{ Name = 'options.timeoutMinutes'; Option = @{ timeoutMinutes = $false } }
    ) {
        $run = Invoke-Cosmos @{ Option = $Option; Mode = 'preflight' }
        $check = Get-Check $run.Result 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match ([regex]::Escape($Name))
        @($run.World.Log | Where-Object { $_.Path -match 'cosmos-src-synthetic' }).Count | Should -Be 0
        (Get-Writes $run.World).Count | Should -Be 0
    }

    It 'accepts the timing options at their bounds, both ends: <Name>' -ForEach @(
        @{ Name = 'pollSeconds 0.01'; Option = @{ pollSeconds = 0.01 } }
        @{ Name = 'pollSeconds 3600'; Option = @{ pollSeconds = 3600 } }
        @{ Name = 'timeoutMinutes 1'; Option = @{ timeoutMinutes = 1 } }
        @{ Name = 'timeoutMinutes 0.001, the smallest of the open range above 0'; Option = @{ timeoutMinutes = 0.001 } }
        @{ Name = 'timeoutMinutes 1440'; Option = @{ timeoutMinutes = 1440 } }
    ) {
        $run = Invoke-Cosmos @{ Option = $Option; Mode = 'preflight' }
        (Get-Check $run.Result 'customer-config').state | Should -BeExactly 'pass'
    }

    It 'names the first option that cannot be read, in the order api, disableTtl, databasesToRestore, pollSeconds, timeoutMinutes, the time of the context, and no other: <Name>' -ForEach @(
        @{ Name = 'options.api'; Option = @{ api = 'sql'; disableTtl = 'x'; databasesToRestore = 'db'; pollSeconds = 0; timeoutMinutes = 0 }; At = 'yesterday' }
        @{ Name = 'options.disableTtl'; Option = @{ disableTtl = 'x'; databasesToRestore = 'db'; pollSeconds = 0; timeoutMinutes = 0 }; At = 'yesterday' }
        @{ Name = 'options.databasesToRestore'; Option = @{ databasesToRestore = 'db'; pollSeconds = 0; timeoutMinutes = 0 }; At = 'yesterday' }
        @{ Name = 'options.pollSeconds'; Option = @{ pollSeconds = 0; timeoutMinutes = 0 }; At = 'yesterday' }
        @{ Name = 'options.timeoutMinutes'; Option = @{ timeoutMinutes = 0 }; At = 'yesterday' }
        @{ Name = 'Context.Restore.RecoveryPoint.at'; Option = @{}; At = 'yesterday' }
    ) {
        $run = Invoke-Cosmos @{ Option = $Option; At = $At; Mode = 'preflight' }
        $check = Get-Check $run.Result 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match ([regex]::Escape($Name))
        foreach ($other in @('options.api', 'options.disableTtl', 'options.databasesToRestore', 'options.pollSeconds', 'options.timeoutMinutes', 'Context.Restore.RecoveryPoint.at') | Where-Object { $_ -cne $Name }) {
            $check.reason | Should -Not -Match ([regex]::Escape($other))
        }
    }

    It 'names the range of each timing option in its reason' {
        $poll = Invoke-Cosmos @{ Option = @{ pollSeconds = 3601 }; Mode = 'preflight' }
        (Get-Check $poll.Result 'customer-config').reason | Should -Match 'options\.pollSeconds must be a number from 0\.01 to 3600'
        $timeout = Invoke-Cosmos @{ Option = @{ timeoutMinutes = 0 }; Mode = 'preflight' }
        (Get-Check $timeout.Result 'customer-config').reason | Should -Match 'options\.timeoutMinutes must be a number above 0 and at most 1440'
    }

    It 'refuses a time of the context that is no ISO 8601 time with Z or an offset and names it: <Text>' -ForEach @(
        @{ Text = 'yesterday' }
        @{ Text = '2026-11-07T08:00:00' }
        @{ Text = '' }
    ) {
        $run = Invoke-Cosmos @{ At = $Text; Mode = 'preflight' }
        $check = Get-Check $run.Result 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'Context\.Restore\.RecoveryPoint\.at'
    }

    It 'says what is wrong with a source that does not name what the restore needs (unverified: the members of a continuous backup policy): <Why>' -ForEach @(
        @{ Why = 'a tier that is none of the three'; Edit = { param($docToEdit) $docToEdit['properties']['backupPolicy']['continuousModeProperties']['tier'] = 'Continuous14Days' }; Match = 'tier of the source account is not Continuous7Days' }
        @{ Why = 'a continuous policy with no tier'; Edit = { param($docToEdit) $docToEdit['properties']['backupPolicy']['continuousModeProperties'] = @{} }; Match = 'tier of the source account is not Continuous7Days' }
        @{ Why = 'no backup policy at all'; Edit = { param($docToEdit) $docToEdit['properties'].Remove('backupPolicy') }; Match = 'does not say that it uses continuous backup' }
        @{ Why = 'no instance id'; Edit = { param($docToEdit) $docToEdit['properties'].Remove('instanceId') }; Match = 'names no instance id' }
        @{ Why = 'an instance id that is no GUID'; Edit = { param($docToEdit) $docToEdit['properties']['instanceId'] = 'not-an-id' }; Match = 'names no instance id' }
        @{ Why = 'no location'; Edit = { param($docToEdit) $docToEdit.Remove('location') }; Match = 'names no region' }
    ) {
        $source = Get-Source
        & $Edit $source
        $run = Invoke-Cosmos @{ Source = $source; Mode = 'preflight' }
        $check = Get-Check $run.Result 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match $Match
    }

    It 'says that the source account does not exist, and that its restorable account does not exist' {
        $missing = Invoke-Cosmos @{ Source = $null; Mode = 'preflight' }
        (Get-Check $missing.Result 'customer-config').reason | Should -Match 'does not exist'
        $noRestorable = Invoke-Cosmos @{ Restorable = $null; Mode = 'preflight' }
        (Get-Check $noRestorable.Result 'customer-config').reason | Should -Match 'no restorable database account'
    }

    It 'turns a refused or failing read of the source into an unavailable check and never into a throw: <Status>' -ForEach @(
        @{ Status = 403; Id = 'role' }
        @{ Status = 500; Id = 'engine-error' }
    ) {
        $run = Invoke-Cosmos @{ Setting = @{ SourceStatus = $Status }; Mode = 'preflight' }
        $run.Error | Should -BeNullOrEmpty
        $check = Get-Check $run.Result $Id
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match ('status {0}' -f $Status)
        (Get-Writes $run.World).Count | Should -Be 0
    }

    It 'refuses a source that lies in the twin group and names options.sourceResourceId' {
        $run = Invoke-Cosmos @{ Mode = 'preflight'; Option = @{ sourceResourceId = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.DocumentDB/databaseAccounts/cosmos-src-synthetic" } }
        $check = Get-Check $run.Result 'customer-config'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'sourceResourceId'
        @($run.World.Log | Where-Object { $_.Path -match 'cosmos-src-synthetic' }).Count | Should -Be 0
    }
}

Describe 'cosmos-restore: the restore window (the retention check)' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { [System.Threading.Thread]::Sleep(2) }
    }

    It 'passes a time <DaysAgo> days ago for the tier <Tier>: <Pass>' -ForEach @(
        @{ Tier = 'Continuous30Days'; DaysAgo = 29.9; Pass = $true }
        @{ Tier = 'Continuous30Days'; DaysAgo = 30.1; Pass = $false }
        @{ Tier = 'Continuous7Days'; DaysAgo = 6.9; Pass = $true }
        @{ Tier = 'Continuous7Days'; DaysAgo = 7.1; Pass = $false }
        @{ Tier = 'Continuous35Days'; DaysAgo = 34.9; Pass = $true }
        @{ Tier = 'Continuous35Days'; DaysAgo = 35.1; Pass = $false }
    ) {
        $source = Get-Source -Created ([datetime]::UtcNow.AddDays(-90))
        $source['properties']['backupPolicy']['continuousModeProperties']['tier'] = $Tier
        $run = Invoke-Cosmos @{ Source = $source; Restorable = (Get-Restorable -Created ([datetime]::UtcNow.AddDays(-90))); At = (Format-Z ([datetime]::UtcNow.AddDays(-$DaysAgo))); Mode = 'preflight' }
        $check = Get-Check $run.Result 'retention'
        if ($Pass) { $check.state | Should -BeExactly 'pass' }
        else {
            $check.state | Should -BeExactly 'unavailable'
            $check.reason | Should -Match 'is before the earliest restore point'
            $check.reason | Should -Match ('window {0} days' -f ($Tier -replace '\D', ''))
        }
    }

    It 'refuses a time before the creation of the account and names the window and the earliest point: <Name>' -ForEach @(
        @{ Name = 'the creation time of the restorable account'; Doc = 'restorable'; Edit = { param($doc, $startPoint) $doc['properties']['creationTime'] = (Format-Z $startPoint) } }
        @{ Name = 'the creation time of the source account'; Doc = 'source'; Edit = { param($doc, $startPoint) $doc['systemData']['createdAt'] = (Format-Z $startPoint) } }
        @{ Name = 'the oldest restorable time of the restorable account (documented)'; Doc = 'restorable'; Edit = { param($doc, $startPoint) $doc['properties']['oldestRestorableTime'] = (Format-Z $startPoint) } }
    ) {
        $created = [datetime]::UtcNow.AddDays(-10)
        $runAt = {
            param([double]$DaysAgo)
            $source = Get-Source -Created ([datetime]::UtcNow.AddDays(-90))
            $restorable = Get-Restorable -Created ([datetime]::UtcNow.AddDays(-90))
            & $Edit $(if ($Doc -ceq 'source') { $source } else { $restorable }) $created
            Invoke-Cosmos @{ Source = $source; Restorable = $restorable; At = (Format-Z ([datetime]::UtcNow.AddDays(-$DaysAgo))); Mode = 'preflight' }
        }
        $tooEarly = & $runAt 12
        (Get-Check $tooEarly.Result 'retention').state | Should -BeExactly 'unavailable'
        (Get-Check $tooEarly.Result 'retention').reason | Should -Match 'before the earliest restore point'
        (Get-Check $tooEarly.Result 'retention').reason | Should -Match 'window 30 days'
        $fine = & $runAt 8
        (Get-Check $fine.Result 'retention').state | Should -BeExactly 'pass'
    }

    It 'falls back to the tier alone when no creation time is named (unverified: the members that carry the creation time)' {
        $source = Get-Source
        $source.Remove('systemData')
        $restorable = Get-Restorable
        $restorable['properties'].Remove('creationTime')
        $restorable['properties']['restorableLocations'] = @(@{ locationName = 'West US' })
        $fine = Invoke-Cosmos @{ Source = $source; Restorable = $restorable; At = (Format-Z ([datetime]::UtcNow.AddDays(-29.9))); Mode = 'preflight' }
        (Get-Check $fine.Result 'retention').state | Should -BeExactly 'pass'
        $tooEarly = Invoke-Cosmos @{ Source = $source; Restorable = $restorable; At = (Format-Z ([datetime]::UtcNow.AddDays(-30.1))); Mode = 'preflight' }
        (Get-Check $tooEarly.Result 'retention').state | Should -BeExactly 'unavailable'
    }

    It 'refuses a time that is still to come, and one that the context writes with an offset is read as the instant that it is' {
        $future = Invoke-Cosmos @{ At = (Format-Z ([datetime]::UtcNow.AddHours(2))); Mode = 'preflight' }
        (Get-Check $future.Result 'retention').state | Should -BeExactly 'unavailable'
        (Get-Check $future.Result 'retention').reason | Should -Match 'is after the latest restore point'
        $local = [datetime]::UtcNow.AddDays(-2).AddHours(5)
        $offset = $local.ToString("yyyy-MM-dd'T'HH:mm:ss", $script:Utc) + '+05:00'
        $fine = Invoke-Cosmos @{ At = $offset; Mode = 'preflight' }
        (Get-Check $fine.Result 'retention').state | Should -BeExactly 'pass'
    }

    It 'sends the time of the context as UTC text with Z and whole seconds: <Name>' -ForEach @(
        @{ Name = 'Z'; Build = { param($t) $t.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) } }
        @{ Name = 'an offset'; Build = { param($t) $t.AddHours(2).ToString("yyyy-MM-dd'T'HH:mm:ss", [System.Globalization.CultureInfo]::InvariantCulture) + '+02:00' } }
        @{ Name = 'fractions of a second'; Build = { param($t) $t.ToString("yyyy-MM-dd'T'HH:mm:ss.987'Z'", [System.Globalization.CultureInfo]::InvariantCulture) } }
    ) {
        $instant = [datetime]::new(([datetime]::UtcNow.AddDays(-2)).Ticks - (([datetime]::UtcNow.AddDays(-2)).Ticks % [timespan]::TicksPerSecond), [System.DateTimeKind]::Utc)
        $run = Invoke-Cosmos @{ At = (& $Build $instant) }
        $run.Error | Should -BeNullOrEmpty
        (Get-AccountPut $run.World).Body['properties']['restoreParameters']['restoreTimestampInUtc'] | Should -BeExactly (Format-Z $instant)
        $run.Result.recoveryPoint.createdAt | Should -BeExactly (Format-Z $instant)
    }

    It 'sends the clock of the request as the restore timestamp of a latest request, read just before the call that creates the account (a slow read of the source must not make it stale)' {
        $before = [datetime]::UtcNow
        $run = Invoke-Cosmos @{ At = $null; Setting = @{ SourceDelayMilliseconds = 2500 } }
        $after = [datetime]::UtcNow
        $run.Error | Should -BeNullOrEmpty
        $sent = ConvertTo-CosmosInstant -Value (Get-AccountPut $run.World).Body['properties']['restoreParameters']['restoreTimestampInUtc']
        $sent | Should -BeGreaterOrEqual $before.AddSeconds(1)
        $sent | Should -BeLessOrEqual $after
        $run.Result.requestedAt | Should -BeExactly (Format-Z $sent)
        $run.Result.recoveryPoint.createdAt | Should -BeExactly (Format-Z $sent)
        $run.Result.recoveryPoint.id | Should -Match ('/restorePoints/{0}\z' -f ((Format-Z $sent) -replace '[-:]', ''))
        @($run.Result.findings | Where-Object { $_.id -ceq 'cosmos-restore-restore-timestamp' })[0].title | Should -Match 'latest point'
    }
}

Describe 'cosmos-restore: the region of the restored account' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { [System.Threading.Thread]::Sleep(2) }
    }

    It 'passes the twin region when it is one of the restorable locations, whatever the words that the two sides use: <Why>' -ForEach @(
        @{ Why = 'West US and westus'; Locations = @('West US', 'East US'); Region = 'westus' }
        @{ Why = 'the second location'; Locations = @('West US', 'East US'); Region = 'eastus' }
        @{ Why = 'a name with a number'; Locations = @('West US 3'); Region = 'westus3' }
        @{ Why = 'capitals'; Locations = @('WEST US'); Region = 'westus' }
        @{ Why = 'lower case with a space'; Locations = @('west us'); Region = 'westus' }
    ) {
        $restorable = Get-Restorable
        $restorable['properties']['restorableLocations'] = @(foreach ($name in $Locations) { @{ locationName = $name } })
        $run = Invoke-Cosmos @{ Restorable = $restorable; Region = $Region; Mode = 'preflight' }
        (Get-Check $run.Result 'region').state | Should -BeExactly 'pass'
    }

    It 'refuses a twin region that no restorable location is, creates nothing and says why: <Why>' -ForEach @(
        @{ Why = 'another region'; Locations = @('West US', 'East US'); Region = 'northeurope' }
        @{ Why = 'West US 2 is not West US'; Locations = @('West US 2'); Region = 'westus' }
        @{ Why = 'West US is not West US 2'; Locations = @('West US'); Region = 'westus2' }
    ) {
        $restorable = Get-Restorable
        $restorable['properties']['restorableLocations'] = @(foreach ($name in $Locations) { @{ locationName = $name } })
        $run = Invoke-Cosmos @{ Restorable = $restorable; Region = $Region }
        $run.Error | Should -BeNullOrEmpty
        $check = Get-Check $run.Result 'region'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'region-mismatch'
        $check.reason | Should -Match 'restored only to a region in which its source existed'
        (Get-Writes $run.World).Count | Should -Be 0
        @($run.Context.Restore.CleanupRefs).Count | Should -Be 0
        $run.Result.recoveryPoint | Should -BeNullOrEmpty
    }

    It 'names no region as unknown when the restorable account lists none' {
        $restorable = Get-Restorable
        $restorable['properties']['restorableLocations'] = @()
        $run = Invoke-Cosmos @{ Restorable = $restorable; Mode = 'preflight' }
        $check = Get-Check $run.Result 'region'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'source-region-unknown'
    }

    It 'asks for the restorable account with the region written as a path writes it, not as the service spells it' {
        $run = Invoke-Cosmos @{ Mode = 'preflight' }
        $reads = @($run.World.Log | Where-Object { $_.Path -ceq $script:RestorableId -and $_.Method -ceq 'GET' })
        $reads.Count | Should -Be 1
        $reads[0].Path | Should -BeExactly $script:RestorableId
    }

    It 'writes the location of the restored account as the restorable account spells it and gives the account that one location only (synthetic restorable account)' -ForEach @(
        @{ Region = 'westus'; Names = @('West US', 'East US') }
        @{ Region = 'eastus'; Names = @('West US', 'East US') }
        @{ Region = 'westus'; Names = @('west us', 'East US') }
    ) {
        $restorable = Get-Restorable
        $restorable['properties']['restorableLocations'] = @(foreach ($name in $Names) { @{ locationName = $name } })
        $run = Invoke-Cosmos @{ Restorable = $restorable; Region = $Region }
        $run.Error | Should -BeNullOrEmpty
        $put = Get-AccountPut $run.World
        $expected = @($Names | Where-Object { (ConvertTo-CosmosRegion -Text $_) -ceq $Region })[0]
        $put.Body['location'] | Should -BeExactly $expected
        @($put.Body['properties']['locations']).Count | Should -Be 1
        @($put.Body['properties']['locations'])[0]['locationName'] | Should -BeExactly $expected
        @($put.Body['properties']['locations'])[0]['failoverPriority'] | Should -Be 0
    }
}

Describe 'cosmos-restore: the restore request (synthetic: built from the REST reference and Learn)' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { [System.Threading.Thread]::Sleep(2) }
    }

    It 'creates one new account of the name of the run in the twin group and asks for everything in the request itself: public access off, local authentication off, TTL off' {
        $atText = Format-Z ([datetime]::UtcNow.AddDays(-2))
        $run = Invoke-Cosmos @{ At = $atText }
        $run.Error | Should -BeNullOrEmpty
        $put = Get-AccountPut $run.World
        $put.Path | Should -BeExactly $script:AccountId
        ($put.Path -split '/')[-1] | Should -Match '\Acosmos-[0-9a-f]{10}\z'
        $put.ApiVersion | Should -BeExactly $script:CosmosApi
        $body = $put.Body
        $body['location'] | Should -BeExactly 'West US'
        $body['tags']['drillId'] | Should -BeExactly $script:Run
        $body['tags']['forge-drill-id'] | Should -BeExactly $script:Run
        $body['tags']['forge-ttl-minutes'] | Should -BeExactly '480'
        $properties = $body['properties']
        $properties['createMode'] | Should -BeExactly 'Restore'
        $properties['databaseAccountOfferType'] | Should -BeExactly 'Standard'
        $properties['publicNetworkAccess'] | Should -BeExactly 'Disabled'
        $properties['disableLocalAuth'] | Should -BeTrue
        @($properties['locations']).Count | Should -Be 1
        $restore = $properties['restoreParameters']
        $restore['restoreMode'] | Should -BeExactly 'PointInTime'
        $restore['restoreSource'] | Should -BeExactly $script:RestorableId
        $restore['restoreTimestampInUtc'] | Should -BeExactly $atText
        $restore['restoreWithTtlDisabled'] | Should -BeTrue
        @($properties.Keys | Sort-Object) | Should -Be @('createMode', 'databaseAccountOfferType', 'disableLocalAuth', 'locations', 'publicNetworkAccess', 'restoreParameters')
        @($restore.Keys | Sort-Object) | Should -Be @('restoreMode', 'restoreSource', 'restoreTimestampInUtc', 'restoreWithTtlDisabled')
        @($run.World.Unexpected).Count | Should -Be 0
    }

    It 'disables TTL unless options.disableTtl says false: <Name>' -ForEach @(
        @{ Name = 'the default'; Option = @{}; Expected = $true }
        @{ Name = 'true'; Option = @{ disableTtl = $true }; Expected = $true }
        @{ Name = 'false'; Option = @{ disableTtl = $false }; Expected = $false }
    ) {
        $run = Invoke-Cosmos @{ Option = $Option }
        $run.Error | Should -BeNullOrEmpty
        $restore = (Get-AccountPut $run.World).Body['properties']['restoreParameters']
        $restore.Contains('restoreWithTtlDisabled') | Should -BeTrue
        $restore['restoreWithTtlDisabled'] | Should -Be $Expected
    }

    It 'sends no database list when the option is absent and the list that the option names in the member of the API when it is not (unverified: the entry of a list): <Api>' -ForEach @(
        @{ Api = 'Sql'; Member = 'databasesToRestore'; Names = $false }
        @{ Api = 'MongoDB'; Member = 'databasesToRestore'; Names = $false }
        @{ Api = 'Gremlin'; Member = 'gremlinDatabasesToRestore'; Names = $false }
        @{ Api = 'Table'; Member = 'tablesToRestore'; Names = $true }
    ) {
        $spec = Get-ApiSpec -Api $Api
        $absent = Invoke-Cosmos $spec
        $absent.Error | Should -BeNullOrEmpty
        $parameters = (Get-AccountPut $absent.World).Body['properties']['restoreParameters']
        foreach ($name in 'databasesToRestore', 'gremlinDatabasesToRestore', 'tablesToRestore') { $parameters.Contains($name) | Should -BeFalse -Because "the option is absent and $name must not be sent" }
        (Get-AccountPut $absent.World).Body['properties']['publicNetworkAccess'] | Should -BeExactly 'Disabled'

        $spec = Get-ApiSpec -Api $Api
        $spec['Option']['databasesToRestore'] = @('db-one', 'db-two')
        $listed = Invoke-Cosmos $spec
        $listed.Error | Should -BeNullOrEmpty
        $body = (Get-AccountPut $listed.World).Body
        $body['properties']['publicNetworkAccess'] | Should -BeExactly 'Disabled'
        $parameters = $body['properties']['restoreParameters']
        foreach ($name in 'databasesToRestore', 'gremlinDatabasesToRestore', 'tablesToRestore') {
            if ($name -cne $Member) { $parameters.Contains($name) | Should -BeFalse }
        }
        $given = $(if ($Names) { @($parameters[$Member]) } else { @($parameters[$Member] | ForEach-Object { $_['databaseName'] }) })
        $given | Should -Be @('db-one', 'db-two')
    }

    It 'asks the private endpoint for the group id of the API: <Api>' -ForEach @(
        @{ Api = 'Sql' }, @{ Api = 'MongoDB' }, @{ Api = 'Gremlin' }, @{ Api = 'Table' }
    ) {
        $spec = Get-ApiSpec -Api $Api
        $run = Invoke-Cosmos $spec
        $run.Error | Should -BeNullOrEmpty
        $put = @($run.World.Log | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/privateEndpoints/[^/]+\z' })[0]
        @($put.Body['properties']['privateLinkServiceConnections'])[0]['properties']['groupIds'] | Should -Be @($Api)
        @($put.Body['properties']['privateLinkServiceConnections'])[0]['properties']['privateLinkServiceId'] | Should -BeExactly $script:AccountId
    }

    It 'does not switch local authentication off a second time when the restore request already did' {
        $run = Invoke-Cosmos @{}
        $run.Error | Should -BeNullOrEmpty
        (Get-Writes $run.World 'PATCH').Count | Should -Be 0
        @($run.Result.findings | Where-Object { $_.id -ceq 'cosmos-restore-account-state' })[0].title | Should -Match 'off in the restore request'
    }

    It 'gives every wait the poll interval of options.pollSeconds and bounds the waits by options.timeoutMinutes counted from the start of the call' {
        $waits = [System.Collections.Generic.List[object]]::new()
        $realWait = Get-Command -Name Wait-DataRestoreResource -CommandType Function
        Mock Wait-DataRestoreResource ({ param($ResourceId, $ApiVersion, $ReadyWhen, $DeadlineUtc, $PollSeconds) $waits.Add(@{ PollSeconds = $PollSeconds; DeadlineUtc = $DeadlineUtc }); & $realWait -ResourceId $ResourceId -ApiVersion $ApiVersion -ReadyWhen $ReadyWhen -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds }.GetNewClosure())
        $start = [datetime]::UtcNow
        $run = Invoke-Cosmos @{ Option = @{ pollSeconds = 7; timeoutMinutes = 5 }; DeadlineSeconds = 3600 }
        $run.Error | Should -BeNullOrEmpty
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $waits.Count | Should -BeGreaterOrEqual 2
        foreach ($wait in $waits) {
            $wait.PollSeconds | Should -Be 7
            $wait.DeadlineUtc.ToUniversalTime() | Should -BeGreaterThan $start.AddMinutes(4.5)
            $wait.DeadlineUtc.ToUniversalTime() | Should -BeLessThan $start.AddMinutes(5.5)
        }
    }

    It 'ends the wait as unavailable(timeout) with the refs, and removes the account, when options.timeoutMinutes is the smallest number above 0 that the range allows and the account is never ready' {
        $run = Invoke-Cosmos @{ Option = @{ timeoutMinutes = 0.001 }; Setting = @{ NeverReady = $true }; DeadlineSeconds = 3600 }
        $run.Error | Should -BeNullOrEmpty
        $run.Result.failure.reason | Should -BeExactly 'timeout'
        (Get-Check $run.Result 'timeout').state | Should -BeExactly 'unavailable'
        @($run.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('cosmos-account')
        $run.World.Store.ContainsKey($script:AccountId.ToLowerInvariant()) | Should -BeFalse
    }

    It 'switches local authentication off with one PATCH right after the creation and before any private endpoint exists when the restore left it on (unverified: whether a restore honours disableLocalAuth)' {
        $run = Invoke-Cosmos @{ Setting = @{ HonourLocalAuth = $false } }
        $run.Error | Should -BeNullOrEmpty
        $patches = @($run.World.Log | Where-Object { $_.Method -ceq 'PATCH' })
        $patches.Count | Should -Be 1
        $patches[0].Path | Should -BeExactly $script:AccountId
        $patches[0].ApiVersion | Should -BeExactly $script:CosmosApi
        @($patches[0].Body.Keys) | Should -Be @('properties')
        @($patches[0].Body['properties'].Keys) | Should -Be @('disableLocalAuth')
        $patches[0].Body['properties']['disableLocalAuth'] | Should -BeTrue
        $put = Get-AccountPut $run.World
        $patches[0].Index | Should -BeGreaterThan $put.Index
        $firstNetwork = @($run.World.Log | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/privateDnsZones|/privateEndpoints' })[0]
        $patches[0].Index | Should -BeLessThan $firstNetwork.Index
        $reads = @($run.World.Log | Where-Object { $_.Method -ceq 'GET' -and $_.Path -ceq $script:AccountId -and $_.Index -gt $patches[0].Index -and $_.Index -lt $firstNetwork.Index })
        $reads.Count | Should -BeGreaterThan 0 -Because 'the account is read again after the switch and before any endpoint'
        @($run.Result.findings | Where-Object { $_.id -ceq 'cosmos-restore-account-state' })[0].title | Should -Match 'switched off by one update'
    }

    It 'fails closed and removes the account when local authentication is still on after the one update: engine-error, no endpoint, nothing left' {
        $run = Invoke-Cosmos @{ Option = @{ pollSeconds = 0.01 }; Setting = @{ HonourLocalAuth = $false; PatchHonoured = $false } }
        $run.Error | Should -BeNullOrEmpty
        $run.Result.failure.reason | Should -BeExactly 'engine-error'
        (Get-Check $run.Result 'engine-error').state | Should -BeExactly 'unavailable'
        (Get-Writes $run.World 'PATCH').Count | Should -Be 1
        @($run.World.Log | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/privateDnsZones|/privateEndpoints' }).Count | Should -Be 0
        $run.World.Store.ContainsKey($script:AccountId.ToLowerInvariant()) | Should -BeFalse
        (Get-Deleted $run.World) | Should -Be @($script:AccountId)
        $run.Result.recoveryPoint | Should -BeNullOrEmpty
        @($run.Result.restoredRefs).Count | Should -Be 0
    }
}

Describe 'cosmos-restore: a restore that is not private did not complete' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { [System.Threading.Thread]::Sleep(2) }
    }

    It 'removes everything that it created and answers unavailable(private-endpoint) when the account stays reachable: <Name>' -ForEach @(
        @{ Name = 'public access left on by the service'; Setting = @{ ForcePublic = $true }; Token = 'public-access-not-disabled' }
        @{ Name = 'an IP rule'; Setting = @{ IpRule = $true }; Token = 'ip-rule-present' }
        @{ Name = 'a virtual network rule'; Setting = @{ VnetRule = $true }; Token = 'network-rule-present' }
    ) {
        $run = Invoke-Cosmos @{ Setting = $Setting }
        $run.Error | Should -BeNullOrEmpty
        $run.Result.failure.reason | Should -BeExactly 'private-endpoint'
        $run.Result.failure.detail | Should -Match $Token
        (Get-Check $run.Result 'private-endpoint').state | Should -BeExactly 'unavailable'
        $run.Result.recoveryPoint | Should -BeNullOrEmpty
        foreach ($name in 'requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt') { $run.Result.$name | Should -BeNullOrEmpty }
        @($run.Result.restoredRefs).Count | Should -Be 0
        foreach ($key in @($run.World.Store.Keys)) { $key | Should -Not -Match 'databaseaccounts|privatednszones|privateendpoints' }
        (Get-Deleted $run.World)[0] | Should -BeExactly $script:PeId
        (Get-Deleted $run.World)[-1] | Should -BeExactly $script:AccountId
        @($run.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('private-endpoint', 'private-dns-zone', 'cosmos-account')
    }

    It 'answers unavailable(private-endpoint) when the connection is never approved before the deadline, and removes everything' {
        $run = Invoke-Cosmos @{ Setting = @{ ConnectionStatus = 'Pending' }; DeadlineSeconds = 4 }
        $run.Error | Should -BeNullOrEmpty
        $run.Result.failure.reason | Should -BeExactly 'private-endpoint'
        $run.Result.failure.detail | Should -Match 'not Approved'
        foreach ($key in @($run.World.Store.Keys)) { $key | Should -Not -Match 'databaseaccounts|privatednszones|privateendpoints' }
    }

    It 'does not take the Approved connection of another private endpoint for its own: the wait is for the connection of the endpoint that this run created' {
        $run = Invoke-Cosmos @{ Setting = @{ ForeignEndpoint = $true }; DeadlineSeconds = 4 }
        $run.Error | Should -BeNullOrEmpty
        $run.Result.failure.reason | Should -BeExactly 'private-endpoint'
        $run.Result.failure.detail | Should -Match 'not Approved'
        $run.Result.recoveryPoint | Should -BeNullOrEmpty
        foreach ($key in @($run.World.Store.Keys)) { $key | Should -Not -Match 'databaseaccounts|privatednszones|privateendpoints' }
    }

    It 'answers unavailable(target-vnet) when the twin network has no subnet for a private endpoint, and removes the account that it had created' {
        $run = Invoke-Cosmos @{ Subnet = @('snet-forge-vm') }
        $run.Error | Should -BeNullOrEmpty
        $run.Result.failure.reason | Should -BeExactly 'target-vnet'
        (Get-Check $run.Result 'target-vnet') | Should -Not -BeNullOrEmpty
        @($run.World.Log | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/privateEndpoints' }).Count | Should -Be 0
        $run.World.Store.ContainsKey($script:AccountId.ToLowerInvariant()) | Should -BeFalse
        (Get-Deleted $run.World) | Should -Be @($script:AccountId)
    }

    It 'answers unavailable(engine-error) when the service fails the restored account, and removes it' {
        $run = Invoke-Cosmos @{ Setting = @{ FailProvisioning = $true } }
        $run.Result.failure.reason | Should -BeExactly 'engine-error'
        $run.World.Store.ContainsKey($script:AccountId.ToLowerInvariant()) | Should -BeFalse
    }

    It 'answers unavailable(timeout) with the refs when the account is not ready before the deadline, and removes it (a deadline is never thrown)' {
        $run = Invoke-Cosmos @{ Setting = @{ NeverReady = $true }; DeadlineSeconds = 3 }
        $run.Error | Should -BeNullOrEmpty
        $run.Result.failure.reason | Should -BeExactly 'timeout'
        (Get-Check $run.Result 'timeout').state | Should -BeExactly 'unavailable'
        @($run.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('cosmos-account')
        $run.World.Store.ContainsKey($script:AccountId.ToLowerInvariant()) | Should -BeFalse
    }

    It 'answers unavailable(timeout) and never throws when the deadline has passed before the first call' {
        $run = Invoke-Cosmos @{ DeadlineSeconds = -30 }
        $run.Error | Should -BeNullOrEmpty
        (Get-Check $run.Result 'timeout').state | Should -BeExactly 'unavailable'
        (Get-Writes $run.World).Count | Should -Be 0
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
    }

    It 'lets the finally block remove exactly the refs created so far after a failure injected at each create call: <Name>' -ForEach @(
        @{ Name = 'the restore request'; Fail = '^PUT .*/databaseAccounts/[^/?]+$'; Setting = @{}; Refs = @('cosmos-account'); Gone = @() }
        @{ Name = 'the switch of local authentication'; Fail = '^PATCH '; Setting = @{ HonourLocalAuth = $false }; Refs = @('cosmos-account'); Gone = @('account') }
        @{ Name = 'the private DNS zone'; Fail = '^PUT .*/privateDnsZones/[^/?]+$'; Setting = @{}; Refs = @('cosmos-account', 'private-dns-zone'); Gone = @('account') }
        @{ Name = 'the private endpoint'; Fail = '^PUT .*/privateEndpoints/[^/?]+$'; Setting = @{}; Refs = @('cosmos-account', 'private-dns-zone', 'private-endpoint'); Gone = @('zone', 'account') }
    ) {
        $merged = @{ FailRequest = $Fail }
        foreach ($key in $Setting.Keys) { $merged[$key] = $Setting[$key] }
        $run = Invoke-Cosmos @{ Setting = $merged }
        $run.Error | Should -BeNullOrEmpty
        $run.Result.failure.reason | Should -BeExactly 'engine-error'
        $run.Result.failure.detail | Should -Match 'status 500'
        foreach ($key in @($run.World.Store.Keys)) { $key | Should -Not -Match 'databaseaccounts|privatednszones|privateendpoints' }
        $failing = @($run.World.Log | Where-Object { $_.Method -cne 'GET' -and ('{0} {1}' -f $_.Method, $_.Path) -match $Fail })[0]
        @($failing.Refs | ForEach-Object { ($_ -split ' ')[0] }) | Should -Be $Refs -Because 'the ref of what the call creates is recorded before the call'
        @($run.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @($Refs[($Refs.Count - 1)..0])
        $deleted = Get-Deleted $run.World
        $expectedDeleted = @(foreach ($thing in $Gone) { switch ($thing) { 'account' { $script:AccountId } 'zone' { $script:ZoneId } } })
        foreach ($path in $expectedDeleted) { $deleted | Should -Contain $path }
        $deleted.Count | Should -Be ($expectedDeleted.Count + @($deleted | Where-Object { $_ -match '/virtualNetworkLinks/' }).Count)
        $owners = [System.Collections.Generic.List[string]]::new()
        foreach ($call in @($run.World.Log | Where-Object { $_.Index -gt $failing.Index -and $_.Method -ceq 'GET' -and $_.Path -match '/providers/Microsoft\.Resources/tags/default\z' })) {
            $owner = $call.Path -replace '/providers/Microsoft\.Resources/tags/default\z', ''
            if (-not $owners.Contains($owner)) { $owners.Add($owner) }
        }
        $names = @{ 'cosmos-account' = 'databaseAccounts'; 'private-dns-zone' = 'privateDnsZones'; 'private-endpoint' = 'privateEndpoints' }
        $seen = @($owners | ForEach-Object { ($_ -split '/providers/Microsoft\.[A-Za-z]+/')[-1] -split '/' | Select-Object -First 1 })
        $seen | Should -Be @($Refs[($Refs.Count - 1)..0] | ForEach-Object { $names[$_] }) -Because 'the executor proves and removes in the reverse order of the creation'
    }
}

Describe 'cosmos-restore: a completed restore (synthetic world)' {

    BeforeAll {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { [System.Threading.Thread]::Sleep(2) }
        $script:Honoured = Invoke-Cosmos @{}
        $script:Patched = Invoke-Cosmos @{ Setting = @{ HonourLocalAuth = $false } }
    }

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { [System.Threading.Thread]::Sleep(2) }
    }

    It 'answers one complete restore-provider-result result that the conversion of the stage-module framework accepts, with no failure and no unavailable check: <Name>' -ForEach @(
        @{ Name = 'local authentication off in the request'; Which = 'Honoured' }
        @{ Name = 'local authentication switched off afterwards'; Which = 'Patched' }
    ) {
        $run = Get-Variable -Name $Which -Scope Script -ValueOnly
        $run.Error | Should -BeNullOrEmpty
        $run.Output.Count | Should -Be 1
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($run.Result.preflight.checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
        @($run.Result.preflight.checks | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'retention', 'region', 'target-group', 'target-vnet', 'role', 'private-endpoint')
        $stage = ConvertTo-RestoreModuleResult -Result $run.Result
        $stage.coverage.state | Should -BeExactly 'complete'
        $stage.module.id | Should -BeExactly 'cosmos-restore'
        @($run.World.Unexpected).Count | Should -Be 0
        Assert-NoSecretInResult -Result $run.Result
    }

    It 'names the provider, the recovery point and the account that the twin now holds, and omits sourceVaultId and restorePointId' {
        $result = $script:Patched.Result
        $result.provider.id | Should -BeExactly 'cosmos-restore'
        $result.provider.kind | Should -BeExactly 'native'
        $result.recoveryPoint.tier | Should -BeExactly 'pitr'
        $result.recoveryPoint.source | Should -BeExactly 'pitr'
        $result.recoveryPoint.consistency | Should -BeExactly 'unknown'
        @($result.recoveryPoint.PSObject.Properties.Name | Sort-Object) | Should -Be @('consistency', 'createdAt', 'id', 'source', 'tier')
        $result.recoveryPoint.id | Should -Match ('\A{0}/restorePoints/[0-9]{{8}}T[0-9]{{6}}Z\z' -f [regex]::Escape($script:RestorableId))
        @($result.restoredRefs).Count | Should -Be 1
        $ref = @($result.restoredRefs)[0]
        @($ref.PSObject.Properties.Name | Sort-Object) | Should -Be @('kind', 'resourceId', 'shape')
        $ref.kind | Should -BeExactly 'cosmos-account'
        $ref.shape | Should -BeExactly 'database'
        $ref.resourceId | Should -BeExactly $script:AccountId
    }

    It 'writes every time as UTC text with Z and keeps them in the order of the run' {
        $result = $script:Patched.Result
        foreach ($name in 'requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt') { $result.$name | Should -Match '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z' }
        [datetime]::Parse($result.jobCompletedAt, $script:Utc, [System.Globalization.DateTimeStyles]::AdjustToUniversal) | Should -BeGreaterOrEqual ([datetime]::Parse($result.requestedAt, $script:Utc, [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        [datetime]::Parse($result.dataReadyAt, $script:Utc, [System.Globalization.DateTimeStyles]::AdjustToUniversal) | Should -BeGreaterOrEqual ([datetime]::Parse($result.jobCompletedAt, $script:Utc, [System.Globalization.DateTimeStyles]::AdjustToUniversal))
    }

    It 'lists the refs in the reverse order of the creation: the private endpoint, the private DNS zone and the account (each recorded before its create call)' {
        $result = $script:Patched.Result
        @($result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('private-endpoint', 'private-dns-zone', 'cosmos-account')
        @($result.cleanupRefs | ForEach-Object { $_.resourceId }) | Should -Be @($script:PeId, $script:ZoneId, $script:AccountId)
        foreach ($ref in @($result.cleanupRefs)) { $ref.createdByRunId | Should -BeExactly $script:Run }
        $world = $script:Patched.World
        $account = Get-AccountPut $world
        @($account.Refs) | Should -Be @("cosmos-account $script:AccountId")
        $zone = @($world.Log | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -ceq $script:ZoneId })[0]
        @($zone.Refs) | Should -Be @("cosmos-account $script:AccountId", "private-dns-zone $script:ZoneId")
        $endpoint = @($world.Log | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -ceq $script:PeId })[0]
        @($endpoint.Refs) | Should -Be @("cosmos-account $script:AccountId", "private-dns-zone $script:ZoneId", "private-endpoint $script:PeId")
    }

    It 'deletes nothing after a completed, verified private restore: the finally block does not call the executor' {
        (Get-Writes $script:Patched.World 'DELETE').Count | Should -Be 0
        (Get-Writes $script:Honoured.World 'DELETE').Count | Should -Be 0
        $script:Patched.World.Store.ContainsKey($script:AccountId.ToLowerInvariant()) | Should -BeTrue
        $script:Patched.World.Store.ContainsKey($script:PeId.ToLowerInvariant()) | Should -BeTrue
    }

    It 'makes Azure Resource Manager calls only: no host, no key, no connection string, no data read, no data-plane role and no role assignment, and writes only in the twin group' {
        $world = $script:Patched.World
        $calls = @($world.Mock.Calls.ToArray())
        $calls.Count | Should -BeGreaterThan 20
        foreach ($call in $calls) {
            $call.Path | Should -Match '\A/subscriptions/'
            $call.Resource | Should -BeNullOrEmpty
            $call.Path | Should -Not -Match '(?i)listKeys|listConnectionStrings|readonlykeys|regenerateKey|connectionStrings|sqlRoleDefinitions|sqlRoleAssignments|roleAssignments|roleDefinitions'
            $call.Path | Should -Not -Match '(?i)/(sqlDatabases|mongodbDatabases|gremlinDatabases|cassandraKeyspaces|tables|containers|collections|colls|docs|dbs)(/|\z)'
            $call.Method | Should -BeIn @('GET', 'PUT', 'PATCH')
        }
        @($world.Mock.Violations).Count | Should -Be 0
        @($world.Unexpected).Count | Should -Be 0
        Assert-OnlyTwinWrites -Mock $world.Mock -Context $script:Patched.Context
        @($script:Patched.Result.cleanupRefs + $script:Patched.Result.restoredRefs | ForEach-Object { $_.kind }) | Should -Not -Contain 'role-assignment'
    }

    It 'asks for the permissions of the caller at the restorable account and at the twin group, and nowhere else' {
        $reads = @($script:Patched.World.Log | Where-Object { $_.Path -match '/providers/Microsoft\.Authorization/' } | ForEach-Object { $_.Path })
        $reads.Count | Should -Be 2
        $reads | Should -Contain "$script:RestorableId/providers/Microsoft.Authorization/permissions"
        $reads | Should -Contain "$script:TwinGroupId/providers/Microsoft.Authorization/permissions"
    }

    It 'finds the cost in the unit GB-restored and never in dollars: <Name>' -ForEach @(
        @{ Name = 'no size is reported'; Size = $null }
        @{ Name = 'the restorable account reports a size (unverified: the member dataSizeInGb)'; Size = 12.5 }
    ) {
        $restorable = Get-Restorable
        if ($null -ne $Size) { $restorable['properties']['dataSizeInGb'] = $Size }
        $run = Invoke-Cosmos @{ Restorable = $restorable }
        $run.Error | Should -BeNullOrEmpty
        $run.Result.cost.unit | Should -BeExactly 'GB-restored'
        $run.Result.cost.PSObject.Properties['estimatedUsd'] | Should -BeNullOrEmpty
        if ($null -eq $Size) { $run.Result.cost.PSObject.Properties['meteredUnits'] | Should -BeNullOrEmpty }
        else { $run.Result.cost.meteredUnits | Should -Be $Size }
        (ConvertTo-RestoreModuleResult -Result $run.Result).cost.unit | Should -BeExactly 'GB-restored'
    }

    It 'says four facts as info and advisory findings of the form cosmos-restore-FACT, with numbers in the title' {
        $findings = @($script:Patched.Result.findings)
        @($findings | ForEach-Object { $_.id }) | Should -Be @('cosmos-restore-backup-mode', 'cosmos-restore-restore-timestamp', 'cosmos-restore-private-networking', 'cosmos-restore-account-state')
        foreach ($finding in $findings) {
            $finding.severity | Should -BeExactly 'info'
            $finding.category | Should -BeExactly 'advisory'
            $finding.title | Should -Not -BeNullOrEmpty
        }
        $findings[0].title | Should -Match 'continuous backup, tier Continuous30Days: a restore reaches back 30 days'
        $findings[1].title | Should -Match ('{0} UTC' -f [regex]::Escape($script:Patched.Result.recoveryPoint.createdAt))
        $findings[2].title | Should -Match 'public network access disabled'
        $findings[3].title | Should -Match 'Succeeded'
    }

    It 'removes what it created through the executor in one pass, and the second pass skips all of it' {
        $run = Invoke-Cosmos @{}
        $run.Error | Should -BeNullOrEmpty
        $first = Invoke-RestoreCleanup -CleanupRefs $run.Result.cleanupRefs -Context $run.Context -Confirm:$false
        @($first.removed).Count | Should -Be 3
        @($first.failed).Count | Should -Be 0
        @($first.removed | ForEach-Object { $_.kind }) | Should -Be @('private-endpoint', 'private-dns-zone', 'cosmos-account')
        foreach ($key in @($run.World.Store.Keys)) { $key | Should -Not -Match 'databaseaccounts|privatednszones|privateendpoints' }
        $second = Invoke-RestoreCleanup -CleanupRefs $run.Result.cleanupRefs -Context $run.Context -Confirm:$false
        @($second.skipped).Count | Should -Be 3
        @($second.removed).Count | Should -Be 0
        @($second.failed).Count | Should -Be 0
    }

    It 'does not list a private DNS zone that it did not create: a zone of the twin group that another owner made and that is linked to the twin network is reused' {
        $vnetId = $script:Patched.Context.Twin.VnetId
        $zone = @{ id = $script:ZoneId; name = $script:ZoneName; tags = @{ drillId = 'dr-someone-else' }; properties = @{ provisioningState = 'Succeeded' } }
        $link = @{ id = "$script:ZoneId/virtualNetworkLinks/link-existing"; name = 'link-existing'; properties = @{ virtualNetwork = @{ id = $vnetId }; registrationEnabled = $false; virtualNetworkLinkState = 'Completed'; provisioningState = 'Succeeded' } }
        $run = Invoke-Cosmos @{ Resource = @($zone, $link) }
        $run.Error | Should -BeNullOrEmpty
        @($run.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('private-endpoint', 'cosmos-account')
        @($run.World.Log | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -match '/privateDnsZones' }).Count | Should -Be 0
    }
}

Describe 'cosmos-restore: the roles are verified and never granted' {

    BeforeAll {
        Import-Module (Join-Path $script:Lib 'RestoreRole.psm1') -ErrorAction Stop
    }

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { [System.Threading.Thread]::Sleep(2) }
        Mock Invoke-WithRestoreRole { throw 'the role helper was reached' }
    }

    It 'calls no role helper and no role command at all, and names no data-plane role or key operation (AST of the provider)' {
        $commands = @($script:ProviderAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        $commands | Should -Not -Contain 'Invoke-WithRestoreRole'
        @($commands | Where-Object { $_ -match 'RoleAssignment|RoleDefinition|WithRestoreRole|^Grant-' }).Count | Should -Be 0
        $strings = @($script:ProviderAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
        foreach ($word in 'sqlRoleDefinitions', 'sqlRoleAssignments', 'roleAssignments', 'roleDefinitions', 'listKeys', 'listConnectionStrings', 'readonlykeys', 'regenerateKey') {
            @($strings | Where-Object { $_ -match [regex]::Escape($word) }).Count | Should -Be 0 -Because "the provider must not name $word"
        }
    }

    It 'never reaches the role helper, in a completed run, a failed run, a pre-flight or under -WhatIf: <Name>' -ForEach @(
        @{ Name = 'completed'; Spec = @{} }
        @{ Name = 'failed (public access left on)'; Spec = @{ Setting = @{ ForcePublic = $true } } }
        @{ Name = 'pre-flight'; Spec = @{ Mode = 'preflight' } }
        @{ Name = 'what-if'; Spec = @{ Mode = 'whatif' } }
    ) {
        $run = Invoke-Cosmos $Spec
        $run.Error | Should -BeNullOrEmpty
        Should -Invoke -CommandName Invoke-WithRestoreRole -Times 0 -Exactly -Scope It
    }

    It 'verifies CosmosRestoreOperator at the restorable account and the right to write and delete accounts at the twin group, never at a resource group of the source' {
        $run = Invoke-Cosmos @{ Mode = 'preflight' }
        (Get-Check $run.Result 'role').state | Should -BeExactly 'pass'
        $reads = @($run.World.Log | Where-Object { $_.Path -match '/providers/Microsoft\.Authorization/permissions\z' })
        $reads.Count | Should -Be 2
        $scopes = @($reads | ForEach-Object { $_.Path -replace '/providers/Microsoft\.Authorization/permissions\z', '' })
        $scopes | Should -Contain $script:RestorableId
        $scopes | Should -Contain $script:TwinGroupId
        @($reads | ForEach-Object { $_.ApiVersion } | Select-Object -Unique) | Should -Be @(Get-DataRestoreApiVersion -Service 'authorization')
        @($run.World.Log | Where-Object { $_.Path -match "resourceGroups/$script:ProdRg/providers/Microsoft\.Authorization" }).Count | Should -Be 0
    }

    It 'does not take the right of the twin group for the role at the restorable account, nor the reverse: the grant at the wrong scope is a missing role' {
        $swapped = @{ RestorablePermission = (Read-Fixture -Name 'synthetic-permissions-account-write.json'); TwinPermission = (Read-Fixture -Name 'synthetic-permissions-restore-operator.json') }
        $run = Invoke-Cosmos @{ Setting = $swapped }
        $check = Get-Check $run.Result 'role'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'CosmosRestoreOperator'
        $check.reason | Should -Match 'write and to delete'
        (Get-Writes $run.World).Count | Should -Be 0
        $run.Result.recoveryPoint | Should -BeNullOrEmpty
    }

    It 'says which side is missing and that Forge never grants it: <Name>' -ForEach @(
        @{ Name = 'CosmosRestoreOperator'; Side = 'RestorablePermission'; Match = 'CosmosRestoreOperator'; Not = 'write and to delete' }
        @{ Name = 'the right to write and delete accounts'; Side = 'TwinPermission'; Match = 'granted by the operator and verified, and Forge never grants it'; Not = 'CosmosRestoreOperator' }
    ) {
        $run = Invoke-Cosmos @{ Setting = @{ $Side = (Read-Fixture -Name 'synthetic-permissions-none.json') } }
        $check = Get-Check $run.Result 'role'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match $Match
        $check.reason | Should -Match 'action-not-granted'
        $check.reason | Should -Not -Match $Not
        (Get-Writes $run.World).Count | Should -Be 0
    }

    It 'refuses a twin group where only one of the two rights is granted, because a run that cannot remove what it creates must not start: <Name>' -ForEach @(
        @{ Name = 'write without delete'; Granted = @('Microsoft.DocumentDB/databaseAccounts/read', 'Microsoft.DocumentDB/databaseAccounts/write') }
        @{ Name = 'delete without write'; Granted = @('Microsoft.DocumentDB/databaseAccounts/read', 'Microsoft.DocumentDB/databaseAccounts/delete') }
    ) {
        $twin = Read-Fixture -Name 'synthetic-permissions-account-write.json'
        $twin['value'][0]['actions'] = $Granted
        $run = Invoke-Cosmos @{ Setting = @{ TwinPermission = $twin } }
        $check = Get-Check $run.Result 'role'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'write and to delete'
        $check.reason | Should -Not -Match 'CosmosRestoreOperator'
        (Get-Writes $run.World).Count | Should -Be 0
        $run.Result.recoveryPoint | Should -BeNullOrEmpty
    }

    It 'refuses the restore action when a not-action removes it, and when only the read actions are granted' {
        $notAction = Read-Fixture -Name 'synthetic-permissions-restore-operator.json'
        $notAction['value'][0]['notActions'] = @('Microsoft.DocumentDB/locations/restorableDatabaseAccounts/restore/action')
        $readOnly = Read-Fixture -Name 'synthetic-permissions-restore-operator.json'
        $readOnly['value'][0]['actions'] = @('Microsoft.DocumentDB/locations/restorableDatabaseAccounts/read')
        foreach ($permission in $notAction, $readOnly) {
            $run = Invoke-Cosmos @{ Setting = @{ RestorablePermission = $permission }; Mode = 'preflight' }
            (Get-Check $run.Result 'role').state | Should -BeExactly 'unavailable'
        }
    }

    It 'accepts the permissions of an owner (a star) at both scopes' {
        $owner = @{ value = @(@{ actions = @('*'); notActions = @(); dataActions = @(); notDataActions = @() }) }
        $run = Invoke-Cosmos @{ Setting = @{ RestorablePermission = $owner; TwinPermission = $owner }; Mode = 'preflight' }
        (Get-Check $run.Result 'role').state | Should -BeExactly 'pass'
    }

    It 'says that it could not verify when the permissions cannot be read: <Name>' -ForEach @(
        @{ Name = 'at the restorable account (unverified: that the permissions API answers there)'; Setting = @{ RestorablePermissionStatus = 404 } }
        @{ Name = 'at the twin group'; Setting = @{ TwinPermissionStatus = 403 } }
    ) {
        $run = Invoke-Cosmos @{ Setting = $Setting; Mode = 'preflight' }
        $check = Get-Check $run.Result 'role'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'probe-unavailable'
    }
}

Describe 'cosmos-restore: safety' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { [System.Threading.Thread]::Sleep(2) }
    }

    It 'refuses a twin group that is the source CELL group before any call: the guard comes first and throws' {
        $context = New-Context
        $context.Twin.ResourceGroup = $context.SourceCellRg
        $run = Invoke-Cosmos @{ Context = $context }
        $run.Error | Should -Not -BeNullOrEmpty
        $run.Error.Exception.Message | Should -Match 'SAFETY GUARD'
        $run.Output.Count | Should -Be 0
        @($run.World.Mock.Calls).Count | Should -Be 0
    }

    It 'refuses to write toward the production group of the manifest even when the context names it as the twin group (the write target is asserted before every write), and answers unavailable(engine-error) with the type of the refusal instead of throwing it' {
        $source = "/subscriptions/$script:Sub/resourceGroups/rg-other-src/providers/Microsoft.DocumentDB/databaseAccounts/cosmos-src-synthetic"
        $context = New-Context -Option @{ sourceResourceId = $source }
        $context.Twin.ResourceGroup = $script:ProdRg
        $context.Twin.VnetId = "/subscriptions/$script:Sub/resourceGroups/$script:ProdRg/providers/Microsoft.Network/virtualNetworks/vnet-forge-twin"
        $run = Invoke-Cosmos @{ Context = $context; Option = @{ sourceResourceId = $source } }
        $run.Error | Should -BeNullOrEmpty
        $run.Output.Count | Should -Be 1
        $refused = Get-Check $run.Result 'engine-error'
        $refused.state | Should -BeExactly 'unavailable'
        $refused.reason | Should -BeExactly 'The restore stopped on an error of the type DataRestoreWriteRefused.'
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        (Get-Writes $run.World).Count | Should -Be 0
        @($context.Restore.CleanupRefs).Count | Should -Be 0
    }

    It 'makes no write, records no ref and sends no private-access call under -WhatIf, and says what it would do' {
        $run = Invoke-Cosmos @{ Mode = 'whatif' }
        $run.Error | Should -BeNullOrEmpty
        (Get-Writes $run.World).Count | Should -Be 0
        @($run.Context.Restore.CleanupRefs).Count | Should -Be 0
        @($run.World.Log | Where-Object { $_.Path -match 'privateDnsZones|privateEndpoints|virtualNetworks' -or $_.Path -like "$script:AccountId*" }).Count | Should -Be 0
        @($run.Result.findings).Count | Should -BeGreaterThan 0
        @($run.Result.preflight.checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
        $run.Result.recoveryPoint | Should -BeNullOrEmpty
        @($run.Result.restoredRefs).Count | Should -Be 0
        ConvertTo-RestoreModuleResult -Result $run.Result | Should -Not -BeNullOrEmpty
    }

    It 'carries the planned calls of a -WhatIf run as the findings cosmos-restore-plan-N, N from 1 without a gap: four sentences in the order of the calls, severity info, category advisory, nothing else in a finding and no other finding' {
        $run = Invoke-Cosmos @{ Mode = 'whatif' }
        $run.Error | Should -BeNullOrEmpty
        $findings = @($run.Result.findings)
        $findings.Count | Should -Be 4
        for ($index = 0; $index -lt $findings.Count; $index++) { $findings[$index].id | Should -BeExactly ('cosmos-restore-plan-{0}' -f ($index + 1)) }
        foreach ($finding in $findings) {
            $finding.severity | Should -BeExactly 'info'
            $finding.category | Should -BeExactly 'advisory'
            $finding.title | Should -MatchExactly '\AWhat if: [^.]{20,}\.\z'
            @($finding.PSObject.Properties.Name | Sort-Object) | Should -Be @('category', 'id', 'severity', 'title')
        }
        $phrase = @('restore the source Cosmos DB account', 'switch local authentication', 'private DNS zone', 'to be Approved')
        for ($index = 0; $index -lt $phrase.Count; $index++) { $findings[$index].title | Should -MatchExactly ([regex]::Escape($phrase[$index])) -Because "the planned call $($index + 1) says: $($phrase[$index])" }
    }

    It 'adds no plan finding when the call is not a -WhatIf run that passed the pre-flight: a real run, a pre-flight and a -WhatIf run that stops at an unavailable check' {
        $real = Invoke-Cosmos @{}
        $real.Error | Should -BeNullOrEmpty
        @($real.Result.findings | Where-Object { $_.id -clike '*-plan-*' }).Count | Should -Be 0
        $preflight = Invoke-Cosmos @{ Mode = 'preflight' }
        @($preflight.Result.PSObject.Properties.Name) | Should -Be @('checks')
        $stopped = Invoke-Cosmos @{ Mode = 'whatif'; Source = (Read-Fixture -Name 'synthetic-periodic-account.json') }
        $stopped.Error | Should -BeNullOrEmpty
        (Get-Check $stopped.Result 'customer-config').state | Should -BeExactly 'unavailable'
        @($stopped.Result.PSObject.Properties | Where-Object { $_.Name -ceq 'findings' }).Count | Should -Be 0
    }

    It 'adopts the account that the proof says this run created: a second run makes no second account and lists each ref once, and reports the point of the first run' {
        $first = Invoke-Cosmos @{ At = $null }
        $first.Error | Should -BeNullOrEmpty
        $putsBefore = @($first.World.Log | Where-Object { $_.Method -ceq 'PUT' }).Count
        [System.Threading.Thread]::Sleep(1500)
        $second = Invoke-Cosmos @{ At = $null; Context = $first.Context; World = $first.World; DeadlineSeconds = 60 }
        $second.Error | Should -BeNullOrEmpty
        @($first.World.Log | Where-Object { $_.Method -ceq 'PUT' -and $_.Path -ceq $script:AccountId }).Count | Should -Be 1
        @($first.Context.Restore.CleanupRefs | ForEach-Object { '{0} {1}' -f $_.kind, $_.resourceId } | Sort-Object -Unique).Count | Should -Be @($first.Context.Restore.CleanupRefs).Count
        @($second.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('private-endpoint', 'private-dns-zone', 'cosmos-account')
        $second.Result.recoveryPoint.createdAt | Should -BeExactly $first.Result.recoveryPoint.createdAt
        $second.Result.requestedAt | Should -Not -BeExactly $first.Result.requestedAt
        $second.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $putsBefore | Should -BeGreaterThan 3
    }

    It 'neither adopts nor changes an account of the name of the run that another run created or that no tag proves: <Name>' -ForEach @(
        @{ Name = 'another run''s tag'; Tags = @{ drillId = 'dr-someone-else' } }
        @{ Name = 'no tag'; Tags = @{} }
    ) {
        $existing = @{ id = $script:AccountId; name = $script:AccountName; tags = $Tags; properties = @{ provisioningState = 'Succeeded'; locations = @() } }
        $run = Invoke-Cosmos @{ Resource = @($existing) }
        $run.Error | Should -BeNullOrEmpty
        $check = Get-Check $run.Result 'target-group'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -Match 'neither adopted nor changed'
        (Get-Writes $run.World).Count | Should -Be 0
        @($run.Context.Restore.CleanupRefs).Count | Should -Be 0
        $run.World.Store.ContainsKey($script:AccountId.ToLowerInvariant()) | Should -BeTrue
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
    }
}

Describe 'cosmos-restore: an exception is returned as unavailable(engine-error) and never thrown' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { [System.Threading.Thread]::Sleep(2) }
    }

    It 'answers unavailable(engine-error) with the type of an exception that nothing names and never its message, and removes the account that the call created: <ErrorType>' -ForEach @(
        @{ ErrorType = 'System.InvalidOperationException'; Expected = 'InvalidOperationException' }
        @{ ErrorType = 'System.ArgumentException'; Expected = 'ArgumentException' }
        @{ ErrorType = 'System.NullReferenceException'; Expected = 'NullReferenceException' }
    ) {
        Mock Wait-DataRestoreResource ({ throw ([System.Activator]::CreateInstance([type]$ErrorType, [object[]]@('a secret message'))) }.GetNewClosure())
        $run = Invoke-Cosmos @{}
        $run.Error | Should -BeNullOrEmpty
        $run.Output.Count | Should -Be 1
        $run.Result.failure.reason | Should -BeExactly 'engine-error'
        $run.Result.failure.detail | Should -BeExactly ('The restore stopped on an error of the type {0}.' -f $Expected)
        (Get-Check $run.Result 'engine-error').state | Should -BeExactly 'unavailable'
        (ConvertTo-Json -InputObject $run.Result -Depth 8) | Should -Not -Match 'secret'
        @($run.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('cosmos-account')
        $run.World.Store.ContainsKey($script:AccountId.ToLowerInvariant()) | Should -BeFalse
        $deleted = Get-Deleted $run.World
        $deleted | Should -Contain $script:AccountId
        ConvertTo-RestoreModuleResult -Result $run.Result | Should -Not -BeNullOrEmpty
    }

    It 'names the status and the service code of a failed call and never its message: <Name>' -ForEach @(
        @{ Name = 'a service code'; Code = 'InternalServerError'; Said = 'InternalServerError' }
        @{ Name = 'a service code of 64 characters'; Code = ('A' * 64); Said = ('A' * 64) }
        @{ Name = 'a service code of 65 characters, which is read as none'; Code = ('A' * 65); Said = 'none' }
    ) {
        $run = Invoke-Cosmos @{ Setting = @{ FailRequest = '^PUT .*/databaseAccounts/[^/?]+$'; FailCode = $Code } }
        $run.Error | Should -BeNullOrEmpty
        $run.Result.failure.reason | Should -BeExactly 'engine-error'
        $run.Result.failure.detail | Should -BeExactly ('A call to Azure Resource Manager failed with the status 500 and the service code {0}.' -f $Said)
        @($run.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('cosmos-account')
    }

    It 'names the status unknown and the service code none when the failed call carries neither, and never its message' {
        Mock Wait-DataRestoreResource ({ throw ([System.Management.Automation.ErrorRecord]::new([ScanAzRestFailed]::new(1, $null, $null, [string[]]@(), 'a secret message'), 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)) }.GetNewClosure())
        $run = Invoke-Cosmos @{}
        $run.Error | Should -BeNullOrEmpty
        $run.Result.failure.reason | Should -BeExactly 'engine-error'
        $run.Result.failure.detail | Should -BeExactly 'A call to Azure Resource Manager failed with the status unknown and the service code none.'
        (ConvertTo-Json -InputObject $run.Result -Depth 8) | Should -Not -Match 'secret'
        $run.World.Store.ContainsKey($script:AccountId.ToLowerInvariant()) | Should -BeFalse
    }

    It 'answers unavailable(timeout) with the refs when a wait raises the deadline error, and removes the account' {
        Mock Wait-DataRestoreResource ({ throw ([System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('a secret message'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)) }.GetNewClosure())
        $run = Invoke-Cosmos @{}
        $run.Error | Should -BeNullOrEmpty
        $run.Result.failure.reason | Should -BeExactly 'timeout'
        $run.Result.failure.detail | Should -BeExactly 'The deadline passed before the restore finished.'
        (Get-Check $run.Result 'timeout').state | Should -BeExactly 'unavailable'
        @($run.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('cosmos-account')
        $run.World.Store.ContainsKey($script:AccountId.ToLowerInvariant()) | Should -BeFalse
    }

    It 'answers unavailable(engine-error) when the pre-flight of the stage-module framework throws, for a run, for -WhatIf and for -Preflight, writes nothing and calls no executor: <Mode>' -ForEach @(
        @{ Mode = 'run' }
        @{ Mode = 'whatif' }
        @{ Mode = 'preflight' }
    ) {
        Mock Test-RestorePreflight { throw 'the pre-flight failed: a secret message' }
        Mock Invoke-RestoreCleanup { [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() } }
        $run = Invoke-Cosmos @{ Mode = $Mode }
        $run.Error | Should -BeNullOrEmpty
        $run.Output.Count | Should -Be 1
        $check = Get-Check $run.Result 'engine-error'
        $check.state | Should -BeExactly 'unavailable'
        $check.reason | Should -BeExactly 'The restore stopped on an error of the type RuntimeException.'
        (ConvertTo-Json -InputObject $run.Result -Depth 8) | Should -Not -Match 'secret'
        (Get-Writes $run.World).Count | Should -Be 0
        @($run.Context.Restore.CleanupRefs).Count | Should -Be 0
        $run.Result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        Should -Invoke Invoke-RestoreCleanup -Times 0 -Exactly
        if ($Mode -ceq 'preflight') { @($run.Result.PSObject.Properties.Name) | Should -Be @('checks') }
        else { ConvertTo-RestoreModuleResult -Result $run.Result | Should -Not -BeNullOrEmpty }
    }

    It 'reports every ref as a recovery finding with the word cleanup-error when the executor itself throws, keeps the refs in cleanupRefs and the original failure, and still returns one valid result' {
        Mock Invoke-RestoreCleanup { throw 'the executor failed: a secret message' }
        $run = Invoke-Cosmos @{ Setting = @{ FailRequest = '^PUT .*/privateEndpoints/[^/?]+$' } }
        $run.Error | Should -BeNullOrEmpty
        $run.Output.Count | Should -Be 1
        $run.Result.failure.reason | Should -BeExactly 'engine-error'
        $run.Result.failure.detail | Should -Match 'status 500'
        @($run.Result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('private-endpoint', 'private-dns-zone', 'cosmos-account')
        @($run.Result.findings).Count | Should -Be 3
        foreach ($finding in @($run.Result.findings)) {
            $finding.id | Should -BeExactly 'cosmos-restore-cleanup-failed'
            $finding.severity | Should -BeExactly 'high'
            $finding.category | Should -BeExactly 'recovery'
            $finding.title | Should -MatchExactly 'did not complete: cleanup-error\.\z'
        }
        @($run.Result.findings | ForEach-Object { $_.title }) | Should -Be @($run.Result.cleanupRefs | ForEach-Object { 'The cleanup of a {0} that this run created did not complete: cleanup-error.' -f $_.kind })
        @($run.Result.findings | ForEach-Object { $_.resourceRef }) | Should -Be @($run.Result.cleanupRefs | ForEach-Object { $_.resourceId })
        $deleted = Get-Deleted $run.World
        $deleted.Count | Should -Be 0
        Should -Invoke Invoke-RestoreCleanup -Times 1 -Exactly
        (ConvertTo-Json -InputObject $run.Result -Depth 8) | Should -Not -Match 'secret'
        ConvertTo-RestoreModuleResult -Result $run.Result | Should -Not -BeNullOrEmpty
    }
}

Describe 'cosmos-restore: the entry point of the stage-module framework' {

    BeforeEach {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { [System.Threading.Thread]::Sleep(2) }
    }

    It 'declares the parameters of a provider (Context, Options, Preflight) and SupportsShouldProcess' {
        $parameters = $script:ProviderAst.ParamBlock.Parameters
        @($parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Be @('Context', 'Options', 'Preflight')
        @($script:ProviderAst.ParamBlock.Attributes | ForEach-Object { $_.Extent.Text }) | Should -Contain '[CmdletBinding(SupportsShouldProcess)]'
    }

    It 'runs through Invoke-RestoreProvider: the pre-flight first, then one result that the conversion accepts, with the resolution added' {
        $option = @{ sourceResourceId = $script:SourceId }
        $context = New-Context -Option $option
        $context.Restore.RecoveryPoint = [pscustomobject]@{ selection = 'at'; at = (Format-Z ([datetime]::UtcNow.AddDays(-2))) }
        $world = New-CosmosWorld -Context $context -Source (Get-Source) -Restorable (Get-Restorable)
        $plan = [pscustomobject]@{ chosen = 'cosmos-restore'; chosenKind = 'native'; skipped = @() }
        $result = Invoke-RestoreProvider -Plan $plan -Context $context -ProviderRoot $script:RestoreDir
        $result.resolution.chosen | Should -BeExactly 'cosmos-restore'
        @($result.restoredRefs).Count | Should -Be 1
        (ConvertTo-RestoreModuleResult -Result $result).coverage.state | Should -BeExactly 'complete'
        @($world.Mock.Violations).Count | Should -Be 0
    }

    It 'turns an unavailable pre-flight into a result with no ref and no write (periodic backup, the real answer)' {
        $option = @{ sourceResourceId = $script:SourceId }
        $context = New-Context -Option $option
        $context.Restore.RecoveryPoint = [pscustomobject]@{ selection = 'at'; at = (Format-Z ([datetime]::UtcNow.AddDays(-2))) }
        $world = New-CosmosWorld -Context $context -Source (Read-Fixture -Name 'synthetic-periodic-account.json') -Restorable $null
        $plan = [pscustomobject]@{ chosen = 'cosmos-restore'; chosenKind = 'native'; skipped = @() }
        $result = Invoke-RestoreProvider -Plan $plan -Context $context -ProviderRoot $script:RestoreDir
        (ConvertTo-RestoreModuleResult -Result $result).coverage.reason | Should -BeExactly 'customer-config'
        (Get-Writes $world).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
    }
}

Describe 'cosmos-restore: the catalog descriptor' {

    BeforeAll {
        Import-Module (Join-Path $script:Lib 'RestoreRole.psm1') -ErrorAction Stop
        $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'restore' 'cosmos-restore.json'
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -Depth 30
        $script:SchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
        $script:Registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'))) -Depth 20

        # The option scan: every read of $Options is a literal key, and $Options is never passed whole to anything but the shared module that reads sourceResourceId.
        function Get-OptionScan {
            param([Parameter(Mandatory)][string]$Text)
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
            $keys = [System.Collections.Generic.List[string]]::new()
            $problems = [System.Collections.Generic.List[string]]::new()
            foreach ($variable in $tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -ceq 'Options' }, $true)) {
                $parent = $variable.Parent
                if ($parent -is [System.Management.Automation.Language.ParameterAst]) { continue }
                if ($parent -is [System.Management.Automation.Language.IndexExpressionAst] -and [object]::ReferenceEquals($parent.Target, $variable)) {
                    if ($parent.Index -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $keys.Add($parent.Index.Value) }
                    else { $problems.Add('reads an option with a computed key') }
                    continue
                }
                $command = $parent
                while ($null -ne $command -and $command -isnot [System.Management.Automation.Language.CommandAst]) { $command = $command.Parent }
                if ($null -ne $command -and $command.GetCommandName() -ceq 'Resolve-DataRestoreSource') { continue }
                $problems.Add('passes $Options whole')
            }
            [pscustomobject]@{ Key = [string[]]$keys.ToArray(); Problem = [string[]]$problems.ToArray() }
        }
    }

    It 'validates against the descriptor schema of the stage-descriptor contract, and the same check refuses a descriptor that breaks it' {
        Test-Json -Json $script:DescriptorText -Schema $script:SchemaText | Should -BeTrue
        $broken = $script:DescriptorText.Replace('"class": "restore-provider"', '"class": "malware"')
        $broken | Should -Not -BeExactly $script:DescriptorText
        Test-Json -Json $broken -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeFalse
        $required = $script:DescriptorText.Replace('"retires": []', '"retiresX": []')
        Test-Json -Json $required -Schema $script:SchemaText -ErrorAction SilentlyContinue | Should -BeFalse
    }

    It 'is the descriptor of the provider whose script sits next to the catalog entry of the stage-module framework' {
        $script:Descriptor.id | Should -BeExactly 'cosmos-restore'
        [System.IO.Path]::GetFileNameWithoutExtension($script:DescriptorPath) | Should -BeExactly 'cosmos-restore'
        $script:Descriptor.implementation.script | Should -BeExactly 'cosmos-restore.ps1'
        Test-Path -LiteralPath (Join-Path $script:RestoreDir $script:Descriptor.implementation.script) -PathType Leaf | Should -BeTrue
    }

    It 'carries the fixed members of the descriptor' {
        $d = $script:Descriptor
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
        $d.PSObject.Properties['limits'] | Should -BeNullOrEmpty
        $d.PSObject.Properties['qualifier'] | Should -BeNullOrEmpty
    }

    It 'lists exactly the four documentation surfaces and never a sentence' {
        @($script:Descriptor.docs) | Should -Be @('S01', 'S05', 'S06', 'S12')
    }

    It 'has a display name of at most 60 characters and no final parenthesised qualifier' {
        $script:Descriptor.displayName.Length | Should -BeLessOrEqual 60
        $script:Descriptor.displayName | Should -Not -Match '\([^)]*\)\s*\z'
    }

    It 'names the seven prerequisites with their kinds, and the role prerequisite says that the operator grants what Forge verifies' {
        @($script:Descriptor.prerequisites | ForEach-Object { '{0}:{1}' -f $_.id, $_.kind }) | Should -Be @('backup-provider:customer-config', 'role:rbac', 'region:region', 'target-group:customer-config', 'target-vnet:network', 'retention:customer-config', 'customer-config:customer-config', 'private-endpoint:network')
        foreach ($prerequisite in @($script:Descriptor.prerequisites)) { $prerequisite.description | Should -Not -BeNullOrEmpty }
        $role = @($script:Descriptor.prerequisites | Where-Object { $_.id -ceq 'role' })[0]
        $role.description | Should -Match 'CosmosRestoreOperator'
        $role.description | Should -Match 'restorable account'
        $role.description | Should -Match 'never on a resource group'
        $role.description | Should -Match 'granted by the operator and verified; Forge never grants it'
        $role.description | Should -Match 'write and to delete Cosmos DB accounts in the twin group'
    }

    It 'lists the reasons beyond the prerequisite ids and every token is in the canonical registry of the stage-module framework (this group adds none)' {
        @($script:Descriptor.reasons) | Should -Be @('private-dns', 'timeout', 'engine-error')
        $ids = @($script:Descriptor.prerequisites | ForEach-Object { $_.id } | Where-Object { $_ -cne 'backup-provider' })
        foreach ($token in @($ids) + @($script:Descriptor.reasons)) { @($script:Registry.unavailableReasons) | Should -Contain $token }
        @($script:Descriptor.reasons | Where-Object { $ids -contains $_ }).Count | Should -Be 0
    }

    It 'enables the provider as a gate that is never required in three cell types and disables it in the other two: <Cell>' -ForEach @(
        @{ Cell = 'validation-twin'; Enabled = $true; Mode = 'gate' }
        @{ Cell = 'recovery-twin-ephemeral'; Enabled = $true; Mode = 'gate' }
        @{ Cell = 'forensic'; Enabled = $true; Mode = 'gate' }
        @{ Cell = 'recovery-twin-persistent'; Enabled = $false; Mode = 'advisory' }
        @{ Cell = 'analytics'; Enabled = $false; Mode = 'advisory' }
    ) {
        $entry = $script:Descriptor.defaults.byCellType.$Cell
        $entry.enabled | Should -Be $Enabled
        $entry.mode | Should -BeExactly $Mode
        $entry.required | Should -BeFalse
    }

    It 'describes exactly the six options, in a closed schema, and the provider reads each one with a literal key' {
        $schema = $script:Descriptor.options.schema
        $schema.type | Should -BeExactly 'object'
        $schema.additionalProperties | Should -BeFalse
        @($schema.properties.PSObject.Properties.Name | Sort-Object) | Should -Be @('api', 'databasesToRestore', 'disableTtl', 'pollSeconds', 'sourceResourceId', 'timeoutMinutes')
        $script:Descriptor.options.defaults.pollSeconds | Should -Be 30
        $script:Descriptor.options.defaults.timeoutMinutes | Should -Be 360
        $script:Descriptor.options.defaults.PSObject.Properties['remediation'] | Should -BeNullOrEmpty
        @($schema.properties.api.enum) | Should -Be @('Sql', 'MongoDB', 'Gremlin', 'Table')
        $schema.properties.api.default | Should -BeExactly 'Sql'
        $schema.properties.disableTtl.default | Should -BeTrue
        $scan = Get-OptionScan -Text ([System.IO.File]::ReadAllText($script:Provider))
        @($scan.Problem).Count | Should -Be 0
        @($scan.Key | Sort-Object -Unique) | Should -Be @('api', 'databasesToRestore', 'disableTtl', 'pollSeconds', 'timeoutMinutes')
    }

    It 'says the ranges of the contract of the operator: pollSeconds from 1 to 3600 and timeoutMinutes above 0 and at most 1440, with no other bound' {
        $properties = $script:Descriptor.options.schema.properties
        $properties.pollSeconds.minimum | Should -Be 1
        $properties.pollSeconds.maximum | Should -Be 3600
        @($properties.pollSeconds.PSObject.Properties.Name | Where-Object { $_ -in @('exclusiveMinimum', 'exclusiveMaximum') }).Count | Should -Be 0
        $properties.timeoutMinutes.exclusiveMinimum | Should -Be 0
        $properties.timeoutMinutes.maximum | Should -Be 1440
        @($properties.timeoutMinutes.PSObject.Properties.Name | Where-Object { $_ -in @('minimum', 'exclusiveMaximum') }).Count | Should -Be 0
    }

    It 'agrees with Test-Json, the validator that the framework asks of the schema of an option: pollSeconds 1 and 3600 are valid and 0.5, 0 and 3601 are not; timeoutMinutes 1 and 1440 are valid and 0, 0.5, -1 and 1441 are not, because the type is integer' {
        $properties = $script:Descriptor.options.schema.properties
        $isValid = { param([string]$Name, [string]$Value) [bool](Test-Json -Json $Value -Schema (ConvertTo-Json -InputObject $properties.$Name -Depth 5 -Compress) -ErrorAction SilentlyContinue) }
        foreach ($value in '1', '3600') { (& $isValid 'pollSeconds' $value) | Should -BeTrue -Because "pollSeconds $value" }
        foreach ($value in '0.5', '0', '3601') { (& $isValid 'pollSeconds' $value) | Should -BeFalse -Because "pollSeconds $value" }
        foreach ($value in '1', '1440') { (& $isValid 'timeoutMinutes' $value) | Should -BeTrue -Because "timeoutMinutes $value" }
        foreach ($value in '0', '0.5', '-1', '1441') { (& $isValid 'timeoutMinutes' $value) | Should -BeFalse -Because "timeoutMinutes $value" }
    }

    It 'pins the maxima of the script to its schema: the provider accepts the maximum that the descriptor gives each timing option and refuses the number just above it' {
        $properties = $script:Descriptor.options.schema.properties
        foreach ($name in @('pollSeconds', 'timeoutMinutes')) {
            $maximum = $properties.$name.maximum
            $atMaximum = Invoke-Cosmos @{ Option = @{ $name = $maximum }; Mode = 'preflight' }
            (Get-Check $atMaximum.Result 'customer-config').state | Should -BeExactly 'pass' -Because "$name at the maximum of the schema"
            $above = Invoke-Cosmos @{ Option = @{ $name = ($maximum + 1) }; Mode = 'preflight' }
            $check = Get-Check $above.Result 'customer-config'
            $check.state | Should -BeExactly 'unavailable' -Because "$name above the maximum of the schema"
            $check.reason | Should -Match ([regex]::Escape("options.$name")) -Because "$name above the maximum of the schema"
        }
    }

    It 'the option scan can fail: a computed key and an $Options that is passed whole are found, a literal key is not' {
        @((Get-OptionScan -Text '$x = $Options[$name]').Problem) | Should -Contain 'reads an option with a computed key'
        @((Get-OptionScan -Text 'Invoke-Thing -Options $Options').Problem) | Should -Contain 'passes $Options whole'
        $fine = Get-OptionScan -Text '$x = $Options[''api'']; Resolve-DataRestoreSource -Options $Options'
        @($fine.Problem).Count | Should -Be 0
        @($fine.Key) | Should -Be @('api')
    }

    It 'bills a restore per GB and says that the 30 and 35 day tiers also bill backup storage' {
        $billing = $script:Descriptor.billing
        $billing.model | Should -BeExactly 'episodic'
        $billing.unit | Should -BeExactly 'restore'
        $billing.notes | Should -Match 'per GB'
        $billing.notes | Should -Match '30-day and the 35-day'
        $billing.notes | Should -Match 'backup storage'
    }

    It 'lists CosmosRestoreOperator at the scope source as the only role, which the role plan of the stage-module framework accepts and never grants at the twin group' {
        @($script:Descriptor.identityRoles).Count | Should -Be 1
        $role = @($script:Descriptor.identityRoles)[0]
        $role.kind | Should -BeExactly 'builtin'
        $role.name | Should -BeExactly 'CosmosRestoreOperator'
        $role.scope | Should -BeExactly 'source'
        $role.PSObject.Properties['actions'] | Should -BeNullOrEmpty
        $plan = @(Get-RestoreRolePlan -Descriptor @($script:Descriptor) -EnabledProviderId @('cosmos-restore'))
        $plan.Count | Should -Be 1
        $plan[0].Role | Should -BeExactly 'CosmosRestoreOperator'
        $plan[0].Scope | Should -BeExactly 'source'
        $plan[0].Lifetime | Should -BeExactly 'standing'
        @($plan | Where-Object { $_.Scope -ceq 'twin-rg' }).Count | Should -Be 0
    }
}

Describe 'cosmos-restore: the static rules of the provider and of the handler' {

    BeforeAll {
        function Get-StaticProblem {
            param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
            $problems = [System.Collections.Generic.List[string]]::new()
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$errors)
            if (@($errors).Count -gt 0) { return @('does not parse') }
            if (@($Text.ToCharArray() | Where-Object { [int]$_ -gt 127 }).Count -gt 0) { $problems.Add('holds a character that is not ASCII') }
            foreach ($match in [regex]::Matches($Text, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')) {
                if ($match.Value -cne '00000000-0000-0000-0000-000000000000') { $problems.Add('holds a GUID literal'); break }
            }
            $strings = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
            if (@($strings | Where-Object { $_ -match '\b[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?\b' }).Count -gt 0) { $problems.Add('holds an api-version literal') }
            if (@($strings | Where-Object { $_ -ieq 'DELETE' }).Count -gt 0) { $problems.Add('names the verb DELETE') }
            $commands = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
            if (@($commands | Where-Object { $_.GetCommandName() -ceq 'Write-Host' }).Count -gt 0) { $problems.Add('calls Write-Host') }
            if (@($commands | Where-Object { $_.GetCommandName() -like 'Remove-Az*' }).Count -gt 0) { $problems.Add('calls Remove-Az') }
            if (@($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] -and $node.Body.Statements.Count -eq 0 }, $true)).Count -gt 0) { $problems.Add('has an empty catch') }
            $finals = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $node.Finally }, $true) | ForEach-Object { $_.Finally })
            foreach ($command in @($commands | Where-Object { $_.GetCommandName() -ceq 'Invoke-RestoreCleanup' })) {
                $inside = $false
                foreach ($final in $finals) { if ($command.Extent.StartOffset -ge $final.Extent.StartOffset -and $command.Extent.EndOffset -le $final.Extent.EndOffset) { $inside = $true } }
                if (-not $inside) { $problems.Add('calls Invoke-RestoreCleanup outside a finally block') }
            }
            [string[]]$problems.ToArray()
        }
    }

    It 'finds nothing in the provider or in the handler: ASCII, no GUID literal, no api-version literal, no verb DELETE, no Remove-Az, no Write-Host, no empty catch, Invoke-RestoreCleanup only in a finally block' {
        @(Get-StaticProblem -Text ([System.IO.File]::ReadAllText($script:Provider))).Count | Should -Be 0
        @(Get-StaticProblem -Text ([System.IO.File]::ReadAllText($script:HandlerFile))).Count | Should -Be 0
    }

    It 'the rule can fail: it finds <Case>' -ForEach @(
        @{ Case = 'a character that is not ASCII'; Text = ('$x = ''caf' + [char]0x00E9 + ''''); Problem = 'not ASCII' }
        @{ Case = 'a GUID literal'; Text = '$g = ''00000000-0000-0000-0000-000000000003'''; Problem = 'GUID' }
        @{ Case = 'an api-version literal'; Text = '$v = ''2024-11-15'''; Problem = 'api-version' }
        @{ Case = 'the verb DELETE as a string'; Text = '$m = ''DELETE'''; Problem = 'DELETE' }
        @{ Case = 'the verb delete as a bareword in another letter case'; Text = 'Invoke-Thing -Method Delete'; Problem = 'DELETE' }
        @{ Case = 'a Remove-Az command'; Text = 'Remove-AzResource -ResourceId $id'; Problem = 'Remove-Az' }
        @{ Case = 'Write-Host'; Text = 'Write-Host ''x'''; Problem = 'Write-Host' }
        @{ Case = 'an empty catch'; Text = 'try { 1 } catch { }'; Problem = 'empty catch' }
        @{ Case = 'Invoke-RestoreCleanup outside a finally block'; Text = 'try { 1 } finally { 2 }; Invoke-RestoreCleanup -CleanupRefs $x -Context $c'; Problem = 'outside a finally' }
        @{ Case = 'Invoke-RestoreCleanup in a try block'; Text = 'try { Invoke-RestoreCleanup -CleanupRefs $x -Context $c } finally { 2 }'; Problem = 'outside a finally' }
    ) {
        (@(Get-StaticProblem -Text $Text) -join '; ') | Should -Match $Problem
    }

    It 'the rule accepts a finally block that calls the executor, the all-zero subscription id and a version-like word that is no date' {
        @(Get-StaticProblem -Text 'try { 1 } finally { Invoke-RestoreCleanup -CleanupRefs $x -Context $c -Confirm:$false }').Count | Should -Be 0
        @(Get-StaticProblem -Text '$s = ''00000000-0000-0000-0000-000000000000''').Count | Should -Be 0
        @(Get-StaticProblem -Text '$v = ''Continuous30Days''').Count | Should -Be 0
    }

    It 'calls the executor in one finally block, after the creation, for what the call created only when it did not complete, with -Confirm:$false so that a non-interactive rollback is never asked' {
        $calls = @($script:ProviderAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-RestoreCleanup' }, $true))
        $calls.Count | Should -Be 1
        $calls[0].Extent.Text | Should -Match '-Confirm:\$false'
        $calls[0].Extent.Text | Should -Match '-WhatIf:\$WhatIfPreference'
        $tries = @($script:ProviderAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $node.Finally }, $true))
        $tries.Count | Should -Be 1
        $tries[0].Finally.Extent.Text | Should -Match 'if \(\$owns -and -not \$completed\)'
    }

    It 'assigns the restoredRefs and the cleanupRefs of the result as the stage-module framework shapes them: a result literal never holds both a Twin and a Restore key (a context is built by New-StageContext only)' {
        $literals = @($script:ProviderAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.HashtableAst] }, $true))
        foreach ($literal in $literals) {
            $names = @($literal.KeyValuePairs | ForEach-Object { if ($_.Item1 -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $_.Item1.Value } })
            ($names -contains 'Twin' -and $names -contains 'Restore') | Should -BeFalse
        }
    }
}

Describe 'cosmos-restore: the fixtures' {

    It 'keeps the periodic-backup account on a periodic backup policy, and equal to the recorded answer where the recording exists' {
        (Read-Fixture -Name 'synthetic-periodic-account.json')['properties']['backupPolicy']['type'] | Should -BeExactly 'Periodic'
        $copy = Join-Path $script:FixtureDir 'synthetic-periodic-account.json'
        $original = Join-Path $script:RepoRoot 'tests' 'data-service-restore' 'fixtures' 'api' 'cosmos-restore' 'account.json'
        if (Skip-WhenNoRecording -Path $original) { return }
        (Get-FileHash -LiteralPath $copy -Algorithm SHA256).Hash | Should -BeExactly (Get-FileHash -LiteralPath $original -Algorithm SHA256).Hash
    }

    It 'holds JSON files only, each named for what it is: synthetic-* and the call set' {
        $files = @(Get-ChildItem -LiteralPath $script:FixtureDir -File)
        $files.Count | Should -BeGreaterThan 8
        foreach ($file in $files) {
            $file.Extension | Should -BeExactly '.json'
            ($file.Name -like 'synthetic-*' -or $file.Name -ceq 'callset.json') | Should -BeTrue -Because "$($file.Name) must say what it is"
            { ConvertFrom-DataRestoreJson -Text ([System.IO.File]::ReadAllText($file.FullName)) } | Should -Not -Throw
        }
    }

    It 'holds no key, token, password or connection string in a synthetic fixture, by name or by value' {
        foreach ($file in @(Get-ChildItem -LiteralPath $script:FixtureDir -File -Filter 'synthetic-*.json')) {
            Assert-NoSecretInResult -Result (ConvertFrom-DataRestoreJson -Text ([System.IO.File]::ReadAllText($file.FullName)))
        }
    }

    It 'holds no GUID and no host name in a synthetic fixture: the instance id and the zone are made at run time (placeholders in braces)' {
        foreach ($file in @(Get-ChildItem -LiteralPath $script:FixtureDir -File -Filter 'synthetic-*.json')) {
            $text = [System.IO.File]::ReadAllText($file.FullName).Replace('00000000-0000-0000-0000-000000000000', '')
            $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
            $text | Should -Not -Match '(?i)\.(com|net|org|io|windows|azure)\b'
        }
    }
}

Describe 'cosmos-restore: the call set (callset.json)' {

    BeforeAll {
        Mock Start-Sleep -ModuleName DataServiceRestore.Common { [System.Threading.Thread]::Sleep(2) }

        # The pattern of a call in the style of the RBAC action map: a leading star, the last /providers/ segment, a star for the name of each
        # resource and the literal default, no api-version and no query.
        function Get-CallPattern {
            param([Parameter(Mandatory)][string]$Path)
            $at = $Path.LastIndexOf('/providers/', [System.StringComparison]::OrdinalIgnoreCase)
            $segments = $Path.Substring($at + '/providers/'.Length).Split('/')
            $parts = [System.Collections.Generic.List[string]]::new()
            $parts.Add($segments[0])
            for ($index = 1; $index -lt $segments.Count; $index++) {
                if ($index % 2 -eq 1 -or $segments[$index] -ceq 'default') { $parts.Add($segments[$index]) } else { $parts.Add('*') }
            }
            '*/providers/' + ($parts -join '/')
        }

        function Get-CallEntry {
            param([Parameter(Mandatory)][object[]]$Call)
            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($call in $Call) {
                $entry = '{0} {1}' -f $call.Method, (Get-CallPattern -Path $call.Path)
                if ($seen.Add($entry)) { $entry }
            }
        }

        $script:CallSet = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'callset.json'))) -Depth 10
        $script:CallExpected = @($script:CallSet.restore | ForEach-Object { '{0} {1}' -f $_.method, $_.pathPattern })
        $script:CleanupExpected = @($script:CallSet.cleanup | ForEach-Object { '{0} {1}' -f $_.method, $_.pathPattern })
        $script:Reference = Invoke-Cosmos @{ Setting = @{ HonourLocalAuth = $false } }
        $script:Plain = Invoke-Cosmos @{}
        $script:Reference.Error | Should -BeNullOrEmpty
        $script:Cleaned = Invoke-Cosmos @{}
        $script:CleanupFrom = $script:Cleaned.World.Mock.Calls.Count
        [void](Invoke-RestoreCleanup -CleanupRefs @($script:Cleaned.Context.Restore.CleanupRefs | Where-Object { $_.kind -ceq 'cosmos-account' }) -Context $script:Cleaned.Context -Confirm:$false)
    }

    It 'has the two sections and nothing else, each entry a method and a path pattern with no api-version and no query, each pair once' {
        @($script:CallSet.PSObject.Properties.Name) | Should -Be @('restore', 'cleanup')
        foreach ($entry in @($script:CallSet.restore) + @($script:CallSet.cleanup)) {
            @($entry.PSObject.Properties.Name) | Should -Be @('method', 'pathPattern')
            $entry.method | Should -BeIn @('GET', 'PUT', 'PATCH', 'POST', 'DELETE')
            $entry.pathPattern | Should -Match '\A\*/providers/Microsoft\.[A-Za-z]+/'
            $entry.pathPattern | Should -Not -Match '\?|api-version|\{|\}'
        }
        @($script:CallExpected | Sort-Object -Unique).Count | Should -Be $script:CallExpected.Count
        @($script:CleanupExpected | Sort-Object -Unique).Count | Should -Be $script:CleanupExpected.Count
    }

    It 'equals the calls of a run that needs the local-authentication update, as a set and in the order of the first call, reads included' {
        $actual = @(Get-CallEntry -Call @($script:Reference.World.Mock.Calls.ToArray()))
        @($actual | Sort-Object) | Should -Be @($script:CallExpected | Sort-Object)
        $actual | Should -Be $script:CallExpected
    }

    It 'is a superset in the same order of the run that needs no update: the update is the one call that the other run does not make' {
        $plain = @(Get-CallEntry -Call @($script:Plain.World.Mock.Calls.ToArray()))
        $plain.Count | Should -Be ($script:CallExpected.Count - 1)
        $missing = @($script:CallExpected | Where-Object { $plain -cnotcontains $_ })
        $missing | Should -Be @('PATCH */providers/Microsoft.DocumentDB/databaseAccounts/*')
        @($script:CallExpected | Where-Object { $plain -ccontains $_ }) | Should -Be $plain
    }

    It 'equals the calls of the cleanup of the account: the proof, the one delete and the reads that follow it' {
        $calls = @($script:Cleaned.World.Mock.Calls.ToArray() | Select-Object -Skip $script:CleanupFrom)
        $calls.Count | Should -BeGreaterThan 2
        @(Get-CallEntry -Call $calls) | Should -Be $script:CleanupExpected
    }

    It 'writes only in the twin group, never to the restorable account or the permissions, and sends no key, no connection string, no data read and no role call' {
        foreach ($entry in $script:CallExpected | Where-Object { $_ -notmatch '^GET ' }) {
            $entry | Should -Match 'Microsoft\.(DocumentDB/databaseAccounts|Network/(privateDnsZones|privateEndpoints))'
            $entry | Should -Not -Match 'restorableDatabaseAccounts|Authorization'
        }
        ($script:CallExpected + $script:CleanupExpected) -join "`n" | Should -Not -Match '(?i)listKeys|listConnectionStrings|readonlykeys|regenerateKey|sqlRole|roleAssignments|roleDefinitions|sqlDatabases|mongodbDatabases|gremlinDatabases|tables|containers'
        Assert-OnlyTwinWrites -Mock $script:Reference.World.Mock -Context $script:Reference.Context
    }

    It 'the pattern function can fail: a path of another shape gives another pattern' {
        Get-CallPattern -Path '/subscriptions/x/resourceGroups/g/providers/Microsoft.DocumentDB/databaseAccounts/a' | Should -BeExactly '*/providers/Microsoft.DocumentDB/databaseAccounts/*'
        Get-CallPattern -Path '/subscriptions/x/providers/Microsoft.DocumentDB/locations/westus/restorableDatabaseAccounts/i' | Should -BeExactly '*/providers/Microsoft.DocumentDB/locations/*/restorableDatabaseAccounts/*'
        Get-CallPattern -Path '/subscriptions/x/resourceGroups/g/providers/Microsoft.DocumentDB/databaseAccounts/a/providers/Microsoft.Resources/tags/default' | Should -BeExactly '*/providers/Microsoft.Resources/tags/default'
        Get-CallPattern -Path '/subscriptions/x/resourceGroups/g/providers/Microsoft.DocumentDB/databaseAccounts/a/listKeys' | Should -Not -BeExactly '*/providers/Microsoft.DocumentDB/databaseAccounts/*'
    }
}
