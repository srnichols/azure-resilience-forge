#Requires -Version 7.4
#Requires -Modules Pester

# src/scripts/dr-pipeline/lib/RestoreRole.psm1, the role plan (Get-RestoreRolePlan), the custom role definitions
# (Get-RestoreRoleDefinition) and the role helper (Invoke-WithRestoreRole). What it guards: the plan is deterministic, follows the
# enabled providers only, gives each row its Lifetime by the scope, merges identical rows and refuses a privileged role, a role given by an id, a custom role
# with a * and a scope or kind that the stage-descriptor contract does not list; the helper refuses a scope in the source group, a protected group, another subscription or one that
# is too broad before it sends anything, assigns to the principal directly with the description of the cleanup handler, records the cleanup ref BEFORE the
# PUT, waits for the probe within a budget with an injectable clock (no test sleeps), runs the script block and revokes through Invoke-RestoreCleanup and the
# role-assignment handler, from one finally block, on success, failure, a passed deadline and an exhausted budget; a failed revoke raises
# RestoreRoleRevokeError and leaves the ref for the end-of-drill cleanup; nested calls revoke the innermost first; the module holds no delete code of its own
# (an AST scan, proven on planted copies). The real wrapper, the real executor and the real handler run over the fake of ARM of the provider suite: az is the
# only thing that is mocked, in the scope of ScanEngine.Common, and the harness runs inside the offline guard.

