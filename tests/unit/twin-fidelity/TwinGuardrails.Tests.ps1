#Requires -Version 7.4
#Requires -Modules Pester

# TwinGuardrails.psm1 (the three Azure Policy assignments of built-in definitions on the twin group).
# Offline: Invoke-ScanAzRest and Get-TwinEffectivePermission are mocked inside the module (no process is started); every answer is a documentation fixture (tests/twin-fidelity/fixtures/guardrails, "source":
# "documentation") or is built in the test.
# What it guards: the plan (three assignments, the names and the fixed sentences, no policy id, the effect option sent to the two definitions that have the parameter and never to the network interface rule,
# global never added, the extra locations and the blocked types as options with their limits and their refusals at every position); the role (the real matcher of TwinStack over the permission shapes); the read-back
# (one GET, the scope of an assignment, the states and their reasons); and the scans of the file.

BeforeDiscovery {
    $script:BadRegion = @(
        @{ Name = 'empty'; Value = '' }
        @{ Name = 'upper case'; Value = 'WestUS' }
        @{ Name = 'a space'; Value = 'west us' }
        @{ Name = 'a dash'; Value = 'west-us' }
        @{ Name = 'two characters'; Value = 'ab' }
        @{ Name = '31 characters'; Value = ('a' * 31) }
        @{ Name = 'a leading digit'; Value = '1westus' }
        @{ Name = 'a trailing line feed'; Value = "westus`n" }
        @{ Name = 'a zero-width space'; Value = ('westus' + [char]0x200B) }
        @{ Name = 'a soft hyphen inside'; Value = ('wes' + [char]0x00AD + 'tus') }
        @{ Name = 'the Kelvin sign'; Value = ('wes' + [char]0x212A + 'us') }
        @{ Name = 'a non-ASCII digit'; Value = ('westus' + [char]0x0663) }
    )
    $script:BadLocation = @(
        @{ Name = 'empty'; Make = { '' } }
        @{ Name = 'one character'; Make = { 'a' } }
        @{ Name = 'upper case'; Make = { 'Westus2' } }
        @{ Name = 'a space'; Make = { 'west us' } }
        @{ Name = 'a dash'; Make = { 'west-us' } }
        @{ Name = '31 characters'; Make = { 'a' * 31 } }
        @{ Name = 'a leading digit'; Make = { '2westus' } }
        @{ Name = 'a trailing line feed'; Make = { "eastus`n" } }
        @{ Name = 'a zero-width space'; Make = { 'eastus' + [char]0x200B } }
        @{ Name = 'a soft hyphen'; Make = { 'east' + [char]0x00AD + 'us' } }
        @{ Name = 'the Kelvin sign'; Make = { 'eas' + [char]0x212A + 'us' } }
        @{ Name = 'a non-ASCII digit'; Make = { 'eastus' + [char]0x0663 } }
        @{ Name = 'a number'; Make = { 5 } }
        @{ Name = 'null'; Make = { $null } }
        @{ Name = 'a list'; Make = { , @('eastus') } }
    )
    $script:BadType = @(
        @{ Name = 'empty'; Make = { '' } }
        @{ Name = 'no slash'; Make = { 'Microsoft.Network' } }
        @{ Name = 'a trailing slash'; Make = { 'Microsoft.Network/' } }
        @{ Name = 'a leading slash'; Make = { '/virtualNetworks' } }
        @{ Name = 'a namespace without a dot'; Make = { 'Microsoft/virtualNetworks' } }
        @{ Name = 'a space'; Make = { 'Microsoft.Network/virtual networks' } }
        @{ Name = 'two children'; Make = { 'Microsoft.Network/virtualNetworks/subnets/extra' } }
        @{ Name = 'a trailing line feed'; Make = { "Microsoft.Network/routeTables`n" } }
        @{ Name = 'a trailing space'; Make = { 'Microsoft.Network/routeTables ' } }
        @{ Name = 'a zero-width space'; Make = { 'Microsoft.Network/route' + [char]0x200B + 'Tables' } }
        @{ Name = 'a soft hyphen'; Make = { 'Microsoft.Network/route' + [char]0x00AD + 'Tables' } }
        @{ Name = 'a wildcard'; Make = { 'Microsoft.Network/*' } }
        @{ Name = 'a number'; Make = { 5 } }
        @{ Name = 'null'; Make = { $null } }
        @{ Name = 'a nested list'; Make = { , @('Microsoft.Network/routeTables') } }
    )
    $script:BadEffect = @(
        @{ Name = 'lower case'; Make = { 'deny' } }
        @{ Name = 'upper case'; Make = { 'DENY' } }
        @{ Name = 'audit in lower case'; Make = { 'audit' } }
        @{ Name = 'a trailing space'; Make = { 'Audit ' } }
        @{ Name = 'a trailing line feed'; Make = { "Deny`n" } }
        @{ Name = 'a zero-width space'; Make = { 'Deny' + [char]0x200B } }
        @{ Name = 'a soft hyphen'; Make = { 'De' + [char]0x00AD + 'ny' } }
        @{ Name = 'Disabled (the definition allows it, the option does not)'; Make = { 'Disabled' } }
        @{ Name = 'Allow'; Make = { 'Allow' } }
        @{ Name = 'empty'; Make = { '' } }
        @{ Name = 'null'; Make = { $null } }
        @{ Name = 'a number'; Make = { 5 } }
        @{ Name = 'a boolean'; Make = { $true } }
        @{ Name = 'a list'; Make = { , @('Deny') } }
    )
    $script:BadOptionName = @(
        @{ Name = 'Effect'; Key = 'Effect' }
        @{ Name = 'EFFECT'; Key = 'EFFECT' }
        @{ Name = 'effect with a trailing space'; Key = 'effect ' }
        @{ Name = 'blockedresourcetypes'; Key = 'blockedresourcetypes' }
        @{ Name = 'BlockedResourceTypes'; Key = 'BlockedResourceTypes' }
        @{ Name = 'allowedlocations'; Key = 'allowedlocations' }
        @{ Name = 'an option of another module'; Key = 'denyMode' }
        @{ Name = 'an empty name'; Key = '' }
        @{ Name = 'a zero-width space'; Key = ('effect' + [char]0x200B) }
        @{ Name = 'a soft hyphen'; Key = ('eff' + [char]0x00AD + 'ect') }
    )
    $script:PermissionCase = @(
        @{ Name = 'an exact action'; Allow = @('Microsoft.Authorization/policyAssignments/write'); Deny = @(); Ok = $true }
        @{ Name = 'a star'; Allow = @('*'); Deny = @(); Ok = $true }
        @{ Name = 'a provider wildcard'; Allow = @('Microsoft.Authorization/*'); Deny = @(); Ok = $true }
        @{ Name = 'the policyAssignments wildcard'; Allow = @('Microsoft.Authorization/policyAssignments/*'); Deny = @(); Ok = $true }
        @{ Name = 'a leading wildcard'; Allow = @('*/policyAssignments/write'); Deny = @(); Ok = $true }
        @{ Name = 'another letter case'; Allow = @('microsoft.authorization/policyassignments/write'); Deny = @(); Ok = $true }
        @{ Name = 'a notActions entry that removes the action'; Allow = @('*'); Deny = @('Microsoft.Authorization/policyAssignments/write'); Ok = $false }
        @{ Name = 'a notActions wildcard that removes the action'; Allow = @('Microsoft.Authorization/*'); Deny = @('Microsoft.Authorization/policyAssignments/*'); Ok = $false }
        @{ Name = 'a notActions entry for another action'; Allow = @('*'); Deny = @('Microsoft.Authorization/roleAssignments/write'); Ok = $true }
        @{ Name = 'a near miss: the read action'; Allow = @('Microsoft.Authorization/policyAssignments/read'); Deny = @(); Ok = $false }
        @{ Name = 'a near miss: a pattern that stops one character short'; Allow = @('Microsoft.Authorization/policyAssignments/writ'); Deny = @(); Ok = $false }
        @{ Name = 'a near miss: the singular type'; Allow = @('Microsoft.Authorization/policyAssignment/write'); Deny = @(); Ok = $false }
        @{ Name = 'a near miss: another provider'; Allow = @('Microsoft.Network/*'); Deny = @(); Ok = $false }
        @{ Name = 'no action at all'; Allow = @(); Deny = @(); Ok = $false }
    )
    $script:ReadFailure = @(
        @{ Name = '404 on the group'; Status = 404; Reason = 'twin-not-provisioned'; Detail = 'group-not-found' }
        @{ Name = '401'; Status = 401; Reason = 'role'; Detail = 'read-refused' }
        @{ Name = '403'; Status = 403; Reason = 'role'; Detail = 'read-refused' }
        @{ Name = '429'; Status = 429; Reason = 'engine-error'; Detail = 'read-failed' }
        @{ Name = '500'; Status = 500; Reason = 'engine-error'; Detail = 'read-failed' }
        @{ Name = '400'; Status = 400; Reason = 'engine-error'; Detail = 'read-failed' }
    )
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $script:RepoRoot 'tests' 'twin-fidelity' '_common.ps1')
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $script:Lib 'TwinGuardrails.psm1'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'guardrails'
    Import-Module (Join-Path $script:Lib 'ScanJson.psm1')
    Import-Module (Join-Path $script:Lib 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:Lib 'StageModule.Common.psm1')
    Import-Module (Join-Path $script:Lib 'StageOrchestrator.psm1')
    Import-Module (Join-Path $script:Lib 'TwinStack.psm1')
    Import-Module $script:ModulePath

    $script:Sub = [guid]::NewGuid().ToString()
    # The three built-in definition ids: data of this test, never of a file under src/scripts or of a fixture.
    $script:DefinitionId = [ordered]@{
        'nic-public-ip'          = '/providers/Microsoft.Authorization/policyDefinitions/83a86a26-fd1f-447c-b59d-e51f44264114'
        'allowed-locations'      = '/providers/Microsoft.Authorization/policyDefinitions/e56962a6-4747-49cd-b67b-bf8b01975c4c'
        'blocked-resource-types' = '/providers/Microsoft.Authorization/policyDefinitions/6c112d4e-5bc7-47ae-a041-ea2d9dccd749'
    }
    $script:DisplayName = @{ 'nic-public-ip' = 'Network interfaces should not have public IPs'; 'allowed-locations' = 'Allowed locations'; 'blocked-resource-types' = 'Not allowed resource types' }
    $script:Eight = @(
        'Microsoft.Network/virtualNetworks/virtualNetworkPeerings', 'Microsoft.Network/publicIPAddresses', 'Microsoft.Network/natGateways', 'Microsoft.Network/azureFirewalls'
        'Microsoft.Network/bastionHosts', 'Microsoft.Network/virtualNetworkGateways', 'Microsoft.Network/localNetworkGateways', 'Microsoft.Network/connections'
    )

    function Get-GoodOption {
        param([hashtable]$Change = @{}, [string[]]$Remove = @())
        $option = @{ effect = 'Deny'; blockedResourceTypes = [string[]]@($script:Eight); allowedLocations = [string[]]@() }
        foreach ($key in $Change.Keys) { $option[$key] = $Change[$key] }
        foreach ($key in $Remove) { $option.Remove($key) }
        $option
    }

    function New-GuardContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([string]$RunId = 'run-1', [datetime]$Deadline = ([datetime]::UtcNow.AddMinutes(30)), [string]$ArtifactsDir = (Join-Path $TestDrive 'artifacts'))
        $group = Get-TwinGroupName -RunId $RunId
        $vnet = "/subscriptions/$($script:Sub)/resourceGroups/$group/providers/Microsoft.Network/virtualNetworks/vnet-1"
        $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $vnet } } }
        New-StageContext -Stage deploy -RunId $RunId -SubscriptionId $script:Sub -Region westus -SourceCellRg 'rg-source-1' -TwinRg $group -CellType validation-twin -ArtifactsDir $ArtifactsDir -Stage1Result $stage1 -DeadlineUtc $Deadline
    }

    function Read-GuardFixture {
        param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Group)
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot $Name)).Replace('<subscription-id>', $script:Sub).Replace('rg-1', $Group).Replace('<definition-id>', $script:DefinitionId['nic-public-ip'].Split('/')[-1])
        ConvertFrom-Json -InputObject $text
    }

    # A scripted answer for the one read: a value, a status that fails, or the word deadline. Every call is logged.
    function Install-GuardRest {
        param([Parameter(Mandatory)]$World)
        $w = $World
        Mock Invoke-ScanAzRest -ModuleName TwinGuardrails -MockWith {
            param($Uri, $Method)
            $verb = $(if ($Method) { [string]$Method } else { 'GET' })
            $w.Call.Add("$verb $Uri")
            $step = $w.Answer
            if ($step -is [int]) {
                $exception = [ScanAzRestFailed]::new(1, $step, 'Code', [string[]]@(), "az rest failed: exit code 1, status $step, service code Code.")
                throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            if ($step -is [string] -and $step -ceq 'deadline') {
                throw [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('deadline'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            $step
        }.GetNewClosure()
    }

    function Install-GuardPermission {
        param([Parameter(Mandatory)]$World)
        $w = $World
        Mock Get-TwinEffectivePermission -ModuleName TwinGuardrails -MockWith {
            $w.PermissionCall++
            $w.Permission
        }.GetNewClosure()
    }

    # The syntax-tree scans of the files of the group; each is proved on planted text in the tests below.
    function ConvertTo-ScanTree {
        param([Parameter(Mandatory)][string]$Text)
        $tokens = $null; $parseErrors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count -gt 0) { throw "Parse error: $($parseErrors[0].Message)" }
        $tree
    }
    function Find-StringLiteral {
        param([Parameter(Mandatory)]$Tree, [Parameter(Mandatory)][string]$Pattern)
        $isText = { param($n) $n -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $n -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }
        @($Tree.FindAll($isText, $true) | Where-Object { $_.Value -match $Pattern } | ForEach-Object { [pscustomobject]@{ Line = $_.Extent.StartLineNumber; Text = $_.Value } })
    }
    function Find-CommandCall {
        param([Parameter(Mandatory)]$Tree, [Parameter(Mandatory)][string]$NamePattern)
        @($Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object { $_.GetCommandName() -match $NamePattern } | ForEach-Object { [pscustomobject]@{ Line = $_.Extent.StartLineNumber; Text = $_.GetCommandName(); Ast = $_ } })
    }
    function Find-FunctionName {
        param([Parameter(Mandatory)]$Tree, [Parameter(Mandatory)][string]$NamePattern)
        @($Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | Where-Object { $_.Name -match $NamePattern } | ForEach-Object { $_.Name })
    }

    # The walker of a compiled template: every resource, at every depth (a nested deployment holds a template of its own), and every string anywhere in it.
    function Get-TemplateResource {
        param([Parameter(Mandatory)]$Template, [int]$Depth = 0)
        $resources = $Template.resources
        $items = $(if ($resources -is [System.Management.Automation.PSCustomObject]) { @($resources.PSObject.Properties | ForEach-Object { $_.Value }) } else { @($resources) })
        foreach ($resource in $items) {
            [pscustomobject]@{ Type = [string]$resource.type; ApiVersion = [string]$resource.apiVersion; Resource = $resource; Depth = $Depth }
            $properties = $resource.PSObject.Properties['properties']
            if ($null -ne $properties -and $null -ne $properties.Value -and $null -ne $properties.Value.PSObject.Properties['template']) {
                Get-TemplateResource -Template $properties.Value.template -Depth ($Depth + 1)
            }
        }
    }
    function Get-TemplateString {
        param([AllowNull()]$Node)
        if ($null -eq $Node) { return }
        if ($Node -is [string]) { $Node; return }
        if ($Node -is [System.Collections.IEnumerable]) { foreach ($item in $Node) { Get-TemplateString -Node $item }; return }
        if ($Node -is [System.Management.Automation.PSCustomObject]) { foreach ($property in $Node.PSObject.Properties) { Get-TemplateString -Node $property.Value } }
    }
    function Copy-Template {
        param([Parameter(Mandatory)]$Template)
        ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Template -Depth 100) -Depth 100
    }
    # The invariants of the compiled guardrails template, each returns the violations as text (none: it holds).
    function Find-NonAssignmentResource {
        param([Parameter(Mandatory)]$Template)
        foreach ($item in (Get-TemplateResource -Template $Template)) { if ($item.Type -cne 'Microsoft.Authorization/policyAssignments') { "resource: $($item.Type)" } }
        if (@(Get-TemplateResource -Template $Template | Where-Object { $_.Type -ceq 'Microsoft.Authorization/policyAssignments' }).Count -eq 0) { 'no policy assignment' }
    }
    function Find-ResourceOutsideTheGroupScope {
        # Group scope: the template schema is the group deployment schema, and no resource names a scope, a subscription or a management group of its own.
        param([Parameter(Mandatory)]$Template)
        if ([string]$Template.'$schema' -cnotmatch '/deploymentTemplate\.json#\z') { 'the template is not a group-scope deployment' }
        foreach ($item in (Get-TemplateResource -Template $Template)) {
            if ($null -ne $item.Resource.PSObject.Properties['scope']) { "$($item.Type) names a scope" }
            if ($null -ne $item.Resource.PSObject.Properties['subscriptionId'] -or $null -ne $item.Resource.PSObject.Properties['resourceGroup']) { "$($item.Type) names another subscription or group" }
        }
    }
    function Find-BadDefinitionId {
        param([Parameter(Mandatory)]$Template)
        $found = @(Get-TemplateString -Node $Template | Where-Object { $_ -match 'policyDefinitions' -and $_ -notmatch '^\[' })
        if ($found.Count -eq 0) { 'no definition id' }
        foreach ($text in $found) {
            if ($text -cnotmatch '\A/providers/Microsoft\.Authorization/policyDefinitions/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z') { 'a definition id that is not the form of a built-in id' }
        }
    }
}

AfterAll {
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}

Describe 'Get-TwinGuardrailPlan returns exactly three assignments of built-in definitions' {
    It 'has the members schemaVersion, region and assignments, and the three kinds in order with their exact names' {
        $plan = Get-TwinGuardrailPlan -Region 'westus' -Options (Get-GoodOption)
        @($plan.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'region', 'assignments')
        $plan.schemaVersion | Should -BeOfType [int]
        $plan.schemaVersion | Should -Be 1
        $plan.region | Should -BeExactly 'westus'
        @($plan.assignments) | Should -HaveCount 3
        @($plan.assignments | ForEach-Object { $_.kind }) | Should -Be @('nic-public-ip', 'allowed-locations', 'blocked-resource-types')
        @($plan.assignments | ForEach-Object { $_.name }) | Should -Be @('forge-twin-no-public-ip', 'forge-twin-allowed-locations', 'forge-twin-blocked-types')
    }

    It 'gives each assignment the members kind, name, enforcementMode, message, parameters and fixedEffect, with enforcementMode Default' {
        foreach ($assignment in @((Get-TwinGuardrailPlan -Region 'westus' -Options (Get-GoodOption)).assignments)) {
            @($assignment.PSObject.Properties.Name) | Should -Be @('kind', 'name', 'enforcementMode', 'message', 'parameters', 'fixedEffect')
            $assignment.enforcementMode | Should -BeExactly 'Default'
            $assignment.name | Should -Match '\Aforge-twin-[a-z-]+\z'
            $assignment.fixedEffect | Should -BeOfType [bool]
        }
    }

    It 'gives each assignment a fixed ASCII sentence as its message, and a different one each, that names no resource' {
        $message = @((Get-TwinGuardrailPlan -Region 'westus' -Options (Get-GoodOption)).assignments | ForEach-Object { $_.message })
        @($message | Select-Object -Unique) | Should -HaveCount 3
        foreach ($text in $message) {
            $text | Should -Match '\A[\x20-\x7E]{20,200}\z'
            $text | Should -Not -Match 'westus|rg-|/subscriptions/'
        }
        $other = @((Get-TwinGuardrailPlan -Region 'eastus2' -Options (Get-GoodOption -Change @{ allowedLocations = @('centralus') })).assignments | ForEach-Object { $_.message })
        ($other -join '|') | Should -BeExactly ($message -join '|')
    }

    It 'holds no policy definition id and no GUID-shaped text anywhere in the plan (PowerShell carries the kind words only)' {
        $text = ConvertTo-ScanJson -InputObject (Get-TwinGuardrailPlan -Region 'westus' -Options (Get-GoodOption)) -Depth 20
        $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
        $text | Should -Not -Match 'policyDefinitions|/providers/'
    }

    It 'sends no parameter to the network interface rule, which keeps its fixed effect deny, and records fixedEffect true for it alone' {
        foreach ($effect in @('Deny', 'Audit')) {
            $plan = Get-TwinGuardrailPlan -Region 'westus' -Options (Get-GoodOption -Change @{ effect = $effect })
            $nic = @($plan.assignments | Where-Object { $_.kind -ceq 'nic-public-ip' })[0]
            @($nic.parameters.Keys) | Should -HaveCount 0
            $nic.fixedEffect | Should -BeTrue
            @($plan.assignments | Where-Object { $_.fixedEffect }) | Should -HaveCount 1
        }
    }

    It 'sends the effect option as that word, and only that word, to the two definitions that have the parameter effect' {
        foreach ($effect in @('Deny', 'Audit')) {
            $plan = Get-TwinGuardrailPlan -Region 'westus' -Options (Get-GoodOption -Change @{ effect = $effect })
            foreach ($kind in @('allowed-locations', 'blocked-resource-types')) {
                $assignment = @($plan.assignments | Where-Object { $_.kind -ceq $kind })[0]
                $assignment.parameters['effect'] | Should -BeExactly $effect
                $assignment.fixedEffect | Should -BeFalse
            }
        }
    }

    It 'adds the locations that the customer names after the region, never replaces the region, keeps the order and drops a repeat' {
        $plan = Get-TwinGuardrailPlan -Region 'westus' -Options (Get-GoodOption -Change @{ allowedLocations = @('eastus2', 'westus', 'centralus', 'eastus2') })
        $list = @(@($plan.assignments | Where-Object { $_.kind -ceq 'allowed-locations' })[0].parameters['listOfAllowedLocations'])
        $list | Should -Be @('westus', 'eastus2', 'centralus')
    }

    It 'sends a one-item list of locations as a list, and the blocked types as a list' {
        $plan = Get-TwinGuardrailPlan -Region 'westus' -Options (Get-GoodOption)
        $json = ConvertTo-ScanJson -InputObject $plan -Depth 20
        $json | Should -Match '"listOfAllowedLocations":\s*\[\s*"westus"\s*\]'
        $json | Should -Match '"listOfResourceTypesNotAllowed":\s*\['
    }

    It 'takes at most ten extra locations (10 is accepted, 11 is refused) and the boundary lengths of a location (2 and 30 characters)' {
        $ten = @(1..10 | ForEach-Object { 'loc' + $_ })
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ allowedLocations = $ten })).Valid | Should -BeTrue
        $eleven = @(1..11 | ForEach-Object { 'loc' + $_ })
        $verdict = Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ allowedLocations = $eleven })
        $verdict.Valid | Should -BeFalse
        $verdict.Detail | Should -BeExactly 'allowed-locations-option'
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ allowedLocations = @('ab') })).Valid | Should -BeTrue
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ allowedLocations = @('a' + ('b' * 29)) })).Valid | Should -BeTrue
    }

    It 'refuses a location that is not a lower-case word, at the first, a middle and the last position, with the detail allowed-locations-option: <Name>' -ForEach $script:BadLocation {
        $bad = & $Make
        foreach ($position in 0..2) {
            [object[]]$list = @('eastus', 'centralus', 'northeurope')
            $list[$position] = $bad
            $verdict = Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ allowedLocations = $list })
            $verdict.Valid | Should -BeFalse -Because "position $position"
            $verdict.Reason | Should -BeExactly 'customer-config'
            $verdict.Detail | Should -BeExactly 'allowed-locations-option'
        }
    }

    It 'refuses an allowedLocations that is not a list (a text, a number, a dictionary)' {
        foreach ($value in @('eastus', 5, @{ a = 1 })) {
            (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ allowedLocations = $value })).Detail | Should -BeExactly 'allowed-locations-option'
        }
    }
}

