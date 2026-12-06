#Requires -Version 7.4

<#
.SYNOPSIS
    The Deployment Stack of the twin: exact names, the plan, the one CLI wrapper, the approval gate, create, the one ownership proof, delete and the teardown check.

.DESCRIPTION
    The twin is a subscription-scope Deployment Stack that owns the twin's resource group (mode create) or sits beside a group that the run adopted (mode adopt). Nothing here
    decides what to delete from a name prefix, a tag or a list: the stack and the group names are derived from the run id (Get-TwinStackName, Get-TwinGroupName), a ref records
    the exact stack name, group id and group mode, and Test-TwinStackOwner is the one proof that Remove-TwinStack, the cleanup handler of the kind twin-stack and the operator script
    Invoke-TwinStackTeardown.ps1 all use, so that they cannot disagree.

    The only function that starts az is Invoke-TwinStackCli. It runs four operations (stack sub create, stack sub delete, deployment sub what-if and version), holds a positive
    list of option names for each (no alias, no abbreviation, no --flag=value form) and refuses the out-of-sync bypass flag in every argument list: the flag is appended by the wrapper
    itself, to a delete only, when the caller sets the switch -BypassStackOutOfSync, which only the operator script does and only with -Confirm. A create, a delete and a what-if must each name the
    subscription that they act in (--subscription and a lower-case GUID): a call without it is refused, so that no call acts in the subscription that the CLI happens to use. Reads go through Invoke-ScanAzRest.
    There is no other DELETE in this module: the delete of a stack is the CLI call that Remove-TwinStack makes.

    Every typed error is thrown as an ErrorRecord whose FullyQualifiedErrorId is the name of its class (TwinStackCliRefused, TwinStackPlanRefused, TwinStackDeployFailed,
    TwinStackCleanupFailed); the exception carries Reason (the coverage reason that the module entrypoint returns), Detail (a token) and Managed (the managed list of a stack, ids
    only). No message repeats a value that the caller passed beyond a shown, cut copy.

    unverified: no stack was read from a live subscription, so every member of a stack answer that no dated quote gives, the provisioning state words, the 404 of a missing stack,
    the outputs member and the poll interval are named constants below and are not measured live yet. Each is marked.

    The module is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force on any import: a mock that a test installed on another module must survive, and a second load would replace a module that the others hold.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ForgeRunTag.psm1')
Import-Module (Join-Path $PSScriptRoot 'RestoreProvider.psm1')

if (-not ('TwinStackError' -as [type])) {
    Add-Type -TypeDefinition @'
public class TwinStackError : System.Exception {
    public string Reason { get; private set; }
    public string Detail { get; private set; }
    public string[] Managed { get; private set; }
    public TwinStackError(string reason, string detail, string[] managed, string message) : base(message) { Reason = reason; Detail = detail; Managed = managed; }
}
public class TwinStackCliRefused : TwinStackError {
    public TwinStackCliRefused(string reason, string detail, string message) : base(reason, detail, new string[0], message) { }
}
public class TwinStackPlanRefused : TwinStackError {
    public TwinStackPlanRefused(string reason, string detail, string message) : base(reason, detail, new string[0], message) { }
}
public class TwinStackDeployFailed : TwinStackError {
    public TwinStackDeployFailed(string reason, string detail, string message) : base(reason, detail, new string[0], message) { }
}
public class TwinStackCleanupFailed : TwinStackError {
    public TwinStackCleanupFailed(string reason, string detail, string[] managed, string message) : base(reason, detail, managed, message) { }
}
'@
}

# ---- constants (each api-version is one constant) ----

# The api-version of the deployment stack calls.
$script:StackApiVersion = '2025-07-01'
# unverified: the api-version of the group read and of the list of the resources of a group (the Learn page of the resource group operations, 2021-04-01).
$script:ResourceGroupApiVersion = '2021-04-01'
# The api-version of the read of the effective permissions of the caller on the subscription.
$script:PermissionsApiVersion = '2022-04-01'
$script:ActionOnUnmanage = 'deleteAll'
# unverified: the status of a read of a stack that does not exist is 404 by the Resource Manager convention; no Learn page says it.
$script:NotFoundStatus = 404
# The text of the stack-out-of-sync error up to its first sentence (Learn, deployment stacks, 2026-06-18). No page gives its code, so a message is all there is to match.
$script:OutOfSyncText = 'might not have an accurate list of managed resources'
# The one place of the bypass flag in this module: the refusal table and the append of a delete under the operator switch both read it. --bse is its alias.
$script:BypassFlag = '--bypass-stack-out-of-sync-error'
$script:BypassAlias = '--bse'
# The refusal table: the flag, its alias and the --flag=value forms, built from the two constants so that the text stands once.
$script:BypassRefusal = '^(' + [regex]::Escape($script:BypassFlag) + '|' + [regex]::Escape($script:BypassAlias) + ')($|=)'
# The permission actions of the approval gate (Contributor carries the first two, Stack Owner carries the three).
$script:ActionWrite = 'Microsoft.Resources/deploymentStacks/write'
$script:ActionDelete = 'Microsoft.Resources/deploymentStacks/delete'
$script:ActionManageDenySetting = 'Microsoft.Resources/deploymentStacks/manageDenySetting/action'
# The role that no identity receives: an approval that names it is refused.
$script:ForbiddenRole = 'Azure Deployment Stack Owner'
# unverified: how long a poll waits between two reads of a stack, in seconds.
$script:DefaultPollSeconds = 15.0
# The deadline of a call whose context has none.
$script:DefaultBudgetSeconds = 3600
# Learn, deployment stacks: az stack needs the Azure CLI 2.61.0 or later, and a scope holds up to 800 stacks; the pre-flight stops at 90 percent of that.
$script:MinimumCliVersion = [version]'2.61.0'
$script:StackLimit = 800
$script:StackQuotaPercent = 90
# The two files that Stage 1 v2 writes beside the twin plan, read by property name.
$script:PlanFileName = 'twin-builder.plan.json'
$script:ParametersFileName = 'twin-builder.parameters.json'
# The root of the repository (this file lies four folders below it): the base of the stack template path. A test points it at a folder of its own through the module scope and puts it back.
$script:RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' '..' '..' '..'))
# unverified: the member of a stack that holds the outputs of the deployment, and its shape { type, value } of an ARM deployment output.
$script:OutputsMember = 'outputs'
# unverified: the provisioning states that end a create or a delete (the Learn table lists the words; it does not say which end a wait).
$script:TerminalGood = 'succeeded'
$script:TerminalBad = @('failed', 'canceled')

$script:RunIdPattern = '^[a-z0-9][a-z0-9-]{0,39}\z'
$script:StackNamePrefix = 'stack-forge-twin-'
$script:GroupNamePrefix = 'rg-forge-dt-16c-'
# A copy of $RejectList and $AllowedPrefixes of Invoke-TtlCleanup.ps1 (a parity test reads both with the parser). An entry is an exact name or a prefix that ends in one *.
$script:ProtectedGroupEntry = [string[]]@('rg-forge-7D-dev-001-dev', 'rg-forge-cell-*', 'rg-forge-hub-*', 'rg-forge-platform-*', 'rg-forge-connectivity-*', 'rg-forge-identity-*', 'rg-forge-management-*', 'rg-forge-security-*')
$script:AllowedGroupPrefix = [string[]]@('rg-forge-vtwin-', 'rg-forge-dt-')

$script:DenyModes = [System.Collections.Generic.HashSet[string]]::new([string[]]@('none', 'denyDelete', 'denyWriteAndDelete'), [System.StringComparer]::Ordinal)
$script:MaxExcludedPrincipals = 5
$script:MaxExcludedActions = 200
$script:CliUnsafe = '[&%^|<>()"\r\n]'
$script:Invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:InvariantIgnoreCase = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase

# The positive grammar of the wrapper: for each operation the words that start the call and, for each option, how many values follow (0, 1 or -1 for one or more).
# --subscription is required for a create, a delete and a what-if (a call names the subscription that it acts in), and its value is checked in Assert-TwinCliArgument.
# unverified: --subscription of az deployment sub what-if. The help of az stack sub create and az stack sub delete lists it; the help of the what-if has not been read.
$script:CliGrammar = @{
    create  = @{
        Prefix   = [string[]]@('stack', 'sub', 'create')
        Required = [string[]]@('--name', '--subscription', '--location', '--template-file', '--action-on-unmanage', '--deny-settings-mode')
        Option   = @{ '--name' = 1; '--subscription' = 1; '--location' = 1; '--template-file' = 1; '--parameters' = 1; '--action-on-unmanage' = 1; '--deny-settings-mode' = 1; '--deny-settings-excluded-principals' = -1; '--deny-settings-excluded-actions' = -1; '--tags' = -1; '--yes' = 0; '--no-wait' = 0 }
    }
    delete  = @{
        Prefix   = [string[]]@('stack', 'sub', 'delete')
        Required = [string[]]@('--name', '--subscription', '--action-on-unmanage')
        Option   = @{ '--name' = 1; '--subscription' = 1; '--action-on-unmanage' = 1; '--yes' = 0 }
    }
    whatif  = @{
        Prefix   = [string[]]@('deployment', 'sub', 'what-if')
        Required = [string[]]@('--subscription', '--location', '--template-file')
        Option   = @{ '--subscription' = 1; '--location' = 1; '--template-file' = 1; '--parameters' = 1; '--no-pretty-print' = 0; '--only-show-errors' = 0 }
    }
    version = @{
        Prefix   = [string[]]@('version')
        Required = [string[]]@()
        Option   = @{}
    }
}

# ---- small helpers (private) ----

function Test-TwinEqual {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right, [switch]$IgnoreCase)

    if ($Left -isnot [string] -or $Right -isnot [string]) { return $false }
    $mode = $(if ($IgnoreCase) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal })
    [string]::Equals($Left, $Right, $mode)
}

function Get-TwinShownText {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $shown = [regex]::Replace($Text, '[^\x20-\x7E]', '?')
    if ($shown.Length -gt 100) { $shown = $shown.Substring(0, 100) + '...' }
    $shown
}

