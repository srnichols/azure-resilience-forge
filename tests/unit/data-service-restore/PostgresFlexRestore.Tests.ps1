#Requires -Version 7.4
#Requires -Modules Pester

# The tests of the PostgreSQL flexible server restore, the provider src/scripts/dr-pipeline/stage-modules/restore/postgres-flex-restore.ps1,
# its handler cleanup/postgres-server.ps1 and its descriptor. The whole provider rests on documentation only (no PostgreSQL flexible server and no
# delegated subnet was available to read): every document below is built from Microsoft Learn and the REST reference, never from a capture, and a test that rests on one says `synthetic` in
# its name; a member that the repository and the pages give no source for says `unverified:`, and a live validation would settle each of them.
# Every Azure call goes through the strict fake of az (New-DataRestoreMock) in the scope of ScanEngine.Common: one stateful fake of the services that the provider reaches
# answers the reads and keeps what the writes make (the cleanup refs of the context at the moment of each write, so that a test can see that a ref came first). Nothing
# reaches Azure. The handler is driven through the real Invoke-RestoreCleanup, as the stage-module framework's executor calls it, and Remove-PostgresServerResource is also called by itself under -WhatIf.

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'data-service-restore' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:RestoreFolder = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore'
    $script:HandlerPath = Join-Path $script:RestoreFolder 'cleanup' 'postgres-server.ps1'
    $script:ProviderPath = Join-Path $script:RestoreFolder 'postgres-flex-restore.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'restore' 'postgres-flex-restore.json'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'data-service-restore' 'fixtures' 'postgres-flex-restore'
    $script:ModuleState = Get-DataRestoreModuleState
    $script:NoAzure = Enter-OfflineEnvironment
    $script:ExitCodeBefore = Get-DataRestoreExitCodeState
    foreach ($name in 'ScanEngine.Common', 'ScanQuery', 'StageOrchestrator', 'RestoreProvider', 'ForgeRunTag', 'RestorePreflight', 'RestoreRole', 'DrPipeline.Common', 'DataServiceRestore.Common') {
        Import-Module (Join-Path $script:Lib "$name.psm1") -ErrorAction Stop
    }
    # Invoke-CleanupDelete reads the module variable CleanupDeleteTiming: a test shortens the poll with it and gives it back in AfterAll.
    & (Get-Module RestoreProvider) { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 120 } }

    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:Run = 'dr-20261107-0a1b2c3d'
    $script:OtherRun = 'dr-20261106-aaaaaaaa'
    $script:TwinRg = "rg-forge-vtwin-$script:Run"
    $script:ProdRg = 'rg-prod-app'
    $script:PgType = 'Microsoft.DBforPostgreSQL/flexibleServers'
    $script:ServerApi = '2024-08-01'
    $script:AdminOid = '00000000-0000-0000-0000-000000000001'
    $script:OtherOid = '00000000-0000-0000-0000-000000000002'
    $script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
    $script:SourceId = "/subscriptions/$script:Sub/resourceGroups/$script:ProdRg/providers/$script:PgType/psql-source-prod"
    $script:SourceSubnet = "/subscriptions/$script:Sub/resourceGroups/$script:ProdRg/providers/Microsoft.Network/virtualNetworks/vnet-source-prod/subnets/snet-source-pg"
    $script:Asserted = [System.Collections.Generic.List[string]]::new()
    $script:TwinVnet = "/subscriptions/$script:Sub/resourceGroups/$script:TwinRg/providers/Microsoft.Network/virtualNetworks/vnet-forge-twin"

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    function New-Context {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
        param([string]$Region = 'westus', [string]$RunId = $script:Run, [int]$TtlMinutes = 480, [hashtable]$Option = @{}, [object]$At, [datetime]$DeadlineUtc)
        $arguments = @{ ArtifactsDir = (Join-Path $TestDrive 'artifacts'); Region = $Region; RunId = $RunId; TtlMinutes = $TtlMinutes; Option = $Option }
        if ($PSBoundParameters.ContainsKey('DeadlineUtc')) { $arguments['DeadlineUtc'] = $DeadlineUtc }
        $context = New-DataRestoreTestContext @arguments
        if ($PSBoundParameters.ContainsKey('At')) { $context.Restore.RecoveryPoint = [pscustomobject]@{ at = $At } }
        $context
    }

    function Read-Fixture {
        param([Parameter(Mandatory)][string]$Name, [hashtable]$Replace = @{}, [string]$Directory = $script:FixtureDir)
        $text = [System.IO.File]::ReadAllText((Join-Path $Directory $Name))
        foreach ($key in $Replace.Keys) { $text = $text.Replace([string]$key, [string]$Replace[$key]) }
        $document = ConvertFrom-DataRestoreJson -Text $text
        $document.Remove('note')
        $document
    }

    function Get-ServerId {
        param([string]$RunId = $script:Run, [string]$Group)
        if ([string]::IsNullOrEmpty($Group)) { $Group = "rg-forge-vtwin-$RunId" }
        Get-DataRestoreTestId -Group $Group -Type $script:PgType -Name (New-DataRestoreName -Kind 'postgres-server' -RunId $RunId)
    }

    function New-Ref {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
        param([Parameter(Mandatory)][string]$Id, [string]$Kind = 'postgres-server', [string]$RunId = $script:Run)
        [pscustomobject]@{ kind = $Kind; resourceId = $Id; createdByRunId = $RunId }
    }

    function Get-Calls {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'A helper of a test: it names the calls of the fake.')]
        param([Parameter(Mandatory)][pscustomobject]$Net, [string]$Method, [string]$PathLike)
        $arguments = @{ Mock = $Net.Mock }
        if (-not [string]::IsNullOrEmpty($Method)) { $arguments['Method'] = $Method }
        if (-not [string]::IsNullOrEmpty($PathLike)) { $arguments['PathLike'] = $PathLike }
        Get-DataRestoreCallLog @arguments
    }

    # A stateful fake of every service that the provider reaches, on top of the strict fake of az: the source server and the twin network from the synthetic fixtures, the
    # groups, the zones and links, the restored server (it is made by the PUT and its network, tags and states follow the knobs in Settings), the administrators, the Tags
    # API, the permissions and Microsoft Graph. Every write is stored with the cleanup refs of the context and the ids that Assert-DataRestoreWriteTarget saw at that moment.
    # (It sits in the one BeforeAll of the file: Pester keeps one BeforeAll per scope, so a second one would replace the setup above.)
    function New-FakePostgres {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds a fake in memory.')]
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'A helper of a test: Postgres is the name of the service.')]
        param(
            [Parameter(Mandatory)][pscustomobject]$Context,
            [string]$SourceFixture = 'synthetic-source-vnet.json',
            [string]$VnetFixture = 'synthetic-twin-vnet-delegated.json',
            [hashtable[]]$Resource = @(),
            [System.Collections.Generic.List[string]]$Asserted = [System.Collections.Generic.List[string]]::new(),
            [datetime]$Earliest = [datetime]::UtcNow.AddDays(-6)
        )

        $vnetId = [string]$Context.Twin.VnetId
        $twinGroupId = '/subscriptions/{0}/resourceGroups/{1}' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup
        $source = Read-Fixture -Name $SourceFixture
        $sourceId = [string]$source['id']
        $source['properties']['backup']['earliestRestoreDate'] = $Earliest.ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff", $script:Invariant) + '+00:00'
        $sourceKey = $sourceId.ToLowerInvariant()
        $sourceTags = @{}
        if ($source.ContainsKey('tags')) { foreach ($name in @($source['tags'].Keys)) { $sourceTags[$name] = $source['tags'][$name] } }
        $serverId = Get-ServerId -RunId $Context.RunId
        $notFound = Get-DataRestoreMockFailure -Status 404 -Code 'ResourceNotFound'
        $forbidden = Get-DataRestoreMockFailure -Status 403 -Code 'AuthorizationFailed'
        $store = @{}
        $created = @{}
        $phase = @{}
        $lingering = @{}
        $writes = [System.Collections.Generic.List[object]]::new()
        $settings = @{
            Restored          = 'private'
            Tags              = 'request'
            States            = @('Ready')
            PatchStates       = @('Ready')
            AuthApplied       = $true
            AuthRevertAfterAdmin = $false
            AuthKeep          = ''
            DeadlineAtAdminRead = $false
            PrivacyRevertAfterAdmin = ''
            TagPatchApplied   = $true
            PatchStatus       = 0
            AdminPutStatus    = 0
            DeleteStatus      = 0
            DeleteLinger      = 0
            DeadlineAfterPut  = $null
            GraphObjectId     = $script:AdminOid
            Discovered        = @(@{ id = $sourceId; name = ($sourceId -split '/')[-1]; resourceGroup = $script:ProdRg })
            Permissions       = @{ twin = @{ actions = @('*'); notActions = @() }; source = @{ actions = @('*'); notActions = @() } }
            Failures          = [System.Collections.Generic.List[hashtable]]::new()
        }
        $store[$sourceKey] = $source
        $store[$vnetId.ToLowerInvariant()] = Read-Fixture -Name $VnetFixture -Replace @{ '{twinVnet}' = $vnetId }
        $store[$twinGroupId.ToLowerInvariant()] = @{ id = $twinGroupId; name = [string]$Context.Twin.ResourceGroup; tags = (Get-ForgeRunTag -RunId $Context.RunId -TtlMinutes 480) }
        foreach ($item in $Resource) { $store[([string]$item['id']).ToLowerInvariant()] = $item }

        # Both helpers are plain script blocks of this function (no closure): the reply, which is a closure, calls them and they reach the functions of the test file. The folder of
        # the fixtures is passed in: a variable of the script scope of the test file is not visible below the mock of az.
        $pgType = $script:PgType
        $fixtureDir = $script:FixtureDir
        $makeRestored = {
            param([string]$Id, [string]$Name, [string]$Variant, [string]$Subnet, [string]$Directory)
            $fixture = @{ private = 'synthetic-restored-private.json'; public = 'synthetic-restored-public.json'; 'source-network' = 'synthetic-restored-source-network.json' }[$Variant]
            Read-Fixture -Name $fixture -Replace @{ '{serverId}' = $Id; '{serverName}' = $Name; '{twinSubnet}' = $Subnet } -Directory $Directory
        }
        $dig = {
            param([AllowNull()][object]$Node, [string[]]$Path)
            foreach ($step in $Path) {
                if ($Node -is [System.Collections.IDictionary] -and $Node.Contains($step)) { $Node = $Node[$step] } else { return $null }
            }
            , $Node
        }

        $reply = {
            param($Call)
            $path = ([string]$Call.Path) -replace '^https://management\.azure\.com(?=/)', ''
            $key = $path.ToLowerInvariant()
            $method = [string]$Call.Method
            $isGraphQuery = $method -ceq 'POST' -and $key -match '/providers/microsoft\.resourcegraph/resources$'
            if ($method -cne 'GET' -and -not $isGraphQuery) {
                $refs = @(foreach ($ref in @($Context.Restore.CleanupRefs)) { '{0} {1}' -f $ref.kind, $ref.resourceId })
                $writes.Add([pscustomobject]@{ Index = $Call.Index; Method = $method; Path = $path; ApiVersion = $Call.ApiVersion; Body = $Call.Body; Refs = $refs; Asserted = @($Asserted.ToArray()) })
            }
            foreach ($rule in $settings.Failures) {
                $serverMade = $phase.Count -gt 0
                if ($rule.ContainsKey('AfterServer') -and $rule['AfterServer'] -and -not $serverMade) { continue }
                if ($rule.Remaining -ne 0 -and $method -ceq $rule.Method -and $key -match $rule.Pattern) {
                    if ($rule.Remaining -gt 0) { $rule.Remaining = $rule.Remaining - 1 }
                    return @{ DataRestoreMockFail = @{ Status = $rule.Status; Code = $rule.Code } }
                }
            }
            if ($path -ceq 'https://graph.microsoft.com/v1.0/me') {
                if ([string]::IsNullOrEmpty([string]$settings.GraphObjectId)) { return $forbidden }
                return @{ id = $settings.GraphObjectId }
            }
            if ($isGraphQuery) { return @{ data = @($settings.Discovered); resultTruncated = 'false' } }
            $permissionsSuffix = '/providers/microsoft.authorization/permissions'
            if ($method -ceq 'GET' -and $key.EndsWith($permissionsSuffix, [System.StringComparison]::Ordinal)) {
                $scopeKey = $key.Substring(0, $key.Length - $permissionsSuffix.Length)
                $entry = $settings.Permissions[$(if ($scopeKey -ceq $sourceKey) { 'source' } else { 'twin' })]
                if ($null -eq $entry) { return $forbidden }
                return @{ value = @($entry) }
            }
            $tagsSuffix = '/providers/microsoft.resources/tags/default'
            if ($method -ceq 'GET' -and $key.EndsWith($tagsSuffix, [System.StringComparison]::Ordinal)) {
                $owner = $key.Substring(0, $key.Length - $tagsSuffix.Length)
                if (-not $store.ContainsKey($owner)) { return $notFound }
                $document = @{ id = $path; name = 'default'; properties = @{} }
                if ($store[$owner].ContainsKey('tags')) { $document['properties']['tags'] = $store[$owner]['tags'] }
                return $document
            }

            if ($method -ceq 'PUT' -and $key -match '/providers/microsoft\.dbforpostgresql/flexibleservers/[^/]+$') {
                $body = $Call.Body
                $name = ($path -split '/')[-1]
                $requested = & $dig $body @('properties', 'network', 'delegatedSubnetResourceId')
                $variant = [string]$settings.Restored
                $subnet = [string]$requested
                if ($variant -ceq 'twin-other-subnet') { $variant = 'private'; $subnet = "$vnetId/subnets/snet-forge-other" }
                if ($variant -ceq 'unreadable') { $variant = 'private' }
                if ($variant -ceq 'public-in-subnet') { $variant = 'private' }
                $document = & $makeRestored $path $name $variant $subnet $fixtureDir
                if ([string]$settings.Restored -ceq 'unreadable') { $document['properties'].Remove('network') }
                if ([string]$settings.Restored -ceq 'public-in-subnet') { $document['properties']['network']['publicNetworkAccess'] = 'Enabled' }
                $tags = @{}
                $sent = & $dig $body @('tags')
                if ($settings.Tags -ceq 'request' -and $sent -is [System.Collections.IDictionary]) { foreach ($tagName in @($sent.Keys)) { $tags[$tagName] = $sent[$tagName] } }
                if ($settings.Tags -ceq 'source') { foreach ($tagName in @($sourceTags.Keys)) { $tags[$tagName] = $sourceTags[$tagName] } }
                $document['tags'] = $tags
                $document['location'] = $(if ($body -is [System.Collections.IDictionary] -and $body.Contains('location')) { $body['location'] } else { 'westus' })
                $store[$key] = $document
                $created[$key] = $true
                $phase[$key] = @{ States = @($settings.States); Reads = 0 }
                if ($null -ne $settings.DeadlineAfterPut) { $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds([double]$settings.DeadlineAfterPut) }
                return $document
            }
            if ($method -ceq 'PATCH' -and $key -match '/providers/microsoft\.dbforpostgresql/flexibleservers/[^/]+$') {
                if (-not $store.ContainsKey($key)) { return $notFound }
                if ([int]$settings.PatchStatus -ne 0) { return @{ DataRestoreMockFail = @{ Status = $settings.PatchStatus; Code = 'InvalidParameterValue' } } }
                $body = $Call.Body
                $document = $store[$key]
                $auth = & $dig $body @('properties', 'authConfig')
                if ($auth -is [System.Collections.IDictionary] -and $settings.AuthApplied) {
                    foreach ($authName in @($auth.Keys)) { $document['properties']['authConfig'][$authName] = $auth[$authName] }
                    if ($settings.AuthKeep -ceq 'password-on') { $document['properties']['authConfig']['passwordAuth'] = 'Enabled' }
                    if ($settings.AuthKeep -ceq 'entra-off') { $document['properties']['authConfig']['activeDirectoryAuth'] = 'Disabled' }
                }
                $patchTags = & $dig $body @('tags')
                if ($patchTags -is [System.Collections.IDictionary] -and $settings.TagPatchApplied) {
                    $replaced = @{}
                    foreach ($tagName in @($patchTags.Keys)) { $replaced[$tagName] = $patchTags[$tagName] }
                    $document['tags'] = $replaced
                }
                $phase[$key] = @{ States = @($settings.PatchStates); Reads = 0 }
                return $document
            }
            if ($method -ceq 'PUT' -and $key -match '/providers/microsoft\.dbforpostgresql/flexibleservers/[^/]+/administrators/[^/]+$') {
                if ([int]$settings.AdminPutStatus -ne 0) { return @{ DataRestoreMockFail = @{ Status = $settings.AdminPutStatus; Code = 'InvalidParameterValue' } } }
                $properties = & $dig $Call.Body @('properties')
                $stored = @{ id = $path; name = ($path -split '/')[-1]; type = ($pgType + '/administrators'); properties = $(if ($properties -is [System.Collections.IDictionary]) { $properties } else { @{} }) }
                $store[$key] = $stored
                if ($settings.AuthRevertAfterAdmin) {
                    $parentKey = $key.Substring(0, $key.LastIndexOf('/administrators/', [System.StringComparison]::Ordinal))
                    if ($store.ContainsKey($parentKey)) { $store[$parentKey]['properties']['authConfig']['passwordAuth'] = 'Enabled' }
                }
                if ($settings.PrivacyRevertAfterAdmin -cne '') {
                    $privacyKey = $key.Substring(0, $key.LastIndexOf('/administrators/', [System.StringComparison]::Ordinal))
                    if ($store.ContainsKey($privacyKey)) {
                        $network = $store[$privacyKey]['properties']['network']
                        if ($settings.PrivacyRevertAfterAdmin -ceq 'public-access') { $network['publicNetworkAccess'] = 'Enabled' }
                        if ($settings.PrivacyRevertAfterAdmin -ceq 'other-subnet') { $network['delegatedSubnetResourceId'] = "$vnetId/subnets/snet-forge-other" }
                        if ($settings.PrivacyRevertAfterAdmin -ceq 'no-subnet') { $network.Remove('delegatedSubnetResourceId') }
                    }
                }
                return $stored
            }
            if ($method -ceq 'PUT') {
                $properties = @{}
                $body = $Call.Body
                if ($body -is [System.Collections.IDictionary] -and $body.Contains('properties')) { foreach ($propertyName in @($body['properties'].Keys)) { $properties[$propertyName] = $body['properties'][$propertyName] } }
                $properties['provisioningState'] = 'Succeeded'
                $stored = @{ id = $path; name = ($path -split '/')[-1]; properties = $properties }
                foreach ($memberName in 'location', 'tags') { if ($body -is [System.Collections.IDictionary] -and $body.Contains($memberName)) { $stored[$memberName] = $body[$memberName] } }
                $store[$key] = $stored
                $created[$key] = $true
                return $stored
            }
            if ($method -ceq 'DELETE') {
                if (-not $store.ContainsKey($key)) { return $notFound }
                if ([int]$settings.DeleteStatus -ne 0) { return @{ DataRestoreMockFail = @{ Status = $settings.DeleteStatus; Code = 'InternalServerError' } } }
                if ([int]$settings.DeleteLinger -gt 0) { $lingering[$key] = [int]$settings.DeleteLinger; return }
                foreach ($stored in @($store.Keys)) { if ($stored -ceq $key -or $stored.StartsWith($key + '/', [System.StringComparison]::Ordinal)) { $store.Remove($stored) } }
                return
            }
            if ($method -ceq 'GET') {
                if ($settings.DeadlineAtAdminRead -and $key -match '/flexibleservers/[^/]+/administrators/[^/]+$') { $Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }
                if ($lingering.ContainsKey($key)) {
                    if ($lingering[$key] -gt 0) { $lingering[$key] = $lingering[$key] - 1; return $store[$key] }
                    foreach ($stored in @($store.Keys)) { if ($stored -ceq $key -or $stored.StartsWith($key + '/', [System.StringComparison]::Ordinal)) { $store.Remove($stored) } }
                    $lingering.Remove($key)
                    return $notFound
                }
                if ($store.ContainsKey($key)) {
                    if ($created.ContainsKey($key) -and $phase.ContainsKey($key)) {
                        $progress = $phase[$key]
                        $position = [math]::Min([int]$progress.Reads, [int]($progress.States.Count - 1))
                        $progress.Reads = [int]$progress.Reads + 1
                        $stateWord = [string]$progress.States[$position]
                        if ($stateWord -ceq '(absent)') { $store[$key]['properties'].Remove('state') } else { $store[$key]['properties']['state'] = $stateWord }
                    }
                    return $store[$key]
                }
                foreach ($listed in 'privatednszones', 'virtualnetworklinks') {
                    if ($key.EndsWith('/' + $listed, [System.StringComparison]::Ordinal)) {
                        $below = @($store.Keys | Where-Object { $_.StartsWith($key + '/', [System.StringComparison]::Ordinal) -and $_.IndexOf('/', $key.Length + 1) -lt 0 } | Sort-Object | ForEach-Object { $store[$_] })
                        return @{ value = $below }
                    }
                }
                return $notFound
            }
            return $notFound
        }.GetNewClosure()
        $mock = New-DataRestoreMock -Route @(@{ Pattern = '.'; Reply = $reply })
        [pscustomobject]@{ Mock = $mock; Store = $store; Settings = $settings; Writes = $writes; SourceId = $sourceId; ServerId = $serverId; VnetId = $vnetId; Asserted = $Asserted }
    }

    function Add-FakeFailure {
        param([Parameter(Mandatory)][pscustomobject]$Net, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Pattern, [int]$Status = 500, [string]$Code = 'InternalServerError', [int]$Times = -1, [switch]$AfterServer)
        $Net.Settings.Failures.Add(@{ Method = $Method; Pattern = $Pattern; Status = $Status; Code = $Code; Remaining = $Times; AfterServer = [bool]$AfterServer })
    }

    # A server of the twin group as the handler tests need it: only what the Tags API and a read give back.
    function Add-FakeServer {
        param([Parameter(Mandatory)][pscustomobject]$Net, [Parameter(Mandatory)][string]$Id, [AllowNull()][hashtable]$Tag)
        $document = @{ id = $Id; name = ($Id -split '/')[-1]; type = $script:PgType; location = 'westus'; properties = @{ state = 'Ready' } }
        if ($null -ne $Tag) { $document['tags'] = $Tag }
        $Net.Store[$Id.ToLowerInvariant()] = $document
    }

    # A scenario: the context (with the options in the manifest, where the write guard reads the source group), the options as the framework hands them to the provider
    # (pollSeconds 0 so that no test sleeps) and the fake of the services.
    function Start-Scenario {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds objects in memory.')]
        param(
            [hashtable]$Option = @{},
            [string[]]$DropOption = @(),
            [object]$At,
            [string]$Region = 'westus',
            [int]$TtlMinutes = 480,
            [string]$SourceFixture = 'synthetic-source-vnet.json',
            [string]$VnetFixture = 'synthetic-twin-vnet-delegated.json',
            [hashtable]$Setting = @{},
            [hashtable[]]$Resource = @(),
            [datetime]$DeadlineUtc,
            [datetime]$Earliest = [datetime]::UtcNow.AddDays(-6)
        )
        $options = @{ sourceResourceId = $script:SourceId; adminObjectId = $script:AdminOid; pollSeconds = 0 }
        foreach ($key in $Option.Keys) { $options[$key] = $Option[$key] }
        foreach ($name in $DropOption) { $options.Remove($name) }
        $arguments = @{ Region = $Region; Option = $options; TtlMinutes = $TtlMinutes }
        if ($PSBoundParameters.ContainsKey('At')) { $arguments['At'] = $At }
        if ($PSBoundParameters.ContainsKey('DeadlineUtc')) { $arguments['DeadlineUtc'] = $DeadlineUtc }
        $context = New-Context @arguments
        $net = New-FakePostgres -Context $context -SourceFixture $SourceFixture -VnetFixture $VnetFixture -Resource $Resource -Asserted $script:Asserted -Earliest $Earliest
        foreach ($key in $Setting.Keys) { $net.Settings[$key] = $Setting[$key] }
        [pscustomobject]@{ Context = $context; Options = $options; Net = $net }
    }

    # The provider as the framework runs it: a script with -Context and -Options (and -Preflight), from the test drive.
    function Invoke-Provider {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '', Justification = 'A helper of a test that forwards a switch.')]
        param([Parameter(Mandatory)][pscustomobject]$Scenario, [switch]$Preflight, [switch]$WhatIf)
        Push-Location $TestDrive
        try {
            $arguments = @{ Context = $Scenario.Context; Options = $Scenario.Options }
            if ($Preflight) { $arguments['Preflight'] = $true }
            if ($WhatIf) { $arguments['WhatIf'] = $true }
            & $script:ProviderPath @arguments
        }
        finally { Pop-Location }
    }

    function Get-Check {
        param([Parameter(Mandatory)][object]$Answer, [Parameter(Mandatory)][string]$Id)
        $checks = $(if ($Answer.PSObject.Properties['checks']) { @($Answer.checks) } else { @($Answer.preflight.checks) })
        @($checks | Where-Object { $_.id -ceq $Id })
    }

    function Get-Write {
        param([Parameter(Mandatory)][pscustomobject]$Net, [string]$Method, [string]$PathLike = '*')
        @($Net.Writes | Where-Object { ([string]::IsNullOrEmpty($Method) -or $_.Method -ceq $Method) -and $_.Path -like $PathLike })
    }

    function Get-ServerWrite {
        param([Parameter(Mandatory)][pscustomobject]$Net, [Parameter(Mandatory)][string]$Method)
        @($Net.Writes | Where-Object { $_.Method -ceq $Method -and $_.Path -match '/flexibleServers/[^/]+$' })
    }

    function Get-BodyMemberName {
        param([AllowNull()][object]$Node)
        if ($Node -is [System.Collections.IDictionary]) {
            foreach ($name in @($Node.Keys)) { [string]$name; Get-BodyMemberName -Node $Node[$name] }
        }
        elseif ($Node -is [System.Collections.IEnumerable] -and $Node -isnot [string]) { foreach ($item in $Node) { Get-BodyMemberName -Node $item } }
    }

    # The text that the schema-valid conversion of the stage-module framework makes of a result: it throws RestoreProviderResultInvalid for a result that is not a restore-provider-result result.
    function Assert-ResultValid {
        param([Parameter(Mandatory)][object]$Result)
        $converted = ConvertTo-RestoreModuleResult -Result $Result
        $converted.stage | Should -BeExactly 'restore'
        $converted
    }

    # The scenario of a restore that completes: used by the tests that read one result and one call log.
    $script:PublicSourceSentence = 'Forge accepts a restored PostgreSQL flexible server only when it is VNet-integrated into a delegated subnet of the twin. Azure restores a public-access PostgreSQL flexible server only as a public-access server, so this source cannot be restored private; move the production servers to private access (VNet integration), which Forge never does itself.'
    $script:ZoneSuffix = (@('postgres', 'database', 'azure', 'com') -join '.')

    # The executor as the stage-module framework calls it: from the test drive, with confirmation turned off, as the driver does.
    function Invoke-Cleanup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '', Justification = 'A helper of a test that forwards a switch.')]
        param([Parameter(Mandatory)][object[]]$Ref, [Parameter(Mandatory)][pscustomobject]$Context, [switch]$WhatIf)
        Push-Location $TestDrive
        try {
            if ($WhatIf) { Invoke-RestoreCleanup -CleanupRefs $Ref -Context $Context -WhatIf }
            else { Invoke-RestoreCleanup -CleanupRefs $Ref -Context $Context -Confirm:$false }
        }
        finally { Pop-Location }
    }
}

