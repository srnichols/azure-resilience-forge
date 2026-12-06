#Requires -Version 7.4
#Requires -Modules Pester

# The drift engine. The second of the four files of its tests (DriftEngine.Tests.ps1 says what the four hold): ConvertTo-ControlSet, the controls of one side from rows and from the
# topology document, and Get-TwinDriftScore, the score of two sides: the golden cases of the fixtures (every number computed by hand), what each allowance of the vocabulary exempts, the states of a category
# and of a result, the arithmetic on synthetic controls and the full profile. The setup is in DriftEngineTestSupport.ps1.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'New-* here build test data and change no state')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Get-TwinRows returns the rows of the twin fixture')]
param()

BeforeAll {
    . (Join-Path $PSScriptRoot 'DriftEngineTestSupport.ps1')
}

AfterAll {
    Restore-DriftEngineTestEnvironment
}

Describe 'ConvertTo-ControlSet: the controls of one side, from rows and from the topology document' {
    BeforeAll {
        function Read-Rows {
            param([Parameter(Mandatory)][string]$Name)
            $document = ConvertFrom-Json -InputObject (Get-Fixture -Relative "rows/$Name") -Depth 50
            , @($document.rows)
        }

        function Find-Control {
            param([Parameter(Mandatory)][object]$Set, [Parameter(Mandatory)][string]$Category, [Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Ref)
            @($Set.Control | Where-Object { $_.Category -ceq $Category -and $_.Kind -ceq $Kind -and $_.Ref -ceq $Ref })[0]
        }

        function New-Row {
            param([string]$Type, [string]$Name, [hashtable]$Property = @{}, [hashtable]$Extra = @{}, [string]$Group = 'rg-1')
            $row = [ordered]@{
                id            = "/subscriptions/<subscription-id>/resourceGroups/$Group/providers/$Type/$Name"
                name          = $Name
                type          = $Type.ToLowerInvariant()
                location      = 'westus'
                resourceGroup = $Group
                properties    = [pscustomobject]$Property
            }
            foreach ($key in $Extra.Keys) { $row[$key] = $Extra[$key] }
            [pscustomobject]$row
        }

        function New-Rule {
            param([string]$Name = 'rule-1', [hashtable]$Property = @{})
            $base = [ordered]@{ priority = 100; direction = 'Inbound'; access = 'Allow'; protocol = 'Tcp'; sourcePortRange = '*'; destinationPortRange = '22'; sourceAddressPrefix = '192.0.2.0/26'; destinationAddressPrefix = '*' }
            foreach ($key in $Property.Keys) { $base[$key] = $Property[$key] }
            [pscustomobject]@{ name = $Name; properties = [pscustomobject]$base }
        }

        function New-NsgRow {
            param([string]$Name = 'nsg-1', [object[]]$Rule = @((New-Rule)), [string]$Group = 'rg-1')
            New-Row -Type 'Microsoft.Network/networkSecurityGroups' -Name $Name -Group $Group -Property @{ securityRules = @($Rule) }
        }

        function New-Subnet {
            param([string]$Name = 'subnet-1', [string[]]$Prefix = @('192.0.2.0/26'), [string]$Nsg = '', [string]$NsgGroup = 'rg-1', [object[]]$Delegation = @())
            $property = [ordered]@{ addressPrefixes = @($Prefix); delegations = @($Delegation) }
            if ($Nsg.Length -gt 0) { $property['networkSecurityGroup'] = [pscustomobject]@{ id = "/subscriptions/<subscription-id>/resourceGroups/$NsgGroup/providers/Microsoft.Network/networkSecurityGroups/$Nsg" } }
            [pscustomobject]@{ name = $Name; properties = [pscustomobject]$property }
        }

        function New-VnetRow {
            param([string]$Name = 'vnet-1', [string[]]$Prefix = @('192.0.2.0/24'), [object[]]$Subnet = @(), [int]$Peering = 0, [string]$Group = 'rg-1')
            New-Row -Type 'Microsoft.Network/virtualNetworks' -Name $Name -Group $Group -Property @{
                addressSpace           = [pscustomobject]@{ addressPrefixes = @($Prefix) }
                subnets                = @($Subnet)
                virtualNetworkPeerings = @(for ($index = 1; $index -le $Peering; $index++) { [pscustomobject]@{ name = "peering-$index" } })
            }
        }

        function New-DiskRow {
            param([string]$Name = 'disk-1', [hashtable]$Sku = @{ name = 'Premium_LRS'; tier = 'Premium' }, [string]$Group = 'rg-1')
            New-Row -Type 'Microsoft.Compute/disks' -Name $Name -Group $Group -Extra @{ sku = [pscustomobject]$Sku }
        }

        $script:EmptyPlan = [pscustomobject]@{ GroupName = 'rg-2'; Allowance = @(); ExpectedName = @() }

        # The score of two lists of rows with the plan that Plan gives (no allowance by default): the whole result of Get-TwinDriftScore.
        function Get-Drift {
            param([object[]]$SourceRow = @(), [object[]]$TwinRow = @(), [object]$Plan = $script:EmptyPlan, [string[]]$IgnoredField = @('id', 'etag', 'createdTime', 'changedTime', 'location', 'provisioningState', 'resourceGuid'))
            $source = ConvertTo-ControlSet -Row $SourceRow -Group 'rg-1' -IgnoredField $IgnoredField
            $twin = ConvertTo-ControlSet -Row $TwinRow -Group 'rg-2' -IgnoredField $IgnoredField
            Get-TwinDriftScore -Source $source -Twin $twin -Plan $Plan
        }

        function Get-CategoryOf {
            param([Parameter(Mandatory)][object]$Drift, [Parameter(Mandatory)][string]$Id)
            @($Drift.Category | Where-Object { $_.id -ceq $Id })[0]
        }

        function Get-ChangeLine {
            param([Parameter(Mandatory)][object]$Drift, [Parameter(Mandatory)][string]$Id)
            @((Get-CategoryOf -Drift $Drift -Id $Id).changes | ForEach-Object { '{0}|{1}|{2}' -f $_.controlId, $_.kind, $_.field })
        }

        $script:SourceSet = ConvertTo-ControlSet -Row (Read-Rows -Name 'source-resources.json') -Group 'rg-1'
        $script:TwinSet = ConvertTo-ControlSet -Row (Read-Rows -Name 'twin-resources.json') -Group 'rg-2'
    }

    It 'reads the 25 controls and 13 resources of the source fixture, and the 21 controls and 11 resources of the twin fixture' {
        @($script:SourceSet.Control) | Should -HaveCount 25
        @($script:SourceSet.Resource) | Should -HaveCount 13
        @($script:TwinSet.Control) | Should -HaveCount 21
        @($script:TwinSet.Resource) | Should -HaveCount 11
        $script:SourceSet.Group | Should -BeExactly 'rg-1'
        $script:TwinSet.Group | Should -BeExactly 'rg-2'
    }

    It 'lists the controls of the source fixture: category, kind, ref, and whether the control is primary and counted' {
        $line = @($script:SourceSet.Control | ForEach-Object { '{0}|{1}|{2}|{3}|{4}' -f $_.Category, $_.Kind, $_.Ref, $_.Primary, $_.Counted } | Sort-Object -CaseSensitive)
        $line | Should -Be @(
            'encryption|disk|disk-1|False|True'
            'encryption|virtualMachine|vm-1|False|True'
            'networking|dnsZoneLink|zone-1/vnet-1|True|True'
            'networking|dnsZoneLink|zone-2/vnet-1|True|True'
            'networking|dnsZoneLink|zone-2/vnet-2|True|True'
            'networking|network|vnet-1|True|True'
            'networking|networkInterface|nic-1|True|True'
            'networking|privateDnsZone|zone-1|True|False'
            'networking|privateDnsZone|zone-2|True|False'
            'networking|privateEndpoint|pe-1|True|False'
            'networking|route|route-1|True|True'
            'networking|route|route-2|True|True'
            'networking|route|route-3|True|True'
            'networking|routeTable|rt-1|True|False'
            'networking|securityGroup|nsg-1|True|False'
            'networking|securityRule|rule-1|True|True'
            'networking|securityRule|rule-2|True|True'
            'networking|securityRule|rule-3|True|True'
            'networking|securityRule|rule-4|True|True'
            'networking|subnet|GatewaySubnet|True|True'
            'networking|subnet|subnet-1|True|True'
            'networking|subnet|subnet-2|True|True'
            'sku-size|disk|disk-1|True|True'
            'sku-size|identity|id-1|True|False'
            'sku-size|virtualMachine|vm-1|True|True'
        )
    }

    It 'compares <Kind> <Ref> in <Category> by the field <Field> as canonical text: <Expected>' -ForEach @(
        @{ Category = 'networking'; Kind = 'network'; Ref = 'vnet-1'; Field = 'addressSpaces'; Expected = '["192.0.2.0/25","192.0.2.128/25"]' }
        @{ Category = 'networking'; Kind = 'network'; Ref = 'vnet-1'; Field = 'peerings'; Expected = '1' }
        @{ Category = 'networking'; Kind = 'subnet'; Ref = 'subnet-1'; Field = 'prefixes'; Expected = '["192.0.2.0/26"]' }
        @{ Category = 'networking'; Kind = 'subnet'; Ref = 'subnet-1'; Field = 'delegations'; Expected = '["microsoft.dbformysql/flexibleservers"]' }
        @{ Category = 'networking'; Kind = 'subnet'; Ref = 'subnet-1'; Field = 'networkSecurityGroup'; Expected = '"nsg-1"' }
        @{ Category = 'networking'; Kind = 'subnet'; Ref = 'subnet-1'; Field = 'routeTable'; Expected = '"rt-1"' }
        @{ Category = 'networking'; Kind = 'subnet'; Ref = 'subnet-2'; Field = 'delegations'; Expected = '[]' }
        @{ Category = 'networking'; Kind = 'subnet'; Ref = 'subnet-2'; Field = 'networkSecurityGroup'; Expected = '""' }
        @{ Category = 'networking'; Kind = 'securityRule'; Ref = 'rule-1'; Field = 'priority'; Expected = '100' }
        @{ Category = 'networking'; Kind = 'securityRule'; Ref = 'rule-1'; Field = 'direction'; Expected = '"inbound"' }
        @{ Category = 'networking'; Kind = 'securityRule'; Ref = 'rule-1'; Field = 'access'; Expected = '"allow"' }
        @{ Category = 'networking'; Kind = 'securityRule'; Ref = 'rule-1'; Field = 'protocol'; Expected = '"tcp"' }
        @{ Category = 'networking'; Kind = 'securityRule'; Ref = 'rule-2'; Field = 'destinationPorts'; Expected = '["443","80"]' }
        @{ Category = 'networking'; Kind = 'securityRule'; Ref = 'rule-2'; Field = 'sources'; Expected = '["198.51.100.0/24","203.0.113.0/24"]' }
        @{ Category = 'networking'; Kind = 'securityRule'; Ref = 'rule-2'; Field = 'destinations'; Expected = '["virtualnetwork"]' }
        @{ Category = 'networking'; Kind = 'securityRule'; Ref = 'rule-4'; Field = 'sources'; Expected = '[]' }
        @{ Category = 'networking'; Kind = 'route'; Ref = 'route-1'; Field = 'prefix'; Expected = '"192.0.2.0/24"' }
        @{ Category = 'networking'; Kind = 'route'; Ref = 'route-1'; Field = 'nextHopType'; Expected = '"internet"' }
        @{ Category = 'networking'; Kind = 'route'; Ref = 'route-1'; Field = 'nextHopIp'; Expected = '""' }
        @{ Category = 'networking'; Kind = 'networkInterface'; Ref = 'nic-1'; Field = 'subnet'; Expected = '["vnet-1/subnet-1"]' }
        @{ Category = 'sku-size'; Kind = 'virtualMachine'; Ref = 'vm-1'; Field = 'size'; Expected = '"standard_d4s_v5"' }
        @{ Category = 'sku-size'; Kind = 'virtualMachine'; Ref = 'vm-1'; Field = 'securityType'; Expected = '"trustedlaunch"' }
        @{ Category = 'sku-size'; Kind = 'disk'; Ref = 'disk-1'; Field = 'sku'; Expected = '{"name":"premium_lrs","tier":"premium"}' }
        @{ Category = 'encryption'; Kind = 'disk'; Ref = 'disk-1'; Field = 'encryptionType'; Expected = '"encryptionatrestwithplatformkey"' }
        @{ Category = 'encryption'; Kind = 'virtualMachine'; Ref = 'vm-1'; Field = 'encryptionAtHost'; Expected = '""' }
    ) {
        (Find-Control -Set $script:SourceSet -Category $Category -Kind $Kind -Ref $Ref).Field[$Field] | Should -BeExactly $Expected
    }

    It 'keys a zone link by its zone and its network, never by the name of the link, and marks a link to a network of another group as external' {
        $internal = Find-Control -Set $script:SourceSet -Category 'networking' -Kind 'dnsZoneLink' -Ref 'zone-1/vnet-1'
        $external = Find-Control -Set $script:SourceSet -Category 'networking' -Kind 'dnsZoneLink' -Ref 'zone-2/vnet-2'
        $internal.External['network'] | Should -BeFalse
        $external.External['network'] | Should -BeTrue
        $internal.Parent | Should -BeExactly 'zone-1'
        $names = @($script:SourceSet.Resource | Where-Object { $_.Kind -ceq 'dnsZoneLink' } | ForEach-Object { $_.Name } | Sort-Object)
        $names | Should -Be @('link-1', 'link-2', 'link-3')
        @($script:SourceSet.Control | ForEach-Object { $_.Ref }) | Should -Not -Contain 'link-1'
    }

    It 'gives a child whose name occurs under two parents the ref parent/child, and a child whose name occurs once its bare name' {
        $rows = @(
            (New-NsgRow -Name 'nsg-1' -Rule @((New-Rule -Name 'rule-1'), (New-Rule -Name 'rule-4')))
            (New-NsgRow -Name 'nsg-2' -Rule @((New-Rule -Name 'rule-1')))
        )
        $set = ConvertTo-ControlSet -Row $rows -Group 'rg-1'
        @($set.Control | Where-Object { $_.Kind -ceq 'securityRule' } | ForEach-Object { $_.Ref } | Sort-Object) | Should -Be @('nsg-1/rule-1', 'nsg-2/rule-1', 'rule-4')
    }

    It 'keeps a control once however often the rows name it' {
        $row = New-NsgRow -Name 'nsg-1' -Rule @((New-Rule -Name 'rule-1'))
        $set = ConvertTo-ControlSet -Row @($row, $row) -Group 'rg-1'
        @($set.Control | Where-Object { $_.Kind -ceq 'securityRule' }) | Should -HaveCount 1
    }

    Context 'normalization: what is not a difference' {
        It 'does not count the order of a list: <Name>' -ForEach @(
            @{ Name = 'the address prefixes of a network'; Source = (@('192.0.2.0/25', '192.0.2.128/25')); Twin = (@('192.0.2.128/25', '192.0.2.0/25')) }
            @{ Name = 'the address prefixes of a network, one of them in upper case'; Source = (@('2001:DB8::/32', '192.0.2.0/25')); Twin = (@('192.0.2.0/25', '2001:db8::/32')) }
        ) {
            $drift = Get-Drift -SourceRow @((New-VnetRow -Prefix $Source)) -TwinRow @((New-VnetRow -Prefix $Twin -Group 'rg-2'))
            (Get-CategoryOf -Drift $drift -Id 'networking').controls.total | Should -Be 1
            (Get-CategoryOf -Drift $drift -Id 'networking').controls.changed | Should -Be 0
        }

        It 'does not count the order of the sources of a rule, nor the case of the text' {
            $left = New-Rule -Property @{ sourceAddressPrefix = $null; sourceAddressPrefixes = @('192.0.2.0/26', '198.51.100.0/24'); access = 'Allow'; direction = 'Inbound' }
            $right = New-Rule -Property @{ sourceAddressPrefix = $null; sourceAddressPrefixes = @('198.51.100.0/24', '192.0.2.0/26'); access = 'ALLOW'; direction = 'inbound' }
            $drift = Get-Drift -SourceRow @((New-NsgRow -Rule @($left))) -TwinRow @((New-NsgRow -Rule @($right) -Group 'rg-2'))
            (Get-CategoryOf -Drift $drift -Id 'networking').controls.total | Should -Be 1
            (Get-CategoryOf -Drift $drift -Id 'networking').controls.changed | Should -Be 0
        }

        It 'does not tell null from empty, nor a missing member from an empty list' {
            $left = New-Rule -Property @{ sourcePortRange = $null; destinationAddressPrefix = $null }
            $right = New-Rule -Property @{ sourcePortRange = ''; destinationAddressPrefix = '' }
            $drift = Get-Drift -SourceRow @((New-NsgRow -Rule @($left))) -TwinRow @((New-NsgRow -Rule @($right) -Group 'rg-2'))
            (Get-CategoryOf -Drift $drift -Id 'networking').controls.changed | Should -Be 0
            $subnetLeft = New-Subnet -Delegation @()
            $subnetRight = [pscustomobject]@{ name = 'subnet-1'; properties = [pscustomobject]@{ addressPrefix = '192.0.2.0/26' } }
            $drift = Get-Drift -SourceRow @((New-VnetRow -Subnet @($subnetLeft))) -TwinRow @((New-VnetRow -Subnet @($subnetRight) -Group 'rg-2'))
            (Get-CategoryOf -Drift $drift -Id 'networking').controls.changed | Should -Be 0
        }

        It 'reads a subnet prefix from addressPrefix as it reads it from addressPrefixes' {
            $single = [pscustomobject]@{ name = 'subnet-1'; properties = [pscustomobject]@{ addressPrefix = '192.0.2.0/26' } }
            $drift = Get-Drift -SourceRow @((New-VnetRow -Subnet @((New-Subnet -Prefix @('192.0.2.0/26'))))) -TwinRow @((New-VnetRow -Subnet @($single) -Group 'rg-2'))
            (Get-CategoryOf -Drift $drift -Id 'networking').controls.changed | Should -Be 0
        }

        It 'compares a link to a security group by the name of the group, not by the id: the group and the subscription may differ' {
            $source = New-VnetRow -Subnet @((New-Subnet -Nsg 'nsg-1' -NsgGroup 'rg-1'))
            $same = New-VnetRow -Subnet @((New-Subnet -Nsg 'NSG-1' -NsgGroup 'rg-2')) -Group 'rg-2'
            $other = New-VnetRow -Subnet @((New-Subnet -Nsg 'nsg-2' -NsgGroup 'rg-2')) -Group 'rg-2'
            (Get-CategoryOf -Drift (Get-Drift -SourceRow @($source) -TwinRow @($same)) -Id 'networking').controls.changed | Should -Be 0
            $drift = Get-Drift -SourceRow @($source) -TwinRow @($other)
            Get-ChangeLine -Drift $drift -Id 'networking' | Should -Be @('networking/subnet/subnet-1|changed|networkSecurityGroup')
        }

        It 'drops the ignored field <Field> at any depth of a compared value, whatever its case, and does not drop a field that is not ignored' -ForEach @(
            @{ Field = 'id' }
            @{ Field = 'etag' }
            @{ Field = 'createdTime' }
            @{ Field = 'changedTime' }
            @{ Field = 'location' }
            @{ Field = 'provisioningState' }
            @{ Field = 'resourceGuid' }
        ) {
            $left = New-DiskRow -Sku @{ name = 'Premium_LRS'; nested = [pscustomobject]@{ keep = 'same'; $Field = 'one' }; $Field = 'one' }
            $right = New-DiskRow -Sku @{ name = 'Premium_LRS'; nested = [pscustomobject]@{ keep = 'same'; ($Field.ToUpperInvariant()) = 'two' }; $Field = 'two' } -Group 'rg-2'
            $drift = Get-Drift -SourceRow @($left) -TwinRow @($right)
            (Get-CategoryOf -Drift $drift -Id 'sku-size').controls.total | Should -Be 1
            (Get-CategoryOf -Drift $drift -Id 'sku-size').controls.changed | Should -Be 0
            $changed = New-DiskRow -Sku @{ name = 'Premium_LRS'; nested = [pscustomobject]@{ keep = 'different'; $Field = 'two' }; $Field = 'two' } -Group 'rg-2'
            Get-ChangeLine -Drift (Get-Drift -SourceRow @($left) -TwinRow @($changed)) -Id 'sku-size' | Should -Be @('sku-size/disk/disk-1|changed|sku')
        }

        It 'compares a field that is added to the ignored list no more, and drops a path segment that is ignored' {
            $source = New-VnetRow -Subnet @((New-Subnet -Nsg 'nsg-1'))
            $twin = New-VnetRow -Subnet @((New-Subnet -Nsg 'nsg-9')) -Group 'rg-2'
            (Get-CategoryOf -Drift (Get-Drift -SourceRow @($source) -TwinRow @($twin)) -Id 'networking').controls.changed | Should -Be 1
            $ignored = @('id', 'etag', 'createdTime', 'changedTime', 'location', 'provisioningState', 'resourceGuid', 'networkSecurityGroup')
            (Get-CategoryOf -Drift (Get-Drift -SourceRow @($source) -TwinRow @($twin) -IgnoredField $ignored) -Id 'networking').controls.changed | Should -Be 0
        }

        It 'keeps the case of a tag value and folds the case of every other text' {
            $source = [pscustomobject]@{ id = 'x'; name = 'vm-1'; type = 'microsoft.compute/virtualmachines'; tags = [pscustomobject]@{ 'forge-owner' = 'Team-A' }; properties = [pscustomobject]@{} }
            $twin = [pscustomobject]@{ id = 'y'; name = 'VM-1'; type = 'Microsoft.Compute/virtualMachines'; tags = [pscustomobject]@{ 'FORGE-OWNER' = 'team-a' }; properties = [pscustomobject]@{} }
            $drift = Get-Drift -SourceRow @($source) -TwinRow @($twin)
            Get-ChangeLine -Drift $drift -Id 'tags' | Should -Be @('tags/tag/virtualMachine/vm-1/forge-owner|changed|value')
        }
    }

    Context 'a row that cannot be read' {
        It 'raises DriftRowInvalid for a row that is <Name>, and the message holds no value of the row' -ForEach @(
            @{ Name = 'a text'; Row = 'a text row' }
            @{ Name = 'a number'; Row = 42 }
            @{ Name = 'a row with no type'; Row = ([pscustomobject]@{ name = 'vnet-1' }) }
            @{ Name = 'a row with no name'; Row = ([pscustomobject]@{ type = 'microsoft.network/virtualnetworks' }) }
            @{ Name = 'a row with a blank name'; Row = ([pscustomobject]@{ type = 'microsoft.network/virtualnetworks'; name = '  ' }) }
            @{ Name = 'a row whose type is a number'; Row = ([pscustomobject]@{ type = 7; name = 'vnet-1' }) }
        ) {
            $failure = try { $null = ConvertTo-ControlSet -Row @($Row) -Group 'rg-1'; $null } catch { $_ }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'DriftRowInvalid'
            $failure.Exception.Message | Should -Not -Match 'a text row|vnet-1'
        }

        It 'raises DriftRowInvalid for a role assignment row that lacks its <Member>' -ForEach @(
            @{ Member = 'roleDefinitionId' }
            @{ Member = 'principalId' }
            @{ Member = 'scope' }
        ) {
            $property = [ordered]@{ roleDefinitionId = '/subscriptions/<subscription-id>/providers/Microsoft.Authorization/roleDefinitions/res-2'; principalId = '<guid-1>'; principalType = 'User'; scope = '/subscriptions/<subscription-id>/resourceGroups/rg-1' }
            $property.Remove($Member)
            $row = [pscustomobject]@{ name = 'res-1'; type = 'microsoft.authorization/roleassignments'; properties = [pscustomobject]$property }
            $failure = try { $null = ConvertTo-ControlSet -Row @($row) -Group 'rg-1' -Table 'authorizationresources'; $null } catch { $_ }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'DriftRowInvalid'
        }

        It 'raises DriftRowInvalid for a policy state row that lacks its <Member>' -ForEach @(
            @{ Member = 'policyAssignmentName' }
            @{ Member = 'policyDefinitionName' }
        ) {
            $property = [ordered]@{ policyAssignmentName = 'res-2'; policyDefinitionName = 'res-3'; complianceState = 'NonCompliant' }
            $property.Remove($Member)
            $row = [pscustomobject]@{ name = 'res-1'; type = 'microsoft.policyinsights/policystates'; properties = [pscustomobject]$property }
            $failure = try { $null = ConvertTo-ControlSet -Row @($row) -Group 'rg-1' -Table 'policyresources'; $null } catch { $_ }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'DriftRowInvalid'
        }

        It 'refuses a table that is not one of the three' {
            { ConvertTo-ControlSet -Row @() -Group 'rg-1' -Table 'resourcecontainers' } | Should -Throw
        }

        It 'reads no row as no control' {
            $set = ConvertTo-ControlSet -Row @() -Group 'rg-1'
            @($set.Control) | Should -HaveCount 0
            @($set.Resource) | Should -HaveCount 0
        }
    }

    Context 'roles and policies (the full profile)' {
        It 'keys a role assignment by role, principal, kind of principal and the scope relative to the group, never by its own name' {
            $set = ConvertTo-ControlSet -Row (Read-Rows -Name 'source-authorization.json') -Group 'rg-1' -Table 'authorizationresources'
            @($set.Control | ForEach-Object { '{0}|{1}|{2}|{3}' -f $_.Category, $_.Kind, $_.SourceDriven, $_.Ref } | Sort-Object) | Should -Be @(
                'rbac|roleAssignment|True|res-2|<guid-1>|serviceprincipal|'
                'rbac|roleAssignment|True|res-4|<guid-2>|user|/providers/microsoft.compute/virtualmachines/vm-1'
            )
        }

        It 'skips a role assignment whose scope is not under the group' {
            $row = [pscustomobject]@{ name = 'res-1'; type = 'microsoft.authorization/roleassignments'; properties = [pscustomobject]@{ roleDefinitionId = '/providers/x/res-2'; principalId = '<guid-1>'; principalType = 'User'; scope = '/subscriptions/<subscription-id>/resourceGroups/rg-3' } }
            @((ConvertTo-ControlSet -Row @($row) -Group 'rg-1' -Table 'authorizationresources').Control) | Should -HaveCount 0
        }

        It 'keys a policy state by its assignment and its definition' {
            $set = ConvertTo-ControlSet -Row (Read-Rows -Name 'source-policy.json') -Group 'rg-1' -Table 'policyresources'
            @($set.Control | ForEach-Object { '{0}|{1}|{2}|{3}' -f $_.Category, $_.Kind, $_.SourceDriven, $_.Ref } | Sort-Object) | Should -Be @(
                'policies|policyState|True|res-2|res-3'
                'policies|policyState|True|res-2|res-5'
            )
        }
    }

    Context 'the topology document as the source' {
        BeforeAll {
            $script:Topology = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'topology' 'expected-topology.json'))) -Depth 50
            $script:TopologySet = ConvertTo-ControlSet -Topology $script:Topology
        }

        It 'reads the 28 controls of the committed topology, by category and kind' {
            @($script:TopologySet.Control) | Should -HaveCount 28
            $count = @($script:TopologySet.Control | Group-Object -Property { $_.Category + '/' + $_.Kind } | ForEach-Object { '{0}={1}' -f $_.Name, $_.Count } | Sort-Object)
            $count | Should -Be @(
                'networking/dnsZoneLink=3'
                'networking/network=1'
                'networking/networkInterface=2'
                'networking/privateDnsZone=2'
                'networking/privateEndpoint=2'
                'networking/route=7'
                'networking/routeTable=1'
                'networking/securityGroup=1'
                'networking/securityRule=3'
                'networking/subnet=3'
                'sku-size/identity=1'
                'sku-size/virtualMachine=2'
            )
        }

        It 'gives the same fields as the rows give, for every control that both can describe (the topology of the source rows equals the source rows)' {
            $row = Read-Rows -Name 'source-resources.json'
            $of = { param($Pattern) @($row | Where-Object { $_.type -like $Pattern }) }
            $rows = @{
                group            = @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1'; name = 'rg-1'; type = 'microsoft.resources/subscriptions/resourcegroups'; location = 'westus' })
                networks         = @(& $of 'microsoft.network/virtualnetworks')
                securityGroups   = @(& $of 'microsoft.network/networksecuritygroups')
                routeTables      = @(& $of 'microsoft.network/routetables')
                privateEndpoints = @(& $of 'microsoft.network/privateendpoints')
                privateDnsZones  = @(& $of 'microsoft.network/privatednszones*')
                identities       = @(& $of 'microsoft.managedidentity/userassignedidentities')
                nics             = @(& $of 'microsoft.network/networkinterfaces')
                compute          = @(& $of 'microsoft.compute/*')
            }
            $topology = ConvertTo-SourceTopology -Rows $rows -CapturedAtUtc ([datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc)) -MaxItems 500 -Truncated @()
            $fromTopology = ConvertTo-ControlSet -Topology $topology
            $fromRows = ConvertTo-ControlSet -Row $row -Group 'rg-1'
            $shared = 0
            foreach ($control in $fromTopology.Control) {
                $other = Find-Control -Set $fromRows -Category $control.Category -Kind $control.Kind -Ref $control.Ref
                if ($null -eq $other) { continue }
                $shared++
                foreach ($field in $control.Field.Keys) {
                    if ($other.Field.Contains($field)) { $other.Field[$field] | Should -BeExactly $control.Field[$field] -Because "$($control.Category)/$($control.Kind)/$($control.Ref) $field" }
                }
            }
            $shared | Should -BeGreaterThan 15
        }
    }

    Context 'Get-TwinDriftScore: the golden cases of the fixtures (every number computed by hand)' {
        BeforeAll {
            $script:BasePlan = Read-DriftPlan -Path (Join-Path $script:DriftDir 'plan' 'twin-builder.plan.json')
            $script:Base = Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan $script:BasePlan

            function Get-TwinRows { Read-Rows -Name 'twin-resources.json' }

            function Step-Node {
                param([object]$Node, [string]$Segment)
                $match = [regex]::Match($Segment, '^(?<name>[^\[]+)\[(?<key>[a-z]+)=(?<value>[^\]]+)\]$')
                if ($match.Success) {
                    $list = $Node.($match.Groups['name'].Value)
                    return @($list | Where-Object { $_.($match.Groups['key'].Value) -ceq $match.Groups['value'].Value })[0]
                }
                $Node.$Segment
            }

            # Sets one member of one row (found by its name) to the JSON text Json; a dotted path, and name[key=value] picks an item of a list by one of its members.
            function Set-RowValue {
                param([Parameter(Mandatory)][object[]]$Row, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Json)
                $node = @($Row | Where-Object { $_.name -ceq $Name })[0]
                $segment = $Path.Split('.')
                for ($index = 0; $index -lt $segment.Count - 1; $index++) { $node = Step-Node -Node $node -Segment $segment[$index] }
                $last = $segment[$segment.Count - 1]
                $value = ConvertFrom-Json -InputObject $Json -Depth 20 -NoEnumerate
                if ($null -ne $node.PSObject.Properties[$last]) { $node.$last = $value } else { Add-Member -InputObject $node -NotePropertyName $last -NotePropertyValue $value }
            }

            function Get-ScoreOf {
                param([Parameter(Mandatory)][object[]]$TwinRow, [object]$Plan = $script:BasePlan, [object]$Source = $script:SourceSet)
                Get-TwinDriftScore -Source $Source -Twin (ConvertTo-ControlSet -Row $TwinRow -Group 'rg-2') -Plan $Plan
            }

            function Remove-PlanItem {
                param([Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Ref, [object]$Plan = $script:BasePlan)
                [pscustomobject]@{ GroupName = $Plan.GroupName; Allowance = @($Plan.Allowance | Where-Object { -not ($_.Kind -ceq $Kind -and $_.Ref -ceq $Ref) }); ExpectedName = $Plan.ExpectedName }
            }

            function Add-PlanItem {
                param([Parameter(Mandatory)][string]$Origin, [Parameter(Mandatory)][string]$Kind, [Parameter(Mandatory)][string]$Ref, [object]$Plan = $script:BasePlan)
                $item = [pscustomobject][ordered]@{ Origin = $Origin; Kind = $Kind; Ref = $Ref; Reason = 'a-reason'; From = $null; To = $null }
                [pscustomobject]@{ GroupName = $Plan.GroupName; Allowance = @(@($Plan.Allowance) + $item); ExpectedName = $Plan.ExpectedName }
            }

            function Get-Comparable {
                # The members of a score that a golden document holds, as the text that the artifact writer gives them.
                param([Parameter(Mandatory)][object]$State, [object]$Score, [Parameter(Mandatory)][object]$Severity, [Parameter(Mandatory)][object]$Category, [Parameter(Mandatory)][object]$Allowance)
                ConvertTo-ScanJson -InputObject ([pscustomobject][ordered]@{ state = $State; score = $Score; severity = $Severity; categories = $Category; allowances = $Allowance }) -Depth 20
            }

            function Get-GoldenText {
                param([Parameter(Mandatory)][string]$Name)
                $golden = ConvertFrom-Json -InputObject (Get-Fixture -Relative "results/$Name") -Depth 40
                Get-Comparable -State $golden.state -Score $golden.score -Severity $golden.severity -Category $golden.categories -Allowance $golden.allowances
            }

            function Get-ScoreText {
                param([Parameter(Mandatory)][object]$Score)
                Get-Comparable -State $Score.State -Score $Score.Score -Severity $Score.Severity -Category $Score.Category -Allowance $Score.Allowance
            }

            function Get-AllowanceLine {
                param([Parameter(Mandatory)][object]$Score)
                @($Score.Allowance | ForEach-Object { '{0}|{1}|{2}' -f $_.kind, $_.ref, $_.reason })
            }

            function Join-Set {
                param([Parameter(Mandatory)][object]$Set, [Parameter(Mandatory)][object[]]$Control)
                [pscustomobject]@{ Group = $Set.Group; Control = @(@($Set.Control) + @($Control)); Resource = @($Set.Resource) }
            }

            function New-VmRow {
                param([string]$Name = 'vm-1', [string]$Size = 'Standard_D4s_v5', [string]$SecurityType = 'TrustedLaunch', [object]$EncryptionAtHost = $null, [string]$Group = 'rg-1')
                $security = [ordered]@{ securityType = $SecurityType }
                if ($null -ne $EncryptionAtHost) { $security['encryptionAtHost'] = $EncryptionAtHost }
                New-Row -Type 'Microsoft.Compute/virtualMachines' -Name $Name -Group $Group -Property @{ hardwareProfile = [pscustomobject]@{ vmSize = $Size }; securityProfile = [pscustomobject]$security }
            }

            function Get-StateLine {
                param([Parameter(Mandatory)][object]$Score)
                @($Score.Category | ForEach-Object { '{0}|{1}|{2}' -f $_.id, $_.state, $_.reason })
            }

            $script:EmptySet = [pscustomobject]@{ Group = ''; Control = @(); Resource = @() }
        }

        It 'scores the two fixtures at no drift: scored, ratio 0, weighted 0, lowerBound false, ok' {
            $script:Base.State | Should -BeExactly 'scored'
            $script:Base.Severity | Should -BeExactly 'ok'
            $script:Base.Score.ratioPercent | Should -Be 0
            $script:Base.Score.weightedPercent | Should -Be 0
            $script:Base.Score.lowerBound | Should -BeFalse
        }

        It 'compares 10 networking controls and nothing else: the states, reasons, counts and weights of the six categories' {
            $line = @($script:Base.Category | ForEach-Object { '{0}|{1}|{2}|{3}|{4}|{5}' -f $_.id, $_.state, $_.reason, $_.controls.total, $_.controls.changed, $_.weight })
            $line | Should -Be @(
                'networking|compared||10|0|20'
                'sku-size|not-applicable|no-controls|0|0|15'
                'encryption|not-applicable|no-controls|0|0|20'
                'tags|not-applicable|no-controls|0|0|10'
                'rbac|not-applicable|by-design|0|0|25'
                'policies|not-applicable|by-design|0|0|10'
            )
            @($script:Base.Category | ForEach-Object { $_.changes.Count }) | Should -Be @(0, 0, 0, 0, 0, 0)
        }

        It 'lists the twelve allowances of the plan as the plan wrote them, then the four restored-later items sorted by kind and ref' {
            Get-AllowanceLine -Score $script:Base | Should -Be @(
                'subnet|GatewaySubnet|platform-subnet'
                'peering|vnet-1|peering'
                'privateEndpoint|pe-1|external-target'
                'dnsZoneLink|zone-2|external-network'
                'securityRule|rule-4|asg-reference'
                'route|route-1|next-hop-not-allowed'
                'dnsServers|vnet-1|external-dns'
                'securityType|vm-91|gen1-image'
                'identity|id-91|twin-only'
                'virtualMachine|vm-91|compute-shell'
                'networkInterface|nic-91|compute-shell'
                'disk|disk-91|compute-shell'
                'disk|disk-1|restored-later'
                'identity|id-1|restored-later'
                'networkInterface|nic-1|restored-later'
                'virtualMachine|vm-1|restored-later'
            )
        }

        It 'equals the committed golden result <Golden> in its score, its categories and its allowances' -ForEach @(
            @{ Golden = 'isolated-twin-ok.json' }
        ) {
            Get-ScoreText -Score $script:Base | Should -BeExactly (Get-GoldenText -Name $Golden)
        }

        It 'gives a score that each change of the fixtures moves by hand-computed amounts: <Name>' -ForEach @(
            @{ Name = 'the address spaces of the network'; Row = 'vnet-1'; Path = 'properties.addressSpace.addressPrefixes'; Json = '["192.0.2.0/25","198.51.100.0/25"]'; Line = 'networking/network/vnet-1|changed|addressSpaces' }
            @{ Name = 'the prefix of a subnet'; Row = 'vnet-1'; Path = 'properties.subnets[name=subnet-1].properties.addressPrefix'; Json = '"192.0.2.0/27"'; Line = 'networking/subnet/subnet-1|changed|prefixes' }
            @{ Name = 'the delegations of a subnet'; Row = 'vnet-1'; Path = 'properties.subnets[name=subnet-1].properties.delegations'; Json = '[]'; Line = 'networking/subnet/subnet-1|changed|delegations' }
            @{ Name = 'the security group of a subnet'; Row = 'vnet-1'; Path = 'properties.subnets[name=subnet-1].properties.networkSecurityGroup'; Json = 'null'; Line = 'networking/subnet/subnet-1|changed|networkSecurityGroup' }
            @{ Name = 'the route table of a subnet'; Row = 'vnet-1'; Path = 'properties.subnets[name=subnet-1].properties.routeTable'; Json = 'null'; Line = 'networking/subnet/subnet-1|changed|routeTable' }
            @{ Name = 'the priority of a rule'; Row = 'nsg-1'; Path = 'properties.securityRules[name=rule-1].properties.priority'; Json = '101'; Line = 'networking/securityRule/rule-1|changed|priority' }
            @{ Name = 'the direction of a rule'; Row = 'nsg-1'; Path = 'properties.securityRules[name=rule-1].properties.direction'; Json = '"Outbound"'; Line = 'networking/securityRule/rule-1|changed|direction' }
            @{ Name = 'the access of a rule'; Row = 'nsg-1'; Path = 'properties.securityRules[name=rule-1].properties.access'; Json = '"Deny"'; Line = 'networking/securityRule/rule-1|changed|access' }
            @{ Name = 'the protocol of a rule'; Row = 'nsg-1'; Path = 'properties.securityRules[name=rule-1].properties.protocol'; Json = '"Udp"'; Line = 'networking/securityRule/rule-1|changed|protocol' }
            @{ Name = 'the source port of a rule'; Row = 'nsg-1'; Path = 'properties.securityRules[name=rule-1].properties.sourcePortRange'; Json = '"1024"'; Line = 'networking/securityRule/rule-1|changed|sourcePorts' }
            @{ Name = 'the destination port of a rule'; Row = 'nsg-1'; Path = 'properties.securityRules[name=rule-1].properties.destinationPortRange'; Json = '"2222"'; Line = 'networking/securityRule/rule-1|changed|destinationPorts' }
            @{ Name = 'the source of a rule'; Row = 'nsg-1'; Path = 'properties.securityRules[name=rule-1].properties.sourceAddressPrefix'; Json = '"192.0.2.64/26"'; Line = 'networking/securityRule/rule-1|changed|sources' }
            @{ Name = 'the destination of a rule'; Row = 'nsg-1'; Path = 'properties.securityRules[name=rule-1].properties.destinationAddressPrefix'; Json = '"198.51.100.0/24"'; Line = 'networking/securityRule/rule-1|changed|destinations' }
            @{ Name = 'the prefix of a route'; Row = 'rt-1'; Path = 'properties.routes[name=route-2].properties.addressPrefix'; Json = '"198.51.100.0/25"'; Line = 'networking/route/route-2|changed|prefix' }
            @{ Name = 'the next hop type of a route'; Row = 'rt-1'; Path = 'properties.routes[name=route-2].properties.nextHopType'; Json = '"VirtualAppliance"'; Line = 'networking/route/route-2|changed|nextHopType' }
            @{ Name = 'the next hop address of a route'; Row = 'rt-1'; Path = 'properties.routes[name=route-2].properties.nextHopIpAddress'; Json = '"192.0.2.4"'; Line = 'networking/route/route-2|changed|nextHopIp' }
        ) {
            $rows = Get-TwinRows
            Set-RowValue -Row $rows -Name $Row -Path $Path -Json $Json
            $score = Get-ScoreOf -TwinRow $rows
            Get-ChangeLine -Drift $score -Id 'networking' | Should -Be @($Line)
            (Get-CategoryOf -Drift $score -Id 'networking').controls.total | Should -Be 10
            (Get-CategoryOf -Drift $score -Id 'networking').controls.changed | Should -Be 1
            $score.Score.ratioPercent | Should -Be 10
            $score.Score.weightedPercent | Should -Be 10
            $score.Severity | Should -BeExactly 'ok'
        }

        It 'reports the first differing member in the fixed order, and counts a control once however many members differ' {
            $rows = Get-TwinRows
            Set-RowValue -Row $rows -Name 'nsg-1' -Path 'properties.securityRules[name=rule-1].properties.access' -Json '"Deny"'
            Set-RowValue -Row $rows -Name 'nsg-1' -Path 'properties.securityRules[name=rule-1].properties.priority' -Json '999'
            Set-RowValue -Row $rows -Name 'nsg-1' -Path 'properties.securityRules[name=rule-1].properties.destinationPortRange' -Json '"1"'
            $score = Get-ScoreOf -TwinRow $rows
            Get-ChangeLine -Drift $score -Id 'networking' | Should -Be @('networking/securityRule/rule-1|changed|priority')
            (Get-CategoryOf -Drift $score -Id 'networking').controls.changed | Should -Be 1
            $score.Score.ratioPercent | Should -Be 10
        }

        It 'counts a source control that the twin lacks as missing (a zone link, a subnet) and a control that only the twin has as orphan (a rule, a route)' {
            $all = Get-TwinRows
            $rows = @($all | Where-Object { $_.name -cne 'link-11' })
            $score = Get-ScoreOf -TwinRow $rows
            Get-ChangeLine -Drift $score -Id 'networking' | Should -Be @('networking/dnsZoneLink/zone-1/vnet-1|missing|')
            $score.Score.ratioPercent | Should -Be 10

            $rows = Get-TwinRows
            $vnet = @($rows | Where-Object { $_.name -ceq 'vnet-1' })[0]
            $vnet.properties.subnets = @($vnet.properties.subnets | Where-Object { $_.name -cne 'subnet-2' })
            $score = Get-ScoreOf -TwinRow $rows
            Get-ChangeLine -Drift $score -Id 'networking' | Should -Be @('networking/subnet/subnet-2|missing|')
            (Get-CategoryOf -Drift $score -Id 'networking').controls.total | Should -Be 10

            $rows = Get-TwinRows
            $nsg = @($rows | Where-Object { $_.name -ceq 'nsg-1' })[0]
            $nsg.properties.securityRules = @($nsg.properties.securityRules) + (New-Rule -Name 'rule-9')
            $score = Get-ScoreOf -TwinRow $rows
            Get-ChangeLine -Drift $score -Id 'networking' | Should -Be @('networking/securityRule/rule-9|orphan|')
            (Get-CategoryOf -Drift $score -Id 'networking').controls.total | Should -Be 11
            $score.Score.ratioPercent | Should -Be 9.0909
        }

        It 'counts a resource of a type that the engine has no control for: an orphan in networking for a network type, in sku-size for any other, a restored-later item when only the source has it' {
            $twinRows = Get-TwinRows
            $rows = @($twinRows) + (New-Row -Type 'Microsoft.Network/natGateways' -Name 'res-9' -Group 'rg-2')
            $score = Get-ScoreOf -TwinRow $rows
            Get-ChangeLine -Drift $score -Id 'networking' | Should -Be @('networking/resource/microsoft.network/natgateways/res-9|orphan|')
            $score.Score.ratioPercent | Should -Be 9.0909

            $rows = @($twinRows) + (New-Row -Type 'Microsoft.Compute/availabilitySets' -Name 'res-9' -Group 'rg-2')
            $score = Get-ScoreOf -TwinRow $rows
            Get-ChangeLine -Drift $score -Id 'sku-size' | Should -Be @('sku-size/resource/microsoft.compute/availabilitysets/res-9|orphan|')
            (Get-CategoryOf -Drift $score -Id 'sku-size').state | Should -BeExactly 'compared'
            $score.Score.ratioPercent | Should -Be 9.0909
            $score.Score.weightedPercent | Should -Be 42.8571

            $sourceRows = Read-Rows -Name 'source-resources.json'
            $source = ConvertTo-ControlSet -Row (@($sourceRows) + (New-Row -Type 'Microsoft.Network/natGateways' -Name 'res-9')) -Group 'rg-1'
            $score = Get-ScoreOf -TwinRow $twinRows -Source $source
            $score.Score.ratioPercent | Should -Be 0
            Get-AllowanceLine -Score $score | Should -Contain 'resource|microsoft.network/natgateways/res-9|restored-later'
            @(Get-AllowanceLine -Score $score)[-5..-1] | Should -Be @(
                'disk|disk-1|restored-later'
                'identity|id-1|restored-later'
                'networkInterface|nic-1|restored-later'
                'resource|microsoft.network/natgateways/res-9|restored-later'
                'virtualMachine|vm-1|restored-later'
            )
        }

        Context 'what each allowance of the vocabulary exempts: take it out of the plan and the score moves by a hand-computed amount' {
            It 'counts the exempt item once the <Kind> allowance <Ref> is taken out of the plan: <Line> (<Total> controls, ratio <Ratio>, weighted <Weighted>)' -ForEach @(
                @{ Kind = 'subnet'; Ref = 'GatewaySubnet'; Category = 'networking'; Total = 11; Line = 'networking/subnet/GatewaySubnet|missing|'; Ratio = 9.0909; Weighted = 9.0909 }
                @{ Kind = 'peering'; Ref = 'vnet-1'; Category = 'networking'; Total = 10; Line = 'networking/network/vnet-1|changed|peerings'; Ratio = 10; Weighted = 10 }
                @{ Kind = 'dnsZoneLink'; Ref = 'zone-2'; Category = 'networking'; Total = 11; Line = 'networking/dnsZoneLink/zone-2/vnet-2|missing|'; Ratio = 9.0909; Weighted = 9.0909 }
                @{ Kind = 'securityRule'; Ref = 'rule-4'; Category = 'networking'; Total = 11; Line = 'networking/securityRule/rule-4|missing|'; Ratio = 9.0909; Weighted = 9.0909 }
                @{ Kind = 'route'; Ref = 'route-1'; Category = 'networking'; Total = 11; Line = 'networking/route/route-1|changed|nextHopType'; Ratio = 9.0909; Weighted = 9.0909 }
                @{ Kind = 'networkInterface'; Ref = 'nic-91'; Category = 'networking'; Total = 11; Line = 'networking/networkInterface/nic-91|orphan|'; Ratio = 9.0909; Weighted = 9.0909 }
                @{ Kind = 'identity'; Ref = 'id-91'; Category = 'sku-size'; Total = 1; Line = 'sku-size/identity/id-91|orphan|'; Ratio = 9.0909; Weighted = 42.8571 }
                @{ Kind = 'virtualMachine'; Ref = 'vm-91'; Category = 'sku-size'; Total = 1; Line = 'sku-size/virtualMachine/vm-91|orphan|'; Ratio = 9.0909; Weighted = 42.8571 }
                @{ Kind = 'disk'; Ref = 'disk-91'; Category = 'sku-size'; Total = 1; Line = 'sku-size/disk/disk-91|orphan|'; Ratio = 9.0909; Weighted = 42.8571 }
            ) {
                $score = Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan (Remove-PlanItem -Kind $Kind -Ref $Ref)
                Get-ChangeLine -Drift $score -Id $Category | Should -Be @($Line)
                (Get-CategoryOf -Drift $score -Id $Category).controls.total | Should -Be $Total
                (Get-CategoryOf -Drift $score -Id $Category).controls.changed | Should -Be 1
                $score.Score.ratioPercent | Should -Be $Ratio
                $score.Score.weightedPercent | Should -Be $Weighted
            }

            It 'does not move the score when <Kind> <Ref> is taken out: no control reads it' -ForEach @(
                @{ Kind = 'dnsServers'; Ref = 'vnet-1' }
                @{ Kind = 'securityType'; Ref = 'vm-91' }
            ) {
                $score = Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan (Remove-PlanItem -Kind $Kind -Ref $Ref)
                $score.Score.ratioPercent | Should -Be 0
                (Get-CategoryOf -Drift $score -Id 'networking').controls.total | Should -Be 10
                @(Get-AllowanceLine -Score $score) | Should -HaveCount 15
            }

            It 'lists a private endpoint as restored later, not as drift, when the plan no longer omits it' {
                $score = Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan (Remove-PlanItem -Kind 'privateEndpoint' -Ref 'pe-1')
                $score.Score.ratioPercent | Should -Be 0
                @(Get-AllowanceLine -Score $score) | Should -HaveCount 16
                Get-AllowanceLine -Score $score | Should -Contain 'privateEndpoint|pe-1|restored-later'
            }
        }

        Context 'how an allowance names a control' {
            It 'matches the kind and the ref ignoring case, and writes the plan as the plan wrote it' {
                $shouted = [pscustomobject]@{
                    GroupName    = 'rg-2'
                    Allowance    = @($script:BasePlan.Allowance | ForEach-Object { [pscustomobject][ordered]@{ Origin = $_.Origin; Kind = $_.Kind.ToUpperInvariant(); Ref = $_.Ref.ToLowerInvariant(); Reason = $_.Reason; From = $_.From; To = $_.To } })
                    ExpectedName = $script:BasePlan.ExpectedName
                }
                $score = Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan $shouted
                $score.Score.ratioPercent | Should -Be 0
                (Get-CategoryOf -Drift $score -Id 'networking').controls.total | Should -Be 10
                (Get-AllowanceLine -Score $score)[0] | Should -BeExactly 'SUBNET|gatewaysubnet|platform-subnet'
            }

            It 'matches a unique child by its bare name or by parent/child, and a child whose name occurs under two parents by parent/child only' {
                $source = @((New-NsgRow -Name 'nsg-1' -Rule @((New-Rule -Name 'rule-1'), (New-Rule -Name 'rule-4'))), (New-NsgRow -Name 'nsg-2' -Rule @((New-Rule -Name 'rule-1'))))
                $twinRule = New-Rule -Name 'rule-1' -Property @{ access = 'Deny' }
                $twin = @((New-NsgRow -Name 'nsg-1' -Rule @($twinRule) -Group 'rg-2'), (New-NsgRow -Name 'nsg-2' -Rule @((New-Rule -Name 'rule-1')) -Group 'rg-2'))

                $none = Get-Drift -SourceRow $source -TwinRow $twin
                Get-ChangeLine -Drift $none -Id 'networking' | Should -Be @('networking/securityRule/nsg-1/rule-1|changed|access', 'networking/securityRule/rule-4|missing|')

                foreach ($ref in @('rule-4', 'nsg-1/rule-4', 'RULE-4')) {
                    $drift = Get-Drift -SourceRow $source -TwinRow $twin -Plan (Add-PlanItem -Origin 'omitted' -Kind 'securityRule' -Ref $ref -Plan $script:EmptyPlan)
                    Get-ChangeLine -Drift $drift -Id 'networking' | Should -Be @('networking/securityRule/nsg-1/rule-1|changed|access') -Because "the ref $ref names rule-4"
                }
                $drift = Get-Drift -SourceRow $source -TwinRow $twin -Plan (Add-PlanItem -Origin 'omitted' -Kind 'securityRule' -Ref 'nsg-2/rule-4' -Plan $script:EmptyPlan)
                Get-ChangeLine -Drift $drift -Id 'networking' | Should -Be @('networking/securityRule/nsg-1/rule-1|changed|access', 'networking/securityRule/rule-4|missing|')

                $bare = Get-Drift -SourceRow $source -TwinRow $twin -Plan (Add-PlanItem -Origin 'substituted' -Kind 'securityRule' -Ref 'rule-1' -Plan $script:EmptyPlan)
                Get-ChangeLine -Drift $bare -Id 'networking' | Should -Be @('networking/securityRule/nsg-1/rule-1|changed|access', 'networking/securityRule/rule-4|missing|')
                $exact = Get-Drift -SourceRow $source -TwinRow $twin -Plan (Add-PlanItem -Origin 'substituted' -Kind 'securityRule' -Ref 'nsg-1/rule-1' -Plan $script:EmptyPlan)
                Get-ChangeLine -Drift $exact -Id 'networking' | Should -Be @('networking/securityRule/rule-4|missing|')
            }

            It 'lets a kind that the engine does not know match nothing, however well its ref fits' {
                $plan = Add-PlanItem -Origin 'omitted' -Kind 'nonsenseKind' -Ref 'rule-4' -Plan (Remove-PlanItem -Kind 'securityRule' -Ref 'rule-4')
                $score = Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan $plan
                Get-ChangeLine -Drift $score -Id 'networking' | Should -Be @('networking/securityRule/rule-4|missing|')
                Get-AllowanceLine -Score $score | Should -Contain 'nonsenseKind|rule-4|a-reason'
            }

            It 'applies an omission to a source-only item only, an addition to a twin-only item only, and a substitution to both' {
                $rows = Get-TwinRows
                $nsg = @($rows | Where-Object { $_.name -ceq 'nsg-1' })[0]
                $nsg.properties.securityRules = @($nsg.properties.securityRules) + (New-Rule -Name 'rule-9')
                $orphan = 'networking/securityRule/rule-9|orphan|'
                Get-ChangeLine -Drift (Get-ScoreOf -TwinRow $rows) -Id 'networking' | Should -Be @($orphan)
                Get-ChangeLine -Drift (Get-ScoreOf -TwinRow $rows -Plan (Add-PlanItem -Origin 'omitted' -Kind 'securityRule' -Ref 'rule-9')) -Id 'networking' | Should -Be @($orphan)
                Get-ChangeLine -Drift (Get-ScoreOf -TwinRow $rows -Plan (Add-PlanItem -Origin 'added' -Kind 'securityRule' -Ref 'rule-9')) -Id 'networking' | Should -HaveCount 0
                Get-ChangeLine -Drift (Get-ScoreOf -TwinRow $rows -Plan (Add-PlanItem -Origin 'substituted' -Kind 'securityRule' -Ref 'rule-9')) -Id 'networking' | Should -HaveCount 0

                $missing = 'networking/securityRule/rule-4|missing|'
                $plan = Remove-PlanItem -Kind 'securityRule' -Ref 'rule-4'
                Get-ChangeLine -Drift (Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan $plan) -Id 'networking' | Should -Be @($missing)
                Get-ChangeLine -Drift (Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan (Add-PlanItem -Origin 'added' -Kind 'securityRule' -Ref 'rule-4' -Plan $plan)) -Id 'networking' | Should -Be @($missing)
                Get-ChangeLine -Drift (Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan (Add-PlanItem -Origin 'omitted' -Kind 'securityRule' -Ref 'rule-4' -Plan $plan)) -Id 'networking' | Should -HaveCount 0
                Get-ChangeLine -Drift (Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan (Add-PlanItem -Origin 'substituted' -Kind 'securityRule' -Ref 'rule-4' -Plan $plan)) -Id 'networking' | Should -HaveCount 0
            }
        }

        Context 'the exemptions that cover one member of a control: securityType, subnetLink and peering' {
            It 'exempts the securityType of the machine that the allowance names and no other member, and no other machine' {
                $source = @((New-VmRow))
                $twin = @((New-VmRow -SecurityType 'Standard' -Group 'rg-2'))
                Get-ChangeLine -Drift (Get-Drift -SourceRow $source -TwinRow $twin) -Id 'sku-size' | Should -Be @('sku-size/virtualMachine/vm-1|changed|securityType')
                $exempt = Add-PlanItem -Origin 'substituted' -Kind 'securityType' -Ref 'vm-1' -Plan $script:EmptyPlan
                $drift = Get-Drift -SourceRow $source -TwinRow $twin -Plan $exempt
                Get-ChangeLine -Drift $drift -Id 'sku-size' | Should -HaveCount 0
                (Get-CategoryOf -Drift $drift -Id 'sku-size').controls.total | Should -Be 1
                $other = Add-PlanItem -Origin 'substituted' -Kind 'securityType' -Ref 'vm-2' -Plan $script:EmptyPlan
                Get-ChangeLine -Drift (Get-Drift -SourceRow $source -TwinRow $twin -Plan $other) -Id 'sku-size' | Should -Be @('sku-size/virtualMachine/vm-1|changed|securityType')
                $twinBigger = @((New-VmRow -SecurityType 'Standard' -Size 'Standard_D8s_v5' -Group 'rg-2'))
                Get-ChangeLine -Drift (Get-Drift -SourceRow $source -TwinRow $twinBigger -Plan $exempt) -Id 'sku-size' | Should -Be @('sku-size/virtualMachine/vm-1|changed|size')
            }

            It 'exempts the link of a subnet to a group of another resource group when the plan omits the subnetLink, and a link inside the group never' {
                $source = @((New-VnetRow -Subnet @((New-Subnet -Nsg 'nsg-1' -NsgGroup 'rg-3'))))
                $twin = @((New-VnetRow -Subnet @((New-Subnet)) -Group 'rg-2'))
                Get-ChangeLine -Drift (Get-Drift -SourceRow $source -TwinRow $twin) -Id 'networking' | Should -Be @('networking/subnet/subnet-1|changed|networkSecurityGroup')
                $omitted = Add-PlanItem -Origin 'omitted' -Kind 'subnetLink' -Ref 'subnet-1' -Plan $script:EmptyPlan
                Get-ChangeLine -Drift (Get-Drift -SourceRow $source -TwinRow $twin -Plan $omitted) -Id 'networking' | Should -HaveCount 0
                $inside = @((New-VnetRow -Subnet @((New-Subnet -Nsg 'nsg-1' -NsgGroup 'rg-1'))))
                Get-ChangeLine -Drift (Get-Drift -SourceRow $inside -TwinRow $twin -Plan $omitted) -Id 'networking' | Should -Be @('networking/subnet/subnet-1|changed|networkSecurityGroup')
            }

            It 'exempts the peerings of a network when the plan omits the peering, and still compares its address spaces' {
                $source = @((New-VnetRow -Prefix @('192.0.2.0/24') -Peering 1))
                $omitted = Add-PlanItem -Origin 'omitted' -Kind 'peering' -Ref 'vnet-1' -Plan $script:EmptyPlan
                $same = @((New-VnetRow -Prefix @('192.0.2.0/24') -Group 'rg-2'))
                Get-ChangeLine -Drift (Get-Drift -SourceRow $source -TwinRow $same) -Id 'networking' | Should -Be @('networking/network/vnet-1|changed|peerings')
                Get-ChangeLine -Drift (Get-Drift -SourceRow $source -TwinRow $same -Plan $omitted) -Id 'networking' | Should -HaveCount 0
                $moved = @((New-VnetRow -Prefix @('198.51.100.0/24') -Group 'rg-2'))
                Get-ChangeLine -Drift (Get-Drift -SourceRow $source -TwinRow $moved -Plan $omitted) -Id 'networking' | Should -Be @('networking/network/vnet-1|changed|addressSpaces')
                Get-ChangeLine -Drift (Get-Drift -SourceRow $source -TwinRow $moved) -Id 'networking' | Should -Be @('networking/network/vnet-1|changed|addressSpaces')
            }
        }

        Context 'the states of a category and of a result' {
            It 'leaves out a category that is not selected: not-selected, and by-design comes first in the isolated-twin profile' {
                $isolated = Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan $script:BasePlan -Category @('networking')
                Get-StateLine -Score $isolated | Should -Be @('networking|compared|', 'sku-size|not-applicable|not-selected', 'encryption|not-applicable|not-selected', 'tags|not-applicable|not-selected', 'rbac|not-applicable|by-design', 'policies|not-applicable|by-design')
                $full = Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan $script:BasePlan -Category @('networking') -ProfileId full
                Get-StateLine -Score $full | Should -Be @('networking|compared|', 'sku-size|not-applicable|not-selected', 'encryption|not-applicable|not-selected', 'tags|not-applicable|not-selected', 'rbac|not-applicable|not-selected', 'policies|not-applicable|not-selected')
            }

            It 'takes an unreadable category as unknown, before a comparison and after by-design and not-selected' {
                $score = Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan $script:BasePlan -Category @('networking', 'sku-size') -Unknown @{ 'sku-size' = 'unreadable'; tags = 'unreadable'; rbac = 'unreadable'; networking = 'max-items' }
                Get-StateLine -Score $score | Should -Be @('networking|unknown|max-items', 'sku-size|unknown|unreadable', 'encryption|not-applicable|not-selected', 'tags|not-applicable|not-selected', 'rbac|not-applicable|by-design', 'policies|not-applicable|by-design')
            }

            It 'is unknown, with no score, when no category could be compared and one is unknown: never 0' {
                $score = Get-TwinDriftScore -Source $script:EmptySet -Twin $script:EmptySet -Plan $script:BasePlan -Unknown @{ networking = 'unreadable'; 'sku-size' = 'unreadable'; encryption = 'unreadable'; tags = 'unreadable' }
                $score.State | Should -BeExactly 'unknown'
                $score.Score | Should -BeNullOrEmpty
                $score.Severity | Should -BeExactly 'unknown'
                $one = Get-TwinDriftScore -Source $script:EmptySet -Twin $script:EmptySet -Plan $script:BasePlan -Unknown @{ tags = 'not-converged' }
                $one.State | Should -BeExactly 'unknown'
                $one.Severity | Should -BeExactly 'unknown'
            }

            It 'is scored with a lower bound when a category is unknown and another is compared' {
                $score = Get-TwinDriftScore -Source $script:SourceSet -Twin $script:TwinSet -Plan $script:BasePlan -Unknown @{ encryption = 'source-not-in-topology'; tags = 'source-not-in-topology' }
                $score.State | Should -BeExactly 'scored'
                $score.Score.lowerBound | Should -BeTrue
                $score.Score.ratioPercent | Should -Be 0
                Get-StateLine -Score $score | Should -Be @('networking|compared|', 'sku-size|not-applicable|no-controls', 'encryption|unknown|source-not-in-topology', 'tags|unknown|source-not-in-topology', 'rbac|not-applicable|by-design', 'policies|not-applicable|by-design')
            }

            It 'scores 0 and ok, with no lower bound, when nothing is unknown and no category has a control' {
                $score = Get-TwinDriftScore -Source $script:EmptySet -Twin $script:EmptySet -Plan $script:BasePlan
                $score.State | Should -BeExactly 'scored'
                $score.Severity | Should -BeExactly 'ok'
                $score.Score.ratioPercent | Should -Be 0
                $score.Score.weightedPercent | Should -Be 0
                $score.Score.lowerBound | Should -BeFalse
                @($score.Category | ForEach-Object { $_.state } | Select-Object -Unique) | Should -Be @('not-applicable')
            }

            It 'the drift specification E6: an empty source scores 0 when the twin holds only what the plan allows, and 100 when it holds anything else' {
                $twin = ConvertTo-ControlSet -Row (Get-TwinRows) -Group 'rg-2'
                $allowed = @($twin.Control | Where-Object { $_.Primary -and -not $_.SourceDriven } | ForEach-Object { [pscustomobject][ordered]@{ Origin = 'added'; Kind = $_.Kind; Ref = $_.Ref; Reason = 'a-reason'; From = $null; To = $null } })
                $allowed.Count | Should -BeGreaterThan 5
                $only = Get-TwinDriftScore -Source $script:EmptySet -Twin $twin -Plan ([pscustomobject]@{ GroupName = 'rg-2'; Allowance = $allowed; ExpectedName = @() })
                $only.State | Should -BeExactly 'scored'
                $only.Score.ratioPercent | Should -Be 0
                $only.Score.weightedPercent | Should -Be 0
                $only.Severity | Should -BeExactly 'ok'
                $other = Get-TwinDriftScore -Source $script:EmptySet -Twin $twin -Plan ([pscustomobject]@{ GroupName = 'rg-2'; Allowance = @(); ExpectedName = @() })
                $other.State | Should -BeExactly 'scored'
                $other.Score.ratioPercent | Should -Be 100
                $other.Score.weightedPercent | Should -Be 100
                $other.Severity | Should -BeExactly 'critical'
                $almost = Get-TwinDriftScore -Source $script:EmptySet -Twin $twin -Plan ([pscustomobject]@{ GroupName = 'rg-2'; Allowance = @($allowed | Select-Object -Skip 1); ExpectedName = @() })
                $almost.Score.ratioPercent | Should -Be 100
                @($almost.Category | ForEach-Object { $_.controls.changed } | Measure-Object -Sum).Sum | Should -Be 1
            }

            It 'case E1 of the drift specification: with no source group the score is 100 and critical whatever the thresholds are, and no category is compared' {
                $score = Get-TwinDriftScore -Source $script:EmptySet -Twin $script:EmptySet -Plan $script:BasePlan -SourceAbsent
                $score.State | Should -BeExactly 'scored'
                $score.Severity | Should -BeExactly 'critical'
                $score.Score.ratioPercent | Should -Be 100
                $score.Score.weightedPercent | Should -Be 100
                $score.Score.lowerBound | Should -BeFalse
                Get-StateLine -Score $score | Should -Be @('networking|not-applicable|source-absent', 'sku-size|not-applicable|source-absent', 'encryption|not-applicable|source-absent', 'tags|not-applicable|source-absent', 'rbac|not-applicable|by-design', 'policies|not-applicable|by-design')
                (Get-TwinDriftScore -Source $script:EmptySet -Twin $script:EmptySet -Plan $script:BasePlan -SourceAbsent -CriticalPercent 100 -WarnPercent 99).Severity | Should -BeExactly 'critical'
                $full = Get-TwinDriftScore -Source $script:EmptySet -Twin $script:EmptySet -Plan $script:BasePlan -SourceAbsent -ProfileId full -Category @('networking', 'rbac')
                Get-StateLine -Score $full | Should -Be @('networking|not-applicable|source-absent', 'sku-size|not-applicable|not-selected', 'encryption|not-applicable|not-selected', 'tags|not-applicable|not-selected', 'rbac|not-applicable|source-absent', 'policies|not-applicable|not-selected')
            }

            It 'case E2 of the drift specification: with no twin group the result is skipped, with no score and the severity unknown' {
                $score = Get-TwinDriftScore -Source $script:EmptySet -Twin $script:EmptySet -Plan $script:BasePlan -Skipped
                $score.State | Should -BeExactly 'skipped'
                $score.Score | Should -BeNullOrEmpty
                $score.Severity | Should -BeExactly 'unknown'
                Get-StateLine -Score $score | Should -Be @('networking|unknown|twin-absent', 'sku-size|unknown|twin-absent', 'encryption|unknown|twin-absent', 'tags|unknown|twin-absent', 'rbac|not-applicable|by-design', 'policies|not-applicable|by-design')
                $full = Get-TwinDriftScore -Source $script:EmptySet -Twin $script:EmptySet -Plan $script:BasePlan -Skipped -ProfileId full -Category @('rbac')
                Get-StateLine -Score $full | Should -Be @('networking|not-applicable|not-selected', 'sku-size|not-applicable|not-selected', 'encryption|not-applicable|not-selected', 'tags|not-applicable|not-selected', 'rbac|unknown|twin-absent', 'policies|not-applicable|not-selected')
            }

            It 'equals the committed golden result <Golden> in its state, score, severity, categories and allowances' -ForEach @(
                @{ Golden = 'source-absent-e1.json'; Mode = 'e1' }
                @{ Golden = 'twin-absent-e2.json'; Mode = 'e2' }
                @{ Golden = 'unknown-unreadable.json'; Mode = 'unreadable' }
            ) {
                $empty = [pscustomobject]@{ Group = ''; Control = @(); Resource = @() }
                $score = switch ($Mode) {
                    'e1' { Get-TwinDriftScore -Source $empty -Twin $empty -Plan $script:BasePlan -SourceAbsent }
                    'e2' { Get-TwinDriftScore -Source $empty -Twin $empty -Plan $script:BasePlan -Skipped }
                    'unreadable' { Get-TwinDriftScore -Source $empty -Twin $empty -Plan $script:BasePlan -Unknown @{ networking = 'unreadable'; 'sku-size' = 'unreadable'; encryption = 'unreadable'; tags = 'unreadable' } }
                }
                Get-ScoreText -Score $score | Should -BeExactly (Get-GoldenText -Name $Golden)
            }
        }

        Context 'the arithmetic on synthetic controls: ratio, weights, renormalization and rounding' {
            BeforeAll {
                $script:TagKeyUsed = @('forge-environment', 'forge-owner', 'forge-cost-center', 'forge-customer-id', 'forge-data-residency', 'forge-classification-level', 'forge-immutability-policy', 'forge-deployment-model', 'forge-partner-name')
                $script:KindOf = @{ 'networking' = 'securityRule'; 'sku-size' = 'virtualMachine'; 'encryption' = 'disk'; 'rbac' = 'roleAssignment'; 'policies' = 'policyState' }

                function New-SyntheticControl {
                    param([string]$Category, [string]$Kind, [string]$Name, [string]$Value)
                    [pscustomobject][ordered]@{
                        Category = $Category; Kind = $Kind; Key = $Name.ToLowerInvariant(); Name = $Name; Parent = $null; Ref = $Name; Primary = $true; Counted = $true
                        SourceDriven = ($Category -ceq 'rbac' -or $Category -ceq 'policies'); External = @{}; Field = [ordered]@{ value = $Value }
                    }
                }

                # The two sides for a spec of category id to (controls, changed): that many controls on each side, the first changed of them different on the twin.
                function New-SyntheticPair {
                    param([Parameter(Mandatory)][hashtable]$Spec)
                    $left = [System.Collections.Generic.List[object]]::new()
                    $right = [System.Collections.Generic.List[object]]::new()
                    $leftTag = @{}
                    $rightTag = @{}
                    foreach ($id in $Spec.Keys) {
                        $count = [int]$Spec[$id][0]
                        $changed = [int]$Spec[$id][1]
                        if ($id -ceq 'tags') {
                            for ($index = 0; $index -lt $count; $index++) {
                                $resource = 'res-' + [int][System.Math]::Floor($index / $script:TagKeyUsed.Count)
                                $key = $script:TagKeyUsed[$index % $script:TagKeyUsed.Count]
                                if (-not $leftTag.ContainsKey($resource)) { $leftTag[$resource] = @{}; $rightTag[$resource] = @{} }
                                $leftTag[$resource][$key] = 'a'
                                $rightTag[$resource][$key] = $(if ($index -lt $changed) { 'b' } else { 'a' })
                            }
                            continue
                        }
                        for ($index = 1; $index -le $count; $index++) {
                            $name = '{0}-{1}' -f $script:KindOf[$id], $index
                            $left.Add((New-SyntheticControl -Category $id -Kind $script:KindOf[$id] -Name $name -Value 'a'))
                            $right.Add((New-SyntheticControl -Category $id -Kind $script:KindOf[$id] -Name $name -Value $(if ($index -le $changed) { 'b' } else { 'a' })))
                        }
                    }
                    $toResource = { param($Tag) @($Tag.Keys | ForEach-Object { [pscustomobject][ordered]@{ Key = "microsoft.compute/virtualmachines|$_"; Type = 'microsoft.compute/virtualmachines'; Name = $_; Kind = 'virtualMachine'; Tag = $Tag[$_] } }) }
                    [pscustomobject]@{
                        Source = [pscustomobject]@{ Group = 'rg-1'; Control = $left.ToArray(); Resource = (& $toResource $leftTag) }
                        Twin   = [pscustomobject]@{ Group = 'rg-2'; Control = $right.ToArray(); Resource = (& $toResource $rightTag) }
                    }
                }

                function Get-Synthetic {
                    param([Parameter(Mandatory)][hashtable]$Spec, [hashtable]$Argument = @{})
                    $pair = New-SyntheticPair -Spec $Spec
                    Get-TwinDriftScore -Source $pair.Source -Twin $pair.Twin -Plan $script:EmptyPlan @Argument
                }

                $script:Worked = @{ 'networking' = @(20, 2); 'sku-size' = @(2, 2); 'encryption' = @(4, 0); 'tags' = @(14, 0) }
            }

            It 'judges at 20 and 50 when no threshold is given: <Percent> is <Severity>' -ForEach @(
                @{ Total = 5; Changed = 1; Percent = 20; Severity = 'ok' }
                @{ Total = 200; Changed = 41; Percent = 20.5; Severity = 'warn' }
                @{ Total = 2; Changed = 1; Percent = 50; Severity = 'warn' }
                @{ Total = 200; Changed = 101; Percent = 50.5; Severity = 'critical' }
            ) {
                $score = Get-Synthetic -Spec @{ 'networking' = @($Total, $Changed) }
                $score.Score.ratioPercent | Should -Be $Percent
                $score.Severity | Should -BeExactly $Severity
            }

            It 'gives the worked example: 4 changed of 40 is 10, the weights of the four compared categories give 1700 / 65 = 26.1538, and the ratio drives the severity' {
                $score = Get-Synthetic -Spec $script:Worked
                $score.Score.ratioPercent | Should -Be 10
                $score.Score.weightedPercent | Should -Be 26.1538
                $score.Score.lowerBound | Should -BeFalse
                $score.Severity | Should -BeExactly 'ok'
                @($score.Category | ForEach-Object { '{0}={1}/{2}' -f $_.id, $_.controls.changed, $_.controls.total }) | Should -Be @('networking=2/20', 'sku-size=2/2', 'encryption=0/4', 'tags=0/14', 'rbac=0/0', 'policies=0/0')
            }

            It 'lets the chosen basis alone drive the severity: weighted 26.1538 is warn at 20, ok at 26.2 and critical at 26' {
                (Get-Synthetic -Spec $script:Worked -Argument @{ Basis = 'weighted' }).Severity | Should -BeExactly 'warn'
                (Get-Synthetic -Spec $script:Worked -Argument @{ Basis = 'weighted'; WarnPercent = 26.2; CriticalPercent = 50 }).Severity | Should -BeExactly 'ok'
                (Get-Synthetic -Spec $script:Worked -Argument @{ Basis = 'weighted'; WarnPercent = 20; CriticalPercent = 26 }).Severity | Should -BeExactly 'critical'
                (Get-Synthetic -Spec $script:Worked -Argument @{ Basis = 'ratio'; WarnPercent = 9.99 }).Severity | Should -BeExactly 'warn'
                (Get-Synthetic -Spec $script:Worked -Argument @{ Basis = 'ratio'; WarnPercent = 10 }).Severity | Should -BeExactly 'ok'
            }

            It 'covers the other categories when networking is unknown: 2 of 20 is 10, and 1500 / 45 = 33.3333, with a lower bound' {
                $spec = @{ 'sku-size' = @(2, 2); 'encryption' = @(4, 0); 'tags' = @(14, 0) }
                $score = Get-Synthetic -Spec $spec -Argument @{ Unknown = @{ networking = 'unreadable' } }
                $score.Score.ratioPercent | Should -Be 10
                $score.Score.weightedPercent | Should -Be 33.3333
                $score.Score.lowerBound | Should -BeTrue
                (Get-CategoryOf -Drift $score -Id 'networking').state | Should -BeExactly 'unknown'
            }

            It 'scores one changed rule among twenty at 5' {
                $score = Get-Synthetic -Spec @{ 'networking' = @(20, 1) }
                $score.Score.ratioPercent | Should -Be 5
                $score.Score.weightedPercent | Should -Be 5
                $score.Severity | Should -BeExactly 'ok'
            }

            It 'renormalizes the weights of the compared categories only: a weight of 0 takes a category out of the weighted score' {
                $weight = [ordered]@{ networking = 20; 'sku-size' = 0; encryption = 20; tags = 10; rbac = 25; policies = 10 }
                $score = Get-Synthetic -Spec $script:Worked -Argument @{ Weight = $weight }
                $score.Score.weightedPercent | Should -Be 4
                $score.Score.ratioPercent | Should -Be 10
                (Get-CategoryOf -Drift $score -Id 'sku-size').weight | Should -Be 0
            }

            It 'falls back to the ratio when the compared weights add up to 0' {
                $weight = [ordered]@{ networking = 0; 'sku-size' = 10; encryption = 10; tags = 10; rbac = 25; policies = 10 }
                $score = Get-Synthetic -Spec @{ 'networking' = @(4, 1) } -Argument @{ Weight = $weight }
                $score.Score.ratioPercent | Should -Be 25
                $score.Score.weightedPercent | Should -Be 25
            }

            It 'divides the changed controls by all compared controls, and is not the mean of the category ratios' {
                $score = Get-Synthetic -Spec @{ 'networking' = @(2, 1); 'sku-size' = @(8, 0) }
                $score.Score.ratioPercent | Should -Be 10
                $score.Score.weightedPercent | Should -Be 28.5714
            }

            It 'rounds the percentages to 4 decimals, away from zero at the midpoint: <Total> controls, <Changed> changed is <Ratio>' -ForEach @(
                @{ Total = 3; Changed = 1; Ratio = 33.3333 }
                @{ Total = 3; Changed = 2; Ratio = 66.6667 }
                @{ Total = 7; Changed = 1; Ratio = 14.2857 }
                @{ Total = 7; Changed = 6; Ratio = 85.7143 }
                @{ Total = 3200; Changed = 1; Ratio = 0.0313 }
                @{ Total = 2; Changed = 2; Ratio = 100 }
                @{ Total = 2; Changed = 0; Ratio = 0 }
            ) {
                $score = Get-Synthetic -Spec @{ 'networking' = @($Total, $Changed) }
                $score.Score.ratioPercent | Should -Be $Ratio
                $score.Score.weightedPercent | Should -Be $Ratio
            }

            It 'rounds the weighted percentage once, from the unrounded changed ratios: 20 x 33.33.. / 35 = 19.0476' {
                $score = Get-Synthetic -Spec @{ 'networking' = @(3, 1); 'sku-size' = @(3, 0) }
                $score.Score.weightedPercent | Should -Be 19.0476
                $score.Score.ratioPercent | Should -Be 16.6667
            }

            It 'writes the changes of a category sorted by controlId, ordinal, so that rule-10 comes before rule-9 and an upper case name before a lower case one' {
                $names = @('rule-9', 'rule-10', 'rule-1', 'Rule-2')
                $source = [pscustomobject]@{ Group = 'rg-1'; Control = @($names | ForEach-Object { New-SyntheticControl -Category 'networking' -Kind 'securityRule' -Name $_ -Value 'a' }); Resource = @() }
                $twin = [pscustomobject]@{ Group = 'rg-2'; Control = @($names | ForEach-Object { New-SyntheticControl -Category 'networking' -Kind 'securityRule' -Name $_ -Value 'b' }); Resource = @() }
                $score = Get-TwinDriftScore -Source $source -Twin $twin -Plan $script:EmptyPlan
                @((Get-CategoryOf -Drift $score -Id 'networking').changes | ForEach-Object { $_.controlId }) | Should -Be @('networking/securityRule/Rule-2', 'networking/securityRule/rule-1', 'networking/securityRule/rule-10', 'networking/securityRule/rule-9')
            }

            It 'keeps a controlId and an allowance to printable ASCII and to the lengths of the schema: <Name>' -ForEach @(
                @{ Name = 'an accent in a name'; Rule = ('rule-' + [char]0x00E9); Expected = 'networking/securityRule/rule-?' }
                @{ Name = 'a name of 600 characters'; Rule = ('r' * 600); Expected = '' }
            ) {
                $source = [pscustomobject]@{ Group = 'rg-1'; Control = @(); Resource = @() }
                $twin = [pscustomobject]@{ Group = 'rg-2'; Control = @((New-SyntheticControl -Category 'networking' -Kind 'securityRule' -Name $Rule -Value 'a')); Resource = @() }
                $plan = [pscustomobject]@{ GroupName = 'rg-2'; Allowance = @([pscustomobject][ordered]@{ Origin = 'omitted'; Kind = ('k' * 80); Ref = ('x' + [char]0x00E9); Reason = ('r' * 300); From = $null; To = $null }); ExpectedName = @() }
                $score = Get-TwinDriftScore -Source $source -Twin $twin -Plan $plan
                $id = (Get-CategoryOf -Drift $score -Id 'networking').changes[0].controlId
                $id.Length | Should -BeLessOrEqual 512
                $id | Should -MatchExactly '^[\x20-\x7E]+$'
                if ($Expected.Length -gt 0) { $id | Should -BeExactly $Expected }
                $score.Allowance[0].kind.Length | Should -Be 64
                $score.Allowance[0].reason.Length | Should -Be 256
                $score.Allowance[0].ref | Should -BeExactly 'x?'
            }
        }

        Context 'tags, encryption, the network interface and the storage account (rows built at run time)' {
            BeforeAll {
                function New-TaggedVm {
                    param([hashtable]$Tag, [string]$Name = 'vm-1', [string]$Group = 'rg-1')
                    $row = New-Row -Type 'Microsoft.Compute/virtualMachines' -Name $Name -Group $Group -Property @{ hardwareProfile = [pscustomobject]@{ vmSize = 'Standard_D4s_v5' } }
                    $row | Add-Member -NotePropertyName 'tags' -NotePropertyValue ([pscustomobject]$Tag)
                    $row
                }
                function New-StorageRow {
                    param([string]$Name = 'st-1', [string]$KeySource = 'Microsoft.Storage', [string]$Tls = 'TLS1_2', [string]$Group = 'rg-1')
                    New-Row -Type 'Microsoft.Storage/storageAccounts' -Name $Name -Group $Group -Property @{ encryption = [pscustomobject]@{ keySource = $KeySource }; minimumTlsVersion = $Tls }
                }
                function New-NicRow {
                    param([string]$Name = 'nic-1', [string]$Subnet = 'subnet-1', [string]$Group = 'rg-1')
                    New-Row -Type 'Microsoft.Network/networkInterfaces' -Name $Name -Group $Group -Property @{ ipConfigurations = @([pscustomobject]@{ name = 'ipconfig-1'; properties = [pscustomobject]@{ subnet = [pscustomobject]@{ id = "/subscriptions/<subscription-id>/resourceGroups/$Group/providers/Microsoft.Network/virtualNetworks/vnet-1/subnets/$Subnet" } } }) }
                }
            }

            It 'compares the mandatory tags that the source resource carries: a missing tag is presence, a different value is value, an ignored value is not looked at' {
                $source = @((New-TaggedVm -Tag @{ 'forge-environment' = 'Dev'; 'forge-owner' = 'team'; 'custom' = 'x'; 'forge-cell-id' = 'cell-1' }))
                $twin = @((New-TaggedVm -Tag @{ 'forge-environment' = 'dev'; 'forge-cell-id' = 'cell-2' } -Group 'rg-2'))
                $drift = Get-Drift -SourceRow $source -TwinRow $twin
                (Get-CategoryOf -Drift $drift -Id 'tags').controls.total | Should -Be 3
                (Get-CategoryOf -Drift $drift -Id 'tags').controls.changed | Should -Be 2
                Get-ChangeLine -Drift $drift -Id 'tags' | Should -Be @('tags/tag/virtualMachine/vm-1/forge-environment|changed|value', 'tags/tag/virtualMachine/vm-1/forge-owner|changed|presence')
                $strict = Get-TwinDriftScore -Source (ConvertTo-ControlSet -Row $source -Group 'rg-1') -Twin (ConvertTo-ControlSet -Row $twin -Group 'rg-2') -Plan $script:EmptyPlan -IgnoredTagValue @()
                Get-ChangeLine -Drift $strict -Id 'tags' | Should -Be @('tags/tag/virtualMachine/vm-1/forge-cell-id|changed|value', 'tags/tag/virtualMachine/vm-1/forge-environment|changed|value', 'tags/tag/virtualMachine/vm-1/forge-owner|changed|presence')
            }

            It 'takes a tag key whatever its case, and compares only the resources that both sides have' {
                $source = @((New-TaggedVm -Tag @{ 'forge-owner' = 'team' }), (New-TaggedVm -Tag @{ 'forge-owner' = 'team' } -Name 'vm-2'))
                $twin = @((New-TaggedVm -Tag @{ 'FORGE-OWNER' = 'team' } -Group 'rg-2'))
                $drift = Get-Drift -SourceRow $source -TwinRow $twin
                (Get-CategoryOf -Drift $drift -Id 'tags').controls.total | Should -Be 1
                (Get-CategoryOf -Drift $drift -Id 'tags').controls.changed | Should -Be 0
            }

            It 'compares a machine, a disk, a network interface and a storage account that both sides have: <Name>' -ForEach @(
                @{ Name = 'the size of a machine'; Category = 'sku-size'; Source = 'vm'; Twin = 'vm-big'; Line = 'sku-size/virtualMachine/vm-1|changed|size' }
                @{ Name = 'the encryption at host of a machine'; Category = 'encryption'; Source = 'vm-host'; Twin = 'vm'; Line = 'encryption/virtualMachine/vm-1|changed|encryptionAtHost' }
                @{ Name = 'the sku of a disk'; Category = 'sku-size'; Source = 'disk'; Twin = 'disk-std'; Line = 'sku-size/disk/disk-1|changed|sku' }
                @{ Name = 'the encryption type of a disk'; Category = 'encryption'; Source = 'disk-enc'; Twin = 'disk'; Line = 'encryption/disk/disk-1|changed|encryptionType' }
                @{ Name = 'the subnet of a network interface'; Category = 'networking'; Source = 'nic'; Twin = 'nic-moved'; Line = 'networking/networkInterface/nic-1|changed|subnet' }
                @{ Name = 'the key source of a storage account'; Category = 'encryption'; Source = 'st'; Twin = 'st-key'; Line = 'encryption/storageAccount/st-1|changed|keySource' }
                @{ Name = 'the minimum TLS version of a storage account'; Category = 'encryption'; Source = 'st'; Twin = 'st-tls'; Line = 'encryption/storageAccount/st-1|changed|minimumTlsVersion' }
            ) {
                $make = {
                    param($Kind, $Group)
                    switch ($Kind) {
                        'vm' { New-VmRow -Group $Group }
                        'vm-big' { New-VmRow -Size 'Standard_D8s_v5' -Group $Group }
                        'vm-host' { New-VmRow -EncryptionAtHost $true -Group $Group }
                        'disk' { New-DiskRow -Group $Group }
                        'disk-std' { New-DiskRow -Sku @{ name = 'StandardSSD_LRS'; tier = 'Standard' } -Group $Group }
                        'disk-enc' { $row = New-DiskRow -Group $Group; $row.properties | Add-Member -NotePropertyName 'encryption' -NotePropertyValue ([pscustomobject]@{ type = 'EncryptionAtRestWithCustomerKey' }); $row }
                        'nic' { New-NicRow -Group $Group }
                        'nic-moved' { New-NicRow -Subnet 'subnet-2' -Group $Group }
                        'st' { New-StorageRow -Group $Group }
                        'st-key' { New-StorageRow -KeySource 'Microsoft.Keyvault' -Group $Group }
                        'st-tls' { New-StorageRow -Tls 'TLS1_0' -Group $Group }
                    }
                }
                $drift = Get-Drift -SourceRow @((& $make $Source 'rg-1')) -TwinRow @((& $make $Twin 'rg-2'))
                Get-ChangeLine -Drift $drift -Id $Category | Should -Be @($Line)
                (Get-CategoryOf -Drift $drift -Id $Category).controls.changed | Should -Be 1
            }

            It 'compares the sku of a disk as one object: the order of its members, an empty member and a member that is absent change nothing, and a different value is one changed control' {
                $make = {
                    param($Sku, [string]$Group)
                    $row = New-DiskRow -Group $Group
                    $row.sku = [pscustomobject]$Sku
                    $row
                }
                $source = & $make ([ordered]@{ name = 'Premium_LRS'; tier = 'Premium' }) 'rg-1'
                $reordered = Get-Drift -SourceRow @($source) -TwinRow @((& $make ([ordered]@{ tier = 'Premium'; name = 'Premium_LRS' }) 'rg-2'))
                (Get-CategoryOf -Drift $reordered -Id 'sku-size').controls.total | Should -Be 1
                (Get-CategoryOf -Drift $reordered -Id 'sku-size').controls.changed | Should -Be 0
                $empty = Get-Drift -SourceRow @((& $make ([ordered]@{ name = 'Premium_LRS'; tier = '' }) 'rg-1')) -TwinRow @((& $make ([ordered]@{ name = 'Premium_LRS' }) 'rg-2'))
                (Get-CategoryOf -Drift $empty -Id 'sku-size').controls.total | Should -Be 1
                (Get-CategoryOf -Drift $empty -Id 'sku-size').controls.changed | Should -Be 0
                $different = Get-Drift -SourceRow @($source) -TwinRow @((& $make ([ordered]@{ name = 'Premium_LRS'; tier = 'Standard' }) 'rg-2'))
                Get-ChangeLine -Drift $different -Id 'sku-size' | Should -Be @('sku-size/disk/disk-1|changed|sku')
            }

            It 'counts a storage account that only the twin has as an orphan, and lists one that only the source has as restored later; a secondary control of one side alone counts for nothing' {
                $drift = Get-Drift -SourceRow @() -TwinRow @((New-StorageRow -Group 'rg-2'))
                Get-ChangeLine -Drift $drift -Id 'encryption' | Should -Be @('encryption/storageAccount/st-1|orphan|')
                $drift = Get-Drift -SourceRow @((New-StorageRow)) -TwinRow @()
                (Get-CategoryOf -Drift $drift -Id 'encryption').state | Should -BeExactly 'not-applicable'
                Get-AllowanceLine -Score $drift | Should -Be @('storageAccount|st-1|restored-later')
                $drift = Get-Drift -SourceRow @((New-VmRow)) -TwinRow @()
                Get-AllowanceLine -Score $drift | Should -Be @('virtualMachine|vm-1|restored-later')
                $drift = Get-Drift -SourceRow @() -TwinRow @((New-VmRow -Group 'rg-2'))
                Get-ChangeLine -Drift $drift -Id 'sku-size' | Should -Be @('sku-size/virtualMachine/vm-1|orphan|')
                (Get-CategoryOf -Drift $drift -Id 'encryption').state | Should -BeExactly 'not-applicable'
            }
        }

        Context 'the full profile: role assignments and policy states are compared from the source, and a twin-only one is not drift' {
            BeforeAll {
                $roleSource = ConvertTo-ControlSet -Row (Read-Rows -Name 'source-authorization.json') -Group 'rg-1' -Table 'authorizationresources'
                $roleTwin = ConvertTo-ControlSet -Row (Read-Rows -Name 'twin-authorization.json') -Group 'rg-2' -Table 'authorizationresources'
                $policySource = ConvertTo-ControlSet -Row (Read-Rows -Name 'source-policy.json') -Group 'rg-1' -Table 'policyresources'
                $policyTwin = ConvertTo-ControlSet -Row (Read-Rows -Name 'twin-policy.json') -Group 'rg-2' -Table 'policyresources'
                $script:FullSource = Join-Set -Set $script:SourceSet -Control (@($roleSource.Control) + @($policySource.Control))
                $script:FullTwin = Join-Set -Set $script:TwinSet -Control (@($roleTwin.Control) + @($policyTwin.Control))
                $script:RoleOnlySource = Join-Set -Set $script:SourceSet -Control @($roleSource.Control)
                $script:RoleOnlyTwin = Join-Set -Set $script:TwinSet -Control @($roleTwin.Control)
            }

            It 'compares 2 role assignments and 2 policy states: one of each is missing from the twin, and the twin-only ones are ignored; 2 of 14 is 14.2857 and 1750 / 55 = 31.8182' {
                $score = Get-TwinDriftScore -Source $script:FullSource -Twin $script:FullTwin -Plan $script:BasePlan -ProfileId full
                (Get-CategoryOf -Drift $score -Id 'rbac').controls.total | Should -Be 2
                (Get-CategoryOf -Drift $score -Id 'policies').controls.total | Should -Be 2
                Get-ChangeLine -Drift $score -Id 'rbac' | Should -Be @('rbac/roleAssignment/res-4|<guid-2>|user|/providers/microsoft.compute/virtualmachines/vm-1|missing|')
                Get-ChangeLine -Drift $score -Id 'policies' | Should -Be @('policies/policyState/res-2|res-5|missing|')
                $score.Score.ratioPercent | Should -Be 14.2857
                $score.Score.weightedPercent | Should -Be 31.8182
                $score.Severity | Should -BeExactly 'ok'
                (Get-TwinDriftScore -Source $script:FullSource -Twin $script:FullTwin -Plan $script:BasePlan -ProfileId full -Basis weighted).Severity | Should -BeExactly 'warn'
            }

            It 'leaves rbac and policies by design in the isolated-twin profile, with the same controls in the sets' {
                $score = Get-TwinDriftScore -Source $script:FullSource -Twin $script:FullTwin -Plan $script:BasePlan -ProfileId isolated-twin
                (Get-StateLine -Score $score)[4..5] | Should -Be @('rbac|not-applicable|by-design', 'policies|not-applicable|by-design')
                $score.Score.ratioPercent | Should -Be 0
            }

            It 'equals the committed golden results: <Golden>' -ForEach @(
                @{ Golden = 'full-weighted-warn.json'; Cut = $false }
                @{ Golden = 'full-partial-policies-cut.json'; Cut = $true }
            ) {
                if ($Cut) { $score = Get-TwinDriftScore -Source $script:RoleOnlySource -Twin $script:RoleOnlyTwin -Plan $script:BasePlan -ProfileId full -Unknown @{ policies = 'max-items' } }
                else { $score = Get-TwinDriftScore -Source $script:FullSource -Twin $script:FullTwin -Plan $script:BasePlan -ProfileId full -Basis weighted }
                Get-ScoreText -Score $score | Should -BeExactly (Get-GoldenText -Name $Golden)
            }

            It 'compares the compliance state of a policy state that both sides hold: the same state in another case is no drift, another state is one changed control with the field complianceState' {
                $pair = {
                    param([string]$State, [string]$Group)
                    $row = [pscustomobject]@{ name = 'res-1'; type = 'microsoft.policyinsights/policystates'; properties = [pscustomobject]@{ policyAssignmentName = 'res-2'; policyDefinitionName = 'res-3'; complianceState = $State } }
                    Join-Set -Set $script:EmptySet -Control @((ConvertTo-ControlSet -Row @($row) -Group $Group -Table 'policyresources').Control)
                }
                $source = & $pair 'NonCompliant' 'rg-1'
                $lower = Get-TwinDriftScore -Source $source -Twin (& $pair 'noncompliant' 'rg-2') -Plan $script:BasePlan -ProfileId full
                (Get-CategoryOf -Drift $lower -Id 'policies').controls.total | Should -Be 1
                (Get-CategoryOf -Drift $lower -Id 'policies').controls.changed | Should -Be 0
                $other = Get-TwinDriftScore -Source $source -Twin (& $pair 'Compliant' 'rg-2') -Plan $script:BasePlan -ProfileId full
                Get-ChangeLine -Drift $other -Id 'policies' | Should -Be @('policies/policyState/res-2|res-3|changed|complianceState')
                (Get-CategoryOf -Drift $other -Id 'policies').controls.total | Should -Be 1
            }

            It 'scores a cut policy read as a lower bound of 1 in 12, and 1250 / 45 = 27.7778' {
                $score = Get-TwinDriftScore -Source $script:RoleOnlySource -Twin $script:RoleOnlyTwin -Plan $script:BasePlan -ProfileId full -Unknown @{ policies = 'max-items' }
                $score.Score.ratioPercent | Should -Be 8.3333
                $score.Score.weightedPercent | Should -Be 27.7778
                $score.Score.lowerBound | Should -BeTrue
            }
        }
    }
}