function New-TwinStackErrorRecord {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][System.Exception]$Exception)

    [System.Management.Automation.ErrorRecord]::new($Exception, $Exception.GetType().Name, [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function Get-TwinMember {
    # A member of a dictionary or of an object by name, as it is stored ($null when it has none). A list stays a list: the caller gets the value itself.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject -or $InputObject -is [string]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) { if ([string]::Equals([string]$key, $Name, [System.StringComparison]::Ordinal)) { return , $InputObject[$key] } }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-TwinTagValue {
    # The value of a tag by name, the name compared without regard to letter case as Azure does; $null when the tag is absent or when two names differ only by case.
    [CmdletBinding()]
    param([AllowNull()][object]$Tags, [Parameter(Mandatory)][string]$Name)

    $found = [System.Collections.Generic.List[object]]::new()
    if ($Tags -is [System.Collections.IDictionary]) {
        foreach ($key in $Tags.Keys) { if ([string]::Equals([string]$key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { $found.Add($Tags[$key]) } }
    }
    elseif ($null -ne $Tags -and $Tags -isnot [string]) {
        foreach ($property in $Tags.PSObject.Properties) { if ([string]::Equals($property.Name, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { $found.Add($property.Value) } }
    }
    if ($found.Count -ne 1) { return $null }
    , $found[0]
}

function Assert-TwinRunId {
    [CmdletBinding()]
    param([AllowNull()][object]$RunId)

    if ($RunId -isnot [string] -or $RunId -cnotmatch $script:RunIdPattern) {
        throw (New-TwinStackErrorRecord -Exception ([TwinStackPlanRefused]::new('customer-config', 'run-id', 'The run id is not 1 to 40 lower-case letters, digits and dashes that start with a letter or a digit.')))
    }
}

function ConvertFrom-TwinResourceId {
    # The parts of an ARM id: Scope subscription, group or resource; SubscriptionId; ResourceGroup (null for a subscription and for a resource at subscription scope). $null for anything else.
    [CmdletBinding()]
    param([AllowNull()][object]$ResourceId)

    if ($ResourceId -isnot [string] -or $ResourceId.Length -eq 0) { return $null }
    $match = [regex]::Match($ResourceId, '^/subscriptions/([A-Za-z0-9-]{1,64})(?:/resourceGroups/([A-Za-z0-9_().-]{1,90}))?(?:/providers/([A-Za-z][A-Za-z0-9]*(?:\.[A-Za-z][A-Za-z0-9]*)+)((?:/[A-Za-z0-9._~()-]+)+))?\z', $script:InvariantIgnoreCase)
    if (-not $match.Success) { return $null }
    $group = $(if ($match.Groups[2].Success) { $match.Groups[2].Value } else { $null })
    if ($null -ne $group -and ($group -ceq '.' -or $group -ceq '..' -or $group.EndsWith('.', [System.StringComparison]::Ordinal))) { return $null }
    if ($match.Groups[4].Success) {
        foreach ($segment in $match.Groups[4].Value.Split('/')) { if ($segment -ceq '.' -or $segment -ceq '..') { return $null } }
    }
    $scope = $(if ($match.Groups[3].Success) { 'resource' } elseif ($null -ne $group) { 'group' } else { 'subscription' })
    [pscustomobject]@{ Scope = $scope; SubscriptionId = $match.Groups[1].Value; ResourceGroup = $group }
}

function Test-TwinGuid {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    $Value -is [string] -and [regex]::IsMatch($Value, '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z', $script:InvariantIgnoreCase)
}

function Get-TwinSubscriptionArgument {
    # The two arguments that pin a stack or what-if call to a subscription: --subscription and the id in lower case, the one spelling that the wrapper takes (Azure compares ids without regard to letter case, and a ref may spell its subscription in capitals).
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$SubscriptionId)

    if (-not (Test-TwinGuid -Value $SubscriptionId)) { throw [System.ArgumentException]::new('The subscription id is a GUID.', 'SubscriptionId') }
    , [string[]]@('--subscription', $SubscriptionId.ToLowerInvariant())
}

# ---- names, groups and the protected list ----

function Get-TwinStackName {
    <#
    .SYNOPSIS
        The exact name of the twin stack of a run: stack-forge-twin-<RunId>, or stack-forge-twin-src-<RunId> for the disposable source group of a live check.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$RunId,
        [ValidateSet('twin', 'source', IgnoreCase = $false)][string]$Role = 'twin'
    )

    Assert-TwinRunId -RunId $RunId
    if (Test-TwinEqual -Left $Role -Right 'source') { return ($script:StackNamePrefix + 'src-' + $RunId) }
    if (Test-TwinEqual -Left $Role -Right 'twin') { return ($script:StackNamePrefix + $RunId) }
    throw [System.ArgumentException]::new('The role is twin or source.', 'Role')
}

function Get-TwinGroupName {
    <#
    .SYNOPSIS
        The exact name of the twin group of a run: rg-forge-dt-16c-<RunId>, or rg-forge-dt-16c-src-<RunId> for the disposable source.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$RunId,
        [ValidateSet('twin', 'source', IgnoreCase = $false)][string]$Role = 'twin'
    )

    Assert-TwinRunId -RunId $RunId
    if (Test-TwinEqual -Left $Role -Right 'source') { return ($script:GroupNamePrefix + 'src-' + $RunId) }
    if (Test-TwinEqual -Left $Role -Right 'twin') { return ($script:GroupNamePrefix + $RunId) }
    throw [System.ArgumentException]::new('The role is twin or source.', 'Role')
}

function Get-TwinProtectedGroup {
    <#
    .SYNOPSIS
        The protected resource groups: the entries of the reject list of Invoke-TtlCleanup.ps1, each an exact name or a prefix that ends in one *.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    , [string[]]@($script:ProtectedGroupEntry)
}

function Test-TwinProtectedGroup {
    <#
    .SYNOPSIS
        Whether a group name matches an entry of the protected list, as Get-RejectListMatch of Invoke-TtlCleanup.ps1 matches: ordinal, ignoring case, an exact name or a prefix that ends in one *.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Name, [string[]]$Extra = @())

    if ([string]::IsNullOrEmpty($Name)) { return $false }
    foreach ($entry in (@($script:ProtectedGroupEntry) + @($Extra))) {
        if ($entry.EndsWith('*', [System.StringComparison]::Ordinal)) {
            if ($Name.StartsWith($entry.Substring(0, $entry.Length - 1), [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        }
        elseif ([string]::Equals($Name, $entry, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    $false
}

function Get-TwinAllowedGroupPrefix {
    <#
    .SYNOPSIS
        The prefixes that a twin group may start with: the entries of $AllowedPrefixes of Invoke-TtlCleanup.ps1 (a parity test reads both with the parser).
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    , [string[]]@($script:AllowedGroupPrefix)
}

function Test-TwinGroupPrefix {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Name)

    if ([string]::IsNullOrEmpty($Name)) { return $false }
    foreach ($prefix in $script:AllowedGroupPrefix) { if ($Name.Length -gt $prefix.Length -and $Name.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $true } }
    $false
}

function Test-TwinGroupAdoptable {
    <#
    .SYNOPSIS
        Whether the twin may use a group: create (an absent group that has an exact derived name), adopt (a group that carries this run's drillId), or a conflict with a reason.

    .DESCRIPTION
        GroupState is {exists, tags, resources[{id, tags}]} as Get-TwinGroupState returns it. Returns {Mode, Reason}: Mode is create or adopt, or $null with Reason one of
        source-group, group-name, prefix, no-run-tag, other-run. A group that is absent must carry the exact name of Get-TwinGroupName (either role); a group that exists must have an
        allowed prefix, must not be the source group, must carry this run's drillId (ordinal) and must hold no resource of another run.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$GroupState,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$RunId,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Group,
        [string]$SourceCellRg
    )

    Assert-TwinRunId -RunId $RunId
    $conflict = { param([string]$Reason) [pscustomobject]@{ Mode = $null; Reason = $Reason } }
    if (-not [string]::IsNullOrWhiteSpace($SourceCellRg) -and (Test-TwinEqual -Left $Group -Right $SourceCellRg.Trim() -IgnoreCase)) { return (& $conflict 'source-group') }
    $exists = Get-TwinMember -InputObject $GroupState -Name 'exists'
    if ($exists -isnot [bool]) { return (& $conflict 'group-name') }
    if (-not $exists) {
        $derived = @((Get-TwinGroupName -RunId $RunId -Role twin), (Get-TwinGroupName -RunId $RunId -Role source))
        foreach ($name in $derived) { if (Test-TwinEqual -Left $Group -Right $name) { return [pscustomobject]@{ Mode = 'create'; Reason = $null } } }
        return (& $conflict 'group-name')
    }
    if (-not (Test-TwinGroupPrefix -Name $Group) -or (Test-TwinProtectedGroup -Name $Group)) { return (& $conflict 'prefix') }
    $tags = Get-TwinMember -InputObject $GroupState -Name 'tags'
    $own = Get-TwinTagValue -Tags $tags -Name 'drillId'
    if ($own -isnot [string] -or $own.Length -eq 0) { return (& $conflict 'no-run-tag') }
    if (-not (Test-TwinEqual -Left $own -Right $RunId)) { return (& $conflict 'other-run') }
    $groupResources = Get-TwinMember -InputObject $GroupState -Name 'resources'
    foreach ($resource in $groupResources) {
        if ($null -eq $resource) { continue }
        $other = Get-TwinTagValue -Tags (Get-TwinMember -InputObject $resource -Name 'tags') -Name 'drillId'
        if ($null -ne $other -and -not (Test-TwinEqual -Left $other -Right $RunId)) { return (& $conflict 'other-run') }
    }
    [pscustomobject]@{ Mode = 'adopt'; Reason = $null }
}

# ---- the approval gate ----

function Test-TwinActionAllowed {
    # Whether an action is allowed by some permission entry: it matches an entry's actions (a * matches any run of characters, the slash included) and none of its notActions.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object[]]$Permission, [Parameter(Mandatory)][string]$Action)

    $isMatch = {
        param([object]$Patterns, [string]$Candidate)
        foreach ($pattern in @($Patterns)) {
            if ($pattern -isnot [string] -or $pattern.Length -eq 0) { continue }
            $expression = '^' + ((($pattern -split '\*') | ForEach-Object { [regex]::Escape($_) }) -join '.*') + '\z'
            if ([regex]::IsMatch($Candidate, $expression, $script:InvariantIgnoreCase)) { return $true }
        }
        $false
    }
    foreach ($entry in @($Permission)) {
        if ($null -eq $entry) { continue }
        $allow = Get-TwinMember -InputObject $entry -Name 'actions'
        $deny = Get-TwinMember -InputObject $entry -Name 'notActions'
        if ((& $isMatch $allow $Action) -and -not (& $isMatch $deny $Action)) { return $true }
    }
    $false
}

function Test-TwinStackApproval {
    <#
    .SYNOPSIS
        The gate that fails closed before any deployment: the approval record that names the identity, the scope and the roles or actions, and the effective actions of the caller.

    .DESCRIPTION
        Pure. Returns {Ok, Reason, Detail, Missing[]}. Reason is role when the gate refuses. Detail is stack-permission-not-approved when the record stackApproval of the options is absent or
        incomplete (it needs principalId, scope, denyMode, excludedPrincipals and roles or actions), when its scope is not the lower-case subscription of the context (ordinal), when its denyMode or
        its exclusion lists differ from the options, when denyWriteAndDelete has no explicit excluded principal, or when its roles name Azure Deployment Stack Owner (no identity receives
        it); and missing-action (Missing lists the action names, never a value) when the effective actions lack Microsoft.Resources/deploymentStacks/write or delete or, unless denyMode is
        none, deploymentStacks/manageDenySetting/action. -RecordOnly checks the record alone (the first row of the pre-flight, before any read).

    .PARAMETER EffectivePermission
        The entries {actions[], notActions[]} that an ARM permissions read at the subscription returned.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Options,
        [Parameter(Mandatory)][AllowNull()][object]$Context,
        [AllowNull()][AllowEmptyCollection()][object[]]$EffectivePermission = @(),
        [switch]$RecordOnly
    )

    $refuse = { param([string]$Detail, [string[]]$Missing = @()) [pscustomobject]@{ Ok = $false; Reason = 'role'; Detail = $Detail; Missing = [string[]]@($Missing) } }
    $denyMode = Get-TwinMember -InputObject $Options -Name 'denyMode'
    if ($null -eq $denyMode) { $denyMode = 'none' }
    if ($denyMode -isnot [string] -or -not $script:DenyModes.Contains($denyMode)) { return (& $refuse 'stack-permission-not-approved') }
    $approval = Get-TwinMember -InputObject $Options -Name 'stackApproval'
    if ($null -eq $approval -or $approval -is [string] -or $approval -is [System.ValueType] -or $approval -is [System.Collections.IList]) { return (& $refuse 'stack-permission-not-approved') }

    $principal = Get-TwinMember -InputObject $approval -Name 'principalId'
    $scope = Get-TwinMember -InputObject $approval -Name 'scope'
    $approvedMode = Get-TwinMember -InputObject $approval -Name 'denyMode'
    $approvedPrincipal = Get-TwinMember -InputObject $approval -Name 'excludedPrincipals'
    $role = Get-TwinMember -InputObject $approval -Name 'roles'
    $action = Get-TwinMember -InputObject $approval -Name 'actions'
    $roleName = @($role | Where-Object { $_ -is [string] -and $_.Length -gt 0 })
    $actionName = @($action | Where-Object { $_ -is [string] -and $_.Length -gt 0 })
    if (-not (Test-TwinGuid -Value $principal) -or $scope -isnot [string] -or $approvedMode -isnot [string] -or $null -eq $approvedPrincipal -or ($roleName.Count + $actionName.Count) -eq 0) { return (& $refuse 'stack-permission-not-approved') }
    $subscription = Get-TwinMember -InputObject $Context -Name 'SubscriptionId'
    if (-not (Test-TwinEqual -Left $scope -Right $subscription)) { return (& $refuse 'stack-permission-not-approved') }
    if (-not (Test-TwinEqual -Left $approvedMode -Right $denyMode)) { return (& $refuse 'stack-permission-not-approved') }

    $listOf = { param([object]$Value) $items = @($Value | Where-Object { $null -ne $_ }); [string[]]@($items | ForEach-Object { [string]$_ } | Sort-Object -Unique -CaseSensitive) }
    $optionPrincipal = @(& $listOf (Get-TwinMember -InputObject $Options -Name 'excludedPrincipals'))
    $recordPrincipal = @(& $listOf $approvedPrincipal)
    if (-not (Test-TwinEqual -Left ($optionPrincipal -join "`n") -Right ($recordPrincipal -join "`n"))) { return (& $refuse 'stack-permission-not-approved') }
    $recordAction = Get-TwinMember -InputObject $approval -Name 'excludedActions'
    if ($null -ne $recordAction -and -not (Test-TwinEqual -Left (@(& $listOf (Get-TwinMember -InputObject $Options -Name 'excludedActions')) -join "`n") -Right (@(& $listOf $recordAction) -join "`n"))) { return (& $refuse 'stack-permission-not-approved') }
    if ((Test-TwinEqual -Left $denyMode -Right 'denyWriteAndDelete') -and $optionPrincipal.Count -eq 0) { return (& $refuse 'stack-permission-not-approved') }
    foreach ($name in $roleName) { if (Test-TwinEqual -Left $name -Right $script:ForbiddenRole -IgnoreCase) { return (& $refuse 'stack-permission-not-approved') } }
    if ($RecordOnly) { return [pscustomobject]@{ Ok = $true; Reason = $null; Detail = $null; Missing = [string[]]@() } }

    $required = [System.Collections.Generic.List[string]]::new()
    $required.Add($script:ActionWrite)
    $required.Add($script:ActionDelete)
    if (-not (Test-TwinEqual -Left $denyMode -Right 'none')) { $required.Add($script:ActionManageDenySetting) }
    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $required) { if (-not (Test-TwinActionAllowed -Permission $EffectivePermission -Action $name)) { $missing.Add($name) } }
    if ($missing.Count -gt 0) { return (& $refuse 'missing-action' $missing.ToArray()) }
    [pscustomobject]@{ Ok = $true; Reason = $null; Detail = $null; Missing = [string[]]@() }
}

# ---- the plan and the one CLI wrapper ----

function ConvertTo-TwinRunTag {
    <#
    .SYNOPSIS
        The four run tags of a group tag set, as text: drillId, forge-drill-id, forge-ttl-minutes and forge-expires-utc (a date that ConvertFrom-Json turned into a [datetime] is written back as yyyy-MM-ddTHH:mm:ssZ).

    .DESCRIPTION
        Never composes a tag: it takes the keys by name from what Get-ForgeRunTag wrote and refuses a set that lacks one or holds a value that is not text or a date.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][AllowNull()][object]$Tag)

    $result = @{}
    foreach ($name in @('drillId', 'forge-drill-id', 'forge-ttl-minutes', 'forge-expires-utc')) {
        $value = ConvertTo-TwinTagText -Value (Get-TwinMember -InputObject $Tag -Name $name)
        if ($null -eq $value) {
            throw (New-TwinStackErrorRecord -Exception ([TwinStackPlanRefused]::new('customer-config', 'tags', 'The group tag set lacks one of the four run tags or holds one that is not text.')))
        }
        $result[$name] = $value
    }
    $result
}

function ConvertTo-TwinTagText {
    # A tag value as text: a text stays, a date that ConvertFrom-Json made of an ISO text is written back as yyyy-MM-ddTHH:mm:ssZ (UTC), anything else (and an empty text) is $null.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) }
    if ($Value -is [string] -and $Value.Length -gt 0) { return $Value }
    $null
}

function Test-TwinStackTag {
    <#
    .SYNOPSIS
        Whether a stack that was read carries the four run tags with the values that the plan gave it: {Ok, Missing[]} (the names of the tags that are absent or differ, never a value).

    .DESCRIPTION
        The names are compared without regard to letter case (as Azure does) and the values ordinally; a date that ConvertFrom-Json made of forge-expires-utc is written back as text first. A stack that was
        created without them could not be proven as the run's by Test-TwinStackOwner, so New-TwinStack treats the absence as a failed deploy.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Stack,
        [Parameter(Mandatory)][AllowNull()][object]$Tag
    )

    $expected = ConvertTo-TwinRunTag -Tag $Tag
    $actual = Get-TwinMember -InputObject $Stack -Name 'tags'
    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @($expected.Keys | Sort-Object -CaseSensitive)) {
        $value = ConvertTo-TwinTagText -Value (Get-TwinTagValue -Tags $actual -Name $name)
        if (-not (Test-TwinEqual -Left $value -Right $expected[$name])) { $missing.Add($name) }
    }
    [pscustomobject]@{ Ok = ($missing.Count -eq 0); Missing = [string[]]$missing.ToArray() }
}

function Get-TwinPathSegment {
    # The segments of a path after the dots are resolved lexically (a .. removes the segment before it), so that a path cannot hide a segment behind one.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Path)

    $stack = [System.Collections.Generic.List[string]]::new()
    foreach ($segment in ($Path -split '[\\/]')) {
        if ($segment.Length -eq 0 -or $segment -ceq '.') { continue }
        if ($segment -ceq '..') { if ($stack.Count -gt 0) { $stack.RemoveAt($stack.Count - 1) }; continue }
        $stack.Add($segment)
    }
    , [string[]]$stack.ToArray()
}

function Assert-TwinPath {
    [CmdletBinding()]
    param([AllowNull()][object]$Path, [Parameter(Mandatory)][string]$Name, [switch]$Template)

    if ($Path -isnot [string] -or [string]::IsNullOrWhiteSpace($Path) -or [regex]::IsMatch($Path, $script:CliUnsafe)) {
        throw (New-TwinStackErrorRecord -Exception ([TwinStackPlanRefused]::new('customer-config', $Name, "The $Name is not a path that az can take safely.")))
    }
    if ($Template) {
        # Get-TwinPathSegment keeps its list whole with a unary comma, so it is read by a plain assignment and never wrapped in @().
        $segments = Get-TwinPathSegment -Path $Path
        foreach ($segment in $segments) {
            if ([string]::Equals($segment, 'derived', [System.StringComparison]::OrdinalIgnoreCase)) {
                throw (New-TwinStackErrorRecord -Exception ([TwinStackPlanRefused]::new('review-required', 'derived-template', 'A template that lies under a folder named derived is an ARM export that nobody reviewed, and a stack is never created from it.')))
            }
        }
    }
}

function Get-TwinStackTemplatePath {
    <#
    .SYNOPSIS
        The stack template of the twin: src/bicep/foundation/twin-builder/main.bicep of the repository. There is no templateFile option.

    .DESCRIPTION
        A file that does not exist is the typed TwinStackPlanRefused (Reason customer-config, Detail template-missing); a path with a segment named derived is refused as New-TwinStackPlan refuses it.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$RepoRoot = $script:RepoRoot)

    $path = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($RepoRoot, 'src', 'bicep', 'foundation', 'twin-builder', 'main.bicep'))
    Assert-TwinPath -Path $path -Name 'template' -Template
    if (-not [System.IO.File]::Exists($path)) {
        throw (New-TwinStackErrorRecord -Exception ([TwinStackPlanRefused]::new('customer-config', 'template-missing', 'The twin stack template src/bicep/foundation/twin-builder/main.bicep does not exist.')))
    }
    $path
}

