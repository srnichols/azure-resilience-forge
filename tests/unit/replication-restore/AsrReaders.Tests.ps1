#Requires -Version 7.4
#Requires -Modules Pester

# The readers of the hybrid lists of src/scripts/dr-pipeline/lib/AsrReplication.psm1 that the optional and hybrid modules call: Get-AsrVaultIdOfItem,
# Get-AsrReplicationAppliance, Get-AsrRecoveryServicesProvider, Get-AsrReplicationFabric, Get-AsrMigrationItem and Get-AsrMigrationRecoveryPoint. AsrReplicationStart.Tests.ps1 holds the writes of the module, and AsrReplication.Tests.ps1 its reads of the replicated items, the recovery points and the jobs, its summaries and its job wait.
# What it guards: each reader sends one GET of its own path at the api-version of the module and nothing else (through the mocked Invoke-ScanAzRest and through the real wrapper with az mocked); a list is
# followed to its last page and is never returned in part; a 403, a 404, a failure with no answer and the deadline raise their own typed error; an id is checked before a path is built from it, and an
# id of a replicated item never reaches a reader of a migration item or the other way round; a summary holds only the members that the Learn schemas of the lists give, every member is always there, and a member that an answer lacks or holds in another type reads as empty (an empty text, $null for an instant, a number or a count, an empty list) and
# never raises or guesses; the one table that no page backs (the kind of a fabric) is marked unverified in the source.
# Provenance of every shape built here: documented. The bodies are written by hand from the Learn schemas and samples (the Learn samples are used as they are); no populated shape of any of these lists has been observed yet (the recorded answers of a live vault, an empty list for each of the appliances, the providers and the fabrics, are not part of this repository; the tests that read them skip). Every test writes only under $TestDrive; no call reaches Azure.

