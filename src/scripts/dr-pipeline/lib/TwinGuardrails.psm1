#Requires -Version 7.4

<#
.SYNOPSIS
    The guardrails of the twin: the plan of three Azure Policy assignments of built-in definitions on the twin group, the check of the options and of the role, and the read-back of the assignments.

.DESCRIPTION
    The module follows the stage-result contract and the stage-descriptor contract. The guardrails are defence in depth: the builder's invariants and the isolation proof are the primary controls, and an assignment
    takes about five minutes to apply. PowerShell holds the kind of each assignment and never a policy definition id: guardrails.bicep maps the kind to its built-in definition, so the ids stand in one file.

    Get-TwinGuardrailPlan returns the plan of exactly three assignments (nic-public-ip, allowed-locations, blocked-resource-types) and throws the typed TwinGuardrailRefused (Reason, Detail, Key) for a region
    or an option that it refuses. Test-TwinGuardrailOption checks the options by name (case-sensitive), type and range and is the one check that the plan, the pre-flight and the body use.
    Test-TwinGuardrailRole reads the effective permissions through Get-TwinEffectivePermission of TwinStack.psm1 and matches Microsoft.Authorization/policyAssignments/write with Test-TwinActionAllowed of the same
    module: this file reads no permissions of its own, holds no api-version of them and has no second matcher. Test-TwinGuardrails makes the one read of the assignments of the twin group and says which of the
    three are there (the scope of an assignment must be the twin group: an inherited assignment of the same name does not count).

    Reads go through Invoke-ScanAzRest only. This file starts no process, sends no PUT, PATCH or DELETE and holds no policy definition id.

    unverified: the type words of the default blocked resource types, the answer of the assignments list (documented: value[] with name and properties.scope, no nextLink) and the permission entries of Resource Policy
    Contributor are documentation until a live run reads them.

    The module is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force and no -Global: another file keeps the modules that it holds, and a mock in the scope of a module is kept.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module -Name (Join-Path $PSScriptRoot 'TwinStack.psm1') -ErrorAction Stop

if (-not ('TwinGuardrailRefused' -as [type])) {
    Add-Type -TypeDefinition @'
public class TwinGuardrailRefused : System.Exception {
    public string Reason { get; private set; }
    public string Detail { get; private set; }
    public string Key { get; private set; }
    public TwinGuardrailRefused(string reason, string detail, string key, string message) : base(message) { Reason = reason; Detail = detail; Key = key; }
}
'@
}

# ---- constants ----

# The api-version of the read and of the write of the policy assignments.
$script:PolicyAssignmentsApiVersion = '2025-03-01'
$script:AssignmentWriteAction = 'Microsoft.Authorization/policyAssignments/write'
$script:PlanSchemaVersion = 1
$script:EnforcementMode = 'Default'
# The twin region is the region word of New-StageContext; a location that a customer names has one letter less at the least.
$script:RegionPattern = '\A[a-z][a-z0-9]{2,29}\z'
$script:LocationPattern = '\A[a-z][a-z0-9]{1,29}\z'
$script:MaxExtraLocation = 10
# Provider.Namespace/type with one optional child; the type words are unverified: against the live service.
$script:TypePattern = '\A[A-Za-z][A-Za-z0-9]*(\.[A-Za-z][A-Za-z0-9]*)+/[A-Za-z][A-Za-z0-9]*(/[A-Za-z][A-Za-z0-9]*)?\z'
$script:MaxBlockedType = 50
# The connectivity set that a request may add to and never remove from; the descriptor holds the same eight as its default (a parity test).
$script:RequiredBlockedType = [string[]]@(
    'Microsoft.Network/virtualNetworks/virtualNetworkPeerings'
    'Microsoft.Network/publicIPAddresses'
    'Microsoft.Network/natGateways'
    'Microsoft.Network/azureFirewalls'
    'Microsoft.Network/bastionHosts'
    'Microsoft.Network/virtualNetworkGateways'
    'Microsoft.Network/localNetworkGateways'
    'Microsoft.Network/connections'
)
$script:EffectSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('Deny', 'Audit'), [System.StringComparer]::Ordinal)
$script:OptionSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('effect', 'blockedResourceTypes', 'allowedLocations'), [System.StringComparer]::Ordinal)
$script:GroupNamePattern = '\A[A-Za-z0-9_.-]{0,89}[A-Za-z0-9_-]\z'
$script:GuidPattern = '\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z'
$script:MaxShownName = 40