function New-TwinStackPlan {
    <#
    .SYNOPSIS
        The argument arrays of the stack create and of its what-if, over plain values (never a twin plan object). Pure: nothing is read, written or started.

    .DESCRIPTION
        Returns {Operation, Arguments[], WhatIfArguments[], StackName, GroupName, GroupMode, DenyMode, RunId}. The stack carries the four run tags that Get-ForgeRunTag wrote (without a role and a lab),
        passed in -Tag and never composed here. The default deny mode is none (an unattended Stage 1 v2 needs no deny-setting permission); denyDelete is emitted only when asked for;
        denyWriteAndDelete needs one to five explicit excluded principals; at most 200 excluded actions. The out-of-sync bypass flag is never emitted. A template that lies under a folder named
        derived is refused with the reason review-required, before anything else is built. A refusal is the typed TwinStackPlanRefused (Reason customer-config unless it says otherwise).
        The arrays name no subscription: New-TwinStack adds --subscription and the id of the context to the what-if and to the create.

    .PARAMETER GroupMode
        create (the stack owns the group named Get-TwinGroupName) or adopt (an existing group that carries this run's tag, with an allowed prefix).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds two argument arrays in memory and changes nothing.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$RunId,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$GroupName,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$GroupMode,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Region,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$TemplateFile,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$ParametersFile,
        [Parameter(Mandatory)][AllowNull()][object]$Tag,
        [AllowNull()][AllowEmptyString()][string]$DenyMode = 'none',
        [AllowNull()][AllowEmptyCollection()][string[]]$ExcludedPrincipal = @(),
        [AllowNull()][AllowEmptyCollection()][string[]]$ExcludedAction = @(),
        [ValidateSet('twin', 'source', IgnoreCase = $false)][string]$Role = 'twin'
    )

    $refuse = { param([string]$Detail, [string]$Message) throw (New-TwinStackErrorRecord -Exception ([TwinStackPlanRefused]::new('customer-config', $Detail, $Message))) }
    Assert-TwinPath -Path $TemplateFile -Name 'template' -Template
    Assert-TwinRunId -RunId $RunId
    $stackName = Get-TwinStackName -RunId $RunId -Role $Role
    if (-not ((Test-TwinEqual -Left $GroupMode -Right 'create') -or (Test-TwinEqual -Left $GroupMode -Right 'adopt'))) { & $refuse 'group-mode' 'The group mode is create or adopt.' }
    if (Test-TwinEqual -Left $GroupMode -Right 'create') {
        if (-not (Test-TwinEqual -Left $GroupName -Right (Get-TwinGroupName -RunId $RunId -Role $Role))) { & $refuse 'group-name' 'In mode create the group has the exact name that Get-TwinGroupName derives from the run id.' }
    }
    elseif ([string]::IsNullOrEmpty($GroupName) -or $GroupName -cnotmatch '^[A-Za-z0-9_().-]{1,90}\z' -or -not (Test-TwinGroupPrefix -Name $GroupName) -or (Test-TwinProtectedGroup -Name $GroupName)) {
        & $refuse 'group-name' 'In mode adopt the group has an allowed prefix and is not a protected group.'
    }
    if ([string]::IsNullOrEmpty($Region) -or $Region -cnotmatch '^[a-z][a-z0-9]{2,29}\z') { & $refuse 'region' 'The region is 3 to 30 lower-case letters and digits.' }
    Assert-TwinPath -Path $ParametersFile -Name 'parameters file'

    $tags = ConvertTo-TwinRunTag -Tag $Tag
    $keyCount = @($(if ($Tag -is [System.Collections.IDictionary]) { $Tag.Keys } else { $Tag.PSObject.Properties.Name })).Count
    if ($keyCount -ne 4 -or -not (Test-ForgeRunTag -RunTag $tags -RunId $RunId)) { & $refuse 'tags' 'The stack carries exactly the four run tags of one run, and no other tag.' }

    if ($null -eq $DenyMode -or $DenyMode.Length -eq 0) { $DenyMode = 'none' }
    if (-not $script:DenyModes.Contains($DenyMode)) { & $refuse 'deny-mode' 'The deny mode is none, denyDelete or denyWriteAndDelete.' }
    $principals = [string[]]@($ExcludedPrincipal | Where-Object { $null -ne $_ })
    $actions = [string[]]@($ExcludedAction | Where-Object { $null -ne $_ })
    if ($principals.Count -gt $script:MaxExcludedPrincipals) { & $refuse 'deny-principals' 'At most 5 principals can be excluded from the deny settings.' }
    if ($actions.Count -gt $script:MaxExcludedActions) { & $refuse 'deny-actions' 'At most 200 actions can be excluded from the deny settings.' }
    foreach ($principal in $principals) { if (-not (Test-TwinGuid -Value $principal)) { & $refuse 'deny-principals' 'An excluded principal is the object id (a GUID) of the principal.' } }
    foreach ($action in $actions) { if ($action -cnotmatch '^[A-Za-z0-9./*_-]{1,256}\z') { & $refuse 'deny-actions' 'An excluded action is an Azure action name.' } }
    if ((Test-TwinEqual -Left $DenyMode -Right 'denyWriteAndDelete') -and $principals.Count -eq 0) { & $refuse 'deny-needs-principals' 'denyWriteAndDelete needs one to five explicit excluded principals; they are never inferred.' }

    $arguments = [System.Collections.Generic.List[string]]::new()
    $arguments.AddRange([string[]]@('stack', 'sub', 'create', '--name', $stackName, '--location', $Region, '--template-file', $TemplateFile, '--parameters', ('@' + $ParametersFile), '--action-on-unmanage', $script:ActionOnUnmanage, '--deny-settings-mode', $DenyMode))
    if ($principals.Count -gt 0) { $arguments.Add('--deny-settings-excluded-principals'); $arguments.AddRange($principals) }
    if ($actions.Count -gt 0) { $arguments.Add('--deny-settings-excluded-actions'); $arguments.AddRange($actions) }
    $arguments.Add('--tags')
    foreach ($name in @($tags.Keys | Sort-Object -CaseSensitive)) { $arguments.Add(('{0}={1}' -f $name, $tags[$name])) }
    $arguments.AddRange([string[]]@('--yes', '--no-wait'))
    $whatIf = [string[]]@('deployment', 'sub', 'what-if', '--location', $Region, '--template-file', $TemplateFile, '--parameters', ('@' + $ParametersFile), '--no-pretty-print', '--only-show-errors')
    [pscustomobject]@{
        Operation       = 'create'
        Arguments       = $arguments.ToArray()
        WhatIfArguments = $whatIf
        StackName       = $stackName
        GroupName       = $GroupName
        GroupMode       = $GroupMode
        DenyMode        = $DenyMode
        RunId           = $RunId
        Tag             = $tags
    }
}