AfterAll {
    & (Get-Module RestoreProvider) { Remove-Variable -Name CleanupDeleteTiming -Scope Script -ErrorAction SilentlyContinue }
    Restore-DataRestoreExitCodeState -State $script:ExitCodeBefore
    Exit-OfflineEnvironment -State $script:NoAzure
    Remove-DataRestoreModuleSince -State $script:ModuleState
}

# ---- the handler: Test-PostgresServerProvenance and Remove-PostgresServerResource, through the real Invoke-RestoreCleanup and, for -WhatIf, by themselves ----

Describe 'the handler postgres-server through the real Invoke-RestoreCleanup' {

    BeforeEach {
        $script:Context = New-Context
        $script:Net = New-FakePostgres -Context $script:Context
        $script:Id = Get-ServerId
        $script:Tags = Get-ForgeRunTag -RunId $script:Run -TtlMinutes 480
    }

    It 'removes a server that carries the run-id tag: two reads of its tags (the proof of the executor and the proof of the wrapper), one DELETE at 2024-08-01, one read that finds it gone' {
        Add-FakeServer -Net $script:Net -Id $script:Id -Tag $script:Tags
        $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $script:Id) -Context $script:Context
        @($outcome.failed).Count | Should -Be 0
        @($outcome.removed).Count | Should -Be 1
        $outcome.removed[0].kind | Should -BeExactly 'postgres-server'
        $outcome.removed[0].resourceId | Should -BeExactly $script:Id
        $outcome.removed[0].reason | Should -BeExactly 'deleted'
        $tagReads = @((Get-Calls -Net $script:Net -Method GET) | Where-Object { $_.Path -like '*/providers/Microsoft.Resources/tags/default' })
        $tagReads.Count | Should -Be 2
        foreach ($read in $tagReads) { $read.ApiVersion | Should -BeExactly '2021-04-01' }
        $deletes = @(Get-Calls -Net $script:Net -Method DELETE)
        $deletes.Count | Should -Be 1
        $deletes[0].Path | Should -Match ([regex]::Escape($script:Id) + '$')
        $deletes[0].ApiVersion | Should -BeExactly $script:ServerApi
        $after = @((Get-Calls -Net $script:Net -Method GET) | Where-Object { $_.Index -gt $deletes[0].Index -and $_.Path -notlike '*/tags/default' })
        $after.Count | Should -Be 1
        $after[0].ApiVersion | Should -BeExactly $script:ServerApi
        $script:Net.Store.ContainsKey($script:Id.ToLowerInvariant()) | Should -BeFalse
        $script:Net.Mock.Violations.Count | Should -Be 0
    }

    It 'removes a synthetic restored server that sits in the delegated subnet of the twin, as it removes any other server of the run' {
        $subnet = $script:Context.Twin.VnetId + '/subnets/snet-forge-pg'
        $document = Read-Fixture -Name 'synthetic-restored-private.json' -Replace @{ '{serverId}' = $script:Id; '{serverName}' = ($script:Id -split '/')[-1]; '{twinSubnet}' = $subnet }
        $document['tags'] = $script:Tags
        $script:Net.Store[$script:Id.ToLowerInvariant()] = $document
        $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $script:Id) -Context $script:Context
        @($outcome.removed).Count | Should -Be 1
        @($outcome.failed).Count | Should -Be 0
        @(Get-Calls -Net $script:Net -Method DELETE).Count | Should -Be 1
    }

    It 'polls a delete that the service accepts and finishes later (the 202: nothing for the DELETE, the reads then answer the server until it is gone)' {
        Add-FakeServer -Net $script:Net -Id $script:Id -Tag $script:Tags
        $script:Net.Settings.DeleteLinger = 2
        $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $script:Id) -Context $script:Context
        @($outcome.removed).Count | Should -Be 1
        $outcome.removed[0].reason | Should -BeExactly 'deleted'
        $deletes = @(Get-Calls -Net $script:Net -Method DELETE)
        $deletes.Count | Should -Be 1
        $reads = @((Get-Calls -Net $script:Net -Method GET) | Where-Object { $_.Index -gt $deletes[0].Index -and $_.Path -notlike '*/tags/default' })
        $reads.Count | Should -Be 3
    }

    It 'skips a server that is already gone: the read of its tags answers 404 and no DELETE is sent' {
        $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $script:Id) -Context $script:Context
        @($outcome.skipped).Count | Should -Be 1
        $outcome.skipped[0].reason | Should -BeExactly 'not-found'
        @($outcome.removed).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 0
        @(Get-Calls -Net $script:Net -Method DELETE).Count | Should -Be 0
    }

    It 'skips a server whose DELETE answers 404 (it went between the proof and the delete): skipped and not-found, never removed' {
        Add-FakeServer -Net $script:Net -Id $script:Id -Tag $script:Tags
        Add-FakeFailure -Net $script:Net -Method DELETE -Pattern 'flexibleservers' -Status 404 -Code 'ResourceNotFound'
        $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $script:Id) -Context $script:Context
        @($outcome.skipped).Count | Should -Be 1
        $outcome.skipped[0].reason | Should -BeExactly 'not-found'
        @($outcome.removed).Count | Should -Be 0
        @($outcome.failed).Count | Should -Be 0
    }

    It 'keeps a server that is not proven this run''s and reports it in failed[] as not-proven: <Name>' -ForEach @(
        @{ Name = 'an untagged server'; Tag = $null; Reason = 'not-tagged' }
        @{ Name = 'a server with tags and no drillId'; Tag = @{ env = 'prod' }; Reason = 'not-tagged' }
        @{ Name = 'another run''s server'; Tag = @{ drillId = 'dr-20261106-aaaaaaaa' }; Reason = 'tag-mismatch' }
        @{ Name = 'a server whose drillId differs from the run id by letter case'; Tag = @{ drillId = 'DR-20261107-0A1B2C3D' }; Reason = 'tag-mismatch' }
        @{ Name = 'a server whose drillId carries a trailing space'; Tag = @{ drillId = 'dr-20261107-0a1b2c3d ' }; Reason = 'tag-mismatch' }
    ) {
        Add-FakeServer -Net $script:Net -Id $script:Id -Tag $Tag
        $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $script:Id) -Context $script:Context
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        $outcome.failed[0].detail | Should -BeExactly $Reason
        @($outcome.removed).Count | Should -Be 0
        @(Get-Calls -Net $script:Net -Method DELETE).Count | Should -Be 0
        $script:Net.Store.ContainsKey($script:Id.ToLowerInvariant()) | Should -BeTrue
    }

    It 'keeps the source server even when a ref names it: it lies outside the twin group, is not read and is not deleted' {
        $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $script:Net.SourceId) -Context $script:Context
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        $outcome.failed[0].detail | Should -BeExactly 'source-protected'
        @(Get-Calls -Net $script:Net -Method DELETE).Count | Should -Be 0
        @(Get-Calls -Net $script:Net -PathLike 'tags/default').Count | Should -Be 0
        $script:Net.Store.ContainsKey($script:Net.SourceId.ToLowerInvariant()) | Should -BeTrue
    }

    It 'keeps a server of a group that is not the twin group, and a group-level id, and reports each as not-proven: <Name>' -ForEach @(
        @{ Name = 'a server in another group'; Detail = 'outside-twin-group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-other/providers/Microsoft.DBforPostgreSQL/flexibleServers/psql-0a1b2c3d4e' }
        @{ Name = 'the twin group itself'; Detail = 'group-level'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d' }
    ) {
        Add-FakeServer -Net $script:Net -Id $Id -Tag $script:Tags
        $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $Id) -Context $script:Context
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'not-proven'
        $outcome.failed[0].detail | Should -BeExactly $Detail
        @(Get-Calls -Net $script:Net -Method DELETE).Count | Should -Be 0
    }

    It 'refuses a ref of this kind whose id is another type of resource, even when that resource is tagged for the run: handler-error and no DELETE' {
        $wrong = Get-DataRestoreTestId -Group $script:TwinRg -Type 'Microsoft.Sql/servers' -Name 'sql-0a1b2c3d4e'
        Add-FakeServer -Net $script:Net -Id $wrong -Tag $script:Tags
        $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $wrong) -Context $script:Context
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly 'handler-error'
        @(Get-Calls -Net $script:Net -Method DELETE).Count | Should -Be 0
    }

    It 'gives skipped for every ref on a second pass after a full removal' {
        Add-FakeServer -Net $script:Net -Id $script:Id -Tag $script:Tags
        $first = Invoke-Cleanup -Ref @(New-Ref -Id $script:Id) -Context $script:Context
        @($first.removed).Count | Should -Be 1
        $second = Invoke-Cleanup -Ref @(New-Ref -Id $script:Id) -Context $script:Context
        @($second.skipped).Count | Should -Be 1
        $second.skipped[0].reason | Should -BeExactly 'not-found'
        @($second.removed).Count | Should -Be 0
        @($second.failed).Count | Should -Be 0
        @(Get-Calls -Net $script:Net -Method DELETE).Count | Should -Be 1
    }

    It 'lists a proven server in wouldRemove and sends no DELETE under -WhatIf' {
        Add-FakeServer -Net $script:Net -Id $script:Id -Tag $script:Tags
        $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $script:Id) -Context $script:Context -WhatIf
        @($outcome.wouldRemove).Count | Should -Be 1
        $outcome.wouldRemove[0].resourceId | Should -BeExactly $script:Id
        @($outcome.removed).Count | Should -Be 0
        @(Get-Calls -Net $script:Net -Method DELETE).Count | Should -Be 0
        $script:Net.Store.ContainsKey($script:Id.ToLowerInvariant()) | Should -BeTrue
    }

    It 'reports a refusal of the service on the DELETE with the closed reason of its status and leaves the server standing: <Status>' -ForEach @(
        @{ Status = 403; Reason = 'authorization-failed' }
        @{ Status = 409; Reason = 'conflict' }
        @{ Status = 429; Reason = 'throttled' }
        @{ Status = 500; Reason = 'service-error' }
    ) {
        Add-FakeServer -Net $script:Net -Id $script:Id -Tag $script:Tags
        Add-FakeFailure -Net $script:Net -Method DELETE -Pattern 'flexibleservers' -Status $Status
        $outcome = Invoke-Cleanup -Ref @(New-Ref -Id $script:Id) -Context $script:Context
        @($outcome.failed).Count | Should -Be 1
        $outcome.failed[0].reason | Should -BeExactly $Reason
        $script:Net.Store.ContainsKey($script:Id.ToLowerInvariant()) | Should -BeTrue
    }
}

