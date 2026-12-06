#Requires -Version 7.4

<#
.SYNOPSIS
    Native-first restore provider resolution, invocation, cleanup refs and the conversion of a provider result.

.DESCRIPTION
    One provider is chosen for each call and its script runs once. Resolve-RestorePlan orders the enabled restore rows native, open source,
    partner, then tier, then id (the kind comes from the descriptor and never from the id), skips a row for one of six reasons (disabled,
    not-implemented, maturity-planned, not-applicable, not-requested, lower-precedence), and when the manifest names a provider that is
    skipped it chooses none and never falls through to another. Invoke-RestoreProvider guards the source CELL group, runs the pre-flight of
    the chosen provider first (an unavailable one returns a result that created nothing), runs the provider once, and on a failure cleans
    what the call created a second time through the cleanup executor and raises the typed RestoreProviderError with the partial result.

    Add-RestoreCleanupRef records a resource that a provider is about to create (before the creation call, so the ref exists even when the
    call times out) and Set-RestoreCleanupProof adds a proof that only the creating call returns. A ref holds kind, resourceId,
    createdByRunId and scalar proof properties and nothing else.

    ConvertTo-RestoreModuleResult checks a provider result against restore-provider-result.schema.json first and turns it into a
    stage module result with the canonical restore measurements, the findings of the provider unchanged and no finding of its own.

    The module loads no other module when it is imported. A function that needs ScanEngine.Common or DrPipeline.Common imports it in its
    own body from a path built from $PSScriptRoot, without -Force and without -Global, so a module that a test has already loaded keeps the
    mocks installed on it. Every comparison of a name, an id or a tag value is ordinal. Typed errors are thrown as an ErrorRecord whose
    FullyQualifiedErrorId is the name of the exception class, and none carries the content of a result, a proof or a service answer:

        RestoreProviderError          the provider failed; .Result is the partial restore-provider-result result, .Reason a token
        RestoreProviderResultInvalid  a restore-provider-result result is malformed; .Member is a JSON pointer to the member, never its content
        RestoreCleanupRefNotFound     Set-RestoreCleanupProof found no ref of that kind and id

    The module is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Typed errors: one exception class for each name, thrown inside an ErrorRecord whose id is exactly the name.
if (-not ('RestoreProviderError' -as [type])) {
    Add-Type -TypeDefinition @'
public class RestoreProviderError : System.Exception {
    public object Result { get; private set; }
    public string Reason { get; private set; }
    public RestoreProviderError(object result, string reason, string message) : base(message) { Result = result; Reason = reason; }
}
public class RestoreProviderResultInvalid : System.Exception {
    public string Member { get; private set; }
    public RestoreProviderResultInvalid(string member, string message) : base(message) { Member = member; }
}
public class RestoreCleanupRefNotFound : System.Exception { public RestoreCleanupRefNotFound(string message) : base(message) { } }
'@
}

# The typed errors of the cleanup path (checkpoint 4B). StatusCode is the HTTP status as an int, or null when the wrapper could not read one.
if (-not ('CleanupDeleteRefused' -as [type])) {
    Add-Type -TypeDefinition @'
public class CleanupDeleteRefused : System.Exception {
    public string Reason { get; private set; }
    public CleanupDeleteRefused(string reason, string message) : base(message) { Reason = reason; }
}
public class CleanupDeleteFailed : System.Exception {
    public object StatusCode { get; private set; }
    public string ServiceErrorCode { get; private set; }
    public CleanupDeleteFailed(object statusCode, string serviceErrorCode, string message) : base(message) { StatusCode = statusCode; ServiceErrorCode = serviceErrorCode; }
}
'@
}

$script:TokenPattern = '^[a-z0-9][a-z0-9-]{0,63}\z'
$script:ProviderKinds = [System.Collections.Generic.HashSet[string]]::new([string[]]@('native', 'oss', 'partner'), [System.StringComparer]::Ordinal)
$script:KindRank = @{ native = 0; oss = 1; partner = 2 }
# The prefix of a partner provider and the one deprecation warning for backupPartner: the text that Test-ExtensionSource of ManifestExtension.psm1 gives too
# (tests/unit/stage-framework/ManifestResolverParity.Tests.ps1 keeps the two equal).
$script:PartnerPrefix = 'partner:'
$script:PartnerDeprecationWarning = "'backupPartner' is deprecated, use 'backupProvider'"
$script:ResultSchemaText = $null
$script:ResultSchema = $null

# A provider script that Invoke-RestoreProvider runs sits inside the session state of this module, so $script: names the script scope of that
# provider script and not that of this module. The functions that a provider script calls (Add-RestoreCleanupRef, Set-RestoreCleanupProof and
# every helper of theirs) therefore read no module variable; the variables above belong to the functions that a driver calls.

function Get-ShownText {
    <#
    .SYNOPSIS
        A text with anything but printable ASCII shown as ?, cut at 100 characters, so a message never repeats an invisible character.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $shown = [regex]::Replace($Text, '[^\x20-\x7E]', '?')
    if ($shown.Length -gt 100) { $shown = $shown.Substring(0, 100) + '...' }
    $shown
}

function Get-RestoreMember {
    <#
    .SYNOPSIS
        A member of a dictionary or of an object by name, or $null when it has none (a JSON round trip turns a dictionary into an object).
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function Get-RestoreMemberValue {
    <#
    .SYNOPSIS
        A member of a dictionary or of an object by name exactly as it is stored, or $null when it has none: an empty list stays an empty list and
        a list of one item stays a list.

    .DESCRIPTION
        Get-RestoreMember hands its value back through the pipeline, which unrolls a list: an empty list arrives as $null and a list of one item as the
        item. A value that is then checked for its type, compared or copied passes for what it is not (a list of one item that holds the run id passes
        for the run id) or loses its shape. This function wraps the value in an array of one element, the unary comma, and it is that wrapper that the
        pipeline unrolls, so the caller gets the value itself. Do not put the call in @(): a list would come back inside a list. Use Get-RestoreMember
        only where a list in the place of the member is of no concern (a cast to [string], the step from an object to its child object, a list that
        is walked item by item and checked item by item).
    #>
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

function Get-RestoreMemberName {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$InputObject)

    if ($null -eq $InputObject) { return [string[]]@() }
    if ($InputObject -is [System.Collections.IDictionary]) { return [string[]]@($InputObject.Keys | ForEach-Object { [string]$_ }) }
    [string[]]@($InputObject.PSObject.Properties | ForEach-Object { $_.Name })
}

function Assert-RestoreNotSourceGroup {
    <#
    .SYNOPSIS
        Assert-NotSourceCellRg of DrPipeline.Common, which this function imports into its own scope only, so nothing of the lib stays visible in
        the scope of this module and a handler or a provider that forgot its own import is never hidden by an import of the module.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$TwinRg,
        [Parameter(Mandatory)][AllowEmptyString()][string]$SourceCellRg
    )

    Import-Module -Name (Join-Path $PSScriptRoot 'DrPipeline.Common.psm1') -Scope Local -ErrorAction Stop
    Assert-NotSourceCellRg -TwinRg $TwinRg -SourceCellRg $SourceCellRg
}

function ConvertTo-RestoreRedactedText {
    <#
    .SYNOPSIS
        ConvertTo-ScanRedactedMessage of ScanEngine.Common (a text that is masked and cut at 300 characters), imported into the scope of this
        function only.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][AllowEmptyString()][string]$Text)

    Import-Module -Name (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1') -Scope Local -ErrorAction Stop
    ConvertTo-ScanRedactedMessage -Text $Text
}

function New-RestoreCleanupContext {
    <#
    .SYNOPSIS
        Get-ScanCleanupContext of ScanEngine.Common: a copy of the context with a fresh deadline, imported into the scope of this function only.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][int]$BudgetSeconds
    )

    Import-Module -Name (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1') -Scope Local -ErrorAction Stop
    Get-ScanCleanupContext -Context $Context -BudgetSeconds $BudgetSeconds
}

function Invoke-RestoreAzRest {
    <#
    .SYNOPSIS
        Invoke-ScanAzRest of ScanEngine.Common, the one Azure door, imported into the scope of this function only. The errors it raises
        (ScanAzRestFailed, ScanDeadlineExceeded, ScanAzRestRefused) pass through unchanged.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$Method
    )

    Import-Module -Name (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1') -Scope Local -ErrorAction Stop
    Invoke-ScanAzRest -Context $Context -Uri $Uri -Method $Method
}

function Get-RestoreProviderRoot {
    <#
    .SYNOPSIS
        The default folder of the provider scripts: an absolute path built from the folder of this module, never from the working directory.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ([string]::IsNullOrEmpty($PSScriptRoot)) { throw [System.InvalidOperationException]::new('RestoreProvider was not loaded from a file, so it cannot find its provider folder.') }
    [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' 'stage-modules' 'restore'))
}

function ConvertTo-RestoreOrderedObject {
    <#
    .SYNOPSIS
        A shallow copy of a dictionary or an object as an ordered custom object, so a member can be added to it.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$InputObject)

    $copy = [ordered]@{}
    # Each member is read where it is stored and not through a function: a value that comes back from a function loses an empty list and unrolls a
    # list of one item (restoredRefs, cleanupRefs, measurements and findings are lists).
    foreach ($name in (Get-RestoreMemberName -InputObject $InputObject)) {
        if ($InputObject -is [System.Collections.IDictionary]) { $copy[$name] = $InputObject[$name] }
        else { $copy[$name] = $InputObject.PSObject.Properties[$name].Value }
    }
    [pscustomobject]$copy
}

function ConvertTo-RestoreInstant {
    <#
    .SYNOPSIS
        A date and time from a [datetime] of any kind (one of unspecified kind is read as UTC), a [datetimeoffset] or an ISO 8601 text, as
        UTC, or $null when the value is none of these. ConvertFrom-Json turns an ISO text into a [datetime] and loses its text.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc) }
        return $Value.ToUniversalTime()
    }
    if ($Value -is [datetimeoffset]) { return $Value.UtcDateTime }
    if ($Value -is [string]) {
        $parsed = [datetimeoffset]::MinValue
        $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        if ([datetimeoffset]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) { return $parsed.UtcDateTime }
    }
    $null
}

function Format-RestoreInstant {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Value)

    $Value.ToUniversalTime().ToString('yyyy-MM-dd\THH:mm:ss.FFFFFFF\Z', [System.Globalization.CultureInfo]::InvariantCulture)
}

# ---- resolution ----

function Get-RestoreSourceValue {
    <#
    .SYNOPSIS
        The backup source of a manifest as the value that a descriptor lists: backupProvider as it is; a lone backupPartner as partner:<value> with the deprecation warning
        ('backupPartner' is deprecated, use 'backupProvider'); both fields, when backupProvider is exactly partner:<backupPartner>, as backupProvider with the same one warning; and an error that
        names both fields when neither is given, or when both are given and backupProvider is not partner:<backupPartner>.

    .DESCRIPTION
        The pair is compared as the manifest validator compares it (Test-ExtensionSource): backupProvider against the text 'partner:' followed by backupPartner, with an
        ordinal Equals and never -ceq, which ignores a zero-width space and a soft hyphen. A field is given when it is a string that is not blank; a blank, empty, null or other field is read as
        absent, and no value is checked for being a good id or a listed provider (the validator does that, and a source that no descriptor lists is skipped as not-applicable).
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object]$Manifest,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Warning
    )

    $source = Get-RestoreMember -InputObject (Get-RestoreMember -InputObject $Manifest -Name 'spec') -Name 'source'
    $provider = Get-RestoreMemberValue -InputObject $source -Name 'backupProvider'
    $partner = Get-RestoreMemberValue -InputObject $source -Name 'backupPartner'
    $hasProvider = ($provider -is [string]) -and -not [string]::IsNullOrWhiteSpace($provider)
    $hasPartner = ($partner -is [string]) -and -not [string]::IsNullOrWhiteSpace($partner)
    if (-not $hasProvider -and -not $hasPartner) {
        throw [System.ArgumentException]::new('The manifest names no backup source: neither spec.source.backupProvider nor spec.source.backupPartner is set. Set spec.source.backupProvider.', 'Manifest')
    }
    if ($hasProvider -and $hasPartner) {
        if (-not [string]::Equals($provider, ($script:PartnerPrefix + $partner), [System.StringComparison]::Ordinal)) {
            throw [System.ArgumentException]::new("spec.source.backupProvider and spec.source.backupPartner disagree: when both are given, backupProvider has to be 'partner:<backupPartner>'. Keep spec.source.backupProvider; backupPartner is deprecated.", 'Manifest')
        }
        $Warning.Add($script:PartnerDeprecationWarning)
        return $provider
    }
    if ($hasPartner) {
        $Warning.Add($script:PartnerDeprecationWarning)
        return ($script:PartnerPrefix + $partner)
    }
    $provider
}