BeforeDiscovery {
    # The tables of cases of -ForEach are built at discovery: the test support (functions only) is needed there as well as in BeforeAll.
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    # The tables of cases hold $null as a value, and tests/unit/meta reads $null as a variable that only run-phase blocks assign. This discard in discovery tells the rule that $null is no such variable.
    $null = $null

    $vault = Get-AsrTestId -Kind 'vault'
    $container = Get-AsrTestId -Kind 'container'
    $migrationItem = Get-AsrTestId -Kind 'migrationItem'
    $replicatedItem = Get-AsrTestId -Kind 'item'

    # The six readers and the one path that each sends. Answer is the smallest answer that the reader accepts.
    $script:ReaderCase = @(
        @{ Label = 'the appliances of a vault'; Reader = 'Get-AsrReplicationAppliance'; Bound = @{ VaultId = $vault }; Path = ($vault + '/replicationAppliances'); IsList = $true; Answer = @{ value = @() } }
        @{ Label = 'the providers of a vault'; Reader = 'Get-AsrRecoveryServicesProvider'; Bound = @{ VaultId = $vault }; Path = ($vault + '/replicationRecoveryServicesProviders'); IsList = $true; Answer = @{ value = @() } }
        @{ Label = 'the fabrics of a vault'; Reader = 'Get-AsrReplicationFabric'; Bound = @{ VaultId = $vault }; Path = ($vault + '/replicationFabrics'); IsList = $true; Answer = @{ value = @() } }
        @{ Label = 'the migration items of a vault'; Reader = 'Get-AsrMigrationItem'; Bound = @{ VaultId = $vault }; Path = ($vault + '/replicationMigrationItems'); IsList = $true; Answer = @{ value = @() } }
        @{ Label = 'one migration item'; Reader = 'Get-AsrMigrationItem'; Bound = @{ VaultId = $vault; ItemId = $migrationItem }; Path = $migrationItem; IsList = $false; Answer = @{ properties = @{} } }
        @{ Label = 'the recovery points of a migration item'; Reader = 'Get-AsrMigrationRecoveryPoint'; Bound = @{ ItemId = $migrationItem }; Path = ($migrationItem + '/migrationRecoveryPoints'); IsList = $true; Answer = @{ value = @() } }
    )
    $script:ListReaderCase = @($script:ReaderCase | Where-Object { $_.IsList })

    # The readers that take -VaultId, and what else they need.
    $script:VaultReaderCase = @(
        @{ Label = 'the appliances'; Reader = 'Get-AsrReplicationAppliance'; Extra = @{} }
        @{ Label = 'the providers'; Reader = 'Get-AsrRecoveryServicesProvider'; Extra = @{} }
        @{ Label = 'the fabrics'; Reader = 'Get-AsrReplicationFabric'; Extra = @{} }
        @{ Label = 'the migration items'; Reader = 'Get-AsrMigrationItem'; Extra = @{} }
        @{ Label = 'one migration item'; Reader = 'Get-AsrMigrationItem'; Extra = @{ ItemId = $migrationItem } }
    )

    # The readers that take the id of a migration item. An empty id is refused at the binding when it is mandatory (the recovery points) and by the id check when it is not (one item).
    $script:ItemReaderCase = @(
        @{ Label = 'one migration item'; Reader = 'Get-AsrMigrationItem'; Extra = @{ VaultId = $vault }; EmptyType = ([System.ArgumentException]) }
        @{ Label = 'the recovery points of a migration item'; Reader = 'Get-AsrMigrationRecoveryPoint'; Extra = @{}; EmptyType = ([System.Management.Automation.ParameterBindingException]) }
    )

    # Ids with the vault as their prefix: the part below the vault. At most 12 segments, each of 1 to 260 characters of the token class and never a dot segment.
    $script:ChildIdCase = @(
        @{ Why = 'a fabric'; Suffix = '/replicationFabrics/asr-fabric-west' }
        @{ Why = 'a container'; Suffix = $container.Substring($vault.Length) }
        @{ Why = 'a replicated item'; Suffix = $replicatedItem.Substring($vault.Length) }
        @{ Why = 'a recovery point of a replicated item'; Suffix = ($replicatedItem.Substring($vault.Length) + '/recoveryPoints/rp-1') }
        @{ Why = 'a migration item'; Suffix = $migrationItem.Substring($vault.Length) }
        @{ Why = 'a recovery point of a migration item'; Suffix = ($migrationItem.Substring($vault.Length) + '/migrationRecoveryPoints/rp-1') }
        @{ Why = 'a job'; Suffix = '/replicationJobs/job-1' }
        @{ Why = 'an object of a kind that the module does not read'; Suffix = '/replicationPolicies/policy-1' }
        @{ Why = 'an id with 12 segments below the vault, the most that the reader takes'; Suffix = ('/s' * 12) }
        @{ Why = 'an id whose last segment has 260 characters'; Suffix = ('/' + ('x' * 260)) }
        @{ Why = 'an id with a dot inside a segment and a name of three dots'; Suffix = '/a.b/...' }
    )

    $script:HostileChildCase = @(
        @{ Why = 'a vault id with nothing below it'; Id = $vault }
        @{ Why = 'a vault id with a trailing slash'; Id = ($vault + '/') }
        @{ Why = 'an item id with a line feed after it'; Id = ($replicatedItem + "`n") }
        @{ Why = 'an item id with a query string'; Id = ($replicatedItem + '?api-version=2026-07-01') }
        @{ Why = 'an item id with a fragment'; Id = ($replicatedItem + '#x') }
        @{ Why = 'an item id of another provider'; Id = $replicatedItem.Replace('Microsoft.RecoveryServices', 'Microsoft.Compute') }
        @{ Why = 'an id with a dot segment as the last segment'; Id = ($vault + '/replicationFabrics/..') }
        @{ Why = 'an id with a single dot as the last segment'; Id = ($vault + '/replicationFabrics/.') }
        @{ Why = 'an id with a dot segment in the middle'; Id = ($vault + '/../replicationFabrics/f') }
        @{ Why = 'an id with a dot segment as the group'; Id = $replicatedItem.Replace('rg-vault-test', '..') }
        @{ Why = 'an id with an empty segment'; Id = ($vault + '//replicationFabrics') }
        @{ Why = 'an id with a backslash'; Id = ($vault + '\replicationFabrics') }
        @{ Why = 'an id with a percent escape'; Id = ($vault + '/replicationFabrics/%2e%2e') }
        @{ Why = 'an id with a space in a segment'; Id = ($vault + '/replicationFabrics/a b') }
        @{ Why = 'an id with a zero-width space in a segment'; Id = ($vault + '/replicationFabrics/a' + [char]0x200B) }
        @{ Why = 'an id with a segment of 261 characters'; Id = ($vault + '/' + ('x' * 261)) }
        @{ Why = 'an id with 13 segments below the vault'; Id = ($vault + ('/s' * 13)) }
        @{ Why = 'an id with a subscription that is no GUID'; Id = $replicatedItem.Replace('00000000-0000-0000-0000-000000000003', 'not-a-guid') }
        @{ Why = 'an id of a vault whose name has 51 characters'; Id = $replicatedItem.Replace('rsv-test-01', ('r' * 51)) }
        @{ Why = 'an id of a vault whose name carries a zero-width space'; Id = $replicatedItem.Replace('rsv-test-01', ('rsv' + [char]0x200B + '1')) }
        @{ Why = 'an id with a leading space'; Id = (' ' + $replicatedItem) }
        @{ Why = 'a URL and not an id'; Id = ('https://management.azure.com' + $replicatedItem) }
        @{ Why = 'a text that is no id'; Id = 'vm-app-01' }
    )

    # The three lists of which a live read recorded an answer (the recorded files tests/replication-restore/fixtures/api/vaults, not part of this repository): each is an empty list.
    $script:ObservedCase = @(
        @{ Label = 'the appliances'; Reader = 'Get-AsrReplicationAppliance'; File = 'appliances.json'; Tail = '/replicationAppliances' }
        @{ Label = 'the providers'; Reader = 'Get-AsrRecoveryServicesProvider'; File = 'recovery-services-providers.json'; Tail = '/replicationRecoveryServicesProviders' }
        @{ Label = 'the fabrics'; Reader = 'Get-AsrReplicationFabric'; File = 'fabrics.json'; Tail = '/replicationFabrics' }
    )

    $script:HostileVaultCase = @(
        @{ Label = 'with a line feed after it'; Id = ($vault + "`n") }
        @{ Label = 'of another provider'; Id = $vault.Replace('Microsoft.RecoveryServices', 'Microsoft.Compute') }
        @{ Label = 'with a dot segment as the group'; Id = $vault.Replace('rg-vault-test', '..') }
        @{ Label = 'with a subscription that is no GUID'; Id = $vault.Replace('00000000-0000-0000-0000-000000000003', 'not-a-guid') }
        @{ Label = 'with a query string'; Id = ($vault + '?x=1') }
        @{ Label = 'with a trailing slash'; Id = ($vault + '/') }
        @{ Label = 'with a vault name that carries a zero-width space'; Id = $vault.Replace('rsv-test-01', ('rsv' + [char]0x200B + '1')) }
        @{ Label = 'with a vault name of 51 characters'; Id = $vault.Replace('rsv-test-01', ('r' * 51)) }
        @{ Label = 'with a leading space'; Id = (' ' + $vault) }
        @{ Label = 'that is a URL and not an id'; Id = ('https://management.azure.com' + $vault) }
        @{ Label = 'of a fabric'; Id = ($vault + '/replicationFabrics/asr-fabric-west') }
        @{ Label = 'of a migration item'; Id = $migrationItem }
        @{ Label = 'of text that is no id'; Id = 'rsv-test-01' }
    )

    $script:HostileItemCase = @(
        @{ Label = 'of a replicated item'; Id = $replicatedItem }
        @{ Label = 'of a container'; Id = $container }
        @{ Label = 'of a vault'; Id = $vault }
        @{ Label = 'of a migration recovery point'; Id = ($migrationItem + '/migrationRecoveryPoints/rp-1') }
        @{ Label = 'with a line feed after it'; Id = ($migrationItem + "`n") }
        @{ Label = 'with a trailing slash'; Id = ($migrationItem + '/') }
        @{ Label = 'with a query string'; Id = ($migrationItem + '?api-version=2026-07-01') }
        @{ Label = 'with a dot segment as the name'; Id = ($container + '/replicationMigrationItems/..') }
        @{ Label = 'with a dot segment as the fabric'; Id = ($vault + '/replicationFabrics/../replicationProtectionContainers/c/replicationMigrationItems/i') }
        @{ Label = 'of another provider'; Id = $migrationItem.Replace('Microsoft.RecoveryServices', 'Microsoft.Compute') }
        @{ Label = 'with a zero-width space in the name'; Id = ($migrationItem + [char]0x200B) }
        @{ Label = 'with an empty name'; Id = ($container + '/replicationMigrationItems/') }
        @{ Label = 'with a name of 261 characters'; Id = ($container + '/replicationMigrationItems/' + ('x' * 261)) }
        @{ Label = 'with a percent escape for a dot segment'; Id = ($container + '/replicationMigrationItems/%2e%2e') }
        @{ Label = 'with a leading space'; Id = (' ' + $migrationItem) }
        @{ Label = 'with a backslash'; Id = ($container + '/replicationMigrationItems\vm-mig-01') }
        @{ Label = 'that is a URL and not an id'; Id = ('https://management.azure.com' + $migrationItem) }
        @{ Label = 'of text that is no id'; Id = 'vm-mig-01' }
    )

    # An entry of a list that is not the object that the quotes describe. The reader keeps one summary for each entry of a list, and every member of it is empty.
    $script:OddEntryCase = @(
        @{ Label = 'null'; Entry = $null }
        @{ Label = 'a text'; Entry = 'text' }
        @{ Label = 'a number'; Entry = 7 }
        @{ Label = 'an empty object'; Entry = @{} }
        @{ Label = 'an empty list'; Entry = @() }
        @{ Label = 'an object whose properties is null'; Entry = @{ properties = $null } }
        @{ Label = 'an object whose properties is a text'; Entry = @{ properties = 'text' } }
        @{ Label = 'an object whose properties is a list'; Entry = @{ properties = @(1, 2) } }
        @{ Label = 'an object whose id and name are numbers'; Entry = @{ id = 5; name = 6; properties = @{} } }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' '_common.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:Lib 'AsrReplication.psm1'
    Import-Module (Join-Path $script:Lib 'StageModule.Common.psm1') -ErrorAction Stop
    Import-Module $script:ModulePath -ErrorAction Stop
    $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
    $script:ModuleAst = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$null)
    $script:VaultTail = @{
        'Get-AsrReplicationAppliance'     = '/replicationAppliances'
        'Get-AsrRecoveryServicesProvider' = '/replicationRecoveryServicesProviders'
        'Get-AsrReplicationFabric'        = '/replicationFabrics'
        'Get-AsrMigrationItem'            = '/replicationMigrationItems'
    }

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    # ---- the answers: what the fake service answers on a path ----

    function Use-Answer {
        # One answer of the fake service on a path (a body, or $null for an empty answer).
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowNull()][object]$Body)
        $answer = $Body
        Add-AsrFakeRoute -World $World -Method GET -Pattern ([regex]::Escape($Path) + '$') -Reply ({ $answer }.GetNewClosure())
    }

    function Use-Page {
        # The pages of a list: the first is answered with a next link, the one after the skip token n is page n.
        param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][hashtable[]]$Page)
        $pages = $Page
        Add-AsrFakeRoute -World $World -Method GET -Pattern ([regex]::Escape($Path) + '$') -Reply ({
                param($Call)
                $index = 0
                if ($null -ne $Call.UriParameter -and $Call.UriParameter.ContainsKey('$skiptoken')) { $index = [int]$Call.UriParameter['$skiptoken'] }
                $body = $pages[$index]
                if ($index -lt $pages.Count - 1) { $body['nextLink'] = 'https://management.azure.com' + $Call.Path + '?api-version=2026-07-01&$skiptoken=' + ($index + 1) }
                $body
            }.GetNewClosure())
    }

    function Read-Fake {
        # What a reader of a vault list returns when the service answers its path with Body, as an array.
        param([Parameter(Mandatory)][string]$Reader, [Parameter(Mandatory)][AllowNull()][object]$Body)
        Use-Answer -World $script:World -Path ($script:Vault + $script:VaultTail[$Reader]) -Body $Body
        @(& $Reader -Context $script:Context -VaultId $script:Vault)
    }

    function Get-NonEmptyMember {
        # The names of the members of a summary that hold something: a text that is not empty, a number, an instant, a list with an entry, and the members of a nested summary (by dotted name).
        # A member that Except names must hold exactly that text, and the message says so when it does not.
        param([Parameter(Mandatory)][AllowNull()][object]$Summary, [hashtable]$Except = @{}, [string]$Prefix = '')
        foreach ($property in $Summary.PSObject.Properties) {
            $name = $Prefix + $property.Name
            $value = $property.Value
            if ($Except.ContainsKey($property.Name)) {
                if (-not [string]::Equals([string]$value, [string]$Except[$property.Name], [System.StringComparison]::Ordinal)) { "$name does not hold the expected text" }
                continue
            }
            if ($null -eq $value) { continue }
            if ($value -is [string]) { if ($value.Length -gt 0) { $name }; continue }
            if ($value -is [System.Collections.IList]) { if ($value.Count -gt 0) { $name }; continue }
            if ($value -is [pscustomobject]) { Get-NonEmptyMember -Summary $value -Prefix ($name + '.'); continue }
            $name
        }
    }

    # ---- the documented shapes (hand-written from the quoted schemas) ----

    function Get-DocHealthError {
        # HealthError (Q-b2): errorCode, errorLevel and errorMessage, all strings. The message is service text that no summary reads.
        param([string]$Code = 'ErrorCode1', [string]$Level = 'Warning')
        @{ errorCode = $Code; errorLevel = $Level; errorMessage = 'message-that-no-summary-reads' }
    }

    function Get-DocDra {
        # DraDetails (Q-a2, Q-c4): health (ProtectionHealth), healthErrors, lastHeartbeatUtc and version.
        @{ health = 'Normal'; healthErrors = @((Get-DocHealthError -Code 'DraError1')); lastHeartbeatUtc = '2026-11-09T10:15:30Z'; version = '9.9.1' }
    }

    function Get-DocProcessServer {
        # ProcessServerDetails (Q-c4): the same four members and the statuses (RcmComponentStatus: Healthy, Warning, Critical, Unknown) and the system load (int64).
        @{ diskUsageStatus = 'Healthy'; health = 'Warning'; healthErrors = @(); lastHeartbeatUtc = '2026-11-09T10:16:00Z'; memoryUsageStatus = 'Warning'; processorUsageStatus = 'Critical'; systemLoad = 7; systemLoadStatus = 'Unknown'; throughputStatus = 'Healthy'; version = '9.9.2' }
    }

    function Get-DocAppliance {
        # InMageRcmApplianceDetails (Q-a2): id, name, dra and processServer.
        param([string]$Name = 'appliance-test-01')
        @{ id = ('id-of-' + $Name); name = $Name; dra = (Get-DocDra); processServer = (Get-DocProcessServer) }
    }

    function Get-DocApplianceItem {
        # ReplicationAppliance (Q-a2, Q-a3): the item has only properties, and the appliances sit at properties.providerSpecificDetails.appliances[].
        param([object[]]$Appliance = @(), [string]$InstanceType = 'InMageRcm')
        @{ properties = @{ providerSpecificDetails = @{ appliances = @($Appliance); instanceType = $InstanceType } } }
    }

    function Get-DocProvider {
        # RecoveryServicesProvider (Q-b2): the 14 properties that the quotes give, spelled as the quotes spell them (lastHeartBeat with a capital B). The id and the name of the
        # envelope are not on any quoted page (unverified): the usual members of an Azure resource.
        param([string]$Name = 'provider-test-01')
        @{
            id         = ((Get-AsrTestId -Kind 'vault') + '/replicationFabrics/asr-fabric-west/replicationRecoveryServicesProviders/' + $Name)
            name       = $Name
            properties = @{
                allowedScenarios          = @('ScenarioWord1', 'ScenarioWord2')
                connectionStatus          = 'Connected'
                draIdentifier             = 'dra-id-test-1'
                fabricType                = 'HyperVSite'
                friendlyName              = 'friendly-test-01'
                healthErrorDetails        = @((Get-DocHealthError -Code 'ProviderError1' -Level 'Error'))
                lastHeartBeat             = '2017-04-27T09:06:38.2728455Z'
                machineName               = 'machine-test-01'
                protectedItemCount        = 3
                providerVersion           = '5.1.2250.0'
                providerVersionDetails    = @{ expiryDate = '2027-01-02T03:04:05Z'; status = 'Supported'; version = '5.1.3000.0' }
                providerVersionExpiryDate = '2027-01-02T03:04:06Z'
                providerVersionState      = 'Latest'
                serverVersion             = '3.2.7510.0'
            }
        }
    }

    function Get-DocFabric {
        # Fabric (Q-c1, Q-c2): properties.customDetails (a discriminated object), health and healthErrorDetails.
        param([string]$Name = 'fabric-test-01', [hashtable]$Custom = @{ instanceType = 'HyperVSite' }, [string]$Health = 'Normal')
        @{ id = ((Get-AsrTestId -Kind 'vault') + '/replicationFabrics/' + $Name); name = $Name; properties = @{ customDetails = $Custom; health = $Health; healthErrorDetails = @() } }
    }

    function Get-DocClassicDetail {
        # VMwareDetails (Q-c3), the classic configuration server. The words of its string statuses are on no page (unverified): the test uses made-up ones.
        @{
            instanceType        = 'VMware'
            agentExpiryDate     = '2027-02-03T04:05:06Z'
            lastHeartbeat       = '2026-11-09T09:00:00Z'
            masterTargetServers = @(@{ healthErrors = @((Get-DocHealthError -Code 'MasterError1')); lastHeartbeat = '2026-11-09T09:01:00Z' })
            processServers      = @(
                @{ health = 'Normal'; healthErrors = @(); lastHeartbeat = '2026-11-09T09:02:00Z'; versionStatus = 'StatusWordA' }
                @{ health = 'Critical'; healthErrors = @((Get-DocHealthError -Code 'ProcessError1' -Level 'Error')); lastHeartbeat = '2026-11-09T09:03:00Z'; versionStatus = 'StatusWordB' }
            )
            systemLoadStatus    = 'StatusWordC'
            versionStatus       = 'StatusWordD'
        }
    }

    function Get-DocModernizedDetail {
        # InMageRcmFabricSpecificDetails (Q-c4): dras, processServers and rcmProxies (RcmProxyDetails: no quote gives its members).
        @{ instanceType = 'InMageRcm'; dras = @((Get-DocDra)); processServers = @((Get-DocProcessServer)); rcmProxies = @(@{ health = 'Normal' }, @{ health = 'Normal' }) }
    }

    function Get-DocMigrationItem {
        # MigrationItem (Q-d2, Q-d4): the Learn sample of the list, one item named virtualmachine1.
        param([string]$Name = 'virtualmachine1')
        @{
            id         = ((Get-AsrTestId -Kind 'container') + '/replicationMigrationItems/' + $Name)
            name       = $Name
            properties = @{
                allowedOperations           = @('Migrate', 'DisableMigration', 'TestMigrate', 'TestMigrateCleanup')
                currentJob                  = @{ jobName = 'None' }
                machineName                 = 'vm-0520-2'
                migrationState              = 'Replicating'
                migrationStateDescription   = 'Ready to migrate'
                providerSpecificDetails     = @{ instanceType = 'VMwareCbt' }
                testMigrateState            = 'None'
                testMigrateStateDescription = 'None'
            }
        }
    }

    function Get-DocCbtDetail {
        # VMwareCbtMigrationDetails (Q-d2): instanceType, vmwareMachineId, targetVmName, testNetworkId and migrationRecoveryPointId. No page shows a populated sample (unverified).
        @{ instanceType = 'VMwareCbt'; vmwareMachineId = ((Get-AsrTestId -Kind 'subscription') + '/vmware-machine-test-1'); targetVmName = 'target-vm-test'; testNetworkId = (Get-AsrTestId -Kind 'network'); migrationRecoveryPointId = 'rp-test-1' }
    }

    function Get-DocMigrationRecoveryPoint {
        # MigrationRecoveryPoint (Q-d5): the id of the point under its item, recoveryPointTime and recoveryPointType.
        param([string]$Name = '00000000-0000-0000-0000-00000000000a')
        @{ id = ((Get-AsrTestId -Kind 'migrationItem') + '/migrationRecoveryPoints/' + $Name); properties = @{ recoveryPointTime = '2017-04-26T06:37:50.8082715Z'; recoveryPointType = 'CrashConsistent' } }
    }

    function Get-DocList {
        # One list answer of a reader with one entry for each name.
        param([Parameter(Mandatory)][string]$Reader, [Parameter(Mandatory)][string[]]$Name)
        $entries = foreach ($each in $Name) {
            switch ($Reader) {
                'Get-AsrReplicationAppliance' { Get-DocApplianceItem -Appliance @((Get-DocAppliance -Name $each)) }
                'Get-AsrRecoveryServicesProvider' { Get-DocProvider -Name $each }
                'Get-AsrReplicationFabric' { Get-DocFabric -Name $each }
                'Get-AsrMigrationItem' { Get-DocMigrationItem -Name $each }
                'Get-AsrMigrationRecoveryPoint' { Get-DocMigrationRecoveryPoint -Name $each }
                default { throw "no builder for $Reader" }
            }
        }
        @{ value = @($entries) }
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'the reader of <Label>' -ForEach $script:ReaderCase {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
    }

    It 'sends one GET of its own path at the api-version of the module, and passes the wrapper Context, Method and Uri and nothing else' {
        Use-Answer -World $script:World -Path $Path -Body $Answer
        $null = @(& $Reader -Context $script:Context @Bound)
        $script:World.Calls.Count | Should -Be 1
        $call = $script:World.Calls[0]
        $call.Method | Should -BeExactly 'GET'
        $call.Path | Should -BeExactly $Path
        $call.Query | Should -BeExactly 'api-version=2026-07-01'
        $call.ApiVersion | Should -BeExactly '2026-07-01'
        $call.Uri | Should -BeExactly ('https://management.azure.com' + $Path + '?api-version=2026-07-01')
        @($call.BoundKey | Sort-Object) | Should -Be @('Context', 'Method', 'Uri')
        @($call.Extra).Count | Should -Be 0
        $call.Body | Should -BeNullOrEmpty
    }

    It 'sends nothing but a GET, even when the caller runs under -WhatIf' {
        Use-Answer -World $script:World -Path $Path -Body $Answer
        $WhatIfPreference = $true
        try { $null = @(& $Reader -Context $script:Context @Bound) }
        finally { $WhatIfPreference = $false }
        $script:World.Calls.Count | Should -Be 1
        @($script:World.Calls | Where-Object { -not [string]::Equals($_.Method, 'GET', [System.StringComparison]::Ordinal) }).Count | Should -Be 0
    }

    It 'raises <ErrorId> for the status <Status>, and the error carries the status and the service code and no body' -ForEach @(
        @{ Status = 400; ErrorId = 'Asr.Refused' }, @{ Status = 401; ErrorId = 'Asr.Forbidden' }, @{ Status = 403; ErrorId = 'Asr.Forbidden' }, @{ Status = 404; ErrorId = 'Asr.NotFound' }
        @{ Status = 409; ErrorId = 'Asr.Conflict' }, @{ Status = 429; ErrorId = 'Asr.Refused' }, @{ Status = 500; ErrorId = 'Asr.NoResponse' }, @{ Status = 503; ErrorId = 'Asr.NoResponse' }
    ) {
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern ([regex]::Escape($Path) + '$') -Reply { throw (New-AsrWrapperError -Status $Status -Code 'ServiceCode9' -Message 'az rest failed: body-marker-that-must-not-travel') }
        $failure = Get-Failure { @(& $Reader -Context $script:Context @Bound) }
        $failure.FullyQualifiedErrorId | Should -BeExactly $ErrorId
        $failure.Exception.StatusCode | Should -Be $Status
        $failure.Exception.ServiceErrorCode | Should -BeExactly 'ServiceCode9'
        $failure.Exception.Message | Should -Not -Match 'body-marker'
    }

    It 'raises Asr.NoResponse for a failure with no status' {
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern ([regex]::Escape($Path) + '$') -Reply { throw (New-AsrWrapperError -Status $null) }
        $failure = Get-Failure { @(& $Reader -Context $script:Context @Bound) }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.NoResponse'
        $failure.Exception.StatusCode | Should -BeNullOrEmpty
    }

    It 'raises Asr.NoResponse when the wrapper says that the deadline passed' {
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern ([regex]::Escape($Path) + '$') -Reply {
            throw [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('deadline'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
        }
        { @(& $Reader -Context $script:Context @Bound) } | Should -Throw -ErrorId 'Asr.NoResponse'
    }

    It 'refuses an empty answer as Asr.Refused' {
        Use-Answer -World $script:World -Path $Path -Body $null
        { @(& $Reader -Context $script:Context @Bound) } | Should -Throw -ErrorId 'Asr.Refused'
    }
}

Describe 'the reader of <Label>, through the real wrapper with az mocked' -ForEach $script:ReaderCase {
    BeforeEach {
        $script:Az = @{ Calls = [System.Collections.Generic.List[object]]::new(); Output = @((ConvertTo-Json -InputObject $Answer -Depth 5 -Compress)) }
        $az = $script:Az
        Mock az -ModuleName ScanEngine.Common -MockWith ({
                $arguments = @($args | ForEach-Object { "$_" })
                $files = [ordered]@{}
                foreach ($argument in $arguments) {
                    if ($argument.StartsWith('@') -and (Test-Path -LiteralPath $argument.Substring(1) -PathType Leaf)) { $files[$argument] = [System.IO.File]::ReadAllText($argument.Substring(1)) }
                }
                $az.Calls.Add([pscustomobject]@{ Arguments = $arguments; Files = $files })
                $global:LASTEXITCODE = 0
                $az.Output
            }.GetNewClosure())
    }

    It 'runs az rest --method get --url with the URL of its path and the api-version and nothing more' {
        $null = @(& $Reader -Context (New-AsrTestContext) @Bound)
        $script:Az.Calls.Count | Should -Be 1
        ($script:Az.Calls[0].Arguments -join ' ') | Should -BeExactly ('rest --method get --url https://management.azure.com' + $Path + '?api-version=2026-07-01 --only-show-errors -o json')
        $script:Az.Calls[0].Files.Count | Should -Be 0
    }

    It 'sends nothing and raises Asr.NoResponse when the deadline of the context has passed' {
        $context = New-AsrTestContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(-5))
        $failure = Get-Failure { @(& $Reader -Context $context @Bound) }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.NoResponse'
        $failure.Exception.StatusCode | Should -BeNullOrEmpty
        $script:Az.Calls.Count | Should -Be 0
    }

    It 'sends the request when the deadline of the context is ahead' {
        $context = New-AsrTestContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(30))
        $null = @(& $Reader -Context $context @Bound)
        $script:Az.Calls.Count | Should -Be 1
    }
}