function Test-TwinStackOutOfSyncText {
    <#
    .SYNOPSIS
        Whether a text is the stack-out-of-sync error: it holds the first sentence of the documented message. A message is all there is to match (no page gives a code).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    -not [string]::IsNullOrEmpty($Text) -and $Text.IndexOf($script:OutOfSyncText, [System.StringComparison]::Ordinal) -ge 0
}

function Assert-TwinCliArgument {
    # Checks an argument list against the grammar of its operation; throws TwinStackCliRefused with a reason token and never a value.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Operation, [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Argument)

    $refuse = { param([string]$Reason) throw (New-TwinStackErrorRecord -Exception ([TwinStackCliRefused]::new('cli-refused', $Reason, "The call is refused ($Reason); the wrapper runs only the documented forms of four operations."))) }
    $grammar = $script:CliGrammar[$Operation]
    foreach ($token in $Argument) {
        if ($null -eq $token -or $token.Length -eq 0 -or [regex]::IsMatch($token, $script:CliUnsafe)) { & $refuse 'argument' }
        if ([regex]::IsMatch($token, $script:BypassRefusal, $script:InvariantIgnoreCase)) { & $refuse 'bypass' }
    }
    $prefix = $grammar.Prefix
    if ($Argument.Count -lt $prefix.Count) { & $refuse 'operation' }
    for ($index = 0; $index -lt $prefix.Count; $index++) { if (-not [string]::Equals($Argument[$index], $prefix[$index], [System.StringComparison]::Ordinal)) { & $refuse 'operation' } }

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $index = $prefix.Count
    while ($index -lt $Argument.Count) {
        $token = $Argument[$index]
        if (-not $token.StartsWith('-', [System.StringComparison]::Ordinal)) { & $refuse 'value' }
        $arity = $null
        foreach ($name in $grammar.Option.Keys) { if ([string]::Equals($name, $token, [System.StringComparison]::Ordinal)) { $arity = $grammar.Option[$name] } }
        if ($null -eq $arity) { & $refuse 'option' }
        if (-not $seen.Add($token)) { & $refuse 'option-twice' }
        $index++
        $values = [System.Collections.Generic.List[string]]::new()
        while ($index -lt $Argument.Count -and -not $Argument[$index].StartsWith('-', [System.StringComparison]::Ordinal)) { $values.Add($Argument[$index]); $index++ }
        if (($arity -eq 0 -and $values.Count -ne 0) -or ($arity -eq 1 -and $values.Count -ne 1) -or ($arity -eq -1 -and $values.Count -eq 0)) { & $refuse 'option-value' }
        if ($token -ceq '--action-on-unmanage' -and -not [string]::Equals($values[0], $script:ActionOnUnmanage, [System.StringComparison]::Ordinal)) { & $refuse 'action-on-unmanage' }
        if ($token -ceq '--deny-settings-mode' -and -not $script:DenyModes.Contains($values[0])) { & $refuse 'deny-mode' }
        if ($token -ceq '--tags') { foreach ($item in $values) { if ($item -cnotmatch '^[A-Za-z0-9._-]{1,128}=[^=]{1,256}\z') { & $refuse 'tag' } } }
        if ($token -ceq '--subscription' -and -not (Test-TwinGuid -Value $values[0])) { & $refuse 'subscription' }
        if ($token -ceq '--subscription' -and -not [string]::Equals($values[0], $values[0].ToLowerInvariant(), [System.StringComparison]::Ordinal)) { & $refuse 'subscription' }
    }
    foreach ($required in $grammar.Required) { if (-not $seen.Contains($required)) { & $refuse 'missing-option' } }
}

function Invoke-TwinStackCli {
    <#
    .SYNOPSIS
        The only function that starts az: stack sub create, stack sub delete, deployment sub what-if and version, in their documented forms only.

    .DESCRIPTION
        Returns {ExitCode, Output}; Output is redacted by ConvertTo-ScanRedactedMessage (masked and cut at 300 characters), is for a person and is never parsed for structure (the out-of-sync
        error is recognised by a sentence of its message, Test-TwinStackOutOfSyncText). Anything else is refused with the typed TwinStackCliRefused before az starts: another operation (group delete,
        resource delete, role assignment), an option that is not in the list of its operation (an alias, an abbreviation, the --flag=value form), a value that holds a character that the Windows az.cmd
        shim damages, an action-on-unmanage other than deleteAll, a create, a delete or a what-if that does not name its subscription (--subscription, a lower-case GUID) and the out-of-sync bypass flag in any argument list. -BypassStackOutOfSync appends the flag to a delete and is refused for every other
        operation; only the operator script sets it and only behind -Confirm. A parameter file is passed as @<path> and is never read or logged here.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('create', 'delete', 'whatif', 'version', IgnoreCase = $false)][string]$Operation,
        [Parameter(Mandatory)][AllowEmptyCollection()][AllowEmptyString()][string[]]$Arguments,
        [switch]$BypassStackOutOfSync
    )

    # ValidateSet compares with the culture, so the operation is looked up again, ordinally.
    $known = $null
    foreach ($name in $script:CliGrammar.Keys) { if ([string]::Equals($name, $Operation, [System.StringComparison]::Ordinal)) { $known = $name } }
    if ($null -eq $known) { throw (New-TwinStackErrorRecord -Exception ([TwinStackCliRefused]::new('cli-refused', 'operation', 'The operation is not one of the four that the wrapper runs.'))) }
    if ($BypassStackOutOfSync -and -not [string]::Equals($known, 'delete', [System.StringComparison]::Ordinal)) {
        throw (New-TwinStackErrorRecord -Exception ([TwinStackCliRefused]::new('cli-refused', 'bypass', 'The out-of-sync switch belongs to a delete alone.')))
    }
    Assert-TwinCliArgument -Operation $known -Argument @($Arguments)
    $call = [System.Collections.Generic.List[string]]::new()
    $call.AddRange([string[]]@($Arguments))
    if ($BypassStackOutOfSync) { $call.Add($script:BypassFlag) }
    $callArguments = $call.ToArray()
    $PSNativeCommandUseErrorActionPreference = $false
    $output = @(& az @callArguments 2>&1)
    $exitVariable = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    $exit = $(if ($null -ne $exitVariable -and $null -ne $exitVariable.Value) { [int]$exitVariable.Value } else { 0 })
    $text = (@($output | ForEach-Object { "$_" }) -join "`n").Trim()
    [pscustomobject]@{ ExitCode = $exit; Output = (ConvertTo-ScanRedactedMessage -Text $text) }
}

# ---- reads (through Invoke-ScanAzRest) ----

function New-TwinStackWait {
    <#
    .SYNOPSIS
        The clock of a poll: the seconds between two reads, a sleeper and a reader of the UTC time. A test passes a zero interval and a clock of its own.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([double]$PollSeconds = $script:DefaultPollSeconds, [scriptblock]$Sleep, [scriptblock]$UtcNow)

    if ([double]::IsNaN($PollSeconds) -or [double]::IsInfinity($PollSeconds) -or $PollSeconds -lt 0) { throw [System.ArgumentException]::new('The poll interval is a finite number of seconds, zero or more.', 'PollSeconds') }
    if ($null -eq $Sleep) { $Sleep = { param([double]$Seconds) Start-Sleep -Milliseconds ([int][math]::Ceiling($Seconds * 1000.0)) } }
    if ($null -eq $UtcNow) { $UtcNow = { [datetime]::UtcNow } }
    [pscustomobject]@{ PollSeconds = $PollSeconds; Sleep = $Sleep; UtcNow = $UtcNow }
}