function Get-RestoreCandidateKind {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Descriptor)

    if ($null -eq $Descriptor) { return $null }
    $native = Get-RestoreMemberValue -InputObject $Descriptor -Name 'native'
    if ($native -is [bool] -and $native) { return 'native' }
    # Get-RestoreMember on purpose: an empty list for a licence is no licence, and the reader of a value as it is stored would make such a tool an open-source one.
    if ($native -is [bool] -and $null -ne (Get-RestoreMember -InputObject $Descriptor -Name 'licence')) { return 'oss' }
    'partner'
}

function Get-RestoreSkipReason {
    <#
    .SYNOPSIS
        Why a candidate row cannot be chosen (one of five reasons, in this order), or $null when it can.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Candidate,
        [AllowNull()][string]$Explicit,
        [Parameter(Mandatory)][string]$SourceValue
    )

    $row = $Candidate.Row
    $descriptor = $Candidate.Descriptor
    $enabled = Get-RestoreMemberValue -InputObject $row -Name 'enabled'
    if ($enabled -isnot [bool] -or -not $enabled) {
        $rowReason = Get-RestoreMemberValue -InputObject $row -Name 'reason'
        if ($rowReason -is [string] -and [string]::Equals($rowReason, 'maturity-planned', [System.StringComparison]::Ordinal)) { return 'maturity-planned' }
        return 'disabled'
    }
    if ($null -eq $descriptor) { return 'not-implemented' }
    # Get-RestoreMember on purpose: a maturity that is a list that holds planned blocks the descriptor, and the reader of a value as it is stored would let it through.
    $maturity = Get-RestoreMember -InputObject $descriptor -Name 'maturity'
    if ($maturity -is [string] -and [string]::Equals($maturity, 'planned', [System.StringComparison]::Ordinal)) { return 'maturity-planned' }
    $scriptName = Get-RestoreMemberValue -InputObject (Get-RestoreMember -InputObject $descriptor -Name 'implementation') -Name 'script'
    if ($scriptName -isnot [string] -or [string]::IsNullOrEmpty($scriptName)) { return 'not-implemented' }
    if (-not [string]::IsNullOrEmpty($Explicit) -and -not [string]::Equals($Candidate.Id, $Explicit, [System.StringComparison]::Ordinal)) { return 'not-requested' }
    foreach ($prerequisite in @(Get-RestoreMember -InputObject $descriptor -Name 'prerequisites')) {
        $prerequisiteId = Get-RestoreMemberValue -InputObject $prerequisite -Name 'id'
        if ($prerequisiteId -isnot [string] -or -not [string]::Equals($prerequisiteId, 'backup-provider', [System.StringComparison]::Ordinal)) { continue }
        foreach ($value in @(Get-RestoreMember -InputObject $prerequisite -Name 'values')) {
            if ($value -is [string] -and [string]::Equals($value, $SourceValue, [System.StringComparison]::Ordinal)) { return $null }
        }
    }
    'not-applicable'
}

function Resolve-RestorePlan {
    <#
    .SYNOPSIS
        Chooses the one restore provider of a call and says why each other row was skipped.

    .DESCRIPTION
        Returns {chosen, chosenKind, skipped[{id, reason}], warnings[]}; chosen is the id of the provider or $null, and chosenKind is its
        kind (native, oss or partner) from the descriptor, which Invoke-RestoreProvider needs for the result of a failed call. The
        candidates are the rows of the stage restore ordered native, open source (native false with a licence), partner, then tier, then
        id, all ordinal. A row is skipped as disabled, maturity-planned, not-implemented, not-requested (the manifest names another
        provider), not-applicable (the backup source is not among the values of the descriptor prerequisite backup-provider, and a
        descriptor with no such prerequisite applies to no source) or lower-precedence (eligible, after the chosen one). A provider that
        the manifest names in spec.restore and that is skipped gives chosen $null and never falls through to another.

        The backup source is read first (Get-RestoreSourceValue): spec.source.backupProvider as it is, or the deprecated spec.source.backupPartner as partner:<id>. When both are given,
        backupProvider has to be exactly partner:<backupPartner> (the rule of the manifest validator), and the plan then carries the one warning that a lone backupPartner
        gives too: 'backupPartner' is deprecated, use 'backupProvider'. An ArgumentException that names both fields is thrown when neither is given, and when both are given and disagree.

    .PARAMETER Manifest
        The manifest document: spec.source.backupProvider or backupPartner (or both, when they name the same partner), and spec.restore.provider.

    .PARAMETER Profile
        The rows of the stage profile ({id, stage, enabled, mode, required, options, source, reason}).

    .PARAMETER Descriptor
        The descriptors of the catalog; a row with none is skipped as not-implemented.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidAssignmentToAutomaticVariable', '', Justification = 'The name of the parameter is pinned by the restore-provider contract.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Manifest,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Profile,
        [object[]]$Descriptor = @()
    )

    $warning = [System.Collections.Generic.List[string]]::new()
    $sourceValue = Get-RestoreSourceValue -Manifest $Manifest -Warning $warning
    # Get-RestoreMember on purpose: a provider that the manifest names as a list of one text keeps its name. Read as it is stored, that list would be no name, and
    # the plan would choose another provider for a manifest that named one (a provider that is named never falls through to another).
    $explicitValue = Get-RestoreMember -InputObject (Get-RestoreMember -InputObject (Get-RestoreMember -InputObject $Manifest -Name 'spec') -Name 'restore') -Name 'provider'
    $explicit = if ($explicitValue -is [string] -and -not [string]::IsNullOrWhiteSpace($explicitValue)) { $explicitValue } else { $null }

    $descriptorById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($item in @($Descriptor)) {
        $descriptorId = Get-RestoreMemberValue -InputObject $item -Name 'id'
        if ($descriptorId -is [string] -and -not $descriptorById.ContainsKey($descriptorId)) { $descriptorById[$descriptorId] = $item }
    }

    $candidates = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($row in @($Profile)) {
        $stage = Get-RestoreMemberValue -InputObject $row -Name 'stage'
        if ($stage -isnot [string] -or -not [string]::Equals($stage, 'restore', [System.StringComparison]::Ordinal)) { continue }
        $id = Get-RestoreMemberValue -InputObject $row -Name 'id'
        if ($id -isnot [string] -or [string]::IsNullOrEmpty($id)) { continue }
        if (-not $seen.Add($id)) {
            $warning.Add(("The profile holds the restore row '{0}' more than once; the first one is used." -f (Get-ShownText -Text $id)))
            continue
        }
        $descriptorOfRow = $null
        $null = $descriptorById.TryGetValue($id, [ref]$descriptorOfRow)
        $kind = Get-RestoreCandidateKind -Descriptor $descriptorOfRow
        $tier = Get-RestoreMemberValue -InputObject $descriptorOfRow -Name 'tier'
        $candidates.Add([pscustomobject]@{
                Row        = $row
                Id         = $id
                Descriptor = $descriptorOfRow
                Kind       = $kind
                Rank       = $(if ($null -ne $kind) { $script:KindRank[$kind] } else { 3 })
                Tier       = $(if ($tier -is [string]) { $tier } else { 'P9' })
            })
    }
    $comparison = [System.Comparison[object]] {
        param($left, $right)
        $byRank = $left.Rank.CompareTo($right.Rank)
        if ($byRank -ne 0) { return $byRank }
        $byTier = [string]::CompareOrdinal($left.Tier, $right.Tier)
        if ($byTier -ne 0) { return $byTier }
        [string]::CompareOrdinal($left.Id, $right.Id)
    }
    $candidates.Sort($comparison)

    $chosen = $null
    $skipped = [System.Collections.Generic.List[object]]::new()
    foreach ($candidate in $candidates) {
        $reason = Get-RestoreSkipReason -Candidate $candidate -Explicit $explicit -SourceValue $sourceValue
        if ($null -eq $reason) {
            if ($null -eq $chosen) { $chosen = $candidate; continue }
            $reason = 'lower-precedence'
        }
        $skipped.Add([pscustomobject]@{ id = $candidate.Id; reason = $reason })
    }

    if ($null -ne $explicit -and -not $seen.Contains($explicit)) {
        if ($explicit -cmatch $script:TokenPattern) { $skipped.Add([pscustomobject]@{ id = $explicit; reason = 'not-implemented' }) }
        else { $warning.Add('spec.restore.provider is not a valid provider id, so no provider was chosen.') }
    }

    [pscustomobject]@{
        chosen     = $(if ($null -ne $chosen) { $chosen.Id } else { $null })
        chosenKind = $(if ($null -ne $chosen) { $chosen.Kind } else { $null })
        skipped    = @($skipped)
        warnings   = @($warning)
    }
}

# ---- cleanup refs ----