Describe 'the reader of <Label>, which reads a list' -ForEach $script:ListReaderCase {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
    }

    It 'returns nothing, after one call, for an empty list' {
        Use-Answer -World $script:World -Path $Path -Body @{ value = @() }
        @(& $Reader -Context $script:Context @Bound).Count | Should -Be 0
        $script:World.Calls.Count | Should -Be 1
    }

    It 'returns the entries of one page in the order of the service' {
        Use-Answer -World $script:World -Path $Path -Body (Get-DocList -Reader $Reader -Name @('one-b', 'one-a', 'one-c'))
        @(& $Reader -Context $script:Context @Bound).Name | Should -Be @('one-b', 'one-a', 'one-c')
        $script:World.Calls.Count | Should -Be 1
    }

    It 'follows nextLink to the last page, in order, with the skip token as a parameter and never in the URL' {
        Use-Page -World $script:World -Path $Path -Page @((Get-DocList -Reader $Reader -Name @('p1-a', 'p1-b')), (Get-DocList -Reader $Reader -Name @('p2-a')), (Get-DocList -Reader $Reader -Name @('p3-a', 'p3-b')))
        @(& $Reader -Context $script:Context @Bound).Name | Should -Be @('p1-a', 'p1-b', 'p2-a', 'p3-a', 'p3-b')
        $script:World.Calls.Count | Should -Be 3
        $script:World.Calls[0].UriParameter | Should -BeNullOrEmpty
        $script:World.Calls[1].UriParameter['$skiptoken'] | Should -BeExactly '1'
        $script:World.Calls[2].UriParameter['$skiptoken'] | Should -BeExactly '2'
        foreach ($call in $script:World.Calls) {
            $call.Method | Should -BeExactly 'GET'
            $call.Path | Should -BeExactly $Path
            $call.Query | Should -BeExactly 'api-version=2026-07-01'
        }
    }

    It 'refuses a next link that <Why>, as Asr.Refused' -ForEach @(
        @{ Why = 'leaves the path'; Make = { param($Requested) 'https://management.azure.com' + $Requested + '/other?api-version=2026-07-01&$skiptoken=1' } }
        @{ Why = 'leaves the host'; Make = { param($Requested) 'https://management.example.net' + $Requested + '?api-version=2026-07-01&$skiptoken=1' } }
        @{ Why = 'asks for another api-version'; Make = { param($Requested) 'https://management.azure.com' + $Requested + '?api-version=2021-04-01&$skiptoken=1' } }
        @{ Why = 'carries no api-version'; Make = { param($Requested) 'https://management.azure.com' + $Requested + '?$skiptoken=1' } }
        @{ Why = 'is not a text'; Make = { 5 } }
    ) {
        $make = $Make
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern ([regex]::Escape($Path) + '$') -Reply ({ param($Call) @{ value = @(); nextLink = (& $make $Call.Path) } }.GetNewClosure())
        { @(& $Reader -Context $script:Context @Bound) } | Should -Throw -ErrorId 'Asr.Refused'
    }

    It 'returns nothing when the second page fails, never a part of the list' {
        $first = Get-DocList -Reader $Reader -Name @('p1-a')
        $wrapperError = ${function:New-AsrWrapperError}
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern ([regex]::Escape($Path) + '$') -Reply ({
                param($Call)
                if ($null -ne $Call.UriParameter) { throw (& $wrapperError -Status 403 -Code 'AuthorizationFailed') }
                $first['nextLink'] = 'https://management.azure.com' + $Call.Path + '?api-version=2026-07-01&$skiptoken=1'
                $first
            }.GetNewClosure())
        $got = [System.Collections.Generic.List[object]]::new()
        { foreach ($summary in (& $Reader -Context $script:Context @Bound)) { $got.Add($summary) } } | Should -Throw -ErrorId 'Asr.Forbidden'
        $got.Count | Should -Be 0
        $script:World.Calls.Count | Should -Be 2
    }

    It 'refuses an answer whose value is <Label>, as Asr.Refused' -ForEach @(
        @{ Label = 'a text'; Body = @{ value = 'not-a-list' } }, @{ Label = 'a number'; Body = @{ value = 5 } }, @{ Label = 'an object'; Body = @{ value = @{ a = 1 } } }
        @{ Label = 'missing'; Body = @{ other = 1 } }
    ) {
        Use-Answer -World $script:World -Path $Path -Body $Body
        { @(& $Reader -Context $script:Context @Bound) } | Should -Throw -ErrorId 'Asr.Refused'
    }
}

Describe 'the reader of <Label>, which takes a vault id' -ForEach $script:VaultReaderCase {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
    }

    It 'refuses the vault id <Label> with an ArgumentException that names VaultId and never the value, and makes no call' -ForEach $script:HostileVaultCase {
        $failure = Get-Failure { @(& $Reader -Context $script:Context -VaultId $Id @Extra) }
        $failure.Exception | Should -BeOfType ([System.ArgumentException])
        $failure.Exception.ParamName | Should -BeExactly 'VaultId'
        $failure.Exception.Message.Contains($Id.Trim()) | Should -BeFalse
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses an empty vault id and a vault id of null at the binding, and makes no call' {
        { & $Reader -Context $script:Context -VaultId '' @Extra } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
        { & $Reader -Context $script:Context -VaultId $null @Extra } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'accepts the resourceGroups, providers and vaults words in any letter case, as the services spell them, and keeps the id as it was written' {
        $other = (Get-AsrTestId -Kind 'vault').Replace('/resourceGroups/', '/RESOURCEGROUPS/').Replace('/providers/', '/PROVIDERS/').Replace('Microsoft.RecoveryServices', 'microsoft.recoveryservices').Replace('/vaults/', '/VAULTS/')
        $other | Should -Not -BeExactly (Get-AsrTestId -Kind 'vault')
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '.' -Reply { @{ value = @() } }
        $arguments = @{} + $Extra
        if ($arguments.ContainsKey('ItemId')) { $arguments['ItemId'] = (Get-AsrTestId -Kind 'migrationItem').Replace('/resourceGroups/', '/RESOURCEGROUPS/').Replace('/providers/', '/PROVIDERS/').Replace('Microsoft.RecoveryServices', 'microsoft.recoveryservices').Replace('/vaults/', '/VAULTS/') }
        $null = @(& $Reader -Context $script:Context -VaultId $other @arguments)
        $script:World.Calls.Count | Should -Be 1
        $script:World.Calls[0].Path.StartsWith($other + '/', [System.StringComparison]::Ordinal) | Should -BeTrue
    }
}

Describe 'the reader of <Label>, which takes the id of a migration item' -ForEach $script:ItemReaderCase {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
    }

    It 'refuses the item id <Label> with an ArgumentException that names ItemId and never the value, and makes no call' -ForEach $script:HostileItemCase {
        $failure = Get-Failure { @(& $Reader -Context $script:Context -ItemId $Id @Extra) }
        $failure.Exception | Should -BeOfType ([System.ArgumentException])
        $failure.Exception.ParamName | Should -BeExactly 'ItemId'
        $failure.Exception.Message.Contains($Id.Trim()) | Should -BeFalse
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses an empty id and an id of null, and makes no call' {
        { @(& $Reader -Context $script:Context -ItemId '' @Extra) } | Should -Throw -ExceptionType $EmptyType
        { @(& $Reader -Context $script:Context -ItemId $null @Extra) } | Should -Throw -ExceptionType $EmptyType
        $script:World.Calls.Count | Should -Be 0
    }

    It 'accepts the fixed words of the id in any letter case, as the services spell them, and sends the id as it was written' {
        $other = (Get-AsrTestId -Kind 'migrationItem').Replace('/resourceGroups/', '/RESOURCEGROUPS/').Replace('/providers/', '/PROVIDERS/').Replace('Microsoft.RecoveryServices', 'microsoft.recoveryservices').Replace('/vaults/', '/VAULTS/').Replace('/replicationFabrics/', '/REPLICATIONFABRICS/').Replace('/replicationProtectionContainers/', '/REPLICATIONPROTECTIONCONTAINERS/').Replace('/replicationMigrationItems/', '/REPLICATIONMIGRATIONITEMS/')
        $other | Should -Not -BeExactly (Get-AsrTestId -Kind 'migrationItem')
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '.' -Reply { @{ value = @() } }
        $null = @(& $Reader -Context $script:Context -ItemId $other @Extra)
        $script:World.Calls.Count | Should -Be 1
        $script:World.Calls[0].Path.StartsWith($other, [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'accepts the name of an item of 260 characters and refuses one of 261, before any call' {
        $name = { param($Length) (Get-AsrTestId -Kind 'container') + '/replicationMigrationItems/' + ('x' * $Length) }
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '.' -Reply { @{ value = @() } }
        $null = @(& $Reader -Context $script:Context -ItemId (& $name 260) @Extra)
        $script:World.Calls.Count | Should -Be 1
        { @(& $Reader -Context $script:Context -ItemId (& $name 261) @Extra) } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 1
    }
}

Describe 'the reader of <Label> against a recorded answer of a live vault' -ForEach $script:ObservedCase {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
        $script:Vault = Get-AsrTestId -Kind 'vault'
    }

    It 'reads the recorded answer of a live vault (an empty list, provenance observed) as no summary' {
        $observedPath = Join-Path $script:RepoRoot 'tests' 'replication-restore' 'fixtures' 'api' 'vaults' $File
        if (Skip-WhenNoRecording -Path $observedPath) { return }
        $observed = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($observedPath))
        $observed.provenance | Should -BeExactly 'observed'
        @($observed.value).Count | Should -Be 0
        Use-Answer -World $script:World -Path ($script:Vault + $Tail) -Body $observed
        @(& $Reader -Context $script:Context -VaultId $script:Vault).Count | Should -Be 0
        $script:World.Calls.Count | Should -Be 1
    }
}

Describe 'Get-AsrVaultIdOfItem' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
    }

    It 'returns the vault id of <Why>, as it was written, and makes no call' -ForEach $script:ChildIdCase {
        $expected = Get-AsrTestId -Kind 'vault'
        $result = Get-AsrVaultIdOfItem -ItemId ($expected + $Suffix)
        [string]::Equals($result, $expected, [System.StringComparison]::Ordinal) | Should -BeTrue
        $script:World.Calls.Count | Should -Be 0
    }

    It 'returns the vault id in the letter case in which it was written, and reads the fixed words in any letter case' {
        $item = (Get-AsrTestId -Kind 'item').Replace('/resourceGroups/', '/RESOURCEGROUPS/').Replace('/providers/', '/PROVIDERS/').Replace('Microsoft.RecoveryServices', 'microsoft.recoveryservices').Replace('/vaults/', '/VAULTS/')
        $expected = (Get-AsrTestId -Kind 'vault').Replace('/resourceGroups/', '/RESOURCEGROUPS/').Replace('/providers/', '/PROVIDERS/').Replace('Microsoft.RecoveryServices', 'microsoft.recoveryservices').Replace('/vaults/', '/VAULTS/')
        $expected | Should -Not -BeExactly (Get-AsrTestId -Kind 'vault')
        [string]::Equals((Get-AsrVaultIdOfItem -ItemId $item), $expected, [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'refuses <Why> with an ArgumentException that names ItemId and never the value, and makes no call' -ForEach $script:HostileChildCase {
        $failure = Get-Failure { Get-AsrVaultIdOfItem -ItemId $Id }
        $failure.Exception | Should -BeOfType ([System.ArgumentException])
        $failure.Exception.ParamName | Should -BeExactly 'ItemId'
        $failure.Exception.Message.Contains($Id.Trim()) | Should -BeFalse
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses an empty id and an id of null at the binding' {
        { Get-AsrVaultIdOfItem -ItemId '' } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
        { Get-AsrVaultIdOfItem -ItemId $null } | Should -Throw -ExceptionType ([System.Management.Automation.ParameterBindingException])
    }

    It 'gives a vault id that the readers of a vault take, for the id of a migration item and of a replicated item' {
        $context = New-AsrTestContext
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationMigrationItems$' -Reply { @{ value = @() } }
        foreach ($id in @((Get-AsrTestId -Kind 'migrationItem'), (Get-AsrTestId -Kind 'item'))) {
            $null = @(Get-AsrMigrationItem -Context $context -VaultId (Get-AsrVaultIdOfItem -ItemId $id))
        }
        $script:World.Calls.Count | Should -Be 2
        $script:World.Calls[0].Path | Should -BeExactly ((Get-AsrTestId -Kind 'vault') + '/replicationMigrationItems')
    }
}

Describe 'the ids of replicated items and of migration items stay apart' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
    }

    It 'refuses <Label>, with an ArgumentException that names ItemId, and makes no call' -ForEach @(
        @{ Label = 'a replicated item id given to the reader of one migration item'; Run = { param($Ctx) Get-AsrMigrationItem -Context $Ctx -VaultId (Get-AsrTestId -Kind 'vault') -ItemId (Get-AsrTestId -Kind 'item') } }
        @{ Label = 'a replicated item id given to the reader of the recovery points of a migration item'; Run = { param($Ctx) Get-AsrMigrationRecoveryPoint -Context $Ctx -ItemId (Get-AsrTestId -Kind 'item') } }
        @{ Label = 'a migration item id given to the reader of one replicated item'; Run = { param($Ctx) Get-AsrReplicatedItem -Context $Ctx -VaultId (Get-AsrTestId -Kind 'vault') -ItemId (Get-AsrTestId -Kind 'migrationItem') } }
        @{ Label = 'a migration item id given to the reader of the recovery points of a replicated item'; Run = { param($Ctx) Get-AsrRecoveryPoint -Context $Ctx -ItemId (Get-AsrTestId -Kind 'migrationItem') } }
    ) {
        $failure = Get-Failure { @(& $Run $script:Context) }
        $failure.Exception | Should -BeOfType ([System.ArgumentException])
        $failure.Exception.ParamName | Should -BeExactly 'ItemId'
        $script:World.Calls.Count | Should -Be 0
    }
}