# The three assignments, in this order. The name is exact and is the one that the read-back looks for; the message is a fixed ASCII sentence that names no resource.
$script:Kind = @(
    [pscustomobject]@{ Kind = 'nic-public-ip'; Name = 'forge-twin-no-public-ip'; FixedEffect = $true; Message = 'Forge twin guardrail: a network interface of the twin must not have a public IP address.' }
    [pscustomobject]@{ Kind = 'allowed-locations'; Name = 'forge-twin-allowed-locations'; FixedEffect = $false; Message = 'Forge twin guardrail: a resource of the twin must be in the twin region or in a location that the run allows.' }
    [pscustomobject]@{ Kind = 'blocked-resource-types'; Name = 'forge-twin-blocked-types'; FixedEffect = $false; Message = 'Forge twin guardrail: this resource type gives the twin a connection to another network and is not allowed in the twin.' }
)

# ---- small helpers (private) ----

function Get-GuardEntry {
    # {Has, Value} of a key of a dictionary, the key compared as it is written (a Hashtable of PowerShell is case-insensitive, so the keys are walked).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Dictionary, [Parameter(Mandatory)][string]$Name)

    if ($Dictionary -is [System.Collections.IDictionary]) {
        foreach ($key in $Dictionary.Keys) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Has = $true; Value = $Dictionary[$key] } }
        }
    }
    [pscustomobject]@{ Has = $false; Value = $null }
}