Describe 'the Remove- function of postgres-server, called by itself' {

    BeforeAll {
        . $script:HandlerPath
    }

    BeforeEach {
        $script:Context = New-Context
        $script:Net = New-FakePostgres -Context $script:Context
        $script:Id = Get-ServerId
        Add-FakeServer -Net $script:Net -Id $script:Id -Tag (Get-ForgeRunTag -RunId $script:Run -TtlMinutes 480)
    }

    It 'makes no call at all under -WhatIf: not the read of the proof and not the removal, it returns nothing and the server stands' {
        $answer = @(Remove-PostgresServerResource -Ref (New-Ref -Id $script:Id) -Context $script:Context -WhatIf)
        $answer.Count | Should -Be 0
        $script:Net.Mock.Calls.Count | Should -Be 0
        $script:Net.Store.ContainsKey($script:Id.ToLowerInvariant()) | Should -BeTrue
    }

    It 'removes the server and answers one { state, reason } when nobody says -WhatIf: the switch that it hands on is off' {
        $answer = @(Remove-PostgresServerResource -Ref (New-Ref -Id $script:Id) -Context $script:Context -Confirm:$false)
        $answer.Count | Should -Be 1
        $answer[0].state | Should -BeExactly 'removed'
        $answer[0].reason | Should -BeExactly 'deleted'
        @(Get-Calls -Net $script:Net -Method DELETE).Count | Should -Be 1
        $script:Net.Store.ContainsKey($script:Id.ToLowerInvariant()) | Should -BeFalse
    }

    It 'is accepted by Test-RestoreCleanupHandlerFile of the stage-module framework, which loads a handler file only when it holds both functions of its kind, each with the parameters Ref and Context' {
        $accepted = & (Get-Module RestoreProvider) { param($Path) Test-RestoreCleanupHandlerFile -Path $Path -RemoveName 'Remove-PostgresServerResource' -TestName 'Test-PostgresServerProvenance' } $script:HandlerPath
        $accepted | Should -BeTrue
    }
}

Describe 'the handler file postgres-server.ps1' {

    BeforeAll {
        $tokens = $null
        $errors = $null
        $script:HandlerAst = [System.Management.Automation.Language.Parser]::ParseFile($script:HandlerPath, [ref]$tokens, [ref]$errors)
        $script:HandlerErrors = @($errors)
        $script:HandlerText = [System.IO.File]::ReadAllText($script:HandlerPath)
        $script:HandlerFunctions = @($script:HandlerAst.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })
    }

    It 'parses, holds only function definitions, and defines exactly Remove-PostgresServerResource and Test-PostgresServerProvenance (the stage-module framework derives both names from the kind id)' {
        $script:HandlerErrors.Count | Should -Be 0
        $script:HandlerAst.ParamBlock | Should -BeNullOrEmpty
        $script:HandlerAst.BeginBlock | Should -BeNullOrEmpty
        $script:HandlerAst.ProcessBlock | Should -BeNullOrEmpty
        @($script:HandlerAst.UsingStatements).Count | Should -Be 0
        @($script:HandlerAst.EndBlock.Statements).Count | Should -Be 2
        @($script:HandlerFunctions | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('Remove-PostgresServerResource', 'Test-PostgresServerProvenance')
    }

    It 'gives each function the parameters Ref and Context, mandatory and typed pscustomobject, and nothing else' {
        foreach ($function in $script:HandlerFunctions) {
            $parameters = @($function.Body.ParamBlock.Parameters)
            @($parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Be @('Ref', 'Context')
            foreach ($parameter in $parameters) {
                $parameter.StaticType.FullName | Should -BeExactly 'System.Management.Automation.PSObject'
                @($parameter.Attributes | Where-Object { $_.TypeName.Name -eq 'Parameter' } | ForEach-Object { $_.NamedArguments.ArgumentName }) | Should -Contain 'Mandatory'
            }
        }
    }

    It 'imports the shared module first in the body of each function, from the folder of its own file, with no -Force and no -Global' {
        $script:HandlerFunctions.Count | Should -Be 2
        foreach ($function in $script:HandlerFunctions) {
            $first = $function.Body.EndBlock.Statements[0]
            $first | Should -BeOfType [System.Management.Automation.Language.PipelineAst]
            $command = $first.PipelineElements[0]
            $command | Should -BeOfType [System.Management.Automation.Language.CommandAst]
            $command.GetCommandName() | Should -BeExactly 'Import-Module'
            $command.Extent.Text | Should -Match '^Import-Module -Name \(Join-Path \$PSScriptRoot ''\.\.'' ''\.\.'' ''\.\.'' ''lib'' ''DataServiceRestore\.Common\.psm1''\) -ErrorAction Stop$'
        }
    }

    It 'is thin: Test- calls Test-DataRestoreRunProvenance once and nothing else of Azure; Remove- calls Invoke-DataRestoreArmDelete once with the api-version of the service from Get-DataRestoreApiVersion' {
        $remove = $script:HandlerFunctions | Where-Object { $_.Name -ceq 'Remove-PostgresServerResource' }
        $test = $script:HandlerFunctions | Where-Object { $_.Name -ceq 'Test-PostgresServerProvenance' }
        $commandsOf = { param($Function) @($Function.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() }) }
        $removeCommands = @(& $commandsOf $remove)
        $testCommands = @(& $commandsOf $test)
        @($testCommands | Where-Object { $_ -ceq 'Test-DataRestoreRunProvenance' }).Count | Should -Be 1
        @($removeCommands | Where-Object { $_ -ceq 'Invoke-DataRestoreArmDelete' }).Count | Should -Be 1
        @($removeCommands | Where-Object { $_ -ceq 'Test-DataRestoreRunProvenance' }).Count | Should -Be 0
        $removeCommands | Should -Contain 'Get-DataRestoreApiVersion'
        $remove.Extent.Text | Should -Match "Get-DataRestoreApiVersion -Service 'postgres-flex-restore'"
        foreach ($name in @($removeCommands) + @($testCommands)) { $name | Should -BeIn @('Import-Module', 'Join-Path', 'Test-DataRestoreRunProvenance', 'Invoke-DataRestoreArmDelete', 'Get-DataRestoreApiVersion') }
    }

    It 'gives Remove-PostgresServerResource the form of a handler with ShouldProcess: SupportsShouldProcess, one SuppressMessage of PSShouldProcess with its justification, and -WhatIf handed on to Invoke-DataRestoreArmDelete; Test-PostgresServerProvenance has no switch' {
        $remove = $script:HandlerFunctions | Where-Object { $_.Name -ceq 'Remove-PostgresServerResource' }
        $test = $script:HandlerFunctions | Where-Object { $_.Name -ceq 'Test-PostgresServerProvenance' }
        $bindingOf = { param($Function) @($Function.Body.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -ceq 'CmdletBinding' }) }
        $removeBinding = @(& $bindingOf $remove)
        $removeBinding.Count | Should -Be 1
        @($removeBinding[0].NamedArguments | ForEach-Object { $_.ArgumentName }) | Should -Be @('SupportsShouldProcess')
        $removeBinding[0].NamedArguments[0].ExpressionOmitted | Should -BeTrue
        $testBinding = @(& $bindingOf $test)
        $testBinding.Count | Should -Be 1
        @($testBinding[0].NamedArguments).Count | Should -Be 0
        $suppress = @($remove.Body.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -clike '*SuppressMessageAttribute' })
        $suppress.Count | Should -Be 1
        $suppress[0].PositionalArguments[0].Value | Should -BeExactly 'PSShouldProcess'
        $justification = @($suppress[0].NamedArguments | Where-Object { $_.ArgumentName -ceq 'Justification' })
        $justification.Count | Should -Be 1
        $justification[0].Argument.Value.Length | Should -BeGreaterThan 40
        $script:HandlerText | Should -Not -Match 'PSUseShouldProcessForStateChangingFunctions'
        $call = @($remove.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -ceq 'Invoke-DataRestoreArmDelete' }, $true))
        $call.Count | Should -Be 1
        $call[0].Extent.Text | Should -Match '(^|\s)-WhatIf:\$WhatIfPreference(\s|$)'
    }

    It 'holds no api-version literal, no DELETE in any letter case, no Remove-Az command, no direct call of Azure and no Write-Host' {
        $text = $script:HandlerText
        $text | Should -Not -Match '[0-9]{4}-[0-9]{2}-[0-9]{2}'
        @($script:HandlerAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and [string]::Equals($n.Value, 'DELETE', [System.StringComparison]::OrdinalIgnoreCase) }, $true)).Count | Should -Be 0
        $names = @($script:HandlerAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { [string]$_.GetCommandName() })
        $names.Count | Should -BeGreaterThan 0
        foreach ($name in $names) { $name | Should -Not -Match '(?i)^(Remove-Az|Invoke-ScanAzRest|Invoke-CleanupDelete|Invoke-RestMethod|Invoke-WebRequest|Write-Host|az)' }
        $text | Should -Not -Match '[^\x00-\x7F]'
    }

    It 'swallows nothing: no empty catch block and no -ErrorAction SilentlyContinue' {
        @($script:HandlerAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] }, $true)).Count | Should -Be 0
        $script:HandlerText | Should -Not -Match 'SilentlyContinue'
    }
}

# ---- the provider: the request, its window, the region, the source and the pre-flight ----

