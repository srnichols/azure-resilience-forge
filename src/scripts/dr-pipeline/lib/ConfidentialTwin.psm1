#Requires -Version 7.4

<#
.SYNOPSIS
    The optional confidential twin shell (maturity preview): it picks a confidential-capable size from the Compute SKUs of the region and checks the quota; it deploys nothing.

.DESCRIPTION
    The module follows the stage-result contract and the stage-descriptor contract. Get-ConfidentialShellPlan reads the Compute SKUs of the region (one GET, the location filter in -UriParameter) and the
    usages of the region (one GET) through Invoke-ScanAzRest and never reads a size from a constant: a size qualifies when its row is a virtual machine, carries the capability ConfidentialComputingType, has
    no restriction for the region (a restriction of the type Zone does not count: the shell is not zonal; any other restriction does) and its name matches the option sizePattern (data of the descriptor: the v6
    series). Of those it takes the one with the fewest vCPUs (the capability vCPUs of the row), ties by name in ordinal order. No size: unavailable(region). The usages row that the size names by its own family
    and the row cores must each leave at least the vCPUs of the size, else unavailable(quota). A 401 or 403 is unavailable(role).

    The security profile has the fields of confidential-vm.bicep (securityType ConfidentialVM, secure boot and virtual TPM on, the OS disk security encryption type DiskWithVMGuestState). The preview restore
    constraints of the preview restore (the original disk encryption set and keys, the two-step restore, the v6 backup series) are prerequisites of the descriptor and no code. Nothing in the twin-fidelity group reads the plan that
    the entrypoint writes: the builder takes no ConfidentialVM, and the Trusted Launch default stays with the builder.

    unverified: the api-version of the SKUs (2021-07-01) and of the usages (2026-04-01) are the values of the stage-module specification table of verified API surfaces; the capability
    ConfidentialComputingType is documentation, and so is the Location restriction type. No live run has validated this module.

    The module is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force: another file keeps the modules that it holds, and a mock in the scope of a module is kept.
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')

# unverified: the api-version of the Compute SKUs list (the spec table of verified API surfaces: 2021-07-01).
$script:SkuApiVersion = '2021-07-01'
# unverified: the api-version of the Compute usages list (the spec table: 2026-04-01).
$script:UsageApiVersion = '2026-04-01'
$script:PlanSchemaVersion = 1
$script:RegionPattern = '\A[a-z][a-z0-9]{2,29}\z'
$script:GuidPattern = '\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z'
$script:OptionSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('sizePattern'), [System.StringComparer]::Ordinal)
$script:SizePatternShape = '\A[\x20-\x7E]{1,200}\z'
$script:PatternTimeout = [timespan]::FromSeconds(1)
$script:ConfidentialCapability = 'ConfidentialComputingType'
$script:VCpuCapability = 'vCPUs'
$script:RegionalUsage = 'cores'
$script:MaxShownName = 40
# The security profile of confidential-vm.bicep (a parity test reads that file): securityType, secure boot, virtual TPM and the OS disk security encryption type.
$script:SecurityType = 'ConfidentialVM'
$script:OsDiskSecurityEncryptionType = 'DiskWithVMGuestState'

# ---- small helpers (private) ----

function Get-ConfEntry {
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

function Get-ConfMember {
    # A member of an object by name, $null when it has none or when the object is a text or a number. The value is returned whole with a unary comma (read it by plain assignment).
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [System.ValueType]) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { return , (Get-ConfEntry -Dictionary $InputObject -Name $Name).Value }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Get-ConfShownName {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Name)

    $text = $(if ($Name -is [string]) { $Name } else { '' })
    $shown = [regex]::Replace($text, '[^\x20-\x7E]', '?')
    if ($shown.Length -gt $script:MaxShownName) { $shown = $shown.Substring(0, $script:MaxShownName) + '...' }
    $shown
}