Describe 'Test-TwinGuardrailOption and the region refuse by name, type and range' {
    It 'accepts the defaults and returns the checked values' {
        $verdict = Test-TwinGuardrailOption -Options (Get-GoodOption)
        $verdict.Valid | Should -BeTrue
        $verdict.Reason | Should -BeNullOrEmpty
        $verdict.Detail | Should -BeNullOrEmpty
        $verdict.Option.Effect | Should -BeExactly 'Deny'
        @($verdict.Option.BlockedResourceType) | Should -Be $script:Eight
        @($verdict.Option.AllowedLocation) | Should -HaveCount 0
    }

    It 'accepts the effect Audit' {
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ effect = 'Audit' })).Option.Effect | Should -BeExactly 'Audit'
    }

    It 'refuses an effect that is not exactly Deny or Audit, with the detail effect-option: <Name>' -ForEach $script:BadEffect {
        $verdict = Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ effect = (& $Make) })
        $verdict.Valid | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'customer-config'
        $verdict.Detail | Should -BeExactly 'effect-option'
        $verdict.Key | Should -BeExactly 'effect'
    }

    It 'refuses an option name that is not exactly one of the three, in any letter case, naming it and never a value: <Name>' -ForEach $script:BadOptionName {
        # A Hashtable of PowerShell is case-insensitive, so a key that differs in letter case only would replace the key that is there: this one is ordinal, as a manifest read from JSON can be.
        $options = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        foreach ($entry in (Get-GoodOption).GetEnumerator()) { $options[[string]$entry.Key] = $entry.Value }
        $options[$Key] = 'a-value-that-must-not-be-shown'
        $verdict = Test-TwinGuardrailOption -Options $options
        $verdict.Valid | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'customer-config'
        $verdict.Detail | Should -BeExactly 'unknown-option'
        $verdict.Key | Should -Not -Match 'must-not-be-shown'
        $verdict.Key | Should -Match '\A[\x20-\x7E]*\z'
    }

    It 'refuses a missing option (the defaults are merged by the orchestrator and live in the descriptor): <Name>' -ForEach @(
        @{ Name = 'effect'; Remove = 'effect'; Detail = 'effect-option' }
        @{ Name = 'blockedResourceTypes'; Remove = 'blockedResourceTypes'; Detail = 'blocked-types-option' }
        @{ Name = 'allowedLocations'; Remove = 'allowedLocations'; Detail = 'allowed-locations-option' }
    ) {
        $verdict = Test-TwinGuardrailOption -Options (Get-GoodOption -Remove @($Remove))
        $verdict.Valid | Should -BeFalse
        $verdict.Detail | Should -BeExactly $Detail
    }

    It 'refuses options that are not a dictionary, with the detail options, and treats no options as missing ones' {
        foreach ($value in @('effect', 5, @('effect'))) { (Test-TwinGuardrailOption -Options $value).Detail | Should -BeExactly 'options' }
        (Test-TwinGuardrailOption -Options $null).Detail | Should -BeExactly 'effect-option'
        (Test-TwinGuardrailOption -Options @{}).Detail | Should -BeExactly 'effect-option'
    }

    It 'takes the default blocked types as they are and keeps the order of the request: the eight, then what it adds' {
        $added = $script:Eight + @('Microsoft.Network/routeTables', 'Microsoft.Network/virtualNetworks/subnets')
        $verdict = Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ blockedResourceTypes = $added })
        $verdict.Valid | Should -BeTrue
        @($verdict.Option.BlockedResourceType) | Should -Be $added
        $plan = Get-TwinGuardrailPlan -Region 'westus' -Options (Get-GoodOption -Change @{ blockedResourceTypes = $added })
        @(@($plan.assignments | Where-Object { $_.kind -ceq 'blocked-resource-types' })[0].parameters['listOfResourceTypesNotAllowed']) | Should -Be $added
    }

    It 'refuses a request that removes any one of the eight, with the detail blocked-types-option: <Removed>' -ForEach @(
        @{ Removed = 'Microsoft.Network/virtualNetworks/virtualNetworkPeerings'; Index = 0 }
        @{ Removed = 'Microsoft.Network/publicIPAddresses'; Index = 1 }
        @{ Removed = 'Microsoft.Network/natGateways'; Index = 2 }
        @{ Removed = 'Microsoft.Network/azureFirewalls'; Index = 3 }
        @{ Removed = 'Microsoft.Network/bastionHosts'; Index = 4 }
        @{ Removed = 'Microsoft.Network/virtualNetworkGateways'; Index = 5 }
        @{ Removed = 'Microsoft.Network/localNetworkGateways'; Index = 6 }
        @{ Removed = 'Microsoft.Network/connections'; Index = 7 }
    ) {
        $list = @($script:Eight | Where-Object { $_ -cne $Removed })
        $list | Should -HaveCount 7
        $verdict = Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ blockedResourceTypes = $list })
        $verdict.Valid | Should -BeFalse
        $verdict.Reason | Should -BeExactly 'customer-config'
        $verdict.Detail | Should -BeExactly 'blocked-types-option'
        $replaced = @($script:Eight)
        $replaced[$Index] = 'Microsoft.Network/routeTables'
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ blockedResourceTypes = $replaced })).Detail | Should -BeExactly 'blocked-types-option'
    }

    It 'refuses an empty list of blocked types and a list that is not a list' {
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ blockedResourceTypes = [string[]]@() })).Detail | Should -BeExactly 'blocked-types-option'
        foreach ($value in @('Microsoft.Network/publicIPAddresses', 5, @{ a = 1 })) {
            (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ blockedResourceTypes = $value })).Detail | Should -BeExactly 'blocked-types-option'
        }
    }

    It 'refuses a type string that is not Provider.Namespace/type with one optional child, at the first, a middle and the last position: <Name>' -ForEach $script:BadType {
        $bad = & $Make
        foreach ($index in @(0, 5, 10)) {
            [object[]]$list = @($script:Eight + @('Microsoft.Network/routeTables', 'Microsoft.Network/virtualNetworks/subnets', 'Microsoft.Compute/virtualMachines'))
            $list[$index] = $bad
            $verdict = Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ blockedResourceTypes = $list })
            $verdict.Valid | Should -BeFalse -Because "index $index"
            $verdict.Detail | Should -BeExactly 'blocked-types-option'
        }
    }

    It 'refuses a duplicate type, ignoring letter case, whether it repeats one of the eight or an added one' {
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ blockedResourceTypes = ($script:Eight + @('microsoft.network/publicipaddresses')) })).Detail | Should -BeExactly 'blocked-types-option'
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ blockedResourceTypes = ($script:Eight + @('Microsoft.Network/routeTables', 'MICROSOFT.NETWORK/ROUTETABLES')) })).Detail | Should -BeExactly 'blocked-types-option'
    }

    It 'takes at most 50 types (50 is accepted, 51 is refused)' {
        $extra = @(1..42 | ForEach-Object { 'Microsoft.Test/type' + $_ })
        $fifty = $script:Eight + $extra
        $fifty | Should -HaveCount 50
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ blockedResourceTypes = $fifty })).Valid | Should -BeTrue
        $fiftyOne = $fifty + @('Microsoft.Test/type43')
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ blockedResourceTypes = $fiftyOne })).Detail | Should -BeExactly 'blocked-types-option'
    }

    It 'accepts a type with a child, and a type in any letter case, as the shape allows it' {
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ blockedResourceTypes = ($script:Eight + @('Microsoft.Network/virtualNetworks/subnets', 'microsoft.compute/virtualmachines')) })).Valid | Should -BeTrue
    }

    It 'accepts the eight in another letter case as the eight (ARM type names mix letter case)' {
        $lower = @($script:Eight | ForEach-Object { $_.ToLowerInvariant() })
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ blockedResourceTypes = $lower })).Valid | Should -BeTrue
    }

    It 'refuses a region that is not a region word, with the reason region, before it looks at the options: <Name>' -ForEach $script:BadRegion {
        $thrown = $null
        try { $null = Get-TwinGuardrailPlan -Region $Value -Options @{ effect = 'bad' } }
        catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinGuardrailRefused'
        $thrown.Exception.Reason | Should -BeExactly 'region'
    }

    It 'accepts the boundary regions: 3 and 30 characters' {
        { Get-TwinGuardrailPlan -Region 'abc' -Options (Get-GoodOption) } | Should -Not -Throw
        { Get-TwinGuardrailPlan -Region ('a' + ('b' * 29)) -Options (Get-GoodOption) } | Should -Not -Throw
    }

    It 'throws the typed TwinGuardrailRefused for a refused option with its reason, detail and key, and a message that shows no value' {
        $thrown = $null
        try { $null = Get-TwinGuardrailPlan -Region 'westus' -Options (Get-GoodOption -Change @{ effect = 'a-value-that-must-not-be-shown' }) }
        catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'TwinGuardrailRefused'
        $thrown.Exception | Should -BeOfType 'TwinGuardrailRefused'
        $thrown.Exception.Reason | Should -BeExactly 'customer-config'
        $thrown.Exception.Detail | Should -BeExactly 'effect-option'
        $thrown.Exception.Key | Should -BeExactly 'effect'
        $thrown.Exception.Message | Should -Not -Match 'must-not-be-shown'
    }

    It 'does not change the options that it is given' {
        $options = Get-GoodOption -Change @{ allowedLocations = @('eastus2'); effect = 'Audit' }
        $before = ConvertTo-Json -InputObject $options -Depth 5 -Compress
        $null = Get-TwinGuardrailPlan -Region 'westus' -Options $options
        (ConvertTo-Json -InputObject $options -Depth 5 -Compress) | Should -BeExactly $before
    }
}