function Assert-RestoreProof {
    <#
    .SYNOPSIS
        Refuses a proof that holds anything but scalars under a key that is an identifier and is not one of the three core members. The
        message names the key and the rule and never the value.
    #>
    [CmdletBinding()]
    param([AllowNull()][hashtable]$Proof)

    if ($null -eq $Proof) { return }
    foreach ($key in @($Proof.Keys)) {
        $shown = Get-ShownText -Text ([string]$key)
        if ($key -isnot [string] -or $key -cnotmatch '^[A-Za-z][A-Za-z0-9_]{0,63}\z') {
            throw [System.ArgumentException]::new("The proof key '$shown' is not an identifier (^[A-Za-z][A-Za-z0-9_]{0,63}).", 'Proof')
        }
        foreach ($reserved in @('kind', 'resourceId', 'createdByRunId')) {
            if ([string]::Equals($key, $reserved, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw [System.ArgumentException]::new("The proof key '$shown' is a member of the ref itself (kind, resourceId or createdByRunId) and cannot be a proof.", 'Proof')
            }
        }
        $value = $Proof[$key]
        if ($value -is [string]) {
            if ($value.Length -gt 256) { throw [System.ArgumentException]::new("The proof value of '$shown' is longer than 256 characters.", 'Proof') }
            continue
        }
        if ($value -is [bool]) { continue }
        $isNumber = $value -is [byte] -or $value -is [sbyte] -or $value -is [int16] -or $value -is [uint16] -or $value -is [int32] -or $value -is [uint32] -or $value -is [int64] -or $value -is [decimal]
        if ($value -is [double] -or $value -is [single]) { $isNumber = -not ([double]::IsNaN([double]$value) -or [double]::IsInfinity([double]$value)) }
        if (-not $isNumber) {
            throw [System.ArgumentException]::new("The proof value of '$shown' is not a string, a finite number or a boolean.", 'Proof')
        }
    }
}

function Get-RestoreCleanupRefList {
    <#
    .SYNOPSIS
        The Restore member of a context, checked to hold a list of cleanup refs; a message names the member that is missing.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $runId = Get-RestoreMemberValue -InputObject $Context -Name 'RunId'
    if ($runId -isnot [string] -or [string]::IsNullOrEmpty($runId)) { throw [System.ArgumentException]::new('The context has no RunId, so a cleanup ref cannot say which run created it.', 'Context') }
    $restore = Get-RestoreMember -InputObject $Context -Name 'Restore'
    if ($null -eq $restore -or $null -eq $restore.PSObject.Properties['CleanupRefs']) {
        throw [System.ArgumentException]::new('The context has no Restore.CleanupRefs list.', 'Context')
    }
    $restore
}

function Add-RestoreCleanupRef {
    <#
    .SYNOPSIS
        Records a resource that a provider is about to create, so the ref exists even when the creation call times out.

    .DESCRIPTION
        Appends {kind, resourceId, createdByRunId} to Context.Restore.CleanupRefs, createdByRunId being the run id of the context, and the
        proof properties of -Proof after them in key order; returns the ref. A proof holds scalars only: a string of at most 256
        characters, a finite number or a boolean, under a key that is an identifier and not kind, resourceId or createdByRunId (in any
        letter case). Everything is checked before anything is changed, so a refused call leaves the context as it was. Nothing is
        de-duplicated and no Azure is called.

    .PARAMETER Kind
        The cleanup handler of the ref: lower case, digits and single dashes, starting with a letter.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9]*(-[a-z0-9]+)*\z', Options = 'None')][string]$Kind,
        [Parameter(Mandatory)][string]$ResourceId,
        [hashtable]$Proof
    )

    $restore = Get-RestoreCleanupRefList -Context $Context
    Assert-RestoreProof -Proof $Proof
    $ref = [ordered]@{ kind = $Kind; resourceId = $ResourceId; createdByRunId = [string]$Context.RunId }
    if ($null -ne $Proof) {
        [string[]]$keys = @($Proof.Keys)
        [System.Array]::Sort($keys, [System.StringComparer]::Ordinal)
        foreach ($key in $keys) { $ref[$key] = $Proof[$key] }
    }
    $entry = [pscustomobject]$ref
    $refs = $restore.CleanupRefs
    if ($refs -is [System.Collections.IList] -and -not $refs.IsFixedSize -and -not $refs.IsReadOnly) { $null = $refs.Add($entry) }
    else { $restore.CleanupRefs = @(@($refs) + @($entry)) }
    $entry
}

function Set-RestoreCleanupProof {
    <#
    .SYNOPSIS
        Adds a proof that only the creating call returns (a job id) to a cleanup ref that is already recorded.

    .DESCRIPTION
        Finds the ref of Context.Restore.CleanupRefs with the same kind (ordinal) and the same resource id (ordinal, without regard to
        letter case, as Azure compares ids), sets each proof property on it, and returns it. The same proof set twice changes nothing. A
        ref that was never recorded raises RestoreCleanupRefNotFound and creates nothing; a refused proof changes nothing.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9]*(-[a-z0-9]+)*\z', Options = 'None')][string]$Kind,
        [Parameter(Mandatory)][string]$ResourceId,
        [Parameter(Mandatory)][hashtable]$Proof
    )

    $restore = Get-RestoreCleanupRefList -Context $Context
    Assert-RestoreProof -Proof $Proof
    $match = $null
    foreach ($candidate in @($restore.CleanupRefs)) {
        $candidateKind = Get-RestoreMemberValue -InputObject $candidate -Name 'kind'
        $candidateId = Get-RestoreMemberValue -InputObject $candidate -Name 'resourceId'
        if ($candidateKind -is [string] -and $candidateId -is [string] -and [string]::Equals($candidateKind, $Kind, [System.StringComparison]::Ordinal) -and [string]::Equals($candidateId, $ResourceId, [System.StringComparison]::OrdinalIgnoreCase)) {
            $match = $candidate
            break
        }
    }
    if ($null -eq $match) {
        $exception = [RestoreCleanupRefNotFound]::new("No cleanup ref of the kind '$Kind' with that resource id was recorded, so no proof was set.")
        throw [System.Management.Automation.ErrorRecord]::new($exception, 'RestoreCleanupRefNotFound', [System.Management.Automation.ErrorCategory]::ObjectNotFound, $null)
    }
    [string[]]$keys = @($Proof.Keys)
    [System.Array]::Sort($keys, [System.StringComparer]::Ordinal)
    foreach ($key in $keys) {
        if ($match -is [System.Collections.IDictionary]) { $match[$key] = $Proof[$key] }
        else { Add-Member -InputObject $match -NotePropertyName $key -NotePropertyValue $Proof[$key] -Force }
    }
    $match
}

# ---- invocation ----

function New-RestoreResolution {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Plan)

    $skipped = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @(Get-RestoreMember -InputObject $Plan -Name 'skipped')) {
        if ($null -eq $entry) { continue }
        $skipped.Add([pscustomobject]@{ id = [string](Get-RestoreMember -InputObject $entry -Name 'id'); reason = [string](Get-RestoreMember -InputObject $entry -Name 'reason') })
    }
    [pscustomobject]@{ chosen = [string](Get-RestoreMember -InputObject $Plan -Name 'chosen'); skipped = $skipped.ToArray() }
}

function New-RestorePartialResult {
    <#
    .SYNOPSIS
        A restore-provider-result result for a call that did not run or did not complete: no recovery point, no timing, no restored ref.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ProviderId,
        [Parameter(Mandatory)][string]$ProviderKind,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Check,
        [Parameter(Mandatory)][pscustomobject]$Resolution,
        [AllowNull()][object]$Failure = $null,
        [AllowEmptyCollection()][object[]]$CleanupRef = @()
    )

    $result = [ordered]@{
        provider       = [pscustomobject]@{ id = $ProviderId; version = 'unknown'; kind = $ProviderKind }
        recoveryPoint  = $null
        requestedAt    = $null
        jobStartedAt   = $null
        jobCompletedAt = $null
        dataReadyAt    = $null
        restoredRefs   = @()
        cleanupRefs    = @($CleanupRef)
    }
    if ($null -ne $Failure) { $result['failure'] = $Failure }
    $result['preflight'] = [pscustomobject]@{ checks = @($Check) }
    $result['resolution'] = $Resolution
    $result['cost'] = [pscustomobject]@{}
    [pscustomobject]$result
}

function ConvertTo-RestorePreflightCheck {
    <#
    .SYNOPSIS
        The checks that a provider's -Preflight answered, normalized to {id, state, reason}, or $null when the answer is not one object
        with a list of well-formed checks.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()][object[]]$Answer)

    if ($null -eq $Answer -or @($Answer).Count -ne 1 -or $null -eq $Answer[0]) { return $null }
    $names = [System.Collections.Generic.HashSet[string]]::new([string[]]@(Get-RestoreMemberName -InputObject $Answer[0]), [System.StringComparer]::Ordinal)
    if (-not $names.Contains('checks')) { return $null }
    $answerChecks = Get-RestoreMember -InputObject $Answer[0] -Name 'checks'
    $normalized = [System.Collections.Generic.List[object]]::new()
    if ($null -ne $answerChecks) {
        foreach ($check in $answerChecks) {
            $id = Get-RestoreMemberValue -InputObject $check -Name 'id'
            $state = Get-RestoreMemberValue -InputObject $check -Name 'state'
            if ($id -isnot [string] -or $id -cnotmatch $script:TokenPattern) { return $null }
            if ($state -isnot [string]) { return $null }
            if ([string]::Equals($state, 'pass', [System.StringComparison]::Ordinal)) {
                $normalized.Add([pscustomobject]@{ id = $id; state = 'pass'; reason = $null })
                continue
            }
            if (-not [string]::Equals($state, 'unavailable', [System.StringComparison]::Ordinal)) { return $null }
            $reason = Get-RestoreMemberValue -InputObject $check -Name 'reason'
            $normalized.Add([pscustomobject]@{ id = $id; state = 'unavailable'; reason = $(if ($reason -is [string] -and -not [string]::IsNullOrEmpty($reason)) { $reason } else { 'unspecified' }) })
        }
    }
    , $normalized.ToArray()
}

function ConvertTo-RestoreOptionTable {
    <#
    .SYNOPSIS
        The options of spec.restore as the hashtable that a provider script takes, or an empty one.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()][object]$Options)

    $table = @{}
    if ($null -eq $Options -or $Options -is [string] -or $Options -is [System.Array]) { return $table }
    # Each option is read where it is stored and not through a function, so a list that is an option stays a list for the provider.
    foreach ($name in (Get-RestoreMemberName -InputObject $Options)) {
        if ($Options -is [System.Collections.IDictionary]) { $table[$name] = $Options[$name] }
        else { $table[$name] = $Options.PSObject.Properties[$name].Value }
    }
    $table
}

function New-RestoreProviderError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Result,
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$ProviderId
    )

    $exception = [RestoreProviderError]::new($Result, $Reason, "The restore provider '$ProviderId' did not complete: $Reason.")
    [System.Management.Automation.ErrorRecord]::new($exception, 'RestoreProviderError', [System.Management.Automation.ErrorCategory]::OperationStopped, $null)
}

function Get-RestoreCleanupKey {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Ref)

    # The executor names a ref that it refuses by the text of its kind and of its resource id (a list is its items joined by a space, an empty list is empty).
    # The key is made of that same text, and each member is read as it is stored: Get-RestoreMember would turn an empty list into nothing, the text of nothing
    # is $null and not '', so the key of a ref whose resourceId is an empty list would fail on it. A ref that the key cannot find again is lost from the result.
    $kind = Get-RestoreMemberValue -InputObject $Ref -Name 'kind'
    $id = Get-RestoreMemberValue -InputObject $Ref -Name 'resourceId'
    ('{0}|{1}' -f [string]$kind, ([string]$id).ToUpperInvariant())
}

function Invoke-RestoreProviderCleanup {
    <#
    .SYNOPSIS
        The second line of defence after a provider failure: the cleanup executor for every ref recorded so far, and the refs that it
        could not remove.
    #>
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [AllowNull()][AllowEmptyCollection()][object[]]$ResultRef = @()
    )

    $refs = [System.Collections.Generic.List[object]]::new()
    $cleanupRefs = [System.Collections.Generic.List[object]]::new()
    $keys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $adoptedKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $recorded = Get-RestoreMember -InputObject (Get-RestoreMember -InputObject $Context -Name 'Restore') -Name 'CleanupRefs'
    foreach ($ref in @($recorded) + @($ResultRef)) {
        if ($null -eq $ref) { continue }
        $key = Get-RestoreCleanupKey -Ref $ref
        if (-not $keys.Add($key)) { continue }
        $refs.Add($ref)
        if ([bool](Get-RestoreMemberValue -InputObject $ref -Name 'adopted')) { $null = $adoptedKeys.Add($key) }
        else { $cleanupRefs.Add($ref) }
    }
    if ($refs.Count -eq 0) { return , @() }
    $failedKeys = $null
    if ($cleanupRefs.Count -gt 0) {
        try {
            $outcome = Invoke-RestoreCleanup -CleanupRefs $cleanupRefs.ToArray() -Context $Context -Confirm:$false
            $failedKeys = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($entry in @(Get-RestoreMember -InputObject $outcome -Name 'failed')) { $null = $failedKeys.Add((Get-RestoreCleanupKey -Ref $entry)) }
        }
        catch {
            # An executor that cannot run leaves every ref it was given where it was, so none is dropped from the result.
            $failedKeys = $null
        }
    }
    if ($cleanupRefs.Count -eq 0) { return , @($refs.ToArray()) }
    if ($null -eq $failedKeys) { return , $refs.ToArray() }
    , @($refs | Where-Object { $adoptedKeys.Contains((Get-RestoreCleanupKey -Ref $_)) -or $failedKeys.Contains((Get-RestoreCleanupKey -Ref $_)) })
}

