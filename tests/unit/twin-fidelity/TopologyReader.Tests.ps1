#Requires -Version 7.4
#Requires -Modules Pester

# The topology reader: the SourceTopology schema, the fixtures under tests/twin-fidelity/fixtures/topology, and the reader (TopologyReader.psm1, its stage module entrypoint and its descriptor).
#
# The schema is the contract that the twin builder and the drift engine read. It is tested from outside: the member table below is written here a second time on purpose (from the design of the reader,
# not from the schema), so a member that the schema loses or gains is found; every defect of every document is one change to the expected topology (a JsonNode edit, so that no
# date or number is converted on the way); a verdict is the boolean of Test-Json (a violation of "not" has no message on any version). A schema test that fails only under load and
# passes alone is the machine (JsonSchema.Net has a 5 second regular expression timeout); run it alone before you change anything.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The fakes and the handlers take the arguments of the command that they stand for, and use some of them')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'New-* here build test data and change no state')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Get-FixtureRows returns the rows of every kind')]
param()

BeforeDiscovery {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $fixtureDir = Join-Path $repoRoot 'tests' 'twin-fidelity' 'fixtures' 'topology'

    # What the schema says of each object, written from the design of the reader, not from the schema file. The path is where such an object sits in the expected topology.
    $script:ObjectTable = @(
        @{ Def = 'root'; Path = @(); Required = @('schemaVersion', 'capturedAtUtc', 'source', 'networks', 'securityGroups', 'routeTables', 'privateEndpoints', 'privateDnsZones', 'identities', 'nics', 'compute', 'limits') }
        @{ Def = 'source'; Path = @('source'); Required = @('resourceGroup', 'region') }
        @{ Def = 'limits'; Path = @('limits'); Required = @('maxItems', 'truncated') }
        @{ Def = 'network'; Path = @('networks', 0); Required = @('id', 'name', 'addressSpaces', 'dnsServers', 'subnets', 'peeringCount') }
        @{ Def = 'subnet'; Path = @('networks', 0, 'subnets', 0); Required = @('name', 'prefixes', 'delegations', 'serviceEndpoints', 'defaultOutboundAccess', 'nsgRef', 'routeTableRef', 'platform') }
        @{ Def = 'securityGroup'; Path = @('securityGroups', 0); Required = @('id', 'name', 'rules') }
        @{ Def = 'rule'; Path = @('securityGroups', 0, 'rules', 0); Required = @('name', 'priority', 'direction', 'access', 'protocol', 'sourcePorts', 'destinationPorts', 'sources', 'destinations') }
        @{ Def = 'routeTable'; Path = @('routeTables', 0); Required = @('id', 'name', 'routes') }
        @{ Def = 'route'; Path = @('routeTables', 0, 'routes', 0); Required = @('name', 'prefix', 'nextHopType', 'nextHopIp') }
        @{ Def = 'privateEndpoint'; Path = @('privateEndpoints', 0); Required = @('id', 'name', 'subnetRef', 'targetType', 'groupIds') }
        @{ Def = 'privateDnsZone'; Path = @('privateDnsZones', 0); Required = @('name', 'linkedNetworkRefs') }
        @{ Def = 'identity'; Path = @('identities', 0); Required = @('id', 'name', 'kind') }
        @{ Def = 'nic'; Path = @('nics', 0); Required = @('id', 'name', 'subnetRef', 'hasPublicAddress', 'vmRef') }
        @{ Def = 'vm'; Path = @('compute', 0); Required = @('id', 'name', 'osFamily', 'size', 'securityType', 'zones') }
    )
    $script:ObjectCase = @($script:ObjectTable | ForEach-Object { @{ Def = $_.Def; Path = $_.Path; Required = $_.Required } })
    $script:RequiredCase = @(foreach ($object in $script:ObjectTable) { foreach ($member in $object.Required) { @{ Def = $object.Def; Path = $object.Path; Member = $member } } })

    # The member names that a secret can have, in three spellings each: whole, upper case and inside a longer name.
    $word = @('password', 'secret', 'token', 'connectionstring', 'accountkey', 'sastoken')
    $secretName = @(foreach ($item in $word) {
            $item
            $item.ToUpperInvariant()
            'my' + $item.Substring(0, 1).ToUpperInvariant() + $item.Substring(1) + 'Value'
        })
    $script:SecretCase = @(foreach ($object in $script:ObjectTable) { foreach ($name in $secretName) { @{ Def = $object.Def; Path = $object.Path; Name = $name } } })
    $script:InnocentCase = @($script:ObjectTable | ForEach-Object { @{ Def = $_.Def; Path = $_.Path } })

    # The smallest valid item of each kind, for the cap of 2000 items.
    $base = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.'
    $script:CapCase = @(
        @{ Kind = 'networks'; Item = '{"id":"' + $base + 'Network/virtualNetworks/vnet-1","name":"vnet-1","addressSpaces":[],"dnsServers":[],"subnets":[],"peeringCount":0}' }
        @{ Kind = 'securityGroups'; Item = '{"id":"' + $base + 'Network/networkSecurityGroups/nsg-1","name":"nsg-1","rules":[]}' }
        @{ Kind = 'routeTables'; Item = '{"id":"' + $base + 'Network/routeTables/rt-1","name":"rt-1","routes":[]}' }
        @{ Kind = 'privateEndpoints'; Item = '{"id":"' + $base + 'Network/privateEndpoints/pe-1","name":"pe-1","subnetRef":null,"targetType":null,"groupIds":[]}' }
        @{ Kind = 'privateDnsZones'; Item = '{"name":"zone-1","linkedNetworkRefs":[]}' }
        @{ Kind = 'identities'; Item = '{"id":"' + $base + 'ManagedIdentity/userAssignedIdentities/id-1","name":"id-1","kind":"userAssigned"}' }
        @{ Kind = 'nics'; Item = '{"id":"' + $base + 'Network/networkInterfaces/nic-1","name":"nic-1","subnetRef":null,"hasPublicAddress":false,"vmRef":null}' }
        @{ Kind = 'compute'; Item = '{"id":"' + $base + 'Compute/virtualMachines/vm-1","name":"vm-1","osFamily":"linux","size":"Standard_D4s_v5","securityType":null,"zones":[]}' }
    )

    $script:InvalidFile = @(Get-ChildItem -LiteralPath (Join-Path $fixtureDir 'invalid') -Filter '*.json' -File | Sort-Object -Property Name | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })
    $script:FixtureFile = @(Get-ChildItem -LiteralPath $fixtureDir -Filter '*.json' -File -Recurse | Sort-Object -Property FullName | ForEach-Object { @{ Name = [System.IO.Path]::GetRelativePath($fixtureDir, $_.FullName).Replace('\', '/'); Path = $_.FullName } })
    # Each row fixture with the committed observed answer that it claims to take its shape from.
    $script:ObservedShape = @(
        @{ Name = 'group.json'; Observed = 'resource-group.json' }
        @{ Name = 'private-dns-zones.json'; Observed = 'private-dns-zones.json' }
        @{ Name = 'identities.json'; Observed = 'identities.json' }
    )
    $script:RowFile = @('group.json', 'networks.json', 'security-groups.json', 'route-tables.json', 'unknown-next-hop.json', 'private-endpoints.json', 'private-dns-zones.json', 'identities.json', 'network-interfaces.json', 'compute.json') | ForEach-Object { @{ Name = $_ } }
    # The data of several tests below holds the literal $null, and the guard of tests/unit/meta reads a $null in -ForEach data as a variable that only run-phase
    # blocks assign (the tests assign $null = ... to drop an output). This discovery-time assignment is what tells it that $null is not a BeforeAll variable.
    $null = $script:RowFile.Count
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    # Recorded before anything is loaded: AfterAll removes the repository modules that this file added and no module that was loaded before it.
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:RepoRoot 'tests' 'twin-fidelity' '_common.ps1')

    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'topology'
    $script:ObservedDir = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'api' 'topology'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'source-topology.schema.json'
    $script:SchemaText = [System.IO.File]::ReadAllText($script:SchemaPath)
    $script:ExpectedText = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'expected-topology.json'))

    function Get-Verdict {
        # The boolean of Test-Json, which is the only reliable verdict: a violation of "not" gives false and no message.
        param([Parameter(Mandatory)][string]$Json, [string]$SchemaText = $script:SchemaText)
        [bool]($Json | Test-Json -Schema $SchemaText -ErrorAction SilentlyContinue)
    }

    function Get-Node {
        param([Parameter(Mandatory)][System.Text.Json.Nodes.JsonNode]$Root, [AllowEmptyCollection()][object[]]$Path = @())
        $node = $Root
        foreach ($segment in $Path) {
            # A plain assignment in each branch: an if used as an expression would unroll a JsonArray into its items.
            if ($segment -is [int]) { $node = $node[[int]$segment] } else { $node = $node[[string]$segment] }
        }
        # A JsonObject or a JsonArray that leaves a function is unrolled into its pairs or items, so it leaves with a comma.
        , $node
    }

    # One change to a document: set a member to the JSON text Json, or remove it. Returns the text of the changed document.
    function Edit-Document {
        param(
            [Parameter(Mandatory)][string]$Text,
            [Parameter(Mandatory)][object[]]$Path,
            [string]$Json,
            [switch]$Remove
        )
        $root = [System.Text.Json.Nodes.JsonNode]::Parse($Text)
        $parentPath = @(if ($Path.Count -gt 1) { $Path[0..($Path.Count - 2)] })
        $parent = Get-Node -Root $root -Path $parentPath
        $last = $Path[$Path.Count - 1]
        if ($Remove) { $null = $parent.AsObject().Remove([string]$last) }
        else {
            $value = [System.Text.Json.Nodes.JsonNode]::Parse($Json)
            if ($last -is [int]) { $parent[[int]$last] = $value } else { $parent[[string]$last] = $value }
        }
        $root.ToJsonString()
    }

    # The schema with every additionalProperties false taken out, so that only propertyNames is left to say that a member is refused.
    function Get-OpenSchemaText {
        $root = [System.Text.Json.Nodes.JsonNode]::Parse($script:SchemaText)
        $walk = $null
        $walk = {
            param($Node)
            if ($Node -is [System.Text.Json.Nodes.JsonObject]) {
                $null = $Node.Remove('additionalProperties')
                $key = [System.Collections.Generic.List[string]]::new()
                foreach ($pair in $Node) { $key.Add($pair.Key) }
                foreach ($name in $key) { & $walk $Node[$name] }
            }
            elseif ($Node -is [System.Text.Json.Nodes.JsonArray]) { foreach ($item in $Node) { & $walk $item } }
        }
        & $walk $root
        $root.ToJsonString()
    }
}

