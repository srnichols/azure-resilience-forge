#Requires -Version 7.4

<#
.SYNOPSIS
    Roles as code for the restore providers of the stage-module framework: the plan of the roles, the custom role definitions and the helper that holds a role for the length of one script block.

.DESCRIPTION
    Get-RestoreRolePlan turns the identityRoles of the descriptors of the enabled providers into rows {Lifetime, Kind, Role, Scope, ProviderId[], Reason}, merged and
    sorted. The Lifetime follows the scope: twin-rg is run (the helper grants it for the length of a call) and every other scope is standing (an operator grants it once).
    Owner, Contributor, User Access Administrator, Role Based Access Control Administrator and Security Admin (the five that the core-security group refuses) are refused as module roles, so is a custom role that holds a star or an
    authorization action that is not a read, and a role is always named, never given by an id. Get-RestoreRoleDefinition builds the custom role definitions of the plan.

    Invoke-WithRestoreRole assigns one role at one scope to the principal itself, waits for the assignment to take effect, runs a script block and revokes the assignment
    in finally. It holds no code that removes anything: the grant is a role-assignment cleanup ref that is recorded before the PUT, and the revoke is one call of
    Invoke-RestoreCleanup with that ref, so the proof of ownership, the scope guards and the one removal call of the executor are the ones of every other provider.
    A revoke that fails raises RestoreRoleRevokeError and leaves the ref in Context.Restore.CleanupRefs for the cleanup at the end of the drill.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports, no -Force: a test that mocks az in the scope of ScanEngine.Common, or Invoke-RestoreCleanup in this module, keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'RestoreProvider.psm1')
Import-Module (Join-Path $PSScriptRoot 'RestorePreflight.psm1')

if (-not ('RestoreRoleRevokeError' -as [type])) {
    Add-Type -TypeDefinition @'
public class RestoreRoleRevokeError : System.Exception {
    public string Reason { get; private set; }
    public string ResourceId { get; private set; }
    public RestoreRoleRevokeError(string reason, string resourceId, string message, System.Exception inner) : base(message, inner) {
        Reason = reason;
        ResourceId = resourceId;
    }
}
'@
}

$script:PrivilegedRoleName = [string[]]@('Owner', 'Contributor', 'User Access Administrator', 'Role Based Access Control Administrator', 'Security Admin')
$script:PrivilegedRoleId = [string[]]@('8e3af657-a8ff-443c-a75c-2fe8c4bcb635', 'b24988ac-6180-42a0-ab88-20f7382dd24c', '18d7d88d-d35e-4fb5-a5c3-7773c20a72d9', 'f58310d9-a9f6-439a-9e8d-f62e7b41a168', 'fb1c8493-542b-48eb-b624-b4c8fea62acd')
$script:ScopeName = [string[]]@('twin-rg', 'workspace', 'subscription', 'vault', 'source', 'storage', 'key', 'ledger')
$script:RunScopeName = 'twin-rg'
$script:GuidPattern = '\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z'
$script:SegmentPattern = '\A[A-Za-z0-9._-]{1,90}\z'
$script:ActionPattern = '\A[A-Za-z][A-Za-z0-9]*(\.[A-Za-z][A-Za-z0-9]*)+(/[A-Za-z0-9][A-Za-z0-9._-]*)+\z'
$script:TokenPattern = '\A[a-z0-9][a-z0-9-]{0,63}\z'
$script:AuthorizationNamespace = 'Microsoft.Authorization'
$script:RoleAssignmentKind = 'role-assignment'

function Get-RestoreRoleMember {
    # A member of a dictionary or of an object by name, $null when it has none. An array comes back whole (assign the result to a variable before you read it).
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return , $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-RestoreRoleText {
    # The text of a member when it is a string with something in it, $null otherwise.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    $value = Get-RestoreRoleMember -InputObject $InputObject -Name $Name
    if ($value -is [string] -and -not [string]::IsNullOrWhiteSpace($value)) { return $value }
    $null
}

function ConvertTo-RestoreRoleError {
    # An ErrorRecord, thrown with throw, so that its FullyQualifiedErrorId is exactly the id.
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Message,
        [string]$Target
    )

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), $Id, [System.Management.Automation.ErrorCategory]::InvalidArgument, $Target)
}

function ConvertTo-RestoreRoleRevokeRecord {
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$ResourceId,
        [AllowNull()][System.Exception]$Inner
    )

    $message = "The role assignment could not be revoked ($Reason). Its cleanup ref stays in Context.Restore.CleanupRefs, so the cleanup at the end of the drill retries it."
    $exception = [RestoreRoleRevokeError]::new($Reason, $ResourceId, $message, $Inner)
    [System.Management.Automation.ErrorRecord]::new($exception, 'RestoreRoleRevokeError', [System.Management.Automation.ErrorCategory]::InvalidResult, $ResourceId)
}

function Get-RestoreRoleSafeText {
    # Text that goes into a message: printable ASCII only, 64 characters at most.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $clean = [regex]::Replace($Text, '[^\x20-\x7E]', '?')
    if ($clean.Length -gt 64) { $clean = $clean.Substring(0, 64) }
    $clean
}