Describe 'Get-AsrMigrationItem reads one item by its id' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
        $script:Vault = Get-AsrTestId -Kind 'vault'
        $script:Item = Get-AsrTestId -Kind 'migrationItem'
    }

    It 'refuses an item of the vault <Other>, whose name only starts like the name of the vault, and makes no call' -ForEach @(@{ Other = 'rsv-test-011' }, @{ Other = 'rsv-test-01-x' }, @{ Other = 'rsv-test-01x' }) {
        $item = $script:Item.Replace('rsv-test-01', $Other)
        $item | Should -Not -BeExactly $script:Item
        $failure = Get-Failure { Get-AsrMigrationItem -Context $script:Context -VaultId $script:Vault -ItemId $item }
        $failure.Exception | Should -BeOfType ([System.ArgumentException])
        $failure.Exception.ParamName | Should -BeExactly 'ItemId'
        $failure.Exception.Message | Should -BeLike 'The item does not belong to the vault.*'
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses an item of another vault and makes no call' {
        $failure = Get-Failure { Get-AsrMigrationItem -Context $script:Context -VaultId $script:Vault.Replace('rsv-test-01', 'rsv-test-02') -ItemId $script:Item }
        $failure.Exception | Should -BeOfType ([System.ArgumentException])
        $failure.Exception.ParamName | Should -BeExactly 'ItemId'
        $script:World.Calls.Count | Should -Be 0
    }

    It 'compares the vault of the item with the vault without regard to letter case' {
        Use-Answer -World $script:World -Path $script:Item -Body (Get-DocMigrationItem)
        $upper = $script:Vault.Replace('/resourceGroups/', '/RESOURCEGROUPS/').Replace('/vaults/rsv-test-01', '/VAULTS/RSV-TEST-01')
        (Get-AsrMigrationItem -Context $script:Context -VaultId $upper -ItemId $script:Item).Name | Should -BeExactly 'virtualmachine1'
        $script:World.Calls.Count | Should -Be 1
    }

    It 'returns the summary of the one item that the service answers, reading that id and no list' {
        Use-Answer -World $script:World -Path $script:Item -Body (Get-DocMigrationItem)
        $summary = Get-AsrMigrationItem -Context $script:Context -VaultId $script:Vault -ItemId $script:Item
        $summary.Name | Should -BeExactly 'virtualmachine1'
        $summary.MigrationState | Should -BeExactly 'Replicating'
        @($summary).Count | Should -Be 1
        $script:World.Calls.Count | Should -Be 1
        $script:World.Calls[0].Path | Should -BeExactly $script:Item
    }
}

Describe 'Get-AsrReplicationAppliance: the summaries (Q-a1 to Q-a3)' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
        $script:Vault = Get-AsrTestId -Kind 'vault'
        $script:read = { param($Body) Read-Fake -Reader 'Get-AsrReplicationAppliance' -Body $Body }
    }

    It 'reads the Learn sample of the list (Q-a3), whose one item holds no appliance, as no summary' {
        $body = @{ value = @(@{ properties = @{ providerSpecificDetails = @{ appliances = @(); instanceType = 'InMageRcm' } } }) }
        @(& $read $body).Count | Should -Be 0
    }

    It 'reads every member that the quotes give of one appliance (Q-a2)' {
        $items = @(& $read @{ value = @((Get-DocApplianceItem -Appliance @((Get-DocAppliance)))) })
        $items.Count | Should -Be 1
        $appliance = $items[0]
        $appliance.Id | Should -BeExactly 'id-of-appliance-test-01'
        $appliance.Name | Should -BeExactly 'appliance-test-01'
        $appliance.InstanceType | Should -BeExactly 'InMageRcm'
        $appliance.Dra.Health | Should -BeExactly 'Normal'
        $appliance.Dra.LastHeartbeatUtc | Should -Be ([datetime]::new(2026, 11, 9, 10, 15, 30, [System.DateTimeKind]::Utc))
        $appliance.Dra.LastHeartbeatUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $appliance.Dra.Version | Should -BeExactly '9.9.1'
        @($appliance.Dra.Errors).Count | Should -Be 1
        $appliance.Dra.Errors[0].Code | Should -BeExactly 'DraError1'
        $appliance.Dra.Errors[0].Level | Should -BeExactly 'Warning'
        $appliance.ProcessServer.Health | Should -BeExactly 'Warning'
        $appliance.ProcessServer.LastHeartbeatUtc | Should -Be ([datetime]::new(2026, 11, 9, 10, 16, 0, [System.DateTimeKind]::Utc))
        $appliance.ProcessServer.Version | Should -BeExactly '9.9.2'
        $appliance.ProcessServer.DiskUsageStatus | Should -BeExactly 'Healthy'
        $appliance.ProcessServer.MemoryUsageStatus | Should -BeExactly 'Warning'
        $appliance.ProcessServer.ProcessorUsageStatus | Should -BeExactly 'Critical'
        $appliance.ProcessServer.SystemLoad | Should -Be 7
        $appliance.ProcessServer.SystemLoadStatus | Should -BeExactly 'Unknown'
        $appliance.ProcessServer.ThroughputStatus | Should -BeExactly 'Healthy'
        @($appliance.ProcessServer.Errors).Count | Should -Be 0
    }

    It 'returns the members of the summary in this order, and no other' {
        $appliance = @(& $read @{ value = @((Get-DocApplianceItem -Appliance @((Get-DocAppliance)))) })[0]
        @($appliance.PSObject.Properties.Name) | Should -Be @('Id', 'Name', 'InstanceType', 'Dra', 'ProcessServer')
        @($appliance.Dra.PSObject.Properties.Name) | Should -Be @('Health', 'LastHeartbeatUtc', 'Version', 'Errors')
        @($appliance.ProcessServer.PSObject.Properties.Name) | Should -Be @('Health', 'LastHeartbeatUtc', 'Version', 'DiskUsageStatus', 'MemoryUsageStatus', 'ProcessorUsageStatus', 'SystemLoad', 'SystemLoadStatus', 'ThroughputStatus', 'Errors')
        @($appliance.Dra.Errors[0].PSObject.Properties.Name) | Should -Be @('Code', 'Level')
    }

    It 'flattens the appliances of every item of every page, in order' {
        Use-Page -World $script:World -Path ($script:Vault + '/replicationAppliances') -Page @(
            @{ value = @((Get-DocApplianceItem -Appliance @((Get-DocAppliance -Name 'a-1'), (Get-DocAppliance -Name 'a-2'))), (Get-DocApplianceItem -Appliance @((Get-DocAppliance -Name 'b-1')))) }
            @{ value = @((Get-DocApplianceItem -Appliance @()), (Get-DocApplianceItem -Appliance @((Get-DocAppliance -Name 'c-1')))) }
        )
        @(Get-AsrReplicationAppliance -Context $script:Context -VaultId $script:Vault).Name | Should -Be @('a-1', 'a-2', 'b-1', 'c-1')
    }

    It 'reads the appliances of an item whose type is <Type>: <Outcome>' -ForEach @(
        @{ Type = 'InMageRcm'; Expected = 1; Outcome = 'the one documented type' }
        @{ Type = 'inmagercm'; Expected = 1; Outcome = 'in another letter case' }
        @{ Type = 'INMAGERCM'; Expected = 1; Outcome = 'in capitals' }
        @{ Type = 'InMageAzureV2'; Expected = 0; Outcome = 'another type' }
        @{ Type = 'VMwareCbt'; Expected = 0; Outcome = 'another type' }
        @{ Type = ''; Expected = 0; Outcome = 'no type' }
        @{ Type = 'InMageRcm '; Expected = 0; Outcome = 'a type with a space after it' }
        @{ Type = ('InMageRcm' + [char]0x200B); Expected = 0; Outcome = 'a type with a zero-width space' }
        @{ Type = ('InMageRcm' + [char]0x00AD); Expected = 0; Outcome = 'a type with a soft hyphen' }
    ) {
        $items = @(& $read @{ value = @((Get-DocApplianceItem -Appliance @((Get-DocAppliance)) -InstanceType $Type)) })
        $items.Count | Should -Be $Expected
    }

    It 'reads no appliance of an item whose instanceType is <Label>' -ForEach @(
        @{ Label = 'missing'; Details = @{ appliances = @(@{ id = 'x'; name = 'y' }) } }
        @{ Label = 'null'; Details = @{ appliances = @(@{ id = 'x'; name = 'y' }); instanceType = $null } }
        @{ Label = 'a number'; Details = @{ appliances = @(@{ id = 'x'; name = 'y' }); instanceType = 5 } }
        @{ Label = 'a list'; Details = @{ appliances = @(@{ id = 'x'; name = 'y' }); instanceType = @('InMageRcm') } }
    ) {
        @(& $read @{ value = @(@{ properties = @{ providerSpecificDetails = $Details } }) }).Count | Should -Be 0
    }

    It 'reads no appliance of an item whose appliances member is <Label>' -ForEach @(
        @{ Label = 'missing'; Details = @{ instanceType = 'InMageRcm' } }
        @{ Label = 'null'; Details = @{ instanceType = 'InMageRcm'; appliances = $null } }
        @{ Label = 'a text'; Details = @{ instanceType = 'InMageRcm'; appliances = 'text' } }
        @{ Label = 'a number'; Details = @{ instanceType = 'InMageRcm'; appliances = 5 } }
        @{ Label = 'an object'; Details = @{ instanceType = 'InMageRcm'; appliances = @{ id = 'x'; name = 'y' } } }
    ) {
        @(& $read @{ value = @(@{ properties = @{ providerSpecificDetails = $Details } }) }).Count | Should -Be 0
    }

    It 'reads no appliance of an item whose <Label> is not the object that the quotes describe' -ForEach @(
        @{ Label = 'properties is a text'; Item = @{ properties = 'text' } }
        @{ Label = 'properties is a list'; Item = @{ properties = @(1, 2) } }
        @{ Label = 'providerSpecificDetails is a text'; Item = @{ properties = @{ providerSpecificDetails = 'InMageRcm' } } }
        @{ Label = 'providerSpecificDetails is null'; Item = @{ properties = @{ providerSpecificDetails = $null } } }
        @{ Label = 'body is empty'; Item = @{} }
    ) {
        @(& $read @{ value = @($Item) }).Count | Should -Be 0
    }

    It 'reads an item that is <Label> as no appliance' -ForEach @(
        @{ Label = 'null'; Item = $null }, @{ Label = 'a text'; Item = 'text' }, @{ Label = 'a number'; Item = 7 }, @{ Label = 'an empty list'; Item = @() }
    ) {
        @(& $read @{ value = @($Item) }).Count | Should -Be 0
    }

    It 'reads an appliance entry that is <Label> as one summary with empty members' -ForEach $script:OddEntryCase {
        $items = @(& $read @{ value = @((Get-DocApplianceItem -Appliance @(, $Entry))) })
        $items.Count | Should -Be 1
        @(Get-NonEmptyMember -Summary $items[0] -Except @{ InstanceType = 'InMageRcm' }).Count | Should -Be 0
        @($items[0].PSObject.Properties.Name) | Should -Be @('Id', 'Name', 'InstanceType', 'Dra', 'ProcessServer')
    }

    It 'reads a dra and a processServer that are <Label> as empty members' -ForEach @(
        @{ Label = 'missing'; Appliance = @{ id = 'x'; name = 'y' } }
        @{ Label = 'null'; Appliance = @{ id = 'x'; name = 'y'; dra = $null; processServer = $null } }
        @{ Label = 'texts'; Appliance = @{ id = 'x'; name = 'y'; dra = 'text'; processServer = 'text' } }
        @{ Label = 'lists'; Appliance = @{ id = 'x'; name = 'y'; dra = @(1); processServer = @(1) } }
    ) {
        $items = @(& $read @{ value = @((Get-DocApplianceItem -Appliance @($Appliance))) })
        $items.Count | Should -Be 1
        @(Get-NonEmptyMember -Summary $items[0] -Except @{ InstanceType = 'InMageRcm'; Id = 'x'; Name = 'y' }).Count | Should -Be 0
        @($items[0].Dra.PSObject.Properties.Name) | Should -Be @('Health', 'LastHeartbeatUtc', 'Version', 'Errors')
        @($items[0].ProcessServer.PSObject.Properties.Name).Count | Should -Be 10
    }

    It 'reads a member that holds another type than the quotes give as empty, never as a guess' {
        $odd = @{
            id            = 5
            name          = @('x')
            dra           = @{ health = 5; healthErrors = 'oops'; lastHeartbeatUtc = 'yesterday'; version = @('1') }
            processServer = @{ health = $true; healthErrors = 5; lastHeartbeatUtc = 12; version = 4; diskUsageStatus = 1; memoryUsageStatus = @(); processorUsageStatus = @{}; systemLoad = '7'; systemLoadStatus = 2; throughputStatus = $false }
        }
        $items = @(& $read @{ value = @((Get-DocApplianceItem -Appliance @($odd))) })
        $items.Count | Should -Be 1
        @(Get-NonEmptyMember -Summary $items[0] -Except @{ InstanceType = 'InMageRcm' }).Count | Should -Be 0
    }

    It 'reads an instant with no zone, or that is no instant, as null' -ForEach @(
        @{ Text = '2026-11-09T10:15:30' }, @{ Text = '2026-11-09' }, @{ Text = 'yesterday' }, @{ Text = '' }
    ) {
        $appliance = Get-DocAppliance
        $appliance.dra.lastHeartbeatUtc = $Text
        $appliance.processServer.lastHeartbeatUtc = $Text
        $item = @(& $read @{ value = @((Get-DocApplianceItem -Appliance @($appliance))) })[0]
        $item.Dra.LastHeartbeatUtc | Should -BeNullOrEmpty
        $item.ProcessServer.LastHeartbeatUtc | Should -BeNullOrEmpty
    }

    It 'reads an instant with an offset as the same instant in UTC' {
        $appliance = Get-DocAppliance
        $appliance.dra.lastHeartbeatUtc = '2026-11-09T12:15:30+02:00'
        $item = @(& $read @{ value = @((Get-DocApplianceItem -Appliance @($appliance))) })[0]
        $item.Dra.LastHeartbeatUtc | Should -Be ([datetime]::new(2026, 11, 9, 10, 15, 30, [System.DateTimeKind]::Utc))
        $item.Dra.LastHeartbeatUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
    }

    It 'reads the system load <Load> as <Expected>' -ForEach @(
        @{ Load = 7; Expected = 7 }, @{ Load = 0; Expected = 0 }, @{ Load = 3000000000; Expected = 3000000000 }, @{ Load = 7.5; Expected = 7.5 }
        @{ Load = -1; Expected = $null }, @{ Load = '7'; Expected = $null }, @{ Load = $true; Expected = $null }, @{ Load = $null; Expected = $null }
    ) {
        $appliance = Get-DocAppliance
        $appliance.processServer.systemLoad = $Load
        $item = @(& $read @{ value = @((Get-DocApplianceItem -Appliance @($appliance))) })[0]
        if ($null -eq $Expected) { $item.ProcessServer.SystemLoad | Should -BeNullOrEmpty } else { $item.ProcessServer.SystemLoad | Should -Be $Expected }
    }

    It 'passes the word <Word> of ProtectionHealth through as it came' -ForEach @(
        @{ Word = 'None' }, @{ Word = 'Normal' }, @{ Word = 'Warning' }, @{ Word = 'Critical' }, @{ Word = 'AWordThatNoPageLists' }
    ) {
        $appliance = Get-DocAppliance
        $appliance.dra.health = $Word
        $appliance.processServer.health = $Word
        $item = @(& $read @{ value = @((Get-DocApplianceItem -Appliance @($appliance))) })[0]
        $item.Dra.Health | Should -BeExactly $Word
        $item.ProcessServer.Health | Should -BeExactly $Word
    }

    It 'passes the word <Word> of RcmComponentStatus through as it came, in each of the five statuses' -ForEach @(
        @{ Word = 'Healthy' }, @{ Word = 'Warning' }, @{ Word = 'Critical' }, @{ Word = 'Unknown' }, @{ Word = 'AWordThatNoPageLists' }
    ) {
        $appliance = Get-DocAppliance
        foreach ($member in @('diskUsageStatus', 'memoryUsageStatus', 'processorUsageStatus', 'systemLoadStatus', 'throughputStatus')) { $appliance.processServer[$member] = $Word }
        $server = @(& $read @{ value = @((Get-DocApplianceItem -Appliance @($appliance))) })[0].ProcessServer
        foreach ($member in @('DiskUsageStatus', 'MemoryUsageStatus', 'ProcessorUsageStatus', 'SystemLoadStatus', 'ThroughputStatus')) { $server.$member | Should -BeExactly $Word }
    }

    It 'keeps every health error in order, reads its code and level, and never its message, and an entry that is not an object is an empty entry' {
        $appliance = Get-DocAppliance
        $appliance.dra.healthErrors = @((Get-DocHealthError -Code 'E1' -Level 'Error'), 'text', $null, 5, @{ errorCode = 7; errorLevel = @('x') }, (Get-DocHealthError -Code 'E2' -Level 'Warning'))
        $item = @(& $read @{ value = @((Get-DocApplianceItem -Appliance @($appliance))) })[0]
        $errors = @($item.Dra.Errors)
        $errors.Count | Should -Be 6
        @($errors | ForEach-Object { $_.Code }) | Should -Be @('E1', '', '', '', '', 'E2')
        @($errors | ForEach-Object { $_.Level }) | Should -Be @('Error', '', '', '', '', 'Warning')
        (ConvertTo-Json -InputObject $item -Depth 6) | Should -Not -Match 'message-that-no-summary-reads'
    }
}