function Get-TwinDeadline {
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][pscustomobject]$Wait)

    $value = Get-TwinMember -InputObject $Context -Name 'DeadlineUtc'
    if ($value -is [datetime]) { return $value.ToUniversalTime() }
    (& $Wait.UtcNow).ToUniversalTime().AddSeconds($script:DefaultBudgetSeconds)
}

function Test-TwinFailureStatus {
    # Whether an error record is the typed ScanAzRestFailed with this HTTP status.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord, [Parameter(Mandatory)][int]$Status)

    if (-not [string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) { return $false }
    $code = Get-TwinMember -InputObject $ErrorRecord.Exception -Name 'StatusCode'
    $code -is [int] -and $code -eq $Status
}

function Read-TwinStack {
    <#
    .SYNOPSIS
        Reads a stack by its exact name (one GET through Invoke-ScanAzRest): {State, Stack, StatusCode}, State present, absent (404) or unreadable (any other failure, or an empty answer).

    .DESCRIPTION
        Never lists and never searches: the name is checked (1 to 90 of A-Z a-z 0-9 . _ -) and put in the path as it is. A passed deadline raises ScanDeadlineExceeded unchanged.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$StackName
    )

    if (-not (Test-TwinGuid -Value $SubscriptionId)) { throw [System.ArgumentException]::new('The subscription id is a GUID.', 'SubscriptionId') }
    if ($StackName -cnotmatch '^[A-Za-z0-9._-]{1,90}\z' -or $StackName -ceq '.' -or $StackName -ceq '..') { throw [System.ArgumentException]::new('The stack name is 1 to 90 of A-Z a-z 0-9 . _ -.', 'StackName') }
    $uri = '/subscriptions/{0}/providers/Microsoft.Resources/deploymentStacks/{1}?api-version={2}' -f $SubscriptionId, $StackName, $script:StackApiVersion
    try { $row = Invoke-ScanAzRest -Context $Context -Uri $uri }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { throw }
        if (Test-TwinFailureStatus -ErrorRecord $_ -Status $script:NotFoundStatus) { return [pscustomobject]@{ State = 'absent'; Stack = $null; StatusCode = $script:NotFoundStatus } }
        $status = Get-TwinMember -InputObject $_.Exception -Name 'StatusCode'
        return [pscustomobject]@{ State = 'unreadable'; Stack = $null; StatusCode = $(if ($status -is [int]) { $status } else { $null }) }
    }
    if ($null -eq $row -or $row -is [string] -or $row -is [System.ValueType]) { return [pscustomobject]@{ State = 'unreadable'; Stack = $null; StatusCode = $null } }
    [pscustomobject]@{ State = 'present'; Stack = $row; StatusCode = 200 }
}

function Get-TwinStackProvisioningState {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Stack)

    $properties = Get-TwinMember -InputObject $Stack -Name 'properties'
    $state = Get-TwinMember -InputObject $properties -Name 'provisioningState'
    if ($state -is [string]) { return $state.ToLowerInvariant() }
    ''
}

function Get-TwinStackManagedId {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$Stack)

    $properties = Get-TwinMember -InputObject $Stack -Name 'properties'
    $resources = Get-TwinMember -InputObject $properties -Name 'resources'
    $ids = [System.Collections.Generic.List[string]]::new()
    if ($resources -is [System.Collections.IList]) {
        foreach ($entry in $resources) { $id = Get-TwinMember -InputObject $entry -Name 'id'; if ($id -is [string]) { $ids.Add($id) } }
    }
    , [string[]]$ids.ToArray()
}

function Get-TwinStackOutput {
    <#
    .SYNOPSIS
        The outputs of a stack as a hashtable of name to value (unverified: the member properties.outputs of the answer, each output { type, value }); empty when the stack has none.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()][object]$Stack)

    $result = @{}
    $properties = Get-TwinMember -InputObject $Stack -Name 'properties'
    $outputs = Get-TwinMember -InputObject $properties -Name $script:OutputsMember
    if ($null -eq $outputs -or $outputs -is [string]) { return $result }
    $names = $(if ($outputs -is [System.Collections.IDictionary]) { @($outputs.Keys | ForEach-Object { [string]$_ }) } else { @($outputs.PSObject.Properties | ForEach-Object { $_.Name }) })
    foreach ($name in $names) {
        $value = Get-TwinMember -InputObject (Get-TwinMember -InputObject $outputs -Name $name) -Name 'value'
        if ($value -is [string]) { $result[$name] = $value }
    }
    $result
}

function Get-TwinGroupState {
    <#
    .SYNOPSIS
        The state of a resource group as Test-TwinGroupAdoptable reads it: {exists, name, tags, resources[{id, tags}]} from a GET of the group and, when it exists, of its resources.

    .DESCRIPTION
        A 404 is exists false. Any other failure raises the typed TwinStackDeployFailed (Reason deploy-failed, Detail group-unreadable), because a group whose state is unknown is not used.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$Group
    )

    if (-not (Test-TwinGuid -Value $SubscriptionId)) { throw [System.ArgumentException]::new('The subscription id is a GUID.', 'SubscriptionId') }
    if ($Group -cnotmatch '^[A-Za-z0-9_().-]{1,90}\z' -or $Group -ceq '.' -or $Group -ceq '..') { throw [System.ArgumentException]::new('The group name is 1 to 90 of A-Z a-z 0-9 _ ( ) . -.', 'Group') }
    $base = '/subscriptions/{0}/resourcegroups/{1}' -f $SubscriptionId, $Group
    $unreadable = { throw (New-TwinStackErrorRecord -Exception ([TwinStackDeployFailed]::new('deploy-failed', 'group-unreadable', 'The state of the twin group could not be read.'))) }
    try { $row = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $base, $script:ResourceGroupApiVersion) }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { throw }
        if (Test-TwinFailureStatus -ErrorRecord $_ -Status $script:NotFoundStatus) { return [pscustomobject]@{ exists = $false; name = $Group; tags = @{}; resources = @() } }
        & $unreadable
    }
    if ($null -eq $row -or $row -is [string] -or $row -is [System.ValueType]) { & $unreadable }
    $resources = [System.Collections.Generic.List[object]]::new()
    try { $list = Invoke-ScanAzRest -Context $Context -Uri ('{0}/resources?api-version={1}' -f $base, $script:ResourceGroupApiVersion) }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { throw }
        & $unreadable
    }
    $items = Get-TwinMember -InputObject $list -Name 'value'
    if ($items -is [System.Collections.IList]) { foreach ($item in $items) { $resources.Add([pscustomobject]@{ id = [string](Get-TwinMember -InputObject $item -Name 'id'); tags = (Get-TwinMember -InputObject $item -Name 'tags') }) } }
    [pscustomobject]@{ exists = $true; name = $Group; tags = (Get-TwinMember -InputObject $row -Name 'tags'); resources = $resources.ToArray() }
}

function Get-TwinEffectivePermission {
    <#
    .SYNOPSIS
        The effective permissions of the caller at the subscription (one GET of the permissions read): {State ok|unreadable, Permission[{actions, notActions}]}.

    .DESCRIPTION
        State is unreadable for any failure of the read and for an answer that has no value list; a passed deadline raises ScanDeadlineExceeded unchanged. The pre-flight turns unreadable into unavailable(role)
        with the detail probe-unavailable, and Test-TwinStackApproval matches the required actions against the entries.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId
    )

    if (-not (Test-TwinGuid -Value $SubscriptionId)) { throw [System.ArgumentException]::new('The subscription id is a GUID.', 'SubscriptionId') }
    $unreadable = [pscustomobject]@{ State = 'unreadable'; Permission = @() }
    try { $answer = Invoke-ScanAzRest -Context $Context -Uri ('/subscriptions/{0}/providers/Microsoft.Authorization/permissions?api-version={1}' -f $SubscriptionId, $script:PermissionsApiVersion) }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { throw }
        return $unreadable
    }
    $items = Get-TwinMember -InputObject $answer -Name 'value'
    if ($items -isnot [System.Collections.IList]) { return $unreadable }
    $permission = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $items) {
        if ($null -eq $item) { continue }
        # Get-TwinMember keeps a list whole with a unary comma, so each list is read by a plain assignment and never wrapped in @().
        $allowed = Get-TwinMember -InputObject $item -Name 'actions'
        $denied = Get-TwinMember -InputObject $item -Name 'notActions'
        $permission.Add([pscustomobject]@{
                actions    = [string[]]@($allowed | Where-Object { $_ -is [string] })
                notActions = [string[]]@($denied | Where-Object { $_ -is [string] })
            })
    }
    [pscustomobject]@{ State = 'ok'; Permission = $permission.ToArray() }
}

function Get-TwinStackCount {
    <#
    .SYNOPSIS
        The quota pre-flight: how many stacks exist at the subscription (one GET of the list) against 90 percent of the limit of 800: {State, Count, Threshold, Ok, Detail}.

    .DESCRIPTION
        Ok is true only when the whole list was read and Count is below Threshold. State is ok, incomplete (the answer has a next link, which Invoke-ScanAzRest cannot follow: it refuses the & of a link) or
        unreadable; Detail is stack-quota (Count is at or above Threshold, whatever the state), count-incomplete or count-unreadable, otherwise $null. Fails closed: a count that was not read is not within
        the quota. unverified: the page size of the list answer (no list answer with items was read).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId
    )

    if (-not (Test-TwinGuid -Value $SubscriptionId)) { throw [System.ArgumentException]::new('The subscription id is a GUID.', 'SubscriptionId') }
    $threshold = [int][math]::Floor($script:StackLimit * $script:StackQuotaPercent / 100.0)
    $unread = [pscustomobject]@{ State = 'unreadable'; Count = 0; Threshold = $threshold; Ok = $false; Detail = 'count-unreadable' }
    try { $answer = Invoke-ScanAzRest -Context $Context -Uri ('/subscriptions/{0}/providers/Microsoft.Resources/deploymentStacks?api-version={1}' -f $SubscriptionId, $script:StackApiVersion) }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { throw }
        return $unread
    }
    $items = Get-TwinMember -InputObject $answer -Name 'value'
    if ($items -isnot [System.Collections.IList]) { return $unread }
    $count = @($items).Count
    $next = Get-TwinMember -InputObject $answer -Name 'nextLink'
    $incomplete = ($next -is [string] -and $next.Length -gt 0)
    $detail = $null
    if ($count -ge $threshold) { $detail = 'stack-quota' }
    elseif ($incomplete) { $detail = 'count-incomplete' }
    [pscustomobject]@{ State = $(if ($incomplete) { 'incomplete' } else { 'ok' }); Count = $count; Threshold = $threshold; Ok = ($null -eq $detail); Detail = $detail }
}