function Get-RestoreRoleNameProblem {
    # Codes: role-name (not ASCII words; the az shim cannot pass more), role-id (a GUID: a role is always given by its name, because an id would hide a privileged
    # role from the name check) and privileged-name (compared trimmed and without regard to letter case).
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Name)

    $text = $(if ($null -eq $Name) { '' } else { $Name })
    if ($text.Length -gt 128 -or -not [regex]::IsMatch($text, '\A[A-Za-z0-9._-]+( [A-Za-z0-9._-]+)*\z')) { 'role-name' }
    if ([regex]::IsMatch($text, $script:GuidPattern)) { 'role-id' }
    $trimmed = $text.Trim()
    foreach ($privileged in $script:PrivilegedRoleName) {
        if ([string]::Equals($trimmed, $privileged, [System.StringComparison]::OrdinalIgnoreCase)) {
            'privileged-name'
            break
        }
    }
}

function Get-RestoreRoleActionProblem {
    # Codes of the actions of a custom role, each once: wildcard-action (any star), action-format, privileged-action (an authorization action that is not a read: a role that
    # writes role assignments or role definitions is the role of User Access Administrator under another name).
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyCollection()][string[]]$Action = @())

    $wildcard = $false
    $format = $false
    $privileged = $false
    foreach ($item in @($Action)) {
        $text = $(if ($null -eq $item) { '' } else { [string]$item })
        if ($text.Contains('*')) { $wildcard = $true; continue }
        if (-not [regex]::IsMatch($text, $script:ActionPattern)) { $format = $true; continue }
        $segments = $text.Split('/')
        if ([string]::Equals($segments[0], $script:AuthorizationNamespace, [System.StringComparison]::OrdinalIgnoreCase) -and -not [string]::Equals($segments[$segments.Count - 1], 'read', [System.StringComparison]::OrdinalIgnoreCase)) { $privileged = $true }
    }
    if ($wildcard) { 'wildcard-action' }
    if ($format) { 'action-format' }
    if ($privileged) { 'privileged-action' }
}

function Get-RestoreRoleEntry {
    # The role entries of the enabled providers, checked one by one, in the order of provider id and then of the descriptor. A refusal names the provider and the number
    # of the entry and the codes of the rules that it breaks, never an action or a role name.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Descriptor,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$EnabledProviderId
    )

    $enabled = [System.Collections.Generic.HashSet[string]]::new([string[]]$EnabledProviderId, [System.StringComparer]::Ordinal)
    $scopeNames = [System.Collections.Generic.HashSet[string]]::new($script:ScopeName, [System.StringComparer]::Ordinal)
    $providers = [System.Collections.Generic.List[object]]::new()
    foreach ($candidate in $Descriptor) {
        $providerId = [string](Get-RestoreRoleMember -InputObject $candidate -Name 'id')
        if ($enabled.Contains($providerId)) { $providers.Add([pscustomobject]@{ Id = $providerId; Descriptor = $candidate }) }
    }
    $providers.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal($left.Id, $right.Id) })
    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($provider in $providers) {
        $index = 0
        $roles = Get-RestoreRoleMember -InputObject $provider.Descriptor -Name 'identityRoles'
        foreach ($role in @($roles | Where-Object { $null -ne $_ })) {
            $index++
            $kind = [string](Get-RestoreRoleMember -InputObject $role -Name 'kind')
            $name = [string](Get-RestoreRoleMember -InputObject $role -Name 'name')
            $scopeName = [string](Get-RestoreRoleMember -InputObject $role -Name 'scope')
            $reason = [string](Get-RestoreRoleMember -InputObject $role -Name 'reason')
            $given = Get-RestoreRoleMember -InputObject $role -Name 'actions'
            $actions = [string[]]@(@($given | Where-Object { $null -ne $_ }) | ForEach-Object { [string]$_ })
            $isBuiltin = [string]::Equals($kind, 'builtin', [System.StringComparison]::Ordinal)
            $isCustom = [string]::Equals($kind, 'custom', [System.StringComparison]::Ordinal)
            $problems = [System.Collections.Generic.List[string]]::new()
            if (-not ($isBuiltin -or $isCustom)) { $problems.Add('kind') }
            if (-not $scopeNames.Contains($scopeName)) { $problems.Add('scope-name') }
            foreach ($code in @(Get-RestoreRoleNameProblem -Name $name)) { $problems.Add($code) }
            if ($isBuiltin -and $actions.Count -gt 0) { $problems.Add('actions-on-builtin') }
            if ($isCustom -and $actions.Count -eq 0) { $problems.Add('no-actions') }
            if ($isCustom) { foreach ($code in @(Get-RestoreRoleActionProblem -Action $actions)) { $problems.Add($code) } }
            if ($problems.Count -gt 0) {
                $privileged = $problems.Contains('privileged-name') -or $problems.Contains('privileged-action')
                $safeProvider = Get-RestoreRoleSafeText -Text $provider.Id
                throw (ConvertTo-RestoreRoleError -Id $(if ($privileged) { 'RestoreRolePrivileged' } else { 'RestoreRoleInvalid' }) -Message "Provider '$safeProvider' role entry $index breaks: $($problems -join ', ')." -Target $safeProvider)
            }
            $entries.Add([pscustomobject]@{ ProviderId = $provider.Id; Kind = $kind; Role = $name; ScopeName = $scopeName; Reason = $reason; Action = $actions })
        }
    }
    $builtinName = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $entries) { if ([string]::Equals($entry.Kind, 'builtin', [System.StringComparison]::Ordinal)) { $null = $builtinName.Add($entry.Role) } }
    foreach ($entry in $entries) {
        if ([string]::Equals($entry.Kind, 'custom', [System.StringComparison]::Ordinal) -and $builtinName.Contains($entry.Role)) {
            $safeRole = Get-RestoreRoleSafeText -Text $entry.Role
            throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleInvalid' -Message "Custom role '$safeRole' breaks: kind-conflict (the same name is a built-in role of the plan)." -Target $safeRole)
        }
    }
    $entries.ToArray()
}