Describe 'Get-AsrRecoveryServicesProvider: the summaries (Q-b1 to Q-b3)' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
        $script:Vault = Get-AsrTestId -Kind 'vault'
        $script:read = { param($Body) Read-Fake -Reader 'Get-AsrRecoveryServicesProvider' -Body $Body }
    }

    It 'reads the members of the Learn sample of the list (Q-b3) and nothing else' {
        $sample = @{ properties = @{ connectionStatus = 'Connected'; fabricType = 'HyperVSite'; lastHeartBeat = '2017-04-27T09:06:38.2728455Z'; providerVersion = '5.1.2250.0'; providerVersionState = 'Latest'; serverVersion = '3.2.7510.0' } }
        $items = @(& $read @{ value = @($sample) })
        $items.Count | Should -Be 1
        $provider = $items[0]
        $provider.ConnectionStatus | Should -BeExactly 'Connected'
        $provider.FabricType | Should -BeExactly 'HyperVSite'
        $provider.LastHeartbeatUtc.ToString('yyyy-MM-ddTHH:mm:ss.fffffffZ', [cultureinfo]::InvariantCulture) | Should -BeExactly '2017-04-27T09:06:38.2728455Z'
        $provider.LastHeartbeatUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $provider.ProviderVersion | Should -BeExactly '5.1.2250.0'
        $provider.ProviderVersionState | Should -BeExactly 'Latest'
        $provider.ServerVersion | Should -BeExactly '3.2.7510.0'
        (@(Get-NonEmptyMember -Summary $provider) | Sort-Object) | Should -Be @('ConnectionStatus', 'FabricType', 'LastHeartbeatUtc', 'ProviderVersion', 'ProviderVersionState', 'ServerVersion')
    }

    It 'reads every member that the quotes give of one provider (Q-b2)' {
        $provider = @(& $read @{ value = @((Get-DocProvider)) })[0]
        $provider.Id | Should -BeExactly ((Get-AsrTestId -Kind 'vault') + '/replicationFabrics/asr-fabric-west/replicationRecoveryServicesProviders/provider-test-01')
        $provider.Name | Should -BeExactly 'provider-test-01'
        $provider.FriendlyName | Should -BeExactly 'friendly-test-01'
        $provider.MachineName | Should -BeExactly 'machine-test-01'
        $provider.DraIdentifier | Should -BeExactly 'dra-id-test-1'
        $provider.FabricType | Should -BeExactly 'HyperVSite'
        $provider.ConnectionStatus | Should -BeExactly 'Connected'
        $provider.LastHeartbeatUtc | Should -Be ([datetime]::new(2017, 4, 27, 9, 6, 38, [System.DateTimeKind]::Utc).AddTicks(2728455))
        $provider.ProviderVersion | Should -BeExactly '5.1.2250.0'
        $provider.ProviderVersionState | Should -BeExactly 'Latest'
        $provider.ProviderVersionExpiryUtc | Should -Be ([datetime]::new(2027, 1, 2, 3, 4, 6, [System.DateTimeKind]::Utc))
        $provider.ProviderVersionExpiryUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $provider.VersionDetails.Status | Should -BeExactly 'Supported'
        $provider.VersionDetails.Version | Should -BeExactly '5.1.3000.0'
        $provider.VersionDetails.ExpiryUtc | Should -Be ([datetime]::new(2027, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc))
        $provider.ServerVersion | Should -BeExactly '3.2.7510.0'
        $provider.ProtectedItemCount | Should -Be 3
        $provider.AllowedScenarios | Should -Be @('ScenarioWord1', 'ScenarioWord2')
        ($provider.AllowedScenarios -is [string[]]) | Should -BeTrue
        @($provider.HealthErrors).Count | Should -Be 1
        $provider.HealthErrors[0].Code | Should -BeExactly 'ProviderError1'
        $provider.HealthErrors[0].Level | Should -BeExactly 'Error'
    }

    It 'returns the members of the summary in this order, and no other' {
        $provider = @(& $read @{ value = @((Get-DocProvider)) })[0]
        @($provider.PSObject.Properties.Name) | Should -Be @('Id', 'Name', 'FriendlyName', 'MachineName', 'DraIdentifier', 'FabricType', 'ConnectionStatus', 'LastHeartbeatUtc', 'ProviderVersion', 'ProviderVersionState', 'ProviderVersionExpiryUtc', 'VersionDetails', 'ServerVersion', 'ProtectedItemCount', 'AllowedScenarios', 'HealthErrors')
        @($provider.VersionDetails.PSObject.Properties.Name) | Should -Be @('Status', 'Version', 'ExpiryUtc')
        @($provider.HealthErrors[0].PSObject.Properties.Name) | Should -Be @('Code', 'Level')
    }

    It 'finds the heartbeat in the member <Name>, in any letter case' -ForEach @(@{ Name = 'lastHeartBeat' }, @{ Name = 'lastHeartbeat' }, @{ Name = 'LASTHEARTBEAT' }) {
        $provider = Get-DocProvider
        $provider.properties.Remove('lastHeartBeat')
        $provider.properties[$Name] = '2026-11-09T08:00:00Z'
        @(& $read @{ value = @($provider) })[0].LastHeartbeatUtc | Should -Be ([datetime]::new(2026, 11, 9, 8, 0, 0, [System.DateTimeKind]::Utc))
    }

    It 'passes the word <Word> of AgentVersionStatus through as it came' -ForEach @(
        @{ Word = 'Supported' }, @{ Word = 'NotSupported' }, @{ Word = 'Deprecated' }, @{ Word = 'UpdateRequired' }, @{ Word = 'SecurityUpdateRequired' }, @{ Word = 'AWordThatNoPageLists' }
    ) {
        $provider = Get-DocProvider
        $provider.properties.providerVersionDetails.status = $Word
        @(& $read @{ value = @($provider) })[0].VersionDetails.Status | Should -BeExactly $Word
    }

    It 'passes the plain words <Connection> and <State> through as they came, for the two members that no page lists' -ForEach @(
        @{ Connection = 'Connected'; State = 'Latest' }, @{ Connection = 'Disconnected'; State = 'Outdated' }, @{ Connection = 'AWordThatNoPageLists'; State = 'AnotherWord' }
    ) {
        $provider = Get-DocProvider
        $provider.properties.connectionStatus = $Connection
        $provider.properties.providerVersionState = $State
        $item = @(& $read @{ value = @($provider) })[0]
        $item.ConnectionStatus | Should -BeExactly $Connection
        $item.ProviderVersionState | Should -BeExactly $State
    }

    It 'reads the protected item count <Number> as <Expected>' -ForEach @(
        @{ Number = 3; Expected = 3 }, @{ Number = 0; Expected = 0 }, @{ Number = 2147483647; Expected = 2147483647 }, @{ Number = 2147483648; Expected = $null }
        @{ Number = -1; Expected = $null }, @{ Number = 3.5; Expected = $null }, @{ Number = '3'; Expected = $null }, @{ Number = $true; Expected = $null }, @{ Number = $null; Expected = $null }
    ) {
        $provider = Get-DocProvider
        $provider.properties.protectedItemCount = $Number
        $item = @(& $read @{ value = @($provider) })[0]
        if ($null -eq $Expected) { $item.ProtectedItemCount | Should -BeNullOrEmpty } else { $item.ProtectedItemCount | Should -Be $Expected }
    }

    It 'reads the allowed scenarios <Label> as <Expected>' -ForEach @(
        @{ Label = 'of text entries'; Value = @('A', 'B'); Expected = @('A', 'B') }
        @{ Label = 'with an entry that is not a text or is empty'; Value = @('A', 5, $null, '', @('x'), 'B'); Expected = @('A', 'B') }
        @{ Label = 'that are a text'; Value = 'A'; Expected = @() }
        @{ Label = 'that are an object'; Value = @{ a = 'A' }; Expected = @() }
        @{ Label = 'that are null'; Value = $null; Expected = @() }
        @{ Label = 'that are an empty list'; Value = @(); Expected = @() }
    ) {
        $provider = Get-DocProvider
        $provider.properties.allowedScenarios = $Value
        $item = @(& $read @{ value = @($provider) })[0]
        @($item.AllowedScenarios).Count | Should -Be $Expected.Count
        if ($Expected.Count -gt 0) { $item.AllowedScenarios | Should -Be $Expected }
        ($item.AllowedScenarios -is [string[]]) | Should -BeTrue
    }

    It 'reads a member that holds another type than the quotes give as empty, never as a guess' {
        $odd = @{
            id         = 5
            name       = $true
            properties = @{
                allowedScenarios = 'x'; connectionStatus = 7; draIdentifier = @('x'); fabricType = $false; friendlyName = @{}; healthErrorDetails = 'oops'; lastHeartBeat = 'yesterday'; machineName = 5
                protectedItemCount = '3'; providerVersion = 1.5; providerVersionDetails = 'v'; providerVersionExpiryDate = 12; providerVersionState = @(); serverVersion = $null
            }
        }
        $items = @(& $read @{ value = @($odd) })
        $items.Count | Should -Be 1
        @(Get-NonEmptyMember -Summary $items[0]).Count | Should -Be 0
    }

    It 'reads a providerVersionDetails whose members have another type than the quotes give as empty' {
        $provider = Get-DocProvider
        $provider.properties.providerVersionDetails = @{ expiryDate = 'tomorrow'; status = 5; version = @('1') }
        $item = @(& $read @{ value = @($provider) })[0]
        @(Get-NonEmptyMember -Summary $item.VersionDetails).Count | Should -Be 0
    }

    It 'reads no instant with no zone' {
        $provider = Get-DocProvider
        $provider.properties.lastHeartBeat = '2026-11-09T08:00:00'
        $provider.properties.providerVersionExpiryDate = '2027-01-02'
        $provider.properties.providerVersionDetails.expiryDate = '2027-01-02T03:04:05'
        $item = @(& $read @{ value = @($provider) })[0]
        $item.LastHeartbeatUtc | Should -BeNullOrEmpty
        $item.ProviderVersionExpiryUtc | Should -BeNullOrEmpty
        $item.VersionDetails.ExpiryUtc | Should -BeNullOrEmpty
    }

    It 'reads a provider entry that is <Label> as one summary with empty members' -ForEach $script:OddEntryCase {
        $items = @(& $read @{ value = @(, $Entry) })
        $items.Count | Should -Be 1
        @(Get-NonEmptyMember -Summary $items[0]).Count | Should -Be 0
        @($items[0].PSObject.Properties.Name).Count | Should -Be 16
    }

    It 'keeps the entries that are not objects, one summary for each entry of the list, in order' {
        $items = @(& $read @{ value = @((Get-DocProvider -Name 'first'), $null, 'text', (Get-DocProvider -Name 'last')) })
        $items.Count | Should -Be 4
        @($items | ForEach-Object { $_.Name }) | Should -Be @('first', '', '', 'last')
    }
}

