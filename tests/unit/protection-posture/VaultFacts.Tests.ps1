#Requires -Version 7.4
#Requires -Modules Pester

# Get-VaultFacts (PIF-1), the one reader of the vaults (vault fact shapes). What it guards: discovery follows the skip token; the scope is resolved in the order explicit vaultIds, the vaults that protect items in
# SourceCellRg (the placeholder group of a standalone call is no group), then the subscription, and is capped at options.maxVaults (default 25, then
# partial(vault-limit)); no vault gives unavailable(no-vaults-found); a denied or failed discovery gives unavailable(rbac|engine-error|timeout) and
# never throws; every value maps to the closed vault fact shapes (Recovery Services AlwaysON to AlwaysOn, a Backup vault's public access
# to NotApplicable, a member that the answer lacks reads as the vault fact shapes say, with the evidence marked absent); the isolation of the Resource
# Guard comes from the guard id, the vault's subscription and the caller's subscription list; longestPolicyRetentionDays comes from the backup-policy
# rows; a denied read adds the entry rbac for that vault only and the coverage is never complete; the facts are read once per RunId (and a timeout
# is not remembered); and every recorded call is a GET or a Resource Graph query POST.
# The answers are the hand-written fixtures of tests/protection-posture/fixtures/reader/vault-api (observed-shape) with their placeholders bound to the test context;
# the Backup vault, the Resource Guard proxies and the vaults of other states are synthetic and marked so: the fixtures hold no Backup vault
# and no proxy. az is never reached: a shim az that exits 9 stands first on the PATH, and the tests mock az in the scope of ScanEngine.Common.