Describe 'Test-TwinGuardrailRole reads the permissions through TwinStack and matches with its matcher' {
    BeforeEach {
        $script:World = [pscustomobject]@{ Permission = $null; PermissionCall = 0 }
        Install-GuardPermission -World $script:World
    }

    It 'allows the write action for a permission shape and refuses it for another: <Name>' -ForEach $script:PermissionCase {
        $script:World.Permission = [pscustomobject]@{ State = 'ok'; Permission = @([pscustomobject]@{ actions = [string[]]$Allow; notActions = [string[]]$Deny }) }
        $verdict = Test-TwinGuardrailRole -Context (New-GuardContext)
        $verdict.Ok | Should -Be $Ok
        if ($Ok) { $verdict.Detail | Should -BeNullOrEmpty } else { $verdict.Detail | Should -BeExactly 'missing-action' }
        $script:World.PermissionCall | Should -Be 1
    }

    It 'allows the action when one entry of several grants it' {
        $script:World.Permission = [pscustomobject]@{ State = 'ok'; Permission = @(
                [pscustomobject]@{ actions = [string[]]@('Microsoft.Network/*'); notActions = [string[]]@() }
                [pscustomobject]@{ actions = [string[]]@('Microsoft.Authorization/policyAssignments/write'); notActions = [string[]]@() }) }
        (Test-TwinGuardrailRole -Context (New-GuardContext)).Ok | Should -BeTrue
    }

    It 'says probe-unavailable when the permissions cannot be read, whatever they hold' {
        $script:World.Permission = [pscustomobject]@{ State = 'unreadable'; Permission = @([pscustomobject]@{ actions = [string[]]@('*'); notActions = [string[]]@() }) }
        $verdict = Test-TwinGuardrailRole -Context (New-GuardContext)
        $verdict.Ok | Should -BeFalse
        $verdict.Detail | Should -BeExactly 'probe-unavailable'
    }

    It 'says probe-unavailable for a context without a subscription and reads nothing' {
        $script:World.Permission = [pscustomobject]@{ State = 'ok'; Permission = @() }
        $verdict = Test-TwinGuardrailRole -Context ([pscustomobject]@{ SubscriptionId = '' })
        $verdict.Detail | Should -BeExactly 'probe-unavailable'
        $script:World.PermissionCall | Should -Be 0
    }

    It 'passes the subscription of the context to the read' {
        $script:World.Permission = [pscustomobject]@{ State = 'ok'; Permission = @() }
        $null = Test-TwinGuardrailRole -Context (New-GuardContext)
        Should -Invoke Get-TwinEffectivePermission -ModuleName TwinGuardrails -Times 1 -Exactly -ParameterFilter { $SubscriptionId -ceq $script:Sub }
    }
}