function ConvertTo-ConfCount {
    # A whole non-negative number from a JSON integer; with -Text also from a text of 1 to 9 digits (the capability vCPUs is a text in the SKU answer). $null for anything else (a boolean, a fraction, a negative number,
    # an empty text, a text with a sign or a space): a word that is not one of its documented spellings is never read as a number.
    [CmdletBinding()]
    param([AllowNull()][object]$Value, [switch]$Text)

    if ($Value -is [bool]) { return $null }
    if ($Value -is [int] -or $Value -is [long]) { if ($Value -ge 0) { return [long]$Value } else { return $null } }
    if ($Text -and $Value -is [string] -and [regex]::IsMatch($Value, '\A[0-9]{1,9}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return [long]::Parse($Value, [System.Globalization.CultureInfo]::InvariantCulture) }
    $null
}

function New-ConfResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$Reason = '', [string]$Detail = '', [AllowNull()][object]$Plan = $null, [AllowNull()][object]$SecurityProfile = $null)

    [pscustomobject][ordered]@{
        State           = $(if ($Reason.Length -eq 0) { 'complete' } else { 'unavailable' })
        Reason          = $(if ($Reason.Length -eq 0) { $null } else { $Reason })
        Detail          = $(if ($Detail.Length -eq 0) { $null } else { $Detail })
        Plan            = $Plan
        SecurityProfile = $SecurityProfile
    }
}

function Get-ConfStatus {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if (-not [string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) { return $null }
    $code = Get-ConfMember -InputObject $ErrorRecord.Exception -Name 'StatusCode'
    if ($code -is [int]) { return $code }
    $null
}

function Read-ConfList {
    # One GET through the door; {Reason, Detail, Value}: Reason is empty when the answer holds a value list (and no next page). A passed deadline raises ScanDeadlineExceeded unchanged.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [Parameter(Mandatory)][string]$Uri, [hashtable]$UriParameter, [Parameter(Mandatory)][string]$FailureDetail)

    try {
        if ($PSBoundParameters.ContainsKey('UriParameter')) { $answer = Invoke-ScanAzRest -Context $Context -Uri $Uri -UriParameter $UriParameter }
        else { $answer = Invoke-ScanAzRest -Context $Context -Uri $Uri }
    }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) { throw }
        $status = Get-ConfStatus -ErrorRecord $_
        if ($status -eq 401 -or $status -eq 403) { return [pscustomobject]@{ Reason = 'role'; Detail = 'read-refused'; Value = @() } }
        return [pscustomobject]@{ Reason = 'engine-error'; Detail = $FailureDetail; Value = @() }
    }
    $value = Get-ConfMember -InputObject $answer -Name 'value'
    if ($value -isnot [System.Collections.IList]) { return [pscustomobject]@{ Reason = 'engine-error'; Detail = 'read-shape'; Value = @() } }
    $nextLink = Get-ConfMember -InputObject $answer -Name 'nextLink'
    if ($null -ne $nextLink -and -not ($nextLink -is [string] -and $nextLink.Length -eq 0)) { return [pscustomobject]@{ Reason = 'engine-error'; Detail = 'paged'; Value = @() } }
    [pscustomobject]@{ Reason = ''; Detail = ''; Value = @($value) }
}

function Get-ConfCapability {
    # The value of a capability of a SKU row by name (ordinal), as a text; $null when the row has none.
    [CmdletBinding()]
    param([AllowNull()][object]$Row, [Parameter(Mandatory)][string]$Name)

    $list = Get-ConfMember -InputObject $Row -Name 'capabilities'
    if ($list -isnot [System.Collections.IList]) { return $null }
    foreach ($item in $list) {
        $itemName = Get-ConfMember -InputObject $item -Name 'name'
        if ($itemName -is [string] -and [string]::Equals($itemName, $Name, [System.StringComparison]::Ordinal)) {
            $value = Get-ConfMember -InputObject $item -Name 'value'
            if ($value -is [string]) { return $value }
            return $null
        }
    }
    $null
}