function Invoke-RestoreProvider {
    <#
    .SYNOPSIS
        Runs the one provider that Resolve-RestorePlan chose and returns its restore-provider-result result.

    .DESCRIPTION
        Refuses a Context.TwinRg or Context.SourceCellRg that is not a text (a list, a number, a boolean, an object, nothing, an empty or blank text)
        with an ArgumentException that names the member and never its value, and then calls Assert-NotSourceCellRg: nothing runs before those two.
        The provider receives the caller-owned context for both the pre-flight and the body, so a context mutation such as a deadline hook
        remains visible to the provider and an explicit plan marker cannot be silently upgraded to a run.
        Runs the pre-flight of the provider (-Preflight, answering {checks[]}) before the provider itself; a
        check that is unavailable, and a pre-flight that throws or answers something else (check-error), returns a result with the
        pre-flight, no recovery point, no timing and no ref, and the provider is never run. Otherwise it runs the provider once with the
        options of spec.restore and adds the resolution of the plan to the result. A second provider is never invoked. When the provider
        throws or returns a failure, the refs recorded so far (and those of the result) go through the cleanup executor a second line of
        defence: a ref that the provider already removed is skipped there), and RestoreProviderError is raised with the partial result,
        its failure {reason, detail} (the detail redacted) and the refs that could not be removed in cleanupRefs. No deadline is set.

    .PARAMETER Plan
        The output of Resolve-RestorePlan: chosen (the provider id, the script name without .ps1) and chosenKind.

    .PARAMETER ProviderRoot
        The folder of the provider scripts. The default is an absolute path derived from the folder of this module, never the working
        directory.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Plan,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [string]$ProviderRoot
    )

    # The guard compares two texts, so each group has to be text. A cast turns a list of one item into its item and a list of two into one text that no group
    # equals (the guard would let the source group through inside it), and it makes some text of a number or an object. The message names the member, never its value.
    $groupText = @{}
    foreach ($groupName in 'TwinRg', 'SourceCellRg') {
        $group = Get-RestoreMemberValue -InputObject $Context -Name $groupName
        if ($group -isnot [string] -or [string]::IsNullOrWhiteSpace($group)) {
            throw [System.ArgumentException]::new("The context has no $groupName that is text, so the source CELL guard cannot compare it.", 'Context')
        }
        $groupText[$groupName] = $group
    }
    Assert-RestoreNotSourceGroup -TwinRg $groupText['TwinRg'] -SourceCellRg $groupText['SourceCellRg']

    $chosen = Get-RestoreMemberValue -InputObject $Plan -Name 'chosen'
    if ($chosen -isnot [string] -or $chosen -cnotmatch $script:TokenPattern) {
        throw [System.ArgumentException]::new('The plan names no provider to run: Plan.chosen is not a provider id.', 'Plan')
    }
    $kind = Get-RestoreMemberValue -InputObject $Plan -Name 'chosenKind'
    if ($kind -isnot [string] -or -not $script:ProviderKinds.Contains($kind)) {
        throw [System.ArgumentException]::new('The plan does not say what kind the chosen provider is: Plan.chosenKind is not native, oss or partner.', 'Plan')
    }
    $resolution = New-RestoreResolution -Plan $Plan
    $adoptedCleanupRef = @(Get-RestoreMember -InputObject (Get-RestoreMember -InputObject $Context -Name 'Restore') -Name 'CleanupRefs' | Where-Object { $null -ne $_ })
    foreach ($entry in $adoptedCleanupRef) {
        if ($entry -is [System.Collections.IDictionary]) { $entry['adopted'] = $true }
        else { Add-Member -InputObject $entry -NotePropertyName 'adopted' -NotePropertyValue $true -Force }
    }

    $root = if ([string]::IsNullOrWhiteSpace($ProviderRoot)) { Get-RestoreProviderRoot } else { $PSCmdlet.GetUnresolvedProviderPathFromPSPath($ProviderRoot) }
    $scriptPath = Join-Path $root "$chosen.ps1"
    if (-not [System.IO.File]::Exists($scriptPath)) {
        $failure = [pscustomobject]@{ reason = 'not-implemented'; detail = 'The provider has no script in the provider folder.' }
        $partial = New-RestorePartialResult -ProviderId $chosen -ProviderKind $kind -Check @() -Resolution $resolution -Failure $failure -CleanupRef $adoptedCleanupRef
        throw (New-RestoreProviderError -Result $partial -Reason 'not-implemented' -ProviderId $chosen)
    }

    # The options are copied into a table member by member, so the member is read as it is stored: a list of one object is a list and not that object.
    $manifest = Get-RestoreMember -InputObject $Context -Name 'Manifest'
    $restore = Get-RestoreMember -InputObject (Get-RestoreMember -InputObject $manifest -Name 'spec') -Name 'restore'
    $options = ConvertTo-RestoreOptionTable -Options (Get-RestoreMemberValue -InputObject $restore -Name 'options')

    $checks = $null
    try { $checks = ConvertTo-RestorePreflightCheck -Answer @(& $scriptPath -Context $Context -Options $options -Preflight) }
    catch {
        # A pre-flight that throws is not an answer; its message is not kept, because it may hold what the provider read.
        $checks = $null
    }
    if ($null -eq $checks) { $checks = @([pscustomobject]@{ id = 'check-error'; state = 'unavailable'; reason = 'check-error' }) }
    foreach ($check in @($checks)) {
        if ([string]::Equals([string]$check.state, 'unavailable', [System.StringComparison]::Ordinal)) {
            return (New-RestorePartialResult -ProviderId $chosen -ProviderKind $kind -Check $checks -Resolution $resolution -CleanupRef $adoptedCleanupRef)
        }
    }

    $result = $null
    $detail = $null
    try {
        $output = @(& $scriptPath -Context $Context -Options $options)
        if ($output.Count -eq 1 -and $null -ne $output[0]) { $result = $output[0] }
        else { $detail = 'The provider did not return exactly one result.' }
    }
    catch { $detail = [string]$_.Exception.Message }

    $returnedFailure = if ($null -ne $result) { Get-RestoreMemberValue -InputObject $result -Name 'failure' } else { $null }
    if ($null -eq $detail -and $null -eq $returnedFailure) {
        if ($result -is [System.Collections.IDictionary]) { $result = ConvertTo-RestoreOrderedObject -InputObject $result }
        Add-Member -InputObject $result -NotePropertyName 'resolution' -NotePropertyValue $resolution -Force
        return $result
    }

    $reason = 'provider-error'
    if ($null -ne $returnedFailure) {
        $returnedReason = Get-RestoreMemberValue -InputObject $returnedFailure -Name 'reason'
        if ($returnedReason -is [string] -and $returnedReason -cmatch $script:TokenPattern) { $reason = $returnedReason }
        $detail = [string](Get-RestoreMember -InputObject $returnedFailure -Name 'detail')
    }
    $failure = [pscustomobject]@{ reason = $reason; detail = (ConvertTo-RestoreRedactedText -Text $detail) }
    $left = Invoke-RestoreProviderCleanup -Context $Context -ResultRef @(Get-RestoreMember -InputObject $result -Name 'cleanupRefs')
    if ($null -ne $result) {
        $partial = ConvertTo-RestoreOrderedObject -InputObject $result
        Add-Member -InputObject $partial -NotePropertyName 'failure' -NotePropertyValue $failure -Force
        Add-Member -InputObject $partial -NotePropertyName 'cleanupRefs' -NotePropertyValue @($left) -Force
        Add-Member -InputObject $partial -NotePropertyName 'resolution' -NotePropertyValue $resolution -Force
    }
    else { $partial = New-RestorePartialResult -ProviderId $chosen -ProviderKind $kind -Check $checks -Resolution $resolution -Failure $failure -CleanupRef @($left) }
    throw (New-RestoreProviderError -Result $partial -Reason $reason -ProviderId $chosen)
}

# ---- conversion ----

function Get-RestoreResultSchema {
    <#
    .SYNOPSIS
        The text and the parsed form of restore-provider-result.schema.json, read once from the folder of this module.
    #>
    [CmdletBinding()]
    param()

    if ($null -eq $script:ResultSchemaText) {
        if ([string]::IsNullOrEmpty($PSScriptRoot)) { throw [System.InvalidOperationException]::new('RestoreProvider was not loaded from a file, so it cannot find its schema folder.') }
        $script:ResultSchemaText = [System.IO.File]::ReadAllText([System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' 'schema' 'restore-provider-result.schema.json')))
        $script:ResultSchema = ConvertFrom-Json -InputObject $script:ResultSchemaText
    }
    [pscustomobject]@{ Text = $script:ResultSchemaText; Schema = $script:ResultSchema }
}

function Test-RestoreSchemaNode {
    <#
    .SYNOPSIS
        Whether a JSON text is valid against one node of the restore-provider-result schema (the definitions of the schema stay available to it).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][object]$Node,
        [Parameter(Mandatory)][AllowEmptyString()][string]$InstanceJson
    )

    $schema = (Get-RestoreResultSchema).Schema
    $document = [ordered]@{ '$schema' = $schema.'$schema'; '$defs' = $schema.'$defs' }
    foreach ($property in $Node.PSObject.Properties) { $document[$property.Name] = $property.Value }
    [bool](Test-Json -Json $InstanceJson -Schema (ConvertTo-Json -InputObject $document -Depth 50 -Compress) -ErrorAction SilentlyContinue)
}

function Find-RestoreInvalidMember {
    <#
    .SYNOPSIS
        The JSON pointer of the member of a restore-provider-result result that fails the schema: the first missing required member, an unknown member (shown
        as ?, because its name is data), the first member that fails its own part of the schema, and for a list the first item that fails.
        Never the content of anything; / when no member alone explains the failure.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Result)

    $schema = (Get-RestoreResultSchema).Schema
    # The list of names comes through the pipeline, which turns an empty list into nothing: @() makes it a list again, and a collection cannot be built from nothing.
    $present = [System.Collections.Generic.HashSet[string]]::new([string[]]@(Get-RestoreMemberName -InputObject $Result), [System.StringComparer]::Ordinal)
    $known = [System.Collections.Generic.HashSet[string]]::new([string[]]@($schema.properties.PSObject.Properties.Name), [System.StringComparer]::Ordinal)
    foreach ($name in @($schema.required)) { if (-not $present.Contains($name)) { return "/$name" } }
    foreach ($name in $present) { if (-not $known.Contains($name)) { return '/?' } }
    foreach ($property in $schema.properties.PSObject.Properties) {
        if (-not $present.Contains($property.Name)) { continue }
        # A direct assignment: a value that came back from a function call would lose an empty list.
        if ($Result -is [System.Collections.IDictionary]) { $value = $Result[$property.Name] }
        else { $value = $Result.PSObject.Properties[$property.Name].Value }
        $valueJson = ConvertTo-Json -InputObject $value -Depth 20 -Compress
        if (Test-RestoreSchemaNode -Node $property.Value -InstanceJson $valueJson) { continue }
        $items = $property.Value.PSObject.Properties['items']
        if ($null -ne $items -and $value -is [System.Collections.IEnumerable] -and $value -isnot [string]) {
            $index = 0
            foreach ($item in $value) {
                if (-not (Test-RestoreSchemaNode -Node $items.Value -InstanceJson (ConvertTo-Json -InputObject $item -Depth 20 -Compress))) { return "/$($property.Name)/$index" }
                $index++
            }
        }
        return "/$($property.Name)"
    }
    '/'
}