function Get-GuardMember {
    # A member of an object by name, $null when it has none or when the object is a text or a number. The value is returned whole with a unary comma: an empty list stays a list and a list of one stays a list (read it by plain assignment).
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [System.ValueType]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { return , (Get-GuardEntry -Dictionary $InputObject -Name $Name).Value }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Test-GuardText {
    # Whether a value is a text that matches the pattern (case-sensitive, \z).
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Pattern)

    $Value -is [string] -and [regex]::IsMatch($Value, $Pattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
}

function Get-GuardShownName {
    # The name of an option as a message may show it: printable ASCII only, cut at a fixed length.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Name)

    $text = $(if ($Name -is [string]) { $Name } else { '' })
    $shown = [regex]::Replace($text, '[^\x20-\x7E]', '?')
    if ($shown.Length -gt $script:MaxShownName) { $shown = $shown.Substring(0, $script:MaxShownName) + '...' }
    $shown
}

function New-GuardRefusal {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Detail, [string]$Key = '')

    $exception = [TwinGuardrailRefused]::new($Reason, $Detail, $Key, "The guardrail input is refused ($Detail).")
    [System.Management.Automation.ErrorRecord]::new($exception, 'TwinGuardrailRefused', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
}

function Get-GuardStatus {
    # The HTTP status of a typed ScanAzRestFailed error record, or $null.
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if (-not [string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) { return $null }
    $code = Get-GuardMember -InputObject $ErrorRecord.Exception -Name 'StatusCode'
    if ($code -is [int]) { return $code }
    $null
}

# ---- the options ----

function Test-TwinGuardrailOption {
    <#
    .SYNOPSIS
        Checks the options of the module twin-guardrails by name (case-sensitive), type and range: {Valid, Reason, Detail, Key, Option}.

    .DESCRIPTION
        A problem is unavailable(customer-config) with a Detail that names the option and never its value: options (the options are no dictionary), unknown-option (Key is the shown name of an option that this
        module does not have, in any letter case), effect-option, blocked-types-option and allowed-locations-option. The defaults live in the descriptor, so the three options are required here: the orchestrator
        merges the defaults before it calls the module. Option holds the checked values when Valid: Effect (Deny or Audit), BlockedResourceType (the connectivity set and what the request added, in the order given)
        and AllowedLocation (only the locations that the customer named, never the region, which Get-TwinGuardrailPlan puts first).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Options)

    $refuse = { param([string]$Detail, [string]$Key = '') [pscustomobject]@{ Valid = $false; Reason = 'customer-config'; Detail = $Detail; Key = $Key; Option = $null } }
    if ($null -eq $Options) { $Options = [ordered]@{} }
    if ($Options -isnot [System.Collections.IDictionary]) { return (& $refuse 'options') }
    foreach ($key in $Options.Keys) {
        if ($key -isnot [string] -or -not $script:OptionSet.Contains($key)) { return (& $refuse 'unknown-option' (Get-GuardShownName -Name $key)) }
    }

    $effect = Get-GuardEntry -Dictionary $Options -Name 'effect'
    if (-not $effect.Has -or $effect.Value -isnot [string] -or -not $script:EffectSet.Contains($effect.Value)) { return (& $refuse 'effect-option' 'effect') }

    $types = Get-GuardEntry -Dictionary $Options -Name 'blockedResourceTypes'
    if (-not $types.Has -or $types.Value -isnot [System.Collections.IList] -or $types.Value -is [string]) { return (& $refuse 'blocked-types-option' 'blockedResourceTypes') }
    $typeList = @($types.Value)
    if ($typeList.Count -gt $script:MaxBlockedType) { return (& $refuse 'blocked-types-option' 'blockedResourceTypes') }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($type in $typeList) {
        if (-not (Test-GuardText -Value $type -Pattern $script:TypePattern)) { return (& $refuse 'blocked-types-option' 'blockedResourceTypes') }
        if (-not $seen.Add([string]$type)) { return (& $refuse 'blocked-types-option' 'blockedResourceTypes') }
    }
    foreach ($required in $script:RequiredBlockedType) {
        if (-not $seen.Contains($required)) { return (& $refuse 'blocked-types-option' 'blockedResourceTypes') }
    }

    $locations = Get-GuardEntry -Dictionary $Options -Name 'allowedLocations'
    if (-not $locations.Has -or $locations.Value -isnot [System.Collections.IList] -or $locations.Value -is [string]) { return (& $refuse 'allowed-locations-option' 'allowedLocations') }
    $locationList = @($locations.Value)
    if ($locationList.Count -gt $script:MaxExtraLocation) { return (& $refuse 'allowed-locations-option' 'allowedLocations') }
    foreach ($location in $locationList) {
        if (-not (Test-GuardText -Value $location -Pattern $script:LocationPattern)) { return (& $refuse 'allowed-locations-option' 'allowedLocations') }
    }

    [pscustomobject]@{
        Valid  = $true
        Reason = $null
        Detail = $null
        Key    = ''
        Option = [pscustomobject][ordered]@{
            Effect              = [string]$effect.Value
            BlockedResourceType = [string[]]@($typeList | ForEach-Object { [string]$_ })
            AllowedLocation     = [string[]]@($locationList | ForEach-Object { [string]$_ })
        }
    }
}

# ---- the plan ----

function Get-TwinGuardrailPlan {
    <#
    .SYNOPSIS
        The plan of the three guardrail assignments of a twin: {schemaVersion, region, assignments[{kind, name, enforcementMode, message, parameters, fixedEffect}]}.

    .DESCRIPTION
        Exactly three assignments, in the order nic-public-ip, allowed-locations, blocked-resource-types. The name is forge-twin-<short> (a constant of the kind), enforcementMode is Default, the message is a fixed
        ASCII sentence that names no resource, and parameters holds exactly the parameter names of the built-in definition: none for the network interface rule (its effect is fixed to deny: fixedEffect is true and
        the option effect does not reach it), effect and listOfAllowedLocations for the allowed locations (the twin region first, then the locations that the options name; the location global is never added, because the
        definition exempts it) and effect and listOfResourceTypesNotAllowed for the blocked types. No policy definition id is here: guardrails.bicep maps each kind to its definition.
        Throws TwinGuardrailRefused: Reason region for a region that is not a region word, Reason customer-config for an option that Test-TwinGuardrailOption refuses (its Detail and Key are copied).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Region, [AllowNull()][object]$Options)

    if (-not (Test-GuardText -Value $Region -Pattern $script:RegionPattern)) { throw (New-GuardRefusal -Reason 'region' -Detail 'region' -Key 'region') }
    $check = Test-TwinGuardrailOption -Options $Options
    if (-not $check.Valid) { throw (New-GuardRefusal -Reason $check.Reason -Detail $check.Detail -Key $check.Key) }
    $option = $check.Option

    $location = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($item in (@($Region) + @($option.AllowedLocation))) { if ($seen.Add($item)) { $location.Add($item) } }

    $assignment = foreach ($entry in $script:Kind) {
        $parameter = [ordered]@{}
        if ([string]::Equals($entry.Kind, 'allowed-locations', [System.StringComparison]::Ordinal)) {
            $parameter['effect'] = $option.Effect
            $parameter['listOfAllowedLocations'] = [string[]]$location.ToArray()
        }
        elseif ([string]::Equals($entry.Kind, 'blocked-resource-types', [System.StringComparison]::Ordinal)) {
            $parameter['effect'] = $option.Effect
            $parameter['listOfResourceTypesNotAllowed'] = [string[]]@($option.BlockedResourceType)
        }
        [pscustomobject][ordered]@{
            kind            = $entry.Kind
            name            = $entry.Name
            enforcementMode = $script:EnforcementMode
            message         = $entry.Message
            parameters      = $parameter
            fixedEffect     = $entry.FixedEffect
        }
    }
    [pscustomobject][ordered]@{ schemaVersion = $script:PlanSchemaVersion; region = $Region; assignments = @($assignment) }
}