BeforeDiscovery {
    # tr-TR, where a capital I lowers to a dotless i, exists only where the runtime holds its culture data (not in the invariant globalization mode).
    $script:TurkishAvailable = $false
    try {
        $turkish = [System.Globalization.CultureInfo]::GetCultureInfo('tr-TR')
        $script:TurkishAvailable = ('I'.ToLower($turkish) -cne 'i')
    }
    catch [System.Globalization.CultureNotFoundException] { $script:TurkishAvailable = $false }
    $script:ContextProblemRow = @(
        @{ Case = 'no RunId'; Member = 'RunId'; Value = ''; Remove = $true }
        @{ Case = 'a blank RunId'; Member = 'RunId'; Value = '   '; Remove = $false }
        @{ Case = 'a RunId that is not text'; Member = 'RunId'; Value = 7; Remove = $false }
        @{ Case = 'no SubscriptionId'; Member = 'SubscriptionId'; Value = ''; Remove = $true }
        @{ Case = 'a SubscriptionId that is not a GUID'; Member = 'SubscriptionId'; Value = 'not-a-subscription'; Remove = $false }
        @{ Case = 'a SubscriptionId with a trailing line feed'; Member = 'SubscriptionId'; Value = "00000000-0000-0000-0000-000000000001`n"; Remove = $false }
    )
    $script:OptionProblemRow = @(
        @{ Case = 'maxVaults of zero'; Options = @{ maxVaults = 0 } }
        @{ Case = 'maxVaults of 101'; Options = @{ maxVaults = 101 } }
        @{ Case = 'maxVaults that is text'; Options = @{ maxVaults = 'many' } }
        @{ Case = 'maxVaults that is a fraction'; Options = @{ maxVaults = 2.5 } }
        @{ Case = 'vaultIds that is one text'; Options = @{ vaultIds = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a' } }
        @{ Case = 'a vault id that is not an id'; Options = @{ vaultIds = @('rsv-a') } }
        @{ Case = 'a vault id of another resource type'; Options = @{ vaultIds = @('/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.Storage/storageAccounts/sta') } }
        @{ Case = 'a vault id with a quote'; Options = @{ vaultIds = @("/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv'a") } }
        @{ Case = 'an empty list of vault ids'; Options = @{ vaultIds = @() } }
        @{ Case = 'a vault id with a trailing line feed'; Options = @{ vaultIds = @("/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-a/providers/Microsoft.RecoveryServices/vaults/rsv-a`n") } }
    )
    $script:GroupProblemRow = @(
        @{ Case = 'a quote'; Group = "rg'x" }
        @{ Case = 'a pipe'; Group = 'rg|x' }
        @{ Case = 'a space'; Group = 'rg x' }
        @{ Case = 'a line feed'; Group = "rg`nx" }
        @{ Case = 'a name of 91 characters'; Group = ('r' * 91) }
        @{ Case = 'a Kelvin sign'; Group = ('rg-' + [string][char]0x212A) }
    )

    # What a Recovery Services vault row says, a value at a time. Path: the member inside properties; Raw: the value of the answer; Fact and Member:
    # where the reader puts it; Expected: what it reads. Kind rs is the row of reader/vault-api/vaults.json, backup a synthetic Backup vault row.
    $script:MappingRow = @(
        @{ Case = 'soft delete Enabled'; Kind = 'rs'; Path = 'securitySettings.softDeleteSettings.softDeleteState'; Raw = 'Enabled'; Fact = 'softDelete'; Member = 'state'; Expected = 'On' }
        @{ Case = 'soft delete Disabled'; Kind = 'rs'; Path = 'securitySettings.softDeleteSettings.softDeleteState'; Raw = 'Disabled'; Fact = 'softDelete'; Member = 'state'; Expected = 'Off' }
        @{ Case = 'soft delete AlwaysON'; Kind = 'rs'; Path = 'securitySettings.softDeleteSettings.softDeleteState'; Raw = 'AlwaysON'; Fact = 'softDelete'; Member = 'state'; Expected = 'AlwaysOn' }
        @{ Case = 'soft delete in lower case'; Kind = 'rs'; Path = 'securitySettings.softDeleteSettings.softDeleteState'; Raw = 'alwayson'; Fact = 'softDelete'; Member = 'state'; Expected = 'AlwaysOn' }
        @{ Case = 'soft delete Invalid'; Kind = 'rs'; Path = 'securitySettings.softDeleteSettings.softDeleteState'; Raw = 'Invalid'; Fact = 'softDelete'; Member = 'state'; Expected = 'Unknown' }
        @{ Case = 'soft delete retention'; Kind = 'rs'; Path = 'securitySettings.softDeleteSettings.softDeleteRetentionPeriodInDays'; Raw = 30; Fact = 'softDelete'; Member = 'retentionDays'; Expected = 30 }
        @{ Case = 'immutability Unlocked'; Kind = 'rs'; Path = 'securitySettings.immutabilitySettings.state'; Raw = 'Unlocked'; Fact = 'immutability'; Member = 'state'; Expected = 'Unlocked' }
        @{ Case = 'immutability Locked'; Kind = 'rs'; Path = 'securitySettings.immutabilitySettings.state'; Raw = 'Locked'; Fact = 'immutability'; Member = 'state'; Expected = 'Locked' }
        @{ Case = 'immutability Disabled'; Kind = 'rs'; Path = 'securitySettings.immutabilitySettings.state'; Raw = 'Disabled'; Fact = 'immutability'; Member = 'state'; Expected = 'Disabled' }
        @{ Case = 'immutability read'; Kind = 'rs'; Path = 'securitySettings.immutabilitySettings.state'; Raw = 'Locked'; Fact = 'immutability'; Member = 'evidence'; Expected = 'read' }
        @{ Case = 'immutability of a word the reader does not know'; Kind = 'rs'; Path = 'securitySettings.immutabilitySettings.state'; Raw = 'Sealed'; Fact = 'immutability'; Member = 'state'; Expected = 'Unknown' }
        @{ Case = 'public access Disabled'; Kind = 'rs'; Path = 'publicNetworkAccess'; Raw = 'Disabled'; Fact = ''; Member = 'publicAccess'; Expected = 'Disabled' }
        @{ Case = 'public access Enabled'; Kind = 'rs'; Path = 'publicNetworkAccess'; Raw = 'Enabled'; Fact = ''; Member = 'publicAccess'; Expected = 'Enabled' }
        @{ Case = 'public access of an unknown word'; Kind = 'rs'; Path = 'publicNetworkAccess'; Raw = 'SecuredByPerimeter'; Fact = ''; Member = 'publicAccess'; Expected = 'Unknown' }
        @{ Case = 'redundancy LocallyRedundant'; Kind = 'rs'; Path = 'redundancySettings.standardTierStorageRedundancy'; Raw = 'LocallyRedundant'; Fact = ''; Member = 'redundancy'; Expected = 'LocallyRedundant' }
        @{ Case = 'redundancy ZoneRedundant'; Kind = 'rs'; Path = 'redundancySettings.standardTierStorageRedundancy'; Raw = 'ZoneRedundant'; Fact = ''; Member = 'redundancy'; Expected = 'ZoneRedundant' }
        @{ Case = 'redundancy of an unknown word'; Kind = 'rs'; Path = 'redundancySettings.standardTierStorageRedundancy'; Raw = 'ReadAccessGeoZoneRedundant'; Fact = ''; Member = 'redundancy'; Expected = 'Unknown' }
        @{ Case = 'cross region restore Enabled'; Kind = 'rs'; Path = 'redundancySettings.crossRegionRestore'; Raw = 'Enabled'; Fact = ''; Member = 'crossRegionRestore'; Expected = 'Enabled' }
        @{ Case = 'cross region restore of an unknown word'; Kind = 'rs'; Path = 'redundancySettings.crossRegionRestore'; Raw = 'Maybe'; Fact = ''; Member = 'crossRegionRestore'; Expected = 'Unknown' }
        @{ Case = 'cross subscription restore PermanentlyDisabled'; Kind = 'rs'; Path = 'restoreSettings.crossSubscriptionRestoreSettings.crossSubscriptionRestoreState'; Raw = 'PermanentlyDisabled'; Fact = ''; Member = 'crossSubscriptionRestore'; Expected = 'PermanentlyDisabled' }
        @{ Case = 'cross subscription restore Disabled'; Kind = 'rs'; Path = 'restoreSettings.crossSubscriptionRestoreSettings.crossSubscriptionRestoreState'; Raw = 'Disabled'; Fact = ''; Member = 'crossSubscriptionRestore'; Expected = 'Disabled' }
        @{ Case = 'a customer key'; Kind = 'rs'; Path = 'encryption.keyVaultProperties.keyUri'; Raw = 'https://kv-example.vault.azure.net/keys/k1/0123456789abcdef'; Fact = 'cmk'; Member = 'keySource'; Expected = 'CustomerManaged' }
        @{ Case = 'infrastructure encryption Enabled'; Kind = 'rs'; Path = 'encryption.infrastructureEncryption'; Raw = 'Enabled'; Fact = 'cmk'; Member = 'infrastructureEncryption'; Expected = $true }
        @{ Case = 'infrastructure encryption Disabled'; Kind = 'rs'; Path = 'encryption.infrastructureEncryption'; Raw = 'Disabled'; Fact = 'cmk'; Member = 'infrastructureEncryption'; Expected = $false }
        @{ Case = 'a Backup vault soft delete On'; Kind = 'backup'; Path = 'securitySettings.softDeleteSettings.state'; Raw = 'On'; Fact = 'softDelete'; Member = 'state'; Expected = 'On' }
        @{ Case = 'a Backup vault soft delete Off'; Kind = 'backup'; Path = 'securitySettings.softDeleteSettings.state'; Raw = 'Off'; Fact = 'softDelete'; Member = 'state'; Expected = 'Off' }
        @{ Case = 'a Backup vault soft delete AlwaysOn'; Kind = 'backup'; Path = 'securitySettings.softDeleteSettings.state'; Raw = 'AlwaysOn'; Fact = 'softDelete'; Member = 'state'; Expected = 'AlwaysOn' }
        @{ Case = 'a Backup vault soft delete retention'; Kind = 'backup'; Path = 'securitySettings.softDeleteSettings.retentionDurationInDays'; Raw = 45.0; Fact = 'softDelete'; Member = 'retentionDays'; Expected = 45 }
        @{ Case = 'a Backup vault immutability Locked'; Kind = 'backup'; Path = 'securitySettings.immutabilitySettings.state'; Raw = 'Locked'; Fact = 'immutability'; Member = 'state'; Expected = 'Locked' }
        @{ Case = 'a Backup vault redundancy'; Kind = 'backup'; Path = 'storageSettings'; Raw = 'ZoneRedundant'; Fact = ''; Member = 'redundancy'; Expected = 'ZoneRedundant' }
        @{ Case = 'a Backup vault cross region restore'; Kind = 'backup'; Path = 'featureSettings.crossRegionRestoreSettings.state'; Raw = 'Enabled'; Fact = ''; Member = 'crossRegionRestore'; Expected = 'Enabled' }
        @{ Case = 'a Backup vault cross subscription restore'; Kind = 'backup'; Path = 'featureSettings.crossSubscriptionRestoreSettings.state'; Raw = 'PermanentlyDisabled'; Fact = ''; Member = 'crossSubscriptionRestore'; Expected = 'PermanentlyDisabled' }
        @{ Case = 'a Backup vault customer key'; Kind = 'backup'; Path = 'securitySettings.encryptionSettings.state'; Raw = 'Enabled'; Fact = 'cmk'; Member = 'keySource'; Expected = 'CustomerManaged' }
        @{ Case = 'a Backup vault platform key'; Kind = 'backup'; Path = 'securitySettings.encryptionSettings.state'; Raw = 'Disabled'; Fact = 'cmk'; Member = 'keySource'; Expected = 'PlatformManaged' }
    )

    # A location is compared without spaces and in lower case; Learn lists three regions where soft delete of a Backup vault is generally available.
    $script:PreviewRegionRow = @(
        @{ Kind = 'backup'; Location = 'westus'; Expected = $true }
        @{ Kind = 'backup'; Location = 'australiaeast'; Expected = $false }
        @{ Kind = 'backup'; Location = 'westcentralus'; Expected = $false }
        @{ Kind = 'backup'; Location = 'eastasia'; Expected = $false }
        @{ Kind = 'backup'; Location = 'East Asia'; Expected = $false }
        @{ Kind = 'backup'; Location = 'westeurope'; Expected = $true }
        @{ Kind = 'rs'; Location = 'westus'; Expected = $false }
    )

    # Retention of a policy, in days: months count 31 and years 366 (the upper bound, so that a duration is never judged too short by calendar luck).
    $script:RetentionRow = @(
        @{ Case = 'days'; Unit = 'Days'; Count = 30; Expected = 30 }
        @{ Case = 'weeks'; Unit = 'Weeks'; Count = 4; Expected = 28 }
        @{ Case = 'months'; Unit = 'Months'; Count = 12; Expected = 372 }
        @{ Case = 'years'; Unit = 'Years'; Count = 2; Expected = 732 }
    )
    $script:IsoRetentionRow = @(
        @{ Case = 'P30D'; Duration = 'P30D'; Expected = 30 }
        @{ Case = 'P4W'; Duration = 'P4W'; Expected = 28 }
        @{ Case = 'P12M'; Duration = 'P12M'; Expected = 372 }
        @{ Case = 'P1Y'; Duration = 'P1Y'; Expected = 366 }
        @{ Case = 'P1Y6M'; Duration = 'P1Y6M'; Expected = 552 }
        @{ Case = 'P1Y2M3W4D'; Duration = 'P1Y2M3W4D'; Expected = 453 }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'protection-posture' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:FactsPath = Join-Path $script:LibDir 'VaultFacts.psm1'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'protection-posture' 'fixtures' 'reader' 'vault-api'

    $script:SubscriptionId = '00000000-0000-0000-0000-000000000001'
    $script:OtherSubscriptionId = '00000000-0000-0000-0000-00000000000b'
    $script:Group = 'rg-vaults'
    $script:VaultName = 'rsv-main'

    $script:ModuleState = Get-PostureModuleState
    $script:Guard = Enter-NoAzureGuard -Root $TestDrive
    $script:SavedTemp = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
    $script:TempFolder = Join-Path $TestDrive 'tmp'
    $null = New-Item -ItemType Directory -Path $script:TempFolder -Force
    $env:TMP = $script:TempFolder
    $env:TEMP = $script:TempFolder
    $env:TMPDIR = $script:TempFolder
    $script:SavedExit = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue

    # No -Force after a Mock exists: a forced import would discard the mock.
    Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:LibDir 'ScanQuery.psm1')
    Import-Module $script:FactsPath

    function az { }

    $script:State = @{
        Calls      = [System.Collections.Generic.List[object]]::new()
        Violations = [System.Collections.Generic.List[string]]::new()
        Routes     = @{}
    }
    $state = $script:State

    Mock az -ModuleName ScanEngine.Common -MockWith ({
            $arguments = @($args | ForEach-Object { "$_" })
            $call = [pscustomobject]@{ Method = ''; Url = ''; BodyText = ''; Query = ''; Subscriptions = @(); Route = '' }
            for ($index = 0; $index -lt $arguments.Count; $index++) {
                $argument = $arguments[$index]
                if ($argument.StartsWith('@')) { continue }
                if ($argument -match '[&%^|<>()"\r\n]') { $state.Violations.Add('an argument holds a character that cmd.exe reads as syntax') }
                switch -CaseSensitive ($argument) {
                    '--method' { $call.Method = $arguments[$index + 1].ToUpperInvariant() }
                    '--url' { $call.Url = $arguments[$index + 1] }
                    '--body' {
                        $file = $arguments[$index + 1].Substring(1)
                        if (Test-Path -LiteralPath $file -PathType Leaf) { $call.BodyText = [System.IO.File]::ReadAllText($file) } else { $state.Violations.Add('the body file does not exist') }
                    }
                }
            }
            if ($call.BodyText.Length -gt 0) {
                $parsed = $call.BodyText | ConvertFrom-Json
                if ($null -ne $parsed.PSObject.Properties['query']) { $call.Query = [string]$parsed.query }
                if ($null -ne $parsed.PSObject.Properties['subscriptions']) { $call.Subscriptions = @($parsed.subscriptions) }
            }
            $route = ''
            if ($call.Method -ceq 'POST' -and $call.Url -cmatch '^https://management\.azure\.com/providers/Microsoft\.ResourceGraph/resources\?api-version=[0-9a-z.-]+$') {
                if ($call.Query -cmatch '^\s*recoveryservicesresources\b' -and $call.Query -cmatch 'backuppolicies') { $route = 'policies' }
                elseif ($call.Query -cmatch '^\s*recoveryservicesresources\b') { $route = 'items' }
                elseif ($call.Query -cmatch '^\s*resources\b') { $route = 'vaults' }
            }
            elseif ($call.Method -ceq 'GET' -and $call.Url -cmatch '^https://management\.azure\.com/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.(RecoveryServices/vaults|DataProtection/backupVaults)/[^/?]+/backupResourceGuardProxies\?api-version=[0-9a-z.-]+$') { $route = 'proxy' }
            elseif ($call.Method -ceq 'GET' -and $call.Url -ceq 'https://management.azure.com/subscriptions?api-version=2022-12-01') { $route = 'subscriptions' }
            $call.Route = $route
            $state.Calls.Add($call)
            if ($route.Length -eq 0) {
                $state.Violations.Add("a call that the reader must never make: $($call.Method) $($call.Url)")
                $global:LASTEXITCODE = 1
                return 'ERROR: Not Found'
            }
            if (-not $state.Routes.ContainsKey($route)) {
                $state.Violations.Add("no answer is set for the route $route")
                $global:LASTEXITCODE = 1
                return 'ERROR: Not Found'
            }
            $handler = $state.Routes[$route]
            if ($handler.ContainsKey('Replies')) {
                $position = [System.Math]::Min([int]$handler.Position, @($handler.Replies).Count - 1)
                $handler.Position = [int]$handler.Position + 1
                $reply = $handler.Replies[$position]
            }
            elseif ($handler.ContainsKey('Respond')) { $reply = & $handler.Respond $call }
            else { $reply = $handler.Reply }
            $global:LASTEXITCODE = $reply.ExitCode
            $reply.Output
        }.GetNewClosure())

    function Get-AzReply {
        param([AllowNull()][object]$Body = $null, [int]$ExitCode = 0, [string[]]$Text = @())
        $lines = if ($Text.Count -gt 0) { $Text } elseif ($null -eq $Body) { @() } else { @(ConvertTo-Json -InputObject $Body -Depth 30 -Compress) }
        @{ ExitCode = $ExitCode; Output = $lines }
    }

    function Get-AzFailure {
        param([string]$Phrase = 'Bad Request', [string]$Code = 'BadArgumentError')
        Get-AzReply -ExitCode 1 -Text @(('ERROR: {0}({{"error":{{"code":"{1}"}}}})' -f $Phrase, $Code))
    }

    function Get-GraphReply {
        param([object[]]$Row = @(), [string]$Truncated = 'false', [string]$SkipToken = '')
        $page = [ordered]@{ count = @($Row).Count; totalRecords = @($Row).Count; resultTruncated = $Truncated; data = @($Row) }
        if ($SkipToken) { $page['$skipToken'] = $SkipToken }
        Get-AzReply -Body $page
    }

    function Read-ReaderFixtureRow {
        param([Parameter(Mandatory)][string]$Name)
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name)).Replace('<guid-1>', $script:SubscriptionId).Replace('<name-1>', $script:Group).Replace('<name-2>', $script:VaultName)
        $parsed = ConvertFrom-Json -InputObject $text
        , @($parsed.data)
    }

    function Copy-Row {
        param([Parameter(Mandatory)][object]$Row)
        ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Row -Depth 30 -Compress)
    }

    function Set-RowValue {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][object]$Row, [Parameter(Mandatory)][string[]]$Path, [AllowNull()][object]$Value)
        $node = $Row
        for ($index = 0; $index -lt ($Path.Count - 1); $index++) {
            if ($null -eq $node.PSObject.Properties[$Path[$index]]) { Add-Member -InputObject $node -NotePropertyName $Path[$index] -NotePropertyValue ([pscustomobject]@{}) }
            $node = $node.PSObject.Properties[$Path[$index]].Value
        }
        $leaf = $Path[$Path.Count - 1]
        if ($null -eq $node.PSObject.Properties[$leaf]) { Add-Member -InputObject $node -NotePropertyName $leaf -NotePropertyValue $Value } else { $node.PSObject.Properties[$leaf].Value = $Value }
    }

    function Remove-RowValue {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][object]$Row, [Parameter(Mandatory)][string[]]$Path)
        $node = $Row
        for ($index = 0; $index -lt ($Path.Count - 1); $index++) { $node = $node.PSObject.Properties[$Path[$index]].Value }
        $node.PSObject.Properties.Remove($Path[$Path.Count - 1])
    }

    function Get-VaultId {
        param([string]$Name = $script:VaultName, [string]$Subscription = $script:SubscriptionId, [string]$Group = $script:Group, [string]$Kind = 'rs')
        $type = if ($Kind -ceq 'rs') { 'Microsoft.RecoveryServices/vaults' } else { 'Microsoft.DataProtection/backupVaults' }
        '/subscriptions/{0}/resourceGroups/{1}/providers/{2}/{3}' -f $Subscription, $Group, $type, $Name
    }

    # The Recovery Services vault row of the reader fixtures under another name, or a synthetic Backup vault row.
    function New-VaultRow {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Name = $script:VaultName, [string]$Kind = 'rs', [string]$Subscription = $script:SubscriptionId, [string]$Location = 'westus', [string]$Group = $script:Group)
        if ($Kind -ceq 'rs') {
            $row = Copy-Row -Row (Read-ReaderFixtureRow -Name 'vaults.json')[0]
            $row.id = Get-VaultId -Name $Name -Subscription $Subscription -Group $Group -Kind 'rs'
            $row.name = $Name
            $row.location = $Location
            return $row
        }
        $text = @'
{ "id": "", "name": "", "type": "microsoft.dataprotection/backupvaults", "location": "", "properties": {
    "provisioningState": "Succeeded", "isVaultProtectedByResourceGuard": false,
    "storageSettings": [ { "datastoreType": "VaultStore", "type": "GeoRedundant" } ],
    "featureSettings": { "crossRegionRestoreSettings": { "state": "Disabled" }, "crossSubscriptionRestoreSettings": { "state": "Enabled" } },
    "securitySettings": { "softDeleteSettings": { "state": "On", "retentionDurationInDays": 14.0 }, "immutabilitySettings": { "state": "Unlocked" }, "encryptionSettings": { "state": "Disabled" } } } }