function Copy-RestoreFlatObject {
    <#
    .SYNOPSIS
        A copy of a flat object (a finding, a measurement) with every member in its order and a date as its UTC text.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$InputObject)

    $copy = [ordered]@{}
    foreach ($name in (Get-RestoreMemberName -InputObject $InputObject)) {
        $value = Get-RestoreMember -InputObject $InputObject -Name $name
        $copy[$name] = if ($value -is [datetime] -or $value -is [datetimeoffset]) { Format-RestoreInstant -Value (ConvertTo-RestoreInstant -Value $value) } else { $value }
    }
    [pscustomobject]$copy
}

function New-RestoreMeasurement {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][object]$Value,
        [Parameter(Mandatory)][string]$Unit,
        [Parameter(Mandatory)][ValidateSet('platform', 'forge-timer')][string]$Source,
        [Parameter(Mandatory)][datetime]$ObservedAt
    )

    [pscustomobject][ordered]@{ name = $Name; value = $Value; unit = $Unit; source = $Source; observedAt = (Format-RestoreInstant -Value $ObservedAt) }
}

function ConvertTo-RestoreModuleResult {
    <#
    .SYNOPSIS
        Turns a restore provider result (the restore-provider-result contract) into a stage module result (the stage-result contract) of the stage restore.

    .DESCRIPTION
        Checks the result against restore-provider-result.schema.json first and raises RestoreProviderResultInvalid when it is not valid;
        the exception has the JSON pointer of the member in .Member and the message names that member and never its content, so nothing
        malformed is copied. The result has the canonical measurements restore.requested (forge-timer), restore.job.started and
        restore.job.completed (platform), restore.data.ready (forge-timer), restore.job.duration (platform, seconds),
        restore.recoverypoint.created (platform) and restore.recoverypoint.age (platform, seconds: the request time minus the creation
        time of the recovery point, left out when it would be negative): a time is ISO 8601 UTC text with the unit utc, an unknown time is
        left out and never guessed, and the measurements of the result itself follow, unchanged. The findings of the result are copied
        unchanged and in order and the conversion adds none of its own. A failure{reason, detail} becomes unavailable(<reason>) coverage,
        and a pre-flight with an unavailable check becomes unavailable(<id of the first one>); the failure wins when both are present.
        Without either, coverage is complete over one restore. There is no score. The input is not changed.

    .PARAMETER Mode
        gate or advisory, written into the result as it is.

    .PARAMETER Required
        Written into the result as it is.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Result,
        [ValidateSet('gate', 'advisory')][string]$Mode = 'gate',
        [bool]$Required = $false
    )

    $json = ConvertTo-Json -InputObject $Result -Depth 20 -Compress
    if (-not [bool](Test-Json -Json $json -Schema (Get-RestoreResultSchema).Text -ErrorAction SilentlyContinue)) {
        $member = Find-RestoreInvalidMember -Result $Result
        $exception = [RestoreProviderResultInvalid]::new($member, "The restore provider result is not valid against restore-provider-result.schema.json at '$member'.")
        throw [System.Management.Automation.ErrorRecord]::new($exception, 'RestoreProviderResultInvalid', [System.Management.Automation.ErrorCategory]::InvalidData, $null)
    }

    $provider = Get-RestoreMember -InputObject $Result -Name 'provider'
    $point = Get-RestoreMember -InputObject $Result -Name 'recoveryPoint'
    $requested = ConvertTo-RestoreInstant -Value (Get-RestoreMember -InputObject $Result -Name 'requestedAt')
    $jobStarted = ConvertTo-RestoreInstant -Value (Get-RestoreMember -InputObject $Result -Name 'jobStartedAt')
    $jobCompleted = ConvertTo-RestoreInstant -Value (Get-RestoreMember -InputObject $Result -Name 'jobCompletedAt')
    $dataReady = ConvertTo-RestoreInstant -Value (Get-RestoreMember -InputObject $Result -Name 'dataReadyAt')
    $created = ConvertTo-RestoreInstant -Value (Get-RestoreMember -InputObject $point -Name 'createdAt')

    $known = @(@($requested, $jobStarted, $jobCompleted, $dataReady) | Where-Object { $null -ne $_ } | Sort-Object)
    $now = [datetime]::UtcNow
    $startedAt = if ($null -ne $requested) { $requested } elseif ($known.Count -gt 0) { $known[0] } else { $now }
    $completedAt = if ($known.Count -gt 0) { $known[-1] } else { $now }
    if ($completedAt -lt $startedAt) { $completedAt = $startedAt }

    $measurements = [System.Collections.Generic.List[object]]::new()
    if ($null -ne $requested) { $measurements.Add((New-RestoreMeasurement -Name 'restore.requested' -Value (Format-RestoreInstant -Value $requested) -Unit 'utc' -Source 'forge-timer' -ObservedAt $requested)) }
    if ($null -ne $jobStarted) { $measurements.Add((New-RestoreMeasurement -Name 'restore.job.started' -Value (Format-RestoreInstant -Value $jobStarted) -Unit 'utc' -Source 'platform' -ObservedAt $completedAt)) }
    if ($null -ne $jobCompleted) { $measurements.Add((New-RestoreMeasurement -Name 'restore.job.completed' -Value (Format-RestoreInstant -Value $jobCompleted) -Unit 'utc' -Source 'platform' -ObservedAt $completedAt)) }
    if ($null -ne $dataReady) { $measurements.Add((New-RestoreMeasurement -Name 'restore.data.ready' -Value (Format-RestoreInstant -Value $dataReady) -Unit 'utc' -Source 'forge-timer' -ObservedAt $dataReady)) }
    if ($null -ne $jobStarted -and $null -ne $jobCompleted -and $jobCompleted -ge $jobStarted) {
        $measurements.Add((New-RestoreMeasurement -Name 'restore.job.duration' -Value ([math]::Round(($jobCompleted - $jobStarted).TotalSeconds, 3)) -Unit 's' -Source 'platform' -ObservedAt $completedAt))
    }
    if ($null -ne $created) { $measurements.Add((New-RestoreMeasurement -Name 'restore.recoverypoint.created' -Value (Format-RestoreInstant -Value $created) -Unit 'utc' -Source 'platform' -ObservedAt $completedAt)) }
    if ($null -ne $created -and $null -ne $requested -and $requested -ge $created) {
        $measurements.Add((New-RestoreMeasurement -Name 'restore.recoverypoint.age' -Value ([math]::Round(($requested - $created).TotalSeconds, 3)) -Unit 's' -Source 'platform' -ObservedAt $completedAt))
    }
    foreach ($own in @(Get-RestoreMember -InputObject $Result -Name 'measurements')) { if ($null -ne $own) { $measurements.Add((Copy-RestoreFlatObject -InputObject $own)) } }

    $findings = [System.Collections.Generic.List[object]]::new()
    foreach ($finding in @(Get-RestoreMember -InputObject $Result -Name 'findings')) { if ($null -ne $finding) { $findings.Add((Copy-RestoreFlatObject -InputObject $finding)) } }

    $failure = Get-RestoreMember -InputObject $Result -Name 'failure'
    $unavailableCheck = $null
    foreach ($check in @(Get-RestoreMember -InputObject (Get-RestoreMember -InputObject $Result -Name 'preflight') -Name 'checks')) {
        if ([string]::Equals([string](Get-RestoreMember -InputObject $check -Name 'state'), 'unavailable', [System.StringComparison]::Ordinal)) { $unavailableCheck = $check; break }
    }
    if ($null -ne $failure) { $coverage = [pscustomobject][ordered]@{ state = 'unavailable'; fraction = 0; reason = [string](Get-RestoreMember -InputObject $failure -Name 'reason') } }
    elseif ($null -ne $unavailableCheck) { $coverage = [pscustomobject][ordered]@{ state = 'unavailable'; fraction = 0; reason = [string](Get-RestoreMember -InputObject $unavailableCheck -Name 'id') } }
    else {
        $coverage = [pscustomobject][ordered]@{
            state    = 'complete'
            fraction = 1
            scope    = [pscustomobject][ordered]@{ unit = 'restore'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
        }
    }

    $stage = [ordered]@{
        schemaVersion = '2.0'
        stage         = 'restore'
        module        = [pscustomobject][ordered]@{ id = [string](Get-RestoreMember -InputObject $provider -Name 'id'); version = [string](Get-RestoreMember -InputObject $provider -Name 'version'); class = 'restore-provider' }
        mode          = $Mode
        required      = $Required
        startedAt     = (Format-RestoreInstant -Value $startedAt)
        completedAt   = (Format-RestoreInstant -Value $completedAt)
        durationMs    = [math]::Round(($completedAt - $startedAt).TotalMilliseconds, 3)
        coverage      = $coverage
        findings      = $findings.ToArray()
        measurements  = $measurements.ToArray()
    }
    $cost = Get-RestoreMember -InputObject $Result -Name 'cost'
    if (@(Get-RestoreMemberName -InputObject $cost).Count -gt 0) { $stage['cost'] = Copy-RestoreFlatObject -InputObject $cost }
    [pscustomobject]$stage
}

# ---- cleanup (checkpoint 4B) ----
#
# Nothing below reads a variable of the module scope ($script:): a provider script that calls Invoke-RestoreCleanup from its finally block runs
# inside the session state of this module, and a function that it reaches would then look for $script: in the scope of that provider script.