AfterAll {
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'source-topology.schema.json: the identity of the schema' {
    It 'declares $id as the raw URL of its own repository path and the draft 2020-12' {
        $schema = ConvertFrom-Json -InputObject $script:SchemaText -Depth 50
        $schema.'$id' | Should -BeExactly 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/scripts/dr-pipeline/schema/source-topology.schema.json'
        $schema.'$schema' | Should -BeExactly 'https://json-schema.org/draft/2020-12/schema'
    }

    It 'is self-contained: every $ref points inside the file and the only URLs are the draft and the $id' {
        $refs = @([regex]::Matches($script:SchemaText, '"\$ref"\s*:\s*"([^"]*)"') | ForEach-Object { $_.Groups[1].Value })
        $refs.Count | Should -BeGreaterThan 20
        foreach ($ref in $refs) { $ref | Should -Match '\A#/\$defs/[A-Za-z]+\z' }
        $url = @([regex]::Matches($script:SchemaText, 'https?://[^"\s]+') | ForEach-Object { $_.Value } | Sort-Object -Unique)
        $url | Should -Be @('https://json-schema.org/draft/2020-12/schema', 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/scripts/dr-pipeline/schema/source-topology.schema.json')
    }

    It 'refuses the empty object and a list, so a schema that accepts everything cannot pass' {
        Get-Verdict -Json '{}' | Should -BeFalse
        Get-Verdict -Json '[]' | Should -BeFalse
        Get-Verdict -Json 'null' | Should -BeFalse
    }

    It 'accepts the expected topology' {
        Get-Verdict -Json $script:ExpectedText | Should -BeTrue
    }

    It 'holds exactly the members of the table in <Def>: required and properties are the same list' -ForEach $script:ObjectCase {
        $schema = ConvertFrom-Json -InputObject $script:SchemaText -Depth 50
        # The root, and the two objects that sit inline under its properties; every other object is a definition.
        if ($Def -ceq 'root') { $node = $schema }
        elseif ($Def -ceq 'source' -or $Def -ceq 'limits') { $node = $schema.properties.PSObject.Properties[$Def].Value }
        else { $node = $schema.'$defs'.PSObject.Properties[$Def].Value }
        $required = @($node.required | Sort-Object -CaseSensitive)
        $property = @($node.properties.PSObject.Properties.Name | Sort-Object -CaseSensitive)
        $required | Should -Be @($Required | Sort-Object -CaseSensitive)
        $property | Should -Be @($Required | Sort-Object -CaseSensitive)
    }

    It 'closes every object that has properties and gives it the propertyNames rule' {
        $schema = ConvertFrom-Json -InputObject $script:SchemaText -Depth 50
        $found = [System.Collections.Generic.List[string]]::new()
        $walk = $null
        $walk = {
            param($Node, [string]$Place)
            if ($Node -is [System.Management.Automation.PSCustomObject]) {
                if ($null -ne $Node.PSObject.Properties['properties']) {
                    $closed = $null -ne $Node.PSObject.Properties['additionalProperties'] -and $Node.additionalProperties -is [bool] -and -not $Node.additionalProperties
                    $named = $null -ne $Node.PSObject.Properties['propertyNames'] -and $Node.propertyNames.'$ref' -ceq '#/$defs/memberName'
                    $found.Add("${Place}|$closed|$named")
                }
                foreach ($member in $Node.PSObject.Properties) { & $walk $member.Value "$Place/$($member.Name)" }
            }
            elseif ($Node -is [System.Array]) { $index = 0; foreach ($item in $Node) { & $walk $item "$Place[$index]"; $index++ } }
        }
        & $walk $schema ''
        $found.Count | Should -Be 14
        @($found | Where-Object { $_ -cnotmatch '\|True\|True\z' }) | Should -BeNullOrEmpty
    }
}

Describe 'source-topology.schema.json: every required member is required, and every defect of a value is refused' {
    It 'refuses a <Def> without its member <Member>' -ForEach $script:RequiredCase {
        Get-Verdict -Json (Edit-Document -Text $script:ExpectedText -Path @($Path + $Member) -Remove) | Should -BeFalse
    }

    It 'refuses <Name>' -ForEach @(
        @{ Name = 'a schemaVersion of 2'; Path = @('schemaVersion'); Json = '2' }
        @{ Name = 'a schemaVersion as text'; Path = @('schemaVersion'); Json = '"1"' }
        @{ Name = 'a schemaVersion of 1.5'; Path = @('schemaVersion'); Json = '1.5' }
        @{ Name = 'a capture time without the letter Z'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:00:00"' }
        @{ Name = 'a capture time with an offset'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:00:00+00:00"' }
        @{ Name = 'a capture time with a dot and no digit'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:00:00.Z"' }
        @{ Name = 'a capture time with eight fraction digits'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:00:00.12345678Z"' }
        @{ Name = 'a capture time with a line feed at the end'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:00:00Z\n"' }
        @{ Name = 'a capture time that is a number'; Path = @('capturedAtUtc'); Json = '20261103' }
        @{ Name = 'a region in capitals'; Path = @('source', 'region'); Json = '"WestUS"' }
        @{ Name = 'a region of two letters'; Path = @('source', 'region'); Json = '"we"' }
        @{ Name = 'a region with a line feed at the end'; Path = @('source', 'region'); Json = '"westus\n"' }
        @{ Name = 'a group name that ends in a period'; Path = @('source', 'resourceGroup'); Json = '"rg-1."' }
        @{ Name = 'an empty group name'; Path = @('source', 'resourceGroup'); Json = '""' }
        @{ Name = 'a group name of 91 characters'; Path = @('source', 'resourceGroup'); Json = ('"' + ('a' * 91) + '"') }
        @{ Name = 'a group name with a line feed at the end'; Path = @('source', 'resourceGroup'); Json = '"rg-1\n"' }
        @{ Name = 'a group name with a letter of another script'; Path = @('source', 'resourceGroup'); Json = '"rg-\u00e9"' }
        @{ Name = 'a group name with a quote'; Path = @('source', 'resourceGroup'); Json = '"rg-1\u0027"' }
        @{ Name = 'a network id that is a bare name'; Path = @('networks', 0, 'id'); Json = '"vnet-1"' }
        @{ Name = 'a network id with a line feed at the end'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-1\n"' }
        @{ Name = 'a network id with a subscription that is neither a GUID nor the placeholder'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/abc/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-1"' }
        @{ Name = 'a network id that stops after the provider'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network"' }
        @{ Name = 'a network id with a space in a name'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet 1"' }
        @{ Name = 'a negative peering count'; Path = @('networks', 0, 'peeringCount'); Json = '-1' }
        @{ Name = 'a peering count of 1.5'; Path = @('networks', 0, 'peeringCount'); Json = '1.5' }
        @{ Name = 'a peering count as text'; Path = @('networks', 0, 'peeringCount'); Json = '"1"' }
        @{ Name = 'an address space that is a text and not a list'; Path = @('networks', 0, 'addressSpaces'); Json = '"192.0.2.0/24"' }
        @{ Name = 'an empty address prefix'; Path = @('networks', 0, 'addressSpaces', 0); Json = '""' }
        @{ Name = 'a platform flag as text'; Path = @('networks', 0, 'subnets', 0, 'platform'); Json = '"false"' }
        @{ Name = 'a default outbound access as text'; Path = @('networks', 0, 'subnets', 0, 'defaultOutboundAccess'); Json = '"no"' }
        @{ Name = 'a security group link that is a bare name'; Path = @('networks', 0, 'subnets', 0, 'nsgRef'); Json = '"nsg-1"' }
        @{ Name = 'a route table link that is a bare name'; Path = @('networks', 0, 'subnets', 0, 'routeTableRef'); Json = '"rt-1"' }
        @{ Name = 'a delegation that is an object'; Path = @('networks', 0, 'subnets', 0, 'delegations', 0); Json = '{}' }
        @{ Name = 'a priority as text'; Path = @('securityGroups', 0, 'rules', 0, 'priority'); Json = '"100"' }
        @{ Name = 'a priority of 0'; Path = @('securityGroups', 0, 'rules', 0, 'priority'); Json = '0' }
        @{ Name = 'a priority of 65536'; Path = @('securityGroups', 0, 'rules', 0, 'priority'); Json = '65536' }
        @{ Name = 'a priority of 100.5'; Path = @('securityGroups', 0, 'rules', 0, 'priority'); Json = '100.5' }
        @{ Name = 'a direction that is not Inbound or Outbound'; Path = @('securityGroups', 0, 'rules', 0, 'direction'); Json = '"Sideways"' }
        @{ Name = 'a direction in lower case'; Path = @('securityGroups', 0, 'rules', 0, 'direction'); Json = '"inbound"' }
        @{ Name = 'an access that is not Allow or Deny'; Path = @('securityGroups', 0, 'rules', 0, 'access'); Json = '"Maybe"' }
        @{ Name = 'an empty protocol'; Path = @('securityGroups', 0, 'rules', 0, 'protocol'); Json = '""' }
        @{ Name = 'a source list that is a text'; Path = @('securityGroups', 0, 'rules', 0, 'sources'); Json = '"*"' }
        @{ Name = 'an empty next-hop type'; Path = @('routeTables', 0, 'routes', 0, 'nextHopType'); Json = '""' }
        @{ Name = 'a next-hop type that is null'; Path = @('routeTables', 0, 'routes', 0, 'nextHopType'); Json = 'null' }
        @{ Name = 'a next-hop address that is a number'; Path = @('routeTables', 0, 'routes', 0, 'nextHopIp'); Json = '5' }
        @{ Name = 'a route prefix that is null'; Path = @('routeTables', 0, 'routes', 0, 'prefix'); Json = 'null' }
        @{ Name = 'a target type with no slash'; Path = @('privateEndpoints', 0, 'targetType'); Json = '"storage"' }
        @{ Name = 'a target type that is a resource id'; Path = @('privateEndpoints', 0, 'targetType'); Json = '"/subscriptions/<subscription-id>/resourceGroups/rg-2/providers/Microsoft.Storage/storageAccounts/res-1"' }
        @{ Name = 'a group id that is a number'; Path = @('privateEndpoints', 0, 'groupIds', 0); Json = '7' }
        @{ Name = 'a private endpoint subnet link that is a bare name'; Path = @('privateEndpoints', 0, 'subnetRef'); Json = '"subnet-1"' }
        @{ Name = 'a linked network that is a bare name'; Path = @('privateDnsZones', 0, 'linkedNetworkRefs', 0); Json = '"vnet-1"' }
        @{ Name = 'a linked network that is null'; Path = @('privateDnsZones', 0, 'linkedNetworkRefs', 0); Json = 'null' }
        @{ Name = 'an identity kind other than userAssigned'; Path = @('identities', 0, 'kind'); Json = '"systemAssigned"' }
        @{ Name = 'an identity kind in lower case'; Path = @('identities', 0, 'kind'); Json = '"userassigned"' }
        @{ Name = 'a public address flag as text'; Path = @('nics', 0, 'hasPublicAddress'); Json = '"false"' }
        @{ Name = 'a public address flag that is null'; Path = @('nics', 0, 'hasPublicAddress'); Json = 'null' }
        @{ Name = 'a virtual machine link that is a bare name'; Path = @('nics', 0, 'vmRef'); Json = '"vm-1"' }
        @{ Name = 'an OS family other than linux or windows'; Path = @('compute', 0, 'osFamily'); Json = '"bsd"' }
        @{ Name = 'an OS family with a capital'; Path = @('compute', 0, 'osFamily'); Json = '"Linux"' }
        @{ Name = 'an OS family that is null'; Path = @('compute', 0, 'osFamily'); Json = 'null' }
        @{ Name = 'an empty size'; Path = @('compute', 0, 'size'); Json = '""' }
        @{ Name = 'zones that are a text'; Path = @('compute', 1, 'zones'); Json = '"1"' }
        @{ Name = 'a zone that is a number'; Path = @('compute', 1, 'zones', 0); Json = '1' }
        @{ Name = 'a cap of 0'; Path = @('limits', 'maxItems'); Json = '0' }
        @{ Name = 'a cap of 2001'; Path = @('limits', 'maxItems'); Json = '2001' }
        @{ Name = 'a cap of 500.5'; Path = @('limits', 'maxItems'); Json = '500.5' }
        @{ Name = 'a cap as text'; Path = @('limits', 'maxItems'); Json = '"500"' }
        @{ Name = 'a truncated kind that does not exist'; Path = @('limits', 'truncated'); Json = '["disks"]' }
        @{ Name = 'a truncated kind in lower case'; Path = @('limits', 'truncated'); Json = '["networks", "privatednszones"]' }
        @{ Name = 'a truncated kind twice'; Path = @('limits', 'truncated'); Json = '["networks", "networks"]' }
        @{ Name = 'a capture time with a full-width digit'; Path = @('capturedAtUtc'); Json = '"\uff12026-11-03T10:00:00Z"' }
        @{ Name = 'a capture time with a lower-case t'; Path = @('capturedAtUtc'); Json = '"2026-11-03t10:00:00Z"' }
        @{ Name = 'a capture time with a lower-case z'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:00:00z"' }
        @{ Name = 'a capture time with a space for the T'; Path = @('capturedAtUtc'); Json = '"2026-11-03 10:00:00Z"' }
        @{ Name = 'a capture time that is a date only'; Path = @('capturedAtUtc'); Json = '"2026-11-03"' }
        @{ Name = 'a region with a capital inside'; Path = @('source', 'region'); Json = '"westUs"' }
        @{ Name = 'a region that starts with a digit'; Path = @('source', 'region'); Json = '"1westus"' }
        @{ Name = 'a region with a hyphen'; Path = @('source', 'region'); Json = '"west-us"' }
        @{ Name = 'a region with a letter of another script inside'; Path = @('source', 'region'); Json = '"w\u00e9stus"' }
        @{ Name = 'a region of 31 characters'; Path = @('source', 'region'); Json = ('"a' + ('b' * 30) + '"') }
        @{ Name = 'a group name with a quote inside'; Path = @('source', 'resourceGroup'); Json = '"r\u0027g-1"' }
        @{ Name = 'a group name with a quote at the start'; Path = @('source', 'resourceGroup'); Json = '"\u0027rg-1"' }
        @{ Name = 'a group name with a letter of another script inside'; Path = @('source', 'resourceGroup'); Json = '"r\u00e9g-1"' }
        @{ Name = 'a group name with a dotless i inside'; Path = @('source', 'resourceGroup'); Json = '"r\u0131g-1"' }
        @{ Name = 'a group name with the Kelvin sign inside'; Path = @('source', 'resourceGroup'); Json = '"r\u212Ag-1"' }
        @{ Name = 'a group name with a full-width digit inside'; Path = @('source', 'resourceGroup'); Json = '"rg-\uff11-1"' }
        @{ Name = 'a group name with a space inside'; Path = @('source', 'resourceGroup'); Json = '"rg 1"' }
        @{ Name = 'a group name with a line feed inside'; Path = @('source', 'resourceGroup'); Json = '"rg\n1"' }
        @{ Name = 'a network id with a letter of another script in the name'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-\u00e91"' }
        @{ Name = 'a network id with a quote in the name'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet\u00271"' }
        @{ Name = 'a network id with a letter of another script in the group'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/<subscription-id>/resourceGroups/r\u00e9g-1/providers/Microsoft.Network/virtualNetworks/vnet-1"' }
        @{ Name = 'a network id with an empty group'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/<subscription-id>/resourceGroups//providers/Microsoft.Network/virtualNetworks/vnet-1"' }
        @{ Name = 'a network id with a quote in the group'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/<subscription-id>/resourceGroups/rg\u00271/providers/Microsoft.Network/virtualNetworks/vnet-1"' }
        @{ Name = 'a network id with a quote in the namespace of the provider'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft\u0027Network/virtualNetworks/vnet-1"' }
        @{ Name = 'a network id with a quote in the type'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtual\u0027Networks/vnet-1"' }
        @{ Name = 'a network id with a space in the type'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtual Networks/vnet-1"' }
        @{ Name = 'a network id with a type and no name'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks"' }
        @{ Name = 'a network id with a subscription that is not hexadecimal'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/0000000g-0000-0000-0000-000000000000/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-1"' }
        @{ Name = 'a network id of 1025 characters'; Path = @('networks', 0, 'id'); Json = ('"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/' + ('a' * 928) + '"') }
        @{ Name = 'a network name of 257 characters'; Path = @('networks', 0, 'name'); Json = ('"' + ('n' * 257) + '"') }
        @{ Name = 'an empty network name'; Path = @('networks', 0, 'name'); Json = '""' }
        @{ Name = 'an address prefix of 129 characters'; Path = @('networks', 0, 'addressSpaces', 0); Json = ('"' + ('1' * 129) + '"') }
        @{ Name = 'a protocol of 17 characters'; Path = @('securityGroups', 0, 'rules', 0, 'protocol'); Json = ('"' + ('p' * 17) + '"') }
        @{ Name = 'a next-hop type of 65 characters'; Path = @('routeTables', 0, 'routes', 0, 'nextHopType'); Json = ('"' + ('t' * 65) + '"') }
        @{ Name = 'a next-hop address of 65 characters'; Path = @('routeTables', 0, 'routes', 0, 'nextHopIp'); Json = ('"' + ('1' * 65) + '"') }
        @{ Name = 'a size of 65 characters'; Path = @('compute', 0, 'size'); Json = ('"' + ('s' * 65) + '"') }
        @{ Name = 'a security type of 33 characters'; Path = @('compute', 1, 'securityType'); Json = ('"' + ('s' * 33) + '"') }
        @{ Name = 'a zone of 9 characters'; Path = @('compute', 1, 'zones', 0); Json = '"123456789"' }
        @{ Name = 'an empty zone'; Path = @('compute', 1, 'zones', 0); Json = '""' }
        @{ Name = 'a target type with a space'; Path = @('privateEndpoints', 0, 'targetType'); Json = '"Microsoft.Storage/storage Accounts"' }
        @{ Name = 'a target type with a line feed at the end'; Path = @('privateEndpoints', 0, 'targetType'); Json = '"Microsoft.Storage/storageAccounts\n"' }
        @{ Name = 'a target type with a letter of another script inside'; Path = @('privateEndpoints', 0, 'targetType'); Json = '"Microsoft.Stor\u00e9ge/storageAccounts"' }
        @{ Name = 'a target type with a space in the namespace'; Path = @('privateEndpoints', 0, 'targetType'); Json = '"Micro soft.Storage/storageAccounts"' }
        @{ Name = 'a target type with a quote in the namespace'; Path = @('privateEndpoints', 0, 'targetType'); Json = '"Microsoft\u0027.Storage/storageAccounts"' }
        @{ Name = 'a target type with a letter of another script in the type'; Path = @('privateEndpoints', 0, 'targetType'); Json = '"Microsoft.Storage/storag\u00e9Accounts"' }
        @{ Name = 'a target type with a quote in the type'; Path = @('privateEndpoints', 0, 'targetType'); Json = '"Microsoft.Storage/storage\u0027Accounts"' }
        @{ Name = 'a capture time with a letter in the year'; Path = @('capturedAtUtc'); Json = '"2O26-11-03T10:00:00Z"' }
        @{ Name = 'a capture time with a letter in the month'; Path = @('capturedAtUtc'); Json = '"2026-1O-03T10:00:00Z"' }
        @{ Name = 'a capture time with a letter in the day'; Path = @('capturedAtUtc'); Json = '"2026-11-O3T10:00:00Z"' }
        @{ Name = 'a capture time with a letter in the hour'; Path = @('capturedAtUtc'); Json = '"2026-11-03T1O:00:00Z"' }
        @{ Name = 'a capture time with a letter in the minute'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:O0:00Z"' }
        @{ Name = 'a capture time with a letter in the second'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:00:0OZ"' }
        @{ Name = 'a capture time with a letter in the fraction'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:00:00.1xZ"' }
        @{ Name = 'a capture time with a capital letter in the fraction'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:00:00.1XZ"' }
        @{ Name = 'a capture time with a lower-case letter in the year'; Path = @('capturedAtUtc'); Json = '"2o26-11-03T10:00:00Z"' }
        @{ Name = 'a capture time with a lower-case letter in the month'; Path = @('capturedAtUtc'); Json = '"2026-1o-03T10:00:00Z"' }
        @{ Name = 'a capture time with a lower-case letter in the day'; Path = @('capturedAtUtc'); Json = '"2026-11-o3T10:00:00Z"' }
        @{ Name = 'a capture time with a lower-case letter in the hour'; Path = @('capturedAtUtc'); Json = '"2026-11-03T1o:00:00Z"' }
        @{ Name = 'a capture time with a lower-case letter in the minute'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:o0:00Z"' }
        @{ Name = 'a capture time with a lower-case letter in the second'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:00:0oZ"' }
    ) {
        Get-Verdict -Json (Edit-Document -Text $script:ExpectedText -Path $Path -Json $Json) | Should -BeFalse
    }

    It 'accepts 2000 items of <Kind> and refuses 2001' -ForEach $script:CapCase {
        $base = Edit-Document -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'invalid' 'missing-schema-version.json'))) -Path @('schemaVersion') -Json '1'
        Get-Verdict -Json $base | Should -BeTrue
        Get-Verdict -Json (Edit-Document -Text $base -Path @($Kind) -Json ('[' + ((1..2000 | ForEach-Object { $Item }) -join ',') + ']')) | Should -BeTrue
        Get-Verdict -Json (Edit-Document -Text $base -Path @($Kind) -Json ('[' + ((1..2001 | ForEach-Object { $Item }) -join ',') + ']')) | Should -BeFalse
    }

    It 'accepts <Name>' -ForEach @(
        @{ Name = 'a capture time with seven fraction digits'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:00:00.1234567Z"' }
        @{ Name = 'a region of three letters and a region of thirty characters'; Path = @('source', 'region'); Json = '"abc"' }
        @{ Name = 'a group name of 90 characters'; Path = @('source', 'resourceGroup'); Json = ('"' + ('a' * 90) + '"') }
        @{ Name = 'a group name with parentheses, periods, underscores and hyphens'; Path = @('source', 'resourceGroup'); Json = '"rg.(1)_a-b"' }
        @{ Name = 'a network id in a subscription with a GUID in capitals'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/00000000-0000-0000-0000-00000000000A/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-1"' }
        @{ Name = 'a network id in the case that Resource Graph sometimes writes'; Path = @('networks', 0, 'id'); Json = '"/subscriptions/<subscription-id>/resourcegroups/rg-1/providers/microsoft.network/virtualnetworks/vnet-1"' }
        @{ Name = 'a network with no peering'; Path = @('networks', 0, 'peeringCount'); Json = '0' }
        @{ Name = 'a subnet with no security group, no route table and no default outbound access'; Path = @('networks', 0, 'subnets', 1, 'defaultOutboundAccess'); Json = 'null' }
        @{ Name = 'a default outbound access of true'; Path = @('networks', 0, 'subnets', 0, 'defaultOutboundAccess'); Json = 'true' }
        @{ Name = 'a route with an empty next-hop address'; Path = @('routeTables', 0, 'routes', 4, 'nextHopIp'); Json = '""' }
        @{ Name = 'a route with a next-hop type outside the documented vocabulary'; Path = @('routeTables', 0, 'routes', 0, 'nextHopType'); Json = '"FutureNextHop"' }
        @{ Name = 'a private endpoint with no known target type and no subnet'; Path = @('privateEndpoints', 0, 'targetType'); Json = 'null' }
        @{ Name = 'a private endpoint with no subnet'; Path = @('privateEndpoints', 0, 'subnetRef'); Json = 'null' }
        @{ Name = 'a network interface with no virtual machine'; Path = @('nics', 0, 'vmRef'); Json = 'null' }
        @{ Name = 'a network interface with no subnet'; Path = @('nics', 0, 'subnetRef'); Json = 'null' }
        @{ Name = 'a confidential machine'; Path = @('compute', 1, 'securityType'); Json = '"ConfidentialVM"' }
        @{ Name = 'a cap of 1'; Path = @('limits', 'maxItems'); Json = '1' }
        @{ Name = 'a cap of 2000'; Path = @('limits', 'maxItems'); Json = '2000' }
        @{ Name = 'every kind truncated'; Path = @('limits', 'truncated'); Json = '["networks", "securityGroups", "routeTables", "privateEndpoints", "privateDnsZones", "identities", "nics", "compute"]' }
        @{ Name = 'a capture time with one fraction digit'; Path = @('capturedAtUtc'); Json = '"2026-11-03T10:00:00.1Z"' }
        @{ Name = 'a priority of 1'; Path = @('securityGroups', 0, 'rules', 0, 'priority'); Json = '1' }
        @{ Name = 'a priority of 65535'; Path = @('securityGroups', 0, 'rules', 0, 'priority'); Json = '65535' }
        @{ Name = 'a region of thirty characters'; Path = @('source', 'region'); Json = ('"a' + ('b' * 29) + '"') }
        @{ Name = 'a group name of one character'; Path = @('source', 'resourceGroup'); Json = '"a"' }
        @{ Name = 'a network id of 1024 characters'; Path = @('networks', 0, 'id'); Json = ('"/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/' + ('a' * 927) + '"') }
        @{ Name = 'a network name of 256 characters'; Path = @('networks', 0, 'name'); Json = ('"' + ('n' * 256) + '"') }
        @{ Name = 'an address prefix of 128 characters'; Path = @('networks', 0, 'addressSpaces', 0); Json = ('"' + ('1' * 128) + '"') }
        @{ Name = 'a protocol of 16 characters'; Path = @('securityGroups', 0, 'rules', 0, 'protocol'); Json = ('"' + ('p' * 16) + '"') }
        @{ Name = 'a next-hop type of 64 characters'; Path = @('routeTables', 0, 'routes', 0, 'nextHopType'); Json = ('"' + ('t' * 64) + '"') }
        @{ Name = 'a next-hop address of 64 characters'; Path = @('routeTables', 0, 'routes', 0, 'nextHopIp'); Json = ('"' + ('1' * 64) + '"') }
        @{ Name = 'a size of 64 characters'; Path = @('compute', 0, 'size'); Json = ('"' + ('s' * 64) + '"') }
        @{ Name = 'a security type of 32 characters'; Path = @('compute', 1, 'securityType'); Json = ('"' + ('s' * 32) + '"') }
        @{ Name = 'a zone of 8 characters'; Path = @('compute', 1, 'zones', 0); Json = '"12345678"' }
    ) {
        Get-Verdict -Json (Edit-Document -Text $script:ExpectedText -Path $Path -Json $Json) | Should -BeTrue
    }

    It 'refuses a member that the schema does not list in <Def>' -ForEach $script:InnocentCase {
        Get-Verdict -Json (Edit-Document -Text $script:ExpectedText -Path @($Path + 'extra') -Json '"x"') | Should -BeFalse
    }
}

Describe 'source-topology.schema.json: the propertyNames rule refuses a member that looks like a secret, with the closed shape taken out' {
    BeforeAll {
        $script:OpenSchema = Get-OpenSchemaText
    }

    It 'accepts an innocent unknown member in <Def> once the closed shape is out, which proves that the next tests read propertyNames alone' -ForEach $script:InnocentCase {
        Get-Verdict -SchemaText $script:OpenSchema -Json (Edit-Document -Text $script:ExpectedText -Path @($Path + 'extra') -Json '"x"') | Should -BeTrue
    }

    It 'refuses the member <Name> in <Def>' -ForEach $script:SecretCase {
        Get-Verdict -SchemaText $script:OpenSchema -Json (Edit-Document -Text $script:ExpectedText -Path @($Path + $Name) -Json '""') | Should -BeFalse
    }

    It 'refuses the member <Name> in <Def> with the full schema as well' -ForEach @(
        @{ Def = 'root'; Path = @(); Name = 'adminPassword' }
        @{ Def = 'subnet'; Path = @('networks', 0, 'subnets', 0); Name = 'sasToken' }
        @{ Def = 'rule'; Path = @('securityGroups', 0, 'rules', 0); Name = 'clientSecret' }
    ) {
        Get-Verdict -Json (Edit-Document -Text $script:ExpectedText -Path @($Path + $Name) -Json '""') | Should -BeFalse
    }

    It 'keeps every name that the schema itself uses: none of them looks like a secret' {
        $names = @([regex]::Matches($script:SchemaText, '"([A-Za-z][A-Za-z0-9]*)"\s*:') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        $names.Count | Should -BeGreaterThan 40
        foreach ($name in $names) { $name | Should -Not -Match '(?i)password|secret|token|connectionstring|accountkey|sastoken' }
    }
}

Describe 'the invalid fixtures of the topology' {
    It '<Name> is refused by the schema' -ForEach $script:InvalidFile {
        Get-Verdict -Json ([System.IO.File]::ReadAllText($Path)) | Should -BeFalse
    }

    It 'secret-shaped-property.json is refused for the secret-shaped member alone: without it the document is valid' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'invalid' 'secret-shaped-property.json'))
        Get-Verdict -Json $text | Should -BeFalse
        Get-Verdict -Json (Edit-Document -Text $text -Path @('adminPassword') -Remove) | Should -BeTrue
    }

    It 'unknown-property.json is refused for the unknown member alone: without it the document is valid' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'invalid' 'unknown-property.json'))
        Get-Verdict -Json (Edit-Document -Text $text -Path @('extra') -Remove) | Should -BeTrue
    }

    It 'missing-schema-version.json is refused for the missing member alone: with it the document is valid' {
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'invalid' 'missing-schema-version.json'))
        Get-Verdict -Json (Edit-Document -Text $text -Path @('schemaVersion') -Json '1') | Should -BeTrue
    }

    It 'holds the three fixtures that this file names, and nothing that carries a secret value' {
        $names = @(Get-ChildItem -LiteralPath (Join-Path $script:FixtureDir 'invalid') -Filter '*.json' -File | Sort-Object -Property Name | ForEach-Object { $_.Name })
        $names | Should -Be @('missing-schema-version.json', 'secret-shaped-property.json', 'unknown-property.json')
        $secret = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'invalid' 'secret-shaped-property.json'))) -Depth 10
        $secret.adminPassword | Should -BeExactly ''
    }
}

Describe 'the fixtures of the topology: redacted, honest about where their shape comes from' {
    It '<Name> passes the redaction check with the documentation addresses allowed' -ForEach $script:FixtureFile {
        { Assert-RedactedTopologyFixture -Text ([System.IO.File]::ReadAllText($Path)) -AllowDocumentationAddress } | Should -Not -Throw
    }

    It '<Name> holds no address outside the three documentation ranges' -ForEach $script:FixtureFile {
        $text = [System.IO.File]::ReadAllText($Path)
        $address = @([regex]::Matches($text, '(?<![0-9A-Za-z.])(?:[0-9]{1,3}\.){3}[0-9]{1,3}(?![0-9A-Za-z]|\.[0-9])') | ForEach-Object { $_.Value })
        foreach ($item in $address) { $item | Should -Match '\A(?:192\.0\.2|198\.51\.100|203\.0\.113)\.' }
    }

    It '<Name> ends with a line feed and holds no byte order mark' -ForEach $script:FixtureFile {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        $bytes[$bytes.Length - 1] | Should -Be 10
        ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
    }

    It '<Name> says where its shape comes from: the documentation, or an observed shape' -ForEach $script:RowFile {
        $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name))) -Depth 30
        $document.source | Should -BeIn @('documentation', 'observed-shape')
        @($document.rows).Count | Should -BeGreaterThan 0
        [string]$document.summary | Should -Not -BeNullOrEmpty
    }

    It '<Name> has no path that its recorded counterpart <Observed> lacks' -ForEach $script:ObservedShape {
        if (-not (Test-Path -LiteralPath (Join-Path $script:ObservedDir $Observed) -PathType Leaf)) {
            Set-ItResult -Skipped -Because 'the recorded answer of the live read is not part of this repository'
            return
        }
        $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name))) -Depth 30
        $document.source | Should -BeExactly 'observed-shape'
        $observed = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:ObservedDir $Observed))) -Depth 30
        $known = @($observed.propertyPaths)
        $known.Count | Should -BeGreaterThan 4
        $missing = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($row in @($document.rows)) { foreach ($path in @(Get-JsonKeyPath -Json $row)) { if ($path -cnotin $known) { [void]$missing.Add($path) } } }
        @($missing) | Should -BeNullOrEmpty
    }

    It '<Name> has no recorded counterpart, so it says documentation' -ForEach @(
        @{ Name = 'networks.json' }, @{ Name = 'security-groups.json' }, @{ Name = 'route-tables.json' }, @{ Name = 'unknown-next-hop.json' }, @{ Name = 'private-endpoints.json' }, @{ Name = 'network-interfaces.json' }, @{ Name = 'compute.json' }
    ) {
        $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name))) -Depth 30
        $document.source | Should -BeExactly 'documentation'
    }

    It 'marks as documentation every row fixture that holds a member that no recorded row shows' {
        if (-not (Test-Path -LiteralPath (Join-Path $script:ObservedDir 'virtual-networks.json') -PathType Leaf)) {
            Set-ItResult -Skipped -Because 'the recorded answer of the live read is not part of this repository'
            return
        }
        $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'networks.json'))) -Depth 30
        $document.source | Should -BeExactly 'documentation'
        $observed = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:ObservedDir 'virtual-networks.json'))) -Depth 30
        $path = [System.Collections.Generic.List[string]]::new()
        foreach ($row in @($document.rows)) { foreach ($item in @(Get-JsonKeyPath -Json $row)) { $path.Add($item) } }
        $unknown = @($path | Where-Object { $_ -cnotin @($observed.propertyPaths) })
        $unknown.Count | Should -BeGreaterThan 0
        $unknown | Should -Contain 'properties.dhcpOptions.dnsServers'
        $unknown | Should -Contain 'properties.subnets[].properties.serviceEndpoints[].service'
    }

    It 'has the throttled answer of Resource Graph as a documented fixture: status 429' {
        $throttled = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'arg-throttled.json'))) -Depth 10
        $throttled.source | Should -BeExactly 'documentation'
        $throttled.statusCode | Should -Be 429
        [string]$throttled.serviceErrorCode | Should -Not -BeNullOrEmpty
    }

    It 'uses the subscription placeholder in every id of a row fixture and of the expected topology, and holds no GUID' {
        foreach ($name in @('group.json', 'networks.json', 'security-groups.json', 'route-tables.json', 'unknown-next-hop.json', 'private-endpoints.json', 'private-dns-zones.json', 'identities.json', 'network-interfaces.json', 'compute.json', 'expected-topology.json')) {
            $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $name))
            $text | Should -Not -Match '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}'
            foreach ($match in [regex]::Matches($text, '/subscriptions/([^/"]+)/')) { $match.Groups[1].Value | Should -BeExactly '<subscription-id>' }
        }
    }
}