function Test-TwinCliVersion {
    <#
    .SYNOPSIS
        Whether the installed Azure CLI has az stack (2.61.0 or later): runs the version operation of the wrapper and reads the azure-cli member of its answer: {Ok, Version, Detail}.

    .DESCRIPTION
        Detail is cli-failed (a non-zero exit), cli-unparsed (no azure-cli version in the answer) or cli-too-old. The wrapper redacts and cuts its output at 300 characters; azure-cli is the first member of the
        answer, so the cut does not reach it.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $result = { param([bool]$Ok, [object]$Version, [string]$Detail) [pscustomobject]@{ Ok = $Ok; Version = $Version; Detail = $Detail } }
    $call = Invoke-TwinStackCli -Operation version -Arguments ([string[]]@('version'))
    if ($call.ExitCode -ne 0) { return (& $result $false $null 'cli-failed') }
    $found = [regex]::Match([string]$call.Output, '"azure-cli"\s*:\s*"([0-9]{1,4})\.([0-9]{1,4})\.([0-9]{1,4})', $script:Invariant)
    if (-not $found.Success) { return (& $result $false $null 'cli-unparsed') }
    $version = [version]::new([int]$found.Groups[1].Value, [int]$found.Groups[2].Value, [int]$found.Groups[3].Value)
    if ($version -lt $script:MinimumCliVersion) { return (& $result $false $version 'cli-too-old') }
    & $result $true $version $null
}

function Read-TwinBuilderPlan {
    <#
    .SYNOPSIS
        Reads what the twin builder wrote under <ArtifactsDir>/stage-modules/deploy/ by property name: {GroupName, GroupMode, Region, Tag, ParametersFile}.

    .DESCRIPTION
        twin-builder.plan.json supplies group.name, group.mode, group.region and tags (the group tag set, of which the stack takes the four run tags by key), and twin-builder.parameters.json must exist: its path
        is returned and its content is never read or logged. unverified: the member names are the ones that the twin builder writes; TwinStage.psm1 reads the real artifacts through them. A missing file is the typed
        TwinStackPlanRefused (Reason customer-config, Detail plan-missing); a plan that is not JSON, not an object or without one of the four members is plan-invalid.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$ArtifactsDir)

    $refuse = { param([string]$Detail, [string]$Message) throw (New-TwinStackErrorRecord -Exception ([TwinStackPlanRefused]::new('customer-config', $Detail, $Message))) }
    if ([string]::IsNullOrWhiteSpace($ArtifactsDir)) { & $refuse 'plan-missing' 'The context has no artifacts folder, so there is no twin plan to read.' }
    $folder = [System.IO.Path]::Combine($ArtifactsDir, 'stage-modules', 'deploy')
    $planPath = [System.IO.Path]::Combine($folder, $script:PlanFileName)
    $parametersPath = [System.IO.Path]::Combine($folder, $script:ParametersFileName)
    if (-not [System.IO.File]::Exists($planPath) -or -not [System.IO.File]::Exists($parametersPath)) { & $refuse 'plan-missing' 'The twin plan or its parameters file is missing under stage-modules/deploy of the artifacts folder.' }
    try { $plan = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($planPath)) }
    catch { & $refuse 'plan-invalid' 'The twin plan is not JSON.' }
    $group = Get-TwinMember -InputObject $plan -Name 'group'
    $text = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @('name', 'mode', 'region')) {
        $value = Get-TwinMember -InputObject $group -Name $name
        if ($value -isnot [string] -or $value.Length -eq 0) { & $refuse 'plan-invalid' "The twin plan has no text for group.$name." }
        $text.Add($value)
    }
    $tags = Get-TwinMember -InputObject $plan -Name 'tags'
    if ($null -eq $tags -or $tags -is [string] -or $tags -is [System.ValueType] -or $tags -is [System.Collections.IList]) { & $refuse 'plan-invalid' 'The twin plan has no tags object.' }
    [pscustomobject]@{ GroupName = $text[0]; GroupMode = $text[1]; Region = $text[2]; Tag = $tags; ParametersFile = $parametersPath }
}

# ---- the one ownership proof ----

function New-TwinOwnerResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][bool]$Proven, [AllowNull()][string]$Reason, [AllowNull()][AllowEmptyCollection()][string[]]$Managed = @())

    [pscustomobject]@{ Proven = $Proven; Reason = $Reason; Managed = [string[]]@($Managed) }
}

function Test-TwinStackOwner {
    <#
    .SYNOPSIS
        The one proof that a stack is the one this run created: exact names derived from the run id, the run tag, the managed list and the group mode. Never a prefix, a tag search or a list.

    .DESCRIPTION
        Pure, over a stack that was read by its exact name. Expected is {StackName, GroupId, GroupMode, RunId}, the tuple that the ref recorded. Returns {Proven, Reason, Managed[]}; Reason is a token
        and Managed the ids of the managed list (for a person). It proves only when all of these hold, checked in this order: Expected is complete and its stack name is one of the two names that
        Get-TwinStackName derives from RunId; the stack was read; its name equals Expected.StackName (ordinal); its tag drillId equals Expected.RunId (ordinal, the name of the tag without regard to
        case); it has a managed list; no managed group and not the expected group is the source group (-SourceCellRg) or a protected group; in mode create it manages exactly one group, which is
        Expected.GroupId and has the derived name of the group of that role; in mode adopt it manages no group at all, so that a delete can never remove the adopted group, and the adopted group
        has an allowed prefix; every other managed resource lies inside Expected.GroupId, so an extra group or a resource at subscription scope fails closed.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Stack,
        [Parameter(Mandatory)][AllowNull()][object]$Expected,
        [string]$SourceCellRg,
        [string[]]$ProtectedGroup = @()
    )

    $stackName = Get-TwinMember -InputObject $Expected -Name 'StackName'
    $groupId = Get-TwinMember -InputObject $Expected -Name 'GroupId'
    $groupMode = Get-TwinMember -InputObject $Expected -Name 'GroupMode'
    $runId = Get-TwinMember -InputObject $Expected -Name 'RunId'
    $expectedGroup = ConvertFrom-TwinResourceId -ResourceId $groupId
    $modeOk = (Test-TwinEqual -Left $groupMode -Right 'create') -or (Test-TwinEqual -Left $groupMode -Right 'adopt')
    if ($stackName -isnot [string] -or $runId -isnot [string] -or $runId -cnotmatch $script:RunIdPattern -or -not $modeOk -or $null -eq $expectedGroup -or $expectedGroup.Scope -cne 'group') {
        return (New-TwinOwnerResult -Proven $false -Reason 'expected-invalid')
    }
    $role = $null
    if (Test-TwinEqual -Left $stackName -Right (Get-TwinStackName -RunId $runId -Role twin)) { $role = 'twin' }
    elseif (Test-TwinEqual -Left $stackName -Right (Get-TwinStackName -RunId $runId -Role source)) { $role = 'source' }
    if ($null -eq $role) { return (New-TwinOwnerResult -Proven $false -Reason 'name-not-derived') }
    if ($null -eq $Stack -or $Stack -is [string] -or $Stack -is [System.ValueType]) { return (New-TwinOwnerResult -Proven $false -Reason 'unreadable') }
    $name = Get-TwinMember -InputObject $Stack -Name 'name'
    if (-not (Test-TwinEqual -Left $name -Right $stackName)) { return (New-TwinOwnerResult -Proven $false -Reason 'name-mismatch') }
    $tag = Get-TwinTagValue -Tags (Get-TwinMember -InputObject $Stack -Name 'tags') -Name 'drillId'
    if ($null -eq $tag) { return (New-TwinOwnerResult -Proven $false -Reason 'no-run-tag') }
    if (-not (Test-TwinEqual -Left $tag -Right $runId)) { return (New-TwinOwnerResult -Proven $false -Reason 'run-tag-mismatch') }
    $properties = Get-TwinMember -InputObject $Stack -Name 'properties'
    $resources = Get-TwinMember -InputObject $properties -Name 'resources'
    if ($resources -isnot [System.Collections.IList]) { return (New-TwinOwnerResult -Proven $false -Reason 'no-managed-list') }
    $managed = [System.Collections.Generic.List[string]]::new()
    $groups = [System.Collections.Generic.List[object]]::new()
    $inside = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $resources) {
        $id = Get-TwinMember -InputObject $entry -Name 'id'
        $parts = ConvertFrom-TwinResourceId -ResourceId $id
        if ($null -eq $parts -or $parts.Scope -ceq 'subscription') { return (New-TwinOwnerResult -Proven $false -Reason 'managed-id-unreadable' -Managed $managed.ToArray()) }
        $managed.Add([string]$id)
        if ($parts.Scope -ceq 'group') { $groups.Add($parts) } else { $inside.Add($parts) }
    }
    $managedIds = $managed.ToArray()
    $source = $(if ([string]::IsNullOrWhiteSpace($SourceCellRg)) { $null } else { $SourceCellRg.Trim() })
    $deny = { param([string]$Group) ($null -ne $source -and (Test-TwinEqual -Left $Group -Right $source -IgnoreCase)) }
    foreach ($candidate in (@($groups | ForEach-Object { $_.ResourceGroup }) + @($expectedGroup.ResourceGroup))) {
        if (& $deny $candidate) { return (New-TwinOwnerResult -Proven $false -Reason 'source-group' -Managed $managedIds) }
        if (Test-TwinProtectedGroup -Name $candidate -Extra $ProtectedGroup) { return (New-TwinOwnerResult -Proven $false -Reason 'protected-group' -Managed $managedIds) }
    }
    if (Test-TwinEqual -Left $groupMode -Right 'create') {
        if ($groups.Count -eq 0) { return (New-TwinOwnerResult -Proven $false -Reason 'group-not-managed' -Managed $managedIds) }
        if ($groups.Count -gt 1) { return (New-TwinOwnerResult -Proven $false -Reason 'extra-group' -Managed $managedIds) }
        $only = $groups[0]
        if (-not (Test-TwinEqual -Left $only.ResourceGroup -Right $expectedGroup.ResourceGroup -IgnoreCase) -or -not (Test-TwinEqual -Left $only.SubscriptionId -Right $expectedGroup.SubscriptionId -IgnoreCase)) { return (New-TwinOwnerResult -Proven $false -Reason 'group-mismatch' -Managed $managedIds) }
        if (-not (Test-TwinEqual -Left $only.ResourceGroup -Right (Get-TwinGroupName -RunId $runId -Role $role) -IgnoreCase)) { return (New-TwinOwnerResult -Proven $false -Reason 'group-name' -Managed $managedIds) }
    }
    else {
        if ($groups.Count -gt 0) { return (New-TwinOwnerResult -Proven $false -Reason 'adopt-manages-group' -Managed $managedIds) }
        if (-not (Test-TwinGroupPrefix -Name $expectedGroup.ResourceGroup)) { return (New-TwinOwnerResult -Proven $false -Reason 'group-prefix' -Managed $managedIds) }
    }
    foreach ($part in $inside) {
        if ($null -eq $part.ResourceGroup -or -not (Test-TwinEqual -Left $part.ResourceGroup -Right $expectedGroup.ResourceGroup -IgnoreCase) -or -not (Test-TwinEqual -Left $part.SubscriptionId -Right $expectedGroup.SubscriptionId -IgnoreCase)) {
            return (New-TwinOwnerResult -Proven $false -Reason 'outside-group' -Managed $managedIds)
        }
    }
    New-TwinOwnerResult -Proven $true -Reason $null -Managed $managedIds
}

# ---- polling, delete and the teardown check ----