Describe 'Test-TwinGuardrails reads the assignments of the twin group once and says which guardrails are there' {
    BeforeEach {
        $script:World = [pscustomobject]@{ Call = [System.Collections.Generic.List[string]]::new(); Answer = $null }
        Install-GuardRest -World $script:World
        $script:Context = New-GuardContext
    }

    It 'is complete when the three assignments are at the scope of the twin group, with no missing name and no finding' {
        $script:World.Answer = Read-GuardFixture -Name 'assignments-complete.json' -Group $script:Context.TwinRg
        $result = Test-TwinGuardrails -Context $script:Context
        $result.State | Should -BeExactly 'complete'
        $result.Reason | Should -BeNullOrEmpty
        @($result.Present) | Should -Be @('forge-twin-no-public-ip', 'forge-twin-allowed-locations', 'forge-twin-blocked-types')
        @($result.Missing) | Should -HaveCount 0
        @($result.Finding) | Should -HaveCount 0
    }

    It 'is partial when one of the three is missing, and reports it as one finding guardrail-missing that names no resource in its title' {
        $script:World.Answer = Read-GuardFixture -Name 'assignments-partial.json' -Group $script:Context.TwinRg
        $result = Test-TwinGuardrails -Context $script:Context
        $result.State | Should -BeExactly 'partial'
        @($result.Present) | Should -Be @('forge-twin-no-public-ip')
        @($result.Missing) | Should -Be @('forge-twin-allowed-locations', 'forge-twin-blocked-types')
        @($result.Finding) | Should -HaveCount 2
        foreach ($finding in @($result.Finding)) {
            $finding.id | Should -BeExactly 'guardrail-missing'
            $finding.severity | Should -BeExactly 'medium'
            $finding.category | Should -BeExactly 'configuration'
            $finding.title | Should -Match '\A[\x20-\x7E]+\z'
            $finding.title | Should -Not -Match 'forge-twin|rg-|/subscriptions/'
            $finding.resourceRef | Should -BeIn @('forge-twin-allowed-locations', 'forge-twin-blocked-types')
            $finding.remediation | Should -Not -BeNullOrEmpty
        }
        @($result.Finding | ForEach-Object { $_.resourceRef } | Select-Object -Unique) | Should -HaveCount 2
    }

    It 'does not count an assignment of the same name that is inherited from the subscription or a management group, or that sits in another group' {
        $script:World.Answer = Read-GuardFixture -Name 'assignments-inherited.json' -Group $script:Context.TwinRg
        $result = Test-TwinGuardrails -Context $script:Context
        $result.State | Should -BeExactly 'partial'
        @($result.Present) | Should -HaveCount 0
        @($result.Missing) | Should -HaveCount 3
        @($result.Finding) | Should -HaveCount 3
    }

    It 'counts an assignment whose name or scope differs only in letter case, which ARM compares without regard to it' {
        $answer = Read-GuardFixture -Name 'assignments-complete.json' -Group $script:Context.TwinRg
        $answer.value[0].name = $answer.value[0].name.ToUpperInvariant()
        $answer.value[1].properties.scope = $answer.value[1].properties.scope.ToUpperInvariant()
        $script:World.Answer = $answer
        (Test-TwinGuardrails -Context $script:Context).State | Should -BeExactly 'complete'
    }

    It 'does not count an assignment whose name only starts with the exact name, or whose scope is a child of the group' {
        $answer = Read-GuardFixture -Name 'assignments-complete.json' -Group $script:Context.TwinRg
        $answer.value[0].name = $answer.value[0].name + '-2'
        $answer.value[1].properties.scope = $answer.value[1].properties.scope + '/providers/Microsoft.Network/virtualNetworks/vnet-1'
        $script:World.Answer = $answer
        $result = Test-TwinGuardrails -Context $script:Context
        $result.State | Should -BeExactly 'partial'
        @($result.Missing) | Should -Be @('forge-twin-no-public-ip', 'forge-twin-allowed-locations')
    }

    It 'is partial, with all three missing, for an empty list: the read worked and found nothing' {
        $script:World.Answer = [pscustomobject]@{ value = @() }
        $result = Test-TwinGuardrails -Context $script:Context
        $result.State | Should -BeExactly 'partial'
        @($result.Missing) | Should -HaveCount 3
    }

    It 'skips an entry that is not an object or that has no name or no scope, and does not fail' {
        $answer = Read-GuardFixture -Name 'assignments-complete.json' -Group $script:Context.TwinRg
        $answer.value = @($answer.value) + @('text', 5, [pscustomobject]@{ name = 'forge-twin-x' }, [pscustomobject]@{ properties = [pscustomobject]@{ scope = 'x' } }, [pscustomobject]@{ name = 5; properties = [pscustomobject]@{ scope = 5 } })
        $script:World.Answer = $answer
        (Test-TwinGuardrails -Context $script:Context).State | Should -BeExactly 'complete'
    }

    It 'is unavailable with a reason for a failed read: <Name>' -ForEach $script:ReadFailure {
        $script:World.Answer = $Status
        $result = Test-TwinGuardrails -Context $script:Context
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly $Reason
        $result.Detail | Should -BeExactly $Detail
        @($result.Present) | Should -HaveCount 0
        @($result.Finding) | Should -HaveCount 0
        Should -Invoke Invoke-ScanAzRest -ModuleName TwinGuardrails -Times 1 -Exactly
    }

    It 'is unavailable(engine-error) with the detail paged for a nextLink, because the wrapper does not page' {
        $answer = Read-GuardFixture -Name 'assignments-complete.json' -Group $script:Context.TwinRg
        $answer | Add-Member -NotePropertyName nextLink -NotePropertyValue 'next-page-token'
        $script:World.Answer = $answer
        $result = Test-TwinGuardrails -Context $script:Context
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'engine-error'
        $result.Detail | Should -BeExactly 'paged'
    }

    It 'treats an empty nextLink as no next page' {
        $answer = Read-GuardFixture -Name 'assignments-complete.json' -Group $script:Context.TwinRg
        $answer | Add-Member -NotePropertyName nextLink -NotePropertyValue ''
        $script:World.Answer = $answer
        (Test-TwinGuardrails -Context $script:Context).State | Should -BeExactly 'complete'
    }

    It 'is unavailable(engine-error) with the detail read-shape for an empty answer or one that has no value list: <Name>' -ForEach @(
        @{ Name = 'null'; Make = { $null } }
        @{ Name = 'no value member'; Make = { [pscustomobject]@{ items = @() } } }
        @{ Name = 'a text value'; Make = { [pscustomobject]@{ value = 'x' } } }
        @{ Name = 'a text answer'; Make = { 'x' } }
    ) {
        $script:World.Answer = & $Make
        $result = Test-TwinGuardrails -Context $script:Context
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'engine-error'
        $result.Detail | Should -BeExactly 'read-shape'
    }

    It 'lets a passed deadline through as ScanDeadlineExceeded, which the orchestrator turns into unavailable(timeout)' {
        $script:World.Answer = 'deadline'
        { Test-TwinGuardrails -Context $script:Context } | Should -Throw -ExceptionType ([ScanDeadlineExceeded])
    }

    It 'is unavailable(customer-config) with the detail context, and reads nothing, for a context without a valid subscription or group: <Name>' -ForEach @(
        @{ Name = 'no subscription'; Subscription = ''; Group = 'rg-forge-dt-16c-run-1' }
        @{ Name = 'an upper-case subscription'; Subscription = '00000000-0000-0000-0000-00000000000A'; Group = 'rg-forge-dt-16c-run-1' }
        @{ Name = 'no group'; Subscription = '00000000-0000-0000-0000-000000000003'; Group = '' }
        @{ Name = 'a group with a slash'; Subscription = '00000000-0000-0000-0000-000000000003'; Group = 'rg/x' }
        @{ Name = 'a group with a parenthesis'; Subscription = '00000000-0000-0000-0000-000000000003'; Group = 'rg-(x)' }
        @{ Name = 'a group that ends in a period'; Subscription = '00000000-0000-0000-0000-000000000003'; Group = 'rg-x.' }
        @{ Name = 'a group with a trailing line feed'; Subscription = '00000000-0000-0000-0000-000000000003'; Group = "rg-x`n" }
        @{ Name = 'a group of 91 characters'; Subscription = '00000000-0000-0000-0000-000000000003'; Group = ('a' * 91) }
    ) {
        $context = [pscustomobject]@{ SubscriptionId = $Subscription; TwinRg = $Group }
        $result = Test-TwinGuardrails -Context $context
        $result.State | Should -BeExactly 'unavailable'
        $result.Reason | Should -BeExactly 'customer-config'
        $result.Detail | Should -BeExactly 'context'
        Should -Invoke Invoke-ScanAzRest -ModuleName TwinGuardrails -Times 0 -Exactly
    }

    It 'accepts the boundary group names: 1 character, 90 characters' {
        $script:World.Answer = [pscustomobject]@{ value = @() }
        foreach ($name in @('a', ('a' * 90))) {
            (Test-TwinGuardrails -Context ([pscustomobject]@{ SubscriptionId = $script:Sub; TwinRg = $name })).State | Should -BeExactly 'partial'
        }
    }
}