Describe 'TopologyReader.psm1: the mapper, the reader, the digest and the validator' {
    BeforeAll {
        $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
        $script:ModulePath = Join-Path $script:LibDir 'TopologyReader.psm1'
        $script:OutcomePath = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'api' 'outcome.json'
        # No -Force on any import: a Mock in the scope of a shared module is kept, and another file may hold the same modules.
        Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1')
        Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1')
        Import-Module (Join-Path $script:LibDir 'StageOrchestrator.psm1')
        Import-Module $script:ModulePath
        $script:Module = Get-Module -Name 'TopologyReader'
        # A real az must never run here: a call that no mock answers stops at this stand-in, which Mock needs in order to find the command.
        function global:az { $global:LASTEXITCODE = 99; throw 'az was called: the topology tests must not reach Azure' }

        $script:Captured = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc)
        $script:Subscription = '00000000-0000-0000-0000-000000000000'
        $script:GroupId = 'rg-1'

        function Read-FixtureRow {
            param([Parameter(Mandatory)][string]$Name)
            $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name))) -Depth 30
            , @($document.rows)
        }

        function Get-FixtureRows {
            @{
                group            = Read-FixtureRow -Name 'group.json'
                networks         = Read-FixtureRow -Name 'networks.json'
                securityGroups   = Read-FixtureRow -Name 'security-groups.json'
                routeTables      = Read-FixtureRow -Name 'route-tables.json'
                privateEndpoints = Read-FixtureRow -Name 'private-endpoints.json'
                privateDnsZones  = Read-FixtureRow -Name 'private-dns-zones.json'
                identities       = Read-FixtureRow -Name 'identities.json'
                nics             = Read-FixtureRow -Name 'network-interfaces.json'
                compute          = Read-FixtureRow -Name 'compute.json'
            }
        }

        function Get-Mapped {
            param([hashtable]$Rows = (Get-FixtureRows), [int]$MaxItems = 500, [string[]]$Truncated = @())
            ConvertTo-SourceTopology -Rows $Rows -CapturedAtUtc $script:Captured -MaxItems $MaxItems -Truncated $Truncated
        }

        # The text of a document as the mapper wrote it, parsed again as JSON text (no date is converted).
        function Get-DocumentText {
            param([Parameter(Mandatory)][object]$Topology)
            ConvertTo-Json -InputObject $Topology -Depth 20 -Compress
        }

        # The test's own canonical form: members sorted, no white space. Written here on purpose, and not the digest function's.
        function ConvertTo-Canon {
            param([AllowNull()][System.Text.Json.Nodes.JsonNode]$Node)
            if ($null -eq $Node) { return 'null' }
            if ($Node -is [System.Text.Json.Nodes.JsonObject]) {
                $pairs = @(foreach ($pair in $Node) { $pair })
                $text = @($pairs | Sort-Object -Property { $_.Key } -CaseSensitive | ForEach-Object { '"' + $_.Key + '":' + (ConvertTo-Canon -Node $_.Value) })
                return '{' + ($text -join ',') + '}'
            }
            if ($Node -is [System.Text.Json.Nodes.JsonArray]) {
                $text = @(foreach ($item in $Node) { ConvertTo-Canon -Node $item })
                return '[' + ($text -join ',') + ']'
            }
            $Node.ToJsonString()
        }

        function Get-Canon {
            param([Parameter(Mandatory)][string]$Json)
            ConvertTo-Canon -Node ([System.Text.Json.Nodes.JsonNode]::Parse($Json))
        }

        # A network row with one subnet of the given name, for the tests of one subnet.
        function New-NetworkRow {
            param([string]$Name = 'vnet-9', [object[]]$Subnet = @(), [hashtable]$Property = @{})
            $properties = [ordered]@{ addressSpace = [pscustomobject]@{ addressPrefixes = @('192.0.2.0/24') }; subnets = @($Subnet) }
            foreach ($key in $Property.Keys) { $properties[$key] = $Property[$key] }
            [pscustomobject]@{
                id         = "/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/$Name"
                name       = $Name
                type       = 'microsoft.network/virtualnetworks'
                location   = 'westus'
                properties = [pscustomobject]$properties
            }
        }

        function New-SubnetRow {
            param([string]$Name = 'subnet-9', [hashtable]$Property = @{ addressPrefix = '192.0.2.0/26' })
            [pscustomobject]@{ name = $Name; properties = [pscustomobject]$Property }
        }

        function Get-MappedSubnet {
            param([Parameter(Mandatory)][object]$Subnet)
            $rows = Get-FixtureRows
            $rows['networks'] = @(New-NetworkRow -Subnet @($Subnet))
            $topology = Get-Mapped -Rows $rows
            , @($topology.networks[0].subnets)
        }

        function Get-NestedObject {
            param([Parameter(Mandatory)][int]$Depth)
            $nested = @{}
            for ($level = 0; $level -lt $Depth; $level++) { $nested = @{ a = $nested } }
            $nested
        }

        function Get-Failure {
            param([Parameter(Mandatory)][scriptblock]$Script)
            try { $null = & $Script; $null }
            catch { $_ }
        }

        function New-ScanFailure {
            param([Parameter(Mandatory)][int]$Status, [string]$Code = 'RateLimiting')
            $exception = [ScanAzRestFailed]::new(1, $Status, $Code, [string[]]@(), "az rest POST failed: exit code 1, status $Status, service code $Code.")
            [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
        }

        function New-ReaderContext {
            param([string]$SourceCellRg = 'rg-1', [object]$Manifest = $null, [Nullable[datetime]]$DeadlineUtc = $null, [string]$ArtifactsDir = (Join-Path $TestDrive 'artifacts'))
            $base = "/subscriptions/$script:Subscription/resourceGroups/rg-twin/providers"
            $arguments = @{
                Stage          = 'deploy'
                RunId          = 'topo-001'
                SubscriptionId = $script:Subscription
                Region         = 'westus'
                SourceCellRg   = $SourceCellRg
                TwinRg         = 'rg-twin'
                CellType       = 'validation-twin'
                ArtifactsDir   = $ArtifactsDir
                Stage1Result   = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "$base/Microsoft.Network/virtualNetworks/vnet-twin" } } }
            }
            if ($null -ne $Manifest) { $arguments['Manifest'] = $Manifest }
            if ($null -ne $DeadlineUtc) { $arguments['DeadlineUtc'] = $DeadlineUtc }
            New-StageContext @arguments
        }

        # Which kind a query asks for, by the type that it names (the order matters: the zone query also names a type that ends like a network link).
        $script:KindMarker = @(
            @{ Kind = 'group'; Marker = "'microsoft.resources/subscriptions/resourcegroups'" }
            @{ Kind = 'networks'; Marker = "'microsoft.network/virtualnetworks'" }
            @{ Kind = 'securityGroups'; Marker = "'microsoft.network/networksecuritygroups'" }
            @{ Kind = 'routeTables'; Marker = "'microsoft.network/routetables'" }
            @{ Kind = 'privateEndpoints'; Marker = "'microsoft.network/privateendpoints'" }
            @{ Kind = 'privateDnsZones'; Marker = "'microsoft.network/privatednszones'" }
            @{ Kind = 'identities'; Marker = "'microsoft.managedidentity/userassignedidentities'" }
            @{ Kind = 'nics'; Marker = "'microsoft.network/networkinterfaces'" }
            @{ Kind = 'compute'; Marker = "'microsoft.compute/virtualmachines'" }
        )

        # The group that a query names.
        function Get-QueryGroup {
            param([Parameter(Mandatory)][string]$Query)
            [regex]::Match($Query, "(?:where name|resourceGroup) =~ '([^']*)'").Groups[1].Value
        }

        # Mock of the one Resource Graph door in the scope of the reader. The handler gets the kind, the number of the call and the state, and returns an answer
        # {Rows, Truncated}, nothing (the fixture rows are answered) or throws. Every call is recorded.
        function Install-GraphFake {
            param([scriptblock]$Handler = $null)
            $state = [pscustomobject]@{ Call = [System.Collections.Generic.List[object]]::new(); Handler = $Handler; Rows = (Get-FixtureRows) }
            $marker = $script:KindMarker
            Mock Invoke-ScanAzGraph -ModuleName TopologyReader -MockWith ({
                    param($Context, $Query, $SubscriptionId, $PageSize, $MaxPages)
                    $kind = $null
                    foreach ($entry in $marker) { if ($Query.Contains($entry.Marker)) { $kind = $entry.Kind; break } }
                    $index = $state.Call.Count
                    $state.Call.Add([pscustomobject]@{ Kind = $kind; Query = $Query; PageSize = $PageSize; MaxPages = $MaxPages; Index = $index })
                    if ($null -ne $state.Handler) {
                        $answer = & $state.Handler $kind $index $state $Query
                        if ($null -ne $answer) { return $answer }
                    }
                    $rows = @($state.Rows[$kind])
                    if ($kind -ceq 'group') {
                        $name = [regex]::Match($Query, "where name =~ '([^']*)'").Groups[1].Value
                        $rows = @([pscustomobject]@{ id = "/subscriptions/<subscription-id>/resourceGroups/$name"; name = $name; type = 'microsoft.resources/subscriptions/resourcegroups'; location = 'westus' })
                    }
                    [pscustomobject]@{ Rows = $rows; Truncated = $false }
                }.GetNewClosure())
            $state
        }

        function Get-Sleep {
            # A sleeper that records the seconds it was asked for and does not wait.
            $record = [System.Collections.Generic.List[double]]::new()
            $block = { param([double]$Seconds) $record.Add($Seconds) }.GetNewClosure()
            [pscustomobject]@{ Record = $record; Block = $block }
        }

        function Find-CommandCall {
            param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$NamePattern)
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object { $_.GetCommandName() -match $NamePattern } | ForEach-Object { '{0}:{1}' -f $_.GetCommandName(), $_.Extent.StartLineNumber })
        }
    }

    AfterAll {
        Remove-Item -LiteralPath 'Function:\az' -Force -ErrorAction SilentlyContinue
    }

    Context 'the module' {
        It 'exports exactly the four functions of the module' {
            @($script:Module.ExportedFunctions.Keys | Sort-Object) | Should -Be @('ConvertTo-SourceTopology', 'Get-SourceTopology', 'Get-SourceTopologyDigest', 'Test-SourceTopology')
            @($script:Module.ExportedVariables.Keys) | Should -HaveCount 0
        }

        It 'reads Azure only through Invoke-ScanAzGraph: no az, REST cmdlet, process, expression, output cmdlet or Invoke-ScanAzRest in its file' {
            @(Find-CommandCall -Path $script:ModulePath -NamePattern '^(az|az\.cmd|az\.exe|Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Invoke-ScanAzRest|Start-Process|Invoke-Expression|iex|Start-Job|Invoke-Command|Write-Host|Out-File|Set-Content|Add-Content)$') | Should -HaveCount 0
        }

        It 'holds no deferred-work marker and no empty catch block' {
            Assert-NoForbiddenPatterns -Path $script:ModulePath
            [System.IO.File]::ReadAllText($script:ModulePath) | Should -Not -Match '(?i)\b(TODO|FIXME|HACK|XXX)\b'
        }

        It 'declares its own plain imports: no -Force, so that another file keeps the modules it holds' {
            [System.IO.File]::ReadAllText($script:ModulePath) | Should -Not -Match 'Import-Module[^\r\n]*-Force'
        }

        It 'reads the property paths of the recorded manifest: the constants equal subnetPath, peeringPath and ipConfigPath' {
            if (-not (Test-Path -LiteralPath $script:OutcomePath -PathType Leaf)) {
                Set-ItResult -Skipped -Because 'the recorded manifest of the live read is not part of this repository'
                return
            }
            $manifest = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:OutcomePath)) -Depth 30
            $manifest.liveObservation | Should -BeExactly 'topology'
            (& $script:Module { $script:SubnetPath }) | Should -BeExactly $manifest.subnetPath
            (& $script:Module { $script:PeeringPath }) | Should -BeExactly $manifest.peeringPath
            (& $script:Module { $script:IpConfigPath }) | Should -BeExactly $manifest.ipConfigPath
        }

        It 'holds no query with take, limit, project * or a second statement, and each query names the group once in single quotes' {
            $query = & $script:Module { @($script:QueryGroup) + @($script:KindQuery.Values) }
            $query.Count | Should -Be 9
            foreach ($text in $query) {
                $text | Should -Not -Match '(?i)\b(take|limit|top|sample|union|join|evaluate|externaldata|invoke|plugin)\b'
                $text | Should -Not -Match 'project\s*\*'
                ([regex]::Matches($text, [regex]::Escape("'{group}'"))).Count | Should -Be 1
                $text | Should -Match '\A(resources|resourcecontainers) \| where '
            }
        }
    }

    Context 'ConvertTo-SourceTopology: the pure mapper over rows' {
        It 'maps the fixture rows into exactly the expected topology' {
            $actual = Get-Canon -Json (Get-DocumentText -Topology (Get-Mapped))
            $actual | Should -BeExactly (Get-Canon -Json $script:ExpectedText)
        }

        It 'gives a topology that passes the schema and the validator' {
            $text = Get-DocumentText -Topology (Get-Mapped)
            Get-Verdict -Json $text | Should -BeTrue
            (Test-SourceTopology -Json $text).Valid | Should -BeTrue
            (Test-SourceTopology -Topology (Get-Mapped)).Valid | Should -BeTrue
        }

        It 'writes every member and every list even when the estate is empty: no list is null and no member is missing' {
            $topology = Get-Mapped -Rows @{ group = (Read-FixtureRow -Name 'group.json') }
            $text = Get-DocumentText -Topology $topology
            foreach ($kind in @('networks', 'securityGroups', 'routeTables', 'privateEndpoints', 'privateDnsZones', 'identities', 'nics', 'compute')) { $text | Should -Match ('"' + $kind + '":\[\]') }
            $text | Should -Match '"limits":\{"maxItems":500,"truncated":\[\]\}'
            Get-Verdict -Json $text | Should -BeTrue
        }

        It 'writes the capture time in whole seconds, in UTC, with the letter Z, whatever the culture' {
            $stamp = (Get-Mapped).capturedAtUtc
            $stamp | Should -BeExactly '2026-11-03T10:00:00Z'
            $culture = [System.Threading.Thread]::CurrentThread.CurrentCulture
            try {
                [System.Threading.Thread]::CurrentThread.CurrentCulture = [cultureinfo]::GetCultureInfo('ar-SA')
                (ConvertTo-SourceTopology -Rows (Get-FixtureRows) -CapturedAtUtc ([datetime]::new(2026, 11, 3, 10, 0, 0, 987, [System.DateTimeKind]::Utc))).capturedAtUtc | Should -BeExactly '2026-11-03T10:00:00Z'
            }
            finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $culture }
        }

        It 'takes the region and the name of the group from its row, as read' {
            $rows = Get-FixtureRows
            $rows['group'] = @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/RG-One'; name = 'RG-One'; type = 'microsoft.resources/subscriptions/resourcegroups'; location = 'eastus2' })
            $topology = Get-Mapped -Rows $rows
            $topology.source.resourceGroup | Should -BeExactly 'RG-One'
            $topology.source.region | Should -BeExactly 'eastus2'
        }

        It 'orders every top-level list by id, ignoring case, so that the same estate gives the same document and the same digest whatever order Resource Graph answered in' {
            $forward = Get-FixtureRows
            $reverse = Get-FixtureRows
            foreach ($kind in @('networks', 'securityGroups', 'routeTables', 'privateEndpoints', 'privateDnsZones', 'identities', 'nics', 'compute')) { $reverse[$kind] = @($reverse[$kind])[-1..-(@($reverse[$kind]).Count)] }
            $first = Get-DocumentText -Topology (Get-Mapped -Rows $forward)
            $second = Get-DocumentText -Topology (Get-Mapped -Rows $reverse)
            $second | Should -BeExactly $first
            Get-SourceTopologyDigest -Json $second | Should -BeExactly (Get-SourceTopologyDigest -Json $first)
        }

        It 'orders two networks whose ids differ only in letter case by the ordinal order, so that the order is total' {
            $rows = Get-FixtureRows
            $upper = New-NetworkRow -Name 'VNET-A'
            $lower = New-NetworkRow -Name 'vnet-a'
            $rows['networks'] = @($lower, $upper)
            $first = @((Get-Mapped -Rows $rows).networks | ForEach-Object { $_.name })
            $rows['networks'] = @($upper, $lower)
            $second = @((Get-Mapped -Rows $rows).networks | ForEach-Object { $_.name })
            $first | Should -Be $second
            $first | Should -Be @('VNET-A', 'vnet-a')
        }

        It 'reads the subnets from the path of the manifest and from nowhere else' {
            $rows = Get-FixtureRows
            $row = New-NetworkRow -Property @{ subnetsElsewhere = @((New-SubnetRow)) }
            $row.properties.subnets = @()
            $rows['networks'] = @($row)
            @((Get-Mapped -Rows $rows).networks[0].subnets) | Should -HaveCount 0
        }

        It 'counts the peerings at the path of the manifest and keeps no peering' {
            $rows = Get-FixtureRows
            $rows['networks'] = @(New-NetworkRow -Property @{ virtualNetworkPeerings = @([pscustomobject]@{ name = 'peering-1' }, [pscustomobject]@{ name = 'peering-2' }, [pscustomobject]@{ name = 'peering-3' }) })
            $network = (Get-Mapped -Rows $rows).networks[0]
            $network.peeringCount | Should -Be 3
            (Get-DocumentText -Topology $network) | Should -Not -Match 'peering-'
        }

        It 'reads the address space and the custom DNS servers, and an absent member is an empty list' {
            $rows = Get-FixtureRows
            $rows['networks'] = @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-9'; name = 'vnet-9'; type = 'microsoft.network/virtualnetworks' })
            $network = (Get-Mapped -Rows $rows).networks[0]
            @($network.addressSpaces) | Should -HaveCount 0
            @($network.dnsServers) | Should -HaveCount 0
            @($network.subnets) | Should -HaveCount 0
            $network.peeringCount | Should -Be 0
        }

        It 'reports <Name> as a platform subnet: platform true, and the subnet is kept' -ForEach @(
            @{ Name = 'GatewaySubnet' }, @{ Name = 'AzureFirewallSubnet' }, @{ Name = 'AzureFirewallManagementSubnet' }, @{ Name = 'AzureBastionSubnet' }
            @{ Name = 'gatewaysubnet' }, @{ Name = 'AZUREBASTIONSUBNET' }
        ) {
            $subnet = Get-MappedSubnet -Subnet (New-SubnetRow -Name $Name)
            $subnet | Should -HaveCount 1
            $subnet[0].platform | Should -BeTrue
            $subnet[0].name | Should -BeExactly $Name
        }

        It 'does not report <Label> as a platform subnet' -ForEach @(
            @{ Label = 'an ordinary name'; Name = 'subnet-1' }
            @{ Label = 'a name that continues a platform name'; Name = 'GatewaySubnet2' }
            @{ Label = 'a name that starts with a space'; Name = ' GatewaySubnet' }
            @{ Label = 'a name that ends with a space'; Name = 'GatewaySubnet ' }
            @{ Label = 'a platform name with a zero-width space inside'; Name = "Gateway$([char]0x200B)Subnet" }
            @{ Label = 'a platform name with a soft hyphen inside'; Name = "Azure$([char]0x00AD)BastionSubnet" }
            @{ Label = 'a platform name with the Kelvin sign for the k'; Name = "AzureBastionSubnet".Replace('B', 'B') + "$([char]0x212A)" }
        ) {
            $subnet = Get-MappedSubnet -Subnet (New-SubnetRow -Name $Name)
            $subnet | Should -HaveCount 1
            $subnet[0].platform | Should -BeFalse
        }

        It 'reads a subnet: prefixes (the list wins over the single prefix), delegations, service endpoints, default outbound access and the two links' {
            $row = New-SubnetRow -Name 'subnet-9' -Property @{
                addressPrefix         = '192.0.2.0/26'
                addressPrefixes       = @('198.51.100.0/26', '203.0.113.0/26')
                defaultOutboundAccess = $true
                delegations           = @([pscustomobject]@{ name = 'res-1'; properties = [pscustomobject]@{ serviceName = 'Microsoft.Sql/managedInstances' } }, [pscustomobject]@{ name = 'res-2'; properties = [pscustomobject]@{ serviceName = 'Microsoft.Web/serverFarms' } })
                serviceEndpoints      = @([pscustomobject]@{ service = 'Microsoft.Storage' }, [pscustomobject]@{ service = 'Microsoft.KeyVault' })
                networkSecurityGroup  = [pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/networkSecurityGroups/nsg-9' }
                routeTable            = [pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/routeTables/rt-9' }
            }
            $subnet = (Get-MappedSubnet -Subnet $row)[0]
            @($subnet.prefixes) | Should -Be @('198.51.100.0/26', '203.0.113.0/26')
            @($subnet.delegations) | Should -Be @('Microsoft.Sql/managedInstances', 'Microsoft.Web/serverFarms')
            @($subnet.serviceEndpoints) | Should -Be @('Microsoft.Storage', 'Microsoft.KeyVault')
            $subnet.defaultOutboundAccess | Should -BeTrue
            $subnet.nsgRef | Should -BeExactly '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/networkSecurityGroups/nsg-9'
            $subnet.routeTableRef | Should -BeExactly '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/routeTables/rt-9'
        }

        It 'reports no link, no delegation and an unknown default outbound access for a subnet that says nothing: null and empty lists, never an absent member' {
            $subnet = (Get-MappedSubnet -Subnet ([pscustomobject]@{ name = 'subnet-9' }))[0]
            $subnet.name | Should -BeExactly 'subnet-9'
            @($subnet.prefixes) | Should -HaveCount 0
            @($subnet.delegations) | Should -HaveCount 0
            @($subnet.serviceEndpoints) | Should -HaveCount 0
            $subnet.defaultOutboundAccess | Should -BeNullOrEmpty
            $subnet.nsgRef | Should -BeNullOrEmpty
            $subnet.routeTableRef | Should -BeNullOrEmpty
            @($subnet.PSObject.Properties.Name) | Should -Be @('name', 'prefixes', 'delegations', 'serviceEndpoints', 'defaultOutboundAccess', 'nsgRef', 'routeTableRef', 'platform')
        }

        It 'reads a default outbound access that is not a boolean as unknown, and an empty link id as no link' {
            $row = New-SubnetRow -Name 'subnet-9' -Property @{ addressPrefix = '192.0.2.0/26'; defaultOutboundAccess = 'false'; networkSecurityGroup = [pscustomobject]@{ id = '' }; routeTable = [pscustomobject]@{} }
            $subnet = (Get-MappedSubnet -Subnet $row)[0]
            $subnet.defaultOutboundAccess | Should -BeNullOrEmpty
            $subnet.nsgRef | Should -BeNullOrEmpty
            $subnet.routeTableRef | Should -BeNullOrEmpty
        }

        It 'keeps only the rules that a user wrote: the default rules of the platform are not in the list' {
            $rule = @((Get-Mapped).securityGroups[0].rules)
            @($rule | ForEach-Object { $_.name }) | Should -Be @('rule-1', 'rule-2', 'rule-3')
            (Get-DocumentText -Topology (Get-Mapped)) | Should -Not -Match 'rule-4|rule-5'
        }

        It 'reads the rule lists: the plural wins when it has an item, the single value is the list otherwise, and an empty value is an empty list' {
            $properties = [pscustomobject]@{
                access = 'Allow'; direction = 'Outbound'; priority = 300; protocol = 'Udp'
                sourcePortRange = '*'; sourcePortRanges = @('53', '123')
                destinationPortRange = '80'; destinationPortRanges = @()
                sourceAddressPrefix = ''; sourceAddressPrefixes = @()
                destinationAddressPrefix = 'Internet'; destinationAddressPrefixes = @('203.0.113.0/24')
            }
            $rows = Get-FixtureRows
            $rows['securityGroups'] = @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/networkSecurityGroups/nsg-9'; name = 'nsg-9'; type = 'microsoft.network/networksecuritygroups'; properties = [pscustomobject]@{ securityRules = @([pscustomobject]@{ name = 'rule-9'; properties = $properties }) } })
            $rule = (Get-Mapped -Rows $rows).securityGroups[0].rules[0]
            $rule.priority | Should -Be 300
            $rule.direction | Should -BeExactly 'Outbound'
            $rule.protocol | Should -BeExactly 'Udp'
            @($rule.sourcePorts) | Should -Be @('53', '123')
            @($rule.destinationPorts) | Should -Be @('80')
            @($rule.sources) | Should -HaveCount 0
            @($rule.destinations) | Should -Be @('203.0.113.0/24')
        }

        It 'refuses a rule whose priority is not a whole number' -ForEach @(
            @{ Value = '100' }, @{ Value = 100.5 }, @{ Value = $true }, @{ Value = $null }
        ) {
            $rows = Get-FixtureRows
            $properties = [pscustomobject]@{ access = 'Allow'; direction = 'Inbound'; priority = $Value; protocol = 'Tcp' }
            $rows['securityGroups'] = @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/networkSecurityGroups/nsg-9'; name = 'nsg-9'; type = 'microsoft.network/networksecuritygroups'; properties = [pscustomobject]@{ securityRules = @([pscustomobject]@{ name = 'rule-9'; properties = $properties }) } })
            (Get-Failure -Script { Get-Mapped -Rows $rows }).FullyQualifiedErrorId | Should -BeExactly 'TopologyRowInvalid'
        }

        It 'keeps a route as read: the type, and the next-hop address as it is: absent is null and an empty text stays an empty text' {
            $route = @((Get-Mapped).routeTables[0].routes)
            $route | Should -HaveCount 7
            @($route | ForEach-Object { $_.nextHopType }) | Should -Be @('Internet', 'VirtualNetworkGateway', 'VirtualApplianceEcmp', 'VirtualNetworkServiceEndpoint', 'VirtualAppliance', 'VirtualAppliance', 'VirtualAppliance')
            $route[0].nextHopIp | Should -BeNullOrEmpty
            $route[0].PSObject.Properties['nextHopIp'] | Should -Not -BeNullOrEmpty
            $route[4].nextHopIp | Should -BeExactly ''
            $route[5].nextHopIp | Should -BeExactly '192.0.2.4'
            $route[6].nextHopIp | Should -BeExactly '198.51.100.4'
            @($route | ForEach-Object { $_.prefix }) | Should -Be @('192.0.2.0/24', '198.51.100.0/24', '203.0.113.0/24', '192.0.2.0/25', '198.51.100.0/25', '203.0.113.0/25', '192.0.2.128/26')
        }

        It 'lets a next-hop type outside the documented vocabulary through, exactly as read, for the builder to reject' {
            $rows = Get-FixtureRows
            $rows['routeTables'] = Read-FixtureRow -Name 'unknown-next-hop.json'
            $route = (Get-Mapped -Rows $rows).routeTables[0].routes[0]
            $route.nextHopType | Should -BeExactly 'FutureNextHop'
            $route.nextHopIp | Should -BeNullOrEmpty
        }

        It 'refuses a route with no name, no prefix or no next-hop type: it is not guessed' -ForEach @(
            @{ Missing = 'name' }, @{ Missing = 'addressPrefix' }, @{ Missing = 'nextHopType' }
        ) {
            $properties = @{ addressPrefix = '192.0.2.0/24'; nextHopType = 'None' }
            $name = 'route-9'
            if ($Missing -ceq 'name') { $name = $null } else { $properties.Remove($Missing) }
            $route = [pscustomobject]@{ properties = [pscustomobject]$properties }
            if ($null -ne $name) { $route | Add-Member -NotePropertyName 'name' -NotePropertyValue $name }
            $rows = Get-FixtureRows
            $rows['routeTables'] = @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/routeTables/rt-9'; name = 'rt-9'; type = 'microsoft.network/routetables'; properties = [pscustomobject]@{ routes = @($route) } })
            (Get-Failure -Script { Get-Mapped -Rows $rows }).FullyQualifiedErrorId | Should -BeExactly 'TopologyRowInvalid'
        }

        It 'keeps the type of the target of a private endpoint and its group ids, and never the id or the name of the target' {
            $endpoint = @((Get-Mapped).privateEndpoints)
            $endpoint | Should -HaveCount 2
            $endpoint[0].targetType | Should -BeExactly 'Microsoft.Storage/storageAccounts'
            @($endpoint[0].groupIds) | Should -Be @('blob')
            $endpoint[1].targetType | Should -BeExactly 'Microsoft.Sql/servers'
            @($endpoint[1].groupIds) | Should -Be @('sqlServer')
            $text = Get-DocumentText -Topology (Get-Mapped)
            $text | Should -Not -Match 'res-1|res-2|storageAccounts/|servers/|rg-2/providers/Microsoft\.(Storage|Sql)'
        }

        It 'reads the connections of a private endpoint of both lists, takes the first target type and every group id once' {
            $rows = Get-FixtureRows
            $connection = { param($Id, $Group) [pscustomobject]@{ name = 'conn-9'; properties = [pscustomobject]@{ privateLinkServiceId = $Id; groupIds = $Group } } }
            $rows['privateEndpoints'] = @([pscustomobject]@{
                    id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/privateEndpoints/pe-9'; name = 'pe-9'; type = 'microsoft.network/privateendpoints'
                    properties = [pscustomobject]@{
                        subnet                              = [pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-1/subnets/subnet-1' }
                        privateLinkServiceConnections       = @((& $connection '/subscriptions/<subscription-id>/resourceGroups/rg-2/providers/Microsoft.Web/sites/res-3' @('sites', 'blob')))
                        manualPrivateLinkServiceConnections = @((& $connection '/subscriptions/<subscription-id>/resourceGroups/rg-2/providers/Microsoft.Sql/servers/res-4' @('blob', 'sqlServer')))
                    }
                })
            $endpoint = (Get-Mapped -Rows $rows).privateEndpoints[0]
            $endpoint.targetType | Should -BeExactly 'Microsoft.Web/sites'
            @($endpoint.groupIds) | Should -Be @('sites', 'blob', 'sqlServer')
        }

        It 'reads a private endpoint that says nothing about its target or its subnet: null and an empty list' {
            $rows = Get-FixtureRows
            $rows['privateEndpoints'] = @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/privateEndpoints/pe-9'; name = 'pe-9'; type = 'microsoft.network/privateendpoints' })
            $endpoint = (Get-Mapped -Rows $rows).privateEndpoints[0]
            $endpoint.targetType | Should -BeNullOrEmpty
            $endpoint.subnetRef | Should -BeNullOrEmpty
            @($endpoint.groupIds) | Should -HaveCount 0
        }

        It 'joins each link to its zone by the id of the zone, ignoring case, and keeps the networks of a zone ordered and once' {
            $zone = @((Get-Mapped).privateDnsZones)
            @($zone | ForEach-Object { $_.name }) | Should -Be @('zone-1', 'zone-2')
            @($zone[0].linkedNetworkRefs) | Should -Be @('/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-1')
            @($zone[1].linkedNetworkRefs) | Should -Be @('/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-1', '/subscriptions/<subscription-id>/resourceGroups/rg-2/providers/Microsoft.Network/virtualNetworks/vnet-2')
        }

        It 'does not join a link to a zone whose id only starts like the id of its own zone, and ignores a link of a zone that is not in the list' {
            $rows = Get-FixtureRows
            $zoneRow = { param($Name) [pscustomobject]@{ id = "/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/privateDnsZones/$Name"; name = $Name; type = 'microsoft.network/privatednszones' } }
            $linkRow = { param($Zone, $Id, $Network) [pscustomobject]@{ id = "/subscriptions/<subscription-id>/resourcegroups/rg-1/providers/microsoft.network/privatednszones/$Zone/virtualnetworklinks/$Id"; name = $Id; type = 'microsoft.network/privatednszones/virtualnetworklinks'; properties = [pscustomobject]@{ virtualNetwork = [pscustomobject]@{ id = "/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/$Network" } } } }
            $rows['privateDnsZones'] = @((& $zoneRow 'zone-1'), (& $zoneRow 'zone-10'), (& $linkRow 'zone-10' 'link-1' 'vnet-10'), (& $linkRow 'ZONE-1' 'link-2' 'vnet-1'), (& $linkRow 'zone-1' 'link-3' 'vnet-1'), (& $linkRow 'zone-99' 'link-4' 'vnet-99'))
            $zone = @((Get-Mapped -Rows $rows).privateDnsZones)
            @($zone | ForEach-Object { $_.name }) | Should -Be @('zone-1', 'zone-10')
            @($zone[0].linkedNetworkRefs) | Should -Be @('/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-1')
            @($zone[1].linkedNetworkRefs) | Should -Be @('/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-10')
            (Get-DocumentText -Topology (Get-Mapped -Rows $rows)) | Should -Not -Match 'vnet-99'
        }

        It 'keeps the id and the name of an identity, the kind userAssigned, and none of its client, principal or tenant ids' {
            $identity = @((Get-Mapped).identities)
            $identity | Should -HaveCount 1
            $identity[0].kind | Should -BeExactly 'userAssigned'
            $identity[0].name | Should -BeExactly 'id-1'
            (Get-DocumentText -Topology (Get-Mapped)) | Should -Not -Match 'guid-|isolationScope|clientId|principalId|tenantId'
        }

        It 'reduces the public address of a network interface to a boolean, keeps no address and takes the subnet and the machine from the links' {
            $nic = @((Get-Mapped).nics)
            @($nic | ForEach-Object { $_.hasPublicAddress }) | Should -Be @($false, $true)
            $nic[0].subnetRef | Should -Match 'subnets/subnet-1\z'
            $nic[1].vmRef | Should -Match 'virtualMachines/vm-2\z'
            $text = Get-DocumentText -Topology (Get-Mapped)
            $text | Should -Not -Match '192\.0\.2\.70|192\.0\.2\.140|mac-address|publicIPAddresses|res-1'
        }

        It 'reads the ip configurations at the path of the manifest: any public link counts, the first subnet is the subnet, and a network interface with none has null links' {
            $config = { param($Subnet, $Public) $properties = @{ subnet = [pscustomobject]@{ id = $Subnet } }; if ($Public) { $properties['publicIPAddress'] = [pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/publicIPAddresses/res-5' } }; [pscustomobject]@{ properties = [pscustomobject]$properties } }
            $first = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-1/subnets/subnet-1'
            $second = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-1/subnets/subnet-2'
            $rows = Get-FixtureRows
            $rows['nics'] = @(
                [pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/networkInterfaces/nic-8'; name = 'nic-8'; type = 'microsoft.network/networkinterfaces'; properties = [pscustomobject]@{ ipConfigurations = @((& $config $first $false), (& $config $second $true)) } }
                [pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/networkInterfaces/nic-9'; name = 'nic-9'; type = 'microsoft.network/networkinterfaces' }
            )
            $nic = @((Get-Mapped -Rows $rows).nics)
            $nic[0].subnetRef | Should -BeExactly $first
            $nic[0].hasPublicAddress | Should -BeTrue
            $nic[1].subnetRef | Should -BeNullOrEmpty
            $nic[1].vmRef | Should -BeNullOrEmpty
            $nic[1].hasPublicAddress | Should -BeFalse
        }

        It 'takes the OS family from the type of the OS disk, the size, the security type and the zones, and ignores a disk row' {
            $compute = @((Get-Mapped).compute)
            $compute | Should -HaveCount 2
            @($compute | ForEach-Object { $_.osFamily }) | Should -Be @('linux', 'windows')
            @($compute | ForEach-Object { $_.size }) | Should -Be @('Standard_D4s_v5', 'Standard_D2s_v5')
            $compute[0].securityType | Should -BeNullOrEmpty
            $compute[1].securityType | Should -BeExactly 'TrustedLaunch'
            @($compute[0].zones) | Should -HaveCount 0
            @($compute[1].zones) | Should -Be @('1')
        }

        It 'reads the OS type <Type> as <Family>' -ForEach @(
            @{ Type = 'Linux'; Family = 'linux' }, @{ Type = 'LINUX'; Family = 'linux' }, @{ Type = 'Windows'; Family = 'windows' }, @{ Type = 'windows'; Family = 'windows' }
        ) {
            $rows = Get-FixtureRows
            $vm = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject (@($rows['compute'])[0]) -Depth 20) -Depth 20
            $vm.properties.storageProfile.osDisk.osType = $Type
            $rows['compute'] = @($vm)
            (Get-Mapped -Rows $rows).compute[0].osFamily | Should -BeExactly $Family
        }

        It 'refuses a machine whose OS type or size is missing or unknown: <Case>' -ForEach @(
            @{ Case = 'an OS type that is not linux or windows'; Path = 'storageProfile.osDisk.osType'; Value = 'Plan9' }
            @{ Case = 'an OS type with a zero-width space inside'; Path = 'storageProfile.osDisk.osType'; Value = "Lin$([char]0x200B)ux" }
            @{ Case = 'no OS type'; Path = 'storageProfile.osDisk.osType'; Value = $null }
            @{ Case = 'no size'; Path = 'hardwareProfile.vmSize'; Value = $null }
        ) {
            $rows = Get-FixtureRows
            $vm = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject (@($rows['compute'])[0]) -Depth 20) -Depth 20
            $segment = $Path.Split('.')
            $holder = $vm.properties
            foreach ($name in $segment[0..($segment.Count - 2)]) { $holder = $holder.$name }
            $holder.($segment[-1]) = $Value
            $rows['compute'] = @($vm)
            (Get-Failure -Script { Get-Mapped -Rows $rows }).FullyQualifiedErrorId | Should -BeExactly 'TopologyRowInvalid'
        }

        It 'copies no member that looks like a secret and no value of one: planted in every kind of row, at the row and in its properties' {
            $rows = Get-FixtureRows
            $secret = @('adminPassword', 'clientSecret', 'sasToken', 'connectionString', 'accountKey', 'password', 'Token')
            $plant = {
                param($Row, $Kind)
                foreach ($name in $secret) {
                    $Row | Add-Member -NotePropertyName $name -NotePropertyValue "CANARY-$Kind-$name" -Force
                    if ($null -ne $Row.PSObject.Properties['properties']) { $Row.properties | Add-Member -NotePropertyName $name -NotePropertyValue "CANARY-$Kind-properties-$name" -Force }
                }
            }
            foreach ($kind in @('networks', 'securityGroups', 'routeTables', 'privateEndpoints', 'privateDnsZones', 'identities', 'nics', 'compute')) { foreach ($row in @($rows[$kind])) { & $plant $row $kind } }
            & $plant @($rows['networks'])[0].properties.subnets[0] 'subnet'
            & $plant @($rows['compute'])[0].properties.osProfile 'osProfile'
            $text = Get-DocumentText -Topology (Get-Mapped -Rows $rows)
            $text | Should -Not -Match 'CANARY'
            $text | Should -Not -Match '(?i)password|secret|token|connectionstring|accountkey|sastoken'
            (Test-SourceTopology -Json $text).Valid | Should -BeTrue
        }

        It 'maps the recorded rows of the live read: the shapes that were observed, with the paths of the manifest' {
            if (-not (Test-Path -LiteralPath (Join-Path $script:ObservedDir 'resource-group.json') -PathType Leaf)) {
                Set-ItResult -Skipped -Because 'the recorded answers of the live read are not part of this repository'
                return
            }
            $observed = {
                param($Name)
                $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:ObservedDir $Name))) -Depth 30
                , @($document.data)
            }
            $rows = @{
                group            = & $observed 'resource-group.json'
                networks         = & $observed 'virtual-networks.json'
                securityGroups   = & $observed 'network-security-groups.json'
                routeTables      = & $observed 'route-tables.json'
                privateEndpoints = & $observed 'private-endpoints.json'
                privateDnsZones  = & $observed 'private-dns-zones.json'
                identities       = & $observed 'identities.json'
                nics             = & $observed 'network-interfaces.json'
                compute          = & $observed 'compute.json'
            }
            $topology = Get-Mapped -Rows $rows
            $topology.source.resourceGroup | Should -BeExactly 'rg-1'
            $topology.source.region | Should -BeExactly 'westus'
            @($topology.networks) | Should -HaveCount 1
            $topology.networks[0].peeringCount | Should -Be 0
            @($topology.networks[0].subnets) | Should -HaveCount 1
            $topology.networks[0].subnets[0].name | Should -BeExactly 'subnet-1'
            $topology.networks[0].subnets[0].defaultOutboundAccess | Should -BeFalse
            $topology.networks[0].subnets[0].platform | Should -BeFalse
            $topology.networks[0].subnets[0].nsgRef | Should -Match 'networkSecurityGroups/nsg-1\z'
            @($topology.securityGroups) | Should -HaveCount 1
            @($topology.securityGroups[0].rules) | Should -HaveCount 1
            $topology.securityGroups[0].rules[0].priority | Should -Be 4096
            @($topology.routeTables) | Should -HaveCount 0
            @($topology.privateEndpoints) | Should -HaveCount 0
            @($topology.privateDnsZones) | Should -HaveCount 5
            @($topology.identities) | Should -HaveCount 2
            @($topology.nics) | Should -HaveCount 1
            $topology.nics[0].hasPublicAddress | Should -BeFalse
            $topology.nics[0].subnetRef | Should -Match 'subnets/subnet-1\z'
            @($topology.compute) | Should -HaveCount 1
            $topology.compute[0].osFamily | Should -BeExactly 'linux'
            $topology.compute[0].size | Should -BeExactly 'Standard_D4s_v5'
            $topology.compute[0].securityType | Should -BeNullOrEmpty
            @($topology.compute[0].zones) | Should -HaveCount 0
        }

        It 'refuses what is not a row, with the typed error and no value: <Case>' -ForEach @(
            @{ Case = 'a network with no id'; Kind = 'networks'; Row = { [pscustomobject]@{ name = 'vnet-9'; type = 'microsoft.network/virtualnetworks' } } }
            @{ Case = 'a network with no name'; Kind = 'networks'; Row = { [pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-9'; type = 'microsoft.network/virtualnetworks' } } }
            @{ Case = 'a network with an empty id'; Kind = 'networks'; Row = { [pscustomobject]@{ id = ''; name = 'vnet-9'; type = 'microsoft.network/virtualnetworks' } } }
            @{ Case = 'a row with no type'; Kind = 'networks'; Row = { [pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.Network/virtualNetworks/vnet-9'; name = 'vnet-9' } } }
            @{ Case = 'a row that is a text'; Kind = 'securityGroups'; Row = { 'nsg-9' } }
            @{ Case = 'a row that is a number'; Kind = 'identities'; Row = { 7 } }
            @{ Case = 'an identity with an id that is a number'; Kind = 'identities'; Row = { [pscustomobject]@{ id = 7; name = 'id-9'; type = 'microsoft.managedidentity/userassignedidentities' } } }
        ) {
            $rows = Get-FixtureRows
            $rows[$Kind] = @(& $Row)
            $failure = Get-Failure -Script { Get-Mapped -Rows $rows }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'TopologyRowInvalid'
            [string]$failure.Exception.Message | Should -Not -Match 'vnet-9|nsg-9|id-9'
        }

        It 'refuses a group row with no name or no location, and a call with no group row' -ForEach @(
            @{ Group = { @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1'; location = 'westus'; type = 'microsoft.resources/subscriptions/resourcegroups' }) } }
            @{ Group = { @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1'; name = 'rg-1'; type = 'microsoft.resources/subscriptions/resourcegroups' }) } }
            @{ Group = { @() } }
        ) {
            $rows = Get-FixtureRows
            $rows['group'] = @(& $Group)
            (Get-Failure -Script { Get-Mapped -Rows $rows }).FullyQualifiedErrorId | Should -Match 'TopologyRowInvalid|ParameterBindingValidationException|ArgumentException'
        }

        It 'refuses a key of Rows that is neither group nor a kind, a kind of limits.truncated that does not exist, a time that is not UTC and a cap out of range' {
            $rows = Get-FixtureRows
            $rows['networkz'] = @()
            (Get-Failure -Script { Get-Mapped -Rows $rows }).Exception | Should -BeOfType [System.ArgumentException]
            (Get-Failure -Script { Get-Mapped -Truncated @('disks') }).Exception | Should -BeOfType [System.ArgumentException]
            (Get-Failure -Script { Get-Mapped -Truncated @('Networks') }).Exception | Should -BeOfType [System.ArgumentException]
            (Get-Failure -Script { ConvertTo-SourceTopology -Rows (Get-FixtureRows) -CapturedAtUtc ([datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Unspecified)) }) | Should -Not -BeNullOrEmpty
            (Get-Failure -Script { ConvertTo-SourceTopology -Rows (Get-FixtureRows) -CapturedAtUtc ([datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Local)) }) | Should -Not -BeNullOrEmpty
            (Get-Failure -Script { Get-Mapped -MaxItems 0 }) | Should -Not -BeNullOrEmpty
            (Get-Failure -Script { Get-Mapped -MaxItems 2001 }) | Should -Not -BeNullOrEmpty
        }

        It 'names the cut kinds in the order of the kinds, once, whatever the order that they were given in' {
            $limits = (Get-Mapped -MaxItems 7 -Truncated @('compute', 'networks', 'networks')).limits
            @($limits.truncated) | Should -Be @('networks', 'compute')
            $limits.maxItems | Should -Be 7
        }

        It 'does no input and output of its own: the mapper functions call no Azure door, no clock and no file' {
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$null)
            $reader = @('Get-SourceTopology', 'Read-TopologyKind', 'Invoke-TopologyQuery', 'Test-SourceTopology', 'Get-SourceTopologyDigest', 'Get-TopologySchemaText', 'Get-TopologyText', 'Test-DeadlinePassed')
            $problem = [System.Collections.Generic.List[string]]::new()
            foreach ($function in $tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
                if ($function.Name -cin $reader) { continue }
                foreach ($command in $function.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)) {
                    if ($command.GetCommandName() -match '^(Invoke-|Start-|Get-Date|Get-Content|Set-Content|Out-File|Add-Content|New-Item|Remove-Item|Test-Path|Import-Module|Write-|Test-Json)') { $problem.Add("$($function.Name) calls $($command.GetCommandName())") }
                }
                foreach ($member in $function.Body.FindAll({ param($node) $node -is [System.Management.Automation.Language.MemberExpressionAst] }, $true)) {
                    if ($member.Member.Extent.Text -match '^(UtcNow|Now|Today|ReadAllText|WriteAllText|ReadAllBytes|Exists)$') { $problem.Add("$($function.Name) uses $($member.Member.Extent.Text)") }
                }
            }
            $problem | Should -HaveCount 0
        }

        It 'maps with every I/O command mocked to throw: it needs nothing but its rows' {
            Mock Invoke-ScanAzGraph -ModuleName TopologyReader -MockWith { throw 'Invoke-ScanAzGraph was called' }
            Mock Invoke-ScanAzRest -ModuleName TopologyReader -MockWith { throw 'Invoke-ScanAzRest was called' }
            Mock Invoke-RestMethod -ModuleName TopologyReader -MockWith { throw 'Invoke-RestMethod was called' }
            $topology = Get-Mapped
            @($topology.networks) | Should -HaveCount 1
            Should -Invoke Invoke-ScanAzGraph -ModuleName TopologyReader -Times 0 -Exactly
            Should -Invoke Invoke-ScanAzRest -ModuleName TopologyReader -Times 0 -Exactly
        }
    }

    Context 'Get-SourceTopology: the reader' {
        It 'reads the nine queries in order, each with the group as a literal, and returns the complete expected topology' {
            $fake = Install-GraphFake
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{}
            $result.State | Should -BeExactly 'complete'
            $result.Reason | Should -BeNullOrEmpty
            $result.Queries | Should -Be 9
            @($result.Kind) | Should -Be @('networks', 'securityGroups', 'routeTables', 'privateEndpoints', 'privateDnsZones', 'identities', 'nics', 'compute')
            @($result.Truncated) | Should -HaveCount 0
            @($fake.Call | ForEach-Object { $_.Kind }) | Should -Be @('group', 'networks', 'securityGroups', 'routeTables', 'privateEndpoints', 'privateDnsZones', 'identities', 'nics', 'compute')
            $topology = ConvertFrom-Json -InputObject (Get-DocumentText -Topology $result.Topology) -Depth 30
            (Get-Canon -Json (Get-DocumentText -Topology $result.Topology)) | Should -Match '"capturedAtUtc":"20[0-9]{2}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"'
            $topology.limits.maxItems | Should -Be 500
            (Test-SourceTopology -Topology $result.Topology).Valid | Should -BeTrue
            $expected = Get-Canon -Json $script:ExpectedText
            (Get-Canon -Json (Get-DocumentText -Topology $result.Topology)) -replace '"capturedAtUtc":"[^"]*"', '"capturedAtUtc":"X"' | Should -BeExactly ($expected -replace '"capturedAtUtc":"[^"]*"', '"capturedAtUtc":"X"')
        }

        It 'sends exactly these texts, one for each kind, and no other' {
            $fake = Install-GraphFake
            $null = Get-SourceTopology -Context (New-ReaderContext) -Options @{}
            $columns = 'project id, name, type, location, resourceGroup, properties'
            $expected = @(
                "resourcecontainers | where type =~ 'microsoft.resources/subscriptions/resourcegroups' | where name =~ 'rg-1' | project id, name, type, location"
                "resources | where type =~ 'microsoft.network/virtualnetworks' | where resourceGroup =~ 'rg-1' | $columns"
                "resources | where type =~ 'microsoft.network/networksecuritygroups' | where resourceGroup =~ 'rg-1' | $columns"
                "resources | where type =~ 'microsoft.network/routetables' | where resourceGroup =~ 'rg-1' | $columns"
                "resources | where type =~ 'microsoft.network/privateendpoints' | where resourceGroup =~ 'rg-1' | $columns"
                "resources | where type =~ 'microsoft.network/privatednszones' or type =~ 'microsoft.network/privatednszones/virtualnetworklinks' | where resourceGroup =~ 'rg-1' | $columns"
                "resources | where type =~ 'microsoft.managedidentity/userassignedidentities' | where resourceGroup =~ 'rg-1' | $columns"
                "resources | where type =~ 'microsoft.network/networkinterfaces' | where resourceGroup =~ 'rg-1' | $columns"
                "resources | where type =~ 'microsoft.compute/virtualmachines' | where resourceGroup =~ 'rg-1' | project id, name, type, location, resourceGroup, zones, properties"
            )
            @($fake.Call | ForEach-Object { $_.Query }) | Should -Be $expected
        }

        It 'asks for the page size and the page count that the cap gives: <Cap> gives <Size> and <Pages>' -ForEach @(
            @{ Cap = 1; Size = 1; Pages = 1 }, @{ Cap = 500; Size = 500; Pages = 1 }, @{ Cap = 999; Size = 999; Pages = 1 }, @{ Cap = 1000; Size = 1000; Pages = 1 }
            @{ Cap = 1001; Size = 1000; Pages = 2 }, @{ Cap = 1500; Size = 1000; Pages = 2 }, @{ Cap = 2000; Size = 1000; Pages = 2 }
        ) {
            $fake = Install-GraphFake
            $null = Get-SourceTopology -Context (New-ReaderContext) -Options @{ maxItems = $Cap }
            $data = @($fake.Call | Where-Object { $_.Kind -cne 'group' })
            $data | Should -HaveCount 8
            foreach ($call in $data) { $call.PageSize | Should -Be $Size; $call.MaxPages | Should -Be $Pages }
            $group = @($fake.Call | Where-Object { $_.Kind -ceq 'group' })
            $group[0].MaxPages | Should -Be 1
            $group[0].PageSize | Should -Be 5
        }

        It 'cuts a kind at the cap and says so: more rows than the cap is partial(max-items) with the kind in limits.truncated, and exactly the cap is complete' {
            $copy = { param($Index) $row = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject (Read-FixtureRow -Name 'networks.json')[0] -Depth 20) -Depth 20; $row.id = $row.id -replace 'vnet-1\z', "vnet-$Index"; $row.name = "vnet-$Index"; $row }
            $three = { param($Kind) if ($Kind -ceq 'networks') { @{ Rows = @((& $copy 1), (& $copy 2), (& $copy 3)); Truncated = $false } } elseif ($Kind -cne 'group') { @{ Rows = @(); Truncated = $false } } }
            $null = Install-GraphFake -Handler $three
            $cut = Get-SourceTopology -Context (New-ReaderContext) -Options @{ maxItems = 2 }
            $cut.State | Should -BeExactly 'partial'
            $cut.Reason | Should -BeExactly 'max-items'
            @($cut.Truncated) | Should -Be @('networks')
            @($cut.Topology.networks) | Should -HaveCount 2
            @($cut.Topology.limits.truncated) | Should -Be @('networks')
            $cut.Topology.limits.maxItems | Should -Be 2
            $exact = Get-SourceTopology -Context (New-ReaderContext) -Options @{ maxItems = 3 }
            $exact.State | Should -BeExactly 'complete'
            @($exact.Topology.networks) | Should -HaveCount 3
            @($exact.Topology.limits.truncated) | Should -HaveCount 0
        }

        It 'reads a page that the wrapper says is truncated as a cut kind, and names every cut kind in the order of the kinds' {
            $handler = { param($Kind) if ($Kind -ceq 'compute' -or $Kind -ceq 'networks') { @{ Rows = @(); Truncated = $true } } }
            $null = Install-GraphFake -Handler $handler
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{}
            $result.State | Should -BeExactly 'partial'
            $result.Reason | Should -BeExactly 'max-items'
            @($result.Truncated) | Should -Be @('networks', 'compute')
            @($result.Topology.limits.truncated) | Should -Be @('networks', 'compute')
        }

        It 'refuses the options <Case> as unavailable(customer-config) before any query' -ForEach @(
            @{ Case = 'with an unknown name'; Detail = 'unknown-option'; Option = { @{ nope = 1 } } }
            @{ Case = 'with a name in another letter case'; Detail = 'unknown-option'; Option = { @{ MaxItems = 10 } } }
            @{ Case = 'with a name with a zero-width space'; Detail = 'unknown-option'; Option = { @{ "max$([char]0x200B)Items" = 10 } } }
            @{ Case = 'with a maxItems of 0'; Detail = 'max-items-option'; Option = { @{ maxItems = 0 } } }
            @{ Case = 'with a maxItems of 2001'; Detail = 'max-items-option'; Option = { @{ maxItems = 2001 } } }
            @{ Case = 'with a maxItems of -1'; Detail = 'max-items-option'; Option = { @{ maxItems = -1 } } }
            @{ Case = 'with a maxItems of 500.5'; Detail = 'max-items-option'; Option = { @{ maxItems = 500.5 } } }
            @{ Case = 'with a maxItems as text'; Detail = 'max-items-option'; Option = { @{ maxItems = '500' } } }
            @{ Case = 'with a maxItems that is true'; Detail = 'max-items-option'; Option = { @{ maxItems = $true } } }
            @{ Case = 'with a maxItems that is null'; Detail = 'max-items-option'; Option = { @{ maxItems = $null } } }
            @{ Case = 'with an includeCompute as text'; Detail = 'include-compute-option'; Option = { @{ includeCompute = 'yes' } } }
            @{ Case = 'with an includeCompute of 1'; Detail = 'include-compute-option'; Option = { @{ includeCompute = 1 } } }
            @{ Case = 'with sourceResourceGroups as a text'; Detail = 'source-groups-option'; Option = { @{ sourceResourceGroups = 'rg-1' } } }
            @{ Case = 'with sourceResourceGroups that is null'; Detail = 'source-groups-option'; Option = { @{ sourceResourceGroups = $null } } }
            @{ Case = 'with two source groups'; Detail = 'more-than-one-group'; Option = { @{ sourceResourceGroups = @('rg-1', 'rg-2') } } }
            @{ Case = 'with a source group that is a number'; Detail = 'group-name'; Option = { @{ sourceResourceGroups = @(7) } } }
            @{ Case = 'with a source group that is empty'; Detail = 'group-name'; Option = { @{ sourceResourceGroups = @('') } } }
        ) {
            $fake = Install-GraphFake
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options (& $Option)
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'customer-config'
            $result.Detail | Should -BeExactly $Detail
            $result.Topology | Should -BeNullOrEmpty
            $fake.Call | Should -HaveCount 0
            $result.Queries | Should -Be 0
        }

        It 'accepts the group name <Name>' -ForEach @(
            @{ Name = 'rg-1' }, @{ Name = 'RG_Prod.2' }, @{ Name = 'a' }, @{ Name = ('a' * 90) }, @{ Name = 'rg(1)' }, @{ Name = 'a.b-c_d' }, @{ Name = '1abc' }, @{ Name = '(x)' }, @{ Name = 'a.b(c)_d-e' }, @{ Name = 'a.b' }
        ) {
            $fake = Install-GraphFake
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{ sourceResourceGroups = @($Name) }
            $result.State | Should -BeExactly 'complete'
            $fake.Call[0].Query | Should -Match ("where name =~ '" + [regex]::Escape($Name) + "' \|")
        }

        It 'refuses the group name <Label> as unavailable(customer-config), before any query' -ForEach @(
            @{ Label = 'of 91 characters'; Name = ('a' * 91) }
            @{ Label = 'that ends in a period'; Name = 'rg-1.' }
            @{ Label = 'that is a period'; Name = '.' }
            @{ Label = 'that is two periods'; Name = '..' }
            @{ Label = 'with a line feed at the end'; Name = "rg-1`n" }
            @{ Label = 'with a carriage return and a line feed at the end'; Name = "rg-1`r`n" }
            @{ Label = 'with a single quote'; Name = "rg-1'" }
            @{ Label = 'with a quote and a statement'; Name = "rg-1' | take 1 //" }
            @{ Label = 'with a space'; Name = 'rg 1' }
            @{ Label = 'with a semicolon'; Name = 'rg-1;' }
            @{ Label = 'with a slash'; Name = 'rg/1' }
            @{ Label = 'with a backslash'; Name = 'rg\1' }
            @{ Label = 'with a pipe'; Name = 'rg|1' }
            @{ Label = 'with a letter with an accent'; Name = "rg-$([char]0x00E9)" }
            @{ Label = 'with a dotless i'; Name = "rg-$([char]0x0131)" }
            @{ Label = 'with the Kelvin sign'; Name = "rg-$([char]0x212A)" }
            @{ Label = 'with a full-width digit'; Name = "rg-$([char]0xFF11)" }
            @{ Label = 'with a zero-width space inside'; Name = "rg$([char]0x200B)-1" }
            @{ Label = 'with a soft hyphen inside'; Name = "r$([char]0x00AD)g-1" }
            @{ Label = 'with a null character'; Name = "rg-1$([char]0)" }
            @{ Label = 'with a single quote inside'; Name = "rg'1" }
            @{ Label = 'with a single quote at the start'; Name = "'rg-1" }
            @{ Label = 'with a double quote inside'; Name = 'rg"1' }
            @{ Label = 'with a letter with an accent inside'; Name = "r$([char]0x00E9)g-1" }
            @{ Label = 'with a dotless i inside'; Name = "r$([char]0x0131)g-1" }
            @{ Label = 'with the Kelvin sign inside'; Name = "r$([char]0x212A)g-1" }
            @{ Label = 'with a full-width digit inside'; Name = "rg-$([char]0xFF11)-1" }
            @{ Label = 'with a semicolon inside'; Name = 'rg;1' }
            @{ Label = 'with a line feed inside'; Name = "rg`n1" }
            @{ Label = 'with a tab inside'; Name = "rg`t1" }
            @{ Label = 'with a null character inside'; Name = "rg$([char]0)1" }
            @{ Label = 'with a space at the end'; Name = 'rg-1 ' }
        ) {
            $fake = Install-GraphFake
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{ sourceResourceGroups = @($Name) }
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'customer-config'
            $result.Detail | Should -BeExactly 'group-name'
            $fake.Call | Should -HaveCount 0
        }

        It 'resolves the source group in the order option, manifest, context' {
            $manifest = [pscustomobject]@{ spec = [pscustomobject]@{ source = [pscustomobject]@{ production = 'rg-manifest' } } }
            $fake = Install-GraphFake
            $null = Get-SourceTopology -Context (New-ReaderContext -SourceCellRg 'rg-context' -Manifest $manifest) -Options @{ sourceResourceGroups = @('rg-option') }
            $fake.Call[0].Query | Should -Match "name =~ 'rg-option'"
            $fake.Call[1].Query | Should -Match "resourceGroup =~ 'rg-option'"
            $fake = Install-GraphFake
            $null = Get-SourceTopology -Context (New-ReaderContext -SourceCellRg 'rg-context' -Manifest $manifest) -Options @{ sourceResourceGroups = @() }
            $fake.Call[0].Query | Should -Match "name =~ 'rg-manifest'"
            $fake = Install-GraphFake
            $null = Get-SourceTopology -Context (New-ReaderContext -SourceCellRg 'rg-context') -Options @{}
            $fake.Call[0].Query | Should -Match "name =~ 'rg-context'"
        }

        It 'reads spec.source.production of a manifest that is a hashtable as well as of one that is an object' {
            $fake = Install-GraphFake
            $null = Get-SourceTopology -Context (New-ReaderContext -Manifest ([pscustomobject]@{ spec = @{ source = @{ production = 'rg-hash' } } })) -Options @{}
            $fake.Call[0].Query | Should -Match "name =~ 'rg-hash'"
        }

        It 'refuses a manifest group that is not a name: present and wrong is customer-config, and the context group is not used instead' -ForEach @(
            @{ Production = 7 }, @{ Production = '' }, @{ Production = 'rg-1.' }, @{ Production = @('rg-1') }
        ) {
            $fake = Install-GraphFake
            $manifest = [pscustomobject]@{ spec = [pscustomobject]@{ source = [pscustomobject]@{ production = $Production } } }
            $result = Get-SourceTopology -Context (New-ReaderContext -Manifest $manifest) -Options @{}
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'customer-config'
            $fake.Call | Should -HaveCount 0
        }

        It 'reads a source group that Resource Graph spells in another letter case, and writes the name as it read it' {
            $handler = { param($Kind) if ($Kind -ceq 'group') { @{ Rows = @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/RG-1'; name = 'RG-1'; type = 'microsoft.resources/subscriptions/resourcegroups'; location = 'westus' }); Truncated = $false } } }
            $null = Install-GraphFake -Handler $handler
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{}
            $result.State | Should -BeExactly 'complete'
            $result.Topology.source.resourceGroup | Should -BeExactly 'RG-1'
        }

        It 'answers unavailable(source-not-found) when the group query succeeds with no row for the group, and reads nothing else' -ForEach @(
            @{ Rows = { @() } }
            @{ Rows = { @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-other'; name = 'rg-other'; type = 'microsoft.resources/subscriptions/resourcegroups'; location = 'westus' }) } }
            @{ Rows = { @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1x'; name = 'rg-1x'; type = 'microsoft.resources/subscriptions/resourcegroups'; location = 'westus' }) } }
        ) {
            $rows = & $Rows
            $handler = { param($Kind) if ($Kind -ceq 'group') { @{ Rows = $rows; Truncated = $false } } }.GetNewClosure()
            $fake = Install-GraphFake -Handler $handler
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{}
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'source-not-found'
            $result.Topology | Should -BeNullOrEmpty
            $fake.Call | Should -HaveCount 1
            $result.Queries | Should -Be 1
        }

        It 'answers unavailable(topology-unreadable) for a 403, at once and without a retry, at any of the nine queries, and never a partial topology' -ForEach @(
            @{ At = 0 }, @{ At = 1 }, @{ At = 4 }, @{ At = 8 }
        ) {
            $at = $At
            $denied = New-ScanFailure -Status 403 -Code 'AuthorizationFailed'
            $handler = { param($Kind, $Index) if ($Index -eq $at) { throw $denied } }.GetNewClosure()
            $fake = Install-GraphFake -Handler $handler
            $sleep = Get-Sleep
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{} -Sleeper $sleep.Block
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'topology-unreadable'
            $result.Detail | Should -BeExactly 'http-403'
            $result.Topology | Should -BeNullOrEmpty
            $fake.Call | Should -HaveCount ($At + 1)
            $sleep.Record | Should -HaveCount 0
        }

        It 'answers unavailable(topology-unreadable) for a failure of another kind, with no retry: <Case>' -ForEach @(
            @{ Case = 'an HTTP 500'; Detail = 'http-500'; Failure = { New-ScanFailure -Status 500 -Code 'InternalServerError' } }
            @{ Case = 'an HTTP 408'; Detail = 'http-408'; Failure = { New-ScanFailure -Status 408 -Code 'RequestTimeout' } }
            @{ Case = 'an HTTP 401'; Detail = 'http-401'; Failure = { New-ScanFailure -Status 401 -Code 'Unauthorized' } }
            @{ Case = 'a failure that has no status'; Detail = 'unexpected'; Failure = { [System.Management.Automation.ErrorRecord]::new([ScanAzRestFailed]::new(1, $null, $null, [string[]]@(), 'az rest POST failed: exit code 1, status unknown, service code none.'), 'ScanAzRestFailed', 'InvalidOperation', $null) } }
            @{ Case = 'a refusal of the wrapper'; Detail = 'refused'; Failure = { [System.Management.Automation.ErrorRecord]::new([ScanAzRestRefused]::new('The parameter -Uri cannot be passed to az safely.'), 'ScanAzRestRefused', 'InvalidOperation', $null) } }
            @{ Case = 'a plain exception'; Detail = 'unexpected'; Failure = { [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('az was called'), 'Plain', 'InvalidOperation', $null) } }
        ) {
            $record = & $Failure
            $handler = { param($Kind, $Index) if ($Index -eq 2) { throw $record } }.GetNewClosure()
            $fake = Install-GraphFake -Handler $handler
            $sleep = Get-Sleep
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{} -Sleeper $sleep.Block
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'topology-unreadable'
            $result.Detail | Should -BeExactly $Detail
            $fake.Call | Should -HaveCount 3
            $sleep.Record | Should -HaveCount 0
        }

        It 'retries an HTTP 429 up to three attempts with one and then two seconds, and goes on when an attempt answers' -ForEach @(
            @{ Fail = 1; Calls = 10; Sleeps = @(1) }
            @{ Fail = 2; Calls = 11; Sleeps = @(1, 2) }
        ) {
            $count = $Fail
            $rate = New-ScanFailure -Status 429
            $handler = { param($Kind, $Index, $State) if ($Kind -ceq 'securityGroups' -and @($State.Call | Where-Object { $_.Kind -ceq 'securityGroups' }).Count -le $count) { throw $rate } }.GetNewClosure()
            $fake = Install-GraphFake -Handler $handler
            $sleep = Get-Sleep
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{} -Sleeper $sleep.Block
            $result.State | Should -BeExactly 'complete'
            $fake.Call | Should -HaveCount $Calls
            $result.Queries | Should -Be $Calls
            @($sleep.Record) | Should -Be $Sleeps
        }

        It 'gives up after the third attempt at a 429: unavailable(topology-unreadable), three attempts, two sleeps, no fourth attempt' {
            $handler = { param($Kind) if ($Kind -ceq 'networks') { throw (New-ScanFailure -Status 429) } }
            $fake = Install-GraphFake -Handler $handler
            $sleep = Get-Sleep
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{} -Sleeper $sleep.Block
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'topology-unreadable'
            $result.Detail | Should -BeExactly 'http-429'
            $result.Topology | Should -BeNullOrEmpty
            @($fake.Call | Where-Object { $_.Kind -ceq 'networks' }) | Should -HaveCount 3
            $fake.Call | Should -HaveCount 4
            @($sleep.Record) | Should -Be @(1, 2)
            $result.Queries | Should -Be 4
        }

        It 'stops retrying at a status that is not a 429: a 429 and then a 403 is two attempts and one sleep' {
            $handler = { param($Kind, $Index) if ($Index -eq 1) { throw (New-ScanFailure -Status 429) }; if ($Index -eq 2) { throw (New-ScanFailure -Status 403) } }
            $fake = Install-GraphFake -Handler $handler
            $sleep = Get-Sleep
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{} -Sleeper $sleep.Block
            $result.Reason | Should -BeExactly 'topology-unreadable'
            $result.Detail | Should -BeExactly 'http-403'
            $fake.Call | Should -HaveCount 3
            @($sleep.Record) | Should -Be @(1)
        }

        It 'sleeps through the injectable sleeper and the default sleeper is a real wait of the same seconds' {
            $default = (Get-Command Get-SourceTopology).Parameters['Sleeper']
            $default | Should -Not -BeNullOrEmpty
            $function = (Get-Command Get-SourceTopology).ScriptBlock.Ast
            $function.Extent.Text | Should -Match 'Start-Sleep -Seconds \$Seconds'
            (& $script:Module { @($script:RetryDelaySeconds) }) | Should -Be @(1, 2)
            (& $script:Module { $script:RetryAttempts }) | Should -Be 3
        }

        It 'answers unavailable(timeout) with no query when the deadline has passed' {
            $fake = Install-GraphFake
            $result = Get-SourceTopology -Context (New-ReaderContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-1))) -Options @{}
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'timeout'
            $fake.Call | Should -HaveCount 0
        }

        It 'answers unavailable(timeout), and no partial topology, when the deadline passes while a page is being read' {
            $handler = { param($Kind, $Index) if ($Index -eq 3) { Start-Sleep -Milliseconds 1800; @{ Rows = @(); Truncated = $true } } }
            $fake = Install-GraphFake -Handler $handler
            $result = Get-SourceTopology -Context (New-ReaderContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(1.5))) -Options @{}
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'timeout'
            $result.Topology | Should -BeNullOrEmpty
            $fake.Call | Should -HaveCount 4
        }

        # No later query starts after the last kind, so only the check of the cut page itself can refuse it: a page that the wrapper cut because the deadline passed is a timeout and never a max-items cut.
        It 'answers unavailable(timeout), and no partial topology, when the deadline passes in the cut page of the last kind: <Last>' -ForEach @(
            @{ Last = 'compute'; Option = { @{} }; Calls = 9 }
            @{ Last = 'identities'; Option = { @{ includeCompute = $false } }; Calls = 7 }
        ) {
            $context = New-ReaderContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(5))
            $handler = { param($Kind, $Index) if ($Kind -ceq $Last) { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1); @{ Rows = @(); Truncated = $true } } }.GetNewClosure()
            $fake = Install-GraphFake -Handler $handler
            $result = Get-SourceTopology -Context $context -Options (& $Option)
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'timeout'
            $result.Detail | Should -BeExactly 'deadline'
            $result.Topology | Should -BeNullOrEmpty
            @($result.Truncated) | Should -HaveCount 0
            $fake.Call | Should -HaveCount $Calls
        }

        It 'answers unavailable(timeout) when the deadline passes between two queries, before the next one is sent' {
            $handler = { param($Kind, $Index) if ($Index -eq 2) { Start-Sleep -Milliseconds 1800 } }
            $fake = Install-GraphFake -Handler $handler
            $result = Get-SourceTopology -Context (New-ReaderContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(1.5))) -Options @{}
            $result.Reason | Should -BeExactly 'timeout'
            $fake.Call | Should -HaveCount 3
        }

        It 'answers unavailable(timeout) when the wrapper raises ScanDeadlineExceeded' {
            $handler = { param($Kind, $Index) if ($Index -eq 1) { throw [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.'), 'ScanDeadlineExceeded', 'InvalidOperation', $null) } }
            $fake = Install-GraphFake -Handler $handler
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{}
            $result.Reason | Should -BeExactly 'timeout'
            $fake.Call | Should -HaveCount 2
        }

        It 'reads with no deadline and with a deadline that is far away' {
            $null = Install-GraphFake
            (Get-SourceTopology -Context (New-ReaderContext) -Options @{}).State | Should -BeExactly 'complete'
            (Get-SourceTopology -Context (New-ReaderContext -DeadlineUtc ([datetime]::UtcNow.AddYears(5))) -Options @{}).State | Should -BeExactly 'complete'
        }

        It 'leaves out the network interfaces and the machines when includeCompute is false: seven queries, two empty lists, and they are not cut' {
            $fake = Install-GraphFake
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{ includeCompute = $false }
            $result.State | Should -BeExactly 'complete'
            @($fake.Call | ForEach-Object { $_.Kind }) | Should -Be @('group', 'networks', 'securityGroups', 'routeTables', 'privateEndpoints', 'privateDnsZones', 'identities')
            @($result.Topology.nics) | Should -HaveCount 0
            @($result.Topology.compute) | Should -HaveCount 0
            $result.Queries | Should -Be 7
            @($result.Kind) | Should -Be @('networks', 'securityGroups', 'routeTables', 'privateEndpoints', 'privateDnsZones', 'identities')
        }

        It 'answers unavailable(topology-unreadable) for a row that is no row, and for a document that the schema refuses' {
            $handler = { param($Kind) if ($Kind -ceq 'identities') { @{ Rows = @([pscustomobject]@{ name = 'id-9'; type = 'microsoft.managedidentity/userassignedidentities' }); Truncated = $false } } }
            $null = Install-GraphFake -Handler $handler
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{}
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'topology-unreadable'
            $result.Detail | Should -BeExactly 'row-invalid'
            $result.Topology | Should -BeNullOrEmpty
            $odd = { param($Kind) if ($Kind -ceq 'identities') { @{ Rows = @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1/providers/Microsoft.ManagedIdentity/userAssignedIdentities/id 9'; name = 'id 9'; type = 'microsoft.managedidentity/userassignedidentities' }); Truncated = $false } } }
            $null = Install-GraphFake -Handler $odd
            $second = Get-SourceTopology -Context (New-ReaderContext) -Options @{}
            $second.Reason | Should -BeExactly 'topology-unreadable'
            $second.Detail | Should -BeExactly 'schema'
            @($second.Problem).Count | Should -BeGreaterThan 0
            @($result.Problem) | Should -HaveCount 0
        }

        It 'calls only Invoke-ScanAzGraph: Invoke-ScanAzRest, Invoke-RestMethod and Invoke-WebRequest are mocked to throw and are never called' {
            $null = Install-GraphFake
            Mock Invoke-ScanAzRest -ModuleName TopologyReader -MockWith { throw 'Invoke-ScanAzRest was called' }
            Mock Invoke-RestMethod -ModuleName TopologyReader -MockWith { throw 'Invoke-RestMethod was called' }
            Mock Invoke-WebRequest -ModuleName TopologyReader -MockWith { throw 'Invoke-WebRequest was called' }
            (Get-SourceTopology -Context (New-ReaderContext) -Options @{}).State | Should -BeExactly 'complete'
            Should -Invoke Invoke-ScanAzGraph -ModuleName TopologyReader -Times 9 -Exactly
            Should -Invoke Invoke-ScanAzRest -ModuleName TopologyReader -Times 0 -Exactly
            Should -Invoke Invoke-RestMethod -ModuleName TopologyReader -Times 0 -Exactly
            Should -Invoke Invoke-WebRequest -ModuleName TopologyReader -Times 0 -Exactly
        }

        It 'does not write a file or change the working directory' {
            $null = Install-GraphFake
            $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName })
            $null = Get-SourceTopology -Context (New-ReaderContext) -Options @{}
            @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName }) | Should -Be $before
        }

        It 'checks the source without reading it under -Preflight: one query, no topology, State complete when it can read the group' {
            $fake = Install-GraphFake
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{} -Preflight
            $result.State | Should -BeExactly 'complete'
            $result.Topology | Should -BeNullOrEmpty
            $fake.Call | Should -HaveCount 1
            $fake.Call[0].Kind | Should -BeExactly 'group'
            $result.Queries | Should -Be 1
        }

        It 'answers <Reason> under -Preflight for <Case>' -ForEach @(
            @{ Case = 'a 403'; Reason = 'role'; Detail = 'http-403'; Failure = { throw (New-ScanFailure -Status 403 -Code 'AuthorizationFailed') } }
            @{ Case = 'a 401'; Reason = 'role'; Detail = 'http-401'; Failure = { throw (New-ScanFailure -Status 401 -Code 'Unauthorized') } }
            @{ Case = 'a 500'; Reason = 'topology-unreadable'; Detail = 'http-500'; Failure = { throw (New-ScanFailure -Status 500 -Code 'InternalServerError') } }
            @{ Case = 'a plain failure'; Reason = 'topology-unreadable'; Detail = 'unexpected'; Failure = { throw [System.InvalidOperationException]::new('az was called') } }
            @{ Case = 'no row for the group'; Reason = 'source-not-found'; Detail = ''; Failure = { @{ Rows = @(); Truncated = $false } } }
        ) {
            $failure = $Failure
            $handler = { param($Kind) & $failure }.GetNewClosure()
            $null = Install-GraphFake -Handler $handler
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{} -Preflight
            $result.State | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly $Reason
            if ($Detail.Length -gt 0) { $result.Detail | Should -BeExactly $Detail } else { $result.Detail | Should -BeNullOrEmpty }
        }

        It 'answers customer-config and timeout under -Preflight without a query, as the body does' {
            $fake = Install-GraphFake
            (Get-SourceTopology -Context (New-ReaderContext) -Options @{ maxItems = 0 } -Preflight).Reason | Should -BeExactly 'customer-config'
            (Get-SourceTopology -Context (New-ReaderContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-1))) -Options @{} -Preflight).Reason | Should -BeExactly 'timeout'
            $fake.Call | Should -HaveCount 0
        }
    }

    Context 'Get-SourceTopology through the real Resource Graph wrapper, with az mocked in its scope' {
        BeforeAll {
            # The answers of Resource Graph by the kind of the query; each answer is a list of pages; a page holds rows and may hold a skip token.
            function Install-FakeAz {
                param([hashtable]$Page = @{}, [scriptblock]$Failure = $null)
                $state = [pscustomobject]@{ Call = [System.Collections.Generic.List[object]]::new(); Page = $Page; Failure = $Failure; Rows = (Get-FixtureRows); Cursor = @{} }
                $marker = $script:KindMarker
                Mock az -ModuleName ScanEngine.Common -MockWith ({
                        $global:LASTEXITCODE = 0
                        $argument = @($args)
                        $position = [array]::IndexOf($argument, '--body')
                        $file = ([string]$argument[$position + 1]).Substring(1)
                        $body = [System.IO.File]::ReadAllText($file) | ConvertFrom-Json -Depth 20
                        $kind = $null
                        foreach ($entry in $marker) { if ($body.query.Contains($entry.Marker)) { $kind = $entry.Kind; break } }
                        $state.Call.Add([pscustomobject]@{ Kind = $kind; Argument = $argument; Query = [string]$body.query; Top = $body.options.'$top'; SkipToken = [string]$body.options.'$skipToken' })
                        if ($null -ne $state.Failure) { $failure = & $state.Failure $kind $state; if ($null -ne $failure) { $global:LASTEXITCODE = 1; return $failure } }
                        $index = if ($state.Cursor.ContainsKey($kind)) { [int]$state.Cursor[$kind] } else { 0 }
                        $state.Cursor[$kind] = $index + 1
                        $page = $null
                        if ($state.Page.ContainsKey($kind)) { $page = $state.Page[$kind][$index] }
                        $rows = if ($null -ne $page) { @($page.Rows) } elseif ($kind -ceq 'group') { @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1'; name = 'rg-1'; type = 'microsoft.resources/subscriptions/resourcegroups'; location = 'westus' }) } else { @($state.Rows[$kind]) }
                        $answer = [ordered]@{ count = $rows.Count; data = $rows }
                        if ($null -ne $page -and $page.ContainsKey('Token')) { $answer['$skipToken'] = $page.Token }
                        ConvertTo-Json -InputObject $answer -Depth 30 -Compress
                    }.GetNewClosure())
                $state
            }
        }

        It 'sends az rest POST to the Resource Graph endpoint with the query and $top in a body file, once for each of the nine queries' {
            $fake = Install-FakeAz
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{ maxItems = 500 }
            $result.State | Should -BeExactly 'complete'
            $fake.Call | Should -HaveCount 9
            foreach ($call in $fake.Call) {
                $call.Argument[0] | Should -BeExactly 'rest'
                $call.Argument[1] | Should -BeExactly '--method'
                $call.Argument[2] | Should -BeExactly 'post'
                $call.Argument[4] | Should -Match '^https://management\.azure\.com/providers/Microsoft\.ResourceGraph/resources\?api-version='
                $call.Query | Should -Not -Match '(?i)\btake\b'
            }
            @($fake.Call | Where-Object { $_.Kind -cne 'group' } | ForEach-Object { $_.Top }) | Should -Be @(500, 500, 500, 500, 500, 500, 500, 500)
        }

        It 'follows the skip token of a page when the cap allows a second page, and keeps the rows of both' {
            $one = (Read-FixtureRow -Name 'identities.json')[0]
            $copy = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $one -Depth 20) -Depth 20
            $copy.id = $copy.id -replace 'id-1\z', 'id-2'; $copy.name = 'id-2'
            $pages = @{ identities = @(@{ Rows = @($one); Token = 'next-page' }, @{ Rows = @($copy) }) }
            $fake = Install-FakeAz -Page $pages
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{ maxItems = 1001 }
            $result.State | Should -BeExactly 'complete'
            @($result.Topology.identities) | Should -HaveCount 2
            @($fake.Call | Where-Object { $_.Kind -ceq 'identities' } | ForEach-Object { $_.SkipToken }) | Should -Be @('', 'next-page')
        }

        It 'reads a skip token that is still there after the last page the cap allows as a cut kind: partial(max-items)' {
            $one = (Read-FixtureRow -Name 'identities.json')[0]
            $pages = @{ identities = @(@{ Rows = @($one); Token = 'more' }) }
            $null = Install-FakeAz -Page $pages
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{ maxItems = 500 }
            $result.State | Should -BeExactly 'partial'
            $result.Reason | Should -BeExactly 'max-items'
            @($result.Truncated) | Should -Be @('identities')
        }

        It 'reads a 403 of az as unavailable(topology-unreadable) at once, and a preflight 403 as role' {
            $fail = { param($Kind) if ($Kind -ceq 'securityGroups') { 'ERROR: 403 Client Error: Forbidden for url: https://management.azure.com/providers/Microsoft.ResourceGraph/resources' } }
            $fake = Install-FakeAz -Failure $fail
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{}
            $result.Reason | Should -BeExactly 'topology-unreadable'
            @($fake.Call | Where-Object { $_.Kind -ceq 'securityGroups' }) | Should -HaveCount 1
            $every = { param($Kind) if ($Kind -ceq 'group') { 'ERROR: 403 Client Error: Forbidden for url: https://management.azure.com/providers/Microsoft.ResourceGraph/resources' } }
            $null = Install-FakeAz -Failure $every
            (Get-SourceTopology -Context (New-ReaderContext) -Options @{} -Preflight).Reason | Should -BeExactly 'role'
        }

        It 'retries a 429 of az through the real wrapper, with the sleeper, and gives up after three attempts' {
            $fail = { param($Kind) if ($Kind -ceq 'routeTables') { 'ERROR: 429 Client Error: Too Many Requests for url: https://management.azure.com/providers/Microsoft.ResourceGraph/resources' } }
            $fake = Install-FakeAz -Failure $fail
            $sleep = Get-Sleep
            $result = Get-SourceTopology -Context (New-ReaderContext) -Options @{} -Sleeper $sleep.Block
            $result.Reason | Should -BeExactly 'topology-unreadable'
            @($fake.Call | Where-Object { $_.Kind -ceq 'routeTables' }) | Should -HaveCount 3
            @($sleep.Record) | Should -Be @(1, 2)
        }
    }

    Context 'Get-SourceTopologyDigest' {
        It 'is the SHA-256 of the canonical JSON in lower-case hexadecimal: members sorted, no white space' {
            $text = '{ "b": [true, null, 1.5], "a": { "z": "x", "y": 2 } }'
            $canonical = '{"a":{"y":2,"z":"x"},"b":[true,null,1.5]}'
            $expected = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($canonical))).ToLowerInvariant()
            Get-SourceTopologyDigest -Json $text | Should -BeExactly $expected
            $expected | Should -Match '\A[0-9a-f]{64}\z'
        }

        It 'does not depend on the order of the members or on white space, and does depend on the order of a list and on every value' {
            $base = Get-SourceTopologyDigest -Json '{"a":1,"b":[1,2]}'
            Get-SourceTopologyDigest -Json "{`n  `"b`": [1, 2],`n  `"a`": 1`n}" | Should -BeExactly $base
            Get-SourceTopologyDigest -Json '{"a":1,"b":[2,1]}' | Should -Not -BeExactly $base
            Get-SourceTopologyDigest -Json '{"a":2,"b":[1,2]}' | Should -Not -BeExactly $base
            Get-SourceTopologyDigest -Json '{"a":1,"b":[1,2],"c":null}' | Should -Not -BeExactly $base
            Get-SourceTopologyDigest -Json '{"a":"1","b":[1,2]}' | Should -Not -BeExactly $base
        }

        It 'writes a character the same way whether the text escapes it or not' {
            Get-SourceTopologyDigest -Json ('{"a":"' + [char]0x00E9 + '"}') | Should -BeExactly (Get-SourceTopologyDigest -Json '{"a":"\u00e9"}')
        }

        It 'gives the same digest for an object, for its text and for a file, and a different one when the capture time differs' {
            $topology = Get-Mapped
            $text = Get-DocumentText -Topology $topology
            $path = Join-Path $TestDrive 'topology.json'
            [System.IO.File]::WriteAllText($path, $text, [System.Text.UTF8Encoding]::new($false))
            $digest = Get-SourceTopologyDigest -Topology $topology
            Get-SourceTopologyDigest -Json $text | Should -BeExactly $digest
            Get-SourceTopologyDigest -Path $path | Should -BeExactly $digest
            $digest | Should -BeExactly ([System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes((Get-Canon -Json $text)))).ToLowerInvariant())
            $later = ConvertTo-SourceTopology -Rows (Get-FixtureRows) -CapturedAtUtc ($script:Captured.AddSeconds(1))
            Get-SourceTopologyDigest -Topology $later | Should -Not -BeExactly $digest
        }

        It 'gives the digest of the expected topology that the fixture file gives' {
            $topology = Get-Mapped
            Get-SourceTopologyDigest -Topology $topology | Should -BeExactly (Get-SourceTopologyDigest -Json $script:ExpectedText)
        }

        It 'writes a capture time that is a [datetime] as UTC with the letter Z whatever its kind, so that the object and its text have one digest and one verdict: <Kind>' -ForEach @(
            @{ Kind = 'Utc' }, @{ Kind = 'Local' }, @{ Kind = 'Unspecified' }
        ) {
            $utc = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc)
            $time = switch ($Kind) { 'Utc' { $utc } 'Local' { $utc.ToLocalTime() } default { [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Unspecified) } }
            $topology = Get-Mapped
            $topology.capturedAtUtc = $time
            Get-SourceTopologyDigest -Topology $topology | Should -BeExactly (Get-SourceTopologyDigest -Json $script:ExpectedText)
            (Test-SourceTopology -Topology $topology).Valid | Should -BeTrue
        }

        It 'refuses text that is not JSON, a file that is not there and a document with a member twice, with an error and not a digest' -ForEach @(
            @{ Call = { Get-SourceTopologyDigest -Json '{"a":' } }
            @{ Call = { Get-SourceTopologyDigest -Json '' } }
            @{ Call = { Get-SourceTopologyDigest -Path (Join-Path $TestDrive 'no-such-file.json') } }
            @{ Call = { Get-SourceTopologyDigest -Json '{"a":1,"a":2}' } }
            @{ Call = { Get-SourceTopologyDigest -Json '{"x":{"a":1,"a":2}}' } }
            @{ Call = { Get-SourceTopologyDigest -Json '[{"a":1,"a":2}]' } }
            @{ Call = { Get-SourceTopologyDigest -Json '{"a":1,"\u0061":2}' } }
        ) {
            { & $Call } | Should -Throw
        }

        It 'does not refuse two members whose names differ only in letter case, and orders them the same way whatever their order in the text' {
            $one = Get-SourceTopologyDigest -Json '{"a":1,"A":2}'
            $one | Should -BeExactly (Get-SourceTopologyDigest -Json '{"A":2,"a":1}')
            $one | Should -Not -BeExactly (Get-SourceTopologyDigest -Json '{"a":2,"A":1}')
        }
    }

    Context 'Test-SourceTopology' {
        It 'accepts the expected topology as an object, as text and as a file, with no error' {
            $path = Join-Path $TestDrive 'expected.json'
            [System.IO.File]::WriteAllText($path, $script:ExpectedText, [System.Text.UTF8Encoding]::new($false))
            foreach ($result in @((Test-SourceTopology -Json $script:ExpectedText), (Test-SourceTopology -Path $path), (Test-SourceTopology -Topology (ConvertFrom-Json -InputObject $script:ExpectedText -Depth 30)))) {
                $result.Valid | Should -BeTrue
                @($result.Errors) | Should -HaveCount 0
            }
        }

        It 'refuses <Name>: Valid false and at least one error that names no value' -ForEach @(
            @{ Name = 'the invalid fixture with a secret-shaped member'; File = 'secret-shaped-property.json' }
            @{ Name = 'the invalid fixture with an unknown member'; File = 'unknown-property.json' }
            @{ Name = 'the invalid fixture with no schemaVersion'; File = 'missing-schema-version.json' }
        ) {
            $result = Test-SourceTopology -Path (Join-Path $script:FixtureDir 'invalid' $File)
            $result.Valid | Should -BeFalse
            @($result.Errors).Count | Should -BeGreaterThan 0
        }

        It 'names the place of a member whose name looks like a secret, at any depth, and never its value' {
            $text = Edit-Document -Text $script:ExpectedText -Path @('networks', 0, 'subnets', 1, 'adminPassword') -Json '"CANARY-VALUE"'
            $result = Test-SourceTopology -Json $text
            $result.Valid | Should -BeFalse
            ($result.Errors -join "`n") | Should -Match 'networks/0/subnets/1/adminPassword'
            ($result.Errors -join "`n") | Should -Not -Match 'CANARY'
        }

        It 'refuses a capture time that is not a time that exists: <Time>' -ForEach @(
            @{ Time = '2026-02-30T00:00:00Z' }, @{ Time = '2026-02-29T00:00:00Z' }, @{ Time = '2026-13-01T00:00:00Z' }, @{ Time = '2026-11-03T24:00:00Z' }
            @{ Time = '2026-11-03T10:60:00Z' }, @{ Time = '2026-11-03T10:00:61Z' }, @{ Time = '2026-00-10T10:00:00Z' }
        ) {
            $result = Test-SourceTopology -Json (Edit-Document -Text $script:ExpectedText -Path @('capturedAtUtc') -Json ('"' + $Time + '"'))
            $result.Valid | Should -BeFalse
            ($result.Errors -join "`n") | Should -Match 'capturedAtUtc'
        }

        It 'accepts a capture time on a leap day and one with a fraction' -ForEach @(
            @{ Time = '2028-02-29T23:59:59Z' }, @{ Time = '2026-11-03T10:00:00.1234567Z' }, @{ Time = '2026-11-03T10:00:00.5Z' }
        ) {
            (Test-SourceTopology -Json (Edit-Document -Text $script:ExpectedText -Path @('capturedAtUtc') -Json ('"' + $Time + '"'))).Valid | Should -BeTrue
        }

        It 'says that an empty document is empty, whether it is an empty text or only white space' -ForEach @(
            @{ Text = '' }, @{ Text = '   ' }, @{ Text = "`r`n" }
        ) {
            $result = Test-SourceTopology -Json $Text
            $result.Valid | Should -BeFalse
            ($result.Errors -join "`n") | Should -Match 'empty'
        }

        It 'answers Valid false and does not throw for what is no document: <Case>' -ForEach @(
            @{ Case = 'null'; Call = { Test-SourceTopology -Topology $null } }
            @{ Case = 'a number'; Call = { Test-SourceTopology -Topology 7 } }
            @{ Case = 'a text'; Call = { Test-SourceTopology -Topology 'topology' } }
            @{ Case = 'an array'; Call = { Test-SourceTopology -Topology @(1, 2) } }
            @{ Case = 'an empty text'; Call = { Test-SourceTopology -Json '' } }
            @{ Case = 'broken JSON'; Call = { Test-SourceTopology -Json '{"schemaVersion":' } }
            @{ Case = 'JSON null'; Call = { Test-SourceTopology -Json 'null' } }
            @{ Case = 'a JSON list'; Call = { Test-SourceTopology -Json '[]' } }
            @{ Case = 'a file that is not there'; Call = { Test-SourceTopology -Path (Join-Path $TestDrive 'no-such-file.json') } }
            @{ Case = 'an object that is nested too deeply to be written'; Call = { Test-SourceTopology -Topology (Get-NestedObject -Depth 40) } }
        ) {
            $result = & $Call
            $result.Valid | Should -BeFalse
            @($result.Errors).Count | Should -BeGreaterThan 0
        }

        It 'refuses to trust a schema that accepts everything: it throws SourceTopologySchemaInvalid, and a missing schema as well' {
            $good = & $script:Module { $script:SchemaPath }
            try {
                $accepting = Join-Path $TestDrive 'accepts-everything.schema.json'
                [System.IO.File]::WriteAllText($accepting, '{"$schema":"https://json-schema.org/draft/2020-12/schema"}')
                & $script:Module { param($Path) $script:SchemaPath = $Path } $accepting
                (Get-Failure -Script { Test-SourceTopology -Json $script:ExpectedText }).FullyQualifiedErrorId | Should -BeExactly 'SourceTopologySchemaInvalid'
                & $script:Module { param($Path) $script:SchemaPath = $Path } (Join-Path $TestDrive 'no-such.schema.json')
                (Get-Failure -Script { Test-SourceTopology -Json $script:ExpectedText }).FullyQualifiedErrorId | Should -BeExactly 'SourceTopologySchemaInvalid'
            }
            finally { & $script:Module { param($Path) $script:SchemaPath = $Path } $good }
            (Test-SourceTopology -Json $script:ExpectedText).Valid | Should -BeTrue
        }
    }

    Context 'topology-reader.ps1: the stage module entrypoint' {
        BeforeAll {
            $script:ScriptPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'deploy' 'topology-reader.ps1'
            $script:ArtifactRelative = 'stage-modules/deploy/topology-reader.topology.json'

            function Invoke-Entrypoint {
                param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)
                & $script:ScriptPath -Context $Context -Options $Options -Preflight:$Preflight
            }

            function Get-ArtifactFile {
                param([Parameter(Mandatory)][pscustomobject]$Context)
                Join-Path $Context.ArtifactsDir ($script:ArtifactRelative -replace '/', [System.IO.Path]::DirectorySeparatorChar)
            }

            # A handler for Install-GraphFake: the networks give the number of rows asked for, every other kind gives none. The rows are made here, not in the handler:
            # a closure does not see the functions that the Describe defines.
            function Get-NetworkHandler {
                param([Parameter(Mandatory)][int]$Count)
                $template = (Read-FixtureRow -Name 'networks.json')[0]
                $row = @(foreach ($index in 1..$Count) {
                        $copy = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $template -Depth 20) -Depth 20
                        $copy.id = $copy.id -replace 'vnet-1\z', "vnet-$index"
                        $copy.name = "vnet-$index"
                        $copy
                    })
                { param($Kind) if ($Kind -ceq 'networks') { @{ Rows = $row; Truncated = $false } } elseif ($Kind -cne 'group') { @{ Rows = @(); Truncated = $false } } }.GetNewClosure()
            }
        }

        It 'follows the entrypoint of a stage module: -Context mandatory, -Options a hashtable, -Preflight a switch, and nothing else' {
            $parameter = (Get-Command $script:ScriptPath).Parameters
            @($parameter['Context'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] })[0].Mandatory | Should -BeTrue
            $parameter['Context'].ParameterType | Should -Be ([pscustomobject])
            $parameter['Options'].ParameterType | Should -Be ([hashtable])
            $parameter['Preflight'].SwitchParameter | Should -BeTrue
            @($parameter.Keys | Where-Object { $_ -notin [System.Management.Automation.Cmdlet]::CommonParameters } | Sort-Object) | Should -Be @('Context', 'Options', 'Preflight')
        }

        It 'reaches Azure only through the module: no az, REST cmdlet, process, expression, wrapper or output cmdlet, and no hand-built context' {
            @(Find-CommandCall -Path $script:ScriptPath -NamePattern '^(az|az\.cmd|az\.exe|Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Invoke-ScanAzRest|Invoke-ScanAzGraph|Start-Process|Invoke-Expression|iex|Start-Job|Invoke-Command|Write-Host|Out-File|Set-Content|Add-Content|New-StageContext)$') | Should -HaveCount 0
            Assert-NoForbiddenPatterns -Path $script:ScriptPath
            [System.IO.File]::ReadAllText($script:ScriptPath) | Should -Not -Match 'Import-Module[^\r\n]*-Force'
        }

        It 'keeps <File> ASCII and free of a GUID literal, as the pipeline scan wants' -ForEach @(
            @{ File = 'lib/TopologyReader.psm1' }, @{ File = 'stage-modules/deploy/topology-reader.ps1' }
        ) {
            $text = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' ($File -replace '/', [System.IO.Path]::DirectorySeparatorChar)))
            [regex]::IsMatch($text, '[^\x00-\x7F]') | Should -BeFalse
            [regex]::IsMatch($text, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') | Should -BeFalse
        }

        It 'runs to a complete result: one valid stage-module result, the scope of the eight kinds, the path of the artifact and the nine queries' {
            $fake = Install-GraphFake
            $result = @(Invoke-Entrypoint -Context (New-ReaderContext))
            $result | Should -HaveCount 1
            $result = $result[0]
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.stage | Should -BeExactly 'deploy'
            $result.module.id | Should -BeExactly 'topology-reader'
            $result.module.class | Should -BeExactly 'twin-builder'
            $result.module.maturity | Should -BeExactly 'ga'
            @($result.module.sources) | Should -Be @('azure-resource-graph')
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.fraction | Should -Be 1
            $result.coverage.scope.unit | Should -BeExactly 'kind'
            $result.coverage.scope.total | Should -Be 8
            $result.coverage.scope.inspected | Should -Be 8
            $result.coverage.scope.skipped | Should -Be 0
            $result.coverage.scope.timedOut | Should -Be 0
            $result.coverage.scope.failed | Should -Be 0
            $result.evidence.artifactPath | Should -BeExactly $script:ArtifactRelative
            $result.evidence.PSObject.Properties['queryIds'] | Should -BeNullOrEmpty
            $result.cost.meteredUnits | Should -Be 9
            $result.cost.unit | Should -BeExactly 'query'
            @($result.findings) | Should -HaveCount 0
            @($result.measurements) | Should -HaveCount 0
            $fake.Call | Should -HaveCount 9
        }

        It 'writes the artifact where the result says, as UTF-8 with no byte order mark, and it holds the topology that the reader returned' {
            $null = Install-GraphFake
            $context = New-ReaderContext
            $null = Invoke-Entrypoint -Context $context
            $file = Get-ArtifactFile -Context $context
            Test-Path -LiteralPath $file -PathType Leaf | Should -BeTrue
            $bytes = [System.IO.File]::ReadAllBytes($file)
            (@($bytes[0..2]) -join ',') | Should -Not -Be '239,187,191'
            $bytes[$bytes.Length - 1] | Should -Be 10 -Because 'a text file ends with a line feed'
            $bytes[$bytes.Length - 2] | Should -Not -Be 10 -Because 'and with one only'
            $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes)
            (Test-SourceTopology -Path $file).Valid | Should -BeTrue
            ((Get-Canon -Json $text) -replace '"capturedAtUtc":"[^"]*"', '"capturedAtUtc":"X"') | Should -BeExactly ((Get-Canon -Json $script:ExpectedText) -replace '"capturedAtUtc":"[^"]*"', '"capturedAtUtc":"X"')
        }

        It 'writes one artifact for a run and a second run replaces it' {
            $null = Install-GraphFake
            $context = New-ReaderContext
            $null = Invoke-Entrypoint -Context $context
            $null = Invoke-Entrypoint -Context $context
            $file = Get-ArtifactFile -Context $context
            @(Get-ChildItem -LiteralPath (Split-Path -Parent $file) -File) | Should -HaveCount 1
            (Test-SourceTopology -Path $file).Valid | Should -BeTrue
        }

        It 'runs to a partial result when a kind is cut: reason max-items, inspected is total less the cut kinds, and the artifact names the kind' {
            $null = Install-GraphFake -Handler (Get-NetworkHandler -Count 3)
            $context = New-ReaderContext
            $result = Invoke-Entrypoint -Context $context -Options @{ maxItems = 2 }
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'max-items'
            $result.coverage.scope.total | Should -Be 8
            $result.coverage.scope.inspected | Should -Be 7
            $result.coverage.fraction | Should -Be 0.875
            $result.evidence.artifactPath | Should -BeExactly $script:ArtifactRelative
            $document = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-ArtifactFile -Context $context))) -Depth 30
            @($document.limits.truncated) | Should -Be @('networks')
            $document.limits.maxItems | Should -Be 2
            @($document.networks) | Should -HaveCount 2
        }

        It 'counts six kinds and seven queries when includeCompute is false' {
            $fake = Install-GraphFake
            $result = Invoke-Entrypoint -Context (New-ReaderContext) -Options @{ includeCompute = $false }
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.scope.total | Should -Be 6
            $result.coverage.scope.inspected | Should -Be 6
            $result.cost.meteredUnits | Should -Be 7
            $fake.Call | Should -HaveCount 7
        }

        It 'runs to unavailable(<Reason>) with no artifact and no evidence' -ForEach @(
            @{ Reason = 'customer-config' }, @{ Reason = 'source-not-found' }, @{ Reason = 'topology-unreadable' }, @{ Reason = 'timeout' }
        ) {
            $denied = New-ScanFailure -Status 403 -Code 'AuthorizationFailed'
            $handler = $null
            $options = @{}
            $deadline = $null
            switch ($Reason) {
                'customer-config' { $options = @{ maxItems = 0 } }
                'source-not-found' { $handler = { param($Kind) if ($Kind -ceq 'group') { @{ Rows = @(); Truncated = $false } } } }
                'topology-unreadable' { $handler = { param($Kind) if ($Kind -ceq 'networks') { throw $denied } }.GetNewClosure() }
                'timeout' { $deadline = [datetime]::UtcNow.AddSeconds(-1) }
            }
            $null = Install-GraphFake -Handler $handler
            $context = New-ReaderContext -DeadlineUtc $deadline -ArtifactsDir (Join-Path $TestDrive "unavailable-$Reason")
            $result = Invoke-Entrypoint -Context $context -Options $options
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.stage | Should -BeExactly 'deploy'
            $result.module.id | Should -BeExactly 'topology-reader'
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly $Reason
            $result.PSObject.Properties['evidence'] | Should -BeNullOrEmpty
            Test-Path -LiteralPath (Join-Path $context.ArtifactsDir 'stage-modules') | Should -BeFalse
        }

        It 'answers -Preflight with the two rows of its prerequisites, both ok, after one query and no write' {
            $fake = Install-GraphFake
            $context = New-ReaderContext
            $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName })
            $row = @(Invoke-Entrypoint -Context $context -Preflight)
            @($row | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'role')
            @($row | ForEach-Object { $_.kind }) | Should -Be @('customer-config', 'rbac')
            @($row | ForEach-Object { $_.ok }) | Should -Be @($true, $true)
            foreach ($item in $row) {
                @($item.PSObject.Properties.Name) | Should -Be @('id', 'ok', 'kind', 'message')
                $item.message | Should -Not -BeNullOrEmpty
            }
            $fake.Call | Should -HaveCount 1
            @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName }) | Should -Be $before
        }

        It 'answers -Preflight with the failing row <Id> of kind <Kind> for <Case>, with a message and a remediation that name no value' -ForEach @(
            @{ Case = 'a wrong option'; Id = 'customer-config'; Kind = 'customer-config'; Ok = @() }
            @{ Case = 'a 403 of the group query'; Id = 'role'; Kind = 'rbac'; Ok = @('customer-config') }
            @{ Case = 'a 500 of the group query'; Id = 'topology-unreadable'; Kind = 'network'; Ok = @('customer-config') }
            @{ Case = 'a group that is not there'; Id = 'source-not-found'; Kind = 'customer-config'; Ok = @('customer-config', 'role') }
            @{ Case = 'a deadline that has passed'; Id = 'timeout'; Kind = 'network'; Ok = @() }
        ) {
            $denied = New-ScanFailure -Status 403 -Code 'AuthorizationFailed'
            $broken = New-ScanFailure -Status 500 -Code 'InternalServerError'
            $handler = $null
            $options = @{}
            $deadline = $null
            switch ($Id) {
                'customer-config' { $options = @{ sourceResourceGroups = @("rg-with-a-secret-name'") } }
                'role' { $handler = { param($Kind) throw $denied }.GetNewClosure() }
                'topology-unreadable' { $handler = { param($Kind) throw $broken }.GetNewClosure() }
                'source-not-found' { $handler = { param($Kind) @{ Rows = @(); Truncated = $false } } }
                'timeout' { $deadline = [datetime]::UtcNow.AddSeconds(-1) }
            }
            $null = Install-GraphFake -Handler $handler
            $row = @(Invoke-Entrypoint -Context (New-ReaderContext -DeadlineUtc $deadline) -Options $options -Preflight)
            $row | Should -HaveCount ($Ok.Count + 1)
            $failing = @($row | Where-Object { -not $_.ok })
            $failing | Should -HaveCount 1
            $failing[0].id | Should -BeExactly $Id
            $failing[0].kind | Should -BeExactly $Kind
            @($failing[0].PSObject.Properties.Name) | Should -Be @('id', 'ok', 'kind', 'message', 'remediation')
            ($failing[0].message + $failing[0].remediation) | Should -Not -Match 'rg-with-a-secret-name'
            @($row | Where-Object { $_.ok } | ForEach-Object { $_.id }) | Should -Be $Ok
        }

        It 'never throws when Azure cannot be reached: the preflight has a failing row and the run is unavailable(topology-unreadable)' {
            $context = New-ReaderContext
            $row = @(Invoke-Entrypoint -Context $context -Preflight)
            @($row | Where-Object { -not $_.ok } | ForEach-Object { $_.id }) | Should -Be @('topology-unreadable')
            $result = Invoke-Entrypoint -Context $context
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.reason | Should -BeExactly 'topology-unreadable'
        }

        It 'writes nothing outside ArtifactsDir' {
            $null = Install-GraphFake
            $work = Join-Path $TestDrive 'work'
            $null = New-Item -ItemType Directory -Path $work -Force
            $out = Join-Path $TestDrive 'out'
            $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName })
            Push-Location -LiteralPath $work
            try { $null = Invoke-Entrypoint -Context (New-ReaderContext -ArtifactsDir $out) }
            finally { Pop-Location }
            $added = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName } | Where-Object { $_ -notin $before })
            $added | Should -Not -HaveCount 0
            foreach ($path in $added) { $path.StartsWith($out, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeTrue -Because "$path is outside the artifacts folder" }
        }

        It 'runs in a fresh process that loads its own modules: a failing az gives a valid unavailable result and a failing role row' {
            $child = Join-Path $TestDrive 'child.ps1'
            $text = @'
$ErrorActionPreference = 'Stop'
Import-Module '@@LIB@@/StageModule.Common.psm1'
Import-Module '@@LIB@@/StageOrchestrator.psm1'
function global:az { $global:LASTEXITCODE = 1; 'ERROR: 403 Client Error: Forbidden for url: https://management.azure.com/providers/Microsoft.ResourceGraph/resources' }
$subscription = '00000000-0000-0000-0000-000000000000'
$vnet = "/subscriptions/$subscription/resourceGroups/rg-twin/providers/Microsoft.Network/virtualNetworks/vnet-twin"
$context = New-StageContext -Stage deploy -RunId topo-child -SubscriptionId $subscription -Region westus -SourceCellRg rg-1 -TwinRg rg-twin -CellType validation-twin -ArtifactsDir '@@OUT@@' -Stage1Result ([pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $vnet } } })
$row = @(& '@@SCRIPT@@' -Context $context -Options @{} -Preflight)
$result = & '@@SCRIPT@@' -Context $context -Options @{}
[pscustomobject]@{ Failing = @($row | Where-Object { -not $_.ok } | ForEach-Object { $_.id }); State = $result.coverage.state; Reason = $result.coverage.reason; Valid = (Test-StageModuleResult -Result $result).Valid } | ConvertTo-Json -Compress
'@
            $text = $text.Replace('@@LIB@@', $script:LibDir.Replace('\', '/')).Replace('@@OUT@@', (Join-Path $TestDrive 'child-out').Replace('\', '/')).Replace('@@SCRIPT@@', $script:ScriptPath.Replace('\', '/'))
            [System.IO.File]::WriteAllText($child, $text)
            $pwsh = (Get-Process -Id $PID).Path
            $output = @(& $pwsh -NoProfile -NonInteractive -File $child 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because ($output -join ' ')
            $answer = ConvertFrom-Json -InputObject ([string]$output[-1])
            $answer.Valid | Should -BeTrue
            $answer.State | Should -BeExactly 'unavailable'
            $answer.Reason | Should -BeExactly 'topology-unreadable'
            @($answer.Failing) | Should -Be @('role')
        }
    }

    Context 'topology-reader.json: the descriptor' {
        BeforeAll {
            Import-Module (Join-Path $script:LibDir 'StageProfile.psm1')
            $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'deploy' 'topology-reader.json'
            $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
            $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -Depth 30
            $script:DescriptorSchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
            $script:OptionSchemaText = [System.Text.Json.Nodes.JsonNode]::Parse($script:DescriptorText)['options']['schema'].ToJsonString()
        }

        It 'validates against the descriptor schema, sits in the folder of its stage and is named by its id' {
            [bool]($script:DescriptorText | Test-Json -Schema $script:DescriptorSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
            (Split-Path -Leaf (Split-Path -Parent $script:DescriptorPath)) | Should -BeExactly $script:Descriptor.stage
            (Split-Path -Leaf $script:DescriptorPath) | Should -BeExactly ($script:Descriptor.id + '.json')
        }

        It 'holds the members that the descriptor needs' {
            $d = $script:Descriptor
            $d.id | Should -BeExactly 'topology-reader'
            $d.stage | Should -BeExactly 'deploy'
            $d.class | Should -BeExactly 'twin-builder'
            $d.maturity | Should -BeExactly 'ga'
            $d.tier | Should -BeExactly 'P2'
            $d.group | Should -BeExactly 'twin-fidelity'
            $d.status | Should -BeExactly 'in-development'
            $d.native | Should -BeTrue
            @($d.appliesTo) | Should -Be @('environment')
            $d.verdictSource | Should -BeExactly 'control-plane'
            $d.weight | Should -Be 1
            @($d.egress) | Should -HaveCount 0
            @($d.retires) | Should -HaveCount 0
            @($d.docs) | Should -Be @('S01', 'S05')
            $d.implementation.script | Should -BeExactly 'topology-reader.ps1'
            $d.billing.model | Should -BeExactly 'none'
            $d.billing.unit | Should -BeExactly 'query'
            @($d.prerequisites | ForEach-Object { '{0}:{1}' -f $_.id, $_.kind }) | Should -Be @('customer-config:customer-config', 'role:rbac')
            @($d.reasons) | Should -Be @('topology-unreadable', 'source-not-found', 'max-items')
            @($d.identityRoles) | Should -HaveCount 1
            $d.identityRoles[0].kind | Should -BeExactly 'builtin'
            $d.identityRoles[0].name | Should -BeExactly 'Reader'
            $d.identityRoles[0].scope | Should -BeExactly 'source'
            $d.options.defaults.maxItems | Should -Be 500
            $d.options.defaults.includeCompute | Should -BeTrue
            @($d.options.defaults.PSObject.Properties.Name | Sort-Object) | Should -Be @('includeCompute', 'maxItems')
        }

        It 'is disabled by default in every CELL type, and advisory' {
            foreach ($type in @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')) {
                $entry = $script:Descriptor.defaults.byCellType.$type
                $entry.enabled | Should -BeFalse -Because $type
                $entry.mode | Should -BeExactly 'advisory' -Because $type
                $entry.required | Should -BeFalse -Because $type
            }
        }

        It 'resolves to a disabled row of the stage deploy for the CELL type <CellType>, with the option defaults' -ForEach @(
            @{ CellType = 'validation-twin' }, @{ CellType = 'recovery-twin-ephemeral' }, @{ CellType = 'recovery-twin-persistent' }, @{ CellType = 'forensic' }, @{ CellType = 'analytics' }
        ) {
            $row = @(Resolve-StageProfile -Manifest ([pscustomobject]@{}) -CellType $CellType -Stage deploy | Where-Object { $_.id -ceq 'topology-reader' })
            $row | Should -HaveCount 1
            $row[0].enabled | Should -BeFalse
            $row[0].mode | Should -BeExactly 'advisory'
            $row[0].required | Should -BeFalse
            $row[0].source | Should -BeExactly 'default'
            $row[0].options.maxItems | Should -Be 500
            $row[0].options.includeCompute | Should -BeTrue
        }

        It 'names no vendor, in the descriptor and in the script' {
            $text = $script:DescriptorText + [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'deploy' 'topology-reader.ps1'))
            $text | Should -Not -Match '(?i)litware|tailspin|proseware|wingtip'
        }

        It 'declares every reason that the script can return: the prerequisite ids and the reasons of the descriptor, or the canonical registry' {
            $registry = (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'))) -Depth 20).unavailableReasons
            $declared = @($script:Descriptor.prerequisites | ForEach-Object { $_.id }) + @($script:Descriptor.reasons)
            foreach ($reason in @('customer-config', 'role', 'source-not-found', 'topology-unreadable', 'max-items', 'timeout')) {
                ($reason -in $declared -or $reason -in $registry) | Should -BeTrue -Because "$reason must be declared"
            }
            foreach ($reason in @('source-not-found', 'topology-unreadable', 'max-items')) { $reason | Should -BeIn @($script:Descriptor.reasons) }
        }

        It 'takes the options that the reader takes and refuses what the reader refuses: <Case>' -ForEach @(
            @{ Case = 'no option'; Json = '{}' }
            @{ Case = 'maxItems 1'; Json = '{"maxItems":1}' }
            @{ Case = 'maxItems 2000'; Json = '{"maxItems":2000}' }
            @{ Case = 'maxItems 0'; Json = '{"maxItems":0}' }
            @{ Case = 'maxItems 2001'; Json = '{"maxItems":2001}' }
            @{ Case = 'maxItems -1'; Json = '{"maxItems":-1}' }
            @{ Case = 'maxItems 500.5'; Json = '{"maxItems":500.5}' }
            @{ Case = 'maxItems as text'; Json = '{"maxItems":"500"}' }
            @{ Case = 'maxItems true'; Json = '{"maxItems":true}' }
            @{ Case = 'maxItems null'; Json = '{"maxItems":null}' }
            @{ Case = 'includeCompute false'; Json = '{"includeCompute":false}' }
            @{ Case = 'includeCompute as text'; Json = '{"includeCompute":"yes"}' }
            @{ Case = 'includeCompute 1'; Json = '{"includeCompute":1}' }
            @{ Case = 'one group'; Json = '{"sourceResourceGroups":["rg-1"]}' }
            @{ Case = 'no group in the list'; Json = '{"sourceResourceGroups":[]}' }
            @{ Case = 'two groups'; Json = '{"sourceResourceGroups":["rg-1","rg-2"]}' }
            @{ Case = 'a group with a space'; Json = '{"sourceResourceGroups":["rg 1"]}' }
            @{ Case = 'a group with a quote inside'; Json = '{"sourceResourceGroups":["rg\u00271"]}' }
            @{ Case = 'a group with a letter with an accent inside'; Json = '{"sourceResourceGroups":["r\u00e9g-1"]}' }
            @{ Case = 'a group with the Kelvin sign inside'; Json = '{"sourceResourceGroups":["r\u212Ag-1"]}' }
            @{ Case = 'a group with a full-width digit inside'; Json = '{"sourceResourceGroups":["rg-\uff11-1"]}' }
            @{ Case = 'a group with a line feed inside'; Json = '{"sourceResourceGroups":["rg\n1"]}' }
            @{ Case = 'a group with a line feed at the end'; Json = '{"sourceResourceGroups":["rg-1\n"]}' }
            @{ Case = 'a group of one character'; Json = '{"sourceResourceGroups":["a"]}' }
            @{ Case = 'a group with a period inside'; Json = '{"sourceResourceGroups":["a.b"]}' }
            @{ Case = 'a group of 90 characters'; Json = ('{"sourceResourceGroups":["' + ('a' * 90) + '"]}') }
            @{ Case = 'a group that ends in a period'; Json = '{"sourceResourceGroups":["rg-1."]}' }
            @{ Case = 'an empty group'; Json = '{"sourceResourceGroups":[""]}' }
            @{ Case = 'a group of 91 characters'; Json = ('{"sourceResourceGroups":["' + ('a' * 91) + '"]}') }
            @{ Case = 'a group that is a text'; Json = '{"sourceResourceGroups":"rg-1"}' }
            @{ Case = 'a group that is null'; Json = '{"sourceResourceGroups":null}' }
            @{ Case = 'an unknown option'; Json = '{"nope":1}' }
            @{ Case = 'an option in another letter case'; Json = '{"MaxItems":10}' }
        ) {
            $schemaSays = [bool]($Json | Test-Json -Schema $script:OptionSchemaText -ErrorAction SilentlyContinue)
            $null = Install-GraphFake
            $option = ConvertFrom-Json -InputObject $Json -AsHashtable -Depth 10
            $answer = Get-SourceTopology -Context (New-ReaderContext) -Options $option -Preflight
            $readerSays = -not ($answer.State -ceq 'unavailable' -and $answer.Reason -ceq 'customer-config')
            $readerSays | Should -Be $schemaSays
        }
    }
}