function Wait-TwinStackState {
    # Reads the stack every PollSeconds until Test returns a verdict (a string) or the deadline passes; returns {Verdict, Stack, Read}. A passed deadline gives the verdict timeout.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$StackName,
        [Parameter(Mandatory)][pscustomobject]$Wait,
        [Parameter(Mandatory)][scriptblock]$Judge
    )

    $deadline = Get-TwinDeadline -Context $Context -Wait $Wait
    while ($true) {
        try {
            $read = Read-TwinStack -Context $Context -SubscriptionId $SubscriptionId -StackName $StackName
            $verdict = & $Judge $read
            if ($null -ne $verdict) { return [pscustomobject]@{ Verdict = [string]$verdict; Stack = $read.Stack; Read = $read } }
        }
        catch {
            if (-not [string]::Equals($_.FullyQualifiedErrorId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { throw }
            return [pscustomobject]@{ Verdict = 'timeout'; Stack = $null; Read = $null }
        }
        $remaining = ($deadline - (& $Wait.UtcNow).ToUniversalTime()).TotalSeconds
        if ($remaining -le 0) { return [pscustomobject]@{ Verdict = 'timeout'; Stack = $null; Read = $null } }
        & $Wait.Sleep ([math]::Min([double]$Wait.PollSeconds, [double]$remaining))
    }
}

function Remove-TwinStack {
    <#
    .SYNOPSIS
        Deletes a stack that Test-TwinStackOwner proves, synchronously, and reads it by its exact name until it is gone.

    .DESCRIPTION
        Reads the stack by Expected.StackName and applies the proof immediately before the delete. It is refused before it reads or starts anything (cleanup-failed, Detail subscription-mismatch) unless Context.SubscriptionId names the
        subscription of Expected.GroupId, compared without regard to letter case; a context that names none is refused too. Returns {state, reason}: removed (deleted) once a read answers 404, skipped (not-found) when the
        stack is already gone. The call is stack sub delete --name <stack> --subscription <the subscription of the proof, in lower case> --action-on-unmanage deleteAll --yes (the CLI has no --no-wait for it); the call has no bound of its own, and the poll
        afterwards ends at Context.DeadlineUtc. An unproven stack, an unreadable stack, an out-of-sync error (never retried with the bypass: -BypassStackOutOfSync is the operator's switch and
        appends the flag), a failed delete and a stack still there at the deadline raise the typed TwinStackCleanupFailed (Reason cleanup-failed, Detail a token, Managed the managed list).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The decision belongs to the caller: the executor asks ShouldProcess before it calls a handler, and the operator script asks it before it calls this function.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowNull()][object]$Expected,
        [string]$SourceCellRg,
        [switch]$BypassStackOutOfSync,
        [pscustomobject]$Wait = (New-TwinStackWait)
    )

    $fail = { param([string]$Detail, [string[]]$Managed = @(), [string]$Message) throw (New-TwinStackErrorRecord -Exception ([TwinStackCleanupFailed]::new('cleanup-failed', $Detail, [string[]]@($Managed), $Message))) }
    $group = ConvertFrom-TwinResourceId -ResourceId (Get-TwinMember -InputObject $Expected -Name 'GroupId')
    if ($null -eq $group) { & $fail 'expected-invalid' @() 'The expected proof has no group id.' }
    # The stack is proven in the subscription of its group id and deleted in that same one (the call names it), so the context must name it too: nothing is read or deleted in a subscription that the run does not work in.
    if (-not (Test-TwinEqual -Left $group.SubscriptionId -Right (Get-TwinMember -InputObject $Context -Name 'SubscriptionId') -IgnoreCase)) { & $fail 'subscription-mismatch' @() 'The subscription of the proof is not the subscription of the context, so nothing is read or deleted.' }
    $stackName = Get-TwinMember -InputObject $Expected -Name 'StackName'
    $read = Read-TwinStack -Context $Context -SubscriptionId $group.SubscriptionId -StackName ([string]$stackName)
    if ($read.State -ceq 'absent') { return [pscustomobject]@{ state = 'skipped'; reason = 'not-found' } }
    if ($read.State -cne 'present') { & $fail 'stack-unreadable' @() 'The stack could not be read, so it is not proven.' }
    $proof = Test-TwinStackOwner -Stack $read.Stack -Expected $Expected -SourceCellRg $SourceCellRg
    if (-not $proof.Proven) { & $fail ('not-proven-' + $proof.Reason) $proof.Managed 'The stack is not proven to be the one this run created, so it is not deleted.' }

    $pin = Get-TwinSubscriptionArgument -SubscriptionId $group.SubscriptionId
    $arguments = [string[]]@('stack', 'sub', 'delete', '--name', [string]$stackName) + $pin + [string[]]@('--action-on-unmanage', $script:ActionOnUnmanage, '--yes')
    $call = $(if ($BypassStackOutOfSync) { Invoke-TwinStackCli -Operation delete -Arguments $arguments -BypassStackOutOfSync } else { Invoke-TwinStackCli -Operation delete -Arguments $arguments })
    if ($call.ExitCode -ne 0) {
        if (Test-TwinStackOutOfSyncText -Text $call.Output) { & $fail 'out-of-sync' $proof.Managed 'The stack reports that its managed list may not be accurate: review it, and let an operator decide on the bypass.' }
        & $fail 'delete-failed' $proof.Managed 'The stack delete failed.'
    }
    $gone = Wait-TwinStackState -Context $Context -SubscriptionId $group.SubscriptionId -StackName ([string]$stackName) -Wait $Wait -Judge { param($Read) if ($Read.State -ceq 'absent') { 'gone' } else { $null } }
    if ($gone.Verdict -cne 'gone') { & $fail 'delete-timeout' $proof.Managed 'The stack was still there when the deadline passed.' }
    [pscustomobject]@{ state = 'removed'; reason = 'deleted' }
}

function Test-TwinTeardown {
    <#
    .SYNOPSIS
        Checks that the twin is gone and deletes nothing: {stackGone, groupState, residual[], ok}.

    .DESCRIPTION
        stackGone is a 404 of the stack of the run (exact name). groupState is absent (404), present or unknown. In mode create the group must be gone, and residual lists the resources of a group
        that is still there; in mode adopt the group stays with its owner and residual lists every resource of it (tagged or not: a leftover is a leftover; a restored resource is removed through its
        own cleanup ref, never by id here). ok is true only when the stack is gone and, for create, the group is gone, or, for adopt, nothing is left in the group.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$RunId,
        [Parameter(Mandatory)][string]$Group,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$GroupMode,
        [ValidateSet('twin', 'source', IgnoreCase = $false)][string]$Role = 'twin'
    )

    $subscription = [string](Get-TwinMember -InputObject $Context -Name 'SubscriptionId')
    $stack = Read-TwinStack -Context $Context -SubscriptionId $subscription -StackName (Get-TwinStackName -RunId $RunId -Role $Role)
    $stackGone = ($stack.State -ceq 'absent')
    $base = '/subscriptions/{0}/resourcegroups/{1}' -f $subscription, $Group
    $groupState = 'unknown'
    $residual = [System.Collections.Generic.List[string]]::new()
    try {
        $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $base, $script:ResourceGroupApiVersion)
        $groupState = 'present'
    }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { throw }
        if (Test-TwinFailureStatus -ErrorRecord $_ -Status $script:NotFoundStatus) { $groupState = 'absent' }
    }
    $listed = $true
    if ($groupState -ceq 'present') {
        try {
            $list = Invoke-ScanAzRest -Context $Context -Uri ('{0}/resources?api-version={1}' -f $base, $script:ResourceGroupApiVersion)
            $items = Get-TwinMember -InputObject $list -Name 'value'
            if ($items -is [System.Collections.IList]) { foreach ($item in $items) { $id = Get-TwinMember -InputObject $item -Name 'id'; if ($id -is [string]) { $residual.Add($id) } } }
        }
        catch {
            if ([string]::Equals($_.FullyQualifiedErrorId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { throw }
            $listed = $false
        }
    }
    $ok = $false
    if ($stackGone) {
        if (Test-TwinEqual -Left $GroupMode -Right 'create') { $ok = ($groupState -ceq 'absent') }
        elseif (Test-TwinEqual -Left $GroupMode -Right 'adopt') { $ok = ($groupState -ceq 'absent' -or ($groupState -ceq 'present' -and $listed -and $residual.Count -eq 0)) }
    }
    [pscustomobject]@{ stackGone = $stackGone; groupState = $groupState; residual = [string[]]$residual.ToArray(); ok = $ok }
}

# ---- deploy ----

function New-TwinStack {
    <#
    .SYNOPSIS
        Creates the twin stack in the order lookup, what-if, cleanup ref, create, poll, and returns what it read.

    .DESCRIPTION
        1. A stack of that exact name that already exists is refused (TwinStackPlanRefused, Reason twin-group-conflict, Detail stack-exists): create updates an existing stack, and an update could turn
        a managed group into an unmanaged one that deleteAll would then remove; no ref is recorded for it, so a stack that this run did not create is never removed. 2. The what-if of the same
        template (stacks have none): a non-zero exit is TwinStackDeployFailed (Detail whatif). The what-if and the create both carry --subscription and the id of the context (in lower case), the subscription of the
        lookup, the ref and the poll, so that neither acts in the subscription that the CLI happens to use. 3. Add-RestoreCleanupRef -Context records the exact stack id with the proof properties stackName,
        groupId and groupMode BEFORE the create, so a create that times out after it created still leaves its ref. 4. The create runs with --no-wait. 5. The stack is read until succeeded, failed or
        canceled (TwinStackDeployFailed, Detail failed or canceled) or the deadline of the context (Detail timeout). Returns {StackName, StackId, GroupName, GroupId, GroupMode, ProvisioningState,
        ManagedCount, Outputs, Stack}; Stack is the last row that was read and Outputs its outputs (TwinStage.psm1 reads groupName and vnetId there).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'The caller decides: the module entrypoint creates nothing under -WhatIf.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][pscustomobject]$Plan,
        [pscustomobject]$Wait = (New-TwinStackWait)
    )

    $subscription = [string](Get-TwinMember -InputObject $Context -Name 'SubscriptionId')
    if (-not (Test-TwinGuid -Value $subscription)) { throw [System.ArgumentException]::new('The context has no subscription id.', 'Context') }
    $pin = Get-TwinSubscriptionArgument -SubscriptionId $subscription
    $stackName = [string]$Plan.StackName
    $stackId = '/subscriptions/{0}/providers/Microsoft.Resources/deploymentStacks/{1}' -f $subscription, $stackName
    $groupId = '/subscriptions/{0}/resourceGroups/{1}' -f $subscription, [string]$Plan.GroupName
    $failed = { param([string]$Detail, [string]$Message) throw (New-TwinStackErrorRecord -Exception ([TwinStackDeployFailed]::new('deploy-failed', $Detail, $Message))) }

    $existing = Read-TwinStack -Context $Context -SubscriptionId $subscription -StackName $stackName
    if ($existing.State -ceq 'present') { throw (New-TwinStackErrorRecord -Exception ([TwinStackPlanRefused]::new('twin-group-conflict', 'stack-exists', 'A stack of that name already exists, and create would update it: it is not created over.'))) }
    if ($existing.State -cne 'absent') { & $failed 'stack-unreadable' 'The stack lookup failed, so nothing is created.' }

    $whatIf = Invoke-TwinStackCli -Operation whatif -Arguments ([string[]](@($Plan.WhatIfArguments) + $pin))
    if ($whatIf.ExitCode -ne 0) { & $failed 'whatif' 'The what-if of the stack template failed, so nothing is created.' }

    $null = Add-RestoreCleanupRef -Context $Context -Kind 'twin-stack' -ResourceId $stackId -Proof @{ stackName = $stackName; groupId = $groupId; groupMode = [string]$Plan.GroupMode }
    $create = Invoke-TwinStackCli -Operation create -Arguments ([string[]](@($Plan.Arguments) + $pin))
    if ($create.ExitCode -ne 0) { & $failed 'create' 'The stack create failed.' }

    $done = Wait-TwinStackState -Context $Context -SubscriptionId $subscription -StackName $stackName -Wait $Wait -Judge {
        param($Read)
        if ($Read.State -cne 'present') { return $null }
        $state = Get-TwinStackProvisioningState -Stack $Read.Stack
        if ($state -ceq $script:TerminalGood) { return 'succeeded' }
        if ($state -cin $script:TerminalBad) { return $state }
        $null
    }
    if ($done.Verdict -ceq 'timeout') { & $failed 'timeout' 'The stack was not ready when the deadline passed.' }
    if ($done.Verdict -cne 'succeeded') { & $failed $done.Verdict 'The stack deployment did not succeed.' }
    # A stack that succeeded without the run tags cannot be proven as this run's, so it is a failed deploy: the cleanup that follows reports what it could not remove.
    if (-not (Test-TwinStackTag -Stack $done.Stack -Tag $Plan.Tag).Ok) { & $failed 'tags-missing' 'The stack succeeded but does not carry the run tags that it was created with.' }
    $managedIds = Get-TwinStackManagedId -Stack $done.Stack
    [pscustomobject]@{
        StackName         = $stackName
        StackId           = $stackId
        GroupName         = [string]$Plan.GroupName
        GroupId           = $groupId
        GroupMode         = [string]$Plan.GroupMode
        ProvisioningState = 'succeeded'
        ManagedCount      = @($managedIds).Count
        Outputs           = (Get-TwinStackOutput -Stack $done.Stack)
        Stack             = $done.Stack
    }
}