'@
        $row = ConvertFrom-Json -InputObject $text
        $row.id = Get-VaultId -Name $Name -Subscription $Subscription -Group $Group -Kind 'backup'
        $row.name = $Name
        $row.location = $Location
        $row
    }

    function Get-PolicyRow {
        param([string]$VaultId = (Get-VaultId))
        $rows = @(Read-ReaderFixtureRow -Name 'policies.json')
        foreach ($row in $rows[0]) {
            $copy = Copy-Row -Row $row
            $copy.id = $copy.id -replace '^.*?/backupPolicies/', ($VaultId + '/backupPolicies/')
            $copy
        }
    }

    function New-TestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$SourceCellRg = '', [Nullable[datetime]]$Deadline = $null)
        $members = [ordered]@{ RunId = 'run-' + [guid]::NewGuid().ToString('N').Substring(0, 12); SubscriptionId = $script:SubscriptionId; Stage = 'protect' }
        if ($SourceCellRg.Length -gt 0) { $members['SourceCellRg'] = $SourceCellRg }
        if ($null -ne $Deadline) { $members['DeadlineUtc'] = $Deadline }
        [pscustomobject]$members
    }

    # The standard world: the vault and its three policies, no Resource Guard proxy and the subscription list.
    function Initialize-World {
        $subscriptions = (Get-Content -LiteralPath (Join-Path $script:FixtureDir 'subscriptions.json') -Raw).Replace('<guid-1>', $script:SubscriptionId) | ConvertFrom-Json
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @(New-VaultRow) }
        $script:State.Routes['policies'] = @{ Reply = Get-GraphReply -Row @(Get-PolicyRow) }
        $script:State.Routes['proxy'] = @{ Reply = Get-AzReply -Body (Get-Content -LiteralPath (Join-Path $script:FixtureDir 'proxies-empty.json') -Raw | ConvertFrom-Json) }
        $script:State.Routes['subscriptions'] = @{ Reply = Get-AzReply -Body $subscriptions }
    }

    function Reset-FactsTest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        $script:State.Calls.Clear()
        $script:State.Violations.Clear()
        $script:State.Routes = @{}
        Initialize-World
    }

    function Get-ReaderVault {
        param([Parameter(Mandatory)][object]$Result, [string]$Name = $script:VaultName)
        $found = @($Result.vaults | Where-Object { $_.name -ceq $Name })
        if ($found.Count -ne 1) { throw "Expected one vault named $Name, found $($found.Count)." }
        $found[0]
    }

    function Get-CallsOf {
        param([string]$Route)
        # The comma keeps an empty list from vanishing in the pipeline: the caller reads .Count and [0].
        , @($script:State.Calls | Where-Object { $_.Route -ceq $Route })
    }

    function Get-FactValue {
        param([Parameter(Mandatory)][object]$Vault, [AllowEmptyString()][string]$Fact, [Parameter(Mandatory)][string]$Member)
        $holder = if ($Fact.Length -gt 0) { $Vault.facts.$Fact } else { $Vault.facts }
        $property = $holder.PSObject.Properties[$Member]
        if ($null -eq $property) { return '(absent member)' }
        $property.Value
    }

    function Assert-ReadOnlyCall {
        $script:State.Violations | Should -BeNullOrEmpty -Because 'the reader makes only the read calls that it lists'
        @(Get-ChildItem -LiteralPath $script:TempFolder -Force -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty -Because 'the wrapper removes its temporary files'
        foreach ($call in $script:State.Calls) {
            if ($call.Method -ceq 'GET') { $call.Url | Should -Match '^https://management\.azure\.com/' }
            else {
                $call.Method | Should -BeExactly 'POST'
                $call.Url | Should -Match '^https://management\.azure\.com/providers/Microsoft\.ResourceGraph/resources\?api-version=2022-10-01$'
                $call.Query | Should -Match '^\s*(resources|recoveryservicesresources)\b'
                $call.Query | Should -Not -Match '(?i)\b(take|limit|sample|union|join|\.set|\.create|\.drop|\.delete|\.ingest)\b' -Because 'a bound would hide rows from the coverage count and a control command would change data'
                @($call.Subscriptions).Count | Should -Be 1 -Because 'a Resource Graph query is scoped to exactly one subscription'
            }
        }
    }
}