Describe 'The constants and the sources: one api-version, no policy id, no second reader or matcher' {
    BeforeAll {
        $script:ModuleText = [System.IO.File]::ReadAllText($script:ModulePath)
        $script:ModuleTree = ConvertTo-ScanTree -Text $script:ModuleText
    }

    It 'holds no policy definition id and no GUID-shaped text in the file' {
        $script:ModuleText | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
        $script:ModuleText | Should -Not -Match 'policyDefinitions'
    }

    It 'calls Get-TwinEffectivePermission and Test-TwinActionAllowed of TwinStack, and defines no reader or matcher of its own' {
        @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\AGet-TwinEffectivePermission\z') | Should -HaveCount 1
        @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\ATest-TwinActionAllowed\z') | Should -HaveCount 1
        @(Find-FunctionName -Tree $script:ModuleTree -NamePattern 'Permission|ActionAllowed|Matcher') | Should -HaveCount 0
    }

    It 'holds no permissions api-version and no permissions path of its own' {
        $script:ModuleText | Should -Not -Match '2022-04-01'
        @(Find-StringLiteral -Tree $script:ModuleTree -Pattern '(?i)/permissions') | Should -HaveCount 0
    }

    It 'imports TwinStack plainly: Import-Module -Name <path> -ErrorAction Stop, no -Force and no -Global' {
        $import = @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\AImport-Module\z' | Where-Object { $_.Ast.Extent.Text -match 'TwinStack\.psm1' })
        $import | Should -HaveCount 1
        $import[0].Ast.Extent.Text | Should -Match '-Name\s'
        $import[0].Ast.Extent.Text | Should -Match '-ErrorAction\s+Stop'
        $script:ModuleText | Should -Not -Match '(?i)import-module[^\r\n]*-(Force|Global)'
    }

    It 'starts no process and calls no az, no Invoke-RestMethod and no Invoke-WebRequest, and sends no PUT, PATCH or DELETE' {
        @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\A(az|az\.cmd|az\.exe|Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Start-Process|Invoke-Expression|iex)\z') | Should -HaveCount 0
        @(Find-StringLiteral -Tree $script:ModuleTree -Pattern '\A(?i:put|patch|delete|post)\z') | Should -HaveCount 0
    }

    It 'has no Write-Host, no empty catch block and no deferred-work marker' {
        @(Find-CommandCall -Tree $script:ModuleTree -NamePattern '\AWrite-Host\z') | Should -HaveCount 0
        $script:ModuleText | Should -Not -Match 'catch\s*\{\s*\}'
        $script:ModuleText | Should -Not -Match '(?i)\b(TODO|FIXME|HACK|XXX)\b'
    }

    It 'exports exactly the four functions' {
        $names = @((Get-Module TwinGuardrails).ExportedFunctions.Keys | Sort-Object)
        $names | Should -Be @('Get-TwinGuardrailPlan', 'Test-TwinGuardrailOption', 'Test-TwinGuardrailRole', 'Test-TwinGuardrails')
    }

    It 'finds a planted GUID, a planted permissions read and a planted az call with the scans above (control)' {
        $planted = ConvertTo-ScanTree -Text "function Get-X { `$id = '83a86a26-fd1f-447c-b59d-e51f44264114'; az rest --url '/subscriptions/x/providers/Microsoft.Authorization/permissions'; Invoke-RestMethod 'x' }"
        @(Find-StringLiteral -Tree $planted -Pattern '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-').Count | Should -Be 1
        @(Find-StringLiteral -Tree $planted -Pattern '(?i)/permissions').Count | Should -Be 1
        @(Find-CommandCall -Tree $planted -NamePattern '\A(az|Invoke-RestMethod)\z').Count | Should -Be 2
        @(Find-FunctionName -Tree (ConvertTo-ScanTree -Text 'function Test-MyActionAllowed { 1 }') -NamePattern 'ActionAllowed').Count | Should -Be 1
    }
}

