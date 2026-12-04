#Requires -Version 7.4
#Requires -Modules Pester

# src/scripts/dr-pipeline/lib/RestorePreflight.psm1, Test-RestorePreflight (the pre-flight of the restore-provider-result contract). What it guards: the result is
# {checks[{id, state, reason}]} in the order of the input, the function never throws (a check that errors is unavailable with check-error, and the message of
# the service never reaches the reason), it reads only (GET and the Resource Graph query, nothing else), and each of the eight core checks fails closed and
# names the missing item: private-endpoint is workload-aware (a VM restore passes with public access denied and no endpoint), private-dns needs
# the twin network linked to the three zones, target-group refuses the source group and the protected groups, target-vnet reads the context only, key-access
# needs a literal proof, role reads the permissions of the caller (a refused read is probe-unavailable) with the matching of the core-security group, quota compares
# the headroom of cores and of a named family, region compares the vault and the twin. An id nobody owns plus a Test script block is the extension
# point; a core id never takes one. The real wrapper (Invoke-ScanAzRest, Invoke-ScanAzGraph) runs over the fake of ARM of the provider suite: az is the only
# thing that is mocked, in the scope of ScanEngine.Common, and the harness runs inside the offline guard. The answers are the observed-shape fixtures where they exist
# (the vault, the usages, the permissions: tests/stage-framework/fixtures/observed-shape); the restricted-identity and the zone cases are synthetic.