AfterAll {
    Get-Module -Name VaultFacts -All -ErrorAction SilentlyContinue | Remove-Module -Force -ErrorAction SilentlyContinue
    Remove-PostureOwnModule -State $script:ModuleState
    Exit-NoAzureGuard -Saved $script:Guard
    foreach ($name in @('TMP', 'TEMP', 'TMPDIR')) {
        if ($null -eq $script:SavedTemp[$name]) { Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:\$name" -Value $script:SavedTemp[$name] }
    }
    if ($null -eq $script:SavedExit) { Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue } else { $global:LASTEXITCODE = $script:SavedExit.Value }
    Remove-Item -LiteralPath 'Function:\az' -ErrorAction SilentlyContinue
}

Describe 'Get-VaultFacts: the call and its arguments' {
    BeforeEach { Reset-FactsTest }

    It 'exports Get-VaultFacts and nothing else' {
        $module = Get-Module -Name VaultFacts
        @($module.ExportedFunctions.Keys) | Should -Be @('Get-VaultFacts')
        @($module.ExportedCmdlets.Keys) | Should -BeNullOrEmpty
        @($module.ExportedVariables.Keys) | Should -BeNullOrEmpty
        @($module.ExportedAliases.Keys) | Should -BeNullOrEmpty
    }

    It 'has the PIF-1 parameters: Context is mandatory, Options is not, and nothing else' {
        $command = Get-Command -Name Get-VaultFacts -Module VaultFacts
        $common = @([System.Management.Automation.PSCmdlet]::CommonParameters) + @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
        @($command.Parameters.Keys | Where-Object { $_ -cnotin $common }) | Should -Be @('Context', 'Options')
        @($command.Parameters['Context'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count | Should -Be 1
        @($command.Parameters['Options'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }).Count | Should -Be 0
    }

    It 'refuses <Case> before any call, with the typed error VaultReadError that repeats no value' -ForEach $script:ContextProblemRow {
        $context = New-TestContext
        if ($Remove) { $context.PSObject.Properties.Remove($Member) } else { $context.$Member = $Value }
        $thrown = $null
        try { Get-VaultFacts -Context $context } catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'VaultReadError'
        $thrown.Exception.Message | Should -Not -Match 'not-a-subscription'
        $script:State.Calls.Count | Should -Be 0
    }

    It 'refuses <Case> before any call, with the typed error VaultReadError' -ForEach $script:OptionProblemRow {
        { Get-VaultFacts -Context (New-TestContext) -Options $Options } | Should -Throw -ErrorId 'VaultReadError'
        $script:State.Calls.Count | Should -Be 0
    }

    It 'refuses a source group with <Case> before any call' -ForEach $script:GroupProblemRow {
        { Get-VaultFacts -Context (New-TestContext -SourceCellRg $Group) } | Should -Throw -ErrorId 'VaultReadError'
        $script:State.Calls.Count | Should -Be 0
    }

    It 'ignores the options that are not its own: a module hands over the whole options of its entry' {
        $options = @{ overrides = @(); maxFindings = 100; timeoutMinutes = 5; intents = @(); somethingElse = 'x' }
        $result = Get-VaultFacts -Context (New-TestContext) -Options $options
        $result.coverage.state | Should -BeExactly 'complete'
    }

    It 'does not echo a vault id of the options that it refuses' {
        $thrown = $null
        try { Get-VaultFacts -Context (New-TestContext) -Options @{ vaultIds = @('sentinel-value-0042') } } catch { $thrown = $_ }
        $thrown.Exception.Message | Should -Not -Match 'sentinel-value-0042'
    }
}

Describe 'Get-VaultFacts: the vault of the reader fixtures' {
    BeforeEach { Reset-FactsTest }

    It 'reads the row of the reader fixtures into the vault fact shapes' {
        $result = Get-VaultFacts -Context (New-TestContext)
        @($result.vaults).Count | Should -Be 1
        $vault = $result.vaults[0]
        $vault.id | Should -BeExactly (Get-VaultId)
        $vault.name | Should -BeExactly $script:VaultName
        $vault.type | Should -BeExactly 'Microsoft.RecoveryServices/vaults'
        $vault.location | Should -BeExactly 'westus'
        $vault.subscriptionId | Should -BeExactly $script:SubscriptionId
        @($vault.readErrors).Count | Should -Be 0

        $facts = $vault.facts
        $facts.immutability.state | Should -BeExactly 'Disabled'
        $facts.immutability.evidence | Should -BeExactly 'absent' -Because 'the answer has no immutability member'
        $facts.immutability.configuration | Should -BeNullOrEmpty
        $facts.immutability.durationInDays | Should -BeNullOrEmpty
        $facts.immutability.longestPolicyRetentionDays | Should -Be 30
        $facts.resourceGuard.state | Should -BeExactly 'None'
        $facts.resourceGuard.isolation | Should -BeExactly 'unknown'
        $facts.softDelete.state | Should -BeExactly 'On'
        $facts.softDelete.retentionDays | Should -Be 14
        $facts.softDelete.previewRegion | Should -BeFalse
        $facts.cmk.keySource | Should -BeExactly 'PlatformManaged'
        $facts.cmk.evidence | Should -BeExactly 'absent'
        $facts.cmk.infrastructureEncryption | Should -BeNullOrEmpty
        $facts.publicAccess | Should -BeExactly 'Enabled'
        $facts.privateEndpoint.supported | Should -BeTrue
        $facts.privateEndpoint.approvedCount | Should -Be 0
        $facts.privateEndpoint.evidence | Should -BeExactly 'absent'
        $facts.redundancy | Should -BeExactly 'GeoRedundant'
        $facts.crossRegionRestore | Should -BeExactly 'Disabled'
        $facts.crossSubscriptionRestore | Should -BeExactly 'Enabled'
    }

    It 'returns vaults as an array, the facts as nine members and the coverage with a scope in the unit vaults' {
        $result = Get-VaultFacts -Context (New-TestContext)
        $result | Should -BeOfType [pscustomobject]
        @($result.PSObject.Properties.Name) | Should -Be @('vaults', 'coverage')
        ($result.vaults -is [System.Array]) | Should -BeTrue
        @($result.vaults[0].PSObject.Properties.Name) | Should -Be @('id', 'name', 'type', 'location', 'subscriptionId', 'facts', 'readErrors')
        @($result.vaults[0].facts.PSObject.Properties.Name) | Should -Be @('immutability', 'resourceGuard', 'softDelete', 'cmk', 'publicAccess', 'privateEndpoint', 'redundancy', 'crossRegionRestore', 'crossSubscriptionRestore')
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.fraction | Should -Be 1
        $result.coverage.scope.unit | Should -BeExactly 'vaults'
        $result.coverage.scope.total | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 1
        $result.coverage.scope.skipped | Should -Be 0
        $result.coverage.scope.timedOut | Should -Be 0
        $result.coverage.scope.failed | Should -Be 0
        $result.coverage.PSObject.Properties['reason'] | Should -BeNullOrEmpty
    }

    It 'answers the PIF-1 contract of Test-PostureInterface for the real function' {
        $result = Get-VaultFacts -Context (New-TestContext)
        $row = @(Get-PostureInterface | Where-Object { $_.Id -ceq 'PIF-1' })
        $verdict = Test-PostureInterface -Interface $row -Sample @{ 'PIF-1' = @{ Result = $result } }
        $verdict.Problem | Should -BeNullOrEmpty
        $verdict.Passed | Should -BeTrue
    }

    It 'makes only read calls and sends no query with a bound' {
        $null = Get-VaultFacts -Context (New-TestContext)
        Assert-ReadOnlyCall
        $script:State.Calls.Count | Should -BeGreaterThan 2
    }
}

Describe 'Get-VaultFacts: discovery and scope' {
    BeforeEach { Reset-FactsTest }

    It 'queries the subscription of the context for both vault types, in id order, scoped to that one subscription' {
        $null = Get-VaultFacts -Context (New-TestContext)
        $calls = Get-CallsOf -Route 'vaults'
        $calls.Count | Should -Be 1
        $calls[0].Subscriptions[0] | Should -BeExactly $script:SubscriptionId
        $calls[0].Query | Should -Match "type =~ 'microsoft\.recoveryservices/vaults'"
        $calls[0].Query | Should -Match "type =~ 'microsoft\.dataprotection/backupvaults'"
        $calls[0].Query | Should -Match 'order by id asc'
        $calls[0].Query | Should -Not -Match 'in~'
        (Get-CallsOf -Route 'items').Count | Should -Be 0
    }

    It 'follows the skip token of the discovery query to the last page' {
        $first = Get-GraphReply -Row @(New-VaultRow -Name 'rsv-a') -SkipToken 'page-two'
        $second = Get-GraphReply -Row @(New-VaultRow -Name 'rsv-b')
        $script:State.Routes['vaults'] = @{ Replies = @($first, $second); Position = 0 }
        $result = Get-VaultFacts -Context (New-TestContext)
        @($result.vaults | ForEach-Object { $_.name }) | Should -Be @('rsv-a', 'rsv-b')
        (Get-CallsOf -Route 'vaults').Count | Should -Be 2
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.total | Should -Be 2
    }

    It 'reads a Recovery Services vault and a Backup vault into their canonical types' {
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @((New-VaultRow -Name 'rsv-a'), (New-VaultRow -Name 'bv-a' -Kind 'backup')) }
        $script:State.Routes['proxy'] = @{ Reply = Get-AzReply -Body ([ordered]@{ value = @() }) }
        $result = Get-VaultFacts -Context (New-TestContext)
        (Get-ReaderVault -Result $result -Name 'rsv-a').type | Should -BeExactly 'Microsoft.RecoveryServices/vaults'
        (Get-ReaderVault -Result $result -Name 'bv-a').type | Should -BeExactly 'Microsoft.DataProtection/backupVaults'
        (Get-ReaderVault -Result $result -Name 'bv-a').facts.publicAccess | Should -BeExactly 'NotApplicable'
    }

    It 'orders the vaults by id, whatever the order of the answer' {
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @((New-VaultRow -Name 'rsv-c'), (New-VaultRow -Name 'rsv-a'), (New-VaultRow -Name 'rsv-b')) }
        $result = Get-VaultFacts -Context (New-TestContext)
        @($result.vaults | ForEach-Object { $_.name }) | Should -Be @('rsv-a', 'rsv-b', 'rsv-c')
    }

    It 'reads the same vaults and facts under the culture tr-TR, where a capital I does not become i' -Skip:(-not $script:TurkishAvailable) {
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @((New-VaultRow -Name 'bv-i' -Kind 'backup' -Location 'AUSTRALIAEAST'), (New-VaultRow -Name 'rsv-i')) }
        $script:State.Routes['proxy'] = @{ Reply = Get-AzReply -Body ([ordered]@{ value = @() }) }
        $ids = @((Get-VaultId -Name 'BV-I' -Kind 'backup'), (Get-VaultId -Name 'bv-i' -Kind 'backup'), (Get-VaultId -Name 'rsv-i'))
        $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            $result = Get-VaultFacts -Context (New-TestContext) -Options @{ vaultIds = $ids }
        }
        finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved }
        @($result.vaults).Count | Should -Be 2
        $result.coverage.scope.total | Should -Be 2 -Because 'BV-I and bv-i are one vault'
        $result.coverage.state | Should -BeExactly 'complete'
        (Get-ReaderVault -Result $result -Name 'bv-i').facts.softDelete.previewRegion | Should -BeFalse -Because 'australiaeast is a region where the soft delete of a Backup vault is GA'
    }

    It 'explicit vaultIds come first: one query for those ids, no query for items, and only those vaults come back' {
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @((New-VaultRow -Name 'rsv-a'), (New-VaultRow -Name 'rsv-b'), (New-VaultRow -Name 'rsv-c')) }
        $ids = @((Get-VaultId -Name 'rsv-b'), (Get-VaultId -Name 'rsv-c'))
        $result = Get-VaultFacts -Context (New-TestContext -SourceCellRg 'rg-source') -Options @{ vaultIds = $ids }
        @($result.vaults | ForEach-Object { $_.name }) | Should -Be @('rsv-b', 'rsv-c')
        (Get-CallsOf -Route 'items').Count | Should -Be 0 -Because 'explicit vault ids win over the source group'
        $query = (Get-CallsOf -Route 'vaults')[0].Query
        $query | Should -Match 'id in~ \('
        $query | Should -Match ([regex]::Escape("'" + $ids[0] + "'"))
        $query | Should -Match ([regex]::Escape("'" + $ids[1] + "'"))
        $result.coverage.scope.total | Should -Be 2
        $result.coverage.state | Should -BeExactly 'complete'
    }

    It 'a vault id is compared without regard to case, and a duplicate counts once' {
        $ids = @((Get-VaultId -Name 'RSV-MAIN').ToUpperInvariant().Replace('/SUBSCRIPTIONS/', '/subscriptions/').Replace('RESOURCEGROUPS', 'resourceGroups'), (Get-VaultId))
        $result = Get-VaultFacts -Context (New-TestContext) -Options @{ vaultIds = $ids }
        @($result.vaults).Count | Should -Be 1
        $result.coverage.scope.total | Should -Be 1
    }

    It 'queries a vault of another subscription in that subscription' {
        $other = Get-VaultId -Name 'rsv-far' -Subscription $script:OtherSubscriptionId
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @(New-VaultRow -Name 'rsv-far' -Subscription $script:OtherSubscriptionId) }
        $result = Get-VaultFacts -Context (New-TestContext) -Options @{ vaultIds = @($other) }
        @($result.vaults).Count | Should -Be 1
        (Get-CallsOf -Route 'vaults')[0].Subscriptions[0] | Should -BeExactly $script:OtherSubscriptionId
        $result.vaults[0].subscriptionId | Should -BeExactly $script:OtherSubscriptionId
        (Get-CallsOf -Route 'policies')[0].Subscriptions[0] | Should -BeExactly $script:OtherSubscriptionId
    }

    It 'the vaults that protect items in SourceCellRg come second: an item query, then one query for those vaults' {
        $item1 = [pscustomobject]@{ id = (Get-VaultId -Name 'rsv-b') + '/backupFabrics/Azure/protectionContainers/IaasVMContainer;c;v/protectedItems/VM;c;v' }
        $item2 = [pscustomobject]@{ id = (Get-VaultId -Name 'rsv-b') + '/backupFabrics/Azure/protectionContainers/IaasVMContainer;c;w/protectedItems/VM;c;w' }
        $item3 = [pscustomobject]@{ id = (Get-VaultId -Name 'bv-c' -Kind 'backup') + '/backupInstances/blob-1' }
        $script:State.Routes['items'] = @{ Reply = Get-GraphReply -Row @($item1, $item2, $item3) }
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @((New-VaultRow -Name 'rsv-a'), (New-VaultRow -Name 'rsv-b'), (New-VaultRow -Name 'bv-c' -Kind 'backup')) }
        $result = Get-VaultFacts -Context (New-TestContext -SourceCellRg 'rg-source')
        @($result.vaults | ForEach-Object { $_.name }) | Should -Be @('bv-c', 'rsv-b') -Because 'only the vaults that protect an item of the group, once each'
        $itemQuery = (Get-CallsOf -Route 'items')[0].Query
        $itemQuery | Should -Match 'recoveryservicesresources'
        $itemQuery | Should -Match "(?i)resourceGroups/rg-source/"
        $itemQuery | Should -Match 'protecteditems'
        $itemQuery | Should -Match 'backupinstances'
        (Get-CallsOf -Route 'items')[0].Subscriptions[0] | Should -BeExactly $script:SubscriptionId
        $vaultQuery = (Get-CallsOf -Route 'vaults')[0].Query
        $vaultQuery | Should -Match 'in~'
        $vaultQuery | Should -Not -Match 'rsv-a'
        $result.coverage.scope.total | Should -Be 2
    }

    It 'a group with no protected item gives no vault, and the subscription is not the fallback' {
        $script:State.Routes['items'] = @{ Reply = Get-GraphReply -Row @() }
        $result = Get-VaultFacts -Context (New-TestContext -SourceCellRg 'rg-source')
        @($result.vaults).Count | Should -Be 0
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'no-vaults-found'
        (Get-CallsOf -Route 'vaults').Count | Should -Be 0
    }

    It 'the items of the reader fixtures (a soft-deleted vault item, unified items of other services) belong to no vault in scope' {
        $script:State.Routes['items'] = @{ Reply = Get-GraphReply -Row @(Read-ReaderFixtureRow -Name 'items.json') }
        $result = Get-VaultFacts -Context (New-TestContext -SourceCellRg 'rg-source')
        @($result.vaults).Count | Should -Be 0
        $result.coverage.reason | Should -BeExactly 'no-vaults-found'
        (Get-CallsOf -Route 'vaults').Count | Should -Be 0
    }

    It 'the placeholder group of the standalone call is no group: the subscription is read' {
        $result = Get-VaultFacts -Context (New-TestContext -SourceCellRg 'posture-scope')
        @($result.vaults).Count | Should -Be 1
        (Get-CallsOf -Route 'items').Count | Should -Be 0
    }

    It 'caps the vaults at maxVaults (default 25), reads the first by id and says partial(vault-limit)' {
        $rows = foreach ($number in 1..30) { New-VaultRow -Name ('rsv-{0:d2}' -f $number) }
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @($rows) }
        $result = Get-VaultFacts -Context (New-TestContext)
        @($result.vaults).Count | Should -Be 25
        $result.vaults[0].name | Should -BeExactly 'rsv-01'
        $result.vaults[24].name | Should -BeExactly 'rsv-25'
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'vault-limit'
        $result.coverage.scope.total | Should -Be 30
        $result.coverage.scope.inspected | Should -Be 25
        $result.coverage.scope.skipped | Should -Be 5
        $result.coverage.fraction | Should -BeGreaterThan 0.83
        $result.coverage.fraction | Should -BeLessThan 0.84
        (Get-CallsOf -Route 'proxy').Count | Should -Be 25 -Because 'no read is made for a vault that is not inspected'
    }

    It 'maxVaults is a limit at the boundary: exactly the limit is complete, one more is partial' {
        $rows = foreach ($number in 1..3) { New-VaultRow -Name ('rsv-{0:d2}' -f $number) }
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @($rows) }
        $exact = Get-VaultFacts -Context (New-TestContext) -Options @{ maxVaults = 3 }
        $exact.coverage.state | Should -BeExactly 'complete'
        $over = Get-VaultFacts -Context (New-TestContext) -Options @{ maxVaults = 2 }
        $over.coverage.state | Should -BeExactly 'partial'
        @($over.vaults).Count | Should -Be 2
        $over.coverage.scope.skipped | Should -Be 1
    }

    It 'no vault in the subscription is unavailable(no-vaults-found) with an empty array of vaults' {
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @() }
        $result = Get-VaultFacts -Context (New-TestContext)
        ($result.vaults -is [System.Array]) | Should -BeTrue
        @($result.vaults).Count | Should -Be 0
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'no-vaults-found'
        $result.coverage.fraction | Should -Be 0
        $result.coverage.scope.total | Should -Be 0
    }

    It 'a vault id that the answer does not hold is a vault with Unknown facts and the entry rbac, for that vault only' {
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @(New-VaultRow -Name 'rsv-a') }
        $ids = @((Get-VaultId -Name 'rsv-a'), (Get-VaultId -Name 'rsv-hidden'))
        $result = Get-VaultFacts -Context (New-TestContext) -Options @{ vaultIds = $ids }
        @($result.vaults).Count | Should -Be 2
        $hidden = Get-ReaderVault -Result $result -Name 'rsv-hidden'
        @($hidden.readErrors) | Should -Be @('rbac')
        $hidden.type | Should -BeExactly 'Microsoft.RecoveryServices/vaults'
        $hidden.subscriptionId | Should -BeExactly $script:SubscriptionId
        $hidden.facts.immutability.state | Should -BeExactly 'Unknown'
        $hidden.facts.resourceGuard.state | Should -BeExactly 'Unknown'
        $hidden.facts.resourceGuard.isolation | Should -BeExactly 'unknown'
        $hidden.facts.softDelete.state | Should -BeExactly 'Unknown'
        $hidden.facts.cmk.keySource | Should -BeExactly 'Unknown'
        $hidden.facts.publicAccess | Should -BeExactly 'Unknown'
        $hidden.facts.privateEndpoint.approvedCount | Should -BeNullOrEmpty
        $hidden.facts.redundancy | Should -BeExactly 'Unknown'
        $hidden.facts.crossRegionRestore | Should -BeExactly 'Unknown'
        $hidden.facts.crossSubscriptionRestore | Should -BeExactly 'Unknown'
        @((Get-ReaderVault -Result $result -Name 'rsv-a').readErrors).Count | Should -Be 0
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'rbac'
        $result.coverage.scope.failed | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 1
        (Get-CallsOf -Route 'proxy').Count | Should -Be 1 -Because 'nothing is read for a vault that is not visible'
    }

    It 'a Graph answer that says it was truncated is partial(timeout)' {
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @(New-VaultRow) -Truncated 'true' }
        $result = Get-VaultFacts -Context (New-TestContext)
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'timeout'
        @($result.vaults).Count | Should -Be 1
    }

    It 'a denied discovery is unavailable(rbac), a failing one unavailable(engine-error) and neither throws' -ForEach @(
        @{ Case = 'forbidden'; Phrase = 'Forbidden'; Code = 'AuthorizationFailed'; Reason = 'rbac' }
        @{ Case = 'unauthorized'; Phrase = 'Unauthorized'; Code = 'InvalidAuthenticationToken'; Reason = 'rbac' }
        @{ Case = 'server error'; Phrase = 'Internal Server Error'; Code = 'InternalServerError'; Reason = 'engine-error' }
        @{ Case = 'bad request'; Phrase = 'Bad Request'; Code = 'BadArgumentError'; Reason = 'engine-error' }
    ) {
        $script:State.Routes['vaults'] = @{ Reply = Get-AzFailure -Phrase $Phrase -Code $Code }
        $result = Get-VaultFacts -Context (New-TestContext)
        @($result.vaults).Count | Should -Be 0
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly $Reason
        $result.coverage.fraction | Should -Be 0
    }

    It 'a deadline that has passed is unavailable(timeout) and sends nothing' {
        $result = Get-VaultFacts -Context (New-TestContext -Deadline ([datetime]::UtcNow.AddMinutes(-1)))
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'timeout'
        $script:State.Calls.Count | Should -Be 0
    }
}