function Get-RestoreCleanupRoot {
    <#
    .SYNOPSIS
        The default folder of the cleanup handlers: an absolute path built from the folder of this module, never from the working directory.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if ([string]::IsNullOrEmpty($PSScriptRoot)) { throw [System.InvalidOperationException]::new('RestoreProvider was not loaded from a file, so it cannot find its cleanup handler folder.') }
    [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' 'stage-modules' 'restore' 'cleanup'))
}

function ConvertFrom-RestoreResourceId {
    <#
    .SYNOPSIS
        The parts of an Azure resource id, or $null when the text is not one: /subscriptions/<id>, then optionally /resourceGroups/<name>,
        then optionally /providers/<namespace>/<type>/<name> (with child pairs). Every segment is checked, so an empty segment, a dot-dot
        segment, a query, a space, a backslash and every character outside letters, digits and . _ ~ - make it $null. Scope is subscription,
        group or resource; ResourceGroup is $null for a subscription and for a resource at subscription scope.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$ResourceId)

    if ($ResourceId -isnot [string] -or $ResourceId.Length -eq 0) { return $null }
    $segments = $ResourceId.Split('/')
    if ($segments.Length -lt 3 -or $segments[0].Length -ne 0) { return $null }
    $invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    for ($index = 1; $index -lt $segments.Length; $index++) {
        $segment = $segments[$index]
        if (-not [regex]::IsMatch($segment, '^[A-Za-z0-9._~-]+\z', $invariant)) { return $null }
        if ([string]::Equals($segment, '.', [System.StringComparison]::Ordinal) -or [string]::Equals($segment, '..', [System.StringComparison]::Ordinal)) { return $null }
    }
    # The literal segments are compared without regard to letter case, as Azure compares them.
    if (-not [string]::Equals($segments[1], 'subscriptions', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    if (-not [regex]::IsMatch($segments[2], '^[A-Za-z0-9-]+\z', $invariant)) { return $null }
    $group = $null
    $next = 3
    if ($segments.Length -gt 3 -and [string]::Equals($segments[3], 'resourceGroups', [System.StringComparison]::OrdinalIgnoreCase)) {
        if ($segments.Length -lt 5) { return $null }
        $group = $segments[4]
        $next = 5
    }
    $scope = 'resource'
    if ($next -ge $segments.Length) { $scope = $(if ($null -ne $group) { 'group' } else { 'subscription' }) }
    else {
        if (-not [string]::Equals($segments[$next], 'providers', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
        $remaining = $segments.Length - $next - 1
        if ($remaining -lt 3 -or (($remaining - 1) % 2) -ne 0) { return $null }
        if (-not [regex]::IsMatch($segments[$next + 1], '^[A-Za-z][A-Za-z0-9]*(\.[A-Za-z][A-Za-z0-9]*)+\z', $invariant)) { return $null }
    }
    [pscustomobject]@{ Scope = $scope; SubscriptionId = $segments[2]; ResourceGroup = $group }
}

function New-CleanupDeleteRefused {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Message)

    $exception = [CleanupDeleteRefused]::new($Reason, $Message)
    [System.Management.Automation.ErrorRecord]::new($exception, 'CleanupDeleteRefused', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
}

function New-CleanupDeleteFailed {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [AllowNull()][object]$StatusCode,
        [AllowNull()][AllowEmptyString()][string]$ServiceErrorCode,
        [Parameter(Mandatory)][string]$Message
    )

    $exception = [CleanupDeleteFailed]::new($StatusCode, [string]$ServiceErrorCode, $Message)
    [System.Management.Automation.ErrorRecord]::new($exception, 'CleanupDeleteFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function ConvertTo-CleanupDeleteFailure {
    <#
    .SYNOPSIS
        What a failure of Invoke-ScanAzRest means for a delete: NotFound for a 404, the typed CleanupDeleteFailed (status and service code, never
        the message or the body of the answer) for another failure of the wrapper or for a deadline that passed (status 202), and $null for
        anything else, which the caller rethrows unchanged.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    $errorId = $ErrorRecord.FullyQualifiedErrorId
    if ([string]::Equals($errorId, 'ScanDeadlineExceeded', [System.StringComparison]::Ordinal)) {
        return [pscustomobject]@{ NotFound = $false; Error = (New-CleanupDeleteFailed -StatusCode 202 -ServiceErrorCode '' -Message 'The cleanup budget ended before the resource was gone.') }
    }
    if (-not [string]::Equals($errorId, 'ScanAzRestFailed', [System.StringComparison]::Ordinal)) { return $null }
    $rawStatus = Get-RestoreMember -InputObject $ErrorRecord.Exception -Name 'StatusCode'
    $status = $(if ($rawStatus -is [int]) { $rawStatus } else { $null })
    $code = [string](Get-RestoreMember -InputObject $ErrorRecord.Exception -Name 'ServiceErrorCode')
    if ($status -is [int] -and $status -eq 404) { return [pscustomobject]@{ NotFound = $true; Error = $null } }
    $shownStatus = $(if ($status -is [int]) { [string]$status } else { 'unknown' })
    [pscustomobject]@{ NotFound = $false; Error = (New-CleanupDeleteFailed -StatusCode $status -ServiceErrorCode $code -Message ('The service refused the delete: status {0}, service code {1}.' -f $shownStatus, $(if ($code.Length -gt 0) { $code } else { 'none' }))) }
}

function Get-CleanupDeleteTiming {
    <#
    .SYNOPSIS
        The poll interval (5 seconds) and the budget that applies when a context has no DeadlineUtc (300 seconds). A test shortens them with the
        module variable CleanupDeleteTiming, a hashtable with PollSeconds and DefaultBudgetSeconds, which is read through the session state of this
        module (never as $script:) and which nothing in this repository sets outside a test.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $pollSeconds = 5.0
    $budgetSeconds = 300
    $module = $MyInvocation.MyCommand.Module
    if ($null -ne $module) {
        $override = $module.SessionState.PSVariable.GetValue('CleanupDeleteTiming')
        if ($override -is [System.Collections.IDictionary]) {
            $poll = $override['PollSeconds']
            if (($poll -is [double] -or $poll -is [int]) -and $poll -ge 0 -and -not [double]::IsNaN([double]$poll)) { $pollSeconds = [double]$poll }
            $budget = $override['DefaultBudgetSeconds']
            if ($budget -is [int] -and $budget -ge 1) { $budgetSeconds = $budget }
        }
    }
    [pscustomobject]@{ PollSeconds = $pollSeconds; DefaultBudgetSeconds = $budgetSeconds }
}

function Assert-CleanupDeleteTarget {
    <#
    .SYNOPSIS
        Refuses, before any call, a target that is not a resource id with a /providers/ segment (a resource group, a subscription, anything
        malformed) and an api-version that is not yyyy-mm-dd or yyyy-mm-dd-preview, with the typed CleanupDeleteRefused.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyString()][string]$ResourceId,
        [AllowNull()][AllowEmptyString()][string]$ApiVersion
    )

    $parts = ConvertFrom-RestoreResourceId -ResourceId $ResourceId
    if ($null -eq $parts) {
        throw (New-CleanupDeleteRefused -Reason 'invalid-resource-id' -Message ("The cleanup path deletes only a resource id with a /providers/ segment: '{0}' is not one." -f (Get-ShownText -Text $ResourceId)))
    }
    if (-not [string]::Equals($parts.Scope, 'resource', [System.StringComparison]::Ordinal)) {
        throw (New-CleanupDeleteRefused -Reason 'scope-not-deletable' -Message ("The cleanup path never deletes a resource group or a subscription: '{0}' has no /providers/ segment." -f (Get-ShownText -Text $ResourceId)))
    }
    if ($null -eq $ApiVersion -or -not [regex]::IsMatch($ApiVersion, '^[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
        throw (New-CleanupDeleteRefused -Reason 'invalid-api-version' -Message ("The api-version '{0}' is not yyyy-mm-dd or yyyy-mm-dd-preview." -f (Get-ShownText -Text $ApiVersion)))
    }
}

function Invoke-CleanupDelete {
    <#
    .SYNOPSIS
        The one function that sends a cleanup DELETE: one DELETE of a resource through Invoke-ScanAzRest, then a read every 5 seconds until a
        read answers not found.

    .DESCRIPTION
        Returns {state, reason}. An id without a /providers/ segment (a resource group, a subscription) and a malformed id or api-version are
        refused with the typed CleanupDeleteRefused before any call, so the cleanup path can never delete a group. A 404 on the DELETE is
        skipped (not-found). A DELETE that answers with nothing (a 200, a 202 or a 204 look the same through the wrapper) is followed by reads
        until one answers 404, which is removed. Any other failure of the wrapper raises the typed CleanupDeleteFailed with its StatusCode and
        ServiceErrorCode, never the message or the body of the answer; a resource that is still there when the DeadlineUtc of the context
        passes (300 seconds from the start when the context has none), and a ScanDeadlineExceeded, raise it with StatusCode 202.

    .PARAMETER ResourceId
        The resource to delete: /subscriptions/<id>[/resourceGroups/<name>]/providers/<namespace>/<type>/<name>.

    .PARAMETER ApiVersion
        The api-version of the resource type, yyyy-mm-dd or yyyy-mm-dd-preview.

    .PARAMETER Context
        The context whose DeadlineUtc ends the wait; the executor gives it a copy with a fresh deadline.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$ResourceId,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$ApiVersion,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    Assert-CleanupDeleteTarget -ResourceId $ResourceId -ApiVersion $ApiVersion
    $uri = '{0}?api-version={1}' -f $ResourceId, $ApiVersion
    $timing = Get-CleanupDeleteTiming
    $deadline = ConvertTo-RestoreInstant -Value (Get-RestoreMember -InputObject $Context -Name 'DeadlineUtc')
    if ($null -eq $deadline) { $deadline = [datetime]::UtcNow.AddSeconds($timing.DefaultBudgetSeconds) }

    try { $null = Invoke-RestoreAzRest -Context $Context -Uri $uri -Method 'DELETE' }
    catch {
        $failure = ConvertTo-CleanupDeleteFailure -ErrorRecord $_
        if ($null -eq $failure) { throw }
        if ($failure.NotFound) { return [pscustomobject]@{ state = 'skipped'; reason = 'not-found' } }
        throw $failure.Error
    }

    while ($true) {
        if ([datetime]::UtcNow -ge $deadline) { throw (New-CleanupDeleteFailed -StatusCode 202 -ServiceErrorCode '' -Message 'The resource was still there when the cleanup budget ended.') }
        try { $null = Invoke-RestoreAzRest -Context $Context -Uri $uri -Method 'GET' }
        catch {
            $failure = ConvertTo-CleanupDeleteFailure -ErrorRecord $_
            if ($null -eq $failure) { throw }
            if ($failure.NotFound) { return [pscustomobject]@{ state = 'removed'; reason = 'deleted' } }
            throw $failure.Error
        }
        $remaining = ($deadline - [datetime]::UtcNow).TotalSeconds
        if ($remaining -le 0) { throw (New-CleanupDeleteFailed -StatusCode 202 -ServiceErrorCode '' -Message 'The resource was still there when the cleanup budget ended.') }
        Start-Sleep -Milliseconds ([int][math]::Ceiling([math]::Min($timing.PollSeconds, $remaining) * 1000))
    }
}

function Test-RunTagProvenance {
    <#
    .SYNOPSIS
        The default proof of a handler for a kind that carries tags: the tag drillId of the resource, read through the tags API, is exactly the
        run id of the context.

    .DESCRIPTION
        Returns {exists, proven, reason}: exists is false and reason not-found when the tags API answers 404; proven is true only when the tag
        drillId, matched by its exact name, is a string that equals Context.RunId in an ordinal comparison, so another letter case, a space,
        an invisible character and a value that is not text prove nothing (reason not-tagged or tag-mismatch). Any other failure of the wrapper
        is raised unchanged. Nothing is changed in Azure.

    .PARAMETER Ref
        The cleanup ref; its resourceId is the resource whose tags are read.

    .PARAMETER Context
        The context whose RunId is the run id to prove.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    $resourceId = Get-RestoreMemberValue -InputObject $Ref -Name 'resourceId'
    $runId = Get-RestoreMemberValue -InputObject $Context -Name 'RunId'
    if ($null -eq (ConvertFrom-RestoreResourceId -ResourceId $resourceId)) { throw [System.ArgumentException]::new('The ref has no resourceId that is an Azure resource id.', 'Ref') }
    if ($runId -isnot [string] -or $runId.Length -eq 0) { throw [System.ArgumentException]::new('The context has no RunId, so nothing can be proven for the run.', 'Context') }
    try { $answer = Invoke-RestoreAzRest -Context $Context -Uri ('{0}/providers/Microsoft.Resources/tags/default?api-version=2021-04-01' -f $resourceId) -Method 'GET' }
    catch {
        $failure = ConvertTo-CleanupDeleteFailure -ErrorRecord $_
        if ($null -ne $failure -and $failure.NotFound) { return [pscustomobject]@{ exists = $false; proven = $false; reason = 'not-found' } }
        throw
    }
    # Every read from here on is a direct read of the member where it is stored, and none goes through a function: a value that comes back from a
    # function loses an empty list and unrolls a list of one item, and then a list that holds the run id, or tags or properties that are a list of
    # one object, would prove the run. A list where a text, the tags or the properties belong is no proof.
    $properties = $null
    if ($answer -is [System.Collections.IDictionary]) { if ($answer.Contains('properties')) { $properties = $answer['properties'] } }
    elseif ($null -ne $answer -and $null -ne $answer.PSObject.Properties['properties']) { $properties = $answer.PSObject.Properties['properties'].Value }
    $tags = $null
    if ($properties -is [System.Collections.IDictionary]) { if ($properties.Contains('tags')) { $tags = $properties['tags'] } }
    elseif ($null -ne $properties -and $null -ne $properties.PSObject.Properties['tags']) { $tags = $properties.PSObject.Properties['tags'].Value }
    $tagged = $false
    $value = $null
    foreach ($name in (Get-RestoreMemberName -InputObject $tags)) {
        if ([string]::Equals($name, 'drillId', [System.StringComparison]::Ordinal)) {
            $tagged = $true
            if ($tags -is [System.Collections.IDictionary]) { $value = $tags[$name] }
            else { $value = $tags.PSObject.Properties[$name].Value }
        }
    }
    if (-not $tagged) { return [pscustomobject]@{ exists = $true; proven = $false; reason = 'not-tagged' } }
    if ($value -is [string] -and [string]::Equals($value, $runId, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ exists = $true; proven = $true; reason = $null } }
    [pscustomobject]@{ exists = $true; proven = $false; reason = 'tag-mismatch' }
}

function Get-RestoreProtectedGroup {
    <#
    .SYNOPSIS
        The one definition of a protected resource group: the source CELL group, the group of each sourceVaultId among the restored refs of the
        context and the given names, lower-cased and distinct.

    .DESCRIPTION
        Returns an array of strings, the source CELL group first. A context with no source CELL group, and a sourceVaultId that is not a
        resource id with a resource group (the URL that the service returns as vaultId is not), are refused with an ArgumentException,
        because a group that cannot be named cannot be protected. The executor and the pre-flight check target-group use this function.

    .PARAMETER Context
        The context: SourceCellRg and Restore.RestoredRefs[].sourceVaultId.

    .PARAMETER ProtectedResourceGroup
        More group names to protect.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [string[]]$ProtectedResourceGroup
    )

    $groups = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $source = Get-RestoreMemberValue -InputObject $Context -Name 'SourceCellRg'
    if ($source -isnot [string] -or [string]::IsNullOrWhiteSpace($source)) { throw [System.ArgumentException]::new('The context has no SourceCellRg, so the source resource group cannot be protected.', 'Context') }
    $null = $seen.Add($source.Trim().ToLowerInvariant())
    $groups.Add($source.Trim().ToLowerInvariant())
    foreach ($item in @(Get-RestoreMember -InputObject (Get-RestoreMember -InputObject $Context -Name 'Restore') -Name 'RestoredRefs')) {
        $vault = Get-RestoreMemberValue -InputObject $item -Name 'sourceVaultId'
        if ($null -eq $vault) { continue }
        $parts = ConvertFrom-RestoreResourceId -ResourceId $vault
        if ($null -eq $parts -or $null -eq $parts.ResourceGroup) {
            throw [System.ArgumentException]::new('A sourceVaultId of Context.Restore.RestoredRefs is not a resource id with a resource group, so that group cannot be protected.', 'Context')
        }
        $name = $parts.ResourceGroup.ToLowerInvariant()
        if ($seen.Add($name)) { $groups.Add($name) }
    }
    foreach ($given in @($ProtectedResourceGroup)) {
        if ($given -isnot [string] -or [string]::IsNullOrWhiteSpace($given)) { continue }
        $name = $given.Trim().ToLowerInvariant()
        if ($seen.Add($name)) { $groups.Add($name) }
    }
    , $groups.ToArray()
}

function Test-RestoreScalarValue {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($Value -is [string] -or $Value -is [bool]) { return $true }
    if ($Value -is [double] -or $Value -is [single]) { return -not ([double]::IsNaN([double]$Value) -or [double]::IsInfinity([double]$Value)) }
    $Value -is [byte] -or $Value -is [sbyte] -or $Value -is [int16] -or $Value -is [uint16] -or $Value -is [int32] -or $Value -is [uint32] -or $Value -is [int64] -or $Value -is [decimal]
}

function Get-RestoreCleanupRefInfo {
    <#
    .SYNOPSIS
        The facts of a cleanup ref that the executor needs, and whether the ref is well formed: kind, resourceId and createdByRunId are
        non-empty strings, every other member is a scalar, and the resourceId is an Azure resource id of a subscription, a group or a resource.
        Kind and ResourceId are the texts of the ref as they are, so that an entry of the answer matches the ref it came from.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Ref)

    $kind = Get-RestoreMemberValue -InputObject $Ref -Name 'kind'
    $resourceId = Get-RestoreMemberValue -InputObject $Ref -Name 'resourceId'
    $runId = Get-RestoreMemberValue -InputObject $Ref -Name 'createdByRunId'
    $info = [pscustomobject]@{ Valid = $false; Kind = [string]$kind; ResourceId = [string]$resourceId; RunId = [string]$runId; Parts = $null; Ref = $null }
    if ($null -eq $Ref -or $Ref -is [string] -or $Ref -is [ValueType]) { return $info }
    foreach ($value in @($kind, $resourceId, $runId)) { if ($value -isnot [string] -or $value.Length -eq 0) { return $info } }
    foreach ($name in (Get-RestoreMemberName -InputObject $Ref)) {
        $isCore = [string]::Equals($name, 'kind', [System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($name, 'resourceId', [System.StringComparison]::OrdinalIgnoreCase) -or [string]::Equals($name, 'createdByRunId', [System.StringComparison]::OrdinalIgnoreCase)
        if ($isCore) { continue }
        if (-not (Test-RestoreScalarValue -Value (Get-RestoreMemberValue -InputObject $Ref -Name $name))) { return $info }
    }
    $parts = ConvertFrom-RestoreResourceId -ResourceId $resourceId
    if ($null -eq $parts) { return $info }
    $info.Parts = $parts
    $info.Ref = $(if ($Ref -is [System.Collections.IDictionary]) { ConvertTo-RestoreOrderedObject -InputObject $Ref } else { $Ref })
    $info.Valid = $true
    $info
}

function ConvertTo-RestorePascalName {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Kind)

    (@($Kind.Split('-') | ForEach-Object { $_.Substring(0, 1).ToUpperInvariant() + $_.Substring(1) })) -join ''
}

function Get-RestoreCleanupHandlerPath {
    <#
    .SYNOPSIS
        The path of the handler file of a kind, or $null when the kind is not lower case, digits and single dashes starting with a letter
        (a kind with a dot, a separator or a dot-dot never reaches the file system) or when the file does not exist in the handler root.
    #>
    [CmdletBinding()]
    param([AllowNull()][string]$Kind, [Parameter(Mandatory)][string]$Root)

    if ($null -eq $Kind -or -not [regex]::IsMatch($Kind, '^[a-z][a-z0-9]*(-[a-z0-9]+)*\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { return $null }
    $path = Join-Path $Root "$Kind.ps1"
    if (-not [System.IO.File]::Exists($path)) { return $null }
    $path
}

function Test-RestoreCleanupHandlerFile {
    <#
    .SYNOPSIS
        Whether a handler file may be loaded: it parses, holds only function definitions (no top-level statement, param block, begin, process
        or using statement), and defines both functions of its kind, each with the parameters Ref and Context. Nothing is run.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$RemoveName,
        [Parameter(Mandatory)][string]$TestName
    )

    $tokens = $null
    $errors = $null
    try { $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors) }
    catch { return $false }
    if (@($errors).Count -gt 0) { return $false }
    if ($null -ne $ast.ParamBlock -or $null -ne $ast.BeginBlock -or $null -ne $ast.ProcessBlock -or $null -ne $ast.DynamicParamBlock -or $null -ne $ast.CleanBlock) { return $false }
    if (@($ast.UsingStatements).Count -gt 0 -or $null -eq $ast.EndBlock) { return $false }
    $functions = @{}
    foreach ($statement in @($ast.EndBlock.Statements)) {
        if ($statement -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { return $false }
        $functions[$statement.Name] = $statement
    }
    foreach ($name in @($RemoveName, $TestName)) {
        $function = $null
        foreach ($candidate in $functions.Keys) { if ([string]::Equals($candidate, $name, [System.StringComparison]::Ordinal)) { $function = $functions[$candidate] } }
        if ($null -eq $function) { return $false }
        $declared = @($function.Parameters) + $(if ($null -ne $function.Body.ParamBlock) { @($function.Body.ParamBlock.Parameters) } else { @() })
        $parameterNames = @($declared | Where-Object { $null -ne $_ } | ForEach-Object { $_.Name.VariablePath.UserPath })
        foreach ($required in @('Ref', 'Context')) {
            if (@($parameterNames | Where-Object { [string]::Equals($_, $required, [System.StringComparison]::OrdinalIgnoreCase) }).Count -ne 1) { return $false }
        }
    }
    $true
}

function ConvertTo-RestoreProvenance {
    <#
    .SYNOPSIS
        The answer of Test-<Kind>Provenance as {Exists, Proven, OperatorManaged, Reason}, or $null when the answer is not exactly one object with
        a boolean exists, a boolean proven (when the resource exists) and, when given, a boolean operatorManaged. Proven is true only for the
        boolean true. Reason is kept only when it is a token.
    #>
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()][object[]]$Answer)

    if ($null -eq $Answer -or @($Answer).Count -ne 1 -or $null -eq $Answer[0]) { return $null }
    $item = $Answer[0]
    if ($item -is [string] -or $item -is [ValueType]) { return $null }
    $exists = Get-RestoreMemberValue -InputObject $item -Name 'exists'
    $proven = Get-RestoreMemberValue -InputObject $item -Name 'proven'
    $operator = Get-RestoreMemberValue -InputObject $item -Name 'operatorManaged'
    $reason = Get-RestoreMemberValue -InputObject $item -Name 'reason'
    if ($exists -isnot [bool]) { return $null }
    if ($exists -and $proven -isnot [bool]) { return $null }
    if ($null -ne $proven -and $proven -isnot [bool]) { return $null }
    if ($null -ne $operator -and $operator -isnot [bool]) { return $null }
    $token = $null
    if ($reason -is [string] -and [regex]::IsMatch($reason, '^[a-z0-9][a-z0-9-]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $token = $reason }
    [pscustomobject]@{ Exists = $exists; Proven = ($proven -is [bool] -and $proven); OperatorManaged = ($operator -is [bool] -and $operator); Reason = $token }
}

function Get-RestoreCleanupFailureReason {
    <#
    .SYNOPSIS
        The closed reason for a terminating error of a handler, by the id of the error only and never by its message: CleanupDeleteFailed gives
        authorization-failed (401, 403), conflict (409), throttled (429), cleanup-timeout (202) or service-error (any other status or none);
        every other id, CleanupDeleteRefused included, is handler-error.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord]$ErrorRecord)

    if (-not [string]::Equals($ErrorRecord.FullyQualifiedErrorId, 'CleanupDeleteFailed', [System.StringComparison]::Ordinal)) { return 'handler-error' }
    $status = Get-RestoreMember -InputObject $ErrorRecord.Exception -Name 'StatusCode'
    if ($status -isnot [int]) { return 'service-error' }
    switch ($status) {
        401 { 'authorization-failed' }
        403 { 'authorization-failed' }
        409 { 'conflict' }
        429 { 'throttled' }
        202 { 'cleanup-timeout' }
        default { 'service-error' }
    }
}

function New-RestoreCleanupStep {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('removed', 'failed', 'skipped', 'wouldRemove')][string]$Outcome,
        [Parameter(Mandatory)][string]$Reason,
        [string]$Detail = ''
    )

    [pscustomobject]@{ Outcome = $Outcome; Reason = $Reason; Detail = $Detail }
}