function Get-RestoreRolePlan {
    <#
    .SYNOPSIS
        The roles that the enabled restore providers need: rows of Lifetime, Kind, Role, Scope, ProviderId and Reason, in the ordinal order of the lower-case key kind|role|scope.

    .DESCRIPTION
        Deterministic. A provider that is not enabled contributes nothing (an id is matched ordinally), and a descriptor is checked only when it is enabled. The Lifetime follows
        the scope: twin-rg is run and every other scope of the stage-descriptor contract is standing. The same role at the same scope of several providers is one row that lists them (sorted) and joins
        their reasons. A privileged role is refused with the error id RestoreRolePrivileged and any other broken rule with RestoreRoleInvalid.

    .PARAMETER Descriptor
        The restore descriptors; each has an id and identityRoles.

    .PARAMETER EnabledProviderId
        The ids of the providers whose roles are wanted.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Descriptor,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$EnabledProviderId
    )

    $merged = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in @(Get-RestoreRoleEntry -Descriptor $Descriptor -EnabledProviderId $EnabledProviderId)) {
        $key = ('{0}|{1}|{2}' -f $entry.Kind, $entry.Role, $entry.ScopeName).ToLowerInvariant()
        if (-not $merged.ContainsKey($key)) {
            $merged[$key] = [pscustomobject]@{
                Lifetime   = $(if ([string]::Equals($entry.ScopeName, $script:RunScopeName, [System.StringComparison]::Ordinal)) { 'run' } else { 'standing' })
                Kind       = $entry.Kind
                Role       = $entry.Role
                Scope      = $entry.ScopeName
                ProviderId = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
                Reason     = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
            }
        }
        $null = $merged[$key].ProviderId.Add($entry.ProviderId)
        if (-not [string]::IsNullOrWhiteSpace($entry.Reason)) { $null = $merged[$key].Reason.Add($entry.Reason) }
    }
    $keys = [string[]]@($merged.Keys)
    [array]::Sort($keys, [System.StringComparer]::Ordinal)
    foreach ($key in $keys) {
        $row = $merged[$key]
        [pscustomobject]@{ Lifetime = $row.Lifetime; Kind = $row.Kind; Role = $row.Role; Scope = $row.Scope; ProviderId = [string[]]@($row.ProviderId); Reason = ($row.Reason -join '; ') }
    }
}

function Get-RestoreRoleDefinition {
    <#
    .SYNOPSIS
        One custom role definition for each distinct custom role name of the enabled providers: the actions of every provider merged, sorted and unique, assignable at the subscription only.

    .DESCRIPTION
        Returns ordered dictionaries with the members Name, IsCustom, Description, Actions, NotActions, DataActions, NotDataActions and AssignableScopes, sorted by name, in the
        shape that the scripts of the scan roles use. The rules of Get-RestoreRolePlan apply, and a custom role with the name of a built-in role of the plan is refused.

    .PARAMETER SubscriptionId
        The subscription of the twin; the one assignable scope.
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Descriptor,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$EnabledProviderId,
        [Parameter(Mandatory)][string]$SubscriptionId
    )

    if (-not [regex]::IsMatch($SubscriptionId, $script:GuidPattern)) { throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleInvalid' -Message 'The subscription id is not a GUID.') }
    $groups = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @(Get-RestoreRoleEntry -Descriptor $Descriptor -EnabledProviderId $EnabledProviderId)) {
        if (-not [string]::Equals($entry.Kind, 'custom', [System.StringComparison]::Ordinal)) { continue }
        if (-not $groups.ContainsKey($entry.Role)) {
            $groups[$entry.Role] = [pscustomobject]@{
                Name    = $entry.Role
                Seen    = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                Action  = [System.Collections.Generic.List[string]]::new()
                Reasons = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
            }
        }
        $group = $groups[$entry.Role]
        foreach ($action in $entry.Action) { if ($group.Seen.Add($action)) { $group.Action.Add($action) } }
        if (-not [string]::IsNullOrWhiteSpace($entry.Reason)) { $null = $group.Reasons.Add($entry.Reason) }
    }
    $names = [string[]]@($groups.Values | ForEach-Object { $_.Name })
    [array]::Sort($names, [System.StringComparer]::Ordinal)
    foreach ($name in $names) {
        $group = $groups[$name]
        $actions = [string[]]@($group.Action)
        [array]::Sort($actions, [System.StringComparer]::Ordinal)
        $reasonText = $(if ($group.Reasons.Count -gt 0) { ' ' + ($group.Reasons -join '; ') + '.' } else { '' })
        $description = [regex]::Replace("Forge restore role.$reasonText Source: scripts/Grant-ForgeRestoreRbac.ps1.", '[^\x20-\x7E]', '?')
        if ($description.Length -gt 1024) { $description = $description.Substring(0, 1024) }
        [ordered]@{
            Name             = $group.Name
            IsCustom         = $true
            Description      = $description
            Actions          = $actions
            NotActions       = [string[]]@()
            DataActions      = [string[]]@()
            NotDataActions   = [string[]]@()
            AssignableScopes = [string[]]@("/subscriptions/$SubscriptionId")
        }
    }
}