function Test-ConfRegionUnrestricted {
    # No restriction for the region: every restriction of the row is of the type Zone (the shell is not zonal); a restriction of any other type, a Location restriction among them, or one that is not an object, counts.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Row)

    $list = Get-ConfMember -InputObject $Row -Name 'restrictions'
    if ($null -eq $list) { return $true }
    if ($list -isnot [System.Collections.IList]) { return $false }
    foreach ($item in $list) {
        $type = Get-ConfMember -InputObject $item -Name 'type'
        if ($type -isnot [string] -or -not [string]::Equals($type, 'Zone', [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    $true
}

# ---- the option ----

function Test-ConfidentialOption {
    <#
    .SYNOPSIS
        Checks the options of the module confidential-twin by name (case-sensitive), type and range: {Valid, Reason, Detail, Key, Option}.

    .DESCRIPTION
        The only option is sizePattern, a regular expression for the size names (printable ASCII, 1 to 200 characters, a valid .NET expression); the default lives in the descriptor, so the option is required
        here (the orchestrator merges the defaults before it calls the module). A problem is unavailable(customer-config) with a Detail that names the option and never its value: options, unknown-option
        (Key is the shown name) and size-pattern-option. Option holds the checked value when Valid: SizePattern, a [regex] with a one-second match timeout.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Options)

    $refuse = { param([string]$Detail, [string]$Key = '') [pscustomobject]@{ Valid = $false; Reason = 'customer-config'; Detail = $Detail; Key = $Key; Option = $null } }
    if ($null -eq $Options) { $Options = [ordered]@{} }
    if ($Options -isnot [System.Collections.IDictionary]) { return (& $refuse 'options') }
    foreach ($key in $Options.Keys) {
        if ($key -isnot [string] -or -not $script:OptionSet.Contains($key)) { return (& $refuse 'unknown-option' (Get-ConfShownName -Name $key)) }
    }
    $pattern = Get-ConfEntry -Dictionary $Options -Name 'sizePattern'
    if (-not $pattern.Has -or $pattern.Value -isnot [string] -or -not [regex]::IsMatch($pattern.Value, $script:SizePatternShape, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return (& $refuse 'size-pattern-option' 'sizePattern') }
    try { $compiled = [regex]::new($pattern.Value, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant, $script:PatternTimeout) }
    catch [System.ArgumentException] { return (& $refuse 'size-pattern-option' 'sizePattern') }
    [pscustomobject]@{ Valid = $true; Reason = $null; Detail = $null; Key = ''; Option = [pscustomobject]@{ SizePattern = $compiled } }
}

# ---- the plan ----

function Get-ConfidentialShellPlan {
    <#
    .SYNOPSIS
        Picks the confidential size of a twin shell from the SKUs and the usages of the region: {State, Reason, Detail, Plan, SecurityProfile}.

    .DESCRIPTION
        State is complete with Plan {schemaVersion, region, size, vCpus, securityType} and SecurityProfile {securityType, secureBootEnabled, vTpmEnabled, osDiskSecurityEncryptionType}, or unavailable with the
        Reason customer-config (the options, the region word, the subscription of the context), region (no size qualifies), quota (the family row or the row cores leaves fewer vCPUs than the size needs;
        Detail family-quota, regional-quota or usage-missing), role (401 or 403) or engine-error (any other failure of a read; Detail paged, read-shape, skus-read-failed or usages-read-failed). Two GET
        calls at most: the SKUs and, when a size qualifies, the usages. A passed deadline raises ScanDeadlineExceeded unchanged.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Region,
        [AllowNull()][object]$Options
    )

    if (-not [regex]::IsMatch($Region, $script:RegionPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return (New-ConfResult -Reason 'region' -Detail 'region-word') }
    $check = Test-ConfidentialOption -Options $Options
    if (-not $check.Valid) { return (New-ConfResult -Reason $check.Reason -Detail $check.Detail) }
    $subscription = Get-ConfMember -InputObject $Context -Name 'SubscriptionId'
    if ($subscription -isnot [string] -or -not [regex]::IsMatch($subscription, $script:GuidPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return (New-ConfResult -Reason 'customer-config' -Detail 'subscription') }
    $pattern = $check.Option.SizePattern

    $skuUri = '/subscriptions/{0}/providers/Microsoft.Compute/skus?api-version={1}' -f $subscription, $script:SkuApiVersion
    $skus = Read-ConfList -Context $Context -Uri $skuUri -UriParameter @{ '$filter' = "location eq '$Region'" } -FailureDetail 'skus-read-failed'
    if ($skus.Reason.Length -gt 0) { return (New-ConfResult -Reason $skus.Reason -Detail $skus.Detail) }

    $candidate = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $skus.Value) {
        $type = Get-ConfMember -InputObject $row -Name 'resourceType'
        $name = Get-ConfMember -InputObject $row -Name 'name'
        $family = Get-ConfMember -InputObject $row -Name 'family'
        if ($type -isnot [string] -or -not [string]::Equals($type, 'virtualMachines', [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($name -isnot [string] -or $family -isnot [string] -or $family.Length -eq 0) { continue }
        $confidential = Get-ConfCapability -Row $row -Name $script:ConfidentialCapability
        if ($null -eq $confidential -or $confidential.Length -eq 0) { continue }
        if (-not (Test-ConfRegionUnrestricted -Row $row)) { continue }
        try { $isMatch = $pattern.IsMatch($name) }
        catch [System.Text.RegularExpressions.RegexMatchTimeoutException] { return (New-ConfResult -Reason 'customer-config' -Detail 'size-pattern-option') }
        if (-not $isMatch) { continue }
        $vCpu = ConvertTo-ConfCount -Value (Get-ConfCapability -Row $row -Name $script:VCpuCapability) -Text
        if ($null -eq $vCpu -or $vCpu -lt 1) { continue }
        $candidate.Add([pscustomobject]@{ Name = $name; Family = $family; VCpu = [long]$vCpu })
    }
    if ($candidate.Count -eq 0) { return (New-ConfResult -Reason 'region' -Detail 'no-size') }

    $best = $null
    foreach ($item in $candidate) {
        if ($null -eq $best -or $item.VCpu -lt $best.VCpu -or ($item.VCpu -eq $best.VCpu -and [string]::CompareOrdinal($item.Name, $best.Name) -lt 0)) { $best = $item }
    }

    $usageUri = '/subscriptions/{0}/providers/Microsoft.Compute/locations/{1}/usages?api-version={2}' -f $subscription, $Region, $script:UsageApiVersion
    $usages = Read-ConfList -Context $Context -Uri $usageUri -FailureDetail 'usages-read-failed'
    if ($usages.Reason.Length -gt 0) { return (New-ConfResult -Reason $usages.Reason -Detail $usages.Detail) }
    foreach ($usageName in @($best.Family, $script:RegionalUsage)) {
        $remaining = $null
        foreach ($usage in $usages.Value) {
            $nameObject = Get-ConfMember -InputObject $usage -Name 'name'
            $value = Get-ConfMember -InputObject $nameObject -Name 'value'
            if ($value -isnot [string] -or -not [string]::Equals($value, $usageName, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            $current = ConvertTo-ConfCount -Value (Get-ConfMember -InputObject $usage -Name 'currentValue')
            $limit = ConvertTo-ConfCount -Value (Get-ConfMember -InputObject $usage -Name 'limit')
            if ($null -ne $current -and $null -ne $limit) { $remaining = $limit - $current }
            break
        }
        if ($null -eq $remaining) { return (New-ConfResult -Reason 'quota' -Detail 'usage-missing') }
        if ($remaining -lt $best.VCpu) {
            $detail = $(if ([string]::Equals($usageName, $script:RegionalUsage, [System.StringComparison]::OrdinalIgnoreCase)) { 'regional-quota' } else { 'family-quota' })
            return (New-ConfResult -Reason 'quota' -Detail $detail)
        }
    }

    $plan = [pscustomobject][ordered]@{ schemaVersion = $script:PlanSchemaVersion; region = $Region; size = $best.Name; vCpus = [int]$best.VCpu; securityType = $script:SecurityType }
    $securityProfile = [pscustomobject][ordered]@{ securityType = $script:SecurityType; secureBootEnabled = $true; vTpmEnabled = $true; osDiskSecurityEncryptionType = $script:OsDiskSecurityEncryptionType }
    New-ConfResult -Plan $plan -SecurityProfile $securityProfile
}

Export-ModuleMember -Function Get-ConfidentialShellPlan, Test-ConfidentialOption