Describe 'Get-VaultFacts: what each value of the answer becomes' {
    BeforeEach { Reset-FactsTest }

    It 'reads <Case> as <Expected>' -ForEach $script:MappingRow {
        $row = New-VaultRow -Kind $Kind
        if ($Path -ceq 'storageSettings') { $row.properties.storageSettings[0].type = $Raw }
        else { Set-RowValue -Row $row.properties -Path $Path.Split('.') -Value $Raw }
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @($row) }
        $vault = (Get-VaultFacts -Context (New-TestContext)).vaults[0]
        Get-FactValue -Vault $vault -Fact $Fact -Member $Member | Should -BeExactly $Expected
    }

    It 'reads the previewRegion of a <Kind> vault in <Location> as <Expected>' -ForEach $script:PreviewRegionRow {
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @(New-VaultRow -Kind $Kind -Location $Location) }
        $vault = (Get-VaultFacts -Context (New-TestContext)).vaults[0]
        $vault.facts.softDelete.previewRegion | Should -Be $Expected
    }

    It 'reads a member that is absent from a vault that was read as the vault fact shapes say' {
        $row = New-VaultRow
        Remove-RowValue -Row $row.properties -Path @('securitySettings', 'immutabilitySettings')
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @($row) }
        $facts = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts
        $facts.immutability.state | Should -BeExactly 'Disabled'
        $facts.immutability.evidence | Should -BeExactly 'absent'
    }

    It 'reads an immutability member that is absent from a vault that is not Succeeded as Unknown, never as Disabled' {
        $row = New-VaultRow
        Set-RowValue -Row $row.properties -Path @('provisioningState') -Value 'Updating'
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @($row) }
        (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts.immutability.state | Should -BeExactly 'Unknown'
    }

    It 'reads a vault with no securitySettings at all as Unknown for the facts that live there' {
        $row = New-VaultRow
        Remove-RowValue -Row $row.properties -Path @('securitySettings')
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @($row) }
        $facts = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts
        $facts.immutability.state | Should -BeExactly 'Unknown'
        $facts.softDelete.state | Should -BeExactly 'Unknown'
        $facts.softDelete.retentionDays | Should -BeNullOrEmpty
    }

    It 'counts the approved private endpoint connections of the answer and says the evidence was read' {
        $row = New-VaultRow
        $connections = @(
            [pscustomobject]@{ name = 'a'; properties = [pscustomobject]@{ privateLinkServiceConnectionState = [pscustomobject]@{ status = 'Approved' } } }
            [pscustomobject]@{ name = 'b'; properties = [pscustomobject]@{ privateLinkServiceConnectionState = [pscustomobject]@{ status = 'approved' } } }
            [pscustomobject]@{ name = 'c'; properties = [pscustomobject]@{ privateLinkServiceConnectionState = [pscustomobject]@{ status = 'Pending' } } }
            [pscustomobject]@{ name = 'd'; properties = [pscustomobject]@{ privateLinkServiceConnectionState = [pscustomobject]@{ status = 'Rejected' } } }
        )
        Set-RowValue -Row $row.properties -Path @('privateEndpointConnections') -Value $connections
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @($row) }
        $endpoint = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts.privateEndpoint
        $endpoint.supported | Should -BeTrue
        $endpoint.approvedCount | Should -Be 2
        $endpoint.evidence | Should -BeExactly 'read'
    }

    It 'an empty list of private endpoint connections is a read count of zero' {
        $row = New-VaultRow
        Set-RowValue -Row $row.properties -Path @('privateEndpointConnections') -Value @()
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @($row) }
        $endpoint = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts.privateEndpoint
        $endpoint.approvedCount | Should -Be 0
        $endpoint.evidence | Should -BeExactly 'read'
    }

    It 'a Backup vault supports no private endpoint here and has no public access setting' {
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @(New-VaultRow -Kind 'backup' -Name 'bv-a') }
        $facts = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts
        $facts.publicAccess | Should -BeExactly 'NotApplicable'
        $facts.privateEndpoint.supported | Should -BeFalse
        $facts.privateEndpoint.approvedCount | Should -Be 0
    }

    It 'a customer key and an absent encryption member are told apart' {
        $absent = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts.cmk
        $absent.keySource | Should -BeExactly 'PlatformManaged'
        $absent.evidence | Should -BeExactly 'absent'
        $row = New-VaultRow
        Set-RowValue -Row $row.properties -Path @('encryption', 'keyVaultProperties', 'keyUri') -Value 'https://kv-example.vault.azure.net/keys/k1/0123456789abcdef'
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @($row) }
        $present = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts.cmk
        $present.keySource | Should -BeExactly 'CustomerManaged'
        $present.evidence | Should -BeExactly 'read'
        ($present | ConvertTo-Json -Compress) | Should -Not -Match 'kv-example' -Because 'the key uri is not a fact'
    }

    It 'reads a row that holds no properties at all as Unknown everywhere, never as a clean vault' {
        $row = New-VaultRow
        $row.PSObject.Properties.Remove('properties')
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @($row) }
        $vault = (Get-VaultFacts -Context (New-TestContext)).vaults[0]
        $vault.facts.immutability.state | Should -BeExactly 'Unknown'
        $vault.facts.softDelete.state | Should -BeExactly 'Unknown'
        $vault.facts.publicAccess | Should -BeExactly 'Unknown'
        $vault.facts.redundancy | Should -BeExactly 'Unknown'
    }
}