Describe 'the module entrypoint twin-guardrails.ps1 answers the pre-flight and returns one stage-module result' {
    BeforeAll {
        $script:EntryPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'deploy' 'twin-guardrails.ps1'
        $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'deploy' 'twin-guardrails.json'
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        function Get-DescriptorDefault { ConvertFrom-Json -InputObject $script:DescriptorText -AsHashtable -Depth 20 | ForEach-Object { $_['options']['defaults'] } }
        function Invoke-Entry {
            param([Parameter(Mandatory)]$Context, [hashtable]$Options, [switch]$Preflight)
            if ($null -eq $Options) { $Options = Get-DescriptorDefault }
            if ($Preflight) { return , @(& $script:EntryPath -Context $Context -Options $Options -Preflight) }
            & $script:EntryPath -Context $Context -Options $Options
        }
        function Get-AllFile { param([string]$Root) @(Get-ChildItem -LiteralPath $Root -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName.Substring($Root.Length) }) }
    }

    BeforeEach {
        $script:World = [pscustomobject]@{ Permission = [pscustomobject]@{ State = 'ok'; Permission = @([pscustomobject]@{ actions = [string[]]@('Microsoft.Authorization/policyAssignments/write'); notActions = [string[]]@() }) }; PermissionCall = 0 }
        Install-GuardPermission -World $script:World
        $script:Dir = Join-Path $TestDrive ('run-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Force -Path $script:Dir
        $script:Context = New-GuardContext -ArtifactsDir $script:Dir
    }

    Context 'the pre-flight' {
        It 'answers one ok row for each of the three checks, in the order customer-config, region, role, with the documented shape' {
            $rows = Invoke-Entry -Context $script:Context -Preflight
            @($rows) | Should -HaveCount 3
            @($rows | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'region', 'role')
            @($rows | ForEach-Object { $_.kind }) | Should -Be @('customer-config', 'region', 'rbac')
            foreach ($row in $rows) {
                $row.ok | Should -BeOfType [bool]
                $row.ok | Should -BeTrue
                $row.message | Should -Not -BeNullOrEmpty
                $row.PSObject.Properties['remediation'] | Should -BeNullOrEmpty
            }
        }

        It 'ends at the first row that is not ok, and the id of that row is the reason: customer-config for a refused option, naming the option and never its value' {
            $options = Get-DescriptorDefault
            $options['effect'] = 'value-that-must-not-be-shown'
            $rows = Invoke-Entry -Context $script:Context -Options $options -Preflight
            @($rows) | Should -HaveCount 1
            $rows[0].id | Should -BeExactly 'customer-config'
            $rows[0].ok | Should -BeFalse
            $rows[0].kind | Should -BeExactly 'customer-config'
            $rows[0].message | Should -Match 'effect'
            $rows[0].message | Should -Not -Match 'must-not-be-shown'
            $rows[0].remediation | Should -Not -BeNullOrEmpty
            $script:World.PermissionCall | Should -Be 0
        }

        It 'names an option that the module does not have and never its value, in any letter case: <Key>' -ForEach @(@{ Key = 'Effect' }, @{ Key = 'denyMode' }, @{ Key = 'effects' }) {
            $options = Get-DescriptorDefault
            $options[$Key] = 'value-that-must-not-be-shown'
            $rows = Invoke-Entry -Context $script:Context -Options $options -Preflight
            @($rows | Where-Object { -not $_.ok }) | Should -HaveCount 1
            $rows[-1].id | Should -BeExactly 'customer-config'
            $rows[-1].message | Should -Match ([regex]::Escape($Key))
            $rows[-1].message | Should -Not -Match 'must-not-be-shown'
        }

        It 'answers region when the region of the context is not a region word, and reads no permission' {
            $context = New-GuardContext -ArtifactsDir $script:Dir
            $context.Region = 'West US'
            $rows = Invoke-Entry -Context $context -Preflight
            @($rows | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'region')
            $rows[-1].ok | Should -BeFalse
            $rows[-1].kind | Should -BeExactly 'region'
            $script:World.PermissionCall | Should -Be 0
        }

        It 'answers the row role with the kind rbac when the write action is not allowed (the reason is missing-action in the message)' {
            $script:World.Permission = [pscustomobject]@{ State = 'ok'; Permission = @([pscustomobject]@{ actions = [string[]]@('Microsoft.Network/*'); notActions = [string[]]@() }) }
            $rows = Invoke-Entry -Context $script:Context -Preflight
            @($rows | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'region', 'role')
            $rows[-1].ok | Should -BeFalse
            $rows[-1].kind | Should -BeExactly 'rbac'
            $rows[-1].message | Should -Match 'missing-action'
            $rows[-1].remediation | Should -Match 'Resource Policy Contributor'
        }

        It 'answers the same row role with probe-unavailable in its message when the permissions cannot be read' {
            $script:World.Permission = [pscustomobject]@{ State = 'unreadable'; Permission = @() }
            $rows = Invoke-Entry -Context $script:Context -Preflight
            $rows[-1].id | Should -BeExactly 'role'
            $rows[-1].ok | Should -BeFalse
            $rows[-1].kind | Should -BeExactly 'rbac'
            $rows[-1].message | Should -Match 'probe-unavailable'
        }

        It 'never throws: a failure of the read is one row engine-error, and a passed deadline is one row timeout' {
            Mock Get-TwinEffectivePermission -ModuleName TwinGuardrails -MockWith { throw [System.InvalidOperationException]::new('a message that must not be shown') }
            $rows = Invoke-Entry -Context $script:Context -Preflight
            $rows[-1].id | Should -BeExactly 'engine-error'
            $rows[-1].ok | Should -BeFalse
            $rows[-1].message | Should -Not -Match 'must not be shown'
            Mock Get-TwinEffectivePermission -ModuleName TwinGuardrails -MockWith { throw [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('deadline'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) }
            $rows = Invoke-Entry -Context $script:Context -Preflight
            $rows[-1].id | Should -BeExactly 'timeout'
            $rows[-1].ok | Should -BeFalse
        }

        It 'has no side effect: nothing is written under the artifacts folder or the temp drive' {
            $null = Invoke-Entry -Context $script:Context -Preflight
            Get-AllFile -Root $script:Dir | Should -HaveCount 0
            $options = Get-DescriptorDefault
            $options['effect'] = 'bad'
            $null = Invoke-Entry -Context $script:Context -Options $options -Preflight
            Get-AllFile -Root $script:Dir | Should -HaveCount 0
        }
    }

    Context 'the body' {
        It 'returns a valid complete result for the descriptor defaults: stage deploy, class twin-builder, advisory, not required, no measurement, no score' {
            $result = Invoke-Entry -Context $script:Context
            $check = Test-StageModuleResult -Result $result
            $check.Valid | Should -BeTrue -Because ($check.Errors -join '; ')
            $result.stage | Should -BeExactly 'deploy'
            $result.module.id | Should -BeExactly 'twin-guardrails'
            $result.module.class | Should -BeExactly 'twin-builder'
            $result.module.maturity | Should -BeExactly 'ga'
            $result.mode | Should -BeExactly 'advisory'
            $result.required | Should -BeFalse
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.fraction | Should -Be 1
            $result.coverage.scope.unit | Should -BeExactly 'assignment'
            $result.coverage.scope.total | Should -Be 3
            $result.coverage.scope.inspected | Should -Be 3
            @($result.findings) | Should -HaveCount 0
            @($result.measurements) | Should -HaveCount 0
            $result.PSObject.Properties['scores'] | Should -BeNullOrEmpty
        }

        It 'writes the plan to stage-modules/deploy/twin-guardrails.plan.json, names it in evidence.artifactPath, and writes nothing else' {
            $result = Invoke-Entry -Context $script:Context
            $result.evidence.artifactPath | Should -BeExactly 'stage-modules/deploy/twin-guardrails.plan.json'
            @($result.evidence.PSObject.Properties.Name) | Should -Be @('artifactPath')
            @(Get-AllFile -Root $script:Dir) | Should -Be @([System.IO.Path]::DirectorySeparatorChar + (Join-Path 'stage-modules' (Join-Path 'deploy' 'twin-guardrails.plan.json')))
        }

        It 'writes UTF-8 without a BOM, ConvertTo-ScanJson -Depth 20 and one line feed at the end, and the plan equals Get-TwinGuardrailPlan' {
            $null = Invoke-Entry -Context $script:Context
            $path = Join-Path $script:Dir 'stage-modules' 'deploy' 'twin-guardrails.plan.json'
            $bytes = [System.IO.File]::ReadAllBytes($path)
            ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
            $bytes[-1] | Should -Be 10
            $bytes[-2] | Should -Not -Be 10
            @($bytes | Where-Object { $_ -eq 13 }) | Should -HaveCount 0
            @($bytes | Where-Object { $_ -gt 127 }) | Should -HaveCount 0
            $expected = (ConvertTo-ScanJson -InputObject (Get-TwinGuardrailPlan -Region 'westus' -Options (Get-DescriptorDefault)) -Depth 20).Replace("`r`n", "`n") + "`n"
            [System.Text.Encoding]::UTF8.GetString($bytes) | Should -BeExactly $expected
        }

        It 'holds in the artifact the members that TwinStage.psm1 reads: schemaVersion, region, and for each assignment kind, name, enforcementMode, message, parameters and fixedEffect' {
            $null = Invoke-Entry -Context $script:Context
            $plan = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:Dir 'stage-modules' 'deploy' 'twin-guardrails.plan.json')))
            $plan.schemaVersion | Should -Be 1
            $plan.region | Should -BeExactly 'westus'
            @($plan.assignments) | Should -HaveCount 3
            foreach ($assignment in @($plan.assignments)) { @($assignment.PSObject.Properties.Name) | Should -Be @('kind', 'name', 'enforcementMode', 'message', 'parameters', 'fixedEffect') }
            @($plan.assignments | Where-Object { $_.fixedEffect }) | Should -HaveCount 1
            @($plan.assignments)[0].kind | Should -BeExactly 'nic-public-ip'
            (@($plan.assignments)[1].parameters.listOfAllowedLocations -join ',') | Should -BeExactly 'westus'
        }

        It 'puts the options into the artifact: the effect, the extra locations and the added types' {
            $options = Get-DescriptorDefault
            $options['effect'] = 'Audit'
            $options['allowedLocations'] = @('eastus2')
            $options['blockedResourceTypes'] = @($options['blockedResourceTypes']) + @('Microsoft.Network/routeTables')
            $null = Invoke-Entry -Context $script:Context -Options $options
            $plan = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:Dir 'stage-modules' 'deploy' 'twin-guardrails.plan.json')))
            @($plan.assignments)[1].parameters.effect | Should -BeExactly 'Audit'
            @($plan.assignments)[2].parameters.effect | Should -BeExactly 'Audit'
            (@($plan.assignments)[1].parameters.listOfAllowedLocations -join ',') | Should -BeExactly 'westus,eastus2'
            @(@($plan.assignments)[2].parameters.listOfResourceTypesNotAllowed) | Should -HaveCount 9
            @(@($plan.assignments)[0].parameters.PSObject.Properties) | Should -HaveCount 0
        }

        It 'is unavailable(role) without a plan when the write action is missing, when the permissions cannot be read, and removes the plan of an earlier run: <Name>' -ForEach @(
            @{ Name = 'a missing action'; Permission = { [pscustomobject]@{ State = 'ok'; Permission = @([pscustomobject]@{ actions = [string[]]@('Microsoft.Network/*'); notActions = [string[]]@() }) } } }
            @{ Name = 'a notActions entry'; Permission = { [pscustomobject]@{ State = 'ok'; Permission = @([pscustomobject]@{ actions = [string[]]@('*'); notActions = [string[]]@('Microsoft.Authorization/policyAssignments/write') }) } } }
            @{ Name = 'an unreadable answer'; Permission = { [pscustomobject]@{ State = 'unreadable'; Permission = @() } } }
        ) {
            $folder = Join-Path $script:Dir 'stage-modules' 'deploy'
            $null = New-Item -ItemType Directory -Force -Path $folder
            [System.IO.File]::WriteAllText((Join-Path $folder 'twin-guardrails.plan.json'), "{}`n")
            $script:World.Permission = & $Permission
            $result = Invoke-Entry -Context $script:Context
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'role'
            $result.PSObject.Properties['evidence'] | Should -BeNullOrEmpty
            Test-Path -LiteralPath (Join-Path $folder 'twin-guardrails.plan.json') | Should -BeFalse
        }

        It 'is unavailable(customer-config) without a plan and without a permission read for a refused option, and leaves the plan of an earlier run alone, as avm-blocks and template-derive do: <Name>' -ForEach @(
            @{ Name = 'a bad effect'; Key = 'effect'; Value = { 'deny' } }
            @{ Name = 'an unknown option'; Key = 'denyMode'; Value = { 'none' } }
            @{ Name = 'a removed blocked type'; Key = 'blockedResourceTypes'; Value = { @('Microsoft.Network/publicIPAddresses') } }
            @{ Name = 'a bad location'; Key = 'allowedLocations'; Value = { @('West US') } }
        ) {
            $folder = Join-Path $script:Dir 'stage-modules' 'deploy'
            $null = New-Item -ItemType Directory -Force -Path $folder
            [System.IO.File]::WriteAllText((Join-Path $folder 'twin-guardrails.plan.json'), "{}`n")
            $options = Get-DescriptorDefault
            $options[$Key] = & $Value
            $result = Invoke-Entry -Context $script:Context -Options $options
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'customer-config'
            $script:World.PermissionCall | Should -Be 0
            [System.IO.File]::ReadAllText((Join-Path $folder 'twin-guardrails.plan.json')) | Should -BeExactly "{}`n"
        }

        It 'is unavailable(region) without a plan and without a permission read when the region is not a region word' {
            $context = New-GuardContext -ArtifactsDir $script:Dir
            $context.Region = 'West US'
            $result = Invoke-Entry -Context $context
            $result.coverage.reason | Should -BeExactly 'region'
            $script:World.PermissionCall | Should -Be 0
            Get-AllFile -Root $script:Dir | Should -HaveCount 0
        }

        It 'is unavailable(timeout), reading nothing, when the deadline has passed, and when the read raises ScanDeadlineExceeded' {
            $late = New-GuardContext -ArtifactsDir $script:Dir -Deadline ([datetime]::UtcNow.AddMinutes(-1))
            $result = Invoke-Entry -Context $late
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'timeout'
            $script:World.PermissionCall | Should -Be 0
            Mock Get-TwinEffectivePermission -ModuleName TwinGuardrails -MockWith { throw [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('deadline'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) }
            $result = Invoke-Entry -Context $script:Context
            $result.coverage.reason | Should -BeExactly 'timeout'
            Get-AllFile -Root $script:Dir | Should -HaveCount 0
        }

        It 'does not change the context or the options that it is given' {
            $options = Get-DescriptorDefault
            $beforeOptions = ConvertTo-Json -InputObject $options -Depth 10 -Compress
            $beforeContext = ConvertTo-Json -InputObject $script:Context -Depth 6 -Compress
            $null = Invoke-Entry -Context $script:Context -Options $options
            (ConvertTo-Json -InputObject $options -Depth 10 -Compress) | Should -BeExactly $beforeOptions
            (ConvertTo-Json -InputObject $script:Context -Depth 6 -Compress) | Should -BeExactly $beforeContext
        }

        It 'reads the permissions at most once in the body' {
            $null = Invoke-Entry -Context $script:Context
            $script:World.PermissionCall | Should -Be 1
        }
    }

    Context 'the file' {
        It 'follows the entrypoint (-Context mandatory, -Options a hashtable, -Preflight a switch), calls no az and no Invoke-RestMethod, and holds no GUID' {
            $text = [System.IO.File]::ReadAllText($script:EntryPath)
            $tree = ConvertTo-ScanTree -Text $text
            $parameter = @($tree.ParamBlock.Parameters)
            ($parameter | ForEach-Object { $_.Name.VariablePath.UserPath }) -join ',' | Should -BeExactly 'Context,Options,Preflight'
            @(Find-CommandCall -Tree $tree -NamePattern '\A(az|az\.cmd|Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Start-Process|Invoke-Expression|iex)\z') | Should -HaveCount 0
            @(Find-CommandCall -Tree $tree -NamePattern '\AWrite-Host\z') | Should -HaveCount 0
            $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
            $text | Should -Not -Match '(?i)import-module[^\r\n]*-(Force|Global)'
        }
    }
}