function Invoke-TwinStackDeployWithCleanup {
    <#
    .SYNOPSIS
        The approval gate, then New-TwinStack; a deploy that does not complete is removed through the cleanup executor and checked.

    .DESCRIPTION
        The gate runs first (Test-TwinStackApproval over the effective permissions): a refusal returns {Succeeded false, Reason role, Detail} before the lookup, the what-if, the ref and the create. When
        the deploy fails, throws or times out after the ref was recorded, finally calls Invoke-RestoreCleanup for the refs that this call recorded (the twin-stack handler then calls Remove-TwinStack)
        and then Test-TwinTeardown; a ref that the executor removed or found gone is taken out of Context.Restore.CleanupRefs. A deploy that completes keeps its ref in
        Context.Restore.CleanupRefs and removes nothing: its TTL, the sweeper or an operator does (the driver never removes the twin). Returns {Succeeded, Reason, Detail, Deployment, Cleanup, Teardown,
        ResidualId}; Reason is role, customer-config, review-required, twin-group-conflict, deploy-failed or cleanup-failed (the teardown left something). Any other exception passes after the cleanup.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowNull()][object]$Options,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$EffectivePermission,
        [Parameter(Mandatory)][pscustomobject]$Plan,
        [pscustomobject]$Wait = (New-TwinStackWait)
    )

    $gate = Test-TwinStackApproval -Options $Options -Context $Context -EffectivePermission $EffectivePermission
    if (-not $gate.Ok) {
        return [pscustomobject]@{ Succeeded = $false; Reason = $gate.Reason; Detail = $gate.Detail; Deployment = $null; Cleanup = $null; Teardown = $null; ResidualId = [string[]]@() }
    }
    $restore = Get-TwinMember -InputObject $Context -Name 'Restore'
    # A unary-comma helper keeps the list whole, so it is read by a plain assignment and never wrapped in @().
    $refsBefore = Get-TwinMember -InputObject $restore -Name 'CleanupRefs'
    $before = @($refsBefore).Count
    $completed = $false
    $failure = $null
    $deployment = $null
    $cleanup = $null
    $teardown = $null
    try {
        $deployment = New-TwinStack -Context $Context -Plan $Plan -Wait $Wait
        $completed = $true
    }
    catch {
        if ($_.Exception -isnot [TwinStackError]) { throw }
        $failure = $_.Exception
    }
    finally {
        if (-not $completed) {
            $refsNow = Get-TwinMember -InputObject $restore -Name 'CleanupRefs'
            $added = @(@($refsNow) | Select-Object -Skip $before)
            if ($added.Count -gt 0) {
                $cleanup = Invoke-RestoreCleanup -CleanupRefs $added -Context $Context
                $role = $(if (Test-TwinEqual -Left $Plan.StackName -Right (Get-TwinStackName -RunId ([string]$Plan.RunId) -Role source)) { 'source' } else { 'twin' })
                $teardown = Test-TwinTeardown -Context $Context -RunId ([string]$Plan.RunId) -Group ([string]$Plan.GroupName) -GroupMode ([string]$Plan.GroupMode) -Role $role
                $gone = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                foreach ($entry in (@($cleanup.removed) + @($cleanup.skipped))) { if ($null -ne $entry) { $null = $gone.Add([string]$entry.resourceId) } }
                if ($gone.Count -gt 0) {
                    $kept = [System.Collections.Generic.List[object]]::new()
                    foreach ($ref in @($refsNow)) { if ($null -ne $ref -and -not $gone.Contains([string](Get-TwinMember -InputObject $ref -Name 'resourceId'))) { $kept.Add($ref) } }
                    $restore.CleanupRefs = [object[]]$kept.ToArray()
                }
            }
        }
    }
    if ($completed) { return [pscustomobject]@{ Succeeded = $true; Reason = $null; Detail = $null; Deployment = $deployment; Cleanup = $null; Teardown = $null; ResidualId = [string[]]@() } }
    $reason = [string]$failure.Reason
    $detail = [string]$failure.Detail
    $residual = [string[]]@()
    if ($null -ne $cleanup -and (@($cleanup.failed).Count -gt 0 -or ($null -ne $teardown -and -not $teardown.ok))) {
        $reason = 'cleanup-failed'
        if ($null -ne $teardown) { $residual = [string[]]@($teardown.residual) }
    }
    [pscustomobject]@{ Succeeded = $false; Reason = $reason; Detail = $detail; Deployment = $null; Cleanup = $cleanup; Teardown = $teardown; ResidualId = $residual }
}

function Get-TwinStackExpected {
    <#
    .SYNOPSIS
        The tuple {StackName, GroupId, GroupMode, RunId} that a cleanup ref proves, or why it proves nothing: {Expected, SubscriptionId, Reason}.

    .DESCRIPTION
        A ref {kind, resourceId, createdByRunId, ...} names the stack by its id. With the proof properties stackName, groupId and groupMode (Invoke-TwinStackDeployWithCleanup records them before the
        create) the recorded values are used unchanged. A ref with stackName and neither groupId nor groupMode (the ref that the drill-lifecycle group sweeper builds) is derived for the create twin pair only:
        stackName must be Get-TwinStackName -RunId <createdByRunId> -Role twin, the group mode is create and the group is Get-TwinGroupName -RunId <createdByRunId> -Role twin in the subscription of
        the stack id. Reason is invalid-ref (the id or the run id is not one), name-mismatch (the last segment of the id is not stackName), group-mismatch (the group is in another subscription),
        incomplete-proof (a ref with fewer proof properties than it needs, one property alone included) or not-derivable (the derivation does not reach another name, the source pair included).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][object]$Ref)

    $none = { param([string]$Reason) [pscustomobject]@{ Expected = $null; SubscriptionId = $null; Reason = $Reason } }
    $resourceId = Get-TwinMember -InputObject $Ref -Name 'resourceId'
    $runId = Get-TwinMember -InputObject $Ref -Name 'createdByRunId'
    $name = Get-TwinMember -InputObject $Ref -Name 'stackName'
    $groupId = Get-TwinMember -InputObject $Ref -Name 'groupId'
    $groupMode = Get-TwinMember -InputObject $Ref -Name 'groupMode'
    if ($resourceId -isnot [string] -or $runId -isnot [string] -or $runId -cnotmatch $script:RunIdPattern) { return (& $none 'invalid-ref') }
    $id = [regex]::Match($resourceId, '^/subscriptions/([A-Za-z0-9-]{1,64})/providers/Microsoft\.Resources/deploymentStacks/([A-Za-z0-9._-]{1,90})\z', $script:InvariantIgnoreCase)
    if (-not $id.Success) { return (& $none 'invalid-ref') }
    $isText = { param([object]$Value) $Value -is [string] -and $Value.Length -gt 0 }
    $hasName = & $isText $name
    $hasGroup = & $isText $groupId
    $hasMode = & $isText $groupMode
    $subscription = $id.Groups[1].Value
    if ($hasName -and $hasGroup -and $hasMode) {
        if (-not (Test-TwinEqual -Left $id.Groups[2].Value -Right $name)) { return (& $none 'name-mismatch') }
        $group = ConvertFrom-TwinResourceId -ResourceId $groupId
        if ($null -ne $group -and $group.Scope -ceq 'group' -and -not (Test-TwinEqual -Left $group.SubscriptionId -Right $subscription -IgnoreCase)) { return (& $none 'group-mismatch') }
        return [pscustomobject]@{ Expected = [pscustomobject]@{ StackName = $name; GroupId = $groupId; GroupMode = $groupMode; RunId = $runId }; SubscriptionId = $subscription; Reason = $null }
    }
    if ($hasName -and -not $hasGroup -and -not $hasMode -and $null -eq $groupId -and $null -eq $groupMode) {
        if (-not (Test-TwinEqual -Left $name -Right (Get-TwinStackName -RunId $runId -Role twin))) { return (& $none 'not-derivable') }
        if (-not (Test-TwinEqual -Left $id.Groups[2].Value -Right $name)) { return (& $none 'name-mismatch') }
        $derivedGroup = '/subscriptions/{0}/resourceGroups/{1}' -f $subscription, (Get-TwinGroupName -RunId $runId -Role twin)
        return [pscustomobject]@{ Expected = [pscustomobject]@{ StackName = $name; GroupId = $derivedGroup; GroupMode = 'create'; RunId = $runId }; SubscriptionId = $subscription; Reason = $null }
    }
    & $none 'incomplete-proof'
}

Export-ModuleMember -Function Get-TwinStackName, Get-TwinGroupName, Get-TwinProtectedGroup, Get-TwinAllowedGroupPrefix, Test-TwinProtectedGroup, Test-TwinGroupAdoptable, Test-TwinStackApproval, ConvertTo-TwinRunTag, Get-TwinStackTemplatePath, New-TwinStackPlan, Test-TwinStackOutOfSyncText, Invoke-TwinStackCli, New-TwinStackWait, Read-TwinStack, Get-TwinStackOutput, Get-TwinGroupState, Get-TwinEffectivePermission, Test-TwinActionAllowed, Get-TwinStackCount, Test-TwinCliVersion, Read-TwinBuilderPlan, Test-TwinStackOwner, Test-TwinStackTag, Get-TwinStackExpected, Remove-TwinStack, Test-TwinTeardown, New-TwinStack, Invoke-TwinStackDeployWithCleanup