Describe 'Get-VaultFacts: the longest retention of the backup policies' {
    BeforeEach { Reset-FactsTest }

    It 'is the longest of the policy rows of that vault: the three live policies hold 30 days' {
        $vault = (Get-VaultFacts -Context (New-TestContext)).vaults[0]
        $vault.facts.immutability.longestPolicyRetentionDays | Should -Be 30
        $call = (Get-CallsOf -Route 'policies')
        $call.Count | Should -Be 1
        $call[0].Query | Should -Match 'recoveryservicesresources'
        $call[0].Query | Should -Match "type =~ 'microsoft\.recoveryservices/vaults/backuppolicies'"
        $call[0].Query | Should -Match "type =~ 'microsoft\.dataprotection/backupvaults/backuppolicies'"
    }

    It 'converts <Case> of a daily retention to days' -ForEach $script:RetentionRow {
        $rows = @(Get-PolicyRow)
        $rows[0].properties.retentionPolicy.dailySchedule.retentionDuration.count = $Count
        $rows[0].properties.retentionPolicy.dailySchedule.retentionDuration.durationType = $Unit
        $script:State.Routes['policies'] = @{ Reply = Get-GraphReply -Row @($rows[0]) }
        (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts.immutability.longestPolicyRetentionDays | Should -Be $Expected
    }

    It 'reads the weekly, monthly and yearly schedules and the policies of the sub-protection of a workload policy' {
        $row = @(Get-PolicyRow)[0]
        Set-RowValue -Row $row.properties.retentionPolicy -Path @('weeklySchedule') -Value ([pscustomobject]@{ retentionDuration = [pscustomobject]@{ count = 10; durationType = 'Weeks' } })
        Set-RowValue -Row $row.properties.retentionPolicy -Path @('monthlySchedule') -Value ([pscustomobject]@{ retentionDuration = [pscustomobject]@{ count = 6; durationType = 'Months' }; retentionScheduleFormatType = 'Weekly' })
        Set-RowValue -Row $row.properties.retentionPolicy -Path @('yearlySchedule') -Value ([pscustomobject]@{ retentionDuration = [pscustomobject]@{ count = 3; durationType = 'Years' } })
        $workload = @(Get-PolicyRow)[2]
        $workload.properties.subProtectionPolicy[0].retentionPolicy.dailySchedule.retentionDuration.count = 1000
        $script:State.Routes['policies'] = @{ Reply = Get-GraphReply -Row @($row) }
        (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts.immutability.longestPolicyRetentionDays | Should -Be (3 * 366)
        $script:State.Routes['policies'] = @{ Reply = Get-GraphReply -Row @($workload) }
        (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts.immutability.longestPolicyRetentionDays | Should -Be 1000
    }

    It 'reads the simple retention policy of a log schedule' {
        $workload = @(Get-PolicyRow)[2]
        $workload.properties.subProtectionPolicy[1].retentionPolicy.retentionDuration.count = 90
        $workload.properties.subProtectionPolicy[0].retentionPolicy.dailySchedule.retentionDuration.count = 5
        $script:State.Routes['policies'] = @{ Reply = Get-GraphReply -Row @($workload) }
        (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts.immutability.longestPolicyRetentionDays | Should -Be 90
    }

    It 'reads the delete-after duration of a Backup vault policy as an ISO 8601 duration of <Case>' -ForEach $script:IsoRetentionRow {
        $policy = [pscustomobject]@{
            id         = (Get-VaultId -Name 'bv-a' -Kind 'backup') + '/backupPolicies/policy-1'
            properties = [pscustomobject]@{ policyRules = @([pscustomobject]@{ objectType = 'AzureRetentionRule'; isDefault = $true; lifecycles = @([pscustomobject]@{ deleteAfter = [pscustomobject]@{ objectType = 'AbsoluteDeleteOption'; duration = $Duration } }) }) }
        }
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @(New-VaultRow -Kind 'backup' -Name 'bv-a') }
        $script:State.Routes['policies'] = @{ Reply = Get-GraphReply -Row @($policy) }
        (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts.immutability.longestPolicyRetentionDays | Should -Be $Expected
    }

    It 'takes the policies of each vault from its own rows and leaves a vault with no policy row at null' {
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @((New-VaultRow -Name 'rsv-a'), (New-VaultRow -Name 'rsv-b')) }
        $rowsA = @(Get-PolicyRow -VaultId (Get-VaultId -Name 'rsv-a'))
        $script:State.Routes['policies'] = @{ Reply = Get-GraphReply -Row @($rowsA) }
        $result = Get-VaultFacts -Context (New-TestContext)
        (Get-ReaderVault -Result $result -Name 'rsv-a').facts.immutability.longestPolicyRetentionDays | Should -Be 30
        (Get-ReaderVault -Result $result -Name 'rsv-b').facts.immutability.longestPolicyRetentionDays | Should -BeNullOrEmpty
        $result.coverage.state | Should -BeExactly 'complete' -Because 'a vault with no policy has nothing to compare, which is not a failed read'
    }

    It 'a denied or failing policy read leaves the value at null and adds the entry for the vaults of that subscription' -ForEach @(
        @{ Case = 'denied'; Phrase = 'Forbidden'; Code = 'AuthorizationFailed'; Token = 'rbac' }
        @{ Case = 'failing'; Phrase = 'Internal Server Error'; Code = 'InternalServerError'; Token = 'engine-error' }
    ) {
        $script:State.Routes['policies'] = @{ Reply = Get-AzFailure -Phrase $Phrase -Code $Code }
        $result = Get-VaultFacts -Context (New-TestContext)
        $vault = $result.vaults[0]
        $vault.facts.immutability.longestPolicyRetentionDays | Should -BeNullOrEmpty
        @($vault.readErrors) | Should -Be @($Token)
        $vault.facts.softDelete.state | Should -BeExactly 'On' -Because 'the other facts are still read'
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly $Token
    }
}

Describe 'Get-VaultFacts: the Resource Guard of a vault' {
    BeforeEach { Reset-FactsTest }

    BeforeAll {
        function Set-Proxy {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][hashtable]$ByVault)
            $captured = $ByVault
            $default = Get-AzReply -Body (Get-Content -LiteralPath (Join-Path $script:FixtureDir 'proxies-empty.json') -Raw | ConvertFrom-Json)
            $script:State.Routes['proxy'] = @{ Respond = ({
                        param($call)
                        foreach ($name in $captured.Keys) { if ($call.Url -cmatch ('/' + [regex]::Escape($name) + '/backupResourceGuardProxies')) { return $captured[$name] } }
                        $default
                    }.GetNewClosure())
            }
        }
        function Get-GuardReply {
            param([string]$GuardId)
            Get-AzReply -Body ([ordered]@{ value = @([ordered]@{ id = 'x'; name = 'VaultProxy-1'; properties = [ordered]@{ resourceGuardResourceId = $GuardId } }) })
        }
        function Get-GuardId {
            param([string]$Subscription = $script:SubscriptionId)
            '/subscriptions/{0}/resourceGroups/rg-guard/providers/Microsoft.DataProtection/resourceGuards/guard-1' -f $Subscription
        }
    }

    It 'reads the proxies of a Recovery Services vault at api-version 2026-10-01 and of a Backup vault at 2026-07-01' {
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @((New-VaultRow -Name 'rsv-a'), (New-VaultRow -Name 'bv-a' -Kind 'backup')) }
        $null = Get-VaultFacts -Context (New-TestContext)
        $urls = @((Get-CallsOf -Route 'proxy') | ForEach-Object { $_.Url })
        $urls | Should -Contain ('https://management.azure.com' + (Get-VaultId -Name 'rsv-a') + '/backupResourceGuardProxies?api-version=2026-10-01')
        $urls | Should -Contain ('https://management.azure.com' + (Get-VaultId -Name 'bv-a' -Kind 'backup') + '/backupResourceGuardProxies?api-version=2026-07-01')
    }

    It 'no proxy is state None and an isolation that is unknown, and the subscription list is not read' {
        $facts = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts
        $facts.resourceGuard.state | Should -BeExactly 'None'
        $facts.resourceGuard.isolation | Should -BeExactly 'unknown'
        (Get-CallsOf -Route 'subscriptions').Count | Should -Be 0
    }

    It 'a guard in the subscription of the vault is Enabled and same-subscription, without reading the subscription list' {
        Set-Proxy -ByVault @{ $script:VaultName = (Get-GuardReply -GuardId (Get-GuardId)) }
        $facts = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts
        $facts.resourceGuard.state | Should -BeExactly 'Enabled'
        $facts.resourceGuard.isolation | Should -BeExactly 'same-subscription'
        (Get-CallsOf -Route 'subscriptions').Count | Should -Be 0
    }

    It 'a guard in the subscription of the vault is compared without regard to case' {
        Set-Proxy -ByVault @{ $script:VaultName = (Get-GuardReply -GuardId (Get-GuardId -Subscription $script:SubscriptionId.ToUpperInvariant())) }
        (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts.resourceGuard.isolation | Should -BeExactly 'same-subscription'
    }

    It 'a guard in another subscription that the caller can list is different-subscription' {
        Set-Proxy -ByVault @{ $script:VaultName = (Get-GuardReply -GuardId (Get-GuardId -Subscription $script:OtherSubscriptionId)) }
        $script:State.Routes['subscriptions'] = @{ Reply = Get-AzReply -Body ([ordered]@{ value = @([ordered]@{ subscriptionId = $script:SubscriptionId }, [ordered]@{ subscriptionId = $script:OtherSubscriptionId.ToUpperInvariant() }) }) }
        $facts = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts
        $facts.resourceGuard.state | Should -BeExactly 'Enabled'
        $facts.resourceGuard.isolation | Should -BeExactly 'different-subscription'
    }

    It 'a guard in a subscription that the caller cannot list is inferred to be in another tenant' {
        Set-Proxy -ByVault @{ $script:VaultName = (Get-GuardReply -GuardId (Get-GuardId -Subscription $script:OtherSubscriptionId)) }
        (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts.resourceGuard.isolation | Should -BeExactly 'different-tenant-inferred'
    }

    It 'a subscription list with a continuation that does not show the guard subscription is unknown, never inferred' {
        Set-Proxy -ByVault @{ $script:VaultName = (Get-GuardReply -GuardId (Get-GuardId -Subscription $script:OtherSubscriptionId)) }
        $script:State.Routes['subscriptions'] = @{ Reply = Get-AzReply -Body ([ordered]@{ value = @([ordered]@{ subscriptionId = $script:SubscriptionId }); nextLink = 'https://management.azure.com/subscriptions?api-version=2022-12-01&$skiptoken=abc' }) }
        $facts = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts
        $facts.resourceGuard.state | Should -BeExactly 'Enabled'
        $facts.resourceGuard.isolation | Should -BeExactly 'unknown'
    }

    It 'a subscription list that cannot be read leaves the isolation unknown and adds the entry to that vault' -ForEach @(
        @{ Case = 'denied'; Phrase = 'Forbidden'; Code = 'AuthorizationFailed'; Token = 'rbac' }
        @{ Case = 'failing'; Phrase = 'Internal Server Error'; Code = 'InternalServerError'; Token = 'engine-error' }
    ) {
        Set-Proxy -ByVault @{ $script:VaultName = (Get-GuardReply -GuardId (Get-GuardId -Subscription $script:OtherSubscriptionId)) }
        $script:State.Routes['subscriptions'] = @{ Reply = Get-AzFailure -Phrase $Phrase -Code $Code }
        $vault = (Get-VaultFacts -Context (New-TestContext)).vaults[0]
        $vault.facts.resourceGuard.state | Should -BeExactly 'Enabled'
        $vault.facts.resourceGuard.isolation | Should -BeExactly 'unknown'
        @($vault.readErrors) | Should -Be @($Token)
    }

    It 'reads the subscription list once for any number of vaults' {
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @((New-VaultRow -Name 'rsv-a'), (New-VaultRow -Name 'rsv-b'), (New-VaultRow -Name 'rsv-c')) }
        Set-Proxy -ByVault @{
            'rsv-a' = (Get-GuardReply -GuardId (Get-GuardId -Subscription $script:OtherSubscriptionId))
            'rsv-b' = (Get-GuardReply -GuardId (Get-GuardId -Subscription $script:OtherSubscriptionId))
            'rsv-c' = (Get-GuardReply -GuardId (Get-GuardId -Subscription '00000000-0000-0000-0000-00000000000c'))
        }
        $result = Get-VaultFacts -Context (New-TestContext)
        (Get-CallsOf -Route 'subscriptions').Count | Should -Be 1
        @($result.vaults | ForEach-Object { $_.facts.resourceGuard.isolation }) | Should -Be @('different-tenant-inferred', 'different-tenant-inferred', 'different-tenant-inferred')
    }

    It 'a denied proxy read falls back to the vault property, leaves the isolation unknown and adds rbac for that vault only' {
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @((New-VaultRow -Name 'rsv-a'), (New-VaultRow -Name 'rsv-b')) }
        Set-Proxy -ByVault @{ 'rsv-a' = (Get-AzFailure -Phrase 'Forbidden' -Code 'AuthorizationFailed') }
        $result = Get-VaultFacts -Context (New-TestContext)
        $denied = Get-ReaderVault -Result $result -Name 'rsv-a'
        @($denied.readErrors) | Should -Be @('rbac')
        $denied.facts.resourceGuard.state | Should -BeExactly 'None' -Because 'multiUserAuthorization of the vault says Disabled'
        $denied.facts.resourceGuard.isolation | Should -BeExactly 'unknown'
        @((Get-ReaderVault -Result $result -Name 'rsv-b').readErrors).Count | Should -Be 0
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'rbac'
        $result.coverage.scope.failed | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 1
    }

    It 'a denied proxy read of a vault whose property says Enabled gives state Enabled and an unknown isolation' {
        $row = New-VaultRow
        Set-RowValue -Row $row.properties -Path @('securitySettings', 'multiUserAuthorization') -Value 'Enabled'
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @($row) }
        Set-Proxy -ByVault @{ $script:VaultName = (Get-AzFailure -Phrase 'Forbidden' -Code 'AuthorizationFailed') }
        $facts = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts
        $facts.resourceGuard.state | Should -BeExactly 'Enabled'
        $facts.resourceGuard.isolation | Should -BeExactly 'unknown'
    }

    It 'a denied proxy read of a Backup vault falls back to isVaultProtectedByResourceGuard' -ForEach @(
        @{ Flag = $true; Expected = 'Enabled' }
        @{ Flag = $false; Expected = 'None' }
    ) {
        $row = New-VaultRow -Kind 'backup' -Name 'bv-a'
        $row.properties.isVaultProtectedByResourceGuard = $Flag
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @($row) }
        Set-Proxy -ByVault @{ 'bv-a' = (Get-AzFailure -Phrase 'Forbidden' -Code 'AuthorizationFailed') }
        $facts = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts
        $facts.resourceGuard.state | Should -BeExactly $Expected
        $facts.resourceGuard.isolation | Should -BeExactly 'unknown'
    }

    It 'the proxy list decides when it is read: a vault property that says Enabled does not make a vault with no proxy Enabled' {
        $row = New-VaultRow
        Set-RowValue -Row $row.properties -Path @('securitySettings', 'multiUserAuthorization') -Value 'Enabled'
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @($row) }
        $facts = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts
        $facts.resourceGuard.state | Should -BeExactly 'None' -Because 'the proxy list is a live read, and the Resource Graph row is a cache'
        $facts.resourceGuard.isolation | Should -BeExactly 'unknown'
    }

    It 'a failing proxy read is the entry engine-error for that vault' {
        Set-Proxy -ByVault @{ $script:VaultName = (Get-AzFailure -Phrase 'Internal Server Error' -Code 'InternalServerError') }
        $vault = (Get-VaultFacts -Context (New-TestContext)).vaults[0]
        @($vault.readErrors) | Should -Be @('engine-error')
    }

    It 'a vault of a proxy answer that holds a guard with no id is Enabled with an unknown isolation' {
        $script:State.Routes['proxy'] = @{ Reply = Get-AzReply -Body ([ordered]@{ value = @([ordered]@{ id = 'x'; name = 'VaultProxy-1'; properties = [ordered]@{} }) }) }
        $facts = (Get-VaultFacts -Context (New-TestContext)).vaults[0].facts
        $facts.resourceGuard.state | Should -BeExactly 'Enabled'
        $facts.resourceGuard.isolation | Should -BeExactly 'unknown'
    }
}