BeforeDiscovery {
    $script:ScopeLifetimeCase = @(
        @{ Scope = 'twin-rg'; Lifetime = 'run' }
        @{ Scope = 'workspace'; Lifetime = 'standing' }
        @{ Scope = 'subscription'; Lifetime = 'standing' }
        @{ Scope = 'vault'; Lifetime = 'standing' }
        @{ Scope = 'source'; Lifetime = 'standing' }
        @{ Scope = 'storage'; Lifetime = 'standing' }
        @{ Scope = 'key'; Lifetime = 'standing' }
        @{ Scope = 'ledger'; Lifetime = 'standing' }
    )
    $script:PrivilegedNameCase = @(
        @{ Label = 'Owner'; Name = 'Owner' }
        @{ Label = 'Contributor'; Name = 'Contributor' }
        @{ Label = 'User Access Administrator'; Name = 'User Access Administrator' }
        @{ Label = 'Role Based Access Control Administrator'; Name = 'Role Based Access Control Administrator' }
        @{ Label = 'Owner in lower case'; Name = 'owner' }
        @{ Label = 'Contributor in capitals'; Name = 'CONTRIBUTOR' }
        @{ Label = 'a mixed-case User Access Administrator'; Name = 'user ACCESS administrator' }
        @{ Label = 'Contributor with a space around it'; Name = ' Contributor ' }
        @{ Label = 'Security Admin'; Name = 'Security Admin' }
        @{ Label = 'Security Admin in lower case'; Name = 'security admin' }
        @{ Label = 'Security Admin with a space around it'; Name = ' Security Admin ' }
    )
    $script:RoleGuidCase = @(
        @{ Label = 'the Owner role id'; Name = '8e3af657-a8ff-443c-a75c-2fe8c4bcb635' }
        @{ Label = 'a made-up role id'; Name = '00000000-0000-0000-0000-000000000001' }
    )
    $script:WildcardActionCase = @(
        @{ Label = 'a lone star'; Action = '*' }
        @{ Label = 'a provider star'; Action = 'Microsoft.Compute/*' }
        @{ Label = 'a star at the end of a type'; Action = 'Microsoft.Compute/virtualMachines/*' }
        @{ Label = 'a star in front of read'; Action = '*/read' }
        @{ Label = 'a star in the middle'; Action = 'Microsoft.Compute/*/write' }
    )
    $script:BadEntryCase = @(
        @{ Label = 'a scope that the stage-descriptor contract does not list'; Mutate = { param($role) $role.scope = 'resource-group' }; Id = 'RestoreRoleInvalid' }
        @{ Label = 'a scope in another letter case'; Mutate = { param($role) $role.scope = 'Twin-RG' }; Id = 'RestoreRoleInvalid' }
        @{ Label = 'a kind that is neither builtin nor custom'; Mutate = { param($role) $role.kind = 'managed' }; Id = 'RestoreRoleInvalid' }
        @{ Label = 'a built-in role that carries actions'; Mutate = { param($role) $role.kind = 'builtin'; $role | Add-Member -NotePropertyName actions -NotePropertyValue @('Microsoft.Compute/virtualMachines/read') -Force }; Id = 'RestoreRoleInvalid' }
        @{ Label = 'a custom role with no actions'; Mutate = { param($role) $role.kind = 'custom'; $role.PSObject.Properties.Remove('actions') }; Id = 'RestoreRoleInvalid' }
        @{ Label = 'a custom role with an empty list of actions'; Mutate = { param($role) $role.kind = 'custom'; $role.actions = @() }; Id = 'RestoreRoleInvalid' }
        @{ Label = 'an action that is not a provider operation'; Mutate = { param($role) $role.kind = 'custom'; $role.actions = @('read everything') }; Id = 'RestoreRoleInvalid' }
        @{ Label = 'a role name that is empty'; Mutate = { param($role) $role.name = '' }; Id = 'RestoreRoleInvalid' }
        @{ Label = 'a role name with a line feed'; Mutate = { param($role) $role.name = "Reader`nOwner" }; Id = 'RestoreRoleInvalid' }
        @{ Label = 'a custom role that can write role assignments'; Mutate = { param($role) $role.kind = 'custom'; $role.actions = @('Microsoft.Compute/virtualMachines/read', 'Microsoft.Authorization/roleAssignments/write') }; Id = 'RestoreRolePrivileged' }
        @{ Label = 'a custom role that can write role definitions'; Mutate = { param($role) $role.kind = 'custom'; $role.actions = @('Microsoft.Authorization/roleDefinitions/write') }; Id = 'RestoreRolePrivileged' }
        @{ Label = 'a custom role that can elevate access'; Mutate = { param($role) $role.kind = 'custom'; $role.actions = @('Microsoft.Authorization/elevateAccess/action') }; Id = 'RestoreRolePrivileged' }
        @{ Label = 'a custom role with an authorization action in capitals'; Mutate = { param($role) $role.kind = 'custom'; $role.actions = @('MICROSOFT.AUTHORIZATION/ROLEASSIGNMENTS/WRITE') }; Id = 'RestoreRolePrivileged' }
    )
    $script:BadScopeCase = @(
        @{ Label = 'the source group';         Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-bcdr-cell-k1'; Fragment = 'source CELL resource group' }
                @{ Label = 'a resource in the source group'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-bcdr-cell-k1/providers/Microsoft.Storage/storageAccounts/stsource'; Fragment = 'source CELL resource group' }
                @{ Label = 'the source group in capitals'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/RG-BCDR-CELL-K1'; Fragment = 'source CELL resource group' }
                @{ Label = 'the group of the vault of a restored ref'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-vault'; Fragment = 'protected resource group' }
                @{ Label = 'the group of the vault of a restored ref in capitals'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/RG-VAULT'; Fragment = 'protected resource group' }
                @{ Label = 'another subscription'; Scope = '/subscriptions/22222222-2222-2222-2222-222222222222/resourceGroups/rg-twin'; Fragment = 'outside the subscription of the twin' }
                @{ Label = 'the whole subscription'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003'; Fragment = 'too broad' }
                @{ Label = 'a scope that is not a resource id'; Scope = 'rg-twin'; Fragment = 'Azure resource id' }
                @{ Label = 'an empty scope'; Scope = ''; Fragment = 'Azure resource id' }
                @{ Label = 'a scope with a dot-dot segment'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/..'; Fragment = 'Azure resource id' }
                @{ Label = 'a scope with a trailing line feed'; Scope = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin`n"; Fragment = 'Azure resource id' }
                @{ Label = 'a scope with an ampersand'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin&x'; Fragment = 'Azure resource id' }
                @{ Label = 'a scope with a query'; Scope = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin?x=1'; Fragment = 'Azure resource id' }
                @{ Label = 'a scope with a Kelvin sign (a look-alike of the letter k) in the group'; Scope = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin-$([char]0x212A)"; Fragment = 'Azure resource id' }
                @{ Label = 'a scope with a zero-width space in the group'; Scope = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg$([char]0x200B)twin"; Fragment = 'Azure resource id' }
                @{ Label = 'a scope with a soft hyphen in the group'; Scope = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg$([char]0x00AD)twin"; Fragment = 'Azure resource id' }
    )
    # A role name is ASCII words of at most 128 characters: a look-alike of a letter never passes as a name of its own.
    $script:BadRoleNameCase = @(
        @{ Label = 'a letter with an accent'; Name = "Rol$([char]0xE9) Reader" }
        @{ Label = 'a Kelvin sign (a look-alike of the letter k)'; Name = "Reader$([char]0x212A)" }
        @{ Label = 'a zero-width space'; Name = "Rea$([char]0x200B)der" }
        @{ Label = 'a soft hyphen'; Name = "Rea$([char]0x00AD)der" }
        @{ Label = 'two spaces between the words'; Name = 'Backup  Reader' }
        @{ Label = 'a space in front'; Name = ' Reader' }
        @{ Label = 'a slash'; Name = 'Backup/Reader' }
        @{ Label = '129 characters'; Name = ('a' * 129) }
    )
    $script:PrivilegedRoleIdCase = @(
        @{ Label = 'Owner by its bare id'; Id = '8e3af657-a8ff-443c-a75c-2fe8c4bcb635' }
        @{ Label = 'Contributor by its bare id'; Id = 'b24988ac-6180-42a0-ab88-20f7382dd24c' }
        @{ Label = 'User Access Administrator by its bare id'; Id = '18d7d88d-d35e-4fb5-a5c3-7773c20a72d9' }
        @{ Label = 'Role Based Access Control Administrator by its bare id'; Id = 'f58310d9-a9f6-439a-9e8d-f62e7b41a168' }
        @{ Label = 'Owner by a subscription id in capitals'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/providers/Microsoft.Authorization/roleDefinitions/8E3AF657-A8FF-443C-A75C-2FE8C4BCB635' }
        @{ Label = 'Contributor by the global id'; Id = '/providers/Microsoft.Authorization/roleDefinitions/b24988ac-6180-42a0-ab88-20f7382dd24c' }
        @{ Label = 'Security Admin by its bare id'; Id = 'fb1c8493-542b-48eb-b624-b4c8fea62acd' }
        @{ Label = 'Security Admin by a subscription id in capitals'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/providers/Microsoft.Authorization/roleDefinitions/FB1C8493-542B-48EB-B624-B4C8FEA62ACD' }
        @{ Label = 'Security Admin by the global id'; Id = '/providers/Microsoft.Authorization/roleDefinitions/fb1c8493-542b-48eb-b624-b4c8fea62acd' }
    )
    $script:BadRoleDefinitionCase = @(
        @{ Label = 'a name instead of an id'; Id = 'Backup Operator' }
        @{ Label = 'an id with a trailing line feed'; Id = "44444444-4444-4444-4444-444444444444`n" }
        @{ Label = 'an id of another provider'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/providers/Microsoft.Compute/roleDefinitions/44444444-4444-4444-4444-444444444444' }
        @{ Label = 'an id with a dot-dot segment'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/providers/Microsoft.Authorization/roleDefinitions/..' }
        @{ Label = 'an empty id'; Id = '' }
        @{ Label = 'an id of another subscription than the scope'; Id = '/subscriptions/22222222-2222-2222-2222-222222222222/providers/Microsoft.Authorization/roleDefinitions/44444444-4444-4444-4444-444444444444' }
        @{ Label = 'an id that names a role assignment'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/providers/Microsoft.Authorization/roleAssignments/44444444-4444-4444-4444-444444444444' }
    )
    $script:RevokeFailureCase = @(
        @{ Label = 'a 403'; Status = 403; Reason = 'authorization-failed' }
        @{ Label = 'a 401'; Status = 401; Reason = 'authorization-failed' }
        @{ Label = 'a 409'; Status = 409; Reason = 'conflict' }
        @{ Label = 'a 429'; Status = 429; Reason = 'throttled' }
        @{ Label = 'a 500'; Status = 500; Reason = 'service-error' }
    )
}

BeforeAll {
    # The modules that were loaded before this file loaded anything: AfterAll removes only what this file loaded (a lib that another file's modules still hold has to stay, or they are orphaned).
    $script:LoadedBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:RolePath = Join-Path $script:LibDir 'RestoreRole.psm1'
    $script:ScanModule = Join-Path $script:LibDir 'ScanEngine.Common.psm1'
    $script:ScanRbacScript = Join-Path $script:RepoRoot 'scripts' 'Grant-ForgeScanRbac.ps1'
    $script:RestoreRbacScript = Join-Path $script:RepoRoot 'scripts' 'Grant-ForgeRestoreRbac.ps1'
    $script:RbacFixtures = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'rbac'
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite' 'FakeArm.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    . (Join-Path $script:RepoRoot 'tests' 'stage-framework' '_common.ps1')

    $script:Sub = '00000000-0000-0000-0000-000000000003'
    $script:OtherSub = '22222222-2222-2222-2222-222222222222'
    $script:Run = 'dr-20261105-0a1b2c3d'
    $script:SourceRg = 'rg-bcdr-cell-k1'
    $script:TwinRg = 'rg-twin'
    $script:Principal = '33333333-3333-3333-3333-333333333333'
    $script:RoleGuid = '44444444-4444-4444-4444-444444444444'
    $script:RoleDefinitionId = "/subscriptions/$($script:Sub)/providers/Microsoft.Authorization/roleDefinitions/$($script:RoleGuid)"
    $script:TwinScope = "/subscriptions/$($script:Sub)/resourceGroups/$($script:TwinRg)"
    $script:StagingScope = "$($script:TwinScope)/providers/Microsoft.Storage/storageAccounts/sttwin1"
    $script:VaultId = "/subscriptions/$($script:Sub)/resourceGroups/rg-vault/providers/Microsoft.RecoveryServices/vaults/vault1"
    $script:WriterActions = @('Microsoft.Compute/virtualMachines/read', 'Microsoft.Compute/virtualMachines/write')

    # az is never reached: a global function that throws stands in front of the real command; the harness runs inside the offline guard. A function that was there before this file is given back in AfterAll.
    $script:PriorAz = $(if (Test-Path -LiteralPath 'Function:\az') { (Get-Item -LiteralPath 'Function:\az').Definition } else { $null })
    function global:az { throw 'az was called by a test that must never call it' }

    # The import order: the module under test (it imports RestoreProvider and the lib modules itself, plainly), the lib module without -Force, Mock az in BeforeEach.
    Import-Module $script:RolePath -ErrorAction Stop
    Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -ErrorAction Stop
    Import-Module $script:ScanModule -ErrorAction Stop
    # RestoreProvider is imported plainly here too, so that the test can call the executor and Add-RestoreCleanupRef itself; the module under test imports it into its own scope.
    $script:ProviderModule = Get-Module RestoreProvider
    & $script:ProviderModule { $script:CleanupDeleteTiming = @{ PollSeconds = 0.01; DefaultBudgetSeconds = 300 } }
    $script:RealCleanup = $script:ProviderModule.ExportedFunctions['Invoke-RestoreCleanup']

    function Get-Descriptor {
        param([Parameter(Mandatory)][string]$Name)
        Get-Content -LiteralPath (Join-Path $script:RbacFixtures 'descriptors' "$Name.json") -Raw | ConvertFrom-Json
    }

    function Get-SyntheticDescriptor {
        @((Get-Descriptor -Name 'synthetic-vm-restore'), (Get-Descriptor -Name 'synthetic-data-restore'), (Get-Descriptor -Name 'synthetic-disabled-restore'))
    }

    function New-Role {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$Kind = 'builtin', [string]$Name = 'Reader', [string]$Scope = 'source', [string]$Reason = 'A test reason', [string[]]$Action)
        $role = [ordered]@{ kind = $Kind; name = $Name; scope = $Scope; reason = $Reason }
        if ($PSBoundParameters.ContainsKey('Action')) { $role['actions'] = @($Action) }
        [pscustomobject]$role
    }

    function New-DescriptorOf {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Id, [object[]]$Role = @())
        [pscustomobject]@{ id = $Id; identityRoles = @($Role) }
    }

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script; $null }
        catch { $_ }
    }

    function New-TestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string]$RunId = $script:Run, [AllowNull()][object]$DeadlineUtc = $null, [object[]]$RestoredRef = @(), [switch]$ListRefs)
        # The comma keeps an empty list and an empty array from vanishing in the pipeline of the if statement.
        $refs = if ($ListRefs) { , [System.Collections.Generic.List[object]]::new() } else { , @() }
        [pscustomobject]@{
            Stage          = 'restore'
            RunId          = $RunId
            SubscriptionId = $script:Sub
            Region         = 'westus'
            SourceCellRg   = $script:SourceRg
            TwinRg         = $script:TwinRg
            Twin           = [pscustomobject]@{ SubscriptionId = $script:Sub; ResourceGroup = $script:TwinRg; Region = 'westus'; VnetId = $null }
            Restore        = [pscustomobject]@{ Provider = $null; RecoveryPoint = $null; Timings = [pscustomobject]@{}; RestoredRefs = @($RestoredRef); CleanupRefs = $refs }
            Manifest       = $null
            DeadlineUtc    = $DeadlineUtc
        }
    }

    function New-RestoredRef {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param()
        [pscustomobject]@{ kind = 'vm'; shape = 'vm'; resourceId = "$($script:TwinScope)/providers/Microsoft.Compute/virtualMachines/vmtwin1"; sourceVaultId = $script:VaultId }
    }

    # A scope in the twin group of exactly the given length: the group with more segments behind it, no segment longer than 90 characters.
    function Get-LongTwinScope {
        param([Parameter(Mandatory)][int]$Length)
        $scope = $script:TwinScope
        $left = $Length - $scope.Length
        while ($left -gt 0) {
            $segment = $(if ($left -gt 91 -and $left - 91 -lt 2) { $left - 3 } else { [Math]::Min(90, $left - 1) })
            $scope += '/' + ('s' * $segment)
            $left -= ($segment + 1)
        }
        $scope
    }

    # What one call of the helper left: its result or the error it raised, and the clock that it was given.
    function Invoke-Grant {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSupportsShouldProcess', '', Justification = 'A helper of a test.')]
        param(
            [pscustomobject]$Context = $script:Ctx,
            [string]$Scope = $script:TwinScope,
            [object]$RoleDefinition = $script:RoleDefinitionId,
            [scriptblock]$Probe = { $true },
            [scriptblock]$Block = { 'ran' },
            [int]$Budget = 900,
            [int]$Interval = 15,
            [scriptblock]$Sleep,
            [hashtable]$Extra = @{}
        )
        $arguments = @{
            PrincipalId                = $script:Principal
            Scope                      = $Scope
            RoleDefinition             = $RoleDefinition
            PropagationBudgetSeconds   = $Budget
            PollIntervalSeconds        = $Interval
            Context                    = $Context
            ScriptBlock                = $Block
        }
        if ($null -ne $Probe) { $arguments['Probe'] = $Probe }
        $arguments['SleepScript'] = $(if ($null -ne $Sleep) { $Sleep } else { $script:DefaultSleep })
        foreach ($key in $Extra.Keys) { $arguments[$key] = $Extra[$key] }
        $outcome = [pscustomobject]@{ Result = $null; Error = $null }
        try { $outcome.Result = Invoke-WithRestoreRole @arguments }
        catch { $outcome.Error = $_ }
        $outcome
    }

    function Get-Calls {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        param([string]$Method, [string]$Like)
        $arguments = @{ Arm = $script:Arm }
        if ($Method) { $arguments['Method'] = $Method }
        if ($Like) { $arguments['Like'] = $Like }
        $calls = Get-FakeArmCall @arguments
        , $calls
    }

    function Get-AssignmentId {
        param([Parameter(Mandatory)][object]$PutCall)
        $PutCall.Path
    }

    # The scan of a module for a delete path of its own: a command that deletes, a REST call with the method DELETE,
    # the text DELETE in any string constant (so no verb is held in a variable) and the .NET member that names the verb.
    function Get-RestoreRoleDeleteViolation {
        param([Parameter(Mandatory)][string]$Path)
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$errors)
        if (@($errors).Count -gt 0) { throw "The module '$Path' does not parse." }
        $found = [System.Collections.Generic.List[string]]::new()
        $forbidden = @('Remove-AzRoleAssignment', 'Invoke-CleanupDelete')
        $rest = @('Invoke-ScanAzRest', 'Invoke-RestMethod', 'Invoke-WebRequest')
        foreach ($command in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
            $name = [string]$command.GetCommandName()
            if ($forbidden -contains $name) { $found.Add("calls $name") }
            $elements = @($command.CommandElements | Select-Object -Skip 1)
            if ([string]::Equals($name, 'az', [System.StringComparison]::OrdinalIgnoreCase)) {
                $words = @($elements | Where-Object { $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] } | ForEach-Object { $_.Value })
                if (@($words | Where-Object { [string]::Equals($_, 'delete', [System.StringComparison]::OrdinalIgnoreCase) }).Count -gt 0) { $found.Add('az with the word delete') }
            }
            if ($rest -contains $name) {
                for ($index = 0; $index -lt $elements.Count; $index++) {
                    $element = $elements[$index]
                    if ($element -isnot [System.Management.Automation.Language.CommandParameterAst] -or -not 'Method'.StartsWith($element.ParameterName, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
                    $argument = $(if ($null -ne $element.Argument) { $element.Argument } elseif ($index + 1 -lt $elements.Count) { $elements[$index + 1] } else { $null })
                    if ($null -ne $argument -and $argument.Extent.Text.Trim('''"') -ieq 'DELETE') { $found.Add("$name with the method DELETE") }
                }
            }
        }
        foreach ($node in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))) {
            if ([regex]::IsMatch($node.Value, 'delete', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $found.Add('the text DELETE in a string constant') }
        }
        foreach ($node in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.MemberExpressionAst] }, $true))) {
            if ([string]::Equals($node.Member.Extent.Text, 'Delete', [System.StringComparison]::OrdinalIgnoreCase)) { $found.Add('a member named Delete') }
        }
        $found.ToArray() | Sort-Object -Unique
    }

    function New-PlantedModule {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][string]$Tail)
        $text = [System.IO.File]::ReadAllText($script:RolePath)
        $path = Join-Path $TestDrive ('planted-' + [guid]::NewGuid().ToString('N') + '.psm1')
        [System.IO.File]::WriteAllText($path, $text + "`n" + $Tail + "`n")
        $path
    }

    $script:DefaultSleep = { }
}

AfterAll {
    # Function:\az and not Function:\global:az, which removes nothing and says nothing.
    Remove-Item -LiteralPath 'Function:\az' -Force -ErrorAction SilentlyContinue
    if ($null -ne $script:PriorAz) { Set-Item -Path 'Function:\global:az' -Value ([scriptblock]::Create($script:PriorAz)) }
    Remove-ModuleLoadedSince -Before $script:LoadedBefore -RepoRoot $script:RepoRoot
}

Describe 'Get-RestoreRolePlan' {

    It 'returns rows with exactly the members Lifetime, Kind, Role, Scope, ProviderId and Reason, in that order' {
        $rows = @(Get-RestoreRolePlan -Descriptor (Get-SyntheticDescriptor) -EnabledProviderId @('synthetic-vm-restore'))
        $rows.Count | Should -BeGreaterThan 0
        foreach ($row in $rows) { ($row.PSObject.Properties.Name -join ',') | Should -BeExactly 'Lifetime,Kind,Role,Scope,ProviderId,Reason' }
    }

    It 'gives the Learn roles of a VM restore: standing rows for the vault, the source and the staging account, and the custom target writer as the run row' {
        $rows = @(Get-RestoreRolePlan -Descriptor (Get-SyntheticDescriptor) -EnabledProviderId @('synthetic-vm-restore'))
        $text = @($rows | ForEach-Object { '{0}|{1}|{2}|{3}' -f $_.Lifetime, $_.Kind, $_.Role, $_.Scope })
        $text | Should -Contain 'standing|builtin|Backup Operator|vault'
        $text | Should -Contain 'standing|builtin|Reader|vault'
        $text | Should -Contain 'run|custom|Forge Restore Target Writer|twin-rg'
        $text | Should -Contain 'standing|builtin|Virtual Machine Contributor|source'
        $text | Should -Contain 'standing|builtin|Storage Account Contributor|storage'
        $rows.Count | Should -Be 6
    }

    It 'lists the rows in the ordinal order of the lower-case key kind, role and scope, whatever the order of the descriptors' {
        $forward = @(Get-RestoreRolePlan -Descriptor (Get-SyntheticDescriptor) -EnabledProviderId @('synthetic-vm-restore', 'synthetic-data-restore'))
        $reverse = @(Get-RestoreRolePlan -Descriptor @((Get-SyntheticDescriptor)[2, 1, 0]) -EnabledProviderId @('synthetic-data-restore', 'synthetic-vm-restore'))
        (ConvertTo-Json -InputObject $forward -Depth 6 -Compress) | Should -BeExactly (ConvertTo-Json -InputObject $reverse -Depth 6 -Compress)
        $keys = @($forward | ForEach-Object { ('{0}|{1}|{2}' -f $_.Kind, $_.Role, $_.Scope).ToLowerInvariant() })
        $sorted = [string[]]@($keys)
        [System.Array]::Sort($sorted, [System.StringComparer]::Ordinal)
        ($keys -join "`n") | Should -BeExactly ($sorted -join "`n")
    }

    It 'gives the same answer on a second call and does not change the descriptors it reads' {
        $descriptor = Get-SyntheticDescriptor
        $before = ConvertTo-Json -InputObject $descriptor -Depth 10 -Compress
        $first = ConvertTo-Json -InputObject @(Get-RestoreRolePlan -Descriptor $descriptor -EnabledProviderId @('synthetic-vm-restore')) -Depth 6 -Compress
        $second = ConvertTo-Json -InputObject @(Get-RestoreRolePlan -Descriptor $descriptor -EnabledProviderId @('synthetic-vm-restore')) -Depth 6 -Compress
        $second | Should -BeExactly $first
        (ConvertTo-Json -InputObject $descriptor -Depth 10 -Compress) | Should -BeExactly $before
    }

    It 'merges the same role at the same scope of two providers into one row that lists both, sorted, with their reasons joined' {
        $rows = @(Get-RestoreRolePlan -Descriptor (Get-SyntheticDescriptor) -EnabledProviderId @('synthetic-vm-restore', 'synthetic-data-restore'))
        $writer = @($rows | Where-Object { $_.Role -ceq 'Forge Restore Target Writer' })
        $writer.Count | Should -Be 1
        $writer[0].ProviderId | Should -Be @('synthetic-data-restore', 'synthetic-vm-restore')
        $writer[0].Reason | Should -Match 'Create the restored database server in the twin group'
        $writer[0].Reason | Should -Match 'a custom role in place of Contributor'
        $reader = @($rows | Where-Object { $_.Role -ceq 'Reader' -and $_.Scope -ceq 'source' })
        $reader.Count | Should -Be 1
        $reader[0].ProviderId.Count | Should -Be 2
    }

    It 'gives a provider that is not enabled no row: only an enabled provider contributes' {
        $names = @(Get-RestoreRolePlan -Descriptor (Get-SyntheticDescriptor) -EnabledProviderId @('synthetic-vm-restore', 'synthetic-data-restore') | ForEach-Object { $_.Role })
        $names | Should -Not -Contain 'Disk Restore Operator'
        $names | Should -Not -Contain 'Forge Restore Disabled Only'
        $withIt = @(Get-RestoreRolePlan -Descriptor (Get-SyntheticDescriptor) -EnabledProviderId @('synthetic-disabled-restore') | ForEach-Object { $_.Role })
        $withIt | Should -Contain 'Disk Restore Operator'
        $withIt.Count | Should -Be 2
    }

    It 'returns an empty plan when no provider is enabled or when the enabled id has no descriptor, and an empty list of descriptors is allowed' {
        @(Get-RestoreRolePlan -Descriptor (Get-SyntheticDescriptor) -EnabledProviderId @()).Count | Should -Be 0
        @(Get-RestoreRolePlan -Descriptor (Get-SyntheticDescriptor) -EnabledProviderId @('no-such-provider')).Count | Should -Be 0
        @(Get-RestoreRolePlan -Descriptor @() -EnabledProviderId @('synthetic-vm-restore')).Count | Should -Be 0
    }

    It 'matches an enabled id to a descriptor id ordinally: another letter case enables nothing' {
        @(Get-RestoreRolePlan -Descriptor (Get-SyntheticDescriptor) -EnabledProviderId @('SYNTHETIC-VM-RESTORE')).Count | Should -Be 0
    }

    It 'gives the Lifetime <Lifetime> to a role at the scope <Scope>: the lifetime follows the scope, twin-rg is run and every other scope is standing' -ForEach $script:ScopeLifetimeCase {
        $descriptor = New-DescriptorOf -Id 'probe' -Role @(New-Role -Scope $Scope)
        $rows = @(Get-RestoreRolePlan -Descriptor @($descriptor) -EnabledProviderId @('probe'))
        $rows.Count | Should -Be 1
        $rows[0].Lifetime | Should -BeExactly $Lifetime
        $rows[0].Scope | Should -BeExactly $Scope
    }

    It 'refuses the privileged role <Label> as a built-in module role with the id RestoreRolePrivileged, before it returns anything' -ForEach $script:PrivilegedNameCase {
        $descriptor = New-DescriptorOf -Id 'probe' -Role @((New-Role -Name 'Reader'), (New-Role -Name $Name -Scope 'twin-rg'))
        $failure = Get-Failure { Get-RestoreRolePlan -Descriptor @($descriptor) -EnabledProviderId @('probe') }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'RestoreRolePrivileged'
        $failure.Exception.Message | Should -Match 'probe'
    }

    It 'refuses the privileged role <Label> as the name of a custom role too' -ForEach $script:PrivilegedNameCase {
        $descriptor = New-DescriptorOf -Id 'probe' -Role @(New-Role -Kind custom -Name $Name -Scope 'twin-rg' -Action $script:WriterActions)
        $failure = Get-Failure { Get-RestoreRolePlan -Descriptor @($descriptor) -EnabledProviderId @('probe') }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'RestoreRolePrivileged'
    }

    It 'does not refuse a role whose name only contains a privileged word' {
        $descriptor = New-DescriptorOf -Id 'probe' -Role @((New-Role -Name 'Backup Contributor Reader'), (New-Role -Kind custom -Name 'Owner Reader' -Scope 'twin-rg' -Action $script:WriterActions))
        @(Get-RestoreRolePlan -Descriptor @($descriptor) -EnabledProviderId @('probe')).Count | Should -Be 2
    }

    It 'does not refuse the role <Label>, which only looks like a privileged name: only the exact name is refused' -ForEach @(
        @{ Label = 'Security Administrator'; Name = 'Security Administrator' }
        @{ Label = 'Security Admins'; Name = 'Security Admins' }
        @{ Label = 'Security Reader'; Name = 'Security Reader' }
        @{ Label = 'Security Admin Reader'; Name = 'Security Admin Reader' }
        @{ Label = 'Admin Security'; Name = 'Admin Security' }
    ) {
        $descriptor = New-DescriptorOf -Id 'probe' -Role @(New-Role -Name $Name -Scope 'twin-rg')
        @(Get-RestoreRolePlan -Descriptor @($descriptor) -EnabledProviderId @('probe')).Count | Should -Be 1
    }

    It 'refuses a role that is given by <Label> instead of its name, because an id would hide a privileged role from the name check' -ForEach $script:RoleGuidCase {
        $descriptor = New-DescriptorOf -Id 'probe' -Role @(New-Role -Name $Name)
        $failure = Get-Failure { Get-RestoreRolePlan -Descriptor @($descriptor) -EnabledProviderId @('probe') }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleInvalid'
    }

    It 'refuses a custom role whose actions hold <Label> with the id RestoreRoleInvalid (a custom role may not contain a star)' -ForEach $script:WildcardActionCase {
        $descriptor = New-DescriptorOf -Id 'probe' -Role @(New-Role -Kind custom -Name 'Forge Wildcard' -Scope 'twin-rg' -Action @('Microsoft.Compute/virtualMachines/read', $Action))
        $failure = Get-Failure { Get-RestoreRolePlan -Descriptor @($descriptor) -EnabledProviderId @('probe') }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleInvalid'
        $failure.Exception.Message | Should -Match 'wildcard'
    }

    It 'refuses a role entry with <Label>' -ForEach $script:BadEntryCase {
        $role = New-Role -Kind custom -Name 'Forge Writer' -Scope 'twin-rg' -Action $script:WriterActions
        & $Mutate $role
        $failure = Get-Failure { Get-RestoreRolePlan -Descriptor @(New-DescriptorOf -Id 'probe' -Role @($role)) -EnabledProviderId @('probe') }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly $Id
    }

    It 'accepts the same entry when none of those faults is in it (the control of the refusals above)' {
        $role = New-Role -Kind custom -Name 'Forge Writer' -Scope 'twin-rg' -Action $script:WriterActions
        @(Get-RestoreRolePlan -Descriptor @(New-DescriptorOf -Id 'probe' -Role @($role)) -EnabledProviderId @('probe')).Count | Should -Be 1
    }

    It 'accepts a custom role that reads permissions and role definitions: only an authorization action that is not a read is privileged' {
        $role = New-Role -Kind custom -Name 'Forge Reader Of Roles' -Scope 'twin-rg' -Action @('Microsoft.Authorization/permissions/read', 'Microsoft.Authorization/roleDefinitions/read')
        @(Get-RestoreRolePlan -Descriptor @(New-DescriptorOf -Id 'probe' -Role @($role)) -EnabledProviderId @('probe')).Count | Should -Be 1
    }

    It 'names the provider and the number of the entry in a refusal and never repeats an action' {
        $descriptor = New-DescriptorOf -Id 'probe' -Role @((New-Role), (New-Role -Kind custom -Name 'Forge Wildcard' -Scope 'twin-rg' -Action @('Secret.Provider/*')))
        $failure = Get-Failure { Get-RestoreRolePlan -Descriptor @($descriptor) -EnabledProviderId @('probe') }
        $failure.Exception.Message | Should -Match 'entry 2'
        $failure.Exception.Message | Should -Not -Match 'Secret'
    }

    It 'checks a descriptor that is not enabled only when it is enabled (a bad role of a disabled provider is not an error)' {
        $bad = New-DescriptorOf -Id 'bad' -Role @(New-Role -Name 'Owner')
        @(Get-RestoreRolePlan -Descriptor @($bad) -EnabledProviderId @()).Count | Should -Be 0
        (Get-Failure { Get-RestoreRolePlan -Descriptor @($bad) -EnabledProviderId @('bad') }) | Should -Not -BeNullOrEmpty
    }

    It 'checks the providers in the order of their ids, so that the refusal names the first provider by id and not the first in the list of descriptors' {
        $later = New-DescriptorOf -Id 'b-prov' -Role @(New-Role -Name 'Owner')
        $earlier = New-DescriptorOf -Id 'a-prov' -Role @(New-Role -Name 'Owner')
        $failure = Get-Failure { Get-RestoreRolePlan -Descriptor @($later, $earlier) -EnabledProviderId @('b-prov', 'a-prov') }
        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception.Message | Should -Match "Provider 'a-prov' role entry 1"
    }

    It 'merges a role that two providers write in two letter cases into one row, and sorts the rows by the lower-case key, so that apple Reader comes before Reader and Zebra Reader' {
        $one = New-DescriptorOf -Id 'prov-one' -Role @((New-Role -Name 'Reader'), (New-Role -Name 'Zebra Reader'))
        $two = New-DescriptorOf -Id 'prov-two' -Role @((New-Role -Name 'reader'), (New-Role -Name 'apple Reader'))
        $rows = @(Get-RestoreRolePlan -Descriptor @($one, $two) -EnabledProviderId @('prov-one', 'prov-two'))
        @($rows | ForEach-Object { $_.Role }) | Should -Be @('apple Reader', 'Reader', 'Zebra Reader')
        @($rows[1].ProviderId) | Should -Be @('prov-one', 'prov-two')
    }

    It 'joins the reasons of a merged row with a semicolon and a space, sorted, and leaves out a reason that is blank' {
        $one = New-DescriptorOf -Id 'prov-one' -Role @(New-Role -Kind custom -Name 'Forge Writer' -Scope 'twin-rg' -Reason 'Reason B' -Action $script:WriterActions)
        $two = New-DescriptorOf -Id 'prov-two' -Role @(New-Role -Kind custom -Name 'Forge Writer' -Scope 'twin-rg' -Reason 'Reason A' -Action $script:WriterActions)
        $three = New-DescriptorOf -Id 'prov-three' -Role @(New-Role -Kind custom -Name 'Forge Writer' -Scope 'twin-rg' -Reason '  ' -Action $script:WriterActions)
        $rows = @(Get-RestoreRolePlan -Descriptor @($one, $two, $three) -EnabledProviderId @('prov-one', 'prov-two', 'prov-three'))
        $rows.Count | Should -Be 1
        $rows[0].Reason | Should -BeExactly 'Reason A; Reason B'
        @($rows[0].ProviderId) | Should -Be @('prov-one', 'prov-three', 'prov-two')
    }

    It 'accepts a custom role with an authorization action that ends in READ in capitals: only an authorization action that is not a read is privileged, whatever its letter case' {
        $role = New-Role -Kind custom -Name 'Forge Reader Of Roles' -Scope 'twin-rg' -Action @('Microsoft.Authorization/roleAssignments/READ')
        @(Get-RestoreRolePlan -Descriptor @(New-DescriptorOf -Id 'probe' -Role @($role)) -EnabledProviderId @('probe')).Count | Should -Be 1
    }

    It 'refuses a role name that is <Label>, with the code role-name' -ForEach $script:BadRoleNameCase {
        $failure = Get-Failure { Get-RestoreRolePlan -Descriptor @(New-DescriptorOf -Id 'probe' -Role @(New-Role -Name $Name)) -EnabledProviderId @('probe') }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleInvalid'
        $failure.Exception.Message | Should -Match 'role-name'
    }

    It 'takes a role name of 128 characters, the longest that it takes' {
        $role = New-Role -Name ('a' * 128)
        @(Get-RestoreRolePlan -Descriptor @(New-DescriptorOf -Id 'probe' -Role @($role)) -EnabledProviderId @('probe')).Count | Should -Be 1
    }
}

Describe 'Get-RestoreRoleDefinition' {

    It 'builds one custom role definition for each custom role name, with the actions of every provider merged, sorted and unique, assignable at the subscription only' {
        $definitions = @(Get-RestoreRoleDefinition -Descriptor (Get-SyntheticDescriptor) -EnabledProviderId @('synthetic-vm-restore', 'synthetic-data-restore') -SubscriptionId $script:Sub)
        $definitions.Count | Should -Be 1
        $definition = $definitions[0]
        $definition['Name'] | Should -BeExactly 'Forge Restore Target Writer'
        $definition['IsCustom'] | Should -BeTrue
        $definition['AssignableScopes'] | Should -Be @("/subscriptions/$($script:Sub)")
        $definition['NotActions'].Count | Should -Be 0
        $definition['DataActions'].Count | Should -Be 0
        $definition['NotDataActions'].Count | Should -Be 0
        $actions = [string[]]@($definition['Actions'])
        $sorted = [string[]]@($actions)
        [System.Array]::Sort($sorted, [System.StringComparer]::Ordinal)
        ($actions -join "`n") | Should -BeExactly ($sorted -join "`n")
        $actions | Should -Contain 'Microsoft.Compute/virtualMachines/write'
        $actions | Should -Contain 'Microsoft.Sql/servers/databases/write'
        @($actions | Select-Object -Unique).Count | Should -Be $actions.Count
        @($actions | Where-Object { $_ -eq 'Microsoft.Resources/subscriptions/resourceGroups/read' }).Count | Should -Be 1
    }

    It 'builds nothing for a provider that is not enabled and nothing for built-in roles' {
        @(Get-RestoreRoleDefinition -Descriptor (Get-SyntheticDescriptor) -EnabledProviderId @() -SubscriptionId $script:Sub).Count | Should -Be 0
        $descriptor = New-DescriptorOf -Id 'probe' -Role @(New-Role)
        @(Get-RestoreRoleDefinition -Descriptor @($descriptor) -EnabledProviderId @('probe') -SubscriptionId $script:Sub).Count | Should -Be 0
    }

    It 'refuses a custom role with a star and a custom role that has the name of a built-in role of the same plan' {
        $wild = New-DescriptorOf -Id 'probe' -Role @(New-Role -Kind custom -Name 'Forge Wildcard' -Scope 'twin-rg' -Action @('Microsoft.Compute/*'))
        (Get-Failure { Get-RestoreRoleDefinition -Descriptor @($wild) -EnabledProviderId @('probe') -SubscriptionId $script:Sub }).FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleInvalid'
        $clash = New-DescriptorOf -Id 'probe' -Role @((New-Role -Name 'Same Name'), (New-Role -Kind custom -Name 'Same Name' -Scope 'twin-rg' -Action $script:WriterActions))
        (Get-Failure { Get-RestoreRoleDefinition -Descriptor @($clash) -EnabledProviderId @('probe') -SubscriptionId $script:Sub }).FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleInvalid'
    }

    It 'refuses a subscription id that is not a GUID' {
        (Get-Failure { Get-RestoreRoleDefinition -Descriptor (Get-SyntheticDescriptor) -EnabledProviderId @('synthetic-vm-restore') -SubscriptionId 'not-a-guid' }) | Should -Not -BeNullOrEmpty
        (Get-Failure { Get-RestoreRoleDefinition -Descriptor (Get-SyntheticDescriptor) -EnabledProviderId @('synthetic-vm-restore') -SubscriptionId "$($script:Sub)`n" }) | Should -Not -BeNullOrEmpty
    }

    It 'builds one definition for a custom role that two providers write in two letter cases, with the actions of both, and names it as the first provider by id writes it' {
        $first = New-DescriptorOf -Id 'a-prov' -Role @(New-Role -Kind custom -Name 'Forge Writer' -Scope 'twin-rg' -Action @('Microsoft.Compute/virtualMachines/read'))
        $second = New-DescriptorOf -Id 'b-prov' -Role @(New-Role -Kind custom -Name 'FORGE WRITER' -Scope 'twin-rg' -Action @('Microsoft.Compute/virtualMachines/write'))
        $definitions = @(Get-RestoreRoleDefinition -Descriptor @($second, $first) -EnabledProviderId @('a-prov', 'b-prov') -SubscriptionId $script:Sub)
        $definitions.Count | Should -Be 1
        $definitions[0]['Name'] | Should -BeExactly 'Forge Writer'
        @($definitions[0]['Actions']) | Should -Be @('Microsoft.Compute/virtualMachines/read', 'Microsoft.Compute/virtualMachines/write')
    }

    It 'keeps one action when two providers write the same action in two letter cases, as Azure compares actions without regard to letter case' {
        $first = New-DescriptorOf -Id 'a-prov' -Role @(New-Role -Kind custom -Name 'Forge Writer' -Scope 'twin-rg' -Action @('Microsoft.Compute/virtualMachines/write'))
        $second = New-DescriptorOf -Id 'b-prov' -Role @(New-Role -Kind custom -Name 'Forge Writer' -Scope 'twin-rg' -Action @('microsoft.compute/virtualmachines/WRITE', 'Microsoft.Compute/virtualMachines/read'))
        $definitions = @(Get-RestoreRoleDefinition -Descriptor @($first, $second) -EnabledProviderId @('a-prov', 'b-prov') -SubscriptionId $script:Sub)
        $definitions.Count | Should -Be 1
        @($definitions[0]['Actions']) | Should -Be @('Microsoft.Compute/virtualMachines/read', 'Microsoft.Compute/virtualMachines/write')
    }

    It 'refuses a custom role that has the name of a built-in role of the plan in another letter case, in the plan and in the definitions' {
        $clash = New-DescriptorOf -Id 'probe' -Role @((New-Role -Name 'Reader'), (New-Role -Kind custom -Name 'READER' -Scope 'twin-rg' -Action $script:WriterActions))
        foreach ($call in @({ Get-RestoreRolePlan -Descriptor @($clash) -EnabledProviderId @('probe') }, { Get-RestoreRoleDefinition -Descriptor @($clash) -EnabledProviderId @('probe') -SubscriptionId $script:Sub })) {
            $failure = Get-Failure $call
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleInvalid'
            $failure.Exception.Message | Should -Match 'kind-conflict'
        }
    }

    It 'writes the description of a custom role from the reasons of the providers, sorted and joined with a semicolon, and none when there is none' {
        $first = New-DescriptorOf -Id 'a-prov' -Role @(New-Role -Kind custom -Name 'Forge Writer' -Scope 'twin-rg' -Reason 'Reason B' -Action $script:WriterActions)
        $second = New-DescriptorOf -Id 'b-prov' -Role @(New-Role -Kind custom -Name 'Forge Writer' -Scope 'twin-rg' -Reason 'Reason A' -Action $script:WriterActions)
        $with = @(Get-RestoreRoleDefinition -Descriptor @($first, $second) -EnabledProviderId @('a-prov', 'b-prov') -SubscriptionId $script:Sub)[0]
        $with['Description'] | Should -BeExactly 'Forge restore role. Reason A; Reason B. Source: scripts/Grant-ForgeRestoreRbac.ps1.'
        $blank = New-DescriptorOf -Id 'c-prov' -Role @(New-Role -Kind custom -Name 'Forge Writer' -Scope 'twin-rg' -Reason '' -Action $script:WriterActions)
        $without = @(Get-RestoreRoleDefinition -Descriptor @($blank) -EnabledProviderId @('c-prov') -SubscriptionId $script:Sub)[0]
        $without['Description'] | Should -BeExactly 'Forge restore role. Source: scripts/Grant-ForgeRestoreRbac.ps1.'
    }

    It 'makes the description printable ASCII and cuts it to 1024 characters' {
        $accent = New-DescriptorOf -Id 'a-prov' -Role @(New-Role -Kind custom -Name 'Forge Writer' -Scope 'twin-rg' -Reason "Caf$([char]0xE9)" -Action $script:WriterActions)
        @(Get-RestoreRoleDefinition -Descriptor @($accent) -EnabledProviderId @('a-prov') -SubscriptionId $script:Sub)[0]['Description'] | Should -BeExactly 'Forge restore role. Caf?. Source: scripts/Grant-ForgeRestoreRbac.ps1.'
        $long = New-DescriptorOf -Id 'a-prov' -Role @(New-Role -Kind custom -Name 'Forge Writer' -Scope 'twin-rg' -Reason ('x' * 2000) -Action $script:WriterActions)
        $description = @(Get-RestoreRoleDefinition -Descriptor @($long) -EnabledProviderId @('a-prov') -SubscriptionId $script:Sub)[0]['Description']
        $description.Length | Should -Be 1024
        $description | Should -Match '\AForge restore role\. x+\z'
    }
}

Describe 'Invoke-WithRestoreRole' {

    BeforeEach {
        $script:Arm = New-FakeArm
        Install-FakeArm -Arm $script:Arm
        $script:Ctx = New-TestContext
    }

    AfterEach {
        $script:Arm.Violations.Count | Should -Be 0 -Because 'the fake throws on a call it does not model and records it'
    }

    Context 'a grant that works' {

        It 'assigns the role to the principal itself with a PUT of the role assignment, sets principalType and the description drillId= and the run id, runs the script block once and returns its output' {
            $outcome = Invoke-Grant
            $outcome.Error | Should -BeNullOrEmpty
            $outcome.Result.State | Should -BeExactly 'completed'
            $outcome.Result.Value | Should -BeExactly 'ran'
            $outcome.Result.Reason | Should -BeNullOrEmpty
            $puts = Get-Calls -Method PUT
            $puts.Count | Should -Be 1
            $puts[0].Path | Should -Match '^/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft\.Authorization/roleAssignments/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z'
            $puts[0].ApiVersion | Should -BeExactly 'api-version=2022-04-01'
            $body = $puts[0].Body | ConvertFrom-Json
            $body.properties.principalId | Should -BeExactly $script:Principal
            $body.properties.principalType | Should -BeExactly 'ServicePrincipal'
            $body.properties.roleDefinitionId | Should -BeExactly $script:RoleDefinitionId
            $body.properties.description | Should -BeExactly "drillId=$($script:Run)"
            @($body.PSObject.Properties.Name) | Should -Be @('properties')
            @($body.properties.PSObject.Properties.Name | Sort-Object) | Should -Be @('description', 'principalId', 'principalType', 'roleDefinitionId')
        }

        It 'builds the description with Get-RoleAssignmentDescription of the role-assignment handler, so the text is the one the handler proves' {
            $handler = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'restore' 'cleanup' 'role-assignment.ps1'
            . $handler
            $outcome = Invoke-Grant
            $outcome.Error | Should -BeNullOrEmpty
            $body = (Get-Calls -Method PUT)[0].Body | ConvertFrom-Json
            $body.properties.description | Should -BeExactly (Get-RoleAssignmentDescription -RunId $script:Run)
        }

        It 'sets principalType User when the caller says the principal is a user, and offers no way to assign to a group' {
            $outcome = Invoke-Grant -Extra @{ PrincipalType = 'User' }
            $outcome.Error | Should -BeNullOrEmpty
            ((Get-Calls -Method PUT)[0].Body | ConvertFrom-Json).properties.principalType | Should -BeExactly 'User'
            (Get-Failure { Invoke-WithRestoreRole -PrincipalId $script:Principal -Scope $script:TwinScope -RoleDefinition $script:RoleDefinitionId -Context $script:Ctx -Probe { $true } -ScriptBlock { 1 } -PrincipalType Group }) | Should -Not -BeNullOrEmpty
        }

        It 'builds the role definition id from a bare GUID and the subscription of the scope' {
            $outcome = Invoke-Grant -RoleDefinition $script:RoleGuid
            $outcome.Error | Should -BeNullOrEmpty
            ((Get-Calls -Method PUT)[0].Body | ConvertFrom-Json).properties.roleDefinitionId | Should -BeExactly $script:RoleDefinitionId
        }

        It 'records the role-assignment cleanup ref BEFORE the PUT: the ref is in Context.Restore.CleanupRefs at the moment of the PUT, with the id the PUT uses' {
            $ctx = $script:Ctx
            $script:Arm.CaptureStack = $true
            $script:Arm.Probe = { @($ctx.Restore.CleanupRefs) }.GetNewClosure()
            $outcome = Invoke-Grant
            $outcome.Error | Should -BeNullOrEmpty
            $put = (Get-Calls -Method PUT)[0]
            @($put.Refs).Count | Should -Be 1 -Because 'the ref has to exist before the creating call'
            $put.Refs[0].kind | Should -BeExactly 'role-assignment'
            $put.Refs[0].resourceId | Should -BeExactly $put.Path
            $put.Refs[0].createdByRunId | Should -BeExactly $script:Run
        }

        It 'sends the PUT before it asks the probe, asks the probe before it runs the script block, and revokes after the script block, in that order' {
            $arm = $script:Arm
            $order = [System.Collections.Generic.List[string]]::new()
            $probe = { $order.Add("probe@$($arm.Log.Count)"); $true }.GetNewClosure()
            $block = { $order.Add("block@$($arm.Log.Count)"); 'ran' }.GetNewClosure()
            $outcome = Invoke-Grant -Probe $probe -Block $block
            $outcome.Error | Should -BeNullOrEmpty
            $methods = @($script:Arm.Log | ForEach-Object { $_.Method })
            $methods[0] | Should -BeExactly 'PUT'
            $methods | Should -Contain 'DELETE'
            ($methods | Select-Object -Last 1) | Should -BeIn @('GET', 'DELETE')
            $order[0] | Should -BeExactly 'probe@1'
            $order[1] | Should -BeExactly 'block@1'
            $deleteIndex = [array]::IndexOf($methods, 'DELETE')
            $deleteIndex | Should -BeGreaterThan 1 -Because 'the revoke is sent after the script block ran'
        }

        It 'takes the ref out of Context.Restore.CleanupRefs after a revoke that removed the assignment, and the fake no longer holds the assignment' {
            $outcome = Invoke-Grant
            $outcome.Error | Should -BeNullOrEmpty
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
            $assignment = (Get-Calls -Method PUT)[0].Path
            (Test-FakeArmResource -Arm $script:Arm -Id $assignment) | Should -BeFalse
            (Get-Calls -Method DELETE).Count | Should -Be 1
        }

        It 'works on a context whose CleanupRefs is a list and on one whose CleanupRefs is an array, and keeps the refs of other resources' {
            foreach ($useList in @($true, $false)) {
                $script:Arm = New-FakeArm
                Install-FakeArm -Arm $script:Arm
                $ctx = New-TestContext -ListRefs:$useList
                $other = Add-RestoreCleanupRef -Context $ctx -Kind 'storage-account' -ResourceId "$($script:TwinScope)/providers/Microsoft.Storage/storageAccounts/stother"
                $listBefore = $ctx.Restore.CleanupRefs
                $outcome = Invoke-Grant -Context $ctx
                $outcome.Error | Should -BeNullOrEmpty
                @($ctx.Restore.CleanupRefs).Count | Should -Be 1
                $ctx.Restore.CleanupRefs[0].kind | Should -BeExactly 'storage-account'
                $ctx.Restore.CleanupRefs[0].resourceId | Should -BeExactly $other.resourceId
                if ($useList) { [object]::ReferenceEquals($ctx.Restore.CleanupRefs, $listBefore) | Should -BeTrue -Because 'a list that the driver holds is changed in place and never replaced' }
            }
        }

        It 'returns the output of the script block: nothing as null, one item as that item and several as an array' {
            (Invoke-Grant -Block { }).Result.Value | Should -BeNullOrEmpty
            (Invoke-Grant -Block { 7 }).Result.Value | Should -Be 7
            (Invoke-Grant -Block { 1; 2; 3 }).Result.Value | Should -Be @(1, 2, 3)
        }

        It 'refuses to run under a -WhatIf preference: the helper changes real things and has no WhatIf mode, so nothing is sent and no ref is recorded' {
            $before = $global:WhatIfPreference
            try {
                $global:WhatIfPreference = $true
                $outcome = Invoke-Grant
            }
            finally { $global:WhatIfPreference = $before }
            $outcome.Error | Should -Not -BeNullOrEmpty
            $outcome.Error.Exception.Message | Should -Match 'WhatIf'
            $script:Arm.Log.Count | Should -Be 0
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
            (Invoke-Grant).Error | Should -BeNullOrEmpty
        }

        It 'does not see the -WhatIf switch of its caller: a function that was started with -WhatIf and calls the helper gets the next refusal of the helper, not the refusal of the guard, and nothing is sent' {
            $caller = {
                [CmdletBinding(SupportsShouldProcess)]
                param([Parameter(Mandatory)][pscustomobject]$Ctx)
                Invoke-WithRestoreRole -PrincipalId 'someone' -Scope $script:TwinScope -RoleDefinition $script:RoleDefinitionId -Context $Ctx -Probe { $true } -ScriptBlock { 1 }
            }
            $failure = Get-Failure { & $caller -Ctx $script:Ctx -WhatIf }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception.Message | Should -Match 'principal id is not a GUID'
            $failure.Exception.Message | Should -Not -Match 'WhatIf'
            $script:Arm.Log.Count | Should -Be 0
        }

        It 'says in its help what the -WhatIf guard sees and what it does not, so that no caller relies on it: the global preference is refused, a -WhatIf switch of the caller never reaches the helper' {
            $help = Get-Help Invoke-WithRestoreRole -Full
            $text = [regex]::Replace((@($help.description | ForEach-Object { $_.Text }) -join ' '), '\s+', ' ')
            $text | Should -Match ([regex]::Escape('refuses to run when $WhatIfPreference is true in a scope that it can see, that is the global preference of the session'))
            $text | Should -Match ([regex]::Escape('A -WhatIf switch of the caller sets the preference in the scope of the caller only and a module function does not see it'))
            $text | Should -Match ([regex]::Escape('such a caller must not call this helper in a -WhatIf run'))
        }
    }

    Context 'what it refuses before it sends anything' {

        It 'refuses -Scope <Label>: no call is sent and no ref is recorded' -ForEach $script:BadScopeCase {
            $ctx = New-TestContext -RestoredRef @(New-RestoredRef)
            $failure = (Invoke-Grant -Context $ctx -Scope $Scope).Error
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception.Message | Should -Match $Fragment
            $script:Arm.Log.Count | Should -Be 0
            @($ctx.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'accepts a scope in the twin group and a resource below it (the control of the scope refusals)' {
            (Invoke-Grant -Scope $script:TwinScope).Error | Should -BeNullOrEmpty
            (Invoke-Grant -Scope $script:StagingScope).Error | Should -BeNullOrEmpty
        }

        It 'takes the subscription of the twin from Context.Twin.SubscriptionId and, when the context has none, from Context.SubscriptionId' {
            $ctx = New-TestContext
            $ctx.Twin.SubscriptionId = $script:OtherSub
            (Invoke-Grant -Context $ctx).Error | Should -Not -BeNullOrEmpty
            $script:Arm.Log.Count | Should -Be 0
            $ctx2 = New-TestContext
            $ctx2.PSObject.Properties.Remove('Twin')
            (Invoke-Grant -Context $ctx2).Error | Should -BeNullOrEmpty
        }

        It 'refuses -Scope when it is a list of two scopes: one scope for each call' {
            $failure = (Invoke-Grant -Extra @{ Scope = @($script:TwinScope, $script:StagingScope) }).Error
            $failure | Should -Not -BeNullOrEmpty
            $script:Arm.Log.Count | Should -Be 0
        }

        It 'refuses the privileged role definition <Label> before any call' -ForEach $script:PrivilegedRoleIdCase {
            $failure = (Invoke-Grant -RoleDefinition $Id).Error
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'RestoreRolePrivileged'
            $script:Arm.Log.Count | Should -Be 0
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'names all five privileged roles in the refusal of the privileged role definition <Label>' -ForEach @(
            @{ Label = 'Owner'; Id = '8e3af657-a8ff-443c-a75c-2fe8c4bcb635' }
            @{ Label = 'Security Admin'; Id = 'fb1c8493-542b-48eb-b624-b4c8fea62acd' }
        ) {
            $failure = (Invoke-Grant -RoleDefinition $Id).Error
            $failure | Should -Not -BeNullOrEmpty
            foreach ($role in @('Owner', 'Contributor', 'User Access Administrator', 'Role Based Access Control Administrator', 'Security Admin')) {
                $failure.Exception.Message.Contains($role) | Should -BeTrue -Because "the refusal of $Label has to name $role, one of the five roles that the core-security group refuses (the text is compared ordinally)"
            }
        }

        It 'does not refuse the role definition <Label>, which only looks like the id of a privileged role: only the exact id is refused' -ForEach @(
            @{ Label = 'the id of Security Admin with its last digit changed'; Id = 'fb1c8493-542b-48eb-b624-b4c8fea62ace' }
            @{ Label = 'the id of Security Admin with its first digit changed'; Id = 'eb1c8493-542b-48eb-b624-b4c8fea62acd' }
            @{ Label = 'the id of Owner with its last digit changed'; Id = '8e3af657-a8ff-443c-a75c-2fe8c4bcb636' }
        ) {
            $outcome = Invoke-Grant -RoleDefinition $Id
            $outcome.Error | Should -BeNullOrEmpty -Because 'an id that is not one of the privileged ids is no privileged role'
        }

        It 'refuses a role definition that is <Label> before any call' -ForEach $script:BadRoleDefinitionCase {
            $failure = (Invoke-Grant -RoleDefinition $Id).Error
            $failure | Should -Not -BeNullOrEmpty
            $script:Arm.Log.Count | Should -Be 0
        }

        It 'refuses a role definition object whose actions hold a star or a text that is not an action, before any call' -ForEach @(
            @{ Label = 'a star'; Actions = @('Microsoft.Compute/*') }
            @{ Label = 'a lone star'; Actions = @('*') }
            @{ Label = 'a text that is not an action'; Actions = @('read everything') }
            @{ Label = 'an empty list'; Actions = @() }
        ) {
            $definition = [pscustomobject]@{ Id = $script:RoleDefinitionId; Actions = $Actions }
            $failure = (Invoke-Grant -RoleDefinition $definition -Probe $null).Error
            $failure | Should -Not -BeNullOrEmpty
            $script:Arm.Log.Count | Should -Be 0
        }

        It 'refuses a principal that is not a GUID, and a run id that is not the run id of the context' {
            (Invoke-Grant -Extra @{ PrincipalId = 'someone' }).Error | Should -Not -BeNullOrEmpty
            (Invoke-Grant -Extra @{ PrincipalId = "$($script:Principal)`n" }).Error | Should -Not -BeNullOrEmpty
            $failure = (Invoke-Grant -Extra @{ RunId = 'dr-20261105-ffffffff' }).Error
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception.Message | Should -Match 'run id'
            $script:Arm.Log.Count | Should -Be 0
            (Invoke-Grant -Extra @{ RunId = $script:Run }).Error | Should -BeNullOrEmpty
        }

        It 'refuses a run id that differs from the run id of the context only in letter case: the description that the executor proves is compared ordinally' {
            $failure = (Invoke-Grant -Extra @{ RunId = $script:Run.ToUpperInvariant() }).Error
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception.Message | Should -Match 'run id'
            $script:Arm.Log.Count | Should -Be 0
        }

        It 'refuses a call before it looks at the deadline: a call that is refused raises its refusal when the deadline has passed too, and answers no timeout' {
            $ctx = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-5))
            $principal = Invoke-Grant -Context $ctx -Extra @{ PrincipalId = 'someone' }
            $principal.Error | Should -Not -BeNullOrEmpty
            $principal.Result | Should -BeNullOrEmpty
            $scope = Invoke-Grant -Context $ctx -Scope "/subscriptions/$($script:Sub)/resourceGroups/$($script:SourceRg)"
            $scope.Error | Should -Not -BeNullOrEmpty
            $scope.Result | Should -BeNullOrEmpty
            $script:Arm.Log.Count | Should -Be 0
        }

        It 'says that the context has no SourceCellRg when it has none, and not that the scope is in the source group' {
            $ctx = New-TestContext
            $ctx.SourceCellRg = ''
            $failure = (Invoke-Grant -Context $ctx).Error
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception.Message | Should -Match 'The context has no SourceCellRg'
            $script:Arm.Log.Count | Should -Be 0
        }

        It 'takes a scope of 800 characters, the longest id that it takes, and refuses one of 801 with the message about an Azure resource id' {
            # The executor has limits of its own for the id of a ref, so what it does with an id of 800 characters is mocked: this test is about the scope guard of the helper.
            Mock Invoke-RestoreCleanup -ModuleName RestoreRole -MockWith {
                $ref = @($CleanupRefs)[0]
                [pscustomobject]@{ removed = @([pscustomobject]@{ kind = $ref.kind; resourceId = $ref.resourceId }); skipped = @(); failed = @() }
            }
            $longest = Get-LongTwinScope -Length 800
            $longest.Length | Should -Be 800
            (Invoke-Grant -Scope $longest).Error | Should -BeNullOrEmpty
            $tooLong = Get-LongTwinScope -Length 801
            $tooLong.Length | Should -Be 801
            $before = $script:Arm.Log.Count
            $failure = (Invoke-Grant -Scope $tooLong).Error
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception.Message | Should -Match 'Azure resource id'
            $script:Arm.Log.Count | Should -Be $before
        }

        It 'refuses a run id that the description cannot hold, before any call' {
            $ctx = New-TestContext -RunId 'DR-UPPER'
            (Invoke-Grant -Context $ctx).Error | Should -Not -BeNullOrEmpty
            $script:Arm.Log.Count | Should -Be 0
        }

        It 'needs a probe when the role definition names no actions (a bare id): the default probe cannot know what to wait for' {
            $failure = (Invoke-Grant -Probe $null).Error
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception.Message | Should -Match 'Probe'
            $script:Arm.Log.Count | Should -Be 0
        }

        It 'accepts a budget of 1 and of 3600 seconds and an interval of 1 and of 300 seconds, and refuses 0, 3601 and an interval of 0 or 301' {
            (Invoke-Grant -Budget 1).Error | Should -BeNullOrEmpty
            (Invoke-Grant -Budget 3600).Error | Should -BeNullOrEmpty
            (Invoke-Grant -Interval 1).Error | Should -BeNullOrEmpty
            (Invoke-Grant -Interval 300).Error | Should -BeNullOrEmpty
            (Get-Failure { Invoke-Grant -Budget 0 }) | Should -BeNullOrEmpty
            (Invoke-Grant -Budget 0).Error | Should -Not -BeNullOrEmpty
            (Invoke-Grant -Budget 3601).Error | Should -Not -BeNullOrEmpty
            (Invoke-Grant -Interval 0).Error | Should -Not -BeNullOrEmpty
            (Invoke-Grant -Interval 301).Error | Should -Not -BeNullOrEmpty
        }
    }

    Context 'the wait for propagation, on a clock that nobody waits for' {

        It 'asks the probe again after each sleep of the poll interval until it passes, and runs the script block only then' {
            $slept = [System.Collections.Generic.List[int]]::new()
            $state = @{ Calls = 0; Ran = 0 }
            $probe = { $state.Calls++; $state.Calls -ge 3 }.GetNewClosure()
            $block = { $state.Ran++; 'ran' }.GetNewClosure()
            $sleep = { param($Seconds) $slept.Add($Seconds) }.GetNewClosure()
            $outcome = Invoke-Grant -Probe $probe -Block $block -Budget 900 -Interval 15 -Sleep $sleep
            $outcome.Error | Should -BeNullOrEmpty
            $outcome.Result.State | Should -BeExactly 'completed'
            $state.Calls | Should -Be 3
            $state.Ran | Should -Be 1
            @($slept) | Should -Be @(15, 15)
        }

        It 'does not sleep at all when the probe passes at once' {
            $slept = [System.Collections.Generic.List[int]]::new()
            $sleep = { param($Seconds) $slept.Add($Seconds) }.GetNewClosure()
            (Invoke-Grant -Sleep $sleep).Result.State | Should -BeExactly 'completed'
            $slept.Count | Should -Be 0
        }

        It 'sleeps for real with the default clock: it asks Start-Sleep for the poll interval after each probe that is not yet ready' {
            $script:DefaultClockSleep = [System.Collections.Generic.List[double]]::new()
            Mock Start-Sleep -ModuleName RestoreRole -MockWith { $script:DefaultClockSleep.Add([double]$Seconds) }
            $state = @{ Calls = 0 }
            $probe = { $state.Calls++; $state.Calls -ge 3 }.GetNewClosure()
            $outcome = Invoke-WithRestoreRole -PrincipalId $script:Principal -Scope $script:TwinScope -RoleDefinition $script:RoleDefinitionId -Context $script:Ctx -Probe $probe -PollIntervalSeconds 15 -ScriptBlock { 'ran' }
            $outcome.State | Should -BeExactly 'completed'
            @($script:DefaultClockSleep) | Should -Be @(15, 15)
        }

        It 'polls every 15 seconds when the call names no interval' {
            $slept = [System.Collections.Generic.List[int]]::new()
            $sleep = { param($Seconds) $slept.Add($Seconds) }.GetNewClosure()
            $state = @{ Calls = 0 }
            $probe = { $state.Calls++; $state.Calls -ge 3 }.GetNewClosure()
            $outcome = Invoke-WithRestoreRole -PrincipalId $script:Principal -Scope $script:TwinScope -RoleDefinition $script:RoleDefinitionId -Context $script:Ctx -Probe $probe -SleepScript $sleep -ScriptBlock { 'ran' }
            $outcome.State | Should -BeExactly 'completed'
            @($slept) | Should -Be @(15, 15)
        }

        It 'counts the time that a probe takes as well as the sleeps: a probe of 2 seconds with a budget of 1 second ends the wait after that one probe' {
            $state = @{ Calls = 0 }
            $probe = { $state.Calls++; Start-Sleep -Seconds 2; $false }.GetNewClosure()
            $outcome = Invoke-Grant -Probe $probe -Budget 1 -Interval 1
            $outcome.Error | Should -BeNullOrEmpty
            $outcome.Result.Detail | Should -BeExactly 'budget-exhausted'
            $state.Calls | Should -Be 1
        }

        It 'counts the time that a probe takes in fractions of a second and rounds what is left of the budget up to the next whole second: a probe of 0.6 seconds leaves 9.4 seconds, so the sleep is 10 and not 9' {
            $slept = [System.Collections.Generic.List[int]]::new()
            $sleep = { param($Seconds) $slept.Add($Seconds) }.GetNewClosure()
            $probe = { Start-Sleep -Milliseconds 600; $false }
            $outcome = Invoke-Grant -Probe $probe -Budget 10 -Interval 15 -Sleep $sleep
            $outcome.Result.Detail | Should -BeExactly 'budget-exhausted'
            @($slept) | Should -Be @(10)
        }

        It 'ends an exhausted budget as unavailable(role) with the script block never run, the total sleep within the budget and the revoke sent' {
            $slept = [System.Collections.Generic.List[int]]::new()
            $state = @{ Calls = 0; Ran = 0 }
            $probe = { $state.Calls++; $false }.GetNewClosure()
            $block = { $state.Ran++ }.GetNewClosure()
            $sleep = { param($Seconds) $slept.Add($Seconds) }.GetNewClosure()
            $outcome = Invoke-Grant -Probe $probe -Block $block -Budget 60 -Interval 20 -Sleep $sleep
            $outcome.Error | Should -BeNullOrEmpty
            $outcome.Result.State | Should -BeExactly 'unavailable'
            $outcome.Result.Reason | Should -BeExactly 'role'
            $outcome.Result.Detail | Should -BeExactly 'budget-exhausted'
            $state.Ran | Should -Be 0
            $state.Calls | Should -Be 4
            @($slept) | Should -Be @(20, 20, 20)
            (Get-Calls -Method DELETE).Count | Should -Be 1
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'cuts the last sleep to what is left of the budget, so that the sleeps never add up to more than the budget' {
            $slept = [System.Collections.Generic.List[int]]::new()
            $sleep = { param($Seconds) $slept.Add($Seconds) }.GetNewClosure()
            $outcome = Invoke-Grant -Probe { $false } -Budget 50 -Interval 20 -Sleep $sleep
            $outcome.Result.Reason | Should -BeExactly 'role'
            @($slept) | Should -Be @(20, 20, 10)
            (@($slept) | Measure-Object -Sum).Sum | Should -Be 50
        }

        It 'treats a probe that throws as not yet and a probe that answers anything but the boolean true as not yet' {
            $state = @{ Calls = 0 }
            $probe = { $state.Calls++; if ($state.Calls -eq 1) { throw 'boom' }; if ($state.Calls -eq 2) { return 'yes' }; if ($state.Calls -eq 3) { return 1 }; $true }.GetNewClosure()
            $outcome = Invoke-Grant -Probe $probe
            $outcome.Result.State | Should -BeExactly 'completed'
            $state.Calls | Should -Be 4
        }

        It 'uses the caller''s effective permissions as the default probe when the role definition names its actions: not yet while they lack an action, ready when they hold it' {
            $permissionsUrl = [regex]::Escape("$($script:TwinScope)/providers/Microsoft.Authorization/permissions")
            $missing = '{"value":[{"actions":["Microsoft.Compute/virtualMachines/read"],"notActions":[],"dataActions":[],"notDataActions":[]}]}'
            $granted = '{"value":[{"actions":["Microsoft.Compute/virtualMachines/read","Microsoft.Compute/virtualMachines/write"],"notActions":[],"dataActions":[],"notDataActions":[]}]}'
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern ($permissionsUrl + '\?api-version=2022-04-01') -Body $missing
            $slept = [System.Collections.Generic.List[int]]::new()
            $arm = $script:Arm
            $definition = [pscustomobject]@{ Id = $script:RoleDefinitionId; Actions = $script:WriterActions }
            # After the first sleep the answer changes: the fake answers with the granted list from the second read on (a closure holds no test function).
            $sleepSwitch = { param($Seconds) $slept.Add($Seconds); $arm.Responses[0].Body = $granted }.GetNewClosure()
            $outcome = Invoke-Grant -RoleDefinition $definition -Probe $null -Sleep $sleepSwitch
            $outcome.Error | Should -BeNullOrEmpty
            $outcome.Result.State | Should -BeExactly 'completed'
            $slept.Count | Should -Be 1
            (Get-Calls -Method GET -Like '/providers/Microsoft.Authorization/permissions').Count | Should -Be 2
        }

        It 'ends a default probe whose permissions read is refused as unavailable(role) with the detail probe-unavailable at once, without waiting' {
            $permissionsUrl = [regex]::Escape("$($script:TwinScope)/providers/Microsoft.Authorization/permissions")
            Add-FakeArmFault -Arm $script:Arm -Method GET -Pattern $permissionsUrl -Status 403 -Code 'AuthorizationFailed'
            $slept = [System.Collections.Generic.List[int]]::new()
            $sleep = { param($Seconds) $slept.Add($Seconds) }.GetNewClosure()
            $definition = [pscustomobject]@{ Id = $script:RoleDefinitionId; Actions = $script:WriterActions }
            $outcome = Invoke-Grant -RoleDefinition $definition -Probe $null -Sleep $sleep
            $outcome.Error | Should -BeNullOrEmpty
            $outcome.Result.State | Should -BeExactly 'unavailable'
            $outcome.Result.Reason | Should -BeExactly 'role'
            $outcome.Result.Detail | Should -BeExactly 'probe-unavailable'
            $slept.Count | Should -Be 0
            (Get-Calls -Method DELETE).Count | Should -Be 1 -Because 'the assignment was made, so it is revoked'
        }
    }

    Context 'the deadline' {

        It 'ends a deadline that has passed before the start as unavailable(timeout) and sends nothing: no ref, no PUT, no revoke' {
            $ctx = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-5))
            $state = @{ Ran = 0 }
            $block = { $state.Ran++ }.GetNewClosure()
            $outcome = Invoke-Grant -Context $ctx -Block $block
            $outcome.Error | Should -BeNullOrEmpty
            $outcome.Result.State | Should -BeExactly 'unavailable'
            $outcome.Result.Reason | Should -BeExactly 'timeout'
            $state.Ran | Should -Be 0
            $script:Arm.Log.Count | Should -Be 0
            @($ctx.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'ends a deadline that passes during the wait as unavailable(timeout), never runs the script block and revokes the assignment' {
            $ctx = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(30))
            $state = @{ Ran = 0 }
            $block = { $state.Ran++ }.GetNewClosure()
            $sleep = { $ctx.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }.GetNewClosure()
            $outcome = Invoke-Grant -Context $ctx -Block $block -Probe { $false } -Sleep $sleep
            $outcome.Error | Should -BeNullOrEmpty
            $outcome.Result.State | Should -BeExactly 'unavailable'
            $outcome.Result.Reason | Should -BeExactly 'timeout'
            $state.Ran | Should -Be 0
            (Get-Calls -Method PUT).Count | Should -Be 1
            (Get-Calls -Method DELETE).Count | Should -Be 1
            @($ctx.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'ends a deadline that passes right after the PUT as unavailable(timeout), never runs the script block and revokes the assignment' {
            $ctx = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(30))
            Add-FakeArmHook -Arm $script:Arm -Pattern 'roleAssignments' -Action ({ $ctx.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }.GetNewClosure())
            $state = @{ Ran = 0 }
            $block = { $state.Ran++ }.GetNewClosure()
            $outcome = Invoke-Grant -Context $ctx -Block $block
            $outcome.Error | Should -BeNullOrEmpty
            $outcome.Result.Reason | Should -BeExactly 'timeout'
            $state.Ran | Should -Be 0
            (Get-Calls -Method DELETE).Count | Should -Be 1
            @($ctx.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'takes the earlier of -DeadlineUtc and the deadline of the context' {
            $ctx = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(30))
            $outcome = Invoke-Grant -Context $ctx -Extra @{ DeadlineUtc = [datetime]::UtcNow.AddSeconds(-5) }
            $outcome.Result.Reason | Should -BeExactly 'timeout'
            $script:Arm.Log.Count | Should -Be 0
            $ctx2 = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-5))
            (Invoke-Grant -Context $ctx2 -Extra @{ DeadlineUtc = [datetime]::UtcNow.AddMinutes(30) }).Result.Reason | Should -BeExactly 'timeout'
            $ctx3 = New-TestContext
            (Invoke-Grant -Context $ctx3 -Extra @{ DeadlineUtc = [datetime]::UtcNow.AddMinutes(30) }).Result.State | Should -BeExactly 'completed'
        }

        It 'revokes with a fresh deadline: a deadline that has passed never stops the revoke' {
            $ctx = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(30))
            $block = { $ctx.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-60); 'late' }.GetNewClosure()
            $outcome = Invoke-Grant -Context $ctx -Block $block
            $outcome.Error | Should -BeNullOrEmpty
            $outcome.Result.Value | Should -BeExactly 'late'
            (Get-Calls -Method DELETE).Count | Should -Be 1
            @($ctx.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'cuts a sleep to the time that is left before the deadline: a deadline in 3 seconds and a poll interval of 15 seconds give a first sleep of 3 seconds at most' {
            $ctx = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(3))
            $slept = [System.Collections.Generic.List[int]]::new()
            $sleep = { param($Seconds) $slept.Add($Seconds); $ctx.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }.GetNewClosure()
            $outcome = Invoke-Grant -Context $ctx -Probe { $false } -Sleep $sleep
            $outcome.Result.Reason | Should -BeExactly 'timeout'
            $slept.Count | Should -Be 1
            $slept[0] | Should -BeGreaterOrEqual 1
            $slept[0] | Should -BeLessOrEqual 3
        }

        It 'sleeps one second and not none when the deadline passes while the probe runs: the cut to the time before the deadline never goes below one second' {
            $deadline = [datetime]::UtcNow.AddSeconds(3)
            $ctx = New-TestContext -DeadlineUtc $deadline
            $slept = [System.Collections.Generic.List[int]]::new()
            $sleep = { param($Seconds) $slept.Add($Seconds) }.GetNewClosure()
            $probe = { while ([datetime]::UtcNow -le $deadline) { Start-Sleep -Milliseconds 20 }; $false }.GetNewClosure()
            $outcome = Invoke-Grant -Context $ctx -Probe $probe -Sleep $sleep
            $outcome.Error | Should -BeNullOrEmpty
            $outcome.Result.Reason | Should -BeExactly 'timeout'
            @($slept) | Should -Be @(1)
        }

        It 'waits as it should for a deadline that is 100 years ahead, which is more seconds than an Int32 holds: the poll interval is slept and the call completes' {
            $ctx = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddYears(100))
            $slept = [System.Collections.Generic.List[int]]::new()
            $sleep = { param($Seconds) $slept.Add($Seconds) }.GetNewClosure()
            $state = @{ Calls = 0 }
            $probe = { $state.Calls++; $state.Calls -ge 2 }.GetNewClosure()
            $outcome = Invoke-Grant -Context $ctx -Probe $probe -Sleep $sleep
            $outcome.Error | Should -BeNullOrEmpty
            $outcome.Result.State | Should -BeExactly 'completed'
            @($slept) | Should -Be @(15)
        }

        It 'reads a deadline that is written as a local time as the same instant in UTC (the call and the context): the instant 30 minutes ahead is not over and the instant 30 minutes back is, whatever the zone of the machine (in UTC the two readings agree)' {
            $ahead = [datetime]::UtcNow.AddMinutes(30).ToLocalTime()
            $back = [datetime]::UtcNow.AddMinutes(-30).ToLocalTime()
            $ahead.Kind | Should -Be ([System.DateTimeKind]::Local)
            (Invoke-Grant -Extra @{ DeadlineUtc = $ahead }).Result.State | Should -BeExactly 'completed'
            (Invoke-Grant -Context (New-TestContext -DeadlineUtc $ahead)).Result.State | Should -BeExactly 'completed'
            (Invoke-Grant -Extra @{ DeadlineUtc = $back }).Result.Reason | Should -BeExactly 'timeout'
            (Invoke-Grant -Context (New-TestContext -DeadlineUtc $back)).Result.Reason | Should -BeExactly 'timeout'
        }
    }

    Context 'the revoke goes through Invoke-RestoreCleanup, once, from the finally block, on every path' {

        BeforeEach {
            $script:CleanupCalls = [System.Collections.Generic.List[object]]::new()
            Mock Invoke-RestoreCleanup -ModuleName RestoreRole -MockWith {
                $script:CleanupCalls.Add([pscustomobject]@{ Refs = @($CleanupRefs); Context = $Context; Count = $script:CleanupCalls.Count + 1 })
                & $script:RealCleanup @PesterBoundParameters
            }
        }

        It 'calls it exactly once after a script block that works, with the one role-assignment ref of the grant and the context of the call' {
            $outcome = Invoke-Grant
            $outcome.Error | Should -BeNullOrEmpty
            Should -Invoke Invoke-RestoreCleanup -ModuleName RestoreRole -Exactly -Times 1
            $call = $script:CleanupCalls[0]
            @($call.Refs).Count | Should -Be 1
            $call.Refs[0].kind | Should -BeExactly 'role-assignment'
            $call.Refs[0].resourceId | Should -BeExactly (Get-Calls -Method PUT)[0].Path
            $call.Refs[0].createdByRunId | Should -BeExactly $script:Run
            [object]::ReferenceEquals($call.Context, $script:Ctx) | Should -BeTrue
        }

        It 'calls it exactly once after a script block that throws, rethrows the error of the script block and leaves nothing behind' {
            $outcome = Invoke-Grant -Block { throw 'the work failed' }
            $outcome.Error | Should -Not -BeNullOrEmpty
            $outcome.Error.Exception.Message | Should -BeExactly 'the work failed'
            Should -Invoke Invoke-RestoreCleanup -ModuleName RestoreRole -Exactly -Times 1
            $script:CleanupCalls[0].Refs[0].createdByRunId | Should -BeExactly $script:Run
            (Get-Calls -Method DELETE).Count | Should -Be 1
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'calls it exactly once when the budget is exhausted and exactly once when the deadline passes' {
            $null = Invoke-Grant -Probe { $false } -Budget 10 -Interval 5
            Should -Invoke Invoke-RestoreCleanup -ModuleName RestoreRole -Exactly -Times 1
            $ctx = New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(30))
            $sleep = { $ctx.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1) }.GetNewClosure()
            $null = Invoke-Grant -Context $ctx -Probe { $false } -Sleep $sleep
            Should -Invoke Invoke-RestoreCleanup -ModuleName RestoreRole -Exactly -Times 2
        }

        It 'calls it once for each grant of two nested calls, innermost first, each time with its own one ref' {
            $inner = {
                $null = Invoke-WithRestoreRole -PrincipalId $script:Principal -Scope $script:StagingScope -RoleDefinition $script:RoleDefinitionId -Context $script:Ctx -Probe { $true } -SleepScript $script:DefaultSleep -ScriptBlock { 'inner' }
            }
            $outcome = Invoke-Grant -Block $inner
            $outcome.Error | Should -BeNullOrEmpty
            Should -Invoke Invoke-RestoreCleanup -ModuleName RestoreRole -Exactly -Times 2
            $script:CleanupCalls[0].Refs[0].resourceId | Should -Match 'storageAccounts/sttwin1/providers/Microsoft\.Authorization/roleAssignments/'
            $script:CleanupCalls[1].Refs[0].resourceId | Should -Not -Match 'storageAccounts'
            $deletes = Get-Calls -Method DELETE
            $deletes.Count | Should -Be 2
            $deletes[0].Path | Should -Be $script:CleanupCalls[0].Refs[0].resourceId
            $deletes[1].Path | Should -Be $script:CleanupCalls[1].Refs[0].resourceId
        }

        It 'does not call it when nothing was recorded: a scope that is refused and a deadline that has passed' {
            $null = Invoke-Grant -Scope "/subscriptions/$($script:Sub)/resourceGroups/$($script:SourceRg)"
            $null = Invoke-Grant -Context (New-TestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-5)))
            Should -Invoke Invoke-RestoreCleanup -ModuleName RestoreRole -Exactly -Times 0
        }
    }

    Context 'a revoke that fails' {

        It 'raises RestoreRoleRevokeError with the closed reason <Reason> of the executor for <Label> on the revoke, and the ref stays' -ForEach $script:RevokeFailureCase {
            Add-FakeArmFault -Arm $script:Arm -Method DELETE -Pattern 'roleAssignments' -Status $Status -Code 'Sentinel'
            $outcome = Invoke-Grant
            $outcome.Error | Should -Not -BeNullOrEmpty
            $outcome.Error.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleRevokeError'
            $outcome.Error.Exception.GetType().Name | Should -BeExactly 'RestoreRoleRevokeError'
            $outcome.Error.Exception.Reason | Should -BeExactly $Reason
            $outcome.Error.Exception.ResourceId | Should -BeExactly (Get-Calls -Method PUT)[0].Path
            $outcome.Error.Exception.Message | Should -Not -Match 'Sentinel'
            $outcome.Error.Exception.Message | Should -Match ([regex]::Escape("could not be revoked ($Reason)"))
            $refs = @($script:Ctx.Restore.CleanupRefs)
            $refs.Count | Should -Be 1
            $refs[0].kind | Should -BeExactly 'role-assignment'
            $refs[0].resourceId | Should -BeExactly (Get-Calls -Method PUT)[0].Path
        }

        It 'lets the end-of-drill cleanup retry the ref that stayed, and a retry that works removes the assignment' {
            Add-FakeArmFault -Arm $script:Arm -Method DELETE -Pattern 'roleAssignments' -Status 403 -Code 'AuthorizationFailed' -Times 1
            $outcome = Invoke-Grant
            $outcome.Error.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleRevokeError'
            $assignment = (Get-Calls -Method PUT)[0].Path
            (Test-FakeArmResource -Arm $script:Arm -Id $assignment) | Should -BeTrue
            $retry = Invoke-RestoreCleanup -CleanupRefs @($script:Ctx.Restore.CleanupRefs) -Context $script:Ctx
            @($retry.removed).Count | Should -Be 1
            @($retry.failed).Count | Should -Be 0
            (Test-FakeArmResource -Arm $script:Arm -Id $assignment) | Should -BeFalse
        }

        It 'raises RestoreRoleRevokeError when the script block threw and the revoke failed too, and keeps the error of the script block as its inner exception' {
            Add-FakeArmFault -Arm $script:Arm -Method DELETE -Pattern 'roleAssignments' -Status 403 -Code 'AuthorizationFailed'
            $outcome = Invoke-Grant -Block { throw 'the work failed' }
            $outcome.Error.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleRevokeError'
            $outcome.Error.Exception.InnerException.Message | Should -BeExactly 'the work failed'
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
        }

        It 'treats an assignment that is already gone as revoked: skipped takes the ref out and raises nothing' {
            $arm = $script:Arm
            $block = { $put = @($arm.Log | Where-Object { $_.Method -ceq 'PUT' })[0]; $null = $arm.Resources.Remove($put.Path.TrimEnd('/')) }.GetNewClosure()
            $outcome = Invoke-Grant -Block $block
            $outcome.Error | Should -BeNullOrEmpty
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
            (Get-Calls -Method DELETE).Count | Should -Be 0
        }

        It 'does not revoke an assignment that another run made: a description that is not drillId= and the run id is not proven, the revoke fails as not-proven and nothing is removed' {
            $arm = $script:Arm
            $block = {
                $put = @($arm.Log | Where-Object { $_.Method -ceq 'PUT' })[0]
                $arm.Resources[$put.Path.TrimEnd('/')].Properties['description'] = 'drillId=dr-20261105-ffffffff'
            }.GetNewClosure()
            $outcome = Invoke-Grant -Block $block
            $outcome.Error.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleRevokeError'
            $outcome.Error.Exception.Reason | Should -BeExactly 'not-proven'
            (Get-Calls -Method DELETE).Count | Should -Be 0
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
        }

        It 'keeps the error of a cleanup call that itself throws as the inner exception of RestoreRoleRevokeError, with the reason handler-error, and the ref stays' {
            Mock Invoke-RestoreCleanup -ModuleName RestoreRole -MockWith { throw [System.ArgumentException]::new('the cleanup failed') }
            $outcome = Invoke-Grant
            $outcome.Error.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleRevokeError'
            $outcome.Error.Exception.Reason | Should -BeExactly 'handler-error'
            $outcome.Error.Exception.InnerException | Should -BeOfType ([System.ArgumentException])
            $outcome.Error.Exception.InnerException.Message | Should -BeExactly 'the cleanup failed'
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
        }

        It 'revokes even when the script block sets the -WhatIf preference of the session: the revoke is called with -WhatIf:$false, so it is not turned into a no-op' {
            $before = $global:WhatIfPreference
            try { $outcome = Invoke-Grant -Block { $global:WhatIfPreference = $true; 'x' } }
            finally { $global:WhatIfPreference = $before }
            $outcome.Error | Should -BeNullOrEmpty
            (Get-Calls -Method DELETE).Count | Should -Be 1
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'never lets free text of an executor reach the reason of RestoreRoleRevokeError: a reason that is no token becomes handler-error' {
            Mock Invoke-RestoreCleanup -ModuleName RestoreRole -MockWith {
                $ref = @($CleanupRefs)[0]
                [pscustomobject]@{ removed = @(); skipped = @(); failed = @([pscustomobject]@{ kind = $ref.kind; resourceId = $ref.resourceId; reason = 'Free text: https://x?sig=1' }) }
            }
            $outcome = Invoke-Grant
            $outcome.Error.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleRevokeError'
            $outcome.Error.Exception.Reason | Should -BeExactly 'handler-error'
            $outcome.Error.Exception.Message | Should -Not -Match 'sig='
        }

        It 'takes a token that the executor gives as the reason, and compares the ref of the answer by kind exactly and by resource id without regard to letter case' {
            Mock Invoke-RestoreCleanup -ModuleName RestoreRole -MockWith {
                $ref = @($CleanupRefs)[0]
                [pscustomobject]@{ removed = @(); skipped = @(); failed = @([pscustomobject]@{ kind = $ref.kind; resourceId = $ref.resourceId.ToUpperInvariant(); reason = 'service-error' }) }
            }
            $outcome = Invoke-Grant
            $outcome.Error.Exception.Reason | Should -BeExactly 'service-error'
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
        }

        It 'counts an assignment that the executor reports as removed with its id in another letter case as removed, and an entry of another kind as no answer for the ref of the grant: <Label>' -ForEach @(
            @{ Label = 'the id in capitals'; Kind = 'role-assignment'; Upper = $true; Revoked = $true }
            @{ Label = 'the kind in capitals'; Kind = 'ROLE-ASSIGNMENT'; Upper = $false; Revoked = $false }
        ) {
            $script:AnswerKind = $Kind
            $script:AnswerUpper = $Upper
            Mock Invoke-RestoreCleanup -ModuleName RestoreRole -MockWith {
                $ref = @($CleanupRefs)[0]
                $id = $(if ($script:AnswerUpper) { $ref.resourceId.ToUpperInvariant() } else { $ref.resourceId })
                [pscustomobject]@{ removed = @([pscustomobject]@{ kind = $script:AnswerKind; resourceId = $id }); skipped = @(); failed = @() }
            }
            $outcome = Invoke-Grant
            if ($Revoked) {
                $outcome.Error | Should -BeNullOrEmpty
                @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
            }
            else {
                $outcome.Error.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleRevokeError'
                $outcome.Error.Exception.Reason | Should -BeExactly 'handler-error'
                @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 1
            }
        }
    }

    Context 'a PUT that fails or that is lost' {

        It 'revokes nothing and raises the error of the PUT when the PUT is refused: the ref was recorded first, the executor finds no assignment and skips it' {
            Add-FakeArmFault -Arm $script:Arm -Method PUT -Pattern 'roleAssignments' -Status 403 -Code 'AuthorizationFailed'
            $state = @{ Ran = 0 }
            $block = { $state.Ran++ }.GetNewClosure()
            $outcome = Invoke-Grant -Block $block
            $outcome.Error | Should -Not -BeNullOrEmpty
            $outcome.Error.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            $state.Ran | Should -Be 0
            (Get-Calls -Method DELETE).Count | Should -Be 0
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'revokes an assignment that the service made although the answer of the PUT was lost, because the ref was recorded before the PUT' {
            Add-FakeArmFault -Arm $script:Arm -Method PUT -Pattern 'roleAssignments' -Status 500 -Code 'Timeout' -AfterEffect
            $outcome = Invoke-Grant
            $outcome.Error | Should -Not -BeNullOrEmpty
            $assignment = (Get-Calls -Method PUT)[0].Path
            (Test-FakeArmResource -Arm $script:Arm -Id $assignment) | Should -BeFalse
            (Get-Calls -Method DELETE).Count | Should -Be 1
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
        }
    }

    Context 'nested calls, one scope for each call' {

        It 'assigns the outer scope first, then the inner one, and revokes the inner assignment before the outer one' {
            $innerResult = $null
            $inner = {
                $script:InnerResult = Invoke-WithRestoreRole -PrincipalId $script:Principal -Scope $script:StagingScope -RoleDefinition $script:RoleDefinitionId -Context $script:Ctx -Probe { $true } -SleepScript $script:DefaultSleep -ScriptBlock { 'inner' }
                'outer'
            }
            $outcome = Invoke-Grant -Block $inner
            $outcome.Error | Should -BeNullOrEmpty
            $outcome.Result.Value | Should -BeExactly 'outer'
            $script:InnerResult.Value | Should -BeExactly 'inner'
            $order = @($script:Arm.Log | Where-Object { $_.Method -in @('PUT', 'DELETE') } | ForEach-Object { '{0} {1}' -f $_.Method, ($(if ($_.Path -match 'storageAccounts') { 'inner' } else { 'outer' })) })
            $order | Should -Be @('PUT outer', 'PUT inner', 'DELETE inner', 'DELETE outer')
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'revokes the inner assignment first and the outer one after it, when the inner script block throws, and the error reaches the caller' {
            $inner = {
                Invoke-WithRestoreRole -PrincipalId $script:Principal -Scope $script:StagingScope -RoleDefinition $script:RoleDefinitionId -Context $script:Ctx -Probe { $true } -SleepScript $script:DefaultSleep -ScriptBlock { throw 'the inner work failed' }
            }
            $outcome = Invoke-Grant -Block $inner
            $outcome.Error.Exception.Message | Should -BeExactly 'the inner work failed'
            $order = @($script:Arm.Log | Where-Object { $_.Method -eq 'DELETE' } | ForEach-Object { $(if ($_.Path -match 'storageAccounts') { 'inner' } else { 'outer' }) })
            $order | Should -Be @('inner', 'outer')
            @($script:Ctx.Restore.CleanupRefs).Count | Should -Be 0
        }

        It 'still revokes the outer assignment when the inner revoke fails: the inner ref stays and the error of the inner revoke reaches the caller' {
            Add-FakeArmFault -Arm $script:Arm -Method DELETE -Pattern 'storageAccounts' -Status 403 -Code 'AuthorizationFailed'
            $inner = {
                Invoke-WithRestoreRole -PrincipalId $script:Principal -Scope $script:StagingScope -RoleDefinition $script:RoleDefinitionId -Context $script:Ctx -Probe { $true } -SleepScript $script:DefaultSleep -ScriptBlock { 'inner' }
            }
            $outcome = Invoke-Grant -Block $inner
            $outcome.Error.FullyQualifiedErrorId | Should -BeExactly 'RestoreRoleRevokeError'
            $refs = @($script:Ctx.Restore.CleanupRefs)
            $refs.Count | Should -Be 1
            $refs[0].resourceId | Should -Match 'storageAccounts'
            (Get-Calls -Method DELETE).Count | Should -Be 2
        }
    }

    Context 'every call it makes is a call of the action map' {

        It 'maps every call of the helper and of the executor that it runs (the role-assignment PUT, GET and DELETE) to one action' {
            $actionMapPath = Join-Path $script:RepoRoot 'scripts' 'RestoreRbacActionMap.json'
            if (-not (Test-Path -LiteralPath $script:ScanRbacScript -PathType Leaf) -or -not (Test-Path -LiteralPath $script:RestoreRbacScript -PathType Leaf) -or -not (Test-Path -LiteralPath $actionMapPath -PathType Leaf)) {
                Set-ItResult -Skipped -Because 'the role scripts and the restore action map are not part of this repository yet'
                return
            }
            $null = Invoke-Grant
            foreach ($text in (Get-ScriptFunctionText -Path $script:ScanRbacScript -Name 'ConvertTo-RequiredAction')) { . ([scriptblock]::Create($text)) }
            foreach ($text in (Get-ScriptFunctionText -Path $script:RestoreRbacScript -Name 'Get-RestoreRbacActionMap')) { . ([scriptblock]::Create($text)) }
            $rows = @(Get-RestoreRbacActionMap -Path (Join-Path $script:RepoRoot 'scripts' 'RestoreRbacActionMap.json'))
            $log = @($script:Arm.Log.ToArray())
            @($log | ForEach-Object { $_.Method } | Sort-Object -Unique) | Should -Be @('DELETE', 'GET', 'PUT')
            @(Get-CallCoverageProblem -Log $log -Row $rows) | Should -Be @()
        }
    }
}

Describe 'RestoreRole.psm1 holds no delete code of its own' {

    It 'has no delete path: no Remove-AzRoleAssignment, no Invoke-CleanupDelete, no az role assignment delete, no REST call with the method DELETE, no DELETE in a string constant' {
        @(Get-RestoreRoleDeleteViolation -Path $script:RolePath) | Should -Be @()
    }

    It 'fails on a planted copy that holds <Label>, which proves that the scan can fail' -ForEach @(
        @{ Label = 'a call of Remove-AzRoleAssignment'; Tail = 'function Invoke-Planted { Remove-AzRoleAssignment -ObjectId x }'; Expect = 'Remove-AzRoleAssignment' }
        @{ Label = 'a call of Invoke-CleanupDelete'; Tail = 'function Invoke-Planted { Invoke-CleanupDelete -ResourceId x -ApiVersion y -Context z }'; Expect = 'Invoke-CleanupDelete' }
        @{ Label = 'az role assignment delete'; Tail = 'function Invoke-Planted { az role assignment delete --ids x }'; Expect = 'az with the word delete' }
        @{ Label = 'Invoke-ScanAzRest with the method DELETE'; Tail = 'function Invoke-Planted { Invoke-ScanAzRest -Context $c -Uri $u -Method DELETE }'; Expect = 'Invoke-ScanAzRest with the method DELETE' }
        @{ Label = 'Invoke-ScanAzRest with the method DELETE in quotes'; Tail = "function Invoke-Planted { Invoke-ScanAzRest -Context `$c -Uri `$u -Method 'delete' }"; Expect = 'with the method DELETE' }
        @{ Label = 'Invoke-RestMethod with the method DELETE'; Tail = 'function Invoke-Planted { Invoke-RestMethod -Uri $u -Method DELETE }'; Expect = 'Invoke-RestMethod with the method DELETE' }
        @{ Label = 'Invoke-WebRequest with the method DELETE'; Tail = 'function Invoke-Planted { Invoke-WebRequest -Uri $u -Method DELETE }'; Expect = 'Invoke-WebRequest with the method DELETE' }
        @{ Label = 'the verb held in a variable'; Tail = "function Invoke-Planted { `$verb = 'DELETE'; Invoke-ScanAzRest -Context `$c -Uri `$u -Method `$verb }"; Expect = 'string constant' }
        @{ Label = 'the verb in an expandable string'; Tail = 'function Invoke-Planted { $x = "send DELETE to $u" }'; Expect = 'string constant' }
        @{ Label = 'the .NET member that names the verb'; Tail = 'function Invoke-Planted { [System.Net.Http.HttpMethod]::Delete }'; Expect = 'a member named Delete' }
    ) {
        $planted = New-PlantedModule -Tail $Tail
        $violations = @(Get-RestoreRoleDeleteViolation -Path $planted)
        $violations.Count | Should -BeGreaterThan 0
        ($violations -join '; ') | Should -Match ([regex]::Escape($Expect))
    }

    It 'calls Invoke-RestoreCleanup exactly once and from a finally block' {
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:RolePath, [ref]$null, [ref]$null)
        $calls = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($node.GetCommandName(), 'Invoke-RestoreCleanup', [System.StringComparison]::Ordinal) }, $true))
        $calls.Count | Should -Be 1
        Test-AstInFinally -Node $calls[0] | Should -BeTrue
    }

    It 'records the cleanup ref with Add-RestoreCleanupRef before the call that sends the PUT, in the same function' {
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:RolePath, [ref]$null, [ref]$null)
        $commands = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $add = @($commands | Where-Object { [string]::Equals($_.GetCommandName(), 'Add-RestoreCleanupRef', [System.StringComparison]::Ordinal) })
        $put = @($commands | Where-Object { [string]::Equals($_.GetCommandName(), 'Invoke-ScanAzRest', [System.StringComparison]::Ordinal) -and $_.Extent.Text -cmatch '-Method\s+.?PUT' })
        $add.Count | Should -Be 1
        $put.Count | Should -Be 1
        $add[0].Extent.StartOffset | Should -BeLessThan $put[0].Extent.StartOffset
        $function = { param($node) for ($parent = $node.Parent; $null -ne $parent; $parent = $parent.Parent) { if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { return $parent.Name } } }
        (& $function $add[0]) | Should -BeExactly (& $function $put[0])
    }

    It 'has the Requires line, no Write-Host and no empty catch block' {
        $text = [System.IO.File]::ReadAllText($script:RolePath)
        $text | Should -Match '(?m)^#Requires -Version 7\.4'
        { Assert-NoForbiddenPatterns -Path $script:RolePath } | Should -Not -Throw
    }
}

Describe 'RestoreRole.psm1 compares exact words ordinally' {

    It 'compares no text with the culture of the machine: the module holds no case-sensitive operator, no case-sensitive switch and no -eq or -like against a text constant' {
        @(Get-CultureCompareViolation -Path $script:RolePath) | Should -Be @()
    }

    It 'finds each way of comparing with the culture in a planted copy of the module, which proves that the scan can fail' {
        foreach ($case in @(Get-CultureCompareProofCase)) {
            $planted = New-PlantedModule -Tail $case.Tail
            $violations = @(Get-CultureCompareViolation -Path $planted)
            $violations.Count | Should -Be 1 -Because "the plant $($case.Label) is the only change"
            $violations[0] | Should -Match ([regex]::Escape($case.Expect))
        }
    }
}

Describe 'the surface of the role helper that the consumers call' {

    It 'exports Get-RestoreRolePlan, Get-RestoreRoleDefinition and Invoke-WithRestoreRole and nothing else' {
        @((Get-Module RestoreRole).ExportedFunctions.Keys | Sort-Object) | Should -Be @('Get-RestoreRoleDefinition', 'Get-RestoreRolePlan', 'Invoke-WithRestoreRole')
    }

    It 'gives Invoke-WithRestoreRole the parameters PrincipalId, Scope, RoleDefinition, ScriptBlock and Context as mandatory and the others as optional, with a budget of 900 seconds' {
        $parameters = (Get-Command Invoke-WithRestoreRole).Parameters
        foreach ($name in @('PrincipalId', 'Scope', 'RoleDefinition', 'ScriptBlock', 'Context')) { $parameters[$name].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] }).Mandatory | Should -BeTrue -Because $name }
        foreach ($name in @('PropagationBudgetSeconds', 'PollIntervalSeconds', 'Probe', 'RunId', 'DeadlineUtc', 'SleepScript', 'PrincipalType')) { $parameters.ContainsKey($name) | Should -BeTrue -Because $name; $parameters[$name].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] }).Mandatory | Should -BeFalse -Because $name }
        (Get-ExportedSurface -Name Invoke-WithRestoreRole).parameters.Where({ $_.name -eq 'PropagationBudgetSeconds' }).default | Should -BeExactly '900'
        (Get-ExportedSurface -Name Invoke-WithRestoreRole).cmdletBinding.Keys | Should -Not -Contain 'SupportsShouldProcess'
    }

    It 'raises RestoreRoleRevokeError as an ErrorRecord whose id is the name of the class and whose members are Reason and ResourceId' {
        $type = 'RestoreRoleRevokeError' -as [type]
        $type | Should -Not -BeNullOrEmpty
        $type.BaseType.FullName | Should -BeExactly 'System.Exception'
        @($type.GetProperties() | Where-Object { $_.DeclaringType -eq $type } | ForEach-Object { $_.Name } | Sort-Object) | Should -Be @('Reason', 'ResourceId')
    }
}