function Invoke-RestoreCleanupHandler {
    <#
    .SYNOPSIS
        Loads the handler file of one ref in a scope of its own (so its functions exist for this ref only and $PSScriptRoot is the folder of the
        file), asks Test-<Kind>Provenance, and removes only what that proves this run created. A throw of either function is a failed step
        whose reason comes from the id of the error.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '', Justification = 'The decision belongs to Invoke-RestoreCleanup, whose cmdlet object this function is given: ShouldProcess is asked on it, once for each proven ref.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$RemoveName,
        [Parameter(Mandatory)][string]$TestName,
        [Parameter(Mandatory)][pscustomobject]$Ref,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][object]$Cmdlet,
        [Parameter(Mandatory)][string]$Target
    )

    & {
        param($HandlerPath, $RemoveFunction, $TestFunction, $RefArgument, $ContextArgument, $CmdletArgument, $TargetArgument)
        try {
            . $HandlerPath
            $proof = ConvertTo-RestoreProvenance -Answer @(& $TestFunction -Ref $RefArgument -Context $ContextArgument)
            if ($null -eq $proof) { return (New-RestoreCleanupStep -Outcome 'failed' -Reason 'handler-error') }
            if (-not $proof.Exists) { return (New-RestoreCleanupStep -Outcome 'skipped' -Reason $(if ($null -ne $proof.Reason) { $proof.Reason } else { 'not-found' })) }
            if ($proof.OperatorManaged) { return (New-RestoreCleanupStep -Outcome 'skipped' -Reason 'operator-managed') }
            if (-not $proof.Proven) { return (New-RestoreCleanupStep -Outcome 'failed' -Reason 'not-proven' -Detail $(if ($null -ne $proof.Reason) { $proof.Reason } else { '' })) }
            if (-not $CmdletArgument.ShouldProcess($TargetArgument, 'Remove the cleanup ref')) { return (New-RestoreCleanupStep -Outcome 'wouldRemove' -Reason 'proven') }
            $answer = @(& $RemoveFunction -Ref $RefArgument -Context $ContextArgument)
            if ($answer.Count -ne 1) { return (New-RestoreCleanupStep -Outcome 'failed' -Reason 'handler-error') }
            $state = Get-RestoreMemberValue -InputObject $answer[0] -Name 'state'
            $reason = Get-RestoreMemberValue -InputObject $answer[0] -Name 'reason'
            $token = $(if ($reason -is [string] -and [regex]::IsMatch($reason, '^[a-z0-9][a-z0-9-]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $reason } else { $null })
            if ($state -is [string] -and [string]::Equals($state, 'removed', [System.StringComparison]::Ordinal)) { return (New-RestoreCleanupStep -Outcome 'removed' -Reason $(if ($null -ne $token) { $token } else { 'removed' })) }
            if ($state -is [string] -and [string]::Equals($state, 'skipped', [System.StringComparison]::Ordinal)) { return (New-RestoreCleanupStep -Outcome 'skipped' -Reason $(if ($null -ne $token) { $token } else { 'not-found' })) }
            New-RestoreCleanupStep -Outcome 'failed' -Reason 'handler-error'
        }
        catch { New-RestoreCleanupStep -Outcome 'failed' -Reason (Get-RestoreCleanupFailureReason -ErrorRecord $_) }
    } $Path $RemoveName $TestName $Ref $Context $Cmdlet $Target
}

function Invoke-RestoreCleanupRef {
    <#
    .SYNOPSIS
        The checks of one ref, in the order of the restore-provider contract, then its handler: invalid-ref, run-id-mismatch, outside-twin-scope, source-protected (only
        at resource-group scope, where there is a group to compare), no-handler, handler-invalid, and what the handler proves.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Info,
        [Parameter(Mandatory)][pscustomobject]$CleanupContext,
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][string]$TwinSubscription,
        [Parameter(Mandatory)][string]$SourceGroup,
        [Parameter(Mandatory)][System.Collections.Generic.HashSet[string]]$ProtectedGroup,
        [Parameter(Mandatory)][object]$Cmdlet
    )

    if (-not $Info.Valid) { return (New-RestoreCleanupStep -Outcome 'failed' -Reason 'invalid-ref') }
    # The run id is compared ordinally, so another letter case, a space or an invisible character is another run.
    if (-not [string]::Equals($Info.RunId, $RunId, [System.StringComparison]::Ordinal)) { return (New-RestoreCleanupStep -Outcome 'failed' -Reason 'run-id-mismatch') }
    # Subscription ids and resource group names are compared without regard to letter case, as Azure compares them.
    if (-not [string]::Equals($Info.Parts.SubscriptionId, $TwinSubscription, [System.StringComparison]::OrdinalIgnoreCase)) { return (New-RestoreCleanupStep -Outcome 'failed' -Reason 'outside-twin-scope') }
    if ($null -ne $Info.Parts.ResourceGroup) {
        $isSource = $false
        try { Assert-RestoreNotSourceGroup -TwinRg $Info.Parts.ResourceGroup -SourceCellRg $SourceGroup }
        catch { $isSource = $true }
        if ($isSource -or $ProtectedGroup.Contains($Info.Parts.ResourceGroup.ToLowerInvariant())) { return (New-RestoreCleanupStep -Outcome 'failed' -Reason 'source-protected') }
    }
    $handlerPath = Get-RestoreCleanupHandlerPath -Kind $Info.Kind -Root $Root
    if ($null -eq $handlerPath) { return (New-RestoreCleanupStep -Outcome 'failed' -Reason 'no-handler') }
    $pascal = ConvertTo-RestorePascalName -Kind $Info.Kind
    $removeName = "Remove-${pascal}Resource"
    $testName = "Test-${pascal}Provenance"
    if (-not (Test-RestoreCleanupHandlerFile -Path $handlerPath -RemoveName $removeName -TestName $testName)) { return (New-RestoreCleanupStep -Outcome 'failed' -Reason 'handler-invalid') }
    Invoke-RestoreCleanupHandler -Path $handlerPath -RemoveName $removeName -TestName $testName -Ref $Info.Ref -Context $CleanupContext -Cmdlet $Cmdlet -Target $Info.ResourceId
}