Describe 'Get-AsrReplicationFabric: the summaries (Q-c1 to Q-c5)' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
        $script:Vault = Get-AsrTestId -Kind 'vault'
        $script:read = { param($Body) Read-Fake -Reader 'Get-AsrReplicationFabric' -Body $Body }
    }

    It 'reads the Learn sample of the list (Q-c5), a Hyper-V site, as the type, the kind and the health and nothing else' {
        $sample = @{ properties = @{ customDetails = @{ instanceType = 'HyperVSite' }; health = 'Normal'; healthErrorDetails = @() } }
        $items = @(& $read @{ value = @($sample) })
        $items.Count | Should -Be 1
        $fabric = $items[0]
        $fabric.InstanceType | Should -BeExactly 'HyperVSite'
        $fabric.Kind | Should -BeExactly 'hyperv'
        $fabric.Health | Should -BeExactly 'Normal'
        (@(Get-NonEmptyMember -Summary $fabric) | Sort-Object) | Should -Be @('Health', 'InstanceType', 'Kind')
        $fabric.RcmProxyCount | Should -BeNullOrEmpty
    }

    It 'reads every member that the quotes give of the classic fabric, the VMware details (Q-c3)' {
        $fabric = @(& $read @{ value = @((Get-DocFabric -Name 'classic-1' -Custom (Get-DocClassicDetail))) })[0]
        $fabric.Id | Should -BeExactly ((Get-AsrTestId -Kind 'vault') + '/replicationFabrics/classic-1')
        $fabric.Name | Should -BeExactly 'classic-1'
        $fabric.InstanceType | Should -BeExactly 'VMware'
        $fabric.Kind | Should -BeExactly 'vmware-classic'
        $fabric.Health | Should -BeExactly 'Normal'
        $fabric.LastHeartbeatUtc | Should -Be ([datetime]::new(2026, 11, 9, 9, 0, 0, [System.DateTimeKind]::Utc))
        $fabric.LastHeartbeatUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $fabric.AgentExpiryUtc | Should -Be ([datetime]::new(2027, 2, 3, 4, 5, 6, [System.DateTimeKind]::Utc))
        $fabric.VersionStatus | Should -BeExactly 'StatusWordD'
        $fabric.SystemLoadStatus | Should -BeExactly 'StatusWordC'
        @($fabric.ClassicProcessServers).Count | Should -Be 2
        $fabric.ClassicProcessServers[0].Health | Should -BeExactly 'Normal'
        @($fabric.ClassicProcessServers[0].Errors).Count | Should -Be 0
        $fabric.ClassicProcessServers[0].LastHeartbeatUtc | Should -Be ([datetime]::new(2026, 11, 9, 9, 2, 0, [System.DateTimeKind]::Utc))
        $fabric.ClassicProcessServers[0].VersionStatus | Should -BeExactly 'StatusWordA'
        $fabric.ClassicProcessServers[1].Health | Should -BeExactly 'Critical'
        $fabric.ClassicProcessServers[1].Errors[0].Code | Should -BeExactly 'ProcessError1'
        $fabric.ClassicProcessServers[1].Errors[0].Level | Should -BeExactly 'Error'
        $fabric.ClassicProcessServers[1].LastHeartbeatUtc | Should -Be ([datetime]::new(2026, 11, 9, 9, 3, 0, [System.DateTimeKind]::Utc))
        $fabric.ClassicProcessServers[1].VersionStatus | Should -BeExactly 'StatusWordB'
        @($fabric.MasterTargetServers).Count | Should -Be 1
        $fabric.MasterTargetServers[0].Errors[0].Code | Should -BeExactly 'MasterError1'
        $fabric.MasterTargetServers[0].LastHeartbeatUtc | Should -Be ([datetime]::new(2026, 11, 9, 9, 1, 0, [System.DateTimeKind]::Utc))
        @($fabric.Dras).Count | Should -Be 0
        @($fabric.RcmProcessServers).Count | Should -Be 0
        $fabric.RcmProxyCount | Should -BeNullOrEmpty
    }

    It 'reads every member that the quotes give of the modernized fabric, the InMageRcm details (Q-c4)' {
        $fabric = @(& $read @{ value = @((Get-DocFabric -Name 'modern-1' -Custom (Get-DocModernizedDetail))) })[0]
        $fabric.InstanceType | Should -BeExactly 'InMageRcm'
        $fabric.Kind | Should -BeExactly 'vmware-modernized'
        @($fabric.Dras).Count | Should -Be 1
        $fabric.Dras[0].Health | Should -BeExactly 'Normal'
        $fabric.Dras[0].LastHeartbeatUtc | Should -Be ([datetime]::new(2026, 11, 9, 10, 15, 30, [System.DateTimeKind]::Utc))
        $fabric.Dras[0].Version | Should -BeExactly '9.9.1'
        $fabric.Dras[0].Errors[0].Code | Should -BeExactly 'DraError1'
        @($fabric.RcmProcessServers).Count | Should -Be 1
        $server = $fabric.RcmProcessServers[0]
        $server.Health | Should -BeExactly 'Warning'
        $server.LastHeartbeatUtc | Should -Be ([datetime]::new(2026, 11, 9, 10, 16, 0, [System.DateTimeKind]::Utc))
        $server.Version | Should -BeExactly '9.9.2'
        $server.DiskUsageStatus | Should -BeExactly 'Healthy'
        $server.MemoryUsageStatus | Should -BeExactly 'Warning'
        $server.ProcessorUsageStatus | Should -BeExactly 'Critical'
        $server.SystemLoad | Should -Be 7
        $server.SystemLoadStatus | Should -BeExactly 'Unknown'
        $server.ThroughputStatus | Should -BeExactly 'Healthy'
        $fabric.RcmProxyCount | Should -Be 2
        $fabric.LastHeartbeatUtc | Should -BeNullOrEmpty
        $fabric.AgentExpiryUtc | Should -BeNullOrEmpty
        $fabric.VersionStatus | Should -BeExactly ''
        $fabric.SystemLoadStatus | Should -BeExactly ''
        @($fabric.ClassicProcessServers).Count | Should -Be 0
        @($fabric.MasterTargetServers).Count | Should -Be 0
    }

    It 'returns the members of the summary and of its parts in this order, and no other' {
        $classic = @(& $read @{ value = @((Get-DocFabric -Custom (Get-DocClassicDetail))) })[0]
        @($classic.PSObject.Properties.Name) | Should -Be @('Id', 'Name', 'InstanceType', 'Kind', 'Health', 'HealthErrors', 'LastHeartbeatUtc', 'AgentExpiryUtc', 'VersionStatus', 'SystemLoadStatus', 'ClassicProcessServers', 'MasterTargetServers', 'Dras', 'RcmProcessServers', 'RcmProxyCount')
        @($classic.ClassicProcessServers[0].PSObject.Properties.Name) | Should -Be @('Health', 'Errors', 'LastHeartbeatUtc', 'VersionStatus')
        @($classic.MasterTargetServers[0].PSObject.Properties.Name) | Should -Be @('Errors', 'LastHeartbeatUtc')
        $modernized = @(& $read @{ value = @((Get-DocFabric -Custom (Get-DocModernizedDetail))) })[0]
        @($modernized.Dras[0].PSObject.Properties.Name) | Should -Be @('Health', 'LastHeartbeatUtc', 'Version', 'Errors')
        @($modernized.RcmProcessServers[0].PSObject.Properties.Name) | Should -Be @('Health', 'LastHeartbeatUtc', 'Version', 'DiskUsageStatus', 'MemoryUsageStatus', 'ProcessorUsageStatus', 'SystemLoad', 'SystemLoadStatus', 'ThroughputStatus', 'Errors')
    }

    It 'maps the fabric type <Type> to the kind <Kind>, and keeps the type that the service sent' -ForEach @(
        @{ Type = 'Azure'; Kind = 'azure' }, @{ Type = 'HyperVSite'; Kind = 'hyperv' }, @{ Type = 'InMageRcm'; Kind = 'vmware-modernized' }, @{ Type = 'VMware'; Kind = 'vmware-classic' }, @{ Type = 'VMM'; Kind = 'vmm' }
        @{ Type = 'VMwareV2'; Kind = 'other' }, @{ Type = 'AzStackHCI'; Kind = 'other' }, @{ Type = 'Something'; Kind = 'other' }, @{ Type = ''; Kind = 'other' }
        @{ Type = 'vmware'; Kind = 'vmware-classic' }, @{ Type = 'INMAGERCM'; Kind = 'vmware-modernized' }, @{ Type = 'azure'; Kind = 'azure' }, @{ Type = 'hypervsite'; Kind = 'hyperv' }, @{ Type = 'vmm'; Kind = 'vmm' }
        @{ Type = 'VMware '; Kind = 'other' }, @{ Type = ('VMware' + [char]0x200B); Kind = 'other' }, @{ Type = ('InMageRcm' + [char]0x00AD); Kind = 'other' }, @{ Type = ('Azure' + [char]0x200B); Kind = 'other' }
    ) {
        $fabric = @(& $read @{ value = @((Get-DocFabric -Custom @{ instanceType = $Type })) })[0]
        [string]::Equals($fabric.InstanceType, $Type, [System.StringComparison]::Ordinal) | Should -BeTrue
        $fabric.Kind | Should -BeExactly $Kind
    }

    It 'reads the members of the classic details only for the type VMware, and those of the modernized details only for InMageRcm' {
        $classic = Get-DocClassicDetail
        $classic.dras = @((Get-DocDra))
        $classic.rcmProxies = @(@{}, @{})
        $fromClassic = @(& $read @{ value = @((Get-DocFabric -Custom $classic)) })[0]
        @($fromClassic.Dras).Count | Should -Be 0
        $fromClassic.RcmProxyCount | Should -BeNullOrEmpty
        @($fromClassic.ClassicProcessServers).Count | Should -Be 2
        @($fromClassic.RcmProcessServers).Count | Should -Be 0
        $modernized = Get-DocModernizedDetail
        $modernized.lastHeartbeat = '2026-11-09T09:00:00Z'
        $modernized.agentExpiryDate = '2027-02-03T04:05:06Z'
        $modernized.versionStatus = 'StatusWordD'
        $modernized.systemLoadStatus = 'StatusWordC'
        $modernized.masterTargetServers = @(@{ lastHeartbeat = '2026-11-09T09:01:00Z' })
        $fromModernized = @(& $read @{ value = @((Get-DocFabric -Custom $modernized)) })[0]
        $fromModernized.LastHeartbeatUtc | Should -BeNullOrEmpty
        $fromModernized.AgentExpiryUtc | Should -BeNullOrEmpty
        $fromModernized.VersionStatus | Should -BeExactly ''
        $fromModernized.SystemLoadStatus | Should -BeExactly ''
        @($fromModernized.MasterTargetServers).Count | Should -Be 0
        @($fromModernized.ClassicProcessServers).Count | Should -Be 0
        @($fromModernized.RcmProcessServers).Count | Should -Be 1
    }

    It 'reads no component of a fabric of the type <Type>, whose details no quote gives' -ForEach @(
        @{ Type = 'VMwareV2' }, @{ Type = 'HyperVSite' }, @{ Type = 'Azure' }, @{ Type = 'VMM' }, @{ Type = 'Something' }, @{ Type = '' }
    ) {
        $custom = @{
            instanceType = $Type; processServers = @((Get-DocProcessServer)); dras = @((Get-DocDra)); rcmProxies = @(@{}); masterTargetServers = @(@{})
            lastHeartbeat = '2026-11-09T09:00:00Z'; agentExpiryDate = '2027-02-03T04:05:06Z'; versionStatus = 'x'; systemLoadStatus = 'y'; migrationSolutionId = 'm'; vmwareSiteId = 's'
        }
        $fabric = @(& $read @{ value = @((Get-DocFabric -Custom $custom)) })[0]
        @($fabric.ClassicProcessServers).Count | Should -Be 0
        @($fabric.MasterTargetServers).Count | Should -Be 0
        @($fabric.Dras).Count | Should -Be 0
        @($fabric.RcmProcessServers).Count | Should -Be 0
        $fabric.RcmProxyCount | Should -BeNullOrEmpty
        $fabric.LastHeartbeatUtc | Should -BeNullOrEmpty
        $fabric.AgentExpiryUtc | Should -BeNullOrEmpty
        $fabric.VersionStatus | Should -BeExactly ''
        $fabric.SystemLoadStatus | Should -BeExactly ''
    }

    It 'reads a classic process server by the member names of VMwareDetails and a modernized one by its own' {
        $classic = Get-DocClassicDetail
        $classic.processServers = @(@{ health = 'Warning'; lastHeartbeatUtc = '2026-11-09T09:00:00Z'; version = '1'; versionStatus = 'StatusWordE' })
        $server = @(& $read @{ value = @((Get-DocFabric -Custom $classic)) })[0].ClassicProcessServers[0]
        $server.Health | Should -BeExactly 'Warning'
        $server.VersionStatus | Should -BeExactly 'StatusWordE'
        $server.LastHeartbeatUtc | Should -BeNullOrEmpty
        $modernized = Get-DocModernizedDetail
        $modernized.processServers = @(@{ health = 'Warning'; lastHeartbeat = '2026-11-09T09:00:00Z'; versionStatus = 'StatusWordE' })
        $rcm = @(& $read @{ value = @((Get-DocFabric -Custom $modernized)) })[0].RcmProcessServers[0]
        $rcm.Health | Should -BeExactly 'Warning'
        $rcm.LastHeartbeatUtc | Should -BeNullOrEmpty
        $rcm.Version | Should -BeExactly ''
    }

    It 'counts the proxies of a modernized fabric when the member is a list, and reads no count when it is not' -ForEach @(
        @{ Value = @(); Expected = 0 }, @{ Value = @(@{}); Expected = 1 }, @{ Value = @(@{}, 'text', $null); Expected = 3 }
        @{ Value = 'text'; Expected = $null }, @{ Value = 5; Expected = $null }, @{ Value = @{ a = 1 }; Expected = $null }, @{ Value = $null; Expected = $null }
    ) {
        $modernized = Get-DocModernizedDetail
        $modernized.rcmProxies = $Value
        $fabric = @(& $read @{ value = @((Get-DocFabric -Custom $modernized)) })[0]
        if ($null -eq $Expected) { $fabric.RcmProxyCount | Should -BeNullOrEmpty } else { $fabric.RcmProxyCount | Should -Be $Expected }
    }

    It 'reads the health <Health> as it came, and the health errors of the fabric' -ForEach @(
        @{ Health = 'Normal' }, @{ Health = 'Warning' }, @{ Health = 'AWordThatNoPageLists' }
    ) {
        $fabric = Get-DocFabric -Health $Health
        $fabric.properties.healthErrorDetails = @((Get-DocHealthError -Code 'FabricError1' -Level 'Critical'), $null)
        $item = @(& $read @{ value = @($fabric) })[0]
        $item.Health | Should -BeExactly $Health
        @($item.HealthErrors).Count | Should -Be 2
        $item.HealthErrors[0].Code | Should -BeExactly 'FabricError1'
        $item.HealthErrors[0].Level | Should -BeExactly 'Critical'
        $item.HealthErrors[1].Code | Should -BeExactly ''
    }

    It 'reads the word <Word> of ProtectionHealth through as it came, in a classic process server and in a modernized one' -ForEach @(
        @{ Word = 'None' }, @{ Word = 'Normal' }, @{ Word = 'Warning' }, @{ Word = 'Critical' }
    ) {
        $classic = Get-DocClassicDetail
        $classic.processServers[0].health = $Word
        @(& $read @{ value = @((Get-DocFabric -Custom $classic)) })[0].ClassicProcessServers[0].Health | Should -BeExactly $Word
        $modernized = Get-DocModernizedDetail
        $modernized.processServers[0].health = $Word
        $modernized.dras[0].health = $Word
        $item = @(& $read @{ value = @((Get-DocFabric -Custom $modernized)) })[0]
        $item.RcmProcessServers[0].Health | Should -BeExactly $Word
        $item.Dras[0].Health | Should -BeExactly $Word
    }

    It 'reads a member that holds another type than the quotes give as empty, never as a guess' {
        $odd = @{ id = 5; name = $true; properties = @{ customDetails = 'VMware'; health = 5; healthErrorDetails = 'oops' } }
        $items = @(& $read @{ value = @($odd) })
        $items.Count | Should -Be 1
        @(Get-NonEmptyMember -Summary $items[0] -Except @{ Kind = 'other' }).Count | Should -Be 0
        $classic = @{ instanceType = 'VMware'; agentExpiryDate = 5; lastHeartbeat = 'yesterday'; masterTargetServers = 'x'; processServers = @{ a = 1 }; systemLoadStatus = 5; versionStatus = @() }
        $fromClassic = @(& $read @{ value = @((Get-DocFabric -Custom $classic)) })[0]
        $envelope = @{ Id = ((Get-AsrTestId -Kind 'vault') + '/replicationFabrics/fabric-test-01'); Name = 'fabric-test-01'; Health = 'Normal' }
        @(Get-NonEmptyMember -Summary $fromClassic -Except ($envelope + @{ InstanceType = 'VMware'; Kind = 'vmware-classic' })).Count | Should -Be 0
        $modernized = @{ instanceType = 'InMageRcm'; dras = 'x'; processServers = 5; rcmProxies = 'x' }
        $fromModernized = @(& $read @{ value = @((Get-DocFabric -Custom $modernized)) })[0]
        @(Get-NonEmptyMember -Summary $fromModernized -Except ($envelope + @{ InstanceType = 'InMageRcm'; Kind = 'vmware-modernized' })).Count | Should -Be 0
    }

    It 'reads a component that is not an object as an empty component, one for each entry of its list' {
        $classic = Get-DocClassicDetail
        $classic.processServers = @($null, 'text', 5)
        $classic.masterTargetServers = @($null, 'text')
        $fromClassic = @(& $read @{ value = @((Get-DocFabric -Custom $classic)) })[0]
        @($fromClassic.ClassicProcessServers).Count | Should -Be 3
        @($fromClassic.MasterTargetServers).Count | Should -Be 2
        foreach ($server in @($fromClassic.ClassicProcessServers + $fromClassic.MasterTargetServers)) { @(Get-NonEmptyMember -Summary $server).Count | Should -Be 0 }
        $modernized = Get-DocModernizedDetail
        $modernized.processServers = @($null, 'text')
        $modernized.dras = @(5)
        $fromModernized = @(& $read @{ value = @((Get-DocFabric -Custom $modernized)) })[0]
        @($fromModernized.RcmProcessServers).Count | Should -Be 2
        @($fromModernized.Dras).Count | Should -Be 1
        foreach ($server in @($fromModernized.RcmProcessServers + $fromModernized.Dras)) { @(Get-NonEmptyMember -Summary $server).Count | Should -Be 0 }
    }

    It 'reads no instant with no zone' {
        $classic = Get-DocClassicDetail
        $classic.lastHeartbeat = '2026-11-09T09:00:00'
        $classic.agentExpiryDate = '2027-02-03'
        $item = @(& $read @{ value = @((Get-DocFabric -Custom $classic)) })[0]
        $item.LastHeartbeatUtc | Should -BeNullOrEmpty
        $item.AgentExpiryUtc | Should -BeNullOrEmpty
    }

    It 'reads a fabric entry that is <Label> as one summary with empty members and the kind other' -ForEach $script:OddEntryCase {
        $items = @(& $read @{ value = @(, $Entry) })
        $items.Count | Should -Be 1
        @(Get-NonEmptyMember -Summary $items[0] -Except @{ Kind = 'other' }).Count | Should -Be 0
        @($items[0].PSObject.Properties.Name).Count | Should -Be 15
    }
}