Describe 'the request of the restore: its time, its window and its body (synthetic: the REST body is built from Microsoft Learn)' {

    It 'a latest request sends pointInTimeUTC equal to the one reading of the UTC clock that is also requestedAt, and the recovery point is that time' {
        $before = [datetime]::UtcNow
        $scenario = Start-Scenario
        $result = Invoke-Provider -Scenario $scenario
        $after = [datetime]::UtcNow
        $puts = @(Get-ServerWrite -Net $scenario.Net -Method PUT)
        $puts.Count | Should -Be 1
        $text = [string]$puts[0].Body['properties']['pointInTimeUTC']
        $text | Should -Match '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{7}Z$'
        $result.requestedAt | Should -BeExactly $text
        $instant = [datetimeoffset]::Parse($text, $script:Invariant).UtcDateTime
        $instant | Should -BeGreaterOrEqual $before
        $instant | Should -BeLessOrEqual $after
        $result.recoveryPoint.createdAt | Should -BeExactly $text
        $result.recoveryPoint.tier | Should -BeExactly 'pitr'
        $result.recoveryPoint.source | Should -BeExactly 'pitr'
        $result.recoveryPoint.consistency | Should -BeExactly 'unknown'
        $result.recoveryPoint.id | Should -BeExactly ('{0}/restorePoints/{1}' -f $script:SourceId, $instant.ToString("yyyyMMdd'T'HHmmss'Z'", $script:Invariant))
        $result.recoveryPoint.PSObject.Properties['tierNative'] | Should -BeNullOrEmpty
    }

    It 'a point-in-time request sends the requested time as ISO 8601 UTC with the letter Z, converted from the offset it came with, and the recovery point is that time' {
        $at = [datetime]::UtcNow.AddDays(-2)
        $given = [datetimeoffset]::new($at).ToOffset([timespan]::FromHours(2)).ToString("yyyy-MM-dd'T'HH:mm:ss.fffffffzzz", $script:Invariant)
        $given | Should -Match '\+02:00$'
        $expected = $at.ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", $script:Invariant)
        $scenario = Start-Scenario -At $given
        $result = Invoke-Provider -Scenario $scenario
        $puts = @(Get-ServerWrite -Net $scenario.Net -Method PUT)
        $puts.Count | Should -Be 1
        $puts[0].Body['properties']['pointInTimeUTC'] | Should -BeExactly $expected
        $result.recoveryPoint.createdAt | Should -BeExactly $expected
        $result.recoveryPoint.id | Should -BeExactly ('{0}/restorePoints/{1}' -f $script:SourceId, $at.ToString("yyyyMMdd'T'HHmmss'Z'", $script:Invariant))
        $result.requestedAt | Should -Not -BeExactly $expected
        [datetimeoffset]::Parse($result.requestedAt, $script:Invariant).UtcDateTime | Should -BeGreaterThan $at
    }

    It 'judges the window of the source at its edges: <Name>' -ForEach @(
        @{ Name = 'a time exactly at the earliest restore time passes'; Seconds = 0; State = 'pass' }
        @{ Name = 'a time one second after the earliest restore time passes'; Seconds = 1; State = 'pass' }
        @{ Name = 'a time one second before the earliest restore time is unavailable'; Seconds = -1; State = 'unavailable' }
        @{ Name = 'a time an hour after now is unavailable'; Seconds = 3600; State = 'unavailable' }
    ) {
        $earliest = [datetime]::UtcNow.AddDays(-6)
        $at = $(if ($Seconds -ge 3600) { [datetime]::UtcNow.AddSeconds($Seconds) } else { $earliest.AddSeconds($Seconds) })
        $text = $at.ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", $script:Invariant)
        $scenario = Start-Scenario -Earliest $earliest -At $text
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        $check = @(Get-Check -Answer $answer -Id 'retention')
        $check.Count | Should -Be 1
        $check[0].state | Should -BeExactly $State
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
    }

    It 'is unavailable(retention) when the time is before the window: the window in UTC in the reason, no request, no timing, no ref and a valid result' {
        $at = [datetime]::UtcNow.AddDays(-20)
        $scenario = Start-Scenario -At $at.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", $script:Invariant)
        $result = Invoke-Provider -Scenario $scenario
        $check = @(Get-Check -Answer $result -Id 'retention')
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -Match '^requested [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z is before the earliest restore point [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z \(window 7 days\)$'
        $result.recoveryPoint | Should -BeNullOrEmpty
        foreach ($name in 'requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt') { $result.$name | Should -BeNullOrEmpty }
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
        [void](Assert-ResultValid -Result $result)
    }

    It 'is unavailable(retention) when the time is after now' {
        $scenario = Start-Scenario -At ([datetime]::UtcNow.AddHours(2).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", $script:Invariant))
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        $check = @(Get-Check -Answer $answer -Id 'retention')
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -Match 'is after the latest restore point'
    }

    It 'is unavailable(customer-config) and names Context.Restore.RecoveryPoint.at for a time that is not ISO 8601 with a zone, and makes no call: <Name>' -ForEach @(
        @{ Name = 'a word'; At = 'yesterday' }
        @{ Name = 'a date with no time'; At = '2026-11-09' }
        @{ Name = 'a time with no zone'; At = '2026-11-09T08:00:00' }
        @{ Name = 'a number'; At = 20261109 }
        @{ Name = 'a blank text'; At = ' ' }
        @{ Name = 'a list'; At = @('2026-11-09T08:00:00Z') }
        @{ Name = 'a time of unspecified kind'; At = [datetime]::new(2026, 11, 9, 8, 0, 0, [System.DateTimeKind]::Unspecified) }
    ) {
        $scenario = Start-Scenario -At $At
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        @($answer.checks).Count | Should -Be 1
        $answer.checks[0].id | Should -BeExactly 'customer-config'
        $answer.checks[0].state | Should -BeExactly 'unavailable'
        $answer.checks[0].reason | Should -Match 'Context\.Restore\.RecoveryPoint\.at'
        $scenario.Net.Mock.Calls.Count | Should -Be 0
    }

    It 'accepts a time given as a UTC or an offset datetime object, as a context that was read from JSON holds it' {
        $at = [datetime]::UtcNow.AddDays(-1)
        $scenario = Start-Scenario -At $at
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        @($answer.checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
    }
}

Describe 'the body of the restore request (synthetic: built from Microsoft Learn and the REST reference)' {

    BeforeAll {
        $script:BodyScenario = Start-Scenario -Option @{ zone = '2' } -TtlMinutes 120
        $script:BodyResult = Invoke-Provider -Scenario $script:BodyScenario
        $script:BodyPut = @(Get-ServerWrite -Net $script:BodyScenario.Net -Method PUT)
        $script:BodyJson = ConvertTo-Json -InputObject $script:BodyPut[0].Body -Depth 20 -Compress
        $script:PlainScenario = Start-Scenario
        $script:PlainResult = Invoke-Provider -Scenario $script:PlainScenario
        $script:PlainPut = @(Get-ServerWrite -Net $script:PlainScenario.Net -Method PUT)
    }

    It 'is one PUT of the new server in the twin group, named from the run, with the location of the twin, createMode PointInTimeRestore and the id of the source' {
        $script:BodyPut.Count | Should -Be 1
        $script:BodyPut[0].Path | Should -BeExactly ('/subscriptions/{0}/resourceGroups/{1}/providers/{2}/{3}' -f $script:Sub, $script:TwinRg, $script:PgType, (New-DataRestoreName -Kind 'postgres-server' -RunId $script:Run))
        $body = $script:BodyPut[0].Body
        $body['location'] | Should -BeExactly 'westus'
        $body['properties']['createMode'] | Should -BeExactly 'PointInTimeRestore'
        $body['properties']['sourceServerResourceId'] | Should -BeExactly $script:SourceId
    }

    It 'holds only location, tags and properties, and in the properties only createMode, sourceServerResourceId, pointInTimeUTC, network and availabilityZone (no sizing member, no password, no login)' {
        $body = $script:BodyPut[0].Body
        @($body.Keys | Sort-Object) | Should -Be @('location', 'properties', 'tags')
        foreach ($name in @($body['properties'].Keys)) { $name | Should -BeIn @('createMode', 'sourceServerResourceId', 'pointInTimeUTC', 'network', 'availabilityZone') }
        $names = @(Get-BodyMemberName -Node $body)
        foreach ($forbidden in 'sku', 'storage', 'version', 'highAvailability', 'backup', 'administratorLogin', 'administratorLoginPassword', 'authConfig', 'sourceVaultId', 'restorePointId', 'publicNetworkAccess') {
            $names | Should -Not -Contain $forbidden
        }
        @($names | Where-Object { $_ -match '(?i)password|login|secret|key' }).Count | Should -Be 0
    }

    It 'sends availabilityZone only when options.zone names one' {
        $script:BodyPut[0].Body['properties']['availabilityZone'] | Should -BeExactly '2'
        $script:PlainPut[0].Body['properties'].ContainsKey('availabilityZone') | Should -BeFalse
    }

    It 'places the server in the delegated subnet of the twin and a private DNS zone of the twin group, with the member spelt privateDnsZoneArmResourceId, and no other member' {
        $network = $script:BodyPut[0].Body['properties']['network']
        @($network.Keys | Sort-Object) | Should -Be @('delegatedSubnetResourceId', 'privateDnsZoneArmResourceId')
        $network['delegatedSubnetResourceId'] | Should -BeExactly ($script:BodyScenario.Context.Twin.VnetId + '/subnets/snet-forge-pg')
        $network['privateDnsZoneArmResourceId'] | Should -Match ('^/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft\.Network/privateDnsZones/zone[0-9a-f]{{10}}\.private\.{2}$' -f $script:Sub, $script:TwinRg, [regex]::Escape($script:ZoneSuffix))
        $script:BodyJson | Should -Not -Match 'privateDnsZoneResourceId'
    }

    It 'never carries a subnet or a network of the source: no part of the source subnet is anywhere in the body' {
        $script:BodyJson | Should -Not -Match 'snet-source-pg'
        $script:BodyJson | Should -Not -Match 'vnet-source-prod'
        $script:BodyJson.IndexOf($script:SourceSubnet, [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
    }

    It 'carries the tags of Get-ForgeRunTag for the run with the TTL of the context, and nothing from the source' {
        $tags = $script:BodyPut[0].Body['tags']
        @($tags.Keys | Sort-Object) | Should -Be @('drillId', 'forge-drill-id', 'forge-expires-utc', 'forge-ttl-minutes')
        $tags['drillId'] | Should -BeExactly $script:Run
        $tags['forge-drill-id'] | Should -BeExactly $script:Run
        $tags['forge-ttl-minutes'] | Should -BeExactly '120'
        Test-ForgeRunTag -RunTag $tags -RunId $script:Run | Should -BeTrue
        $script:BodyJson | Should -Not -Match 'dr-20261106-aaaaaaaa'
        $script:BodyJson | Should -Not -Match '"env"'
    }

    It 'calls the server at the api-version of the shared module for postgres-flex-restore and never a preview' {
        $serverCalls = @($script:BodyScenario.Net.Mock.Calls | Where-Object { $_.Path -match '/flexibleServers/' -and $_.Path -notmatch '/providers/Microsoft\.Resources/tags/default$' -and $_.Path -notmatch '/providers/Microsoft\.Authorization/permissions$' })
        $serverCalls.Count | Should -BeGreaterThan 3
        foreach ($call in $serverCalls) { $call.ApiVersion | Should -BeExactly (Get-DataRestoreApiVersion -Service 'postgres-flex-restore') }
        foreach ($call in @($script:BodyScenario.Net.Mock.Calls)) { $call.ApiVersion | Should -Not -Match 'preview' }
    }

    It 'is a point-in-time restore of the source and of no other: the same body for the same run id apart from the time' {
        $first = $script:PlainPut[0].Body
        $first['properties']['sourceServerResourceId'] | Should -BeExactly $script:SourceId
        $first['location'] | Should -BeExactly 'westus'
    }
}

Describe 'the region of the restored server' {

    It 'is unavailable(region) when the twin lies in another region than the source: region-mismatch, and nothing is created' {
        $scenario = Start-Scenario -Region 'eastus'
        $result = Invoke-Provider -Scenario $scenario
        $check = @(Get-Check -Answer $result -Id 'region')
        $check.Count | Should -Be 1
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -BeExactly 'region-mismatch'
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
        $result.recoveryPoint | Should -BeNullOrEmpty
    }

    It 'compares the region of the source in its own spelling (West US) with the one of the twin (westus)' {
        $scenario = Start-Scenario
        $scenario.Net.Store[$script:SourceId.ToLowerInvariant()]['location'] | Should -BeExactly 'West US'
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        (Get-Check -Answer $answer -Id 'region')[0].state | Should -BeExactly 'pass'
    }

    It 'places the new server in the region of the twin, whatever the Region member of the context says: the location of the request is Context.Twin.Region and the region check reads the twin too' {
        $scenario = Start-Scenario
        $scenario.Context.Region = 'eastus'
        $scenario.Context.Twin.Region | Should -BeExactly 'westus'
        $result = Invoke-Provider -Scenario $scenario
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @(Get-Check -Answer $result -Id 'region')[0].state | Should -BeExactly 'pass'
        $put = @(Get-ServerWrite -Net $scenario.Net -Method PUT)
        $put.Count | Should -Be 1
        $put[0].Body['location'] | Should -BeExactly 'westus'
    }

    It 'is unavailable(region) with source-region-unknown when the source names no location' {
        $scenario = Start-Scenario
        $scenario.Net.Store[$script:SourceId.ToLowerInvariant()].Remove('location')
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        $check = @(Get-Check -Answer $answer -Id 'region')
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -BeExactly 'source-region-unknown'
    }
}

Describe 'the source of the restore, the options and the administrator' {

    It 'finds the one server of the production group through Resource Graph when options.sourceResourceId names none: one query, for the type and the group' {
        $scenario = Start-Scenario -DropOption @('sourceResourceId')
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        @($answer.checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
        $queries = @(Get-Calls -Net $scenario.Net -Method POST)
        $queries.Count | Should -Be 1
        $queries[0].GraphQuery | Should -Match "type =~ 'microsoft\.dbforpostgresql/flexibleservers'"
        $queries[0].GraphQuery | Should -Match "resourceGroup =~ 'rg-prod-app'"
    }

    It 'is unavailable(customer-config) and names options.sourceResourceId when the production group holds <Name>' -ForEach @(
        @{ Name = 'none'; Rows = @() }
        @{ Name = 'two'; Rows = @(
                @{ id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-prod-app/providers/Microsoft.DBforPostgreSQL/flexibleServers/psql-a'; name = 'psql-a' }
                @{ id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-prod-app/providers/Microsoft.DBforPostgreSQL/flexibleServers/psql-b'; name = 'psql-b' }
            )
        }
    ) {
        $scenario = Start-Scenario -DropOption @('sourceResourceId')
        $scenario.Net.Settings.Discovered = $Rows
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        @($answer.checks).Count | Should -Be 1
        $answer.checks[0].id | Should -BeExactly 'customer-config'
        $answer.checks[0].state | Should -BeExactly 'unavailable'
        $answer.checks[0].reason | Should -Match 'options\.sourceResourceId'
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
    }

    It 'is unavailable(customer-config) for an options.sourceResourceId that is not a PostgreSQL flexible server outside the twin group, and reads nothing: <Name>' -ForEach @(
        @{ Name = 'a SQL server'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-prod-app/providers/Microsoft.Sql/servers/sql-a' }
        @{ Name = 'a server in the twin group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.DBforPostgreSQL/flexibleServers/psql-a' }
        @{ Name = 'a number'; Id = 42 }
    ) {
        $scenario = Start-Scenario -Option @{ sourceResourceId = $Id }
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        @($answer.checks).Count | Should -Be 1
        $answer.checks[0].state | Should -BeExactly 'unavailable'
        $answer.checks[0].reason | Should -Match 'options\.sourceResourceId'
        $scenario.Net.Mock.Calls.Count | Should -Be 0
    }

    It 'is unavailable(customer-config) when the source server cannot be read (status <Status>), with the status in the reason and no id' -ForEach @(
        @{ Status = 404 }
        @{ Status = 403 }
        @{ Status = 500 }
    ) {
        $scenario = Start-Scenario
        Add-FakeFailure -Net $scenario.Net -Method GET -Pattern 'flexibleservers/psql-source-prod$' -Status $Status
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        @($answer.checks).Count | Should -Be 1
        $answer.checks[0].id | Should -BeExactly 'customer-config'
        $answer.checks[0].state | Should -BeExactly 'unavailable'
        $answer.checks[0].reason | Should -Match 'options\.sourceResourceId'
        $answer.checks[0].reason | Should -Match ('status {0}' -f $Status)
        $answer.checks[0].reason | Should -Not -Match 'psql-source-prod|rg-prod-app|00000000-0000'
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
    }

    It 'takes options.adminObjectId when it is given without a call, and asks Microsoft Graph once for the id of the signed-in principal when it is not' {
        $named = Start-Scenario
        [void](Invoke-Provider -Scenario $named -Preflight)
        @($named.Net.Mock.Calls | Where-Object { $_.Path -like 'https://graph.microsoft.com/*' }).Count | Should -Be 0
        $signedIn = Start-Scenario -DropOption @('adminObjectId')
        $answer = Invoke-Provider -Scenario $signedIn -Preflight
        @($answer.checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
        $graph = @($signedIn.Net.Mock.Calls | Where-Object { $_.Path -like 'https://graph.microsoft.com/*' })
        $graph.Count | Should -Be 1
        $graph[0].Path | Should -BeExactly 'https://graph.microsoft.com/v1.0/me'
        $graph[0].UriParameter['$select'] | Should -BeExactly 'id'
    }

    It 'is unavailable(customer-config) and names options.adminObjectId when no administrator can be resolved: <Name>' -ForEach @(
        @{ Name = 'an option that is not a GUID'; Option = @{ adminObjectId = 'not-a-guid' }; Drop = @(); Graph = 'x' }
        @{ Name = 'a nil GUID'; Option = @{ adminObjectId = '00000000-0000-0000-0000-000000000000' }; Drop = @(); Graph = 'x' }
        @{ Name = 'Graph that refuses the signed-in principal'; Option = @{}; Drop = @('adminObjectId'); Graph = '' }
    ) {
        $scenario = Start-Scenario -Option $Option -DropOption $Drop
        $scenario.Net.Settings.GraphObjectId = $Graph
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        @($answer.checks).Count | Should -Be 1
        $answer.checks[0].id | Should -BeExactly 'customer-config'
        $answer.checks[0].state | Should -BeExactly 'unavailable'
        $answer.checks[0].reason | Should -Match 'options\.adminObjectId'
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
    }

    It 'refuses an option that is not valid, names it and makes no write: <Name>' -ForEach @(
        @{ Name = 'pollSeconds below 0'; Option = @{ pollSeconds = -1 }; Named = 'options.pollSeconds' }
        @{ Name = 'pollSeconds above 3600'; Option = @{ pollSeconds = 3601 }; Named = 'options.pollSeconds' }
        @{ Name = 'pollSeconds as text'; Option = @{ pollSeconds = '30' }; Named = 'options.pollSeconds' }
        @{ Name = 'pollSeconds as a boolean'; Option = @{ pollSeconds = $true }; Named = 'options.pollSeconds' }
        @{ Name = 'timeoutMinutes 0'; Option = @{ timeoutMinutes = 0 }; Named = 'options.timeoutMinutes' }
        @{ Name = 'timeoutMinutes above 1440'; Option = @{ timeoutMinutes = 1441 }; Named = 'options.timeoutMinutes' }
        @{ Name = 'timeoutMinutes as text'; Option = @{ timeoutMinutes = '60' }; Named = 'options.timeoutMinutes' }
        @{ Name = 'zone 4'; Option = @{ zone = '4' }; Named = 'options.zone' }
        @{ Name = 'zone 0'; Option = @{ zone = '0' }; Named = 'options.zone' }
        @{ Name = 'zone 12'; Option = @{ zone = '12' }; Named = 'options.zone' }
        @{ Name = 'zone 1 followed by a line feed'; Option = @{ zone = "1`n" }; Named = 'options.zone' }
        @{ Name = 'zone as a number'; Option = @{ zone = 2 }; Named = 'options.zone' }
        @{ Name = 'delegatedSubnetId as a number'; Option = @{ delegatedSubnetId = 7 }; Named = 'options.delegatedSubnetId' }
    ) {
        $scenario = Start-Scenario -Option $Option
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        @($answer.checks).Count | Should -Be 1
        $answer.checks[0].id | Should -BeExactly 'customer-config'
        $answer.checks[0].state | Should -BeExactly 'unavailable'
        $answer.checks[0].reason | Should -Match ([regex]::Escape($Named))
        $scenario.Net.Mock.Calls.Count | Should -Be 0
    }

    It 'names the range of each timing option in its reason: from 0 to 3600 for pollSeconds, above 0 and at most 1440 for timeoutMinutes' {
        $poll = Invoke-Provider -Scenario (Start-Scenario -Option @{ pollSeconds = 3601 }) -Preflight
        $poll.checks[0].reason | Should -Match 'options\.pollSeconds must be a number from 0 to 3600'
        $timeout = Invoke-Provider -Scenario (Start-Scenario -Option @{ timeoutMinutes = 0 }) -Preflight
        $timeout.checks[0].reason | Should -Match 'options\.timeoutMinutes must be a number above 0 and at most 1440'
    }

    It 'accepts the values at the bounds of the options, both ends: <Name>' -ForEach @(
        @{ Name = 'pollSeconds 0'; Option = @{ pollSeconds = 0 } }
        @{ Name = 'pollSeconds 3600'; Option = @{ pollSeconds = 3600 } }
        @{ Name = 'timeoutMinutes 1'; Option = @{ timeoutMinutes = 1 } }
        @{ Name = 'timeoutMinutes 0.001, above 0'; Option = @{ timeoutMinutes = 0.001 } }
        @{ Name = 'timeoutMinutes 1440'; Option = @{ timeoutMinutes = 1440 } }
        @{ Name = 'zone 1'; Option = @{ zone = '1' } }
        @{ Name = 'zone 3'; Option = @{ zone = '3' } }
    ) {
        $scenario = Start-Scenario -Option $Option
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        @(Get-Check -Answer $answer -Id 'customer-config')[0].state | Should -BeExactly 'pass'
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
    }
}

Describe 'the pre-flight of the provider' {

    It 'answers one object with the checks customer-config, target-group, role, region, retention and target-vnet, all passing for a restorable source, and sends no write' {
        $scenario = Start-Scenario
        $answer = @(Invoke-Provider -Scenario $scenario -Preflight)
        $answer.Count | Should -Be 1
        @($answer[0].PSObject.Properties.Name) | Should -Be @('checks')
        @($answer[0].checks | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'target-group', 'role', 'region', 'retention', 'target-vnet')
        foreach ($check in @($answer[0].checks)) {
            $check.state | Should -BeExactly 'pass'
            @($check.PSObject.Properties.Name) | Should -Be @('id', 'state', 'reason')
            $check.reason | Should -BeNullOrEmpty
        }
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
        @($scenario.Net.Mock.Calls | Where-Object { $_.Method -cne 'GET' -and $_.Path -notmatch 'ResourceGraph' }).Count | Should -Be 0
        $scenario.Net.Mock.Violations.Count | Should -Be 0
        Assert-NoSecretInResult -Result $answer[0]
    }

    It 'reads the group of the twin for the target-group check and is unavailable(target-group) when the group is not there' {
        $scenario = Start-Scenario
        $scenario.Net.Store.Remove("/subscriptions/$script:Sub/resourceGroups/$script:TwinRg".ToLowerInvariant())
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        $check = @(Get-Check -Answer $answer -Id 'target-group')
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -BeExactly 'group-not-found'
    }
}

Describe 'the role pre-flight: the actions of the one table of calls' {

    It 'passes when the identity holds every action, and reads the permissions of the twin group and of the source server and of nothing else' {
        $scenario = Start-Scenario
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        (Get-Check -Answer $answer -Id 'role')[0].state | Should -BeExactly 'pass'
        $reads = @((Get-Calls -Net $scenario.Net -Method GET) | Where-Object { $_.Path -like '*/providers/Microsoft.Authorization/permissions' })
        $reads.Count | Should -Be 2
        $scopes = @($reads | ForEach-Object { ($_.Path -replace '/providers/Microsoft\.Authorization/permissions$', '').ToLowerInvariant() } | Sort-Object)
        $scopes | Should -Be @(@("/subscriptions/$script:Sub/resourceGroups/$script:TwinRg".ToLowerInvariant(), $script:SourceId.ToLowerInvariant()) | Sort-Object)
    }

    It 'is unavailable(role) with action-not-granted when the identity lacks <Action> at the <Scope> scope' -ForEach @(
        @{ Scope = 'source'; Action = 'Microsoft.DBforPostgreSQL/flexibleServers/read' }
        @{ Scope = 'twin'; Action = 'Microsoft.DBforPostgreSQL/flexibleServers/read' }
        @{ Scope = 'twin'; Action = 'Microsoft.DBforPostgreSQL/flexibleServers/write' }
        @{ Scope = 'twin'; Action = 'Microsoft.DBforPostgreSQL/flexibleServers/delete' }
        @{ Scope = 'twin'; Action = 'Microsoft.DBforPostgreSQL/flexibleServers/administrators/read' }
        @{ Scope = 'twin'; Action = 'Microsoft.DBforPostgreSQL/flexibleServers/administrators/write' }
        @{ Scope = 'twin'; Action = 'Microsoft.Network/virtualNetworks/read' }
        @{ Scope = 'twin'; Action = 'Microsoft.Network/virtualNetworks/subnets/join/action' }
        @{ Scope = 'twin'; Action = 'Microsoft.Network/privateDnsZones/read' }
        @{ Scope = 'twin'; Action = 'Microsoft.Network/privateDnsZones/write' }
        @{ Scope = 'twin'; Action = 'Microsoft.Network/privateDnsZones/delete' }
        @{ Scope = 'twin'; Action = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks/read' }
        @{ Scope = 'twin'; Action = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks/write' }
        @{ Scope = 'twin'; Action = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks/delete' }
        @{ Scope = 'twin'; Action = 'Microsoft.Resources/tags/read' }
    ) {
        $scenario = Start-Scenario
        $scenario.Net.Settings.Permissions[$Scope] = @{ actions = @('*'); notActions = @($Action) }
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        $check = @(Get-Check -Answer $answer -Id 'role')
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -BeExactly 'action-not-granted'
    }

    It 'does not ask for an action that no call needs: an identity without Microsoft.Sql/servers/write passes' {
        $scenario = Start-Scenario
        $scenario.Net.Settings.Permissions['twin'] = @{ actions = @('*'); notActions = @('Microsoft.Sql/servers/write') }
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        (Get-Check -Answer $answer -Id 'role')[0].state | Should -BeExactly 'pass'
    }

    It 'is unavailable(role) with probe-unavailable when the permissions of the source cannot be read' {
        $scenario = Start-Scenario
        $scenario.Net.Settings.Permissions['source'] = $null
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        $check = @(Get-Check -Answer $answer -Id 'role')
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -BeExactly 'probe-unavailable'
    }
}

Describe 'a source that is not VNet-integrated' {

    BeforeAll {
        $script:PublicScenario = Start-Scenario -SourceFixture 'synthetic-source-public.json'
        $script:PublicResult = Invoke-Provider -Scenario $script:PublicScenario
    }

    It 'is unavailable(target-vnet) with its sentence for a public-access source' {
        $check = @(Get-Check -Answer $script:PublicResult -Id 'target-vnet')
        $check.Count | Should -Be 1
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -BeExactly $script:PublicSourceSentence
    }

    It 'makes no restore call and no create call, and no firewall rule is read, written or deleted anywhere: the call log holds no write and no path with firewallRules' {
        @(Get-Write -Net $script:PublicScenario.Net).Count | Should -Be 0
        @($script:PublicScenario.Net.Mock.Calls | Where-Object { $_.Path -match '(?i)firewallRules' }).Count | Should -Be 0
        @($script:PublicScenario.Net.Mock.Calls | Where-Object { $_.Method -cne 'GET' -and $_.Method -cne 'POST' }).Count | Should -Be 0
        @($script:PublicScenario.Net.Mock.Calls | Where-Object { $_.Path -match 'Microsoft\.Network' }).Count | Should -Be 0
    }

    It 'returns a valid result with no recovery point, no timing and no ref, and no failure' {
        $script:PublicResult.recoveryPoint | Should -BeNullOrEmpty
        foreach ($name in 'requestedAt', 'jobStartedAt', 'jobCompletedAt', 'dataReadyAt') { $script:PublicResult.$name | Should -BeNullOrEmpty }
        @($script:PublicResult.restoredRefs).Count | Should -Be 0
        @($script:PublicResult.cleanupRefs).Count | Should -Be 0
        $script:PublicResult.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        [void](Assert-ResultValid -Result $script:PublicResult)
    }

    It 'holds no id, no host and no name in the sentence, and nothing that looks like a secret anywhere in the result' {
        $reason = (Get-Check -Answer $script:PublicResult -Id 'target-vnet')[0].reason
        $reason | Should -Not -Match '/subscriptions|[0-9a-f]{8}-[0-9a-f]{4}|psql-|rg-|\.com|\.azure\.|https?://'
        Assert-NoSecretInResult -Result $script:PublicResult
    }

    It 'treats a source network with no delegated subnet as public, whatever else it says: <Name>' -ForEach @(
        @{ Name = 'no network member'; Mutate = { param($Doc) $Doc['properties'].Remove('network') } }
        @{ Name = 'an empty network'; Mutate = { param($Doc) $Doc['properties']['network'] = @{} } }
        @{ Name = 'an empty delegated subnet'; Mutate = { param($Doc) $Doc['properties']['network']['delegatedSubnetResourceId'] = '' } }
        @{ Name = 'a null delegated subnet'; Mutate = { param($Doc) $Doc['properties']['network']['delegatedSubnetResourceId'] = $null } }
        @{ Name = 'public access enabled and no subnet'; Mutate = { param($Doc) $Doc['properties']['network'] = @{ publicNetworkAccess = 'Enabled' } } }
    ) {
        $scenario = Start-Scenario
        & $Mutate $scenario.Net.Store[$script:SourceId.ToLowerInvariant()]
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        $check = @(Get-Check -Answer $answer -Id 'target-vnet')
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -BeExactly $script:PublicSourceSentence
    }

    It 'does not treat a source with a delegated subnet as public' {
        $scenario = Start-Scenario
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        (Get-Check -Answer $answer -Id 'target-vnet')[0].state | Should -BeExactly 'pass'
    }
}

Describe 'the delegated subnet and the private DNS zone of the twin' {

    It 'passes the pre-flight, which only reads, and answers unavailable(target-vnet) in the real run when the twin network has no delegated subnet; it creates nothing' {
        $scenario = Start-Scenario -VnetFixture 'synthetic-twin-vnet-undelegated.json'
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        @($answer.checks | Where-Object { $_.state -ceq 'unavailable' }).Count | Should -Be 0
        $result = Invoke-Provider -Scenario $scenario
        $check = @(Get-Check -Answer $result -Id 'target-vnet')
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -Match 'delegated'
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
        $result.recoveryPoint | Should -BeNullOrEmpty
        @($result.cleanupRefs).Count | Should -Be 0
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        [void](Assert-ResultValid -Result $result)
    }

    It 'is unavailable(target-vnet) for several delegated subnets and no named one, and creates nothing; a named one is used and the first is not taken' {
        $several = Start-Scenario -VnetFixture 'synthetic-twin-vnet-two-delegated.json'
        $result = Invoke-Provider -Scenario $several
        $check = @(Get-Check -Answer $result -Id 'target-vnet')
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -Match 'several'
        @(Get-Write -Net $several.Net).Count | Should -Be 0
        $named = Start-Scenario -VnetFixture 'synthetic-twin-vnet-two-delegated.json' -Option @{ delegatedSubnetId = ($script:TwinVnet + '/subnets/snet-forge-pg-b') }
        [void](Invoke-Provider -Scenario $named)
        $puts = @(Get-ServerWrite -Net $named.Net -Method PUT)
        $puts.Count | Should -Be 1
        $puts[0].Body['properties']['network']['delegatedSubnetResourceId'] | Should -BeExactly ($script:TwinVnet + '/subnets/snet-forge-pg-b')
    }

    It 'is unavailable(target-vnet) for an options.delegatedSubnetId that is no delegated subnet of the twin network, and creates nothing: <Name>' -ForEach @(
        @{ Name = 'a subnet of the source network'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-prod-app/providers/Microsoft.Network/virtualNetworks/vnet-source-prod/subnets/snet-source-pg' }
        @{ Name = 'a subnet of the twin network that is not delegated'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Network/virtualNetworks/vnet-forge-twin/subnets/snet-forge-pe' }
        @{ Name = 'a subnet that does not exist'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-vtwin-dr-20261107-0a1b2c3d/providers/Microsoft.Network/virtualNetworks/vnet-forge-twin/subnets/snet-nope' }
    ) {
        $scenario = Start-Scenario -Option @{ delegatedSubnetId = $Id }
        $result = Invoke-Provider -Scenario $scenario
        $check = @(Get-Check -Answer $result -Id 'target-vnet')
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -Match 'options\.delegatedSubnetId'
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
    }

    It 'creates a tagged zone and its link when the twin group holds none, named from labels and never like a server, with the ref of the zone listed before the call that creates it' {
        $scenario = Start-Scenario
        $result = Invoke-Provider -Scenario $scenario
        $zonePuts = @(Get-Write -Net $scenario.Net -Method PUT -PathLike '*/privateDnsZones/*' | Where-Object { $_.Path -notmatch '/virtualNetworkLinks/' })
        $zonePuts.Count | Should -Be 1
        $zonePuts[0].Path | Should -Match ('/privateDnsZones/zone[0-9a-f]{{10}}\.private\.{0}$' -f [regex]::Escape($script:ZoneSuffix))
        $zonePuts[0].Body['tags']['drillId'] | Should -BeExactly $script:Run
        $zoneId = $zonePuts[0].Path
        $zonePuts[0].Refs | Should -Contain ('private-dns-zone {0}' -f $zoneId)
        $linkPuts = @(Get-Write -Net $scenario.Net -Method PUT -PathLike '*/virtualNetworkLinks/*')
        $linkPuts.Count | Should -Be 1
        $linkPuts[0].Path | Should -Match '/virtualNetworkLinks/link-[0-9a-f]{10}$'
        $linkPuts[0].Body['properties']['virtualNetwork']['id'] | Should -BeExactly $script:TwinVnet
        $linkPuts[0].Body['properties']['registrationEnabled'] | Should -BeFalse
        @($result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('postgres-server', 'private-dns-zone')
    }

    It 'reuses a zone of the twin group that is linked to the twin network, names it in the request and lists no ref for it' {
        $zoneName = 'foreign.private.' + $script:ZoneSuffix
        $zoneId = Get-DataRestoreTestId -Group $script:TwinRg -Type 'Microsoft.Network/privateDnsZones' -Name $zoneName
        $zone = @{ id = $zoneId; name = $zoneName; type = 'Microsoft.Network/privateDnsZones'; location = 'global'; tags = @{ owner = 'someone-else' }; properties = @{ provisioningState = 'Succeeded' } }
        $link = @{
            id         = ($zoneId + '/virtualNetworkLinks/link-existing')
            name       = 'link-existing'
            type       = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks'
            location   = 'global'
            properties = @{ virtualNetwork = @{ id = $script:TwinVnet }; registrationEnabled = $false; virtualNetworkLinkState = 'Completed'; provisioningState = 'Succeeded' }
        }
        $scenario = Start-Scenario -Resource @($zone, $link)
        $result = Invoke-Provider -Scenario $scenario
        @(Get-Write -Net $scenario.Net -PathLike '*/privateDnsZones*').Count | Should -Be 0
        $puts = @(Get-ServerWrite -Net $scenario.Net -Method PUT)
        $puts[0].Body['properties']['network']['privateDnsZoneArmResourceId'] | Should -BeExactly $zoneId
        @($result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('postgres-server')
    }
}

Describe 'a completed restore (synthetic: the authentication members and the administrator are unverified until a live validation)' {

    BeforeAll {
        $script:Spy = @{ Cleanup = [System.Collections.Generic.List[object]]::new(); Wait = [System.Collections.Generic.List[object]]::new() }
        $script:Asserted = [System.Collections.Generic.List[string]]::new()
        $cleanup = $script:Spy.Cleanup
        $waits = $script:Spy.Wait
        $asserted = $script:Asserted
        $realCleanup = Get-Command -Name Invoke-RestoreCleanup -CommandType Function
        $realAssert = Get-Command -Name Assert-DataRestoreWriteTarget -CommandType Function
        $realWait = Get-Command -Name Wait-DataRestoreResource -CommandType Function
        # A closure with its own param block, as the other mocks of this file are made: a closure is not run in the scope of the mocked command, so its parameters are not variables in it.
        Mock Invoke-RestoreCleanup ({ param($CleanupRefs, $Context, [switch]$Confirm) $cleanup.Add(@{ Refs = @($CleanupRefs | ForEach-Object { '{0} {1}' -f $_.kind, $_.resourceId }); ConfirmOff = ($PSBoundParameters.ContainsKey('Confirm') -and -not $Confirm) }); & $realCleanup -CleanupRefs $CleanupRefs -Context $Context -Confirm:$false }.GetNewClosure())
        Mock Assert-DataRestoreWriteTarget ({ param($Context, $ResourceId) $asserted.Add([string]$ResourceId); & $realAssert -Context $Context -ResourceId $ResourceId }.GetNewClosure())
        Mock Wait-DataRestoreResource ({ param($ResourceId, $ApiVersion, $ReadyWhen, $DeadlineUtc, $PollSeconds) $waits.Add(@{ ResourceId = $ResourceId; ApiVersion = $ApiVersion; PollSeconds = $PollSeconds; DeadlineUtc = $DeadlineUtc }); & $realWait -ResourceId $ResourceId -ApiVersion $ApiVersion -ReadyWhen $ReadyWhen -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds }.GetNewClosure())
        $script:Done = Start-Scenario -Setting @{ States = @('Creating', 'Creating', 'Ready') }
        $script:Before = [datetime]::UtcNow
        $script:DoneResult = Invoke-Provider -Scenario $script:Done
        $script:After = [datetime]::UtcNow
        $script:DoneNet = $script:Done.Net
        $script:ServerKey = $script:DoneNet.ServerId.ToLowerInvariant()
    }

    It 'completes with no failure, a pre-flight that passes in full and a valid result that holds no secret' {
        $script:DoneResult.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($script:DoneResult.preflight.checks | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'target-group', 'role', 'region', 'retention', 'target-vnet')
        @($script:DoneResult.preflight.checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
        $script:DoneResult.provider.id | Should -BeExactly 'postgres-flex-restore'
        $script:DoneResult.provider.kind | Should -BeExactly 'native'
        @($script:DoneResult.findings).Count | Should -Be 0
        [void](Assert-ResultValid -Result $script:DoneResult)
        Assert-NoSecretInResult -Result $script:DoneResult
    }

    It 'returns one restored ref of the kind postgres-server and the shape database, with no sourceVaultId and no restorePointId' {
        @($script:DoneResult.restoredRefs).Count | Should -Be 1
        $ref = $script:DoneResult.restoredRefs[0]
        @($ref.PSObject.Properties.Name | Sort-Object) | Should -Be @('kind', 'resourceId', 'shape')
        $ref.kind | Should -BeExactly 'postgres-server'
        $ref.shape | Should -BeExactly 'database'
        $ref.resourceId | Should -BeExactly $script:DoneNet.ServerId
    }

    It 'lists the cleanup refs in reverse order of creation, the server and then the zone that this run created, each recorded before the call that creates it and with no proof but the run-id tag' {
        @($script:DoneResult.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('postgres-server', 'private-dns-zone')
        foreach ($ref in @($script:DoneResult.cleanupRefs)) {
            @($ref.PSObject.Properties.Name) | Should -Be @('kind', 'resourceId', 'createdByRunId')
            $ref.createdByRunId | Should -BeExactly $script:Run
        }
        $serverRef = 'postgres-server {0}' -f $script:DoneNet.ServerId
        $zoneRef = 'private-dns-zone {0}' -f $script:DoneResult.cleanupRefs[1].resourceId
        $serverPut = @(Get-ServerWrite -Net $script:DoneNet -Method PUT)[0]
        $serverPut.Refs | Should -Contain $serverRef
        $serverPut.Refs | Should -Contain $zoneRef
        $zonePut = @(Get-Write -Net $script:DoneNet -Method PUT -PathLike '*/privateDnsZones/*' | Where-Object { $_.Path -notmatch 'virtualNetworkLinks' })[0]
        $zonePut.Refs | Should -Contain $zoneRef
        $zonePut.Refs | Should -Not -Contain $serverRef
    }

    It 'deletes nothing after a completed, verified, private restore: no DELETE, no call of the executor, and every ref stays for the end-of-drill cleanup' {
        @(Get-Write -Net $script:DoneNet -Method DELETE).Count | Should -Be 0
        $script:Spy.Cleanup.Count | Should -Be 0
        $script:DoneNet.Store.ContainsKey($script:ServerKey) | Should -BeTrue
    }

    It 'waits for the server through the shared wait, at its api-version, with the poll of the options and a deadline that is not after the one of the context' {
        $waits = @($script:Spy.Wait | Where-Object { $_.ResourceId -ceq $script:DoneNet.ServerId })
        $waits.Count | Should -BeGreaterThan 0
        $waits[0].ApiVersion | Should -BeExactly '2024-08-01'
        $waits[0].PollSeconds | Should -Be 0
        $waits[0].DeadlineUtc.ToUniversalTime() | Should -BeLessOrEqual $script:Done.Context.DeadlineUtc.ToUniversalTime()
        $waits[0].DeadlineUtc.ToUniversalTime() | Should -BeGreaterThan $script:Before
        $reads = @((Get-Calls -Net $script:DoneNet -Method GET) | Where-Object { $_.Path -ceq $script:DoneNet.ServerId })
        $reads.Count | Should -BeGreaterThan 3
    }

    It 'takes the start of the job from the system data of the server (platform), leaves the end to a clock of its own (forge-timer) and measures the readiness' {
        $document = $script:DoneNet.Store[$script:ServerKey]
        $created = [datetimeoffset]::Parse([string]$document['systemData']['createdAt'], $script:Invariant).UtcDateTime
        [datetimeoffset]::Parse($script:DoneResult.jobStartedAt, $script:Invariant).UtcDateTime | Should -Be $created
        $script:DoneResult.jobCompletedAt | Should -BeNullOrEmpty
        $requested = [datetimeoffset]::Parse($script:DoneResult.requestedAt, $script:Invariant).UtcDateTime
        $ready = [datetimeoffset]::Parse($script:DoneResult.dataReadyAt, $script:Invariant).UtcDateTime
        $ready | Should -BeGreaterOrEqual $requested
        $ready | Should -BeLessOrEqual $script:After
        foreach ($name in 'requestedAt', 'jobStartedAt', 'dataReadyAt') { $script:DoneResult.$name | Should -Match 'Z$' }
        $completed = @($script:DoneResult.measurements | Where-Object { $_.name -ceq 'restore.job.completed' })
        $duration = @($script:DoneResult.measurements | Where-Object { $_.name -ceq 'restore.job.duration' })
        $completed.Count | Should -Be 1
        $completed[0].unit | Should -BeExactly 'utc'
        $completed[0].source | Should -BeExactly 'forge-timer'
        $completed[0].value | Should -Match 'Z$'
        $duration.Count | Should -Be 1
        $duration[0].unit | Should -BeExactly 's'
        $duration[0].source | Should -BeExactly 'forge-timer'
        $duration[0].value | Should -BeGreaterOrEqual 0
    }

    It 'converts to the stage result of the stage-module framework with complete coverage and the requested restore point as restore.recoverypoint.created' {
        $converted = Assert-ResultValid -Result $script:DoneResult
        $converted.coverage.state | Should -BeExactly 'complete'
        $created = @($converted.measurements | Where-Object { $_.name -ceq 'restore.recoverypoint.created' })
        $created.Count | Should -Be 1
        [datetimeoffset]::Parse($created[0].value, $script:Invariant).UtcDateTime | Should -Be ([datetimeoffset]::Parse($script:DoneResult.recoveryPoint.createdAt, $script:Invariant).UtcDateTime)
        @($converted.measurements | Where-Object { $_.name -ceq 'restore.job.completed' }).Count | Should -Be 1
    }

    It 'switches password authentication off and Microsoft Entra authentication on with one PATCH of authConfig that holds no tenant id and no login that the run cannot read (unverified: the members come from the REST reference)' {
        $patches = @(Get-ServerWrite -Net $script:DoneNet -Method PATCH)
        $patches.Count | Should -Be 1
        @($patches[0].Body.Keys) | Should -Be @('properties')
        @($patches[0].Body['properties'].Keys) | Should -Be @('authConfig')
        $auth = $patches[0].Body['properties']['authConfig']
        $auth['activeDirectoryAuth'] | Should -BeExactly 'Enabled'
        $auth['passwordAuth'] | Should -BeExactly 'Disabled'
        @($auth.Keys | Sort-Object) | Should -Be @('activeDirectoryAuth', 'passwordAuth')
    }

    It 'makes the resolved principal the administrator with one PUT under the server, the object id in the path and nothing else known in the body (unverified: the members come from the REST reference)' {
        $admin = @(Get-Write -Net $script:DoneNet -Method PUT -PathLike '*/administrators/*')
        $admin.Count | Should -Be 1
        $admin[0].Path | Should -BeExactly ('{0}/administrators/{1}' -f $script:DoneNet.ServerId, $script:AdminOid)
        $admin[0].ApiVersion | Should -BeExactly '2024-08-01'
        @($admin[0].Body.Keys) | Should -Be @('properties')
        @($admin[0].Body['properties'].Keys).Count | Should -Be 0
    }

    It 're-reads the server after the writes: the authentication switch comes before the administrator, and a read of the server and of the administrator comes after it' {
        $patch = @(Get-ServerWrite -Net $script:DoneNet -Method PATCH)[0]
        $admin = @(Get-Write -Net $script:DoneNet -Method PUT -PathLike '*/administrators/*')[0]
        $patch.Index | Should -BeLessThan $admin.Index
        $after = @((Get-Calls -Net $script:DoneNet -Method GET) | Where-Object { $_.Index -gt $admin.Index })
        @($after | Where-Object { $_.Path -ceq $script:DoneNet.ServerId }).Count | Should -BeGreaterThan 0
        @($after | Where-Object { $_.Path -ceq ('{0}/administrators/{1}' -f $script:DoneNet.ServerId, $script:AdminOid) }).Count | Should -BeGreaterThan 0
        $document = $script:DoneNet.Store[$script:ServerKey]
        $document['properties']['authConfig']['passwordAuth'] | Should -BeExactly 'Disabled'
        $document['properties']['authConfig']['activeDirectoryAuth'] | Should -BeExactly 'Enabled'
    }

    It 'sends no password, no login and no key in any body of the call log: only passwordAuth names a password, and it says Disabled' {
        $bodies = @($script:DoneNet.Writes | Where-Object { $null -ne $_.Body })
        $bodies.Count | Should -BeGreaterThan 3
        foreach ($write in $bodies) {
            foreach ($name in @(Get-BodyMemberName -Node $write.Body)) {
                if ($name -ceq 'passwordAuth') { continue }
                $name | Should -Not -Match '(?i)password|login|secret|credential|token|\bkey\b'
            }
        }
    }

    It 'asks Assert-DataRestoreWriteTarget about the id of every server write before the write, and sends every write into the twin group (Assert-OnlyTwinWrites)' {
        $serverWrites = @($script:DoneNet.Writes | Where-Object { $_.Path -match '/flexibleServers/' })
        $serverWrites.Count | Should -Be 3
        foreach ($write in $serverWrites) {
            @($write.Asserted | Where-Object { [string]::Equals($_, $write.Path, [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -BeGreaterThan 0
        }
        { Assert-OnlyTwinWrites -Mock $script:DoneNet.Mock -Context $script:Done.Context } | Should -Not -Throw
        @($script:DoneNet.Mock.Calls | Where-Object { $_.Path -like "*$($script:SourceId)*" -and $_.Method -cne 'GET' }).Count | Should -Be 0
    }

    It 'calls no vault and no preview and no firewall rule: no Microsoft.DataProtection, no Microsoft.RecoveryServices, no firewallRules in any call' {
        $paths = @($script:DoneNet.Mock.Calls | ForEach-Object { $_.Path })
        @($paths | Where-Object { $_ -match '(?i)Microsoft\.DataProtection|Microsoft\.RecoveryServices|firewallRules|backupVaults|restorePoints' }).Count | Should -Be 0
        @($script:DoneNet.Mock.Calls | Where-Object { $_.ApiVersion -match 'preview' }).Count | Should -Be 0
    }

    It 'leaves the tags of the run on the server and makes no corrective write for them: the only PATCH is the authentication switch' {
        $document = $script:DoneNet.Store[$script:ServerKey]
        $document['tags']['drillId'] | Should -BeExactly $script:Run
        @(Get-ServerWrite -Net $script:DoneNet -Method PATCH | Where-Object { $_.Body.ContainsKey('tags') }).Count | Should -Be 0
    }
}

Describe 'the deadline and the poll of the restore' {

    BeforeAll {
        $script:Spy = @{ Cleanup = [System.Collections.Generic.List[object]]::new(); Wait = [System.Collections.Generic.List[object]]::new() }
        $waits = $script:Spy.Wait
        $realWait = Get-Command -Name Wait-DataRestoreResource -CommandType Function
        Mock Wait-DataRestoreResource ({ param($ResourceId, $ApiVersion, $ReadyWhen, $DeadlineUtc, $PollSeconds) $waits.Add(@{ ResourceId = $ResourceId; PollSeconds = $PollSeconds; DeadlineUtc = $DeadlineUtc }); & $realWait -ResourceId $ResourceId -ApiVersion $ApiVersion -ReadyWhen $ReadyWhen -DeadlineUtc $DeadlineUtc -PollSeconds $PollSeconds }.GetNewClosure())
    }

    BeforeEach { $script:Spy.Wait.Clear() }

    It 'polls every 30 seconds and stops at the earlier of the deadline of the context and 360 minutes when the options name neither' {
        $scenario = Start-Scenario -DropOption @('pollSeconds')
        [void](Invoke-Provider -Scenario $scenario)
        $wait = @($script:Spy.Wait | Where-Object { $_.ResourceId -ceq $scenario.Net.ServerId })[0]
        $wait.PollSeconds | Should -Be 30
        [math]::Abs(($wait.DeadlineUtc.ToUniversalTime() - $scenario.Context.DeadlineUtc.ToUniversalTime()).TotalSeconds) | Should -BeLessThan 5
    }

    It 'bounds the wait by options.timeoutMinutes when that is earlier than the deadline of the context' {
        $scenario = Start-Scenario -Option @{ timeoutMinutes = 5 }
        $start = [datetime]::UtcNow
        [void](Invoke-Provider -Scenario $scenario)
        $wait = @($script:Spy.Wait | Where-Object { $_.ResourceId -ceq $scenario.Net.ServerId })[0]
        $wait.DeadlineUtc.ToUniversalTime() | Should -BeGreaterThan $start.AddMinutes(4.5)
        $wait.DeadlineUtc.ToUniversalTime() | Should -BeLessThan $start.AddMinutes(6)
    }

    It 'bounds the wait by the deadline of the context when that is earlier than options.timeoutMinutes' {
        $deadline = [datetime]::UtcNow.AddMinutes(3)
        $scenario = Start-Scenario -Option @{ timeoutMinutes = 360 } -DeadlineUtc $deadline
        [void](Invoke-Provider -Scenario $scenario)
        $wait = @($script:Spy.Wait | Where-Object { $_.ResourceId -ceq $scenario.Net.ServerId })[0]
        [math]::Abs(($wait.DeadlineUtc.ToUniversalTime() - $deadline).TotalSeconds) | Should -BeLessThan 2
    }

    It 'stops 360 minutes after the start when the options name no timeout and the deadline of the context is later' {
        $scenario = Start-Scenario -DeadlineUtc ([datetime]::UtcNow.AddDays(2))
        $start = [datetime]::UtcNow
        [void](Invoke-Provider -Scenario $scenario)
        $wait = @($script:Spy.Wait | Where-Object { $_.ResourceId -ceq $scenario.Net.ServerId })[0]
        $wait.DeadlineUtc.ToUniversalTime() | Should -BeGreaterThan $start.AddMinutes(359)
        $wait.DeadlineUtc.ToUniversalTime() | Should -BeLessThan $start.AddMinutes(361)
    }
}

Describe 'a restore that cannot be completed fails closed: the finally removes what the call created, through the executor, and the result carries the failure' {

    BeforeEach {
        $script:Spy = @{ Cleanup = [System.Collections.Generic.List[object]]::new(); Wait = [System.Collections.Generic.List[object]]::new() }
        $script:Asserted = [System.Collections.Generic.List[string]]::new()
        $cleanup = $script:Spy.Cleanup
        $realCleanup = Get-Command -Name Invoke-RestoreCleanup -CommandType Function
        Mock Invoke-RestoreCleanup ({ param($CleanupRefs, $Context, [switch]$Confirm) $cleanup.Add(@{ Refs = @($CleanupRefs | ForEach-Object { '{0} {1}' -f $_.kind, $_.resourceId }); ConfirmOff = ($PSBoundParameters.ContainsKey('Confirm') -and -not $Confirm) }); & $realCleanup -CleanupRefs $CleanupRefs -Context $Context -Confirm:$false }.GetNewClosure())
    }

    It 'returns unavailable(<Reason>) for <Name>, and removes the server and the zone that it created' -ForEach @(
        @{ Name = 'a restored server that comes back with public access'; Setting = @{ Restored = 'public' }; Failures = @(); Reason = 'target-vnet'; Token = 'not-vnet-integrated'; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a restored server with no readable network'; Setting = @{ Restored = 'unreadable' }; Failures = @(); Reason = 'target-vnet'; Token = 'not-vnet-integrated'; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a restored server in the subnet of the source network'; Setting = @{ Restored = 'source-network' }; Failures = @(); Reason = 'target-vnet'; Token = 'subnet-outside-twin'; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a restored server in another subnet of the twin network than the one requested'; Setting = @{ Restored = 'twin-other-subnet' }; Failures = @(); Reason = 'target-vnet'; Token = 'subnet-mismatch'; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a restored server in the requested subnet of the twin that still has public access enabled'; Setting = @{ Restored = 'public-in-subnet' }; Failures = @(); Reason = 'target-vnet'; Token = 'public-access-not-disabled'; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a server whose authentication cannot be switched (the service ignores the write)'; Setting = @{ AuthApplied = $false }; Failures = @(); Reason = 'engine-error'; Token = ''; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a server that shows password authentication again after the administrator was written (the final read judges it)'; Setting = @{ AuthRevertAfterAdmin = $true }; Failures = @(); Reason = 'engine-error'; Token = ''; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a refused switch of authentication'; Setting = @{ PatchStatus = 400 }; Failures = @(); Reason = 'engine-error'; Token = ''; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a server that turns Microsoft Entra authentication on and keeps password authentication on'; Setting = @{ AuthKeep = 'password-on' }; Failures = @(); Reason = 'engine-error'; Token = ''; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a server that turns password authentication off and keeps Microsoft Entra authentication off'; Setting = @{ AuthKeep = 'entra-off' }; Failures = @(); Reason = 'engine-error'; Token = ''; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'an administrator that the service refuses'; Setting = @{ AdminPutStatus = 400 }; Failures = @(); Reason = 'customer-config'; Token = ''; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'an administrator write that fails with a service error'; Setting = @{ AdminPutStatus = 500 }; Failures = @(); Reason = 'engine-error'; Token = ''; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a read of the server that fails right after the restore request'; Setting = @{}; Failures = @(@{ Method = 'GET'; Pattern = 'flexibleservers/psql-[0-9a-f]{10}$'; Status = 500; Times = 1; AfterServer = $true }); Reason = 'engine-error'; Token = ''; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a read of the server that fails before the restore request, with only the zone created'; Setting = @{}; Failures = @(@{ Method = 'GET'; Pattern = 'flexibleservers/psql-[0-9a-f]{10}$'; Status = 500; Times = 1 }); Reason = 'engine-error'; Token = ''; Kinds = @('private-dns-zone'); Requested = $false }
        @{ Name = 'a server that is not ready before the deadline'; Setting = @{ States = @('Creating'); DeadlineAfterPut = 1.5 }; Failures = @(); Reason = 'timeout'; Token = ''; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a deadline of the context that passes during a call (the next call is refused before it is sent)'; Setting = @{ DeadlineAtAdminRead = $true }; Failures = @(); Reason = 'timeout'; Token = ''; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a server whose state is spelt in lower case (ready is not Ready)'; Setting = @{ States = @('ready'); DeadlineAfterPut = 1.5 }; Failures = @(); Reason = 'timeout'; Token = ''; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
        @{ Name = 'a server whose answer holds no state member at all'; Setting = @{ States = @('(absent)'); DeadlineAfterPut = 1.5 }; Failures = @(); Reason = 'timeout'; Token = ''; Kinds = @('postgres-server', 'private-dns-zone'); Requested = $true }
    ) {
        $scenario = Start-Scenario -Setting $Setting
        foreach ($rule in $Failures) { Add-FakeFailure -Net $scenario.Net @rule }
        $result = @(Invoke-Provider -Scenario $scenario)
        $result.Count | Should -Be 1
        $result = $result[0]
        $result.failure.reason | Should -BeExactly $Reason
        if ($Token.Length -gt 0) { $result.failure.detail | Should -Match ('\({0}\)' -f [regex]::Escape($Token)) }
        $result.failure.detail | Should -Not -Match '/subscriptions|psql-|rg-|\.com|[0-9a-f]{8}-[0-9a-f]{4}|https?://'
        $result.failure.detail.Length | Should -BeLessOrEqual 400
        @($result.restoredRefs).Count | Should -Be 0
        $result.jobCompletedAt | Should -BeNullOrEmpty
        $result.dataReadyAt | Should -BeNullOrEmpty
        if ($Requested) { $result.requestedAt | Should -Not -BeNullOrEmpty } else { $result.requestedAt | Should -BeNullOrEmpty }
        @($result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be $Kinds
        $script:Spy.Cleanup.Count | Should -Be 1
        $script:Spy.Cleanup[0].Refs | Should -Be @($result.cleanupRefs | ForEach-Object { '{0} {1}' -f $_.kind, $_.resourceId })
        $script:Spy.Cleanup[0].ConfirmOff | Should -BeTrue
        $scenario.Net.Store.ContainsKey($scenario.Net.ServerId.ToLowerInvariant()) | Should -BeFalse
        foreach ($ref in @($result.cleanupRefs)) { $scenario.Net.Store.ContainsKey($ref.resourceId.ToLowerInvariant()) | Should -BeFalse }
        @($result.findings).Count | Should -Be 0
        $converted = Assert-ResultValid -Result $result
        $converted.coverage.state | Should -BeExactly 'unavailable'
        $converted.coverage.reason | Should -BeExactly $Reason
        Assert-NoSecretInResult -Result $result
    }

    It 'names options.adminObjectId in the detail when the service refuses the administrator' {
        $scenario = Start-Scenario -Setting @{ AdminPutStatus = 400 }
        $result = Invoke-Provider -Scenario $scenario
        $result.failure.reason | Should -BeExactly 'customer-config'
        $result.failure.detail | Should -Match 'options\.adminObjectId'
    }

    It 'stops at a switch that the service ignores before it writes the administrator, and says so: no administrator is written on a server that still allows passwords' {
        $scenario = Start-Scenario -Setting @{ AuthApplied = $false }
        $result = Invoke-Provider -Scenario $scenario
        $result.failure.reason | Should -BeExactly 'engine-error'
        $result.failure.detail | Should -Match 'still allows password authentication'
        @(Get-Write -Net $scenario.Net -Method PUT -PathLike '*/administrators/*').Count | Should -Be 0
    }

    It 'judges the authentication again on the final read: a server that shows password authentication after the administrator was written is not left standing and is never returned as restored' {
        $scenario = Start-Scenario -Setting @{ AuthRevertAfterAdmin = $true }
        $result = Invoke-Provider -Scenario $scenario
        $result.failure.reason | Should -BeExactly 'engine-error'
        $result.failure.detail | Should -Match 'after the writes'
        @(Get-Write -Net $scenario.Net -Method PUT -PathLike '*/administrators/*').Count | Should -Be 1
        @($result.restoredRefs).Count | Should -Be 0
        $scenario.Net.Store.ContainsKey($scenario.Net.ServerId.ToLowerInvariant()) | Should -BeFalse
    }

    It 'stops at the first read that shows a server that is not private, before it writes anything else to it: only the one PUT, no PATCH of tags or of authentication and no administrator: <Name>' -ForEach @(
        @{ Name = 'public access and no subnet'; Setting = @{ Restored = 'public' }; Removed = $true }
        @{ Name = 'no readable network'; Setting = @{ Restored = 'unreadable' }; Removed = $true }
        @{ Name = 'a subnet of the source network'; Setting = @{ Restored = 'source-network' }; Removed = $true }
        @{ Name = 'another subnet of the twin network'; Setting = @{ Restored = 'twin-other-subnet' }; Removed = $true }
        @{ Name = 'the requested subnet with public access on'; Setting = @{ Restored = 'public-in-subnet' }; Removed = $true }
        @{ Name = 'public access and the tags of the source (no corrective tag write, and a server that is not proven the run''s stays)'; Setting = @{ Restored = 'public'; Tags = 'source' }; Removed = $false }
    ) {
        $scenario = Start-Scenario -Setting $Setting
        $result = Invoke-Provider -Scenario $scenario
        $result.failure.reason | Should -BeExactly 'target-vnet'
        @(Get-ServerWrite -Net $scenario.Net -Method PUT).Count | Should -Be 1
        @(Get-ServerWrite -Net $scenario.Net -Method PATCH).Count | Should -Be 0
        @(Get-Write -Net $scenario.Net -Method PUT -PathLike '*/administrators/*').Count | Should -Be 0
        $standing = $scenario.Net.Store.ContainsKey($scenario.Net.ServerId.ToLowerInvariant())
        @(Get-Write -Net $scenario.Net -Method DELETE -PathLike '*/flexibleServers/*').Count | Should -Be $(if ($Removed) { 1 } else { 0 })
        $standing | Should -Be (-not $Removed)
    }

    It 'judges privacy again on the final read-back: a server that was private when it became ready and is not any more after the writes is not left standing, and it was written to first: <Name>' -ForEach @(
        @{ Name = 'public access switched on in the requested subnet'; Revert = 'public-access'; Token = 'public-access-not-disabled' }
        @{ Name = 'another subnet of the twin network'; Revert = 'other-subnet'; Token = 'subnet-mismatch' }
        @{ Name = 'no delegated subnet any more'; Revert = 'no-subnet'; Token = 'not-vnet-integrated' }
    ) {
        $scenario = Start-Scenario -Setting @{ PrivacyRevertAfterAdmin = $Revert }
        $result = Invoke-Provider -Scenario $scenario
        $result.failure.reason | Should -BeExactly 'target-vnet'
        $result.failure.detail | Should -Match ('\({0}\)' -f [regex]::Escape($Token))
        @(Get-ServerWrite -Net $scenario.Net -Method PATCH).Count | Should -Be 1
        @(Get-Write -Net $scenario.Net -Method PUT -PathLike '*/administrators/*').Count | Should -Be 1
        @($result.restoredRefs).Count | Should -Be 0
        @(Get-Write -Net $scenario.Net -Method DELETE -PathLike '*/flexibleServers/*').Count | Should -Be 1
        $scenario.Net.Store.ContainsKey($scenario.Net.ServerId.ToLowerInvariant()) | Should -BeFalse
    }

    It 'gives skipped for every ref on a second pass over what the finally removed' {
        $scenario = Start-Scenario -Setting @{ Restored = 'public' }
        $result = Invoke-Provider -Scenario $scenario
        $second = Invoke-Cleanup -Ref @($result.cleanupRefs) -Context $scenario.Context
        @($second.skipped).Count | Should -Be 2
        @($second.removed).Count | Should -Be 0
        @($second.failed).Count | Should -Be 0
    }

    It 'reports every ref as a recovery finding with the reason cleanup-error when the executor itself throws, and still returns one valid result' {
        Mock Invoke-RestoreCleanup { throw 'the executor failed' }
        $scenario = Start-Scenario -Setting @{ Restored = 'public' }
        $result = @(Invoke-Provider -Scenario $scenario)
        $result.Count | Should -Be 1
        $result = $result[0]
        $result.failure.reason | Should -BeExactly 'target-vnet'
        @($result.findings).Count | Should -Be 2
        foreach ($finding in @($result.findings)) {
            $finding.category | Should -BeExactly 'recovery'
            $finding.severity | Should -BeExactly 'high'
            $finding.title | Should -Match '\(cleanup-error\)'
        }
        @($result.findings | ForEach-Object { $_.resourceRef }) | Should -Be @($result.cleanupRefs | ForEach-Object { $_.resourceId })
        [void](Assert-ResultValid -Result $result)
    }

    It 'quotes only a short service code of identifier characters in the detail of a failed call: <Name>' -ForEach @(
        @{ Name = 'a code of identifier characters'; Code = 'InvalidParameterValue'; Said = 'InvalidParameterValue' }
        @{ Name = 'a code of exactly 64 characters'; Code = ('a' * 64); Said = ('a' * 64) }
        @{ Name = 'a code of 65 characters'; Code = ('a' * 65); Said = 'none' }
    ) {
        $scenario = Start-Scenario
        Add-FakeFailure -Net $scenario.Net -Method PATCH -Pattern 'flexibleservers/psql-[0-9a-f]{10}$' -Status 500 -Code $Code -Times 1
        $result = Invoke-Provider -Scenario $scenario
        $result.failure.reason | Should -BeExactly 'engine-error'
        $result.failure.detail | Should -Match ('status 500 and the service code {0}\.$' -f [regex]::Escape($Said))
    }

    It 'makes one corrective PATCH that replaces the tags when the restored server comes back with the tags of the source, and completes' {
        $scenario = Start-Scenario -Setting @{ Tags = 'source' }
        $result = Invoke-Provider -Scenario $scenario
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        $patches = @(Get-ServerWrite -Net $scenario.Net -Method PATCH)
        $tagPatches = @($patches | Where-Object { $_.Body.ContainsKey('tags') })
        $tagPatches.Count | Should -Be 1
        @($tagPatches[0].Body.Keys) | Should -Be @('tags')
        $tagPatches[0].Body['tags']['drillId'] | Should -BeExactly $script:Run
        $final = $scenario.Net.Store[$scenario.Net.ServerId.ToLowerInvariant()]
        $final['tags']['drillId'] | Should -BeExactly $script:Run
        $final['tags']['forge-drill-id'] | Should -BeExactly $script:Run
        $final['tags'].ContainsKey('env') | Should -BeFalse
        $authPatch = @($patches | Where-Object { -not $_.Body.ContainsKey('tags') })[0]
        $tagPatches[0].Index | Should -BeLessThan $authPatch.Index
    }

    It 'fails closed when the tags are still those of the source after the corrective write: the server that Forge cannot prove is left, reported by a recovery finding, and the zone is removed' {
        $scenario = Start-Scenario -Setting @{ Tags = 'source'; TagPatchApplied = $false }
        $result = Invoke-Provider -Scenario $scenario
        $result.failure.reason | Should -BeExactly 'engine-error'
        @(Get-ServerWrite -Net $scenario.Net -Method PATCH | Where-Object { $_.Body.ContainsKey('tags') }).Count | Should -Be 1
        $result.failure.detail | Should -Match 'after one corrective write'
        @(Get-ServerWrite -Net $scenario.Net -Method PATCH | Where-Object { -not $_.Body.ContainsKey('tags') }).Count | Should -Be 0
        @(Get-Write -Net $scenario.Net -Method PUT -PathLike '*/administrators/*').Count | Should -Be 0
        @($result.findings).Count | Should -Be 1
        $result.findings[0].category | Should -BeExactly 'recovery'
        $result.findings[0].severity | Should -BeExactly 'high'
        $result.findings[0].resourceRef | Should -BeExactly $scenario.Net.ServerId
        $result.findings[0].id | Should -Match '^postgres-flex-restore-leftover-[0-9]+$'
        $scenario.Net.Store.ContainsKey($scenario.Net.ServerId.ToLowerInvariant()) | Should -BeTrue
        @(Get-Write -Net $scenario.Net -Method DELETE -PathLike '*/flexibleServers/*').Count | Should -Be 0
        @($result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Be @('postgres-server', 'private-dns-zone')
        $zoneId = $result.cleanupRefs[1].resourceId
        $scenario.Net.Store.ContainsKey($zoneId.ToLowerInvariant()) | Should -BeFalse
        [void](Assert-ResultValid -Result $result)
    }
}

Describe 'the same run, the guard, -WhatIf and the pre-flight in the real run' {

    BeforeEach {
        $script:Spy = @{ Cleanup = [System.Collections.Generic.List[object]]::new(); Network = [System.Collections.Generic.List[object]]::new() }
        $script:Asserted = [System.Collections.Generic.List[string]]::new()
        $cleanup = $script:Spy.Cleanup
        $network = $script:Spy.Network
        $realCleanup = Get-Command -Name Invoke-RestoreCleanup -CommandType Function
        $realNetwork = Get-Command -Name New-DataRestoreFlexibleNetwork -CommandType Function
        Mock Invoke-RestoreCleanup ({ param($CleanupRefs, $Context, [switch]$Confirm) $cleanup.Add(@{ Refs = @($CleanupRefs | ForEach-Object { '{0} {1}' -f $_.kind, $_.resourceId }); ConfirmOff = ($PSBoundParameters.ContainsKey('Confirm') -and -not $Confirm) }); & $realCleanup -CleanupRefs $CleanupRefs -Context $Context -Confirm:$false }.GetNewClosure())
        Mock New-DataRestoreFlexibleNetwork ({ param($Context, $Kind, $Options, [switch]$WhatIf) $network.Add(@{ Kind = $Kind; WhatIf = [bool]$WhatIf }); & $realNetwork -Context $Context -Kind $Kind -Options $Options -WhatIf:$WhatIf }.GetNewClosure())
    }

    It 'adopts the server that this run created: a second call writes nothing, makes no second server and returns the same refs' {
        $scenario = Start-Scenario
        $first = Invoke-Provider -Scenario $scenario
        $writesAfterFirst = $scenario.Net.Writes.Count
        $second = Invoke-Provider -Scenario $scenario
        $scenario.Net.Writes.Count | Should -Be $writesAfterFirst
        @(Get-ServerWrite -Net $scenario.Net -Method PUT).Count | Should -Be 1
        @(Get-Write -Net $scenario.Net -Method PUT -PathLike '*/privateDnsZones/*').Count | Should -Be 2
        $second.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($second.cleanupRefs | ForEach-Object { '{0} {1}' -f $_.kind, $_.resourceId }) | Should -Be @($first.cleanupRefs | ForEach-Object { '{0} {1}' -f $_.kind, $_.resourceId })
        @($second.restoredRefs | ForEach-Object { $_.resourceId }) | Should -Be @($first.restoredRefs | ForEach-Object { $_.resourceId })
        @($scenario.Context.Restore.CleanupRefs).Count | Should -Be 2
        $script:Spy.Cleanup.Count | Should -Be 0
    }

    It 'adopts the server of an earlier call of the same run in a context that holds no ref yet, and records the refs again so that the cleanup of the driver finds them' {
        $scenario = Start-Scenario
        $first = Invoke-Provider -Scenario $scenario
        $writesAfterFirst = $scenario.Net.Writes.Count
        $fresh = New-Context -Option $scenario.Options
        @($fresh.Restore.CleanupRefs).Count | Should -Be 0
        $second = Invoke-Provider -Scenario ([pscustomobject]@{ Context = $fresh; Options = $scenario.Options; Net = $scenario.Net })
        $scenario.Net.Writes.Count | Should -Be $writesAfterFirst
        $second.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($fresh.Restore.CleanupRefs | ForEach-Object { $_.kind } | Sort-Object) | Should -Be @('postgres-server', 'private-dns-zone')
        @($second.cleanupRefs | ForEach-Object { '{0} {1}' -f $_.kind, $_.resourceId }) | Should -Be @($first.cleanupRefs | ForEach-Object { '{0} {1}' -f $_.kind, $_.resourceId })
    }

    It 'does not adopt a server of the name of this run that this run did not create: it fails closed and removes nothing it did not create' {
        $scenario = Start-Scenario
        $id = $scenario.Net.ServerId
        Add-FakeServer -Net $scenario.Net -Id $id -Tag @{ drillId = $script:OtherRun }
        $result = Invoke-Provider -Scenario $scenario
        $result.failure.reason | Should -BeExactly 'engine-error'
        @(Get-ServerWrite -Net $scenario.Net -Method PUT).Count | Should -Be 0
        @(Get-Write -Net $scenario.Net -Method DELETE -PathLike '*/flexibleServers/*').Count | Should -Be 0
        $scenario.Net.Store.ContainsKey($id.ToLowerInvariant()) | Should -BeTrue
        @($result.cleanupRefs | ForEach-Object { $_.kind }) | Should -Not -Contain 'postgres-server'
    }

    It 'hands over and removes only the refs of this run: a ref of another run in the list of the context is neither returned nor removed' {
        $scenario = Start-Scenario -Setting @{ Restored = 'public' }
        $foreignId = Get-ServerId -RunId $script:OtherRun -Group $script:TwinRg
        Add-FakeServer -Net $scenario.Net -Id $foreignId -Tag (Get-ForgeRunTag -RunId $script:OtherRun -TtlMinutes 480)
        $scenario.Context.Restore.CleanupRefs = @(@($scenario.Context.Restore.CleanupRefs) + @(New-Ref -Id $foreignId -RunId $script:OtherRun))
        $result = Invoke-Provider -Scenario $scenario
        $result.failure.reason | Should -BeExactly 'target-vnet'
        @($result.cleanupRefs | ForEach-Object { $_.resourceId }) | Should -Not -Contain $foreignId
        @($result.findings).Count | Should -Be 0
        $scenario.Net.Store.ContainsKey($foreignId.ToLowerInvariant()) | Should -BeTrue
    }

    It 'stops before any call when the twin group is the source CELL group (Assert-NotSourceCellRg first)' {
        $scenario = Start-Scenario
        $scenario.Context.TwinRg = $scenario.Context.SourceCellRg
        $failure = Get-Failure { Invoke-Provider -Scenario $scenario }
        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception.Message | Should -Match 'SAFETY GUARD'
        $scenario.Net.Mock.Calls.Count | Should -Be 0
        $script:Spy.Cleanup.Count | Should -Be 0
    }

    It 'makes no write under -WhatIf, returns a valid result with the checks and the planned calls as advisory findings, and no ref' {
        $scenario = Start-Scenario
        $result = Invoke-Provider -Scenario $scenario -WhatIf
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
        @($scenario.Net.Mock.Calls | Where-Object { $_.Method -cne 'GET' -and $_.Path -notmatch 'ResourceGraph' }).Count | Should -Be 0
        @($result.preflight.checks | Where-Object { $_.state -cne 'pass' }).Count | Should -Be 0
        @($result.restoredRefs).Count | Should -Be 0
        @($result.cleanupRefs).Count | Should -Be 0
        $result.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($result.findings).Count | Should -BeGreaterThan 0
        foreach ($finding in @($result.findings)) {
            $finding.category | Should -BeExactly 'advisory'
            $finding.severity | Should -BeExactly 'info'
            $finding.title | Should -Not -Match '/subscriptions|psql-|rg-|[0-9a-f]{8}-[0-9a-f]{4}'
        }
        $script:Spy.Cleanup.Count | Should -Be 0
        [void](Assert-ResultValid -Result $result)
    }

    It 'does not call the network function in the pre-flight and writes nothing there; the real run calls it once, without -WhatIf' {
        $scenario = Start-Scenario
        [void](Invoke-Provider -Scenario $scenario -Preflight)
        $script:Spy.Network.Count | Should -Be 0
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
        [void](Invoke-Provider -Scenario $scenario)
        $script:Spy.Network.Count | Should -Be 1
        $script:Spy.Network[0].Kind | Should -BeExactly 'postgres-server'
        $script:Spy.Network[0].WhatIf | Should -BeFalse
    }

    It 'returns the same answer as the pre-flight in the real run when a check is unavailable, and creates nothing' {
        $scenario = Start-Scenario -Region 'eastus'
        $answer = Invoke-Provider -Scenario $scenario -Preflight
        $result = Invoke-Provider -Scenario $scenario
        @($result.preflight.checks | ForEach-Object { '{0}:{1}' -f $_.id, $_.state }) | Should -Be @($answer.checks | ForEach-Object { '{0}:{1}' -f $_.id, $_.state })
        $script:Spy.Network.Count | Should -Be 0
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
    }
}

Describe 'the provider through the framework of the stage-module framework (Invoke-RestoreProvider)' {

    BeforeAll {
        $script:Plan = [pscustomobject]@{ chosen = 'postgres-flex-restore'; chosenKind = 'native'; skipped = @() }
    }

    It 'runs the pre-flight and then the provider once, adds the resolution, and returns one restore-provider-result result that converts to a complete stage result' {
        $scenario = Start-Scenario
        $result = Invoke-RestoreProvider -Plan $script:Plan -Context $scenario.Context -ProviderRoot $script:RestoreFolder
        $result.resolution.chosen | Should -BeExactly 'postgres-flex-restore'
        $result.provider.id | Should -BeExactly 'postgres-flex-restore'
        @(Get-ServerWrite -Net $scenario.Net -Method PUT).Count | Should -Be 1
        $converted = Assert-ResultValid -Result $result
        $converted.coverage.state | Should -BeExactly 'complete'
        $converted.module.id | Should -BeExactly 'postgres-flex-restore'
        Assert-NoSecretInResult -Result $converted
        $scenario.Net.Mock.Violations.Count | Should -Be 0
    }

    It 'stops at an unavailable pre-flight without running the provider for real: the partial result lists the check and no write was made' {
        $scenario = Start-Scenario -SourceFixture 'synthetic-source-public.json'
        $result = Invoke-RestoreProvider -Plan $script:Plan -Context $scenario.Context -ProviderRoot $script:RestoreFolder
        $check = @(Get-Check -Answer $result -Id 'target-vnet')
        $check[0].state | Should -BeExactly 'unavailable'
        $check[0].reason | Should -BeExactly $script:PublicSourceSentence
        @(Get-Write -Net $scenario.Net).Count | Should -Be 0
        $converted = Assert-ResultValid -Result $result
        $converted.coverage.state | Should -BeExactly 'unavailable'
        $converted.coverage.reason | Should -BeExactly 'target-vnet'
    }

    It 'raises RestoreProviderError with the reason and the refs of a restore that failed closed, and the refs are already removed' {
        $scenario = Start-Scenario -Setting @{ Restored = 'public' }
        $failure = Get-Failure { Invoke-RestoreProvider -Plan $script:Plan -Context $scenario.Context -ProviderRoot $script:RestoreFolder }
        $failure.FullyQualifiedErrorId | Should -Match 'RestoreProviderError'
        $failure.Exception.Reason | Should -BeExactly 'target-vnet'
        $failure.Exception.Result.failure.reason | Should -BeExactly 'target-vnet'
        $scenario.Net.Store.ContainsKey($scenario.Net.ServerId.ToLowerInvariant()) | Should -BeFalse
        @(Get-Write -Net $scenario.Net -Method DELETE -PathLike '*/flexibleServers/*').Count | Should -Be 1
    }
}

Describe 'the provider script postgres-flex-restore.ps1 (static rules)' {

    BeforeAll {
        $tokens = $null
        $errors = $null
        $script:ProviderAst = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$tokens, [ref]$errors)
        $script:ProviderErrors = @($errors)
        $script:ProviderText = [System.IO.File]::ReadAllText($script:ProviderPath)
        $script:ProviderCommands = @($script:ProviderAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $script:EnclosingFunction = {
            param($Node)
            $parent = $Node.Parent
            while ($null -ne $parent) {
                if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $parent }
                $parent = $parent.Parent
            }
            $null
        }
    }

    It 'parses and declares the parameters Context (mandatory), Options and Preflight, with SupportsShouldProcess' {
        $script:ProviderErrors.Count | Should -Be 0
        $block = $script:ProviderAst.ParamBlock
        $block | Should -Not -BeNullOrEmpty
        @($block.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) | Should -Be @('Context', 'Options', 'Preflight')
        $binding = @($block.Attributes | Where-Object { $_.TypeName.Name -eq 'CmdletBinding' })
        $binding.Count | Should -Be 1
        @($binding[0].NamedArguments | ForEach-Object { $_.ArgumentName }) | Should -Contain 'SupportsShouldProcess'
        @($block.Parameters[0].Attributes | Where-Object { $_.TypeName.Name -eq 'Parameter' } | ForEach-Object { $_.NamedArguments.ArgumentName }) | Should -Contain 'Mandatory'
    }

    It 'sets strict mode and stops on error before anything else, and calls Assert-NotSourceCellRg first of all that it does' {
        $script:ProviderText | Should -Match '(?m)^Set-StrictMode -Version Latest\r?$'
        $script:ProviderText | Should -Match '(?m)^\$ErrorActionPreference = ''Stop''\r?$'
        $top = @($script:ProviderCommands | Where-Object { $null -eq (& $script:EnclosingFunction $_) } | Where-Object { $_.GetCommandName() -cnotin @('Set-StrictMode', 'Import-Module', 'Join-Path') })
        $top.Count | Should -BeGreaterThan 3
        $top[0].GetCommandName() | Should -BeExactly 'Assert-NotSourceCellRg'
    }

    It 'calls Invoke-RestoreCleanup once and only inside a finally block, and holds no DELETE in any letter case and no Remove- command' {
        $calls = @($script:ProviderCommands | Where-Object { $_.GetCommandName() -ceq 'Invoke-RestoreCleanup' })
        $calls.Count | Should -Be 1
        $inFinally = $false
        $node = $calls[0].Parent
        while ($null -ne $node) {
            if ($node.Parent -is [System.Management.Automation.Language.TryStatementAst] -and $null -ne $node.Parent.Finally -and [object]::ReferenceEquals($node.Parent.Finally, $node)) { $inFinally = $true }
            $node = $node.Parent
        }
        $inFinally | Should -BeTrue
        @($script:ProviderAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and [string]::Equals($n.Value, 'DELETE', [System.StringComparison]::OrdinalIgnoreCase) }, $true)).Count | Should -Be 0
        @($script:ProviderCommands | Where-Object { [string]$_.GetCommandName() -match '(?i)^(Remove-|Invoke-CleanupDelete$|Invoke-DataRestoreArmDelete$)' }).Count | Should -Be 0
    }

    It 'passes -Confirm:$false to the executor: a rollback is not a thing to confirm, and its handlers call a high-impact wrapper' {
        $call = @($script:ProviderCommands | Where-Object { $_.GetCommandName() -ceq 'Invoke-RestoreCleanup' })[0]
        $call.Extent.Text | Should -Match '-Confirm:\$false'
    }

    It 'sends a write only through Invoke-PostgresWrite, which asserts the write target first and allows PUT and PATCH only; every other call of Invoke-ScanAzRest is a GET' {
        $scan = @($script:ProviderCommands | Where-Object { $_.GetCommandName() -ceq 'Invoke-ScanAzRest' })
        $scan.Count | Should -BeGreaterOrEqual 2
        $writers = 0
        foreach ($call in $scan) {
            $elements = @($call.CommandElements)
            $methodAt = -1
            for ($index = 0; $index -lt $elements.Count; $index++) {
                if ($elements[$index] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$index].ParameterName -ieq 'Method') { $methodAt = $index + 1 }
            }
            if ($methodAt -lt 0) { continue }
            $argument = $elements[$methodAt]
            if ($argument -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $argument -is [System.Management.Automation.Language.ConstantExpressionAst]) {
                $argument.Value | Should -BeExactly 'GET'
                continue
            }
            $argument.Extent.Text | Should -BeExactly '$Method'
            $function = & $script:EnclosingFunction $call
            $function.Name | Should -BeExactly 'Invoke-PostgresWrite'
            $writers++
        }
        $writers | Should -Be 1
        $writer = @($script:ProviderAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -ceq 'Invoke-PostgresWrite' }, $true))[0]
        $inner = @($writer.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $inner[0].GetCommandName() | Should -BeExactly 'Assert-DataRestoreWriteTarget'
        $methodParameter = @($writer.Body.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'Method' })[0]
        $validate = @($methodParameter.Attributes | Where-Object { $_.TypeName.Name -eq 'ValidateSet' })[0]
        @($validate.PositionalArguments | ForEach-Object { $_.Value }) | Should -Be @('PUT', 'PATCH')
    }

    It 'holds no api-version literal, no vault, no firewall rule, no preview, and not the spelling of MySQL for the zone; it spells the zone member privateDnsZoneArmResourceId' {
        $script:ProviderText | Should -Not -Match '[0-9]{4}-[0-9]{2}-[0-9]{2}'
        $script:ProviderText | Should -Not -Match '(?i)Microsoft\.DataProtection|Microsoft\.RecoveryServices|firewallRules|backupVaults|-preview'
        $script:ProviderText | Should -Not -Match 'privateDnsZoneResourceId'
        $script:ProviderText | Should -Match 'privateDnsZoneArmResourceId'
        $script:ProviderText | Should -Not -Match 'sourceVaultId|restorePointId'
    }

    It 'takes the tags from Get-ForgeRunTag with the run id and the TTL of the context and with no -Now' {
        $calls = @($script:ProviderCommands | Where-Object { $_.GetCommandName() -ceq 'Get-ForgeRunTag' })
        $calls.Count | Should -BeGreaterThan 0
        foreach ($call in $calls) {
            $names = @($call.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
            $names | Should -Contain 'RunId'
            $names | Should -Contain 'TtlMinutes'
            $names | Should -Not -Contain 'Now'
            $call.Extent.Text | Should -Match 'Extension\.TtlMinutes'
        }
    }

    It 'adds the ref of the server only through Add-RestoreCleanupRef, and with no proof (the run-id tag is the proof)' {
        $calls = @($script:ProviderCommands | Where-Object { $_.GetCommandName() -ceq 'Add-RestoreCleanupRef' })
        $calls.Count | Should -Be 1
        $names = @($calls[0].CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName })
        $names | Should -Not -Contain 'Proof'
    }

    It 'names the Azure action of every call in one constant block and nowhere else' {
        $actions = @($script:ProviderAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $n.Value -cmatch '^Microsoft\.[A-Za-z]+(/[A-Za-z]+)+/(read|write|delete|action)$' }, $true))
        $actions.Count | Should -BeGreaterThan 10
        $holders = @($actions | ForEach-Object {
                $node = $_
                while ($null -ne $node.Parent -and -not [object]::ReferenceEquals($node.Parent, $script:ProviderAst.EndBlock)) { $node = $node.Parent }
                $node.Extent.StartLineNumber
            } | Sort-Object -Unique)
        $holders.Count | Should -Be 1
    }

    It 'holds no Write-Host, no empty catch block and no -ErrorAction SilentlyContinue, and only ASCII' {
        @($script:ProviderCommands | Where-Object { $_.GetCommandName() -ceq 'Write-Host' }).Count | Should -Be 0
        @($script:ProviderAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CatchClauseAst] -and @($n.Body.Statements).Count -eq 0 }, $true)).Count | Should -Be 0
        $script:ProviderText | Should -Not -Match 'SilentlyContinue'
        $script:ProviderText | Should -Not -Match '[^\x00-\x7F]'
    }

    It 'imports every lib it calls by a path from its own folder, without -Force and without -Global' {
        $imports = @($script:ProviderCommands | Where-Object { $_.GetCommandName() -ceq 'Import-Module' })
        $imports.Count | Should -BeGreaterThan 0
        foreach ($import in $imports) {
            $import.Extent.Text | Should -Match 'PSScriptRoot'
            $import.Extent.Text | Should -Not -Match '-Force|-Global'
        }
        $script:ProviderText | Should -Match 'DataServiceRestore\.Common'
        $script:ProviderText | Should -Match 'RestorePreflight'
    }
}

Describe 'the descriptor postgres-flex-restore.json (the stage-descriptor contract)' {

    BeforeAll {
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -AsHashtable
        $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
        $registry = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'))) -AsHashtable
        $script:RegisteredReason = @($registry['unavailableReasons'] | ForEach-Object { if ($_ -is [string]) { $_ } else { $_['id'] } })
        $tokens = $null
        $errors = $null
        $script:DescriptorProviderAst = [System.Management.Automation.Language.Parser]::ParseFile($script:ProviderPath, [ref]$tokens, [ref]$errors)
        $script:DescriptorProviderText = [System.IO.File]::ReadAllText($script:ProviderPath)
        $script:CellDefault = @{
            'validation-twin'          = @{ enabled = $true; mode = 'gate'; required = $false }
            'recovery-twin-ephemeral'  = @{ enabled = $true; mode = 'gate'; required = $false }
            'recovery-twin-persistent' = @{ enabled = $false; mode = 'advisory'; required = $false }
            'forensic'                 = @{ enabled = $true; mode = 'gate'; required = $false }
            'analytics'                = @{ enabled = $false; mode = 'advisory'; required = $false }
        }
    }

    It 'is valid against the stage-descriptor schema of the stage module descriptor' {
        Test-Json -Json $script:DescriptorText -SchemaFile $script:SchemaPath | Should -BeTrue
    }

    It 'names the module as the descriptor skeleton says' {
        $d = $script:Descriptor
        $d['id'] | Should -BeExactly 'postgres-flex-restore'
        $d['group'] | Should -BeExactly 'data-service-restore'
        $d['stage'] | Should -BeExactly 'restore'
        $d['class'] | Should -BeExactly 'restore-provider'
        $d['maturity'] | Should -BeExactly 'ga'
        $d['tier'] | Should -BeExactly 'P2'
        $d['native'] | Should -BeTrue
        $d['status'] | Should -BeExactly 'in-development'
        $d['verdictSource'] | Should -BeExactly 'control-plane'
        $d['weight'] | Should -Be 0
        @($d['appliesTo']) | Should -Be @('database')
        @($d['egress']).Count | Should -Be 0
        @($d['retires']).Count | Should -Be 0
        $d.ContainsKey('parity') | Should -BeFalse
        $d['implementation']['script'] | Should -BeExactly 'postgres-flex-restore.ps1'
        Test-Path -LiteralPath (Join-Path $script:RestoreFolder $d['implementation']['script']) -PathType Leaf | Should -BeTrue
    }

    It 'lists exactly the four documentation surfaces S01, S05, S06 and S12, and no sentence' {
        @($script:Descriptor['docs']) | Should -Be @('S01', 'S05', 'S06', 'S12')
    }

    It 'says in the retention prerequisite why no vault is used, in its sentence' {
        $retention = @($script:Descriptor['prerequisites'] | Where-Object { $_['id'] -ceq 'retention' })
        $retention.Count | Should -Be 1
        $retention[0]['description'] | Should -BeLike "*Restore points come from the server's own point-in-time backups; the Azure Backup vaulted solutions for PostgreSQL are not used*"
    }

    It 'ends the displayName with the qualifier (point in time only): the whole name at most 60 characters and the base name at most 39' {
        $name = [string]$script:Descriptor['displayName']
        $name | Should -BeLike '* (point in time only)'
        $name.Length | Should -BeLessOrEqual 60
        $name.Substring(0, $name.Length - ' (point in time only)'.Length).Length | Should -BeLessOrEqual 39
        $name | Should -Match '^[A-Za-z]'
    }

    It 'lists the prerequisites role, region, target-group, target-vnet and retention, with their kinds, each described' {
        $byId = @{}
        foreach ($item in @($script:Descriptor['prerequisites'])) { $byId[[string]$item['id']] = $item }
        @($script:Descriptor['prerequisites'] | ForEach-Object { $_['id'] }) | Should -Be @('backup-provider', 'role', 'region', 'target-group', 'target-vnet', 'retention')
        $byId['role']['kind'] | Should -BeExactly 'rbac'
        $byId['region']['kind'] | Should -BeExactly 'region'
        $byId['target-group']['kind'] | Should -BeExactly 'customer-config'
        $byId['target-vnet']['kind'] | Should -BeExactly 'network'
        $byId['retention']['kind'] | Should -BeExactly 'customer-config'
        foreach ($item in @($script:Descriptor['prerequisites'])) { ([string]$item['description']).Length | Should -BeGreaterThan 40 }
        $byId['target-vnet']['description'] | Should -BeLike '*VNet-integrated into a delegated subnet of the twin*'
        $byId['target-vnet']['description'] | Should -BeLike '*only as a public-access server*'
    }

    It 'lists in reasons every token that the provider returns and that is no prerequisite id, all of them in canonical-registry.json, none twice' {
        $reasons = @($script:Descriptor['reasons'])
        $reasons | Should -Be @('customer-config', 'engine-error', 'private-dns', 'timeout')
        $prerequisiteId = @($script:Descriptor['prerequisites'] | ForEach-Object { $_['id'] } | Where-Object { $_ -cne 'backup-provider' })
        foreach ($reason in $reasons) { $script:RegisteredReason | Should -Contain $reason }
        foreach ($id in $prerequisiteId) { $script:RegisteredReason | Should -Contain $id; $reasons | Should -Not -Contain $id }
        $tokens = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($pattern in "-Reason '([a-z0-9-]+)'", "@\{ reason = '([a-z0-9-]+)'", "-Id '([a-z0-9-]+)'", "@\{ Id = '([a-z0-9-]+)'") {
            foreach ($match in [regex]::Matches($script:DescriptorProviderText, $pattern)) { [void]$tokens.Add($match.Groups[1].Value) }
        }
        $tokens.Count | Should -BeGreaterThan 5
        foreach ($token in $tokens) { (@($prerequisiteId) + @($reasons)) | Should -Contain $token }
    }

    It 'holds the defaults of the five CELL types: enabled with mode gate and never required in the twins and the forensic CELL, off and advisory in the other two' {
        $byCell = $script:Descriptor['defaults']['byCellType']
        @($byCell.Keys | Sort-Object) | Should -Be @($script:CellDefault.Keys | Sort-Object)
        foreach ($cell in $script:CellDefault.Keys) {
            $byCell[$cell]['enabled'] | Should -Be $script:CellDefault[$cell]['enabled'] -Because $cell
            $byCell[$cell]['mode'] | Should -BeExactly $script:CellDefault[$cell]['mode'] -Because $cell
            $byCell[$cell]['required'] | Should -BeFalse -Because $cell
        }
        $script:DescriptorText | Should -Not -Match '"required":\s*true'
    }

    It 'describes six typed options in a closed schema, with the defaults pollSeconds 30 and timeoutMinutes 360 and no remediation' {
        $options = $script:Descriptor['options']
        $schema = $options['schema']
        $schema['type'] | Should -BeExactly 'object'
        $schema['additionalProperties'] | Should -BeFalse
        @($schema['properties'].Keys | Sort-Object) | Should -Be @('adminObjectId', 'delegatedSubnetId', 'pollSeconds', 'sourceResourceId', 'timeoutMinutes', 'zone')
        $schema['properties']['pollSeconds']['type'] | Should -BeExactly 'number'
        $schema['properties']['timeoutMinutes']['type'] | Should -BeExactly 'number'
        $schema['properties']['zone']['type'] | Should -BeExactly 'string'
        @($schema['properties']['zone']['enum']) | Should -Be @('1', '2', '3')
        foreach ($name in @($schema['properties'].Keys)) { $schema['properties'][$name]['type'] | Should -BeIn @('string', 'number') }
        $options['defaults']['pollSeconds'] | Should -Be 30
        $options['defaults']['timeoutMinutes'] | Should -Be 360
        $options['defaults'].ContainsKey('remediation') | Should -BeFalse
        @($options['defaults'].Keys | Sort-Object) | Should -Be @('pollSeconds', 'timeoutMinutes')
    }

    It 'says the ranges of the contract of the operator: pollSeconds from 1 to 3600 and timeoutMinutes above 0 and at most 1440, with no other bound' {
        $properties = $script:Descriptor['options']['schema']['properties']
        $properties['pollSeconds']['minimum'] | Should -Be 1
        $properties['pollSeconds']['maximum'] | Should -Be 3600
        @($properties['pollSeconds'].Keys | Where-Object { $_ -in @('exclusiveMinimum', 'exclusiveMaximum') }).Count | Should -Be 0
        $properties['timeoutMinutes']['exclusiveMinimum'] | Should -Be 0
        $properties['timeoutMinutes']['maximum'] | Should -Be 1440
        @($properties['timeoutMinutes'].Keys | Where-Object { $_ -in @('minimum', 'exclusiveMaximum') }).Count | Should -Be 0
    }

    It 'agrees with Test-Json, the validator that the framework asks of the schema of an option: pollSeconds 1 and 3600 are valid and 0.5, 0 and 3601 are not; timeoutMinutes 0.5 and 1440 are valid and 0, -1 and 1441 are not' {
        $properties = $script:Descriptor['options']['schema']['properties']
        $isValid = { param([string]$Name, [string]$Value) [bool](Test-Json -Json $Value -Schema (ConvertTo-Json -InputObject $properties[$Name] -Depth 5 -Compress) -ErrorAction SilentlyContinue) }
        foreach ($value in '1', '3600') { (& $isValid 'pollSeconds' $value) | Should -BeTrue -Because "pollSeconds $value" }
        foreach ($value in '0.5', '0', '3601') { (& $isValid 'pollSeconds' $value) | Should -BeFalse -Because "pollSeconds $value" }
        foreach ($value in '0.5', '1440') { (& $isValid 'timeoutMinutes' $value) | Should -BeTrue -Because "timeoutMinutes $value" }
        foreach ($value in '0', '-1', '1441') { (& $isValid 'timeoutMinutes' $value) | Should -BeFalse -Because "timeoutMinutes $value" }
    }

    It 'pins the maxima of the script to its schema: the provider accepts the maximum that the descriptor gives each timing option and refuses the number just above it' {
        $properties = $script:Descriptor['options']['schema']['properties']
        foreach ($name in @('pollSeconds', 'timeoutMinutes')) {
            $maximum = $properties[$name]['maximum']
            $atMaximum = Invoke-Provider -Scenario (Start-Scenario -Option @{ $name = $maximum }) -Preflight
            @(Get-Check -Answer $atMaximum -Id 'customer-config')[0].state | Should -BeExactly 'pass' -Because "$name at the maximum of the schema"
            $above = Invoke-Provider -Scenario (Start-Scenario -Option @{ $name = ($maximum + 1) }) -Preflight
            @($above.checks).Count | Should -Be 1
            $above.checks[0].state | Should -BeExactly 'unavailable' -Because "$name above the maximum of the schema"
            $above.checks[0].reason | Should -Match ([regex]::Escape("options.$name")) -Because "$name above the maximum of the schema"
        }
    }

    It 'lists the options that the provider reads and no other: each key it asks $Options for is a property of the schema, and the other way round' {
        $read = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($node in $script:DescriptorProviderAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.IndexExpressionAst] }, $true)) {
            if ($node.Target.Extent.Text -ceq '$Options' -and $node.Index -is [System.Management.Automation.Language.StringConstantExpressionAst]) { [void]$read.Add($node.Index.Value) }
        }
        foreach ($node in $script:DescriptorProviderAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Extent.Text -ceq 'ContainsKey' }, $true)) {
            if ($node.Expression.Extent.Text -ceq '$Options' -and $node.Arguments[0] -is [System.Management.Automation.Language.StringConstantExpressionAst]) { [void]$read.Add($node.Arguments[0].Value) }
        }
        $read.Count | Should -Be 6
        @($read | Sort-Object) | Should -Be @($script:Descriptor['options']['schema']['properties'].Keys | Sort-Object)
    }

    It 'bills the restore as an episode and says that the restored server is billed until it is removed' {
        $billing = $script:Descriptor['billing']
        $billing['model'] | Should -BeExactly 'episodic'
        $billing['unit'] | Should -BeExactly 'restore'
        $billing['notes'] | Should -BeLike '*billed until it is removed*'
    }

    It 'lists in identityRoles only what the role helper of the stage-module framework accepts: a custom role at the twin group with explicit actions and the built-in Reader on the source, and no role that the helper refuses' {
        $roles = @($script:Descriptor['identityRoles'])
        $roles.Count | Should -Be 2
        $plan = @(Get-RestoreRolePlan -Descriptor @($script:Descriptor) -EnabledProviderId @('postgres-flex-restore'))
        $plan.Count | Should -Be 2
        $custom = @($plan | Where-Object { $_.Kind -ceq 'custom' })
        $builtin = @($plan | Where-Object { $_.Kind -ceq 'builtin' })
        $custom[0].Scope | Should -BeExactly 'twin-rg'
        $custom[0].Lifetime | Should -BeExactly 'run'
        $builtin[0].Role | Should -BeExactly 'Reader'
        $builtin[0].Scope | Should -BeExactly 'source'
        $builtin[0].Lifetime | Should -BeExactly 'standing'
        foreach ($refused in 'Owner', 'Contributor', 'User Access Administrator', 'Role Based Access Control Administrator', 'Security Admin') {
            @($roles | Where-Object { $_['name'] -ceq $refused }).Count | Should -Be 0
        }
        $definition = @(Get-RestoreRoleDefinition -Descriptor @($script:Descriptor) -EnabledProviderId @('postgres-flex-restore') -SubscriptionId $script:Sub)
        $definition.Count | Should -Be 1
        $definition[0]['Name'] | Should -BeExactly 'Forge PostgreSQL Restore Operator'
        @($definition[0]['Actions'] | Where-Object { $_ -match '\*' }).Count | Should -Be 0
    }

    It 'derives the custom role from the one table of calls of the provider: its actions are the twin actions of the table, and every source action of the table is a read' {
        $table = @($script:DescriptorProviderAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -ceq '$callTable' }, $true))[0]
        $rows = @($table.Right.FindAll({ param($n) $n -is [System.Management.Automation.Language.HashtableAst] }, $true))
        $rows.Count | Should -BeGreaterThan 10
        $twin = [System.Collections.Generic.List[string]]::new()
        foreach ($row in $rows) {
            $pairs = @{}
            foreach ($pair in $row.KeyValuePairs) { $pairs[$pair.Item1.Extent.Text] = $pair.Item2.Extent.Text.Trim("'") }
            $pairs['Scope'] | Should -BeIn @('source', 'twin')
            if ($pairs['Scope'] -ceq 'twin') { $twin.Add($pairs['Action']) } else { $pairs['Action'] | Should -Match '/read$' }
        }
        $custom = @($script:Descriptor['identityRoles'] | Where-Object { $_['kind'] -ceq 'custom' })[0]
        @($custom['actions'] | Sort-Object -Unique) | Should -Be @($twin | Sort-Object -Unique)
        foreach ($action in @($custom['actions'])) { $action | Should -Not -Match '\*|Microsoft\.Authorization' }
    }
}

Describe 'the call set of the provider and of its cleanup (callset.json)' {

    BeforeAll {
        function ConvertTo-CallPattern {
            param([Parameter(Mandatory)][string]$Path)
            $local = $Path -replace '^https?://[^/]+', ''
            $index = $local.LastIndexOf('/providers/', [System.StringComparison]::OrdinalIgnoreCase)
            if ($index -lt 0) { return $local }
            $segments = $local.Substring($index + '/providers/'.Length).Split('/')
            $parts = [System.Collections.Generic.List[string]]::new()
            $parts.Add($segments[0])
            for ($at = 1; $at -lt $segments.Count; $at++) { $parts.Add($(if (($at % 2) -eq 0 -and $segments[$at] -cne 'default') { '*' } else { $segments[$at] })) }
            $(if ($index -eq 0) { '' } else { '*' }) + '/providers/' + ($parts -join '/')
        }
        function Get-CallSection {
            param([Parameter(Mandatory)][object[]]$Call)
            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($call in $Call) {
                $entry = '{0} {1}' -f $call.Method, (ConvertTo-CallPattern -Path ([string]$call.Path))
                if ($seen.Add($entry)) { $entry }
            }
        }
        $scenario = Start-Scenario -DropOption @('sourceResourceId', 'adminObjectId') -Setting @{ States = @('Creating', 'Ready') }
        $result = Invoke-Provider -Scenario $scenario
        $script:CallsetResult = $result
        $script:CallsetScenario = $scenario
        $boundary = $scenario.Net.Mock.Calls.Count
        $script:CallsetCleanup = Invoke-Cleanup -Ref @($result.cleanupRefs) -Context $scenario.Context
        $calls = @($scenario.Net.Mock.Calls)
        $script:RestoreCalls = @($calls | Where-Object { $_.Index -lt $boundary })
        $script:CleanupCalls = @($calls | Where-Object { $_.Index -ge $boundary })
        $script:RunRestore = @(Get-CallSection -Call $script:RestoreCalls)
        $script:RunCleanup = @(Get-CallSection -Call $script:CleanupCalls)
        $committed = ConvertFrom-DataRestoreJson -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'callset.json')))
        $script:FileRestore = @($committed['restore'] | ForEach-Object { '{0} {1}' -f $_['method'], $_['pathPattern'] })
        $script:FileCleanup = @($committed['cleanup'] | ForEach-Object { '{0} {1}' -f $_['method'], $_['pathPattern'] })
        $script:CallsetFileText = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'callset.json'))
    }

    It 'runs to the end: the restore completes and the executor removes the server and the zone that it left' {
        $script:CallsetResult.PSObject.Properties['failure'] | Should -BeNullOrEmpty
        @($script:CallsetCleanup.removed).Count | Should -Be 2
        @($script:CallsetCleanup.failed).Count | Should -Be 0
        $script:CallsetScenario.Net.Mock.Violations.Count | Should -Be 0
    }

    It 'makes the calls of the restore section of the file, as a set' {
        @($script:RunRestore | Sort-Object) | Should -Be @($script:FileRestore | Sort-Object)
    }

    It 'makes the calls of the restore section of the file, in the order of their first call' {
        $script:RunRestore | Should -Be $script:FileRestore
    }

    It 'makes the calls of the cleanup section of the file, as a set and in order' {
        @($script:RunCleanup | Sort-Object) | Should -Be @($script:FileCleanup | Sort-Object)
        $script:RunCleanup | Should -Be $script:FileCleanup
    }

    It 'holds in the file no write toward the source, no call of Microsoft.DataProtection or Microsoft.RecoveryServices, no firewall rule, no api-version, no query and no host' {
        $script:CallsetFileText | Should -Not -Match '(?i)Microsoft\.DataProtection|Microsoft\.RecoveryServices|firewallRules|api-version|https?://|\?'
        foreach ($entry in @($script:FileRestore) + @($script:FileCleanup)) {
            $method, $pattern = $entry -split ' ', 2
            $method | Should -BeIn @('GET', 'PUT', 'PATCH', 'POST', 'DELETE')
            $pattern | Should -Match '^(\*)?/(providers|v1\.0)/'
        }
        @($script:FileRestore | Where-Object { $_ -notmatch '^GET ' -and $_ -notmatch '^POST /providers/Microsoft\.ResourceGraph/resources$' } | Where-Object { $_ -notmatch 'privateDnsZones|flexibleServers' }).Count | Should -Be 0
        { Assert-OnlyTwinWrites -Mock $script:CallsetScenario.Net.Mock -Context $script:CallsetScenario.Context } | Should -Not -Throw
    }

    It 'sends nothing to the source server but reads: no write path of the run starts with its id' {
        @($script:CallsetScenario.Net.Writes | Where-Object { $_.Path -like "$($script:SourceId)*" }).Count | Should -Be 0
        @($script:RestoreCalls | Where-Object { $_.Path -like "$($script:SourceId)*" -and $_.Method -cne 'GET' }).Count | Should -Be 0
    }
}