# ---- the role ----

function Test-TwinGuardrailRole {
    <#
    .SYNOPSIS
        Whether the caller may write policy assignments: {Ok, Detail}; Detail is probe-unavailable when the permissions cannot be read and missing-action when they do not allow Microsoft.Authorization/policyAssignments/write.

    .DESCRIPTION
        The read is Get-TwinEffectivePermission of TwinStack.psm1 (one GET of the permissions at the subscription of the context) and the match is Test-TwinActionAllowed of the same module. A passed deadline raises
        ScanDeadlineExceeded unchanged.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $subscription = Get-GuardMember -InputObject $Context -Name 'SubscriptionId'
    if (-not (Test-GuardText -Value $subscription -Pattern $script:GuidPattern)) { return [pscustomobject]@{ Ok = $false; Detail = 'probe-unavailable' } }
    $read = Get-TwinEffectivePermission -Context $Context -SubscriptionId $subscription
    if (-not [string]::Equals([string]$read.State, 'ok', [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Ok = $false; Detail = 'probe-unavailable' } }
    if (-not (Test-TwinActionAllowed -Permission $read.Permission -Action $script:AssignmentWriteAction)) { return [pscustomobject]@{ Ok = $false; Detail = 'missing-action' } }
    [pscustomobject]@{ Ok = $true; Detail = $null }
}

# ---- the read-back ----

function Test-TwinGuardrails {
    <#
    .SYNOPSIS
        Reads the assignments of the twin group once and says which of the three guardrails are there: {State, Reason, Detail, Present, Missing, Finding}.

    .DESCRIPTION
        One GET of /subscriptions/<id>/resourceGroups/<group>/providers/Microsoft.Authorization/policyAssignments (the api-version is a constant with a parity test). An assignment counts when its name is the exact name
        of the kind (ARM compares names without regard to letter case) and its properties.scope is the twin group: an assignment of the same name that is inherited from the subscription or a management group, or
        that sits in another group, does not count. State is complete (all three), partial (some are missing, none when none is found: the read worked) or unavailable with Reason twin-not-provisioned (404 of the
        group), role (401, 403) or engine-error (any other failure; Detail paged for a nextLink, read-shape for an answer without a value list). A missing assignment is one finding guardrail-missing (severity medium,
        category configuration, a title that names no resource; resourceRef is the name of the assignment). The check is of existence only: an assignment takes about five minutes to apply and compliance
        re-evaluates about every 24 hours. A passed deadline raises ScanDeadlineExceeded unchanged.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name Test-TwinGuardrails is the contract that TwinStage.psm1 calls (the guardrails are the noun of the stage module).')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $unavailable = { param([string]$Reason, [string]$Detail) [pscustomobject]@{ State = 'unavailable'; Reason = $Reason; Detail = $Detail; Present = [string[]]@(); Missing = [string[]]@(); Finding = @() } }
    $subscription = Get-GuardMember -InputObject $Context -Name 'SubscriptionId'
    $group = Get-GuardMember -InputObject $Context -Name 'TwinRg'
    if (-not (Test-GuardText -Value $subscription -Pattern $script:GuidPattern) -or -not (Test-GuardText -Value $group -Pattern $script:GroupNamePattern)) { return (& $unavailable 'customer-config' 'context') }

    $uri = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Authorization/policyAssignments?api-version={2}' -f $subscription, $group, $script:PolicyAssignmentsApiVersion
    try { $answer = Invoke-ScanAzRest -Context $Context -Uri $uri }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { throw }
        $status = Get-GuardStatus -ErrorRecord $_
        if ($status -eq 404) { return (& $unavailable 'twin-not-provisioned' 'group-not-found') }
        if ($status -eq 401 -or $status -eq 403) { return (& $unavailable 'role' 'read-refused') }
        return (& $unavailable 'engine-error' 'read-failed')
    }
    $value = Get-GuardMember -InputObject $answer -Name 'value'
    if ($value -isnot [System.Collections.IList]) { return (& $unavailable 'engine-error' 'read-shape') }
    $nextLink = Get-GuardMember -InputObject $answer -Name 'nextLink'
    if ($null -ne $nextLink -and -not ($nextLink -is [string] -and $nextLink.Length -eq 0)) { return (& $unavailable 'engine-error' 'paged') }

    $groupId = '/subscriptions/{0}/resourceGroups/{1}' -f $subscription, $group
    $found = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $value) {
        $name = Get-GuardMember -InputObject $item -Name 'name'
        $scope = Get-GuardMember -InputObject (Get-GuardMember -InputObject $item -Name 'properties') -Name 'scope'
        if ($name -is [string] -and $scope -is [string]) { $found.Add([pscustomobject]@{ Name = $name; Scope = $scope }) }
    }

    $present = [System.Collections.Generic.List[string]]::new()
    $missing = [System.Collections.Generic.List[string]]::new()
    $finding = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $script:Kind) {
        $hit = @($found | Where-Object {
                [string]::Equals($_.Name, $entry.Name, [System.StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($_.Scope, $groupId, [System.StringComparison]::OrdinalIgnoreCase)
            })
        if ($hit.Count -gt 0) { $present.Add($entry.Name); continue }
        $missing.Add($entry.Name)
        $finding.Add([pscustomobject][ordered]@{
                id          = 'guardrail-missing'
                severity    = 'medium'
                category    = 'configuration'
                title       = 'A guardrail policy assignment of the twin is not in place on the twin group'
                resourceRef = $entry.Name
                remediation = 'Deploy the twin with the guardrails on, or assign the built-in definition of the guardrail to the twin group; an assignment takes about five minutes to apply.'
            })
    }
    $state = $(if ($missing.Count -eq 0) { 'complete' } else { 'partial' })
    [pscustomobject]@{ State = $state; Reason = $null; Detail = $null; Present = [string[]]$present.ToArray(); Missing = [string[]]$missing.ToArray(); Finding = @($finding.ToArray()) }
}

Export-ModuleMember -Function Get-TwinGuardrailPlan, Test-TwinGuardrailOption, Test-TwinGuardrailRole, Test-TwinGuardrails