Describe 'Get-AsrMigrationItem: the summaries (Q-d1 to Q-d4)' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
        $script:Vault = Get-AsrTestId -Kind 'vault'
        $script:read = { param($Body) Read-Fake -Reader 'Get-AsrMigrationItem' -Body $Body }
    }

    It 'reads the Learn sample of the list (Q-d4), one item named virtualmachine1' {
        $items = @(& $read @{ value = @((Get-DocMigrationItem)) })
        $items.Count | Should -Be 1
        $item = $items[0]
        $item.Id | Should -BeExactly ((Get-AsrTestId -Kind 'container') + '/replicationMigrationItems/virtualmachine1')
        $item.Name | Should -BeExactly 'virtualmachine1'
        $item.Kind | Should -BeExactly 'vmware-cbt'
        $item.ProviderInstanceType | Should -BeExactly 'VMwareCbt'
        $item.MachineName | Should -BeExactly 'vm-0520-2'
        $item.MigrationState | Should -BeExactly 'Replicating'
        $item.MigrationStateDescription | Should -BeExactly 'Ready to migrate'
        $item.TestMigrateState | Should -BeExactly 'None'
        $item.TestMigrateStateDescription | Should -BeExactly 'None'
        $item.AllowedOperations | Should -Be @('Migrate', 'DisableMigration', 'TestMigrate', 'TestMigrateCleanup')
        ($item.AllowedOperations -is [string[]]) | Should -BeTrue
        $item.CurrentJobName | Should -BeExactly ''
        $item.CurrentScenarioName | Should -BeExactly 'None'
        $item.VmwareMachineId | Should -BeExactly ''
        $item.TargetVmName | Should -BeExactly ''
        $item.TestNetworkId | Should -BeExactly ''
        $item.MigrationRecoveryPointId | Should -BeExactly ''
    }

    It 'reads the members of the VMwareCbt details that the quotes give (Q-d2)' {
        $body = Get-DocMigrationItem
        $body.properties.providerSpecificDetails = Get-DocCbtDetail
        $item = @(& $read @{ value = @($body) })[0]
        $item.Kind | Should -BeExactly 'vmware-cbt'
        $item.VmwareMachineId | Should -BeExactly ((Get-AsrTestId -Kind 'subscription') + '/vmware-machine-test-1')
        $item.TargetVmName | Should -BeExactly 'target-vm-test'
        $item.TestNetworkId | Should -BeExactly (Get-AsrTestId -Kind 'network')
        $item.MigrationRecoveryPointId | Should -BeExactly 'rp-test-1'
    }

    It 'returns the members of the summary in this order, and no other' {
        $item = @(& $read @{ value = @((Get-DocMigrationItem)) })[0]
        @($item.PSObject.Properties.Name) | Should -Be @('Id', 'Name', 'Kind', 'ProviderInstanceType', 'MachineName', 'MigrationState', 'MigrationStateDescription', 'TestMigrateState', 'TestMigrateStateDescription', 'AllowedOperations', 'CurrentJobName', 'CurrentScenarioName', 'VmwareMachineId', 'TargetVmName', 'TestNetworkId', 'MigrationRecoveryPointId')
    }

    It 'passes the word <Word> of MigrationState through as it came' -ForEach (@(
            'None', 'EnableMigrationInProgress', 'EnableMigrationFailed', 'DisableMigrationInProgress', 'DisableMigrationFailed', 'InitialSeedingInProgress', 'InitialSeedingFailed', 'Replicating', 'MigrationInProgress'
            'MigrationSucceeded', 'MigrationFailed', 'ResumeInProgress', 'ResumeInitiated', 'SuspendingProtection', 'ProtectionSuspended', 'MigrationCompletedWithInformation', 'MigrationPartiallySucceeded', 'AWordThatNoPageLists'
        ) | ForEach-Object { @{ Word = $_ } }) {
        $body = Get-DocMigrationItem
        $body.properties.migrationState = $Word
        @(& $read @{ value = @($body) })[0].MigrationState | Should -BeExactly $Word
    }

    It 'passes the word <Word> of TestMigrationState through as it came' -ForEach (@(
            'None', 'TestMigrationInProgress', 'TestMigrationSucceeded', 'TestMigrationFailed', 'TestMigrationCleanupInProgress', 'TestMigrationCompletedWithInformation', 'TestMigrationPartiallySucceeded', 'AWordThatNoPageLists'
        ) | ForEach-Object { @{ Word = $_ } }) {
        $body = Get-DocMigrationItem
        $body.properties.testMigrateState = $Word
        @(& $read @{ value = @($body) })[0].TestMigrateState | Should -BeExactly $Word
    }

    It 'reads the details type <Type> as the kind <Kind>, keeps the type, and reads the VMwareCbt members only for that type' -ForEach @(
        @{ Type = 'VMwareCbt'; Kind = 'vmware-cbt'; Filled = $true }, @{ Type = 'vmwarecbt'; Kind = 'vmware-cbt'; Filled = $true }, @{ Type = 'VMWARECBT'; Kind = 'vmware-cbt'; Filled = $true }
        @{ Type = 'HyperVReplicaAzure'; Kind = 'other'; Filled = $false }, @{ Type = 'Other'; Kind = 'other'; Filled = $false }, @{ Type = ''; Kind = 'other'; Filled = $false }
        @{ Type = 'VMwareCbt2'; Kind = 'other'; Filled = $false }, @{ Type = 'VMwareCbt '; Kind = 'other'; Filled = $false }
        @{ Type = ('VMwareCbt' + [char]0x200B); Kind = 'other'; Filled = $false }, @{ Type = ('VMwareCbt' + [char]0x00AD); Kind = 'other'; Filled = $false }
    ) {
        $body = Get-DocMigrationItem
        $details = Get-DocCbtDetail
        $details.instanceType = $Type
        $body.properties.providerSpecificDetails = $details
        $item = @(& $read @{ value = @($body) })[0]
        [string]::Equals($item.ProviderInstanceType, $Type, [System.StringComparison]::Ordinal) | Should -BeTrue
        $item.Kind | Should -BeExactly $Kind
        if ($Filled) {
            $item.VmwareMachineId | Should -BeExactly ((Get-AsrTestId -Kind 'subscription') + '/vmware-machine-test-1')
            $item.TargetVmName | Should -BeExactly 'target-vm-test'
            $item.TestNetworkId | Should -BeExactly (Get-AsrTestId -Kind 'network')
            $item.MigrationRecoveryPointId | Should -BeExactly 'rp-test-1'
        }
        else {
            $item.VmwareMachineId | Should -BeExactly ''
            $item.TargetVmName | Should -BeExactly ''
            $item.TestNetworkId | Should -BeExactly ''
            $item.MigrationRecoveryPointId | Should -BeExactly ''
        }
    }

    It 'reads no VMwareCbt member of an item whose providerSpecificDetails is <Label>' -ForEach @(
        @{ Label = 'missing'; Details = $null; Has = $false }, @{ Label = 'a text'; Details = 'VMwareCbt'; Has = $true }, @{ Label = 'a list'; Details = @(1, 2); Has = $true }
    ) {
        $body = Get-DocMigrationItem
        if ($Has) { $body.properties.providerSpecificDetails = $Details } else { $body.properties.Remove('providerSpecificDetails') }
        $item = @(& $read @{ value = @($body) })[0]
        $item.Kind | Should -BeExactly 'other'
        $item.ProviderInstanceType | Should -BeExactly ''
        $item.VmwareMachineId | Should -BeExactly ''
        $item.MigrationRecoveryPointId | Should -BeExactly ''
    }

    It 'reads the current job <Label>: the job name <Name> and the scenario <Scenario>' -ForEach @(
        @{ Label = 'with the id of a job of the vault'; Job = @{ jobId = ((Get-AsrTestId -Kind 'vault') + '/replicationJobs/job-1'); jobName = 'TestMigrate' }; Name = 'job-1'; Scenario = 'TestMigrate' }
        @{ Label = 'with a bare job name'; Job = @{ jobId = 'job-2'; jobName = 'TestMigrateCleanup' }; Name = 'job-2'; Scenario = 'TestMigrateCleanup' }
        @{ Label = 'with no job id, the sample of Learn'; Job = @{ jobName = 'None' }; Name = ''; Scenario = 'None' }
        @{ Label = 'with the id of the job None,as the service writes it for no job'; Job = @{ jobId = ((Get-AsrTestId -Kind 'vault') + '/replicationJobs/None'); jobName = 'None' }; Name = ''; Scenario = 'None' }
        @{ Label = 'with the bare job id None'; Job = @{ jobId = 'None'; jobName = 'TestMigrateCleanup' }; Name = ''; Scenario = 'TestMigrateCleanup' }
        @{ Label = 'with the job id none, which is a job name: only the exact word None is no job (a documented choice)'; Job = @{ jobId = 'none'; jobName = 'x' }; Name = 'none'; Scenario = 'x' }
        @{ Label = 'with a job id that is no job name'; Job = @{ jobId = 'bad name with spaces'; jobName = 'x' }; Name = ''; Scenario = 'x' }
        @{ Label = 'with a job id that ends in a slash'; Job = @{ jobId = '/a/b/'; jobName = 'x' }; Name = ''; Scenario = 'x' }
        @{ Label = 'with a job id that is a number and a job name that is a list'; Job = @{ jobId = 5; jobName = @('x') }; Name = ''; Scenario = '' }
        @{ Label = 'that is a text'; Job = 'TestMigrate'; Name = ''; Scenario = '' }
        @{ Label = 'that is a list'; Job = @(1, 2); Name = ''; Scenario = '' }
        @{ Label = 'that is null'; Job = $null; Name = ''; Scenario = '' }
    ) {
        $body = Get-DocMigrationItem
        $body.properties.currentJob = $Job
        $item = @(& $read @{ value = @($body) })[0]
        $item.CurrentJobName | Should -BeExactly $Name
        $item.CurrentScenarioName | Should -BeExactly $Scenario
    }

    It 'reads the allowed operations <Label> as <Expected>' -ForEach @(
        @{ Label = 'of text entries'; Value = @('A', 'B'); Expected = @('A', 'B') }
        @{ Label = 'with an entry that is not a text or is empty'; Value = @('A', 5, $null, '', @('x'), 'B'); Expected = @('A', 'B') }
        @{ Label = 'that are a text'; Value = 'A'; Expected = @() }
        @{ Label = 'that are an object'; Value = @{ a = 'A' }; Expected = @() }
        @{ Label = 'that are null'; Value = $null; Expected = @() }
        @{ Label = 'that are an empty list'; Value = @(); Expected = @() }
    ) {
        $body = Get-DocMigrationItem
        $body.properties.allowedOperations = $Value
        $item = @(& $read @{ value = @($body) })[0]
        @($item.AllowedOperations).Count | Should -Be $Expected.Count
        if ($Expected.Count -gt 0) { $item.AllowedOperations | Should -Be $Expected }
        ($item.AllowedOperations -is [string[]]) | Should -BeTrue
    }

    It 'reads a member that holds another type than the quotes give as empty, never as a guess' {
        $odd = @{
            id         = 5
            name       = $true
            properties = @{
                allowedOperations = 'x'; currentJob = 'x'; machineName = 5; migrationState = @(); migrationStateDescription = 5; providerSpecificDetails = 'VMwareCbt'; testMigrateState = $true; testMigrateStateDescription = @{}
            }
        }
        $items = @(& $read @{ value = @($odd) })
        $items.Count | Should -Be 1
        @(Get-NonEmptyMember -Summary $items[0] -Except @{ Kind = 'other' }).Count | Should -Be 0
        $details = @{ instanceType = 'VMwareCbt'; vmwareMachineId = 5; targetVmName = @('x'); testNetworkId = $true; migrationRecoveryPointId = @{} }
        $body = Get-DocMigrationItem
        $body.properties = @{ providerSpecificDetails = $details }
        $item = @(& $read @{ value = @($body) })[0]
        @(Get-NonEmptyMember -Summary $item -Except @{ Id = $body.id; Name = 'virtualmachine1'; Kind = 'vmware-cbt'; ProviderInstanceType = 'VMwareCbt' }).Count | Should -Be 0
    }

    It 'reads a migration item entry that is <Label> as one summary with empty members and the kind other' -ForEach $script:OddEntryCase {
        $items = @(& $read @{ value = @(, $Entry) })
        $items.Count | Should -Be 1
        @(Get-NonEmptyMember -Summary $items[0] -Except @{ Kind = 'other' }).Count | Should -Be 0
        @($items[0].PSObject.Properties.Name).Count | Should -Be 16
    }
}