BeforeDiscovery {
    $script:WorkloadCase = @(
        @{ Label = 'sql'; Workload = 'sql' }
        @{ Label = 'a workload that is not named'; Workload = '' }
        @{ Label = 'VM in capitals (the exemption is the exact token vm)'; Workload = 'VM' }
        @{ Label = 'vm with a space around it'; Workload = ' vm ' }
    )
    $script:BadVaultIdCase = @(
        @{ Label = 'a subscription id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003' }
        @{ Label = 'a resource group id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault' }
        @{ Label = 'a vault of another provider'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.Storage/storageAccounts/vault1' }
        @{ Label = 'an id with a query'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault1?x=1' }
        @{ Label = 'an id with an ampersand'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault1&x' }
        @{ Label = 'an id with a dot-dot segment'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/..' }
        @{ Label = 'an id with a trailing line feed'; Id = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault1`n" }
        @{ Label = 'a child of a vault'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault1/backupPolicies/p1' }
        @{ Label = 'the url that the service returns as a vault id'; Id = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault1' }
        @{ Label = 'a vault name with a Kelvin sign (a look-alike of the letter k)'; Id = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault$([char]0x212A)" }
        @{ Label = 'a vault name with a zero-width space'; Id = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault$([char]0x200B)1" }
        @{ Label = 'a vault name with a soft hyphen'; Id = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault$([char]0x00AD)1" }
    )
    $script:BadEntryCase = @(
        @{ Label = 'an empty id'; Entry = '' }
        @{ Label = 'an id with a space'; Entry = 'private dns' }
        @{ Label = 'an id in capitals'; Entry = 'Role' }
        @{ Label = 'an id with a line feed'; Entry = "role`n" }
        @{ Label = 'an id that is too long'; Entry = ('a' * 65) }
        @{ Label = 'a number'; Entry = 7 }
        @{ Label = 'a hashtable without an Id'; Entry = @{ Scope = 'x' } }
        @{ Label = 'a hashtable whose Id is a number'; Entry = @{ Id = 5 } }
        @{ Label = 'a hashtable whose Id is an array'; Entry = @{ Id = @('role', 'quota') } }
    )
    $script:MatcherCase = @(
        @{ Label = 'the exact action'; RoleAction = @('Microsoft.Compute/virtualMachines/write'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/write'; Expected = $true }
        @{ Label = 'the exact action in another letter case'; RoleAction = @('MICROSOFT.COMPUTE/VIRTUALMACHINES/WRITE'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/write'; Expected = $true }
        @{ Label = 'another action of the same type'; RoleAction = @('Microsoft.Compute/virtualMachines/read'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/write'; Expected = $false }
        @{ Label = 'a lone star'; RoleAction = @('*'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/write'; Expected = $true }
        @{ Label = 'a provider star'; RoleAction = @('Microsoft.Compute/*'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/write'; Expected = $true }
        @{ Label = 'a provider star of another provider'; RoleAction = @('Microsoft.Network/*'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/write'; Expected = $false }
        @{ Label = 'a star in front of read'; RoleAction = @('*/read'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/read'; Expected = $true }
        @{ Label = 'a star in front of read and a write action'; RoleAction = @('*/read'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/write'; Expected = $false }
        @{ Label = 'a star in the middle'; RoleAction = @('Microsoft.Compute/*/write'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/write'; Expected = $true }
        @{ Label = 'two stars'; RoleAction = @('Microsoft.*/virtualMachines/*'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/restart/action'; Expected = $true }
        @{ Label = 'a star that crosses a slash'; RoleAction = @('Microsoft.Compute/*'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/extensions/write'; Expected = $true }
        @{ Label = 'a pattern that is longer than the action'; RoleAction = @('Microsoft.Compute/virtualMachines/write/extra'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/write'; Expected = $false }
        @{ Label = 'a pattern that is a prefix of the action'; RoleAction = @('Microsoft.Compute/virtualMachines'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/write'; Expected = $false }
        @{ Label = 'a not-action that removes the action'; RoleAction = @('*'); NotAction = @('Microsoft.Compute/virtualMachines/write'); Action = 'Microsoft.Compute/virtualMachines/write'; Expected = $false }
        @{ Label = 'a not-action of another action'; RoleAction = @('*'); NotAction = @('Microsoft.Compute/virtualMachines/delete'); Action = 'Microsoft.Compute/virtualMachines/write'; Expected = $true }
        @{ Label = 'a not-action with a star'; RoleAction = @('*'); NotAction = @('Microsoft.Compute/*'); Action = 'Microsoft.Compute/virtualMachines/write'; Expected = $false }
        @{ Label = 'a Kelvin sign in the pattern where the action has a k'; RoleAction = @("Microsoft.Networ$([char]0x212A)/networkInterfaces/read"); NotAction = @(); Action = 'Microsoft.Network/networkInterfaces/read'; Expected = $false }
        @{ Label = 'a dotted Turkish capital I in the pattern where the action has an i'; RoleAction = @("Microsoft.Compute/v$([char]0x0130)rtualMachines/read"); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/read'; Expected = $false }
        @{ Label = 'a dotless Turkish i in the pattern where the action has an i'; RoleAction = @("Microsoft.Compute/v$([char]0x0131)rtualMachines/read"); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/read'; Expected = $false }
        @{ Label = 'no role action at all'; RoleAction = @(); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/read'; Expected = $false }
        @{ Label = 'a regular expression character in the pattern'; RoleAction = @('Microsoft.Compute/virtualMachines/re.d'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/read'; Expected = $false }
        @{ Label = 'a question mark in the pattern'; RoleAction = @('Microsoft.Compute/virtualMachines/rea?'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/read'; Expected = $false }
        @{ Label = 'a bracket in the pattern'; RoleAction = @('Microsoft.Compute/virtualMachines/[r]ead'); NotAction = @(); Action = 'Microsoft.Compute/virtualMachines/read'; Expected = $false }
    )
    $script:BadScopeCase = @(
        @{ Label = 'an id with a query'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault?x=1' }
        @{ Label = 'an id with an ampersand'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault&x' }
        @{ Label = 'an id with a dot-dot segment'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/..' }
        @{ Label = 'an id with a trailing line feed'; Scope = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault`n" }
        @{ Label = 'an id with a percent sign'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg%2Fvault' }
        @{ Label = 'an id with a space'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg vault' }
        @{ Label = 'a url'; Scope = 'https://management.azure.com/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault' }
        @{ Label = 'a name and not an id'; Scope = 'vault1' }
        @{ Label = 'a subscription that is not a guid'; Scope = '/subscriptions/not-a-guid/resourceGroups/rg-vault' }
        @{ Label = 'an empty text'; Scope = '' }
        @{ Label = 'a group name with a Kelvin sign (a look-alike of the letter k)'; Scope = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-$([char]0x212A)" }
        @{ Label = 'a group name with a zero-width space'; Scope = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg$([char]0x200B)vault" }
        @{ Label = 'a group name with a soft hyphen'; Scope = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg$([char]0x00AD)vault" }
        @{ Label = 'a group name with a letter that has an accent'; Scope = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-t$([char]0xE9)" }
    )
    $script:BadRequirementCase = @(
        @{ Label = 'an action with a star'; Action = 'Microsoft.Compute/*' }
        @{ Label = 'a lone star'; Action = '*' }
        @{ Label = 'an action that is not a provider operation'; Action = 'read everything' }
        @{ Label = 'an action with a line feed'; Action = "Microsoft.Compute/virtualMachines/read`n" }
        @{ Label = 'an empty action'; Action = '' }
        @{ Label = 'an action of one segment (a provider and no operation)'; Action = 'Microsoft.Compute' }
        @{ Label = 'an action of one word'; Action = 'read' }
    )
    # A twin subscription that is no GUID: the checks that read in it say that they do not know the twin and read nothing.
    $script:BadTwinSubscriptionCase = @(
        @{ Label = 'a GUID with a path behind it'; Subscription = '00000000-0000-0000-0000-000000000003/../x' }
        @{ Label = 'a name'; Subscription = 'not-a-guid' }
        @{ Label = 'a GUID with a line feed after it'; Subscription = "00000000-0000-0000-0000-000000000003`n" }
    )
    # A PermissionsReadOnResource that is no boolean: the manifest says whether the read works, and only true and false say it.
    $script:NotBooleanReadCase = @(
        @{ Label = 'the text false'; Value = 'false' }
        @{ Label = 'the text true'; Value = 'true' }
        @{ Label = 'the number zero'; Value = 0 }
        @{ Label = 'the number one'; Value = 1 }
    )
    $script:ExtensionBadAnswerCase = @(
        @{ Label = 'nothing'; Body = { $null } }
        @{ Label = 'a string'; Body = { 'pass' } }
        @{ Label = 'a state that is neither pass nor unavailable'; Body = { @{ state = 'maybe' } } }
        @{ Label = 'a state in capitals'; Body = { @{ state = 'PASS' } } }
        @{ Label = 'an answer with no state'; Body = { @{ reason = 'x' } } }
        @{ Label = 'two answers'; Body = { @{ state = 'pass' }; @{ state = 'pass' } } }
        @{ Label = 'a number'; Body = { 1 } }
    )
    # A character that the text comparison of the culture ignores (ICU): 'vm' -ceq ('vm' + U+200B) is true on PowerShell 7, so an exact word has to be compared ordinally.
    $script:InvisibleCase = @(
        @{ Label = 'a zero-width space after the word'; Mark = [string][char]0x200B; Where = 'after' }
        @{ Label = 'a soft hyphen after the word'; Mark = [string][char]0x00AD; Where = 'after' }
        @{ Label = 'a zero-width space inside the word'; Mark = [string][char]0x200B; Where = 'inside' }
        @{ Label = 'a soft hyphen inside the word'; Mark = [string][char]0x00AD; Where = 'inside' }
    )
    # A usage counter of the compute usages that cannot be read: a member that is missing, text, null or a boolean, for each of the two members, on the counter that the check always
    # compares (cores) and on a family that it compares when the check names it.
    $unreadable = @(
        @{ Label = 'currentValue is missing'; Edit = { param($row) $row.PSObject.Properties.Remove('currentValue') } }
        @{ Label = 'limit is missing'; Edit = { param($row) $row.PSObject.Properties.Remove('limit') } }
        @{ Label = 'currentValue is text'; Edit = { param($row) $row.currentValue = '5' } }
        @{ Label = 'limit is text'; Edit = { param($row) $row.limit = '100' } }
        @{ Label = 'currentValue is null'; Edit = { param($row) $row.currentValue = $null } }
        @{ Label = 'limit is null'; Edit = { param($row) $row.limit = $null } }
        @{ Label = 'currentValue is a boolean'; Edit = { param($row) $row.currentValue = $true } }
        @{ Label = 'limit is a boolean'; Edit = { param($row) $row.limit = $true } }
    )
    $script:UnreadableCounterCase = @(foreach ($counter in @('cores', 'standardBSFamily')) {
            foreach ($case in $unreadable) { @{ Counter = $counter; Label = "the counter $counter has no readable value ($($case.Label))"; Edit = $case.Edit } }
        })
}

BeforeAll {
    # The modules that were loaded before this file loaded anything: AfterAll removes only what this file loaded (a lib that another file's modules still hold has to stay, or they are orphaned).
    $script:LoadedBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:PreflightPath = Join-Path $script:LibDir 'RestorePreflight.psm1'
    $script:ScanModule = Join-Path $script:LibDir 'ScanEngine.Common.psm1'
    $script:ScanRbacScript = Join-Path $script:RepoRoot 'scripts' 'Grant-ForgeScanRbac.ps1'
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' '_common.ps1')

    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:OtherSub = '00000000-0000-0000-0000-000000000002'
    $script:Run = 'dr-20261105-0a1b2c3d'
    $script:SourceRg = 'rg-bcdr-cell-k1'
    $script:TwinRg = 'rg-twin'
    $script:VaultRg = 'rg-vault'
    $script:ZoneRg = 'rg-dns'
    $script:TwinVnetId = "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)/providers/Microsoft.Network/virtualNetworks/vnet-twin"
    $script:VaultId = "/subscriptions/$($script:Sub)/resourceGroups/$($script:VaultRg)/providers/Microsoft.RecoveryServices/vaults/vault1"
    $script:BackupZone = 'privatelink.wus.backup.windowsazure.com'
    $script:BlobZone = 'privatelink.blob.core.windows.net'
    $script:QueueZone = 'privatelink.queue.core.windows.net'
    $script:Sentinel = 'fake-arm-message-sentinel-5b2c'

    # az is never reached: a global function that throws stands in front of the real command; the harness runs inside the offline guard. A function that was there before this file is given back in AfterAll.
    $script:PriorAz = $(if (Test-Path -LiteralPath 'Function:\az') { (Get-Item -LiteralPath 'Function:\az').Definition } else { $null })
    function global:az { throw 'az was called by a test that must never call it' }

    # The import order: the module under test (it imports the lib modules itself, plainly), the lib module without -Force, Mock az in BeforeEach.
    Import-Module $script:PreflightPath -ErrorAction Stop
    Import-Module $script:ScanModule -ErrorAction Stop

    function New-Ctx {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([AllowNull()][object]$VnetId = $script:TwinVnetId, [string]$Region = 'westus', [AllowNull()][object]$DeadlineUtc = $null, [object[]]$RestoredRef = @())
        [pscustomobject]@{
            Stage          = 'restore'
            RunId          = $script:Run
            SubscriptionId = $script:Sub
            Region         = $Region
            SourceCellRg   = $script:SourceRg
            TwinRg         = $script:TwinRg
            Twin           = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = $script:TwinRg; Region = $Region; VnetId = $VnetId }
            Restore        = [pscustomobject]@{ Provider = $null; RecoveryPoint = $null; Timings = [pscustomobject]@{}; RestoredRefs = @($RestoredRef); CleanupRefs = @() }
            Manifest       = $null
            DeadlineUtc    = $DeadlineUtc
        }
    }

    function Invoke-Check {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '', Justification = 'A helper of a test.')]
        param([Parameter(Mandatory)][object]$Check, [pscustomobject]$Context = (New-Ctx))
        $result = Test-RestorePreflight -Context $Context -Checks @($Check)
        @($result.checks)[0]
    }

    function Set-VaultAnswer {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Public = 'Enabled', [object[]]$ConnectionStatus = @(), [string]$Location = 'westus', [switch]$WithoutPublic, [string]$Id = $script:VaultId)
        $vault = Get-ObservedFixtureText -RepoRoot $script:RepoRoot -Relative 'vault/vault.json' | ConvertFrom-Json
        $vault.id = $Id
        $vault.name = ($Id -split '/')[-1]
        $vault.location = $Location
        if ($WithoutPublic) { $vault.properties.PSObject.Properties.Remove('publicNetworkAccess') }
        else { $vault.properties.publicNetworkAccess = $Public }
        if ($ConnectionStatus.Count -gt 0) {
            $connections = @(foreach ($status in $ConnectionStatus) {
                    [ordered]@{
                        id         = "$Id/privateEndpointConnections/pe-$([guid]::NewGuid().ToString('N'))"
                        properties = [ordered]@{
                            privateEndpoint                   = [ordered]@{ id = "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)/providers/Microsoft.Network/privateEndpoints/pe1" }
                            privateLinkServiceConnectionState = [ordered]@{ status = $status; description = 'a test'; actionRequired = 'None' }
                            provisioningState                 = 'Succeeded'
                        }
                    }
                })
            $vault.properties | Add-Member -NotePropertyName privateEndpointConnections -NotePropertyValue $connections -Force
        }
        $pattern = [regex]::Escape($Id) + '\?api-version=2026-07-01\z'
        Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern $pattern -Body ($vault | ConvertTo-Json -Depth 20 -Compress)
    }

    function Set-ZoneAnswer {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string[]]$Name = @($script:BackupZone, $script:BlobZone, $script:QueueZone), [string]$Group = $script:ZoneRg, [switch]$Truncated)
        $rows = @(foreach ($zone in $Name) {
                [ordered]@{ id = (Get-ZoneId -Name $zone -Group $Group); name = $zone; resourceGroup = $Group; location = 'global' }
            })
        $body = [ordered]@{ count = $rows.Count; totalRecords = $rows.Count; data = $rows }
        if ($Truncated) { $body['resultTruncated'] = 'true' }
        Add-FakeArmResponse -Arm $script:Arm -Method POST -Pattern 'Microsoft\.ResourceGraph/resources\?api-version=2022-10-01\z' -Body ($body | ConvertTo-Json -Depth 10 -Compress)
    }

    function Get-ZoneId {
        param([Parameter(Mandatory)][string]$Name, [string]$Group = $script:ZoneRg)
        "/subscriptions/$($script:Sub)/resourceGroups/$Group/providers/Microsoft.Network/privateDnsZones/$Name"
    }

    function Set-LinkAnswer {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$ZoneName, [string[]]$VnetId = @($script:TwinVnetId), [object]$State = 'Completed', [string]$Group = $script:ZoneRg, [string]$NextLink)
        $zoneId = Get-ZoneId -Name $ZoneName -Group $Group
        $items = @(foreach ($id in $VnetId) {
                [ordered]@{
                    id         = "$zoneId/virtualNetworkLinks/link-$([guid]::NewGuid().ToString('N'))"
                    name       = 'link1'
                    type       = 'Microsoft.Network/privateDnsZones/virtualNetworkLinks'
                    properties = [ordered]@{ provisioningState = 'Succeeded'; registrationEnabled = $false; virtualNetwork = [ordered]@{ id = $id }; virtualNetworkLinkState = $State }
                }
            })
        $body = [ordered]@{ value = $items }
        if ($NextLink) { $body['nextLink'] = $NextLink }
        $pattern = [regex]::Escape($zoneId) + '/virtualNetworkLinks\?api-version=2024-06-01\z'
        Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern $pattern -Body ($body | ConvertTo-Json -Depth 10 -Compress)
    }

    function Set-AllZonesLinked {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        foreach ($zone in @($script:BackupZone, $script:BlobZone, $script:QueueZone)) { Set-LinkAnswer -ZoneName $zone }
    }

    function Set-PermissionAnswer {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Scope, [Parameter(Mandatory)][object[]]$Entry)
        $entries = @(foreach ($item in $Entry) {
                [ordered]@{
                    actions        = @($(if ($item.ContainsKey('Action')) { $item.Action } else { @() }))
                    notActions     = @($(if ($item.ContainsKey('NotAction')) { $item.NotAction } else { @() }))
                    dataActions    = @($(if ($item.ContainsKey('DataAction')) { $item.DataAction } else { @() }))
                    notDataActions = @()
                }
            })
        $pattern = [regex]::Escape($Scope) + '/providers/Microsoft\.Authorization/permissions\?api-version=2022-04-01\z'
        Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern $pattern -Body ([ordered]@{ value = $entries } | ConvertTo-Json -Depth 10 -Compress)
    }

    function Set-UsageAnswer {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([int]$CoresCurrent = 5, [int]$CoresLimit = 100, [hashtable]$Family = @{}, [string]$Region = 'westus', [string[]]$Drop = @(), [scriptblock]$Edit)
        $usages = Get-ObservedFixtureText -RepoRoot $script:RepoRoot -Relative 'quota/compute-usages.json' | ConvertFrom-Json
        foreach ($row in $usages.value) {
            if ($row.name.value -ceq 'cores') { $row.currentValue = $CoresCurrent; $row.limit = $CoresLimit }
            elseif ($Family.ContainsKey($row.name.value)) { $row.currentValue = $Family[$row.name.value][0]; $row.limit = $Family[$row.name.value][1] }
        }
        $usages.value = @($usages.value | Where-Object { $Drop -cnotcontains $_.name.value })
        if ($null -ne $Edit) { & $Edit $usages }
        $pattern = [regex]::Escape("/subscriptions/$($script:Sub)/providers/Microsoft.Compute/locations/$Region/usages") + '\?api-version=2026-04-01\z'
        Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern $pattern -Body ($usages | ConvertTo-Json -Depth 10 -Compress)
    }

    # The text of a word with an invisible character in it, after the word or after its first letter.
    function Add-InvisibleMark {
        param([Parameter(Mandatory)][string]$Word, [Parameter(Mandatory)][string]$Mark, [Parameter(Mandatory)][ValidateSet('after', 'inside')][string]$Where)
        if ($Where -ceq 'after') { return ($Word + $Mark) }
        $Word.Insert(1, $Mark)
    }

    # A valid id of exactly the given length: the vault id with more /type/name pairs behind it, no segment longer than 90 characters.
    function Get-LongScope {
        param([Parameter(Mandatory)][int]$Length)
        $scope = $script:VaultId
        $left = $Length - $scope.Length
        while ($left -gt 0) {
            $pair = $(if ($left -gt 182 -and $left - 182 -lt 4) { $left - 4 } else { [Math]::Min(182, $left) })
            $typeLength = [int][Math]::Floor(($pair - 2) / 2)
            $scope += '/' + ('t' * $typeLength) + '/' + ('n' * ($pair - 2 - $typeLength))
            $left -= $pair
        }
        $scope
    }

    function Set-TwinGroup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        $null = Add-FakeArmResource -Arm $script:Arm -Id "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)" -Tag @{}
    }

    function Get-Calls {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        param([string]$Method, [string]$Like)
        $arguments = @{ Arm = $script:Arm }
        if ($Method) { $arguments['Method'] = $Method }
        if ($Like) { $arguments['Like'] = $Like }
        $calls = Get-FakeArmCall @arguments
        $calls
    }

    function Get-Manifest {
        Get-ObservedFixtureText -RepoRoot $script:RepoRoot -Relative 'read-outcome.json' | ConvertFrom-Json
    }

    # The scan of the module for a call that is not a read: a REST method other than GET, a cmdlet or command that sends a request of its own, and the verbs as text.
    function Get-RestorePreflightWriteViolation {
        param([Parameter(Mandatory)][string]$Path)
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$errors)
        if (@($errors).Count -gt 0) { throw "The module '$Path' does not parse." }
        $found = [System.Collections.Generic.List[string]]::new()
        $own = @('Invoke-RestMethod', 'Invoke-WebRequest', 'az')
        foreach ($command in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
            $name = [string]$command.GetCommandName()
            if ($own -contains $name) { $found.Add("calls $name") }
            if ($name -ceq 'Invoke-ScanAzRest') {
                $elements = @($command.CommandElements | Select-Object -Skip 1)
                for ($index = 0; $index -lt $elements.Count; $index++) {
                    $element = $elements[$index]
                    if ($element -isnot [System.Management.Automation.Language.CommandParameterAst] -or -not 'Method'.StartsWith($element.ParameterName, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                    $argument = $(if ($null -ne $element.Argument) { $element.Argument } elseif ($index + 1 -lt $elements.Count) { $elements[$index + 1] } else { $null })
                    if ($null -eq $argument -or $argument.Extent.Text.Trim('''"') -cne 'GET') { $found.Add('Invoke-ScanAzRest with a method other than GET') }
                }
            }
        }
        foreach ($node in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))) {
            if ([regex]::IsMatch($node.Value, '\A(PUT|PATCH|DELETE|POST)\z', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $found.Add('a write verb as a string constant') }
        }
        $found.ToArray() | Sort-Object -Unique
    }

    # The matcher of the scan role script is the oracle of the role check when that script is in the tree (the product module may not import from scripts/).
    if (Test-Path -LiteralPath $script:ScanRbacScript -PathType Leaf) {
        foreach ($text in @(Get-ScriptFunctionText -Path $script:ScanRbacScript -Name 'Test-RoleCoversAction')) { . ([scriptblock]::Create($text)) }
    }
}

AfterAll {
    # Function:\az and not Function:\global:az, which removes nothing and says nothing.
    Remove-Item -LiteralPath 'Function:\az' -Force -ErrorAction SilentlyContinue
    if ($null -ne $script:PriorAz) { Set-Item -Path 'Function:\global:az' -Value ([scriptblock]::Create($script:PriorAz)) }
    Remove-ModuleLoadedSince -Before $script:LoadedBefore -RepoRoot $script:RepoRoot
}

Describe 'Test-RestorePreflight' {

    BeforeEach {
        $script:Arm = New-FakeArm
        Install-FakeArm -Arm $script:Arm
    }

    Context 'the result' {

        It 'returns one object with the member checks only, and one check for each entry, in the order of the input, with exactly the members id, state and reason' {
            $result = Test-RestorePreflight -Context (New-Ctx) -Checks @('key-access', 'target-vnet', 'key-access')
            ($result.PSObject.Properties.Name -join ',') | Should -BeExactly 'checks'
            $checks = @($result.checks)
            $checks.Count | Should -Be 3
            ($checks.id -join ',') | Should -BeExactly 'key-access,target-vnet,key-access'
            foreach ($check in $checks) { ($check.PSObject.Properties.Name -join ',') | Should -BeExactly 'id,state,reason' }
        }

        It 'gives a pass the reason null and an unavailable check a reason that is a non-empty string made of a token' {
            $result = Test-RestorePreflight -Context (New-Ctx) -Checks @(@{ Id = 'key-access'; Proof = $true }, 'key-access')
            $checks = @($result.checks)
            $checks[0].state | Should -BeExactly 'pass'
            $checks[0].reason | Should -BeNullOrEmpty
            $checks[1].state | Should -BeExactly 'unavailable'
            $checks[1].reason | Should -MatchExactly '\A[a-z0-9][a-z0-9-]{0,63}\z'
        }

        It 'gives a pass to a reason that is an empty string as it does to a null reason, and an unavailable check to a reason that is a token: ConvertTo-PreflightCheck is the one place that reads a reason' {
            $module = Get-Module RestorePreflight
            $empty = & $module { ConvertTo-PreflightCheck -Id 'probe' -Reason '' }
            $empty.state | Should -BeExactly 'pass'
            $empty.reason | Should -BeNullOrEmpty
            (& $module { ConvertTo-PreflightCheck -Id 'probe' -Reason $null }).state | Should -BeExactly 'pass'
            $token = & $module { ConvertTo-PreflightCheck -Id 'probe' -Reason 'no-proof' }
            $token.state | Should -BeExactly 'unavailable'
            $token.reason | Should -BeExactly 'no-proof'
        }

        It 'returns an empty list for no checks' {
            $result = Test-RestorePreflight -Context (New-Ctx) -Checks @()
            @($result.checks).Count | Should -Be 0
            $script:Arm.Log.Count | Should -Be 0
        }

        It 'takes an id string, a hashtable with Id and an object with Id, and answers the three the same' {
            $answers = @(
                (Invoke-Check -Check 'key-access'),
                (Invoke-Check -Check @{ Id = 'key-access' }),
                (Invoke-Check -Check ([pscustomobject]@{ Id = 'key-access' }))
            )
            foreach ($answer in $answers) {
                $answer.id | Should -BeExactly 'key-access'
                $answer.state | Should -BeExactly 'unavailable'
                $answer.reason | Should -BeExactly 'no-proof'
            }
        }

        It 'answers an entry that is <Label> with the id invalid-check and the reason check-invalid, and does not throw' -ForEach $script:BadEntryCase {
            $answer = Invoke-Check -Check $Entry
            $answer.id | Should -BeExactly 'invalid-check'
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'check-invalid'
        }

        It 'answers a null entry with invalid-check, and does not throw' {
            $result = Test-RestorePreflight -Context (New-Ctx) -Checks @($null, 'key-access')
            $answers = @($result.checks)
            $answers.Count | Should -Be 2
            $answers[0].id | Should -BeExactly 'invalid-check'
            $answers[0].reason | Should -BeExactly 'check-invalid'
            $answers[1].id | Should -BeExactly 'key-access'
        }

        It 'does not change the context or the entries that it was given' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            Set-ZoneAnswer
            Set-AllZonesLinked
            $context = New-Ctx
            $entries = @(@{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'sql' }, @{ Id = 'private-dns'; VaultId = $script:VaultId })
            $before = ($context, $entries | ConvertTo-Json -Depth 10 -Compress)
            $null = Test-RestorePreflight -Context $context -Checks $entries
            ($context, $entries | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly $before
        }

        It 'changes neither the context nor an entry of any of the eight core checks nor an extension entry, even an entry that holds a group name with spaces around it' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            Set-ZoneAnswer
            Set-AllZonesLinked
            Set-TwinGroup
            Set-PermissionAnswer -Scope $script:VaultId -Entry @(@{ Action = @('*') })
            Set-UsageAnswer
            $context = New-Ctx
            $entries = @(
                @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'sql' }
                @{ Id = 'private-dns'; VaultId = $script:VaultId; BackupZone = $script:BackupZone }
                @{ Id = 'target-group'; ResourceGroup = ' rg-twin ' }
                @{ Id = 'target-group' }
                @{ Id = 'target-vnet' }
                @{ Id = 'key-access'; Proof = $true }
                @{ Id = 'role'; Scope = $script:VaultId; Action = @('Microsoft.RecoveryServices/Vaults/read') }
                @{ Id = 'quota'; Vcpu = 2; Family = 'standardBSFamily'; QuotaName = @('cores', 'standardBSFamily') }
                @{ Id = 'region'; VaultId = $script:VaultId }
            )
            $test = { @{ state = 'pass' } }
            $extension = @{ Id = 'staging-storage'; Test = $test }
            $before = ConvertTo-Json -InputObject @($context, $entries) -Depth 10 -Compress
            $result = Test-RestorePreflight -Context $context -Checks (@($entries) + @($extension))
            @($result.checks).Count | Should -Be 10
            (ConvertTo-Json -InputObject @($context, $entries) -Depth 10 -Compress) | Should -BeExactly $before
            (@($extension.Keys | Sort-Object) -join ',') | Should -BeExactly 'Id,Test'
            [object]::ReferenceEquals($extension['Test'], $test) | Should -BeTrue
        }

        It 'does not throw when the service answers 500 for the vault, and gives the reason check-error without a word of the message of the service' {
            Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern 'vaults/vault1' -Status 500 -Code 'InternalError'
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'sql' }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'check-error'
            ($answer | ConvertTo-Json -Compress) | Should -Not -Match ([regex]::Escape($script:Sentinel))
        }

        It 'does not throw when a read is refused (403), and when the answer is not JSON' {
            Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern 'vaults/vault1' -Status 403 -Code 'AuthorizationFailed'
            (Invoke-Check -Check @{ Id = 'region'; VaultId = $script:VaultId }).reason | Should -BeExactly 'check-error'
            $script:Arm = New-FakeArm
            Install-FakeArm -Arm $script:Arm
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern 'vaults/vault1' -Body 'this is not json'
            (Invoke-Check -Check @{ Id = 'region'; VaultId = $script:VaultId }).reason | Should -BeExactly 'check-error'
        }

        It 'gives the reason timeout and sends nothing when the deadline of the context has passed' {
            $context = New-Ctx -DeadlineUtc ([datetime]::UtcNow.AddMinutes(-1))
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'sql' } -Context $context
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'timeout'
            $script:Arm.Log.Count | Should -Be 0
        }

        It 'reads only: every core check with full inputs sends GET calls and the one Resource Graph query, creates nothing and leaves the fake with no violation' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            Set-ZoneAnswer
            Set-AllZonesLinked
            Set-TwinGroup
            Set-PermissionAnswer -Scope $script:VaultId -Entry @(@{ Action = @('*') })
            Set-UsageAnswer
            $before = $script:Arm.Resources.Count
            $checks = @(
                @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'sql' }
                @{ Id = 'private-dns'; VaultId = $script:VaultId }
                @{ Id = 'target-group' }
                @{ Id = 'target-vnet' }
                @{ Id = 'key-access'; Proof = $true }
                @{ Id = 'role'; Scope = $script:VaultId; Action = @('Microsoft.RecoveryServices/Vaults/read') }
                @{ Id = 'quota'; Vcpu = 2 }
                @{ Id = 'region'; VaultId = $script:VaultId }
            )
            $result = Test-RestorePreflight -Context (New-Ctx) -Checks $checks
            @($result.checks | Where-Object { $_.state -ceq 'pass' }).Count | Should -Be 8
            $methods = @($script:Arm.Log | ForEach-Object { $_.Method } | Sort-Object -Unique)
            ($methods -join ',') | Should -BeExactly 'GET,POST'
            foreach ($call in @($script:Arm.Log | Where-Object { $_.Method -ceq 'POST' })) { $call.Path | Should -Match 'Microsoft\.ResourceGraph/resources\z' }
            $script:Arm.Resources.Count | Should -Be $before
            $script:Arm.Violations.Count | Should -Be 0
        }

        It 'holds no write path of its own (an AST scan), and the scan finds a planted request that is not a read' {
            Get-RestorePreflightWriteViolation -Path $script:PreflightPath | Should -BeNullOrEmpty
            $text = [System.IO.File]::ReadAllText($script:PreflightPath)
            $plants = @(
                'Invoke-ScanAzRest -Context $c -Uri $u -Method PUT'
                'Invoke-ScanAzRest -Context $c -Uri $u -Method "DELETE"'
                'Invoke-ScanAzRest -Context $c -Uri $u -Method POST'
                'Invoke-RestMethod -Uri $u'
                '$verb = "PATCH"'
                'az rest --method put --url $u'
            )
            foreach ($plant in $plants) {
                $path = Join-Path $TestDrive ('planted-' + [guid]::NewGuid().ToString('N') + '.psm1')
                [System.IO.File]::WriteAllText($path, $text + "`n" + $plant + "`n")
                @(Get-RestorePreflightWriteViolation -Path $path).Count | Should -BeGreaterThan 0 -Because "the plant '$plant' is a write path"
            }
        }

        It 'exports Test-RestorePreflight and nothing else, with a mandatory Context and a mandatory Checks that allows an empty list' {
            $module = Get-Module RestorePreflight
            (@($module.ExportedFunctions.Keys) -join ',') | Should -BeExactly 'Test-RestorePreflight'
            $module.ExportedVariables.Count | Should -Be 0
            $module.ExportedAliases.Count | Should -Be 0
            $command = Get-Command Test-RestorePreflight -Module RestorePreflight
            $command.Parameters['Context'].ParameterType | Should -Be ([pscustomobject])
            $command.Parameters['Context'].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] }).Mandatory | Should -BeTrue
            $command.Parameters['Checks'].ParameterType | Should -Be ([object[]])
            $command.Parameters['Checks'].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] }).Mandatory | Should -BeTrue
            $command.Parameters['Checks'].Attributes.Where({ $_ -is [System.Management.Automation.AllowEmptyCollectionAttribute] }).Count | Should -Be 1
            $command.OutputType.Type | Should -Contain ([pscustomobject])
        }
    }

    Context 'private-endpoint' {

        It 'passes when public access is enabled, whatever the workload, and sends exactly one read of the vault with the api-version 2026-07-01' -ForEach $script:WorkloadCase {
            Set-VaultAnswer -Public 'Enabled'
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = $Workload }
            $answer.state | Should -BeExactly 'pass'
            $calls = @(Get-Calls)
            $calls.Count | Should -Be 1
            $calls[0].Method | Should -BeExactly 'GET'
            $calls[0].Path | Should -Match ([regex]::Escape($script:VaultId) + '\z')
            $calls[0].ApiVersion | Should -BeExactly 'api-version=2026-07-01'
        }

        It 'passes a VM restore with public access denied and no private endpoint, as Learn says' {
            Set-VaultAnswer -Public 'Disabled'
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'vm' }
            $answer.state | Should -BeExactly 'pass'
        }

        It 'a missing private endpoint for a non-VM workload (<Label>) is unavailable(private-endpoint) when public access is denied' -ForEach $script:WorkloadCase {
            Set-VaultAnswer -Public 'Disabled'
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = $Workload }
            $answer.id | Should -BeExactly 'private-endpoint'
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'no-private-endpoint'
        }

        It 'treats a check with no workload as a workload that is not a VM' {
            Set-VaultAnswer -Public 'Disabled'
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'no-private-endpoint'
        }

        It 'does not give the exemption of a VM restore to a workload that is a list: the exemption is for the one word vm (<Label>)' -ForEach @(
            @{ Label = 'a list of vm'; Workload = @('vm') }
            @{ Label = 'a list of vm and sql'; Workload = @('vm', 'sql') }
        ) {
            Set-VaultAnswer -Public 'Disabled'
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = $Workload }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'no-private-endpoint'
        }

        It 'does not count a connection whose status is a list that holds Approved' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @(, @('Approved'))
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'sql' }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'private-endpoint-not-approved'
        }

        It 'passes a non-VM workload with public access denied and one approved private endpoint' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            (Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'sql' }).state | Should -BeExactly 'pass'
        }

        It 'passes when one of several connections is approved, and fails when none is (the others are <Status>)' -ForEach @(
            @{ Status = 'Pending'; Expected = 'unavailable'; Reason = 'private-endpoint-not-approved'; Connection = @('Pending') }
            @{ Status = 'Rejected'; Expected = 'unavailable'; Reason = 'private-endpoint-not-approved'; Connection = @('Rejected') }
            @{ Status = 'Disconnected'; Expected = 'unavailable'; Reason = 'private-endpoint-not-approved'; Connection = @('Disconnected', 'Pending') }
            @{ Status = 'approved in lower case (only the exact word counts)'; Expected = 'unavailable'; Reason = 'private-endpoint-not-approved'; Connection = @('approved') }
            @{ Status = 'rejected and pending, then one approved'; Expected = 'pass'; Reason = 'none'; Connection = @('Rejected', 'Pending', 'Approved') }
        ) {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus $Connection
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'sql' }
            $answer.state | Should -BeExactly $Expected
            if ($Expected -ceq 'pass') { $answer.reason | Should -BeNullOrEmpty }
            else { $answer.reason | Should -BeExactly $Reason }
        }

        It 'fails closed (check-error) when the vault does not say whether public access is denied, or says something that is not Enabled or Disabled' -ForEach @(
            @{ Label = 'no publicNetworkAccess'; Public = ''; Omit = $true }
            @{ Label = 'a word that is not known'; Public = 'Maybe'; Omit = $false }
            @{ Label = 'disabled in lower case'; Public = 'disabled'; Omit = $false }
        ) {
            Set-VaultAnswer -Public $Public -WithoutPublic:$Omit
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'vm' }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'check-error'
        }

        It 'answers vault-not-found for a 404 and sends the one read' {
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'sql' }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'vault-not-found'
            @(Get-Calls).Count | Should -Be 1
        }

        It 'answers vault-id-missing without a call when the check has no VaultId' {
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; Workload = 'sql' }
            $answer.reason | Should -BeExactly 'vault-id-missing'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'answers vault-id-invalid without a call when the VaultId is <Label>' -ForEach $script:BadVaultIdCase {
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $Id; Workload = 'sql' }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'vault-id-invalid'
            @(Get-Calls).Count | Should -Be 0
        }
    }

    Context 'private-dns' {

        It 'passes when the vault allows public access, without a read of the zones' {
            Set-VaultAnswer -Public 'Enabled' -ConnectionStatus @('Approved')
            (Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }).state | Should -BeExactly 'pass'
            @(Get-Calls -Method POST).Count | Should -Be 0
        }

        It 'passes when public access is denied and there is no approved private endpoint (the private-endpoint check owns that case), without a read of the zones' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Pending')
            (Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }).state | Should -BeExactly 'pass'
            @(Get-Calls -Method POST).Count | Should -Be 0
        }

        It 'passes when the twin network is linked to the three zones, and sends one Resource Graph query and one link read for each zone' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            Set-ZoneAnswer
            Set-AllZonesLinked
            $answer = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }
            $answer.state | Should -BeExactly 'pass'
            @(Get-Calls -Method POST).Count | Should -Be 1
            @(Get-Calls -Method GET -Like 'virtualNetworkLinks').Count | Should -Be 3
            foreach ($call in @(Get-Calls -Method GET -Like 'virtualNetworkLinks')) { $call.ApiVersion | Should -BeExactly 'api-version=2024-06-01' }
        }

        It 'an unlinked DNS zone (<Zone>) is unavailable(private-dns) with the reason zone-not-linked-<Kind>' -ForEach @(
            @{ Zone = 'the backup zone'; Kind = 'backup'; Linked = @('blob', 'queue') }
            @{ Zone = 'the blob zone'; Kind = 'blob'; Linked = @('backup', 'queue') }
            @{ Zone = 'the queue zone'; Kind = 'queue'; Linked = @('backup', 'blob') }
        ) {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            Set-ZoneAnswer
            $names = @{ backup = $script:BackupZone; blob = $script:BlobZone; queue = $script:QueueZone }
            foreach ($linkedKind in $Linked) { Set-LinkAnswer -ZoneName $names[$linkedKind] }
            Set-LinkAnswer -ZoneName $names[$Kind] -VnetId @("/subscriptions/$($script:Sub)/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/vnet-other")
            $answer = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }
            $answer.id | Should -BeExactly 'private-dns'
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly "zone-not-linked-$Kind"
        }

        It 'does not count a link that is not complete (<State>), and a link to the twin network in another letter case does count' -ForEach @(
            @{ State = 'InProgress'; Expected = 'unavailable'; Id = 'twin-network' }
            @{ State = 'completed in lower case (only the exact word counts)'; Expected = 'unavailable'; Id = 'twin-network' }
            @{ State = 'Completed'; Expected = 'pass'; Id = 'twin-network in capitals' }
        ) {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            Set-ZoneAnswer
            Set-LinkAnswer -ZoneName $script:BackupZone
            Set-LinkAnswer -ZoneName $script:QueueZone
            $linkState = $(if ($State -like 'completed in lower*') { 'completed' } else { $State })
            $vnet = $(if ($Id -like '*capitals') { $script:TwinVnetId.ToUpperInvariant() } else { $script:TwinVnetId })
            Set-LinkAnswer -ZoneName $script:BlobZone -VnetId @($vnet) -State $linkState
            $answer = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }
            $answer.state | Should -BeExactly $Expected
            if ($Expected -ceq 'unavailable') { $answer.reason | Should -BeExactly 'zone-not-linked-blob' }
        }

        It 'a missing DNS zone (<Kind>) is unavailable(private-dns) with the reason zone-missing-<Kind>' -ForEach @(
            @{ Kind = 'backup'; Present = @('blob', 'queue') }
            @{ Kind = 'blob'; Present = @('backup', 'queue') }
            @{ Kind = 'queue'; Present = @('backup', 'blob') }
        ) {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            $names = @{ backup = $script:BackupZone; blob = $script:BlobZone; queue = $script:QueueZone }
            Set-ZoneAnswer -Name @($Present | ForEach-Object { $names[$_] })
            Set-AllZonesLinked
            $answer = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly "zone-missing-$Kind"
        }

        It 'passes when the twin network is linked to one of two zones that have the same name in two groups' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            $rows = @(
                [ordered]@{ id = (Get-ZoneId -Name $script:BackupZone); name = $script:BackupZone; resourceGroup = $script:ZoneRg }
                [ordered]@{ id = (Get-ZoneId -Name $script:BlobZone -Group 'rg-dns-a'); name = $script:BlobZone; resourceGroup = 'rg-dns-a' }
                [ordered]@{ id = (Get-ZoneId -Name $script:BlobZone -Group 'rg-dns-b'); name = $script:BlobZone; resourceGroup = 'rg-dns-b' }
                [ordered]@{ id = (Get-ZoneId -Name $script:QueueZone); name = $script:QueueZone; resourceGroup = $script:ZoneRg }
            )
            Add-FakeArmResponse -Arm $script:Arm -Method POST -Pattern 'Microsoft\.ResourceGraph/resources\?api-version=2022-10-01\z' -Body ([ordered]@{ count = 4; data = $rows } | ConvertTo-Json -Depth 10 -Compress)
            Set-LinkAnswer -ZoneName $script:BackupZone
            Set-LinkAnswer -ZoneName $script:QueueZone
            Set-LinkAnswer -ZoneName $script:BlobZone -Group 'rg-dns-a' -VnetId @("/subscriptions/$($script:Sub)/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/vnet-other")
            Set-LinkAnswer -ZoneName $script:BlobZone -Group 'rg-dns-b'
            (Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }).state | Should -BeExactly 'pass'
        }

        It 'answers backup-zone-ambiguous for two backup zones, and takes the one that the check names with BackupZone' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            $other = 'privatelink.eus.backup.windowsazure.com'
            Set-ZoneAnswer -Name @($script:BackupZone, $other, $script:BlobZone, $script:QueueZone)
            Set-AllZonesLinked
            $answer = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'backup-zone-ambiguous'
            (Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId; BackupZone = $script:BackupZone }).state | Should -BeExactly 'pass'
            $unlinked = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId; BackupZone = $other }
            $unlinked.reason | Should -BeExactly 'zone-not-linked-backup'
        }

        It 'takes the backup zone that the check names without regard to the letter case in which the check writes it' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            $other = 'privatelink.eus.backup.windowsazure.com'
            Set-ZoneAnswer -Name @($script:BackupZone, $other, $script:BlobZone, $script:QueueZone)
            Set-AllZonesLinked
            Set-LinkAnswer -ZoneName $other -VnetId @("/subscriptions/$($script:Sub)/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/vnet-other")
            (Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId; BackupZone = $script:BackupZone.ToUpperInvariant() }).state | Should -BeExactly 'pass'
            $unlinked = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId; BackupZone = $other.ToUpperInvariant() }
            $unlinked.reason | Should -BeExactly 'zone-not-linked-backup'
        }

        It 'does not call two backup zones of the same name in two groups ambiguous, and passes when the twin network is linked to one of them' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            $rows = @(
                [ordered]@{ id = (Get-ZoneId -Name $script:BackupZone -Group 'rg-dns-a'); name = $script:BackupZone; resourceGroup = 'rg-dns-a' }
                [ordered]@{ id = (Get-ZoneId -Name $script:BackupZone -Group 'rg-dns-b'); name = $script:BackupZone; resourceGroup = 'rg-dns-b' }
                [ordered]@{ id = (Get-ZoneId -Name $script:BlobZone); name = $script:BlobZone; resourceGroup = $script:ZoneRg }
                [ordered]@{ id = (Get-ZoneId -Name $script:QueueZone); name = $script:QueueZone; resourceGroup = $script:ZoneRg }
            )
            Add-FakeArmResponse -Arm $script:Arm -Method POST -Pattern 'Microsoft\.ResourceGraph/resources\?api-version=2022-10-01\z' -Body ([ordered]@{ count = 4; data = $rows } | ConvertTo-Json -Depth 10 -Compress)
            Set-LinkAnswer -ZoneName $script:BackupZone -Group 'rg-dns-a' -VnetId @("/subscriptions/$($script:Sub)/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/vnet-other")
            Set-LinkAnswer -ZoneName $script:BackupZone -Group 'rg-dns-b'
            Set-LinkAnswer -ZoneName $script:BlobZone
            Set-LinkAnswer -ZoneName $script:QueueZone
            (Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }).state | Should -BeExactly 'pass'
        }

        It 'recognizes zones that the Resource Graph writes in capitals or in mixed case, as its query matches them, and links them' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            $names = @('PrivateLink.WUS.Backup.WindowsAzure.com', 'PrivateLink.Blob.Core.Windows.Net', 'PRIVATELINK.QUEUE.CORE.WINDOWS.NET')
            Set-ZoneAnswer -Name $names
            foreach ($name in $names) { Set-LinkAnswer -ZoneName $name }
            (Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }).state | Should -BeExactly 'pass'
        }

        It 'ignores a zone row whose name is not the name in its own id' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            $rows = @(
                [ordered]@{ id = (Get-ZoneId -Name $script:BackupZone); name = $script:BackupZone; resourceGroup = $script:ZoneRg }
                [ordered]@{ id = (Get-ZoneId -Name 'privatelink.vaultcore.azure.net'); name = $script:BlobZone; resourceGroup = $script:ZoneRg }
                [ordered]@{ id = (Get-ZoneId -Name $script:QueueZone); name = $script:QueueZone; resourceGroup = $script:ZoneRg }
            )
            Add-FakeArmResponse -Arm $script:Arm -Method POST -Pattern 'Microsoft\.ResourceGraph/resources\?api-version=2022-10-01\z' -Body ([ordered]@{ count = 3; data = $rows } | ConvertTo-Json -Depth 10 -Compress)
            Set-LinkAnswer -ZoneName $script:BackupZone
            Set-LinkAnswer -ZoneName $script:QueueZone
            Set-LinkAnswer -ZoneName 'privatelink.vaultcore.azure.net'
            $answer = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }
            $answer.reason | Should -BeExactly 'zone-missing-blob'
        }

        It 'does not count a link whose state is a list that holds Completed' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            Set-ZoneAnswer
            Set-LinkAnswer -ZoneName $script:BackupZone
            Set-LinkAnswer -ZoneName $script:QueueZone
            Set-LinkAnswer -ZoneName $script:BlobZone -State @('Completed')
            (Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }).reason | Should -BeExactly 'zone-not-linked-blob'
        }

        It 'answers twin-group-unknown without a read of the zones when the twin has no subscription (the vault is read, the zones are not)' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            $context = New-Ctx
            $context.Twin.SubscriptionId = ''
            $context.SubscriptionId = ''
            $answer = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId } -Context $context
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'twin-group-unknown'
            @(Get-Calls -Method POST).Count | Should -Be 0
        }

        It 'stops reading the links of a kind at the first zone that is linked: <Label>' -ForEach @(
            @{ Label = 'two blob zones, the first linked, cost one read for the kind'; FirstLinked = $true; Reads = 3 }
            @{ Label = 'two blob zones, the first not linked, cost two reads for the kind'; FirstLinked = $false; Reads = 4 }
        ) {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            $rows = @(
                [ordered]@{ id = (Get-ZoneId -Name $script:BackupZone); name = $script:BackupZone; resourceGroup = $script:ZoneRg }
                [ordered]@{ id = (Get-ZoneId -Name $script:BlobZone -Group 'rg-dns-a'); name = $script:BlobZone; resourceGroup = 'rg-dns-a' }
                [ordered]@{ id = (Get-ZoneId -Name $script:BlobZone -Group 'rg-dns-b'); name = $script:BlobZone; resourceGroup = 'rg-dns-b' }
                [ordered]@{ id = (Get-ZoneId -Name $script:QueueZone); name = $script:QueueZone; resourceGroup = $script:ZoneRg }
            )
            Add-FakeArmResponse -Arm $script:Arm -Method POST -Pattern 'Microsoft\.ResourceGraph/resources\?api-version=2022-10-01\z' -Body ([ordered]@{ count = 4; data = $rows } | ConvertTo-Json -Depth 10 -Compress)
            Set-LinkAnswer -ZoneName $script:BackupZone
            Set-LinkAnswer -ZoneName $script:QueueZone
            $other = @("/subscriptions/$($script:Sub)/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/vnet-other")
            if ($FirstLinked) { Set-LinkAnswer -ZoneName $script:BlobZone -Group 'rg-dns-a' }
            else { Set-LinkAnswer -ZoneName $script:BlobZone -Group 'rg-dns-a' -VnetId $other }
            Set-LinkAnswer -ZoneName $script:BlobZone -Group 'rg-dns-b'
            (Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }).state | Should -BeExactly 'pass'
            @(Get-Calls -Method GET -Like 'virtualNetworkLinks').Count | Should -Be $Reads
        }

        It 'ignores a row of the Resource Graph answer whose name is not one of the three zones, and a row with an id that is not a zone id' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            $rows = @(
                [ordered]@{ id = (Get-ZoneId -Name 'privatelink.vaultcore.azure.net'); name = 'privatelink.vaultcore.azure.net'; resourceGroup = $script:ZoneRg }
                [ordered]@{ id = (Get-ZoneId -Name 'privatelink.file.core.windows.net'); name = 'privatelink.file.core.windows.net'; resourceGroup = $script:ZoneRg }
                [ordered]@{ id = '/subscriptions/not-a-guid/resourceGroups/rg/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net'; name = $script:BlobZone; resourceGroup = 'rg' }
            )
            Add-FakeArmResponse -Arm $script:Arm -Method POST -Pattern 'Microsoft\.ResourceGraph/resources\?api-version=2022-10-01\z' -Body ([ordered]@{ count = 3; data = $rows } | ConvertTo-Json -Depth 10 -Compress)
            $answer = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }
            $answer.reason | Should -BeExactly 'zone-missing-backup'
        }

        It 'answers twin-network-unknown without a read of the zones when the context names no twin network' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            $answer = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId } -Context (New-Ctx -VnetId $null)
            $answer.reason | Should -BeExactly 'twin-network-unknown'
            @(Get-Calls -Method POST).Count | Should -Be 0
        }

        It 'fails closed (check-error) when the Resource Graph answer is truncated, and when a list of links has a next page' -ForEach @(
            @{ Label = 'a truncated zone query'; Truncated = $true; NextLink = $false }
            @{ Label = 'a list of links with a next page'; Truncated = $false; NextLink = $true }
        ) {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            Set-ZoneAnswer -Truncated:$Truncated
            foreach ($zone in @($script:BackupZone, $script:BlobZone, $script:QueueZone)) {
                if ($NextLink -and $zone -ceq $script:BlobZone) { Set-LinkAnswer -ZoneName $zone -NextLink 'https://management.azure.com/next?api-version=2024-06-01' }
                else { Set-LinkAnswer -ZoneName $zone }
            }
            $answer = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'check-error'
        }

        It 'sends the Resource Graph query scoped to the subscription of the twin, and never the name of a customer in it' {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            Set-ZoneAnswer
            Set-AllZonesLinked
            $null = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }
            $post = @(Get-Calls -Method POST)[0]
            $body = $post.Body | ConvertFrom-Json
            @($body.subscriptions) | Should -Be @($script:Sub)
            $body.query | Should -Match 'privatednszones'
        }
    }

    Context 'target-group' {

        It 'passes the group of the twin when it exists, and reads its tags once' {
            Set-TwinGroup
            $answer = Invoke-Check -Check @{ Id = 'target-group' }
            $answer.state | Should -BeExactly 'pass'
            $calls = @(Get-Calls)
            $calls.Count | Should -Be 1
            $calls[0].Method | Should -BeExactly 'GET'
            $calls[0].Path | Should -Match 'resourceGroups/rg-twin/providers/Microsoft\.Resources/tags/default\z'
            $calls[0].ApiVersion | Should -BeExactly 'api-version=2021-04-01'
        }

        It 'takes the group of the check in place of the group of the context' {
            $null = Add-FakeArmResource -Arm $script:Arm -Id "/subscriptions/$($script:Sub)/resourceGroups/rg-other-twin" -Tag @{}
            (Invoke-Check -Check @{ Id = 'target-group'; ResourceGroup = 'rg-other-twin' }).state | Should -BeExactly 'pass'
        }

        It 'a target group that is the source group (<Label>) is unavailable(target-group) with the reason source-group and sends nothing' -ForEach @(
            @{ Label = 'the same name'; Group = 'rg-bcdr-cell-k1' }
            @{ Label = 'the same name in capitals'; Group = 'RG-BCDR-CELL-K1' }
            @{ Label = 'the same name with a space around it'; Group = ' rg-bcdr-cell-k1 ' }
        ) {
            $answer = Invoke-Check -Check @{ Id = 'target-group'; ResourceGroup = $Group }
            $answer.id | Should -BeExactly 'target-group'
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'source-group'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'a target group that is the group of a restored vault is unavailable(target-group) with the reason protected-group' {
            $restored = [pscustomobject]@{ kind = 'vm'; shape = 'vm'; resourceId = "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)/providers/Microsoft.Compute/virtualMachines/vmtwin1"; sourceVaultId = $script:VaultId }
            $answer = Invoke-Check -Check @{ Id = 'target-group'; ResourceGroup = $script:VaultRg } -Context (New-Ctx -RestoredRef @($restored))
            $answer.reason | Should -BeExactly 'protected-group'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'a target group that is the group of the vault of the check is unavailable(target-group) with the reason protected-group' {
            $answer = Invoke-Check -Check @{ Id = 'target-group'; ResourceGroup = 'RG-VAULT'; VaultId = $script:VaultId }
            $answer.reason | Should -BeExactly 'protected-group'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'answers group-not-found for a group that does not exist' {
            $answer = Invoke-Check -Check @{ Id = 'target-group' }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'group-not-found'
        }

        It 'answers twin-group-unknown without a call when neither the check nor the context names a group, and group-invalid for a name that is not a group name' -ForEach @(
            @{ Label = 'no name'; Check = @{ Id = 'target-group' }; Reason = 'twin-group-unknown'; Bare = $true }
            @{ Label = 'a name with a slash'; Check = @{ Id = 'target-group'; ResourceGroup = 'rg-a/rg-b' }; Reason = 'group-invalid'; Bare = $false }
            @{ Label = 'a name with a question mark'; Check = @{ Id = 'target-group'; ResourceGroup = 'rg-a?x=1' }; Reason = 'group-invalid'; Bare = $false }
            @{ Label = 'a name with a line feed'; Check = @{ Id = 'target-group'; ResourceGroup = "rg-a`n" }; Reason = 'group-invalid'; Bare = $false }
            @{ Label = 'a name of two dots'; Check = @{ Id = 'target-group'; ResourceGroup = '..' }; Reason = 'group-invalid'; Bare = $false }
            @{ Label = 'a name with an inner space'; Check = @{ Id = 'target-group'; ResourceGroup = 'rg twin' }; Reason = 'group-invalid'; Bare = $false }
        ) {
            $subject = $(if ($Bare) { [pscustomobject]@{ Twin = [pscustomobject]@{}; SourceCellRg = 'rg-bcdr-cell-k1' } } else { New-Ctx })
            $answer = Invoke-Check -Check $Check -Context $subject
            $answer.reason | Should -BeExactly $Reason
            @(Get-Calls).Count | Should -Be 0
        }

        It 'answers source-group-unknown when the context has no source group, because a group that cannot be named cannot be protected' {
            $context = New-Ctx
            $context.SourceCellRg = ''
            $answer = Invoke-Check -Check @{ Id = 'target-group' } -Context $context
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'source-group-unknown'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'looks up a group name of 90 characters, the longest that Azure has, and refuses one of 91 without a call' {
            $longest = 'g' * 90
            $null = Add-FakeArmResource -Arm $script:Arm -Id "/subscriptions/$($script:Sub)/resourceGroups/$longest" -Tag @{}
            (Invoke-Check -Check @{ Id = 'target-group'; ResourceGroup = $longest }).state | Should -BeExactly 'pass'
            @(Get-Calls).Count | Should -Be 1
            $answer = Invoke-Check -Check @{ Id = 'target-group'; ResourceGroup = ('g' * 91) }
            $answer.reason | Should -BeExactly 'group-invalid'
            @(Get-Calls).Count | Should -Be 1
        }

        It 'answers twin-group-unknown without a call when the subscription of the twin is <Label>' -ForEach $script:BadTwinSubscriptionCase {
            Set-TwinGroup
            $context = New-Ctx
            $context.Twin.SubscriptionId = $Subscription
            $answer = Invoke-Check -Check @{ Id = 'target-group' } -Context $context
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'twin-group-unknown'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'takes the group and the subscription from the older members of the context (TwinRg, SubscriptionId) when the context has no Twin' {
            Set-TwinGroup
            $context = New-Ctx
            $context.PSObject.Properties.Remove('Twin')
            (Invoke-Check -Check @{ Id = 'target-group' } -Context $context).state | Should -BeExactly 'pass'
            $calls = @(Get-Calls)
            $calls.Count | Should -Be 1
            $calls[0].Path | Should -Match ('/subscriptions/' + $script:Sub + '/resourceGroups/rg-twin/providers/Microsoft\.Resources/tags/default\z')
        }
    }

    Context 'target-vnet' {

        It 'passes a virtual network of the twin group and sends nothing' {
            $answer = Invoke-Check -Check 'target-vnet'
            $answer.state | Should -BeExactly 'pass'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'is unavailable(target-vnet) with the reason twin-network-unknown when Context.Twin.VnetId is <Label> (no network, or several)' -ForEach @(
            @{ Label = 'null'; Form = 'null' }
            @{ Label = 'an empty string'; Form = 'empty' }
            @{ Label = 'white space'; Form = 'white-space' }
        ) {
            $value = switch ($Form) { 'null' { $null } 'empty' { '' } default { '   ' } }
            $answer = Invoke-Check -Check 'target-vnet' -Context (New-Ctx -VnetId $value)
            $answer.id | Should -BeExactly 'target-vnet'
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'twin-network-unknown'
        }

        It 'is unavailable(target-vnet) with the reason twin-network-unknown when the context has no Twin' {
            $context = New-Ctx
            $context.PSObject.Properties.Remove('Twin')
            (Invoke-Check -Check 'target-vnet' -Context $context).reason | Should -BeExactly 'twin-network-unknown'
        }

        It 'is unavailable(target-vnet) when the network is <Label>' -ForEach @(
            @{ Label = 'in another group'; Value = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-other/providers/Microsoft.Network/virtualNetworks/vnet-twin'; Reason = 'network-outside-twin-group' }
            @{ Label = 'in the source group'; Value = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-bcdr-cell-k1/providers/Microsoft.Network/virtualNetworks/vnet-twin'; Reason = 'network-outside-twin-group' }
            @{ Label = 'in another subscription'; Value = '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-twin/providers/Microsoft.Network/virtualNetworks/vnet-twin'; Reason = 'network-outside-twin-group' }
            @{ Label = 'a subnet and not a network'; Value = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Network/virtualNetworks/vnet-twin/subnets/default'; Reason = 'twin-network-invalid' }
            @{ Label = 'a resource of another type'; Value = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/sttwin1'; Reason = 'twin-network-invalid' }
            @{ Label = 'not a resource id'; Value = 'vnet-twin'; Reason = 'twin-network-invalid' }
            @{ Label = 'an id with a trailing line feed'; Value = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Network/virtualNetworks/vnet-twin`n"; Reason = 'twin-network-invalid' }
        ) {
            $answer = Invoke-Check -Check 'target-vnet' -Context (New-Ctx -VnetId $Value)
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly $Reason
        }

        It 'compares the group and the subscription without regard to letter case' {
            $upper = "/SUBSCRIPTIONS/$($script:Sub.ToUpperInvariant())/RESOURCEGROUPS/RG-TWIN/PROVIDERS/MICROSOFT.NETWORK/VIRTUALNETWORKS/VNET-TWIN"
            (Invoke-Check -Check 'target-vnet' -Context (New-Ctx -VnetId $upper)).state | Should -BeExactly 'pass'
        }

        It 'is unavailable(target-vnet) with the reason twin-group-unknown, and not check-error, when the twin has <Label>' -ForEach @(
            @{ Label = 'no resource group'; Edit = { param($ctxToEdit) $ctxToEdit.Twin.ResourceGroup = ''; $ctxToEdit.TwinRg = '' } }
            @{ Label = 'no subscription'; Edit = { param($ctxToEdit) $ctxToEdit.Twin.SubscriptionId = ''; $ctxToEdit.SubscriptionId = '' } }
        ) {
            $context = New-Ctx
            & $Edit $context
            $answer = Invoke-Check -Check 'target-vnet' -Context $context
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'twin-group-unknown'
        }

        It 'trims the group and the subscription of the twin before it compares them with those of the network' {
            $context = New-Ctx
            $context.Twin.ResourceGroup = ' rg-twin '
            $context.Twin.SubscriptionId = " $($script:Sub) "
            (Invoke-Check -Check 'target-vnet' -Context $context).state | Should -BeExactly 'pass'
        }
    }

    Context 'key-access' {

        It 'is unavailable(key-access) with the reason no-proof for <Label>' -ForEach @(
            @{ Label = 'no input'; Check = @{ Id = 'key-access' } }
            @{ Label = 'a proof that is false'; Check = @{ Id = 'key-access'; Proof = $false } }
            @{ Label = 'a proof that is the text true'; Check = @{ Id = 'key-access'; Proof = 'true' } }
            @{ Label = 'a proof that is the number one'; Check = @{ Id = 'key-access'; Proof = 1 } }
            @{ Label = 'a proof that is an object'; Check = @{ Id = 'key-access'; Proof = [pscustomobject]@{ ok = $true } } }
            @{ Label = 'a proof that is a list of true'; Check = @{ Id = 'key-access'; Proof = @($true) } }
        ) {
            $answer = Invoke-Check -Check $Check
            $answer.id | Should -BeExactly 'key-access'
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'no-proof'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'passes only on the literal boolean true' {
            (Invoke-Check -Check @{ Id = 'key-access'; Proof = $true }).state | Should -BeExactly 'pass'
        }
    }

    Context 'role' {

        It 'passes when the permissions at the scope hold the action, and sends one read with the api-version 2022-04-01' {
            Set-PermissionAnswer -Scope $script:VaultId -Entry @(@{ Action = @('Microsoft.RecoveryServices/Vaults/read', 'Microsoft.RecoveryServices/Vaults/backupFabrics/read') })
            $answer = Invoke-Check -Check @{ Id = 'role'; Scope = $script:VaultId; Action = @('Microsoft.RecoveryServices/Vaults/read') }
            $answer.state | Should -BeExactly 'pass'
            $calls = @(Get-Calls)
            $calls.Count | Should -Be 1
            $calls[0].Method | Should -BeExactly 'GET'
            $calls[0].Path | Should -Match ([regex]::Escape($script:VaultId) + '/providers/Microsoft\.Authorization/permissions\z')
            $calls[0].ApiVersion | Should -BeExactly 'api-version=2022-04-01'
        }

        It 'is unavailable(role) with the reason action-not-granted when an action is missing, and names none of the actions' {
            Set-PermissionAnswer -Scope $script:VaultId -Entry @(@{ Action = @('Microsoft.RecoveryServices/Vaults/read') })
            $answer = Invoke-Check -Check @{ Id = 'role'; Scope = $script:VaultId; Action = @('Microsoft.RecoveryServices/Vaults/read', 'Microsoft.RecoveryServices/Vaults/backupFabrics/protectionContainers/protectedItems/recoveryPoints/restore/action') }
            $answer.id | Should -BeExactly 'role'
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'action-not-granted'
        }

        It 'subtracts the notActions of an entry from that entry only: a second entry that grants the action restores it' {
            $scope = "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)"
            Set-PermissionAnswer -Scope $scope -Entry @(@{ Action = @('*'); NotAction = @('Microsoft.Compute/virtualMachines/write') })
            $check = @{ Id = 'role'; Scope = $scope; Action = @('Microsoft.Compute/virtualMachines/write') }
            (Invoke-Check -Check $check).reason | Should -BeExactly 'action-not-granted'
            $script:Arm = New-FakeArm
            Install-FakeArm -Arm $script:Arm
            Set-PermissionAnswer -Scope $scope -Entry @(@{ Action = @('*'); NotAction = @('Microsoft.Compute/virtualMachines/write') }, @{ Action = @('Microsoft.Compute/virtualMachines/write') })
            (Invoke-Check -Check $check).state | Should -BeExactly 'pass'
        }

        It 'does not take a data action for a control-plane action of the same text' {
            Set-PermissionAnswer -Scope $script:VaultId -Entry @(@{ Action = @(); DataAction = @('Microsoft.RecoveryServices/Vaults/read') })
            (Invoke-Check -Check @{ Id = 'role'; Scope = $script:VaultId; Action = @('Microsoft.RecoveryServices/Vaults/read') }).reason | Should -BeExactly 'action-not-granted'
        }

        It 'reads each scope of a list of requirements and passes only when every requirement holds' {
            $source = "/subscriptions/$($script:Sub)/resourceGroups/$($script:SourceRg)/providers/Microsoft.Compute/virtualMachines/vmsource1"
            Set-PermissionAnswer -Scope $script:VaultId -Entry @(@{ Action = @('Microsoft.RecoveryServices/Vaults/read') })
            Set-PermissionAnswer -Scope $source -Entry @(@{ Action = @('Microsoft.Compute/virtualMachines/read') })
            $requirement = @(
                @{ Scope = $script:VaultId; Action = @('Microsoft.RecoveryServices/Vaults/read') }
                @{ Scope = $source; Action = @('Microsoft.Compute/virtualMachines/read') }
            )
            (Invoke-Check -Check @{ Id = 'role'; Requirement = $requirement }).state | Should -BeExactly 'pass'
            @(Get-Calls).Count | Should -Be 2
            $script:Arm = New-FakeArm
            Install-FakeArm -Arm $script:Arm
            Set-PermissionAnswer -Scope $script:VaultId -Entry @(@{ Action = @('Microsoft.RecoveryServices/Vaults/read') })
            Set-PermissionAnswer -Scope $source -Entry @(@{ Action = @('Microsoft.Compute/virtualMachines/restart/action') })
            (Invoke-Check -Check @{ Id = 'role'; Requirement = $requirement }).reason | Should -BeExactly 'action-not-granted'
        }

        It 'is unavailable(role) with the reason probe-unavailable when the permissions read is refused (<Status>)' -ForEach @(
            @{ Status = '403'; Code = 403 }
            @{ Status = '401'; Code = 401 }
            @{ Status = '404'; Code = 404 }
            @{ Status = '500'; Code = 500 }
        ) {
            Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern 'Microsoft\.Authorization/permissions' -Status $Code
            $answer = Invoke-Check -Check @{ Id = 'role'; Scope = $script:VaultId; Action = @('Microsoft.RecoveryServices/Vaults/read') }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'probe-unavailable'
            ($answer | ConvertTo-Json -Compress) | Should -Not -Match ([regex]::Escape($script:Sentinel))
        }

        It 'is unavailable(role) with the reason probe-unavailable when the answer is not a list of permissions' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern 'Microsoft\.Authorization/permissions' -Body '{"unexpected":true}'
            (Invoke-Check -Check @{ Id = 'role'; Scope = $script:VaultId; Action = @('Microsoft.RecoveryServices/Vaults/read') }).reason | Should -BeExactly 'probe-unavailable'
        }

        It 'answers probe-unavailable without a call when the manifest says that the permissions read does not work on a resource (permissionsReadOnResource false)' {
            Set-PermissionAnswer -Scope $script:VaultId -Entry @(@{ Action = @('*') })
            $answer = Invoke-Check -Check @{ Id = 'role'; Scope = $script:VaultId; Action = @('Microsoft.RecoveryServices/Vaults/read'); PermissionsReadOnResource = $false }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'probe-unavailable'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'reads the permissions when the manifest of the reads says that the read works (permissionsReadOnResource true)' {
            $manifest = Get-Manifest
            $manifest.permissionsReadOnResource | Should -BeTrue
            Set-PermissionAnswer -Scope $script:VaultId -Entry @(@{ Action = @('*') })
            $answer = Invoke-Check -Check @{ Id = 'role'; Scope = $script:VaultId; Action = @('Microsoft.RecoveryServices/Vaults/read'); PermissionsReadOnResource = [bool]$manifest.permissionsReadOnResource }
            $answer.state | Should -BeExactly 'pass'
            @(Get-Calls).Count | Should -Be 1
        }

        It 'passes with the all-actions entry of the permissions fixture (an owner-level identity), the proof that the read works' {
            $live = Get-ObservedFixtureText -RepoRoot $script:RepoRoot -Relative 'roles/permissions-vault.json'
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern 'Microsoft\.Authorization/permissions' -Body $live
            (Invoke-Check -Check @{ Id = 'role'; Scope = $script:VaultId; Action = @('Microsoft.RecoveryServices/Vaults/read') }).state | Should -BeExactly 'pass'
        }

        It 'answers role-requirement-missing without a call when the check names neither a scope with actions nor a list of requirements' -ForEach @(
            @{ Label = 'nothing'; Check = @{ Id = 'role' } }
            @{ Label = 'a scope and no action'; Check = @{ Id = 'role'; Scope = 'x' } }
            @{ Label = 'an empty list of requirements'; Check = @{ Id = 'role'; Requirement = @() } }
            @{ Label = 'an empty list of actions'; Check = @{ Id = 'role'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin'; Action = @() } }
        ) {
            $answer = Invoke-Check -Check $Check
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'role-requirement-missing'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'answers role-requirement-invalid without a call for a required action that is <Label>' -ForEach $script:BadRequirementCase {
            $answer = Invoke-Check -Check @{ Id = 'role'; Scope = $script:VaultId; Action = @($Action) }
            $answer.reason | Should -BeExactly 'role-requirement-invalid'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'answers role-requirement-invalid without a call for a scope that is <Label>' -ForEach $script:BadScopeCase {
            $answer = Invoke-Check -Check @{ Id = 'role'; Scope = $Scope; Action = @('Microsoft.RecoveryServices/Vaults/read') }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'role-requirement-invalid'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'answers role-requirement-invalid without a call when PermissionsReadOnResource is <Label>: only the booleans true and false say whether the read works' -ForEach $script:NotBooleanReadCase {
            Set-PermissionAnswer -Scope $script:VaultId -Entry @(@{ Action = @('*') })
            $answer = Invoke-Check -Check @{ Id = 'role'; Scope = $script:VaultId; Action = @('Microsoft.RecoveryServices/Vaults/read'); PermissionsReadOnResource = $Value }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'role-requirement-invalid'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'reads the permissions at a scope of 800 characters, the longest id that it takes, and refuses one of 801 without a call' {
            $longest = Get-LongScope -Length 800
            $longest.Length | Should -Be 800
            Set-PermissionAnswer -Scope $longest -Entry @(@{ Action = @('Microsoft.Compute/virtualMachines/read') })
            (Invoke-Check -Check @{ Id = 'role'; Scope = $longest; Action = @('Microsoft.Compute/virtualMachines/read') }).state | Should -BeExactly 'pass'
            @(Get-Calls).Count | Should -Be 1
            $tooLong = Get-LongScope -Length 801
            $tooLong.Length | Should -Be 801
            $answer = Invoke-Check -Check @{ Id = 'role'; Scope = $tooLong; Action = @('Microsoft.Compute/virtualMachines/read') }
            $answer.reason | Should -BeExactly 'role-requirement-invalid'
            @(Get-Calls).Count | Should -Be 1
        }

        It 'reads the permissions at a subscription, at a resource group and at a resource: all three are scopes' -ForEach @(
            @{ Label = 'a subscription'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003' }
            @{ Label = 'a resource group'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin' }
            @{ Label = 'a child resource'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault1/backupFabrics/Azure' }
        ) {
            Set-PermissionAnswer -Scope $Scope -Entry @(@{ Action = @('Microsoft.Compute/virtualMachines/read') })
            (Invoke-Check -Check @{ Id = 'role'; Scope = $Scope; Action = @('Microsoft.Compute/virtualMachines/read') }).state | Should -BeExactly 'pass'
        }

        It 'covers the action exactly as the matcher of the core-security group does: <Label>' -ForEach $script:MatcherCase {
            if (Get-Command -Name Test-RoleCoversAction -CommandType Function -ErrorAction SilentlyContinue) {
                $oracle = Test-RoleCoversAction -RoleAction $RoleAction -NotAction $NotAction -Action $Action
                $oracle | Should -Be $Expected -Because 'the oracle of the core-security group and the table of this test must agree'
            }
            $script:Arm = New-FakeArm
            Install-FakeArm -Arm $script:Arm
            Set-PermissionAnswer -Scope $script:VaultId -Entry @(@{ Action = $RoleAction; NotAction = $NotAction })
            $answer = Invoke-Check -Check @{ Id = 'role'; Scope = $script:VaultId; Action = @($Action) }
            ($answer.state -ceq 'pass') | Should -Be $Expected
        }
    }

    Context 'quota' {

        It 'passes when the headroom of cores is at least the vCPUs needed, and sends one read of the usages of the twin region with the api-version 2026-04-01' {
            Set-UsageAnswer -CoresCurrent 5 -CoresLimit 100
            $answer = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 95 }
            $answer.state | Should -BeExactly 'pass'
            $calls = @(Get-Calls)
            $calls.Count | Should -Be 1
            $calls[0].Method | Should -BeExactly 'GET'
            $calls[0].Path | Should -Match ('/subscriptions/' + $script:Sub + '/providers/Microsoft\.Compute/locations/westus/usages\z')
            $calls[0].ApiVersion | Should -BeExactly 'api-version=2026-04-01'
        }

        It 'a missing quota is unavailable(quota): one vCPU more than the headroom of cores fails with quota-insufficient-cores' {
            Set-UsageAnswer -CoresCurrent 5 -CoresLimit 100
            $answer = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 96 }
            $answer.id | Should -BeExactly 'quota'
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'quota-insufficient-cores'
        }

        It 'compares cores only when no family is named, and a family only when it is named' {
            Set-UsageAnswer -CoresCurrent 5 -CoresLimit 100 -Family @{ standardBSFamily = @(99, 100) }
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2 }).state | Should -BeExactly 'pass'
            $named = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; Family = 'standardBSFamily' }
            $named.state | Should -BeExactly 'unavailable'
            $named.reason | Should -BeExactly 'quota-insufficient-family'
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = 1; Family = 'standardBSFamily' }).state | Should -BeExactly 'pass'
        }

        It 'answers family-unknown for a family that the usages do not list, and never guesses a family from a size' {
            Set-UsageAnswer
            $answer = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; Family = 'standardXyzFamily' }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'family-unknown'
        }

        It 'answers quota-unknown when the usages do not list cores' {
            Set-UsageAnswer -Drop @('cores')
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2 }).reason | Should -BeExactly 'quota-unknown'
        }

        It 'passes with the names of the manifest of the reads (vcpuQuotaNames of the observed-shape fixture) and the family in use' {
            $manifest = Get-Manifest
            @($manifest.vcpuQuotaNames) | Should -Contain 'cores'
            Set-UsageAnswer
            $answer = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; Family = 'standardDSv5Family'; QuotaName = @($manifest.vcpuQuotaNames) }
            $answer.state | Should -BeExactly 'pass'
        }

        It 'reads the names of a manifest as they are: a manifest with no names is unavailable(quota), and so is a list that lacks the named family' {
            Set-UsageAnswer
            $documentation = Get-Manifest
            $documentation.vcpuQuotaNames = @()
            $none = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; QuotaName = @($documentation.vcpuQuotaNames) }
            $none.state | Should -BeExactly 'unavailable'
            $none.reason | Should -BeExactly 'quota-names-unknown'
            @(Get-Calls).Count | Should -Be 0
            $lacking = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; Family = 'standardDSv5Family'; QuotaName = @('cores') }
            $lacking.reason | Should -BeExactly 'family-unknown'
        }

        It 'takes the region of the check in place of the region of the twin' {
            Set-UsageAnswer -Region 'eastus2' -CoresCurrent 90 -CoresLimit 100
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = 20; Region = 'East US 2' }).reason | Should -BeExactly 'quota-insufficient-cores'
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = 5; Region = 'eastus2' }).state | Should -BeExactly 'pass'
        }

        It 'answers vcpu-missing or vcpu-invalid without a call for a vCPU count that is <Label>' -ForEach @(
            @{ Label = 'absent'; Check = @{ Id = 'quota' }; Reason = 'vcpu-missing' }
            @{ Label = 'zero'; Check = @{ Id = 'quota'; Vcpu = 0 }; Reason = 'vcpu-invalid' }
            @{ Label = 'negative'; Check = @{ Id = 'quota'; Vcpu = -2 }; Reason = 'vcpu-invalid' }
            @{ Label = 'text'; Check = @{ Id = 'quota'; Vcpu = '2' }; Reason = 'vcpu-invalid' }
            @{ Label = 'a fraction'; Check = @{ Id = 'quota'; Vcpu = 1.5 }; Reason = 'vcpu-invalid' }
        ) {
            $answer = Invoke-Check -Check $Check
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly $Reason
            @(Get-Calls).Count | Should -Be 0
        }

        It 'answers region-unknown or region-invalid without a call when there is no usable region' -ForEach @(
            @{ Label = 'none'; Check = @{ Id = 'quota'; Vcpu = 2 }; Region = ''; Reason = 'region-unknown' }
            @{ Label = 'one with a slash'; Check = @{ Id = 'quota'; Vcpu = 2; Region = 'west/us' }; Region = 'westus'; Reason = 'region-invalid' }
            @{ Label = 'one with a question mark'; Check = @{ Id = 'quota'; Vcpu = 2; Region = 'westus?x=1' }; Region = 'westus'; Reason = 'region-invalid' }
        ) {
            $context = New-Ctx -Region $Region
            $context.Region = $Region
            $answer = Invoke-Check -Check $Check -Context $context
            $answer.reason | Should -BeExactly $Reason
            @(Get-Calls).Count | Should -Be 0
        }

        It 'fails closed (check-error) when <Label>: a counter that cannot be read is not a counter with nothing used' -ForEach $script:UnreadableCounterCase {
            $name = $Counter
            $edit = $Edit
            $mutate = {
                param($usages)
                $row = @($usages.value | Where-Object { $_.name.value -ceq $name })[0]
                & $edit $row
            }.GetNewClosure()
            Set-UsageAnswer -Edit $mutate
            $check = @{ Id = 'quota'; Vcpu = 2 }
            if ($name -cne 'cores') { $check['Family'] = $name }
            $answer = Invoke-Check -Check $check
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'check-error'
        }

        It 'does not mind a counter that the check does not compare, whatever is wrong with it' {
            Set-UsageAnswer -Edit {
                param($usages)
                foreach ($row in @($usages.value | Where-Object { $_.name.value -cne 'cores' -and $_.name.value -cne 'standardBSFamily' })) { $row.PSObject.Properties.Remove('currentValue') }
            }
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2 }).state | Should -BeExactly 'pass'
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; Family = 'standardBSFamily' }).state | Should -BeExactly 'pass'
        }

        It 'compares a counter whose limit and current value are fractions: the headroom is their difference' {
            Set-UsageAnswer -Edit {
                param($usages)
                $row = @($usages.value | Where-Object { $_.name.value -ceq 'cores' })[0]
                $row.limit = 100.5
                $row.currentValue = 5.25
            }
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = 95 }).state | Should -BeExactly 'pass'
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = 96 }).reason | Should -BeExactly 'quota-insufficient-cores'
        }

        It 'compares a family whose name holds an underscore, as the real names do: standardNCASv3_T4Family' {
            Set-UsageAnswer -Edit {
                param($usages)
                $usages.value = @($usages.value) + [pscustomobject]@{ name = [pscustomobject]@{ value = 'standardNCASv3_T4Family'; localizedValue = 'Standard NCASv3_T4 Family vCPUs' }; currentValue = 0; limit = 24; unit = 'Count' }
            }
            $enough = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 4; Family = 'standardNCASv3_T4Family' }
            $enough.state | Should -BeExactly 'pass'
            $short = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 25; Family = 'standardNCASv3_T4Family' }
            $short.state | Should -BeExactly 'unavailable'
            $short.reason | Should -BeExactly 'quota-insufficient-family'
            $named = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 4; Family = 'standardNCASv3_T4Family'; QuotaName = @('cores', 'standardNCASv3_T4Family') }
            $named.state | Should -BeExactly 'pass'
        }

        It 'answers family-unknown without a call for a family name that no counter can have: <Label>' -ForEach @(
            @{ Label = 'a hyphen'; Family = 'standard-Family' }
            @{ Label = 'a slash'; Family = 'standard/Family' }
            @{ Label = 'a dot'; Family = 'standard.Family' }
            @{ Label = 'a space'; Family = 'standard Family' }
            @{ Label = 'a line feed at the end'; Family = "standardBSFamily`n" }
            @{ Label = '65 characters'; Family = ('a' * 65) }
        ) {
            $answer = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; Family = $Family }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'family-unknown'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'looks up a family name of 64 characters, the longest that a counter can have, and sends the read' {
            Set-UsageAnswer
            $answer = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; Family = ('a' * 64) }
            $answer.reason | Should -BeExactly 'family-unknown'
            @(Get-Calls).Count | Should -Be 1
        }

        It 'answers twin-group-unknown without a call when the subscription of the twin is <Label>' -ForEach $script:BadTwinSubscriptionCase {
            Set-UsageAnswer
            $context = New-Ctx
            $context.Twin.SubscriptionId = $Subscription
            $answer = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2 } -Context $context
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'twin-group-unknown'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'reads the usages of the subscription of the context when the twin names none' {
            Set-UsageAnswer
            $context = New-Ctx
            $context.Twin.SubscriptionId = ''
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2 } -Context $context).state | Should -BeExactly 'pass'
            @(Get-Calls).Count | Should -Be 1
        }

        It 'looks for cores in the names of a manifest by the exact word: Cores is not cores, and nothing is read' {
            Set-UsageAnswer
            $answer = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; QuotaName = @('Cores', 'standardBSFamily') }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'quota-names-unknown'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'matches the counters of the usages and the family of the check without regard to letter case' {
            Set-UsageAnswer -Family @{ standardBSFamily = @(99, 100) }
            $answer = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; Family = 'STANDARDBSFAMILY' }
            $answer.reason | Should -BeExactly 'quota-insufficient-family'
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = 1; Family = 'STANDARDBSFAMILY' }).state | Should -BeExactly 'pass'
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = 1; Family = 'STANDARDBSFAMILY'; QuotaName = @('cores', 'standardBSFamily') }).state | Should -BeExactly 'pass'
        }

        It 'takes a region of 40 characters, the longest that it takes, and refuses one of 41 without a call' {
            $longest = 'a' * 40
            Set-UsageAnswer -Region $longest
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; Region = $longest }).state | Should -BeExactly 'pass'
            @(Get-Calls).Count | Should -Be 1
            $answer = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; Region = ('a' * 41) }
            $answer.reason | Should -BeExactly 'region-invalid'
            @(Get-Calls).Count | Should -Be 1
        }

        It 'takes a vCPU count that is a [long] as it takes an [int], and refuses a [long] that is not positive' {
            Set-UsageAnswer -CoresCurrent 5 -CoresLimit 100
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = [long]4 }).state | Should -BeExactly 'pass'
            $short = Invoke-Check -Check @{ Id = 'quota'; Vcpu = [long]96 }
            $short.reason | Should -BeExactly 'quota-insufficient-cores'
            (Invoke-Check -Check @{ Id = 'quota'; Vcpu = [long]0 }).reason | Should -BeExactly 'vcpu-invalid'
        }
    }

    Context 'region' {

        It 'passes when the region of the vault is the region of the twin, and reads the vault once' {
            Set-VaultAnswer -Location 'westus'
            (Invoke-Check -Check @{ Id = 'region'; VaultId = $script:VaultId }).state | Should -BeExactly 'pass'
            @(Get-Calls).Count | Should -Be 1
        }

        It 'compares regions as the service writes them: a display name with spaces and capitals is the same region' {
            Set-VaultAnswer -Location 'West US'
            (Invoke-Check -Check @{ Id = 'region'; VaultId = $script:VaultId }).state | Should -BeExactly 'pass'
        }

        It 'lower-cases a region with the invariant culture: on a machine in Turkish the capital I of Central India stays a letter of the region' {
            $original = [cultureinfo]::CurrentCulture
            try {
                [cultureinfo]::CurrentCulture = [cultureinfo]::GetCultureInfo('tr-TR')
                Set-VaultAnswer -Location 'Central India'
                (Invoke-Check -Check @{ Id = 'region'; VaultId = $script:VaultId } -Context (New-Ctx -Region 'centralindia')).state | Should -BeExactly 'pass'
                (Invoke-Check -Check @{ Id = 'region'; SourceRegion = 'CENTRAL INDIA' } -Context (New-Ctx -Region 'centralindia')).state | Should -BeExactly 'pass'
            }
            finally { [cultureinfo]::CurrentCulture = $original }
        }

        It 'is unavailable(region) with the reason region-mismatch when the vault is in another region' {
            Set-VaultAnswer -Location 'eastus'
            $answer = Invoke-Check -Check @{ Id = 'region'; VaultId = $script:VaultId }
            $answer.id | Should -BeExactly 'region'
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'region-mismatch'
        }

        It 'takes SourceRegion without a call, in place of the vault' {
            (Invoke-Check -Check @{ Id = 'region'; SourceRegion = 'westus' }).state | Should -BeExactly 'pass'
            (Invoke-Check -Check @{ Id = 'region'; SourceRegion = 'northeurope' }).reason | Should -BeExactly 'region-mismatch'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'answers source-region-unknown without a call when the check names neither a vault nor a region, and twin-region-unknown when the twin has no region' {
            (Invoke-Check -Check @{ Id = 'region' }).reason | Should -BeExactly 'source-region-unknown'
            $context = New-Ctx
            $context.Twin.Region = ''
            $context.Region = ''
            (Invoke-Check -Check @{ Id = 'region'; SourceRegion = 'westus' } -Context $context).reason | Should -BeExactly 'twin-region-unknown'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'answers source-region-unknown when the vault answer has no location' {
            $vault = Get-ObservedFixtureText -RepoRoot $script:RepoRoot -Relative 'vault/vault.json' | ConvertFrom-Json
            $vault.PSObject.Properties.Remove('location')
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern ([regex]::Escape($script:VaultId) + '\?api-version=2026-07-01\z') -Body ($vault | ConvertTo-Json -Depth 20 -Compress)
            (Invoke-Check -Check @{ Id = 'region'; VaultId = $script:VaultId }).reason | Should -BeExactly 'source-region-unknown'
        }
    }

    Context 'the extension point' {

        It 'runs the Test script block of an id that nobody owns, once, with the context and the entry, and takes its answer' {
            $seen = [System.Collections.Generic.List[object]]::new()
            $test = { param($Context, $Entry) $seen.Add(@($Context, $Entry)); @{ state = 'pass' } }.GetNewClosure()
            $context = New-Ctx
            $result = Test-RestorePreflight -Context $context -Checks @(@{ Id = 'staging-storage'; Test = $test; Account = 'sttwin1' })
            $answer = @($result.checks)[0]
            $answer.id | Should -BeExactly 'staging-storage'
            $answer.state | Should -BeExactly 'pass'
            $answer.reason | Should -BeNullOrEmpty
            $seen.Count | Should -Be 1
            [object]::ReferenceEquals($seen[0][0], $context) | Should -BeTrue
            $seen[0][1].Account | Should -BeExactly 'sttwin1'
        }

        It 'takes an unavailable answer with its reason, and gives check-failed to an unavailable answer without one and to a false' {
            (Invoke-Check -Check @{ Id = 'vault-identity'; Test = { @{ state = 'unavailable'; reason = 'no-identity' } } }).reason | Should -BeExactly 'no-identity'
            (Invoke-Check -Check @{ Id = 'vault-identity'; Test = { @{ state = 'unavailable' } } }).reason | Should -BeExactly 'check-failed'
            $false1 = Invoke-Check -Check @{ Id = 'vault-identity'; Test = { $false } }
            $false1.state | Should -BeExactly 'unavailable'
            $false1.reason | Should -BeExactly 'check-failed'
            (Invoke-Check -Check @{ Id = 'vault-identity'; Test = { $true } }).state | Should -BeExactly 'pass'
        }

        It 'gives check-failed to an unavailable answer whose reason is not a token: free text, a url with a signature and 65 characters never reach the answer' -ForEach @(
            @{ Label = 'free text with spaces and a url'; Reason = 'Has Spaces: https://x?sig=1' }
            @{ Label = 'capitals'; Reason = 'No-Identity' }
            @{ Label = 'a reason of 65 characters'; Reason = ('a' * 65) }
            @{ Label = 'a reason that begins with a hyphen'; Reason = '-no-identity' }
        ) {
            $reason = $Reason
            $answer = Invoke-Check -Check @{ Id = 'vault-identity'; Test = { @{ state = 'unavailable'; reason = $reason } }.GetNewClosure() }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'check-failed'
        }

        It 'takes the answer of a Test that gives an object with a state and a reason as it takes a hashtable' {
            (Invoke-Check -Check @{ Id = 'vault-identity'; Test = { [pscustomobject]@{ state = 'pass' } } }).state | Should -BeExactly 'pass'
            $answer = Invoke-Check -Check @{ Id = 'vault-identity'; Test = { [pscustomobject]@{ state = 'unavailable'; reason = 'no-identity' } } }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'no-identity'
        }

        It 'never passes on an answer that is <Label>: it is unavailable(check-error)' -ForEach $script:ExtensionBadAnswerCase {
            $answer = Invoke-Check -Check @{ Id = 'staging-storage'; Test = $Body }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'check-error'
        }

        It 'gives check-error to a Test that throws, and the message never reaches the answer' {
            $answer = Invoke-Check -Check @{ Id = 'staging-storage'; Test = { throw 'a secret message of the extension 7f3a' } }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'check-error'
            ($answer | ConvertTo-Json -Compress) | Should -Not -Match '7f3a'
        }

        It 'never runs a Test script block for a core id: it is unavailable(core-id-reserved) and the block is not called' -ForEach @(
            @{ Core = 'private-endpoint' }, @{ Core = 'private-dns' }, @{ Core = 'target-group' }, @{ Core = 'target-vnet' }
            @{ Core = 'key-access' }, @{ Core = 'role' }, @{ Core = 'quota' }, @{ Core = 'region' }
        ) {
            $state = @{ Calls = 0 }
            $test = { $state.Calls++; @{ state = 'pass' } }.GetNewClosure()
            $answer = Invoke-Check -Check @{ Id = $Core; Test = $test }
            $answer.id | Should -BeExactly $Core
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'core-id-reserved'
            $state.Calls | Should -Be 0
        }

        It 'answers check-unknown for an id that nobody owns and that has no Test, and check-invalid for a Test that is not a script block' {
            $unknown = Invoke-Check -Check 'staging-storage'
            $unknown.state | Should -BeExactly 'unavailable'
            $unknown.reason | Should -BeExactly 'check-unknown'
            (Invoke-Check -Check @{ Id = 'staging-storage'; Test = 'Get-Date' }).reason | Should -BeExactly 'check-invalid'
        }

        It 'does not let one failing entry stop the next: the checks after it still run' {
            $result = Test-RestorePreflight -Context (New-Ctx) -Checks @(@{ Id = 'staging-storage'; Test = { throw 'x' } }, @{ Id = 'key-access'; Proof = $true })
            (@($result.checks).state -join ',') | Should -BeExactly 'unavailable,pass'
        }
    }

    Context 'exact words are compared ordinally' {

        It 'does not give the exemption of a VM restore to a workload that is vm with an invisible character: <Label>' -ForEach $script:InvisibleCase {
            Set-VaultAnswer -Public 'Disabled'
            $workload = Add-InvisibleMark -Word 'vm' -Mark $Mark -Where $Where
            [string]::Equals($workload, 'vm', [System.StringComparison]::Ordinal) | Should -BeFalse -Because 'Should -BeExactly is -ceq, which ignores the invisible character'
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = $workload }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'no-private-endpoint'
        }

        It 'does not take a connection status that is Approved with an invisible character for an approved one: <Label>' -ForEach $script:InvisibleCase {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @(Add-InvisibleMark -Word 'Approved' -Mark $Mark -Where $Where)
            $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'sql' }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'private-endpoint-not-approved'
        }

        It 'does not take a public access word that is Enabled or Disabled with an invisible character for that word, and fails closed: <Label>' -ForEach $script:InvisibleCase {
            foreach ($word in @('Enabled', 'Disabled')) {
                $script:Arm = New-FakeArm
                Install-FakeArm -Arm $script:Arm
                Set-VaultAnswer -Public (Add-InvisibleMark -Word $word -Mark $Mark -Where $Where)
                $answer = Invoke-Check -Check @{ Id = 'private-endpoint'; VaultId = $script:VaultId; Workload = 'vm' }
                $answer.state | Should -BeExactly 'unavailable' -Because "the word is $word with an invisible character"
                $answer.reason | Should -BeExactly 'check-error' -Because "the word is $word with an invisible character"
            }
        }

        It 'does not take a link state that is Completed with an invisible character for a complete link: <Label>' -ForEach $script:InvisibleCase {
            Set-VaultAnswer -Public 'Disabled' -ConnectionStatus @('Approved')
            Set-ZoneAnswer
            Set-LinkAnswer -ZoneName $script:BackupZone
            Set-LinkAnswer -ZoneName $script:QueueZone
            Set-LinkAnswer -ZoneName $script:BlobZone -State (Add-InvisibleMark -Word 'Completed' -Mark $Mark -Where $Where)
            $answer = Invoke-Check -Check @{ Id = 'private-dns'; VaultId = $script:VaultId }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'zone-not-linked-blob'
        }

        It 'does not take a quota name that is cores with an invisible character for cores: <Label>' -ForEach $script:InvisibleCase {
            Set-UsageAnswer
            $answer = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; QuotaName = @((Add-InvisibleMark -Word 'cores' -Mark $Mark -Where $Where), 'standardBSFamily') }
            $answer.state | Should -BeExactly 'unavailable'
            $answer.reason | Should -BeExactly 'quota-names-unknown'
            @(Get-Calls).Count | Should -Be 0
        }

        It 'does not take an extension state that is pass or unavailable with an invisible character for that state: <Label>' -ForEach $script:InvisibleCase {
            foreach ($word in @('pass', 'unavailable')) {
                $state = Add-InvisibleMark -Word $word -Mark $Mark -Where $Where
                $answer = Invoke-Check -Check @{ Id = 'staging-storage'; Test = { @{ state = $state; reason = 'no-account' } }.GetNewClosure() }
                $answer.state | Should -BeExactly 'unavailable' -Because "the state is $word with an invisible character"
                $answer.reason | Should -BeExactly 'check-error' -Because "the state is $word with an invisible character"
            }
        }

        It 'does not take a target group that is the source group or the group of the vault with an invisible character for a protected group: <Label>' -ForEach $script:InvisibleCase {
            foreach ($group in @($script:SourceRg, $script:VaultRg)) {
                $answer = Invoke-Check -Check @{ Id = 'target-group'; ResourceGroup = (Add-InvisibleMark -Word $group -Mark $Mark -Where $Where); VaultId = $script:VaultId }
                $answer.state | Should -BeExactly 'unavailable'
                $answer.reason | Should -BeExactly 'group-invalid' -Because "the group is $group with an invisible character"
            }
            @(Get-Calls).Count | Should -Be 0
        }

        It 'compares no text with the culture of the machine: the module holds no case-sensitive operator, no case-sensitive switch and no -eq or -like against a text constant' {
            @(Get-CultureCompareViolation -Path $script:PreflightPath) | Should -Be @()
        }

        It 'finds each way of comparing with the culture in a planted copy of the module, which proves that the scan can fail' {
            $text = [System.IO.File]::ReadAllText($script:PreflightPath)
            foreach ($case in @(Get-CultureCompareProofCase)) {
                $path = Join-Path $TestDrive ('planted-' + [guid]::NewGuid().ToString('N') + '.psm1')
                [System.IO.File]::WriteAllText($path, $text + "`n" + $case.Tail + "`n")
                $violations = @(Get-CultureCompareViolation -Path $path)
                $violations.Count | Should -Be 1 -Because "the plant $($case.Label) is the only change"
                $violations[0] | Should -Match ([regex]::Escape($case.Expect))
            }
        }
    }

    Context 'the manifest of the reads and the documentation-mode manifest' {

        It 'has the values that the tests rely on: permissionsReadOnResource true and the three quota names of the observed-shape fixture' {
            $manifest = Get-Manifest
            $manifest.permissionsReadOnResource | Should -BeTrue
            (@($manifest.vcpuQuotaNames) -join ',') | Should -BeExactly 'cores,standardBSFamily,standardDSv5Family'
        }

        It 'reads a documentation-mode manifest as it is: the role check answers probe-unavailable and the quota check answers unavailable(quota), and neither passes on missing data' {
            Set-PermissionAnswer -Scope $script:VaultId -Entry @(@{ Action = @('*') })
            Set-UsageAnswer
            $documentation = Get-Manifest
            $documentation.permissionsReadOnResource = $false
            $documentation.vcpuQuotaNames = @()
            $role = Invoke-Check -Check @{ Id = 'role'; Scope = $script:VaultId; Action = @('Microsoft.RecoveryServices/Vaults/read'); PermissionsReadOnResource = [bool]$documentation.permissionsReadOnResource }
            $quota = Invoke-Check -Check @{ Id = 'quota'; Vcpu = 2; QuotaName = @($documentation.vcpuQuotaNames) }
            $role.state | Should -BeExactly 'unavailable'
            $role.reason | Should -BeExactly 'probe-unavailable'
            $quota.state | Should -BeExactly 'unavailable'
            $quota.reason | Should -BeExactly 'quota-names-unknown'
            @(Get-Calls).Count | Should -Be 0
        }
    }
}