Describe 'Get-VaultFacts: one read for each RunId' {
    BeforeEach { Reset-FactsTest }

    It 'a second call with the same RunId sends nothing and returns the same facts' {
        $context = New-TestContext
        $first = Get-VaultFacts -Context $context
        $count = $script:State.Calls.Count
        $count | Should -BeGreaterThan 0
        $second = Get-VaultFacts -Context $context
        $script:State.Calls.Count | Should -Be $count
        ($second | ConvertTo-Json -Depth 12 -Compress) | Should -BeExactly ($first | ConvertTo-Json -Depth 12 -Compress)
    }

    It 'the options of the first call decide the scope for the RunId' {
        $context = New-TestContext
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @((New-VaultRow -Name 'rsv-a'), (New-VaultRow -Name 'rsv-b')) }
        $null = Get-VaultFacts -Context $context -Options @{ vaultIds = @((Get-VaultId -Name 'rsv-b')) }
        $second = Get-VaultFacts -Context $context -Options @{ maxVaults = 5 }
        @($second.vaults | ForEach-Object { $_.name }) | Should -Be @('rsv-b')
    }

    It 'a caller that changes what it was given does not change what the next caller gets' {
        $context = New-TestContext
        $first = Get-VaultFacts -Context $context
        $first.vaults[0].facts.immutability.state = 'Locked'
        $first.vaults[0].readErrors = @('rbac')
        $first.coverage.state = 'partial'
        $second = Get-VaultFacts -Context $context
        $second.vaults[0].facts.immutability.state | Should -BeExactly 'Disabled'
        @($second.vaults[0].readErrors).Count | Should -Be 0
        $second.coverage.state | Should -BeExactly 'complete'
    }

    It 'another RunId reads again' {
        $null = Get-VaultFacts -Context (New-TestContext)
        $count = $script:State.Calls.Count
        $null = Get-VaultFacts -Context (New-TestContext)
        $script:State.Calls.Count | Should -Be (2 * $count)
    }

    It 'a result that holds a timeout is not remembered: the next call, with its own deadline, reads again' {
        $context = New-TestContext
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @(New-VaultRow) -Truncated 'true' }
        $first = Get-VaultFacts -Context $context
        $first.coverage.reason | Should -BeExactly 'timeout'
        $count = $script:State.Calls.Count
        $script:State.Routes['vaults'] = @{ Reply = Get-GraphReply -Row @(New-VaultRow) }
        $second = Get-VaultFacts -Context $context
        $script:State.Calls.Count | Should -BeGreaterThan $count
        $second.coverage.state | Should -BeExactly 'complete'
    }

    It 'a refused call is not remembered' {
        $context = New-TestContext
        { Get-VaultFacts -Context $context -Options @{ maxVaults = 0 } } | Should -Throw -ErrorId 'VaultReadError'
        $result = Get-VaultFacts -Context $context
        $result.coverage.state | Should -BeExactly 'complete'
    }

    It 'remembers a bounded number of runs: the oldest of 17 is read again' {
        $first = New-TestContext
        $null = Get-VaultFacts -Context $first
        foreach ($number in 1..16) { $null = Get-VaultFacts -Context (New-TestContext) }
        $count = $script:State.Calls.Count
        $null = Get-VaultFacts -Context $first
        $script:State.Calls.Count | Should -BeGreaterThan $count -Because 'the memory of the reader is bounded'
        $script:State.Calls.Count - $count | Should -BeLessThan 12
    }
}