function ConvertFrom-RestoreRoleScope {
    # A scope as its parts, or $null when it is not one: /subscriptions/<guid>[/resourceGroups/<name>[/<segment>...]]. Every segment is ASCII (letters, digits, dot, underscore, hyphen),
    # so no query, ampersand, percent sign, space, line feed or dot-dot passes.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][AllowEmptyString()][string]$Scope)

    if ([string]::IsNullOrEmpty($Scope) -or $Scope.Length -gt 800) { return $null }
    $parts = $Scope.Split('/')
    if ($parts.Count -lt 3 -or $parts[0].Length -ne 0) { return $null }
    for ($index = 1; $index -lt $parts.Count; $index++) {
        if (-not [regex]::IsMatch($parts[$index], $script:SegmentPattern) -or $parts[$index].Trim('.').Length -eq 0) { return $null }
    }
    if (-not [string]::Equals($parts[1], 'subscriptions', [System.StringComparison]::OrdinalIgnoreCase) -or -not [regex]::IsMatch($parts[2], $script:GuidPattern)) { return $null }
    $group = $null
    if ($parts.Count -ge 5) {
        if (-not [string]::Equals($parts[3], 'resourceGroups', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
        $group = $parts[4]
    }
    elseif ($parts.Count -eq 4) { return $null }
    [pscustomobject]@{ Subscription = $parts[2]; ResourceGroup = $group }
}

function Assert-RestoreRoleNotSourceGroup {
    # Assert-NotSourceCellRg of DrPipeline.Common, imported into the scope of this function only, as the executor does.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$TwinRg,
        [Parameter(Mandatory)][string]$SourceCellRg
    )

    Import-Module -Name (Join-Path $PSScriptRoot 'DrPipeline.Common.psm1') -Scope Local -ErrorAction Stop
    Assert-NotSourceCellRg -TwinRg $TwinRg -SourceCellRg $SourceCellRg
}

function Assert-RestoreRoleScope {
    # Refuses, before anything is sent, a scope that the cleanup executor would refuse to revoke in, and a scope that is too broad.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][AllowEmptyString()][string]$Scope,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    $parts = ConvertFrom-RestoreRoleScope -Scope $Scope
    if ($null -eq $parts) { throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleScopeInvalid' -Message 'The scope is not an Azure resource id of the form /subscriptions/<id>/resourceGroups/<name>[/...].') }
    $twinSubscription = Get-RestoreRoleText -InputObject (Get-RestoreRoleMember -InputObject $Context -Name 'Twin') -Name 'SubscriptionId'
    if ($null -eq $twinSubscription) { $twinSubscription = Get-RestoreRoleText -InputObject $Context -Name 'SubscriptionId' }
    if ($null -eq $twinSubscription) { throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleScopeInvalid' -Message 'The context has neither Twin.SubscriptionId nor SubscriptionId, so the scope cannot be placed in the subscription of the twin.') }
    if (-not [string]::Equals($parts.Subscription, $twinSubscription.Trim(), [System.StringComparison]::OrdinalIgnoreCase)) {
        throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleScopeInvalid' -Message 'The scope is outside the subscription of the twin.')
    }
    if ($null -eq $parts.ResourceGroup) { throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleScopeInvalid' -Message 'The scope is the whole subscription, which is too broad: assign at a resource group or below.') }
    $sourceGroup = Get-RestoreRoleText -InputObject $Context -Name 'SourceCellRg'
    if ($null -eq $sourceGroup) { throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleScopeInvalid' -Message 'The context has no SourceCellRg, so the source resource group cannot be protected.') }
    try { Assert-RestoreRoleNotSourceGroup -TwinRg $parts.ResourceGroup -SourceCellRg $sourceGroup }
    catch { throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleScopeInvalid' -Message 'The scope is in the source CELL resource group, where no role is ever assigned.') }
    $protected = Get-RestoreProtectedGroup -Context $Context
    $scopeGroup = $parts.ResourceGroup.Trim().ToLowerInvariant()
    if (@($protected | Where-Object { [string]::Equals($_, $scopeGroup, [System.StringComparison]::Ordinal) }).Count -gt 0) {
        throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleScopeInvalid' -Message 'The scope is in a protected resource group (the group of a vault of a restored ref), where no role is ever assigned.')
    }
    $parts
}

function Resolve-RestoreRoleDefinition {
    # The role definition of a call as {Id, Actions}: a bare GUID, a role definition id, or an object with an Id and, optionally, the Actions that the role holds (what the default probe waits
    # for). A privileged role is refused by its id too, and so is a role definition of another subscription than the scope.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][AllowEmptyString()][object]$RoleDefinition,
        [Parameter(Mandatory)][string]$Subscription
    )

    $id = $null
    $actions = $null
    if ($RoleDefinition -is [string]) { $id = $RoleDefinition }
    elseif ($RoleDefinition -is [System.Collections.IDictionary] -or $RoleDefinition -is [System.Management.Automation.PSCustomObject]) {
        $id = Get-RestoreRoleMember -InputObject $RoleDefinition -Name 'Id'
        $given = Get-RestoreRoleMember -InputObject $RoleDefinition -Name 'Actions'
        if ($null -ne $given) { $actions = [string[]]@(@($given) | ForEach-Object { [string]$_ }) }
    }
    if ($id -isnot [string]) { throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleInvalid' -Message 'The role definition is neither an id nor an object with an Id.') }
    $parts = $id.Split('/')
    $definitionSubscription = $null
    $guid = $null
    $full = $id
    if ([regex]::IsMatch($id, $script:GuidPattern)) {
        $guid = $id
        $full = '/subscriptions/{0}/providers/{1}/roleDefinitions/{2}' -f $Subscription, $script:AuthorizationNamespace, $id
    }
    elseif ($parts.Count -eq 7 -and $parts[0].Length -eq 0 -and [string]::Equals($parts[1], 'subscriptions', [System.StringComparison]::OrdinalIgnoreCase) -and [regex]::IsMatch($parts[2], $script:GuidPattern) -and [string]::Equals($parts[3], 'providers', [System.StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($parts[4], $script:AuthorizationNamespace, [System.StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($parts[5], 'roleDefinitions', [System.StringComparison]::OrdinalIgnoreCase) -and [regex]::IsMatch($parts[6], $script:GuidPattern)) {
        $definitionSubscription = $parts[2]
        $guid = $parts[6]
    }
    elseif ($parts.Count -eq 5 -and $parts[0].Length -eq 0 -and [string]::Equals($parts[1], 'providers', [System.StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($parts[2], $script:AuthorizationNamespace, [System.StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($parts[3], 'roleDefinitions', [System.StringComparison]::OrdinalIgnoreCase) -and [regex]::IsMatch($parts[4], $script:GuidPattern)) {
        $guid = $parts[4]
    }
    else { throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleInvalid' -Message 'The role definition is not a role definition GUID or a role definition id.') }
    foreach ($privileged in $script:PrivilegedRoleId) {
        if ([string]::Equals($guid, $privileged, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw (ConvertTo-RestoreRoleError -Id 'RestoreRolePrivileged' -Message 'The role definition is a privileged role (Owner, Contributor, User Access Administrator, Role Based Access Control Administrator or Security Admin), which no module or provider receives.')
        }
    }
    if ($null -ne $definitionSubscription -and -not [string]::Equals($definitionSubscription, $Subscription, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleInvalid' -Message 'The role definition belongs to another subscription than the scope.')
    }
    if ($null -ne $actions) {
        if ($actions.Count -eq 0 -or @(Get-RestoreRoleActionProblem -Action $actions).Count -gt 0) {
            throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleInvalid' -Message 'The actions of the role definition are not a list of concrete provider operations (no star, no text that is not an action).')
        }
    }
    [pscustomobject]@{ Id = $full; Actions = $actions }
}

function Get-RestoreRoleHandlerValue {
    # The two values that the role-assignment cleanup handler owns: the description that proves a run made an assignment, and the api-version. The handler file is loaded by an
    # absolute path from the folder of this module, into the scope of this function only.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$RunId)

    $path = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' 'stage-modules' 'restore' 'cleanup' 'role-assignment.ps1'))
    . $path
    try { $description = Get-RoleAssignmentDescription -RunId $RunId }
    catch { throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleInvalid' -Message 'The run id cannot be written into the description of a role assignment.') }
    [pscustomobject]@{ Description = $description; ApiVersion = (Get-RoleAssignmentApiVersion) }
}

function Get-RestoreRoleDeadline {
    # The earlier of the deadline of the call and the deadline of the context (read each time: a hook or a step can move it), or $null when there is none.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [AllowNull()][object]$DeadlineUtc
    )

    $deadlines = [System.Collections.Generic.List[datetime]]::new()
    if ($null -ne $DeadlineUtc) { $deadlines.Add(([datetime]$DeadlineUtc).ToUniversalTime()) }
    $contextDeadline = Get-RestoreRoleMember -InputObject $Context -Name 'DeadlineUtc'
    if ($null -ne $contextDeadline) { $deadlines.Add(([datetime]$contextDeadline).ToUniversalTime()) }
    if ($deadlines.Count -eq 0) { return $null }
    ($deadlines | Sort-Object | Select-Object -First 1)
}

function Get-RestoreRoleProbeVerdict {
    # ready, wait or probe-unavailable. A probe of the caller is ready only when it answers the boolean true; one that throws or answers anything else is not yet. The default probe is the
    # role check of the pre-flight: the permissions of the caller at the scope must hold the actions of the role. A permissions read that is refused is no reason to keep waiting.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Scope,
        [AllowNull()][string[]]$Action,
        [AllowNull()][scriptblock]$Probe
    )

    if ($null -ne $Probe) {
        try { $answers = @(& $Probe) }
        catch { return 'wait' }
        if ($answers.Count -eq 1 -and $answers[0] -is [bool] -and $answers[0]) { return 'ready' }
        return 'wait'
    }
    $answer = Test-RestorePreflight -Context $Context -Checks @(@{ Id = 'role'; Scope = $Scope; Action = $Action })
    $check = @($answer.checks)[0]
    if ([string]::Equals([string]$check.state, 'pass', [System.StringComparison]::Ordinal)) { return 'ready' }
    if ([string]::Equals([string]$check.reason, 'probe-unavailable', [System.StringComparison]::Ordinal)) { return 'probe-unavailable' }
    'wait'
}

function Wait-RestoreRoleReady {
    # Asks the probe, sleeps, asks again, until it passes, the budget ends or the deadline passes. The clock is the SleepScript: the time that has passed is the larger of the sleeps that were
    # asked for and the stopwatch, so a clock that does not wait still makes progress, and the last sleep is cut to what is left of the budget.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Scope,
        [AllowNull()][string[]]$Action,
        [AllowNull()][scriptblock]$Probe,
        [Parameter(Mandatory)][int]$Budget,
        [Parameter(Mandatory)][int]$Interval,
        [AllowNull()][object]$DeadlineUtc,
        [Parameter(Mandatory)][scriptblock]$SleepScript
    )

    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    # Doubles on purpose: [math]::Max and [math]::Min of an Int32 and a Double take the Int32 overload, which rounds the stopwatch to whole seconds and overflows for a deadline years away.
    $slept = 0.0
    while ($true) {
        $deadline = Get-RestoreRoleDeadline -Context $Context -DeadlineUtc $DeadlineUtc
        if ($null -ne $deadline -and [datetime]::UtcNow -ge $deadline) { return [pscustomobject]@{ State = 'unavailable'; Reason = 'timeout'; Detail = 'deadline-passed' } }
        $verdict = Get-RestoreRoleProbeVerdict -Context $Context -Scope $Scope -Action $Action -Probe $Probe
        if ([string]::Equals($verdict, 'ready', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ State = 'ready'; Reason = $null; Detail = $null } }
        if ([string]::Equals($verdict, 'probe-unavailable', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ State = 'unavailable'; Reason = 'role'; Detail = 'probe-unavailable' } }
        $elapsed = [math]::Max($slept, $clock.Elapsed.TotalSeconds)
        if ($elapsed -ge $Budget) { return [pscustomobject]@{ State = 'unavailable'; Reason = 'role'; Detail = 'budget-exhausted' } }
        $step = [int][math]::Min($Interval, [math]::Ceiling($Budget - $elapsed))
        if ($null -ne $deadline) { $step = [int][math]::Max(1, [math]::Min([double]$step, [math]::Ceiling(($deadline - [datetime]::UtcNow).TotalSeconds))) }
        & $SleepScript $step
        $slept += $step
    }
}

function Test-RestoreRoleSameRef {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right)

    $leftKind = Get-RestoreRoleMember -InputObject $Left -Name 'kind'
    $rightKind = Get-RestoreRoleMember -InputObject $Right -Name 'kind'
    $leftId = Get-RestoreRoleMember -InputObject $Left -Name 'resourceId'
    $rightId = Get-RestoreRoleMember -InputObject $Right -Name 'resourceId'
    $leftKind -is [string] -and $rightKind -is [string] -and $leftId -is [string] -and $rightId -is [string] -and
    [string]::Equals($leftKind, $rightKind, [System.StringComparison]::Ordinal) -and [string]::Equals($leftId, $rightId, [System.StringComparison]::OrdinalIgnoreCase)
}

function Clear-RestoreRoleRef {
    # Takes the ref of one role assignment out of Context.Restore.CleanupRefs, whether that holds a list or an array.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Ref
    )

    $restore = Get-RestoreRoleMember -InputObject $Context -Name 'Restore'
    $refs = $restore.CleanupRefs
    if ($refs -is [System.Collections.IList] -and -not $refs.IsFixedSize -and -not $refs.IsReadOnly) {
        for ($index = $refs.Count - 1; $index -ge 0; $index--) {
            if (Test-RestoreRoleSameRef -Left $refs[$index] -Right $Ref) { $refs.RemoveAt($index) }
        }
        return
    }
    $kept = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($refs)) { if (-not (Test-RestoreRoleSameRef -Left $item -Right $Ref)) { $kept.Add($item) } }
    $restore.CleanupRefs = $kept.ToArray()
}

function Complete-RestoreRoleRevoke {
    # Reads the answer of the executor for the one ref of the grant: removed or skipped takes the ref out of the context; anything else raises RestoreRoleRevokeError with the closed reason of
    # the executor, keeps the ref, and keeps the error of the script block (when there was one) as the inner exception.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [AllowNull()][object]$Result,
        [AllowNull()][System.Management.Automation.ErrorRecord]$CleanupError,
        [AllowNull()][System.Management.Automation.ErrorRecord]$Failure
    )

    $inner = $(if ($null -ne $Failure) { $Failure.Exception } elseif ($null -ne $CleanupError) { $CleanupError.Exception } else { $null })
    foreach ($bucket in @('removed', 'skipped')) {
        $entries = Get-RestoreRoleMember -InputObject $Result -Name $bucket
        foreach ($entry in @($entries)) {
            if ($null -ne $entry -and (Test-RestoreRoleSameRef -Left $entry -Right $Ref)) {
                Clear-RestoreRoleRef -Context $Context -Ref $Ref
                return
            }
        }
    }
    $reason = 'handler-error'
    $failed = Get-RestoreRoleMember -InputObject $Result -Name 'failed'
    foreach ($entry in @($failed)) {
        if ($null -eq $entry -or -not (Test-RestoreRoleSameRef -Left $entry -Right $Ref)) { continue }
        $given = Get-RestoreRoleMember -InputObject $entry -Name 'reason'
        if ($given -is [string] -and [regex]::IsMatch($given, $script:TokenPattern)) { $reason = $given }
        break
    }
    throw (ConvertTo-RestoreRoleRevokeRecord -Reason $reason -ResourceId ([string]$Ref.resourceId) -Inner $inner)
}

function Invoke-WithRestoreRole {
    <#
    .SYNOPSIS
        Assigns one role at one scope to the principal itself, waits until it works, runs a script block and revokes the assignment in finally.

    .DESCRIPTION
        One call takes one scope; nested calls cover several scopes and revoke the innermost first, also when an inner script block throws. Before anything is sent the call refuses a scope
        that is not a resource id at or below a resource group of the twin's subscription, a scope in the source group or in a protected group, a privileged role (also by its id), a
        principal that is not a GUID and a run id that is not the run id of the context. It builds the description with Get-RoleAssignmentDescription of the role-assignment handler,
        records the role-assignment cleanup ref with Add-RestoreCleanupRef BEFORE the PUT (so a PUT that times out after it made the assignment is still revoked), sends the PUT, asks the
        probe until it passes or the budget ends, runs the script block, and in finally calls Invoke-RestoreCleanup with that one ref. It sends no write of its own besides the PUT of the
        assignment and holds no code that removes anything.

        It returns {State, Reason, Detail, Value}: completed with the output of the script block (nothing is $null, one item is that item, several are an array), or unavailable with the
        reason role (the budget ended, or the permissions cannot be read) or timeout (the deadline passed), in which case the script block did not run. A revoke that fails raises
        RestoreRoleRevokeError (Reason is the closed reason of the executor, ResourceId the assignment) and leaves the ref in Context.Restore.CleanupRefs; the error of the script block,
        when there was one, is its inner exception.

        The PUT and the revoke change real things and the helper has no WhatIf mode, so it refuses to run when $WhatIfPreference is true in a scope that it can see, that is the global preference
        of the session. A -WhatIf switch of the caller sets the preference in the scope of the caller only and a module function does not see it, so this guard does not stop a caller that was
        started with -WhatIf: such a caller must not call this helper in a -WhatIf run.

    .PARAMETER PrincipalId
        The object id (a GUID) of the principal that gets the role: always the principal itself, never a group.

    .PARAMETER Scope
        One scope: /subscriptions/<id>/resourceGroups/<name>[/...] in the subscription of the twin.

    .PARAMETER RoleDefinition
        A role definition GUID or id, or an object with Id and, optionally, Actions (the actions of the role, which the default probe waits for).

    .PARAMETER PropagationBudgetSeconds
        How long to wait for the assignment to work, 1 to 3600, default 900.

    .PARAMETER PollIntervalSeconds
        The time between two probes, 1 to 300, default 15.

    .PARAMETER Probe
        A script block that answers the boolean true when the role works. Required when the role definition names no actions; the default asks the permissions of the caller at the scope.

    .PARAMETER RunId
        The run id; when it is given it must be the run id of the context.

    .PARAMETER DeadlineUtc
        A deadline; the earlier of it and the deadline of the context applies.

    .PARAMETER SleepScript
        The clock: a script block that is called with the seconds to wait. The default sleeps.

    .PARAMETER PrincipalType
        ServicePrincipal (default) or User.

    .PARAMETER Context
        The restore context: RunId, SourceCellRg, Twin.SubscriptionId or SubscriptionId, DeadlineUtc and Restore.CleanupRefs.

    .PARAMETER ScriptBlock
        What to run while the role is held.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$PrincipalId,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Scope,
        [Parameter(Mandatory)][AllowEmptyString()][object]$RoleDefinition,
        [ValidateRange(1, 3600)][int]$PropagationBudgetSeconds = 900,
        [ValidateRange(1, 300)][int]$PollIntervalSeconds = 15,
        [scriptblock]$Probe,
        [string]$RunId,
        [Nullable[datetime]]$DeadlineUtc,
        [scriptblock]$SleepScript,
        [ValidateSet('ServicePrincipal', 'User')][string]$PrincipalType = 'ServicePrincipal',
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][scriptblock]$ScriptBlock
    )

    # The PUT and the revoke change real things and this helper has no WhatIf mode. $WhatIfPreference here is the global preference (a module function does not see the preference of its
    # caller's scope), so a caller that runs under a -WhatIf switch has to keep away from the helper itself: the help says so.
    if ($WhatIfPreference) {
        throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleInvalid' -Message 'Invoke-WithRestoreRole changes real things and has no WhatIf mode, so it refuses to run under a -WhatIf preference.')
    }

    if (-not [regex]::IsMatch($PrincipalId, $script:GuidPattern)) { throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleInvalid' -Message 'The principal id is not a GUID.') }
    $contextRunId = Get-RestoreRoleText -InputObject $Context -Name 'RunId'
    if ($null -eq $contextRunId) { throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleInvalid' -Message 'The context has no RunId, so the assignment cannot say which run made it.') }
    if ($PSBoundParameters.ContainsKey('RunId') -and -not [string]::Equals($RunId, $contextRunId, [System.StringComparison]::Ordinal)) {
        throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleInvalid' -Message 'The run id of the call is not the run id of the context.')
    }
    $handler = Get-RestoreRoleHandlerValue -RunId $contextRunId
    $scopeParts = Assert-RestoreRoleScope -Scope $Scope -Context $Context
    $definition = Resolve-RestoreRoleDefinition -RoleDefinition $RoleDefinition -Subscription $scopeParts.Subscription
    if ($null -eq $Probe -and $null -eq $definition.Actions) {
        throw (ConvertTo-RestoreRoleError -Id 'RestoreRoleInvalid' -Message 'A -Probe is required when the role definition names no actions: the default probe cannot know what to wait for.')
    }
    if ($null -eq $SleepScript) { $SleepScript = { param($Seconds) Start-Sleep -Seconds $Seconds } }

    $deadline = Get-RestoreRoleDeadline -Context $Context -DeadlineUtc $DeadlineUtc
    if ($null -ne $deadline -and [datetime]::UtcNow -ge $deadline) { return [pscustomobject]@{ State = 'unavailable'; Reason = 'timeout'; Detail = 'deadline-passed'; Value = $null } }

    $assignmentId = '{0}/providers/Microsoft.Authorization/roleAssignments/{1}' -f $Scope, [guid]::NewGuid().ToString()
    $body = [ordered]@{ properties = [ordered]@{ roleDefinitionId = $definition.Id; principalId = $PrincipalId; principalType = $PrincipalType; description = $handler.Description } }
    $ref = Add-RestoreCleanupRef -Context $Context -Kind $script:RoleAssignmentKind -ResourceId $assignmentId
    $failure = $null
    try {
        $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $assignmentId, $handler.ApiVersion) -Method PUT -Body $body
        $wait = Wait-RestoreRoleReady -Context $Context -Scope $Scope -Action $definition.Actions -Probe $Probe -Budget $PropagationBudgetSeconds -Interval $PollIntervalSeconds -DeadlineUtc $DeadlineUtc -SleepScript $SleepScript
        if (-not [string]::Equals([string]$wait.State, 'ready', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ State = 'unavailable'; Reason = $wait.Reason; Detail = $wait.Detail; Value = $null } }
        $items = @(& $ScriptBlock)
        $value = switch ($items.Count) { 0 { $null } 1 { $items[0] } default { $items } }
        return [pscustomobject]@{ State = 'completed'; Reason = $null; Detail = $null; Value = $value }
    }
    catch {
        $failure = $_
        throw
    }
    finally {
        $cleanup = $null
        $cleanupError = $null
        try { $cleanup = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $Context -WhatIf:$false }
        catch { $cleanupError = $_ }
        Complete-RestoreRoleRevoke -Context $Context -Ref $ref -Result $cleanup -CleanupError $cleanupError -Failure $failure
    }
}

Export-ModuleMember -Function Get-RestoreRolePlan, Get-RestoreRoleDefinition, Invoke-WithRestoreRole