Describe 'Get-AsrMigrationRecoveryPoint: the summaries (Q-d5)' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Context = New-AsrTestContext
        $script:Item = Get-AsrTestId -Kind 'migrationItem'
        $script:read = {
            param($Body)
            Use-Answer -World $script:World -Path ($script:Item + '/migrationRecoveryPoints') -Body $Body
            @(Get-AsrMigrationRecoveryPoint -Context $script:Context -ItemId $script:Item)
        }
    }

    It 'reads the Learn sample of the list (Q-d5): the id, the time and the type of one point' {
        $points = @(& $read @{ value = @((Get-DocMigrationRecoveryPoint)) })
        $points.Count | Should -Be 1
        $points[0].Id | Should -BeExactly ((Get-AsrTestId -Kind 'migrationItem') + '/migrationRecoveryPoints/00000000-0000-0000-0000-00000000000a')
        $points[0].Name | Should -BeExactly '00000000-0000-0000-0000-00000000000a'
        $points[0].TimeUtc.ToString('yyyy-MM-ddTHH:mm:ss.fffffffZ', [cultureinfo]::InvariantCulture) | Should -BeExactly '2017-04-26T06:37:50.8082715Z'
        $points[0].TimeUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $points[0].Type | Should -BeExactly 'CrashConsistent'
        @($points[0].PSObject.Properties.Name) | Should -Be @('Id', 'Name', 'TimeUtc', 'Type')
    }

    It 'passes the point type <Word> through as it came' -ForEach @(@{ Word = 'NotSpecified' }, @{ Word = 'ApplicationConsistent' }, @{ Word = 'CrashConsistent' }, @{ Word = 'AWordThatNoPageLists' }) {
        $point = Get-DocMigrationRecoveryPoint
        $point.properties.recoveryPointType = $Word
        @(& $read @{ value = @($point) })[0].Type | Should -BeExactly $Word
    }

    It 'returns the points in the order of the service, each named by the final segment of its id' {
        $points = @(& $read @{ value = @((Get-DocMigrationRecoveryPoint -Name 'rp-3'), (Get-DocMigrationRecoveryPoint -Name 'rp-1'), (Get-DocMigrationRecoveryPoint -Name 'rp-2')) })
        @($points | ForEach-Object { $_.Name }) | Should -Be @('rp-3', 'rp-1', 'rp-2')
    }

    It 'names a point by its name member when the id has no slash, and by nothing when the id ends in a slash' {
        $bare = @{ id = 'rp-bare'; name = 'rp-by-name'; properties = @{} }
        $slash = @{ id = ($script:Item + '/migrationRecoveryPoints/'); name = 'rp-by-name'; properties = @{} }
        $none = @{ properties = @{} }
        $points = @(& $read @{ value = @($bare, $slash, $none) })
        @($points | ForEach-Object { $_.Name }) | Should -Be @('rp-by-name', '', '')
    }

    It 'reads a point whose members have another type than the quotes give as empty' {
        $odd = @{ id = 5; name = $true; properties = @{ recoveryPointTime = 'yesterday'; recoveryPointType = 7 } }
        $points = @(& $read @{ value = @($odd) })
        $points.Count | Should -Be 1
        @(Get-NonEmptyMember -Summary $points[0]).Count | Should -Be 0
    }

    It 'reads no instant with no zone' {
        $point = Get-DocMigrationRecoveryPoint
        $point.properties.recoveryPointTime = '2017-04-26T06:37:50'
        @(& $read @{ value = @($point) })[0].TimeUtc | Should -BeNullOrEmpty
    }

    It 'reads a point entry that is <Label> as one summary with empty members' -ForEach $script:OddEntryCase {
        $points = @(& $read @{ value = @(, $Entry) })
        $points.Count | Should -Be 1
        @(Get-NonEmptyMember -Summary $points[0]).Count | Should -Be 0
    }
}

Describe 'the source of the readers' {
    BeforeAll {
        $script:NewFunction = @('Get-AsrVaultIdOfItem', 'Get-AsrReplicationAppliance', 'Get-AsrRecoveryServicesProvider', 'Get-AsrReplicationFabric', 'Get-AsrMigrationItem', 'Get-AsrMigrationRecoveryPoint')
        $script:OldFunction = @(
            'Get-AsrReplicatedItem', 'ConvertTo-AsrItemSummary', 'Get-AsrRecoveryPoint', 'Select-AsrRecoveryPoint', 'Get-AsrJob', 'Wait-AsrJob', 'Start-AsrTestFailover', 'Start-AsrTestFailoverCleanup', 'Start-AsrTestMigrate'
            'Start-AsrTestMigrateCleanup', 'Test-AsrPendingJob', 'Get-AsrRpoMeasurement', 'Set-AsrRunTags', 'Get-AsrNow', 'Start-AsrSleep', 'Get-AsrCleanupBudgetSeconds', 'Write-AsrLease', 'Get-AsrLease', 'New-AsrError'
        )

        function Get-OwningFunction {
            param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Node)
            $parent = $Node.Parent
            while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $parent = $parent.Parent }
            if ($null -eq $parent) { '' } else { $parent.Name }
        }
    }

    It 'exports the six readers next to the nineteen functions that it exported before, and no helper' {
        $exported = [string[]]@((Get-Module -Name AsrReplication).ExportedFunctions.Keys)
        [System.Array]::Sort($exported, [System.StringComparer]::Ordinal)
        $expected = [string[]]@($script:OldFunction + $script:NewFunction)
        [System.Array]::Sort($expected, [System.StringComparer]::Ordinal)
        $exported | Should -Be $expected
        $exported.Count | Should -Be 25
    }

    It 'takes the parameters that the optional and hybrid modules call on <Name>, and requires the ones that the contract names' -ForEach @(
        @{ Name = 'Get-AsrVaultIdOfItem'; Bound = @('ItemId'); Needed = @('ItemId') }
        @{ Name = 'Get-AsrReplicationAppliance'; Bound = @('Context', 'VaultId'); Needed = @('Context', 'VaultId') }
        @{ Name = 'Get-AsrRecoveryServicesProvider'; Bound = @('Context', 'VaultId'); Needed = @('Context', 'VaultId') }
        @{ Name = 'Get-AsrReplicationFabric'; Bound = @('Context', 'VaultId'); Needed = @('Context', 'VaultId') }
        @{ Name = 'Get-AsrMigrationItem'; Bound = @('Context', 'VaultId', 'ItemId'); Needed = @('Context', 'VaultId') }
        @{ Name = 'Get-AsrMigrationRecoveryPoint'; Bound = @('Context', 'ItemId'); Needed = @('Context', 'ItemId') }
    ) {
        $command = Get-Command -Module AsrReplication -Name $Name
        $own = [string[]]@($command.Parameters.Keys | Where-Object { $_ -notin [System.Management.Automation.Cmdlet]::CommonParameters })
        @($own | Sort-Object) | Should -Be @($Bound | Sort-Object)
        $required = [string[]]@($own | Where-Object { $parameterName = $_; @($command.Parameters[$parameterName].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count -gt 0 })
        @($required | Sort-Object) | Should -Be @($Needed | Sort-Object)
        if ($own -contains 'Context') { $command.Parameters['Context'].ParameterType | Should -Be ([pscustomobject]) }
        foreach ($text in @('VaultId', 'ItemId')) { if ($own -contains $text) { $command.Parameters[$text].ParameterType | Should -Be ([string]) } }
    }

    It 'holds the path <Word> once as a string constant of the module, in <Function> and nowhere else' -ForEach @(
        @{ Word = '/replicationAppliances'; Function = 'Get-AsrReplicationAppliance' }
        @{ Word = '/replicationRecoveryServicesProviders'; Function = 'Get-AsrRecoveryServicesProvider' }
        @{ Word = '/replicationFabrics'; Function = 'Get-AsrReplicationFabric' }
        @{ Word = '/replicationMigrationItems'; Function = 'Get-AsrMigrationItem' }
        @{ Word = '/migrationRecoveryPoints'; Function = 'Get-AsrMigrationRecoveryPoint' }
    ) {
        $isWord = { param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and [string]::Equals($node.Value, $Word, [System.StringComparison]::Ordinal) }.GetNewClosure()
        $hits = @($script:ModuleAst.FindAll($isWord, $true))
        $hits.Count | Should -Be 1
        (Get-OwningFunction -Node $hits[0]) | Should -BeExactly $Function
    }

    It 'sends the request of <Name> through <PagedCalls> call(s) of Read-AsrPagedList and <RestCalls> of Invoke-AsrRest, each of the second with -Method GET' -ForEach @(
        @{ Name = 'Get-AsrReplicationAppliance'; PagedCalls = 1; RestCalls = 0 }
        @{ Name = 'Get-AsrRecoveryServicesProvider'; PagedCalls = 1; RestCalls = 0 }
        @{ Name = 'Get-AsrReplicationFabric'; PagedCalls = 1; RestCalls = 0 }
        @{ Name = 'Get-AsrMigrationItem'; PagedCalls = 1; RestCalls = 1 }
        @{ Name = 'Get-AsrMigrationRecoveryPoint'; PagedCalls = 1; RestCalls = 0 }
        @{ Name = 'Get-AsrVaultIdOfItem'; PagedCalls = 0; RestCalls = 0 }
    ) {
        $function = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | Where-Object { [string]::Equals($_.Name, $Name, [System.StringComparison]::Ordinal) })
        $function.Count | Should -Be 1
        $commands = @($function[0].FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        @($commands | Where-Object { [string]::Equals($_.GetCommandName(), 'Read-AsrPagedList', [System.StringComparison]::Ordinal) }).Count | Should -Be $PagedCalls
        $requests = @($commands | Where-Object { [string]::Equals($_.GetCommandName(), 'Invoke-AsrRest', [System.StringComparison]::Ordinal) })
        $requests.Count | Should -Be $RestCalls
        foreach ($request in $requests) {
            $words = @($request.CommandElements | ForEach-Object { $_.Extent.Text })
            $at = [array]::IndexOf($words, '-Method')
            $at | Should -BeGreaterThan 0
            $words[$at + 1] | Should -BeExactly 'GET'
        }
    }

    It 'marks the table of the fabric kinds unverified, in the comment above it' {
        [regex]::IsMatch($script:ModuleText, '(?m)^# unverified:[^\r\n]*(?:\r?\n#[^\r\n]*)*\r?\n\$script:FabricKindByInstanceType = ', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) | Should -BeTrue
    }
}

# ---- end of the file ----