Describe 'Get-VaultFacts: what the module may do' {
    It 'is ASCII text, so that no editor or shell changes it' {
        [System.IO.File]::ReadAllText($script:FactsPath) | Should -Not -Match '[^\x00-\x7F]'
    }

    It 'parses without an error and calls no command that writes, deletes or reaches Azure on its own' {
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:FactsPath, [ref]$tokens, [ref]$parseErrors)
        @($parseErrors) | Should -BeNullOrEmpty
        $commands = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        $commands | Should -Contain 'Invoke-ScanAzGraph'
        $commands | Should -Contain 'Invoke-ScanAzRest'
        foreach ($forbidden in 'az', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Out-File', 'Set-Content', 'Add-Content', 'New-Item', 'Remove-Item', 'Write-Host', 'Start-Process', 'Invoke-Expression', 'Set-AzContext', 'Connect-AzAccount') {
            $commands | Should -Not -Contain $forbidden
        }
    }

    It 'sends no verb but GET to Invoke-ScanAzRest and every Resource Graph call through Invoke-ScanAzGraph' {
        $text = [System.IO.File]::ReadAllText($script:FactsPath)
        $text | Should -Not -Match '(?i)-Method\s+(PUT|POST|PATCH|DELETE)'
        $text | Should -Not -Match '(?i)\bmanagement\.azure\.com/providers/Microsoft\.ResourceGraph'
    }

    It 'has no empty catch block' {
        $text = [System.IO.File]::ReadAllText($script:FactsPath)
        $text | Should -Not -Match 'catch\s*\{\s*\}'
    }

    It 'changes case only with the invariant culture: no ToLower or ToUpper, which follow the culture of the process' {
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:FactsPath, [ref]$tokens, [ref]$parseErrors)
        $found = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Member.Value -cin @('ToLower', 'ToUpper') }, $true))
        $found.Count | Should -Be 0 -Because 'a Turkish capital I would not become an i'
    }
}