function Invoke-RestoreCleanup {
    <#
    .SYNOPSIS
        Removes each cleanup ref through the handler of its kind, and only what it can prove this run created.

    .DESCRIPTION
        Returns {removed[], failed[], skipped[], wouldRemove[]} with the entries {kind, resourceId, reason} (a not-proven entry also carries the
        reason of the handler as detail), in the order of the refs, and never throws for a ref: a ref that is refused or whose handler fails is
        an entry of failed, one failing handler never stops the others, and a ref whose resource is gone is skipped, so a second call after a
        full removal returns only skipped. Per ref, in this order: invalid-ref, run-id-mismatch, outside-twin-scope (Context.Twin.SubscriptionId,
        else Context.SubscriptionId), source-protected (a group of a ref at resource-group scope that is the source CELL group, the group of a
        sourceVaultId of the restored refs or one of -ProtectedResourceGroup; a ref at subscription scope has no group to compare), no-handler,
        handler-invalid, then Test-<Kind>Provenance: exists false is skipped, operatorManaged is skipped (operator-managed), anything that is not
        proven is failed (not-proven), and only a proven ref reaches Remove-<Kind>Resource. A throw of CleanupDeleteFailed is failed with the
        closed reason of its status (authorization-failed, conflict, throttled, cleanup-timeout, service-error), every other throw is failed as
        handler-error, and no message is kept. Under -WhatIf nothing is removed: a ref whose proof holds is listed in wouldRemove and the others
        are failed or skipped as in a real run. The handlers run on one copy of the context with a fresh deadline (Get-ScanCleanupContext), so a
        DeadlineUtc that passed never stops a cleanup, and the refs that are still waiting when -BudgetSeconds ends are failed (cleanup-timeout).
        A context that cannot protect anything (no RunId, no SourceCellRg, no subscription, a sourceVaultId that is not a resource id) raises an
        ArgumentException before any ref is looked at.

    .PARAMETER CleanupRefs
        The refs to remove; an empty list returns four empty lists.

    .PARAMETER Context
        The context: RunId, SourceCellRg, Twin.SubscriptionId or SubscriptionId, and Restore.RestoredRefs.

    .PARAMETER HandlerRoot
        The folder of the handler files <kind>.ps1. The default is an absolute path built from the folder of this module,
        ..\stage-modules\restore\cleanup, never the working directory.

    .PARAMETER ProtectedResourceGroup
        More resource groups in which nothing is removed.

    .PARAMETER BudgetSeconds
        1 to 3600, default 600.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$CleanupRefs,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [string]$HandlerRoot,
        [string[]]$ProtectedResourceGroup,
        [ValidateRange(1, 3600)][int]$BudgetSeconds = 600
    )

    $runId = Get-RestoreMemberValue -InputObject $Context -Name 'RunId'
    if ($runId -isnot [string] -or [string]::IsNullOrEmpty($runId)) { throw [System.ArgumentException]::new('The context has no RunId, so no ref can be proven to belong to the run.', 'Context') }
    $sourceGroup = Get-RestoreMemberValue -InputObject $Context -Name 'SourceCellRg'
    if ($sourceGroup -isnot [string] -or [string]::IsNullOrWhiteSpace($sourceGroup)) { throw [System.ArgumentException]::new('The context has no SourceCellRg, so the source resource group cannot be protected.', 'Context') }
    $twinSubscription = Get-RestoreMemberValue -InputObject (Get-RestoreMember -InputObject $Context -Name 'Twin') -Name 'SubscriptionId'
    if ($twinSubscription -isnot [string] -or [string]::IsNullOrWhiteSpace($twinSubscription)) { $twinSubscription = Get-RestoreMemberValue -InputObject $Context -Name 'SubscriptionId' }
    if ($twinSubscription -isnot [string] -or [string]::IsNullOrWhiteSpace($twinSubscription)) { throw [System.ArgumentException]::new('The context has neither Twin.SubscriptionId nor SubscriptionId, so no ref can be placed in the subscription of the twin.', 'Context') }

    $protectedArguments = @{ Context = $Context }
    if ($PSBoundParameters.ContainsKey('ProtectedResourceGroup')) { $protectedArguments['ProtectedResourceGroup'] = $ProtectedResourceGroup }
    $protectedGroup = [System.Collections.Generic.HashSet[string]]::new([string[]](Get-RestoreProtectedGroup @protectedArguments), [System.StringComparer]::Ordinal)
    $root = $(if ([string]::IsNullOrWhiteSpace($HandlerRoot)) { Get-RestoreCleanupRoot } else { $PSCmdlet.GetUnresolvedProviderPathFromPSPath($HandlerRoot) })
    $cleanupContext = New-RestoreCleanupContext -Context $Context -BudgetSeconds $BudgetSeconds
    $deadline = $cleanupContext.DeadlineUtc

    $lists = @{
        removed     = [System.Collections.Generic.List[object]]::new()
        failed      = [System.Collections.Generic.List[object]]::new()
        skipped     = [System.Collections.Generic.List[object]]::new()
        wouldRemove = [System.Collections.Generic.List[object]]::new()
    }
    foreach ($ref in @($CleanupRefs)) {
        $info = Get-RestoreCleanupRefInfo -Ref $ref
        if ([datetime]::UtcNow -ge $deadline) { $step = New-RestoreCleanupStep -Outcome 'failed' -Reason 'cleanup-timeout' }
        else {
            try { $step = Invoke-RestoreCleanupRef -Info $info -CleanupContext $cleanupContext -Root $root -RunId $runId -TwinSubscription $twinSubscription -SourceGroup $sourceGroup -ProtectedGroup $protectedGroup -Cmdlet $PSCmdlet }
            catch { $step = New-RestoreCleanupStep -Outcome 'failed' -Reason (Get-RestoreCleanupFailureReason -ErrorRecord $_) }
        }
        $entry = [ordered]@{ kind = $info.Kind; resourceId = $info.ResourceId; reason = $step.Reason }
        if ($step.Detail.Length -gt 0) { $entry['detail'] = $step.Detail }
        $lists[$step.Outcome].Add([pscustomobject]$entry)
    }
    [pscustomobject]@{ removed = $lists['removed'].ToArray(); failed = $lists['failed'].ToArray(); skipped = $lists['skipped'].ToArray(); wouldRemove = $lists['wouldRemove'].ToArray() }
}

Export-ModuleMember -Function Resolve-RestorePlan, Invoke-RestoreProvider, Add-RestoreCleanupRef, Set-RestoreCleanupProof, Invoke-RestoreCleanup, Invoke-CleanupDelete, Test-RunTagProvenance, ConvertTo-RestoreModuleResult, Get-RestoreProtectedGroup