Describe 'the descriptor twin-guardrails.json' {
    BeforeAll {
        $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'deploy' 'twin-guardrails.json'
        $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -Depth 20
        $script:OptionSchemaText = ConvertTo-Json -InputObject $script:Descriptor.options.schema -Depth 20
    }

    It 'validates under the descriptor schema of the catalog' {
        (Test-Json -Json $script:DescriptorText -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeTrue
        (Test-Json -Json $script:DescriptorText.Replace('"retires": []', '"retires": [], "extra": 1') -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'carries the members of the descriptor and the choices of the module' {
        $d = $script:Descriptor
        $d.id | Should -BeExactly 'twin-guardrails'
        $d.stage | Should -BeExactly 'deploy'
        $d.class | Should -BeExactly 'twin-builder'
        $d.tier | Should -BeExactly 'P2'
        $d.native | Should -BeTrue
        $d.group | Should -BeExactly 'twin-fidelity'
        $d.status | Should -BeExactly 'in-development'
        $d.maturity | Should -BeExactly 'ga'
        $d.weight | Should -Be 1
        @($d.appliesTo) | Should -Be @('environment')
        $d.verdictSource | Should -BeExactly 'control-plane'
        @($d.retires) | Should -HaveCount 0
        $d.implementation.script | Should -BeExactly 'twin-guardrails.ps1'
        @($d.docs) | Should -Be @('S01', 'S05', 'S06', 'S07')
        $d.billing.model | Should -BeExactly 'none'
        @($d.egress) | Should -HaveCount 0
        @($d.reasons) | Should -Be @('twin-not-provisioned')
        @($d.prerequisites | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'region', 'role')
    }

    It 'is disabled, advisory and not required in all five CELL types' {
        $cells = @($script:Descriptor.defaults.byCellType.PSObject.Properties)
        $cells | Should -HaveCount 5
        foreach ($cell in $cells) {
            $cell.Value.enabled | Should -BeFalse -Because $cell.Name
            $cell.Value.mode | Should -BeExactly 'advisory' -Because $cell.Name
            $cell.Value.required | Should -BeFalse -Because $cell.Name
        }
    }

    It 'declares one identity role, Resource Policy Contributor at the subscription, as data (the group grants none), and no timeoutMinutes' {
        @($script:Descriptor.identityRoles) | Should -HaveCount 1
        $role = @($script:Descriptor.identityRoles)[0]
        $role.kind | Should -BeExactly 'builtin'
        $role.name | Should -BeExactly 'Resource Policy Contributor'
        $role.scope | Should -BeExactly 'subscription'
        $role.reason | Should -Match 'Data only'
        $script:DescriptorText | Should -Not -Match 'timeoutMinutes'
        $script:DescriptorText | Should -Not -Match '(?i)stack\s*owner'
    }

    It 'closes the option schema, gives it no $id and ends every pattern in (?![\s\S]) and not in \z (the schema engine)' {
        $script:Descriptor.options.schema.additionalProperties | Should -BeFalse
        $script:Descriptor.options.schema.PSObject.Properties['$id'] | Should -BeNullOrEmpty
        @($script:Descriptor.options.schema.properties.PSObject.Properties.Name) | Should -Be @('effect', 'blockedResourceTypes', 'allowedLocations')
        $patterns = @($script:Descriptor.options.schema.properties.blockedResourceTypes.items.pattern, $script:Descriptor.options.schema.properties.allowedLocations.items.pattern)
        $patterns | Should -HaveCount 2
        ([regex]::Matches($script:DescriptorText, '"pattern":')).Count | Should -Be 2
        foreach ($pattern in $patterns) { $pattern.EndsWith('(?![\s\S])') | Should -BeTrue; $pattern.Contains('\z') | Should -BeFalse }
    }

    It 'holds defaults that the option schema accepts and that Test-TwinGuardrailOption accepts: the eight types, effect Deny, no extra location' {
        $defaults = $script:Descriptor.options.defaults
        (Test-Json -Json (ConvertTo-Json -InputObject $defaults -Depth 10) -Schema $script:OptionSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        $defaults.effect | Should -BeExactly 'Deny'
        @($defaults.blockedResourceTypes) | Should -Be $script:Eight
        @($defaults.allowedLocations) | Should -HaveCount 0
        $verdict = Test-TwinGuardrailOption -Options (ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $defaults -Depth 10) -AsHashtable)
        $verdict.Valid | Should -BeTrue
    }

    It 'enumerates the two effect words that the code accepts, and no other' {
        @($script:Descriptor.options.schema.properties.effect.enum) | Should -Be @('Deny', 'Audit')
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ effect = 'Deny' })).Valid | Should -BeTrue
        (Test-TwinGuardrailOption -Options (Get-GoodOption -Change @{ effect = 'Audit' })).Valid | Should -BeTrue
    }

    It 'refuses through the option schema what the code refuses: <Name>' -ForEach @(
        @{ Name = 'the effect deny in lower case'; Json = '{"effect":"deny"}' }
        @{ Name = 'the effect Disabled'; Json = '{"effect":"Disabled"}' }
        @{ Name = 'an option of another name'; Json = '{"denyMode":"none"}' }
        @{ Name = 'a location in upper case'; Json = '{"allowedLocations":["WestUS"]}' }
        @{ Name = 'a location of one character'; Json = '{"allowedLocations":["a"]}' }
        @{ Name = 'a location with a line feed at the end'; Json = '{"allowedLocations":["eastus\n"]}' }
        @{ Name = 'a repeated location'; Json = '{"allowedLocations":["eastus","eastus"]}' }
        @{ Name = 'eleven locations'; Json = '{"allowedLocations":["aa","ab","ac","ad","ae","af","ag","ah","ai","aj","ak"]}' }
        @{ Name = 'a type without a slash'; Json = '{"blockedResourceTypes":["Microsoft.Network"]}' }
        @{ Name = 'a type with two children'; Json = '{"blockedResourceTypes":["Microsoft.Network/a/b/c"]}' }
        @{ Name = 'a type with a line feed at the end'; Json = '{"blockedResourceTypes":["Microsoft.Network/routeTables\n"]}' }
        @{ Name = 'a repeated type'; Json = '{"blockedResourceTypes":["Microsoft.Network/routeTables","Microsoft.Network/routeTables"]}' }
    ) {
        (Test-Json -Json $Json -Schema $script:OptionSchemaText -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'accepts through the option schema what the code accepts: the two effect words, a type with a child, 10 locations and 50 types' {
        foreach ($json in @('{"effect":"Audit"}', '{"blockedResourceTypes":["Microsoft.Network/virtualNetworks/subnets"]}', '{"allowedLocations":["aa","ab","ac","ad","ae","af","ag","ah","ai","aj"]}')) {
            (Test-Json -Json $json -Schema $script:OptionSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue -Because $json
        }
        $fifty = @(1..50 | ForEach-Object { 'Microsoft.Test/type' + $_ })
        (Test-Json -Json (ConvertTo-Json -InputObject @{ blockedResourceTypes = $fifty } -Depth 5) -Schema $script:OptionSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        (Test-Json -Json (ConvertTo-Json -InputObject @{ blockedResourceTypes = ($fifty + 'Microsoft.Test/type51') } -Depth 5) -Schema $script:OptionSchemaText -ErrorAction SilentlyContinue) | Should -BeFalse
    }

}
