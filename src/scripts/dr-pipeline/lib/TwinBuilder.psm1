#Requires -Version 7.4

<#
.SYNOPSIS
    The twin builder: turns a SourceTopology into a TwinPlan and into the parameters of the twin stack template.

.DESCRIPTION
    New-TwinPlan is pure: the topology, the context, the options, the twelve ForgeTags and the state of the twin group go in, and a result {State, Reason, Detail, Plan, Scope} comes out, as
    Get-SourceTopology returns it (State complete, partial or unavailable; Detail is a short token that names no value). A refusal never throws and never leaves a plan behind. The network part of the plan
    is Get-IsolatedNetworkPlan (the isolated re-IP: the address space of the source and nothing that leads out of the twin). The compute part is one shell per OS family times the option
    shellsPerOsFamily, never a generic machine: a topology without machines has no shell. Every run, role and lab tag comes from Get-ForgeRunTag, called with the one -Now that New-TwinPlan is given
    (the group tag set from -RunId and -TtlMinutes and, when the option lab is set, -Lab; the tag set of a shell from -Role compute-shell, without -Lab), merged with the twelve ForgeTags of the option
    tags and, on a shell, the group-local forge-os-family; nothing else is merged and no tag is composed in Bicep. No file of this module holds the names of the role or the lab tag.

    Test-TwinPlan judges a plan by its schema (twin-plan.schema.json), by the references between its parts, by the tags of its parts and by the one isolation rule table of IsolatedReip.psm1.
    ConvertTo-TwinBicepParameters turns a plan into the parameters file of main.bicep (no secret: the SSH public key of a Linux shell is the one named exception).
    Get-TwinFlavor reads the profile of the stage deploy once. Test-TwinBuilderOption and Test-TwinSshPublicKey are the checks of the options and of the key, so that the pre-flight of the stage module and
    the plan use the same ones; Test-TwinGroupName judges the name of the group before the group is read, so that the stage module reads the group only when some state of it could be used.

    The module reads and writes nothing, starts no process and calls no REST door; the caller writes the artifacts. Strings are compared ordinally (never -eq, -ceq or -contains: the culture lets an
    invisible character such as U+200B or U+00AD through). The module is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force: another file keeps the modules that it holds, and a mock in the scope of a module is kept.
Import-Module (Join-Path $PSScriptRoot 'ScanJson.psm1')
Import-Module (Join-Path $PSScriptRoot 'ForgeRunTag.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageProfile.psm1')
Import-Module (Join-Path $PSScriptRoot 'IsolatedReip.psm1')

# ---- constants ----

$script:SchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'schema', 'twin-plan.schema.json'))
$script:SchemaVersion = 1
$script:SchemaAttempts = 3

$script:RunIdPattern = '\A[a-z0-9][a-z0-9-]{0,39}\z'
$script:RegionPattern = '\A[a-z][a-z0-9]{2,29}\z'
$script:GroupNamePattern = '\A[A-Za-z0-9_().-]{0,89}[A-Za-z0-9_()-]\z'
$script:LabPattern = '\A[a-z][a-z0-9-]{1,40}\z'
$script:ImageWordPattern = '\A[A-Za-z0-9._-]{1,128}\z'
$script:ImageVersionPattern = '\A(?:latest|[0-9]+\.[0-9]+\.[0-9]+)\z'
$script:SafeKeyPattern = '\A[A-Za-z0-9._-]{1,64}\z'
# The same fixed words as the schema writes them: the letters that the portal writes, in explicit classes, so that no case-folding rule lets a look-alike character through.
$script:VaultIdPattern = '\A/[Ss]ubscriptions/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/[Rr]esource[Gg]roups/[A-Za-z0-9_().-]{1,90}/[Pp]roviders/[Mm]icrosoft\.[Kk]ey[Vv]ault/[Vv]aults/[A-Za-z0-9-]{3,24}\z'
$script:CredentialNamePattern = '\A[A-Za-z0-9-]{1,127}\z'
$script:SshKeyPattern = '\A(?:ssh-rsa|ssh-ed25519|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521) [A-Za-z0-9+/]+={0,3}(?: [^\x00-\x1F\x7F]*)?\z'
$script:SshKeyMaxLength = 16384
$script:Invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant

# The group: create has the exact name of Get-TwinGroupName of the twin role (the twin-stack handler proves only that name); adopt has an allowed prefix. The prefixes are the entries of
# $AllowedPrefixes of Invoke-TtlCleanup.ps1 (a parity test reads both with the parser); this module imports nothing of TwinStack.psm1.
$script:CreateGroupPrefix = 'rg-forge-dt-16c-'
$script:AllowedGroupPrefix = [string[]]@('rg-forge-vtwin-', 'rg-forge-dt-')

# The twelve ForgeTags of src/bicep/foundation/cell-core/types.bicep (a parity test reads the type).
$script:TagKey = [string[]]@(
    'forge-environment', 'forge-owner', 'forge-cost-center', 'forge-customer-id', 'forge-cell-type', 'forge-cell-id',
    'forge-data-residency', 'forge-classification-level', 'forge-immutability-policy', 'forge-deployment-model', 'forge-partner-name', 'forge-created-date'
)
$script:TagKeySet = [System.Collections.Generic.HashSet[string]]::new($script:TagKey, [System.StringComparer]::Ordinal)
$script:MaxTagValueLength = 256
$script:OsFamilyTag = 'forge-os-family'
$script:ShellRole = 'compute-shell'

$script:OptionSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('shellSize', 'shellsPerOsFamily', 'osFamilies', 'securityType', 'adminCredentialVaultId', 'adminCredentialName', 'images', 'lab', 'addOns', 'tags'), [System.StringComparer]::Ordinal)
# The approved sizes; the descriptor enumerates the same three, and a parity test holds them together. The default is the first and lives in the descriptor.
$script:ApprovedSizeSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('Standard_D4s_v5', 'Standard_D8s_v5', 'Standard_D16s_v5'), [System.StringComparer]::Ordinal)
$script:MinShellsPerFamily = 1
$script:MaxShellsPerFamily = 3
$script:OsFamilyOrder = [string[]]@('linux', 'windows')
$script:OsFamilySet = [System.Collections.Generic.HashSet[string]]::new($script:OsFamilyOrder, [System.StringComparer]::Ordinal)
$script:ImageMemberSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('publisher', 'offer', 'sku', 'version', 'hyperVGeneration'), [System.StringComparer]::Ordinal)
$script:GenerationSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('V1', 'V2'), [System.StringComparer]::Ordinal)
$script:FamilyPrefix = @{ linux = 'tl'; windows = 'tw' }
$script:MaxWindowsComputerNameLength = 15
$script:IdentityNamePrefix = 'id-twin-'
$script:HashLength = 8

# The group states that the caller can read (absent, owned-by-run, other) and the details of a conflict (the reasons of Test-TwinGroupAdoptable).
$script:GroupStateSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('absent', 'owned-by-run', 'other'), [System.StringComparer]::Ordinal)
$script:ConflictDetailSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('source-group', 'group-name', 'prefix', 'no-run-tag', 'other-run', 'group-unreadable'), [System.StringComparer]::Ordinal)
$script:FlavorSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('handwritten', 'avm'), [System.StringComparer]::Ordinal)
$script:AvmModuleId = 'avm-blocks'
$script:TopologyKindTotal = 8
$script:MinTtlMinutes = 1
$script:MaxTtlMinutes = 20160

# ---- small helpers (private) ----

function Get-TbEntry {
    # {Has, Value} of a member of a dictionary or of an object, so that a member that is present with $null differs from one that is absent.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Has = $true; Value = $InputObject[$key] } }
        }
        return [pscustomobject]@{ Has = $false; Value = $null }
    }
    if ($null -ne $InputObject -and $InputObject -isnot [string] -and $InputObject -isnot [System.ValueType]) {
        $property = $InputObject.PSObject.Properties[$Name]
        if ($null -ne $property) { return [pscustomobject]@{ Has = $true; Value = $property.Value } }
    }
    [pscustomobject]@{ Has = $false; Value = $null }
}

function Get-TbMember {
    # A member of a dictionary or of an object by name ($null when it has none). A list stays a list.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    $entry = Get-TbEntry -InputObject $InputObject -Name $Name
    , $entry.Value
}

function Get-TbItem {
    # The items of a list member as an array: an absent member is an empty array, a single value is a list of one. Read by plain assignment.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    $value = Get-TbMember -InputObject $InputObject -Name $Name
    if ($null -eq $value) { return , @() }
    if ($value -is [string]) { return , @($value) }
    if ($value -is [System.Collections.IEnumerable] -and $value -isnot [System.Collections.IDictionary]) { return , @($value) }
    , @($value)
}

function Get-TbText {
    # A text member, or $null when it is absent or not a text.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    $value = Get-TbMember -InputObject $InputObject -Name $Name
    if ($value -is [string]) { return $value }
    $null
}

function Get-TbMemberName {
    # The member names of a dictionary or of an object as an array of the names that are text; $null for anything that has no members.
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject)

    if ($InputObject -is [System.Collections.IDictionary]) {
        $names = [System.Collections.Generic.List[string]]::new()
        foreach ($key in $InputObject.Keys) { if ($key -is [string]) { $names.Add($key) } else { $names.Add([string]::Empty) } }
        return , $names.ToArray()
    }
    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [System.ValueType] -or $InputObject -is [System.Collections.IEnumerable]) { return $null }
    , [string[]]@($InputObject.PSObject.Properties.Name)
}

function Test-TbEqual {
    # Two texts are equal when they are the same characters: ordinal, never the culture.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Left, [AllowNull()][object]$Right, [switch]$IgnoreCase)

    if ($Left -isnot [string] -or $Right -isnot [string]) { return $false }
    $comparison = if ($IgnoreCase) { [System.StringComparison]::OrdinalIgnoreCase } else { [System.StringComparison]::Ordinal }
    [string]::Equals($Left, $Right, $comparison)
}

function Test-TbText {
    # A text that matches a pattern (ordinal classes, \A and \z; a trailing line feed never passes).
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value, [Parameter(Mandatory)][string]$Pattern)

    $Value -is [string] -and [regex]::IsMatch($Value, $Pattern, $script:Invariant)
}

function Get-TbOrdered {
    # The items ordered by one text property: ordinal ignoring case first, then ordinal, so that the order never depends on the culture or on the order of the answer.
    [CmdletBinding()]
    param([AllowNull()][object[]]$Item, [Parameter(Mandatory)][string]$Property)

    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in @($Item)) { if ($null -ne $entry) { $list.Add($entry) } }
    $key = $Property
    $list.Sort([System.Comparison[object]] {
            param($left, $right)
            $leftText = [string](Get-TbText -InputObject $left -Name $key)
            $rightText = [string](Get-TbText -InputObject $right -Name $key)
            $order = [string]::CompareOrdinal($leftText.ToUpperInvariant(), $rightText.ToUpperInvariant())
            if ($order -ne 0) { return $order }
            [string]::CompareOrdinal($leftText, $rightText)
        })
    , $list.ToArray()
}

function New-TbOutcome {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes nothing.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('complete', 'partial', 'unavailable', IgnoreCase = $false)][string]$State,
        [string]$Reason,
        [string]$Detail,
        [hashtable]$Member = @{}
    )

    $result = [ordered]@{ State = $State; Reason = $(if ($PSBoundParameters.ContainsKey('Reason')) { $Reason } else { $null }); Detail = $(if ($PSBoundParameters.ContainsKey('Detail')) { $Detail } else { $null }) }
    foreach ($name in $Member.Keys) { $result[$name] = $Member[$name] }
    [pscustomobject]$result
}

function New-TbRefusal {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes nothing.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Reason, [Parameter(Mandatory)][string]$Detail, [hashtable]$Member = @{})

    $extra = @{ Plan = $null; Scope = $null; Key = $null }
    foreach ($name in $Member.Keys) { $extra[$name] = $Member[$name] }
    New-TbOutcome -State unavailable -Reason $Reason -Detail $Detail -Member $extra
}

function Get-TbHash {
    # The first 8 hex characters (lower case) of the SHA-256 of the UTF-8 bytes of a run id: what every name of the twin is derived from, so that a name is deterministic per run.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$RunId)

    $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($RunId))
    [System.Convert]::ToHexString($hash).Substring(0, $script:HashLength).ToLowerInvariant()
}

function ConvertTo-TbTagText {
    # A tag value as text: a text of 1 to 256 characters stays, a date that ConvertFrom-Json made of an ISO text is written back as yyyy-MM-ddTHH:mm:ssZ (UTC), anything else is $null.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) }
    if ($Value -is [string] -and $Value.Length -ge 1 -and $Value.Length -le $script:MaxTagValueLength) { return $Value }
    $null
}

function Get-TbSafeKey {
    # A key name that is safe to show (ASCII letters, digits, dot, underscore, hyphen; at most 64), else $null: a message may name a key, never a value, and never an odd name.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Name)

    if (Test-TbText -Value $Name -Pattern $script:SafeKeyPattern) { return [string]$Name }
    $null
}

# ---- the SSH public key ----

function Test-TwinSshPublicKey {
    <#
    .SYNOPSIS
        Whether a value is an acceptable SSH public key line: one line that starts with ssh-rsa, ssh-ed25519, ecdsa-sha2-nistp256, ecdsa-sha2-nistp384 or ecdsa-sha2-nistp521, then a space and the
        base64 text of the key, optionally a space and a comment, and does not hold the word PRIVATE. Never echoes the value.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string] -or $Value.Length -eq 0 -or $Value.Length -gt $script:SshKeyMaxLength) { return $false }
    if ($Value.Contains('PRIVATE', [System.StringComparison]::Ordinal)) { return $false }
    [regex]::IsMatch($Value, $script:SshKeyPattern, $script:Invariant)
}

# ---- the options ----

function New-TbOptionResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes nothing.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$Reason, [string]$Detail, [AllowNull()][object]$Key, [AllowNull()][object]$Option)

    $valid = [string]::IsNullOrEmpty($Reason)
    [pscustomobject][ordered]@{
        Valid  = $valid
        Reason = $(if ($valid) { $null } else { $Reason })
        Detail = $(if ($valid) { $null } else { $Detail })
        Key    = $(if ($Key -is [string] -and $Key.Length -gt 0) { $Key } else { $null })
        Option = $Option
    }
}

function Resolve-TbTag {
    # The twelve ForgeTags of the option tags: {Valid, Key, Tag}. An absent object, a missing key, a value that is not a text of 1 to 256 characters and a key of any other name are refused;
    # Key is the name of the first key that is at fault when it is safe to show, else $null.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Tags)

    $fail = { param([AllowNull()][object]$Key) [pscustomobject]@{ Valid = $false; Key = $Key; Tag = $null } }
    $names = Get-TbMemberName -InputObject $Tags
    if ($null -eq $names) { return (& $fail $null) }
    $tag = [ordered]@{}
    foreach ($key in $script:TagKey) {
        $entry = Get-TbEntry -InputObject $Tags -Name $key
        $text = $(if ($entry.Has) { ConvertTo-TbTagText -Value $entry.Value } else { $null })
        if ($null -eq $text) { return (& $fail $key) }
        $tag[$key] = $text
    }
    foreach ($name in $names) {
        if (-not $script:TagKeySet.Contains($name)) { return (& $fail (Get-TbSafeKey -Name $name)) }
    }
    [pscustomobject]@{ Valid = $true; Key = $null; Tag = $tag }
}

function Resolve-TbImage {
    # The images option: {Valid, Image} where Image maps linux and windows to {publisher, offer, sku, version, hyperVGeneration}. Both families are required, every member is text of the shape the
    # plan schema pins, the generation is V1 or V2, and no member of another name is allowed.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Images)

    $fail = [pscustomobject]@{ Valid = $false; Image = $null }
    $familyName = Get-TbMemberName -InputObject $Images
    if ($null -eq $familyName -or @($familyName).Count -ne $script:OsFamilyOrder.Count) { return $fail }
    $image = [ordered]@{}
    foreach ($family in $script:OsFamilyOrder) {
        $entry = Get-TbEntry -InputObject $Images -Name $family
        if (-not $entry.Has) { return $fail }
        $memberName = Get-TbMemberName -InputObject $entry.Value
        if ($null -eq $memberName -or @($memberName).Count -ne $script:ImageMemberSet.Count) { return $fail }
        foreach ($name in $memberName) { if (-not $script:ImageMemberSet.Contains($name)) { return $fail } }
        $publisher = Get-TbText -InputObject $entry.Value -Name 'publisher'
        $offer = Get-TbText -InputObject $entry.Value -Name 'offer'
        $sku = Get-TbText -InputObject $entry.Value -Name 'sku'
        $version = Get-TbText -InputObject $entry.Value -Name 'version'
        $generation = Get-TbText -InputObject $entry.Value -Name 'hyperVGeneration'
        if (-not ((Test-TbText -Value $publisher -Pattern $script:ImageWordPattern) -and (Test-TbText -Value $offer -Pattern $script:ImageWordPattern) -and (Test-TbText -Value $sku -Pattern $script:ImageWordPattern))) { return $fail }
        if (-not (Test-TbText -Value $version -Pattern $script:ImageVersionPattern)) { return $fail }
        if ($null -eq $generation -or -not $script:GenerationSet.Contains($generation)) { return $fail }
        $image[$family] = [pscustomobject][ordered]@{ publisher = $publisher; offer = $offer; sku = $sku; version = $version; hyperVGeneration = $generation }
    }
    [pscustomobject]@{ Valid = $true; Image = $image }
}

function Resolve-TbFamilyOption {
    # The osFamilies option: {Valid, Family}. A list of the words linux and windows without a repeat, or nothing (the families found in the topology); the result is in the order linux, windows.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Entry)

    $fail = [pscustomobject]@{ Valid = $false; Family = $null }
    if (-not $Entry.Has) { return [pscustomobject]@{ Valid = $true; Family = [string[]]@() } }
    if ($Entry.Value -isnot [System.Collections.IList] -or $Entry.Value -is [string]) { return $fail }
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $Entry.Value) {
        if ($item -isnot [string] -or -not $script:OsFamilySet.Contains($item) -or -not $seen.Add($item)) { return $fail }
    }
    $ordered = [System.Collections.Generic.List[string]]::new()
    foreach ($family in $script:OsFamilyOrder) { if ($seen.Contains($family)) { $ordered.Add($family) } }
    [pscustomobject]@{ Valid = $true; Family = [string[]]$ordered.ToArray() }
}

function Test-TwinBuilderOption {
    <#
    .SYNOPSIS
        Checks the options of the module twin-builder by name (case-sensitive), type and range: {Valid, Reason, Detail, Key, Option}.

    .DESCRIPTION
        A problem is unavailable(customer-config) with a Detail that names the option and never its value: unknown-option, options, shell-size-option, shells-per-family-option, os-families-option,
        security-type-option, images-option, lab-option, add-ons-option and tags-option (Key then names the key of the twelve ForgeTags that is missing or has no usable value, or the safe name of a key that
        does not belong); a malformed Key Vault pair is key-access with the Detail credential-vault-option or credential-name-option (an empty text means that the option is not set, and a Windows shell
        without the pair is refused later, by Get-TwinComputeShell). The defaults live in the descriptor: shellSize, shellsPerOsFamily, securityType and images are required here, because the orchestrator
        merges the defaults of the descriptor before it calls the module. Option holds the checked values when Valid: ShellSize, ShellsPerOsFamily, OsFamily (empty: the families of the topology),
        SecurityType (TrustedLaunch or Standard), Image, Lab, VaultId, CredentialName and Tag (the twelve ForgeTags in order).

    .PARAMETER Tags
        The twelve ForgeTags. When it is not given the option tags of -Options is read.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Options, [AllowNull()][object]$Tags)

    $refuse = { param([string]$Detail, [string]$Reason = 'customer-config', [AllowNull()][object]$Key = $null) New-TbOptionResult -Reason $Reason -Detail $Detail -Key $Key -Option $null }
    if ($null -eq $Options) { $Options = [ordered]@{} }
    if ($Options -isnot [System.Collections.IDictionary]) { return (& $refuse 'options') }
    foreach ($key in $Options.Keys) {
        if ($key -isnot [string] -or -not $script:OptionSet.Contains($key)) { return (& $refuse 'unknown-option') }
    }

    $size = Get-TbEntry -InputObject $Options -Name 'shellSize'
    if (-not $size.Has -or $size.Value -isnot [string] -or -not $script:ApprovedSizeSet.Contains($size.Value)) { return (& $refuse 'shell-size-option') }

    $count = Get-TbEntry -InputObject $Options -Name 'shellsPerOsFamily'
    if (-not $count.Has -or ($count.Value -isnot [int] -and $count.Value -isnot [long]) -or $count.Value -lt $script:MinShellsPerFamily -or $count.Value -gt $script:MaxShellsPerFamily) { return (& $refuse 'shells-per-family-option') }

    $family = Resolve-TbFamilyOption -Entry (Get-TbEntry -InputObject $Options -Name 'osFamilies')
    if (-not $family.Valid) { return (& $refuse 'os-families-option') }

    $security = Get-TbEntry -InputObject $Options -Name 'securityType'
    $securityType = $null
    if ($security.Has -and $security.Value -is [string]) {
        if ([string]::Equals($security.Value, 'trustedLaunch', [System.StringComparison]::Ordinal)) { $securityType = 'TrustedLaunch' }
        elseif ([string]::Equals($security.Value, 'standard', [System.StringComparison]::Ordinal)) { $securityType = 'Standard' }
    }
    if ($null -eq $securityType) { return (& $refuse 'security-type-option') }

    $image = Resolve-TbImage -Images (Get-TbEntry -InputObject $Options -Name 'images').Value
    if (-not $image.Valid) { return (& $refuse 'images-option') }

    $lab = Get-TbEntry -InputObject $Options -Name 'lab'
    if ($lab.Has -and -not (Test-TbText -Value $lab.Value -Pattern $script:LabPattern)) { return (& $refuse 'lab-option') }

    $addOn = Get-TbEntry -InputObject $Options -Name 'addOns'
    if ($addOn.Has -and ($addOn.Value -isnot [System.Collections.IList] -or $addOn.Value -is [string] -or @($addOn.Value).Count -gt 0)) { return (& $refuse 'add-ons-option') }

    $tagSource = $(if ($PSBoundParameters.ContainsKey('Tags')) { $Tags } else { (Get-TbEntry -InputObject $Options -Name 'tags').Value })
    $tag = Resolve-TbTag -Tags $tagSource
    if (-not $tag.Valid) { return (& $refuse 'tags-option' 'customer-config' $tag.Key) }

    $vault = Get-TbEntry -InputObject $Options -Name 'adminCredentialVaultId'
    $vaultId = $null
    if ($vault.Has -and -not ($vault.Value -is [string] -and $vault.Value.Length -eq 0)) {
        if (-not (Test-TbText -Value $vault.Value -Pattern $script:VaultIdPattern)) { return (& $refuse 'credential-vault-option' 'key-access') }
        $vaultId = [string]$vault.Value
    }
    $credential = Get-TbEntry -InputObject $Options -Name 'adminCredentialName'
    $credentialName = $null
    if ($credential.Has -and -not ($credential.Value -is [string] -and $credential.Value.Length -eq 0)) {
        if (-not (Test-TbText -Value $credential.Value -Pattern $script:CredentialNamePattern)) { return (& $refuse 'credential-name-option' 'key-access') }
        $credentialName = [string]$credential.Value
    }

    New-TbOptionResult -Option ([pscustomobject][ordered]@{
            ShellSize         = [string]$size.Value
            ShellsPerOsFamily = [int]$count.Value
            OsFamily          = $family.Family
            SecurityType      = $securityType
            Image             = $image.Image
            Lab               = $(if ($lab.Has) { [string]$lab.Value } else { $null })
            VaultId           = $vaultId
            CredentialName    = $credentialName
            Tag               = $tag.Tag
        })
}

# ---- the shells ----

function Get-TwinComputerName {
    <#
    .SYNOPSIS
        The name of a compute shell: <prefix>-<8 hex characters>-<index>, the prefix tl for Linux and tw for Windows, the hex the start of the SHA-256 of the UTF-8 bytes of the run id.

    .DESCRIPTION
        Deterministic per run id and at most 13 characters, so it is also a valid Windows computer name (at most 15). The name of the network interface is <name>-nic and that of the OS disk <name>-osdisk.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$RunId,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$OsFamily,
        [int]$Index = 1
    )

    if (-not (Test-TbText -Value $RunId -Pattern $script:RunIdPattern)) { throw [System.ArgumentException]::new('The run id is 1 to 40 lower-case letters, digits and hyphens, and starts with a letter or a digit.', 'RunId') }
    if ($null -eq $OsFamily -or -not $script:OsFamilySet.Contains($OsFamily)) { throw [System.ArgumentException]::new('The OS family is linux or windows.', 'OsFamily') }
    if ($Index -lt 1 -or $Index -gt $script:MaxShellsPerFamily) { throw [System.ArgumentException]::new('The index of a shell is 1 to 3.', 'Index') }
    '{0}-{1}-{2}' -f $script:FamilyPrefix[$OsFamily], (Get-TbHash -RunId $RunId), $Index.ToString([System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-TbFamily {
    # The OS families to build shells for: the option osFamilies when it names some, else the families of the machines of the topology; in the order linux, windows. Read by plain assignment.
    [CmdletBinding()]
    param([AllowNull()][object]$Topology, [Parameter(Mandatory)][pscustomobject]$Option)

    if (@($Option.OsFamily).Count -gt 0) { return , [string[]]@($Option.OsFamily) }
    $found = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($machine in (Get-TbItem -InputObject $Topology -Name 'compute')) {
        $family = Get-TbText -InputObject $machine -Name 'osFamily'
        if ($null -ne $family -and $script:OsFamilySet.Contains($family)) { $null = $found.Add($family) }
    }
    $ordered = [System.Collections.Generic.List[string]]::new()
    foreach ($family in $script:OsFamilyOrder) { if ($found.Contains($family)) { $ordered.Add($family) } }
    , [string[]]$ordered.ToArray()
}

function Get-TbEligibleSubnet {
    # The subnets that a shell may use: those of the plan network with no delegation, in plan order, as {Network, Subnet}.
    [CmdletBinding()]
    param([AllowNull()][object]$Network)

    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($vnet in (Get-TbItem -InputObject $Network -Name 'vnets')) {
        foreach ($subnet in (Get-TbItem -InputObject $vnet -Name 'subnets')) {
            if ((Get-TbItem -InputObject $subnet -Name 'delegations').Count -eq 0) {
                $list.Add([pscustomobject]@{ Network = [string](Get-TbText -InputObject $vnet -Name 'name'); Subnet = [string](Get-TbText -InputObject $subnet -Name 'name') })
            }
        }
    }
    , $list.ToArray()
}

function Get-TbShellSubnet {
    # The subnet of the shells of one family: that of the first machine of the family (by id) whose network interface lies in an eligible subnet, else the first eligible subnet, else
    # $null. A machine reaches its subnet only through nics[].vmRef and nics[].subnetRef; the id of a subnet is the id of its network, /subnets/ and its name, compared ignoring case.
    [CmdletBinding()]
    param([AllowNull()][object]$Topology, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Eligible, [Parameter(Mandatory)][string]$Family)

    $comparer = [System.StringComparer]::OrdinalIgnoreCase
    $eligibleKey = [System.Collections.Generic.HashSet[string]]::new($comparer)
    foreach ($entry in $Eligible) { $null = $eligibleKey.Add(('{0}/{1}' -f $entry.Network, $entry.Subnet)) }
    $bySubnetId = [System.Collections.Generic.Dictionary[string, object]]::new($comparer)
    foreach ($network in (Get-TbItem -InputObject $Topology -Name 'networks')) {
        $networkId = Get-TbText -InputObject $network -Name 'id'
        $networkName = Get-TbText -InputObject $network -Name 'name'
        if ($null -eq $networkId -or $null -eq $networkName) { continue }
        foreach ($subnet in (Get-TbItem -InputObject $network -Name 'subnets')) {
            $subnetName = Get-TbText -InputObject $subnet -Name 'name'
            if ($null -ne $subnetName -and $eligibleKey.Contains(('{0}/{1}' -f $networkName, $subnetName))) {
                $bySubnetId[('{0}/subnets/{1}' -f $networkId, $subnetName)] = [pscustomobject]@{ Network = $networkName; Subnet = $subnetName }
            }
        }
    }
    $nicByMachine = [System.Collections.Generic.Dictionary[string, System.Collections.Generic.List[object]]]::new($comparer)
    foreach ($nic in (Get-TbOrdered -Item (Get-TbItem -InputObject $Topology -Name 'nics') -Property 'id')) {
        $machineRef = Get-TbText -InputObject $nic -Name 'vmRef'
        if ($null -eq $machineRef) { continue }
        if (-not $nicByMachine.ContainsKey($machineRef)) { $nicByMachine[$machineRef] = [System.Collections.Generic.List[object]]::new() }
        $nicByMachine[$machineRef].Add($nic)
    }
    $compute = Get-TbItem -InputObject $Topology -Name 'compute'
    $machines = @($compute | Where-Object { Test-TbEqual -Left (Get-TbText -InputObject $_ -Name 'osFamily') -Right $Family })
    foreach ($machine in (Get-TbOrdered -Item $machines -Property 'id')) {
        $machineId = Get-TbText -InputObject $machine -Name 'id'
        if ($null -eq $machineId -or -not $nicByMachine.ContainsKey($machineId)) { continue }
        foreach ($nic in $nicByMachine[$machineId]) {
            $subnetRef = Get-TbText -InputObject $nic -Name 'subnetRef'
            $place = $null
            if ($null -ne $subnetRef -and $bySubnetId.TryGetValue($subnetRef, [ref]$place)) { return $place }
        }
    }
    if ($Eligible.Count -gt 0) { return $Eligible[0] }
    $null
}

function New-TbTagSet {
    # A tag set: the twelve ForgeTags in order, then the keys of the Get-ForgeRunTag map in ordinal order, then the group-local forge-os-family when a family is given.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes nothing.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Base, [Parameter(Mandatory)][hashtable]$Run, [string]$OsFamily)

    $set = [ordered]@{}
    foreach ($key in $script:TagKey) { $set[$key] = $Base[$key] }
    $runKey = [string[]]@($Run.Keys)
    [array]::Sort($runKey, [System.StringComparer]::Ordinal)
    foreach ($key in $runKey) { $set[$key] = $Run[$key] }
    if ($PSBoundParameters.ContainsKey('OsFamily')) { $set[$script:OsFamilyTag] = $OsFamily }
    $set
}

function Get-TwinComputeShell {
    <#
    .SYNOPSIS
        The compute shells of the plan, built from the topology and the checked options: {State, Reason, Detail, Shell[], Substituted[], Added[]}.

    .DESCRIPTION
        One shell per OS family times shellsPerOsFamily: the families are the option osFamilies or, when it is empty, those of the machines of the topology, so a topology without machines has
        no shell and the builder never makes a generic machine. A Windows shell needs the Key Vault pair of the options, else the result is unavailable(key-access) with the Detail credential-reference. The
        subnet of a family is that of its first machine (by id) that has a network interface in a subnet that the plan keeps and that has no delegation, else the first such subnet, else the result is
        unavailable(topology-unsupported) with the Detail no-shell-subnet. The security type is TrustedLaunch exactly when the option says so and the image entry says V2; otherwise it is Standard, and a
        TrustedLaunch that the image could not carry is a securityType substitution with the reason gen1-image. A shell holds names and no address: its network interface gets a dynamic address from its
        subnet. Every tag set comes from Get-ForgeRunTag (-Role compute-shell, no -Lab) with the given -Now.

    .PARAMETER Network
        The Network member of Get-IsolatedNetworkPlan.

    .PARAMETER Option
        The Option member of Test-TwinBuilderOption.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Topology,
        [Parameter(Mandatory)][AllowNull()][object]$Network,
        [Parameter(Mandatory)][pscustomobject]$Option,
        [Parameter(Mandatory)][string]$RunId,
        [Parameter(Mandatory)][int]$TtlMinutes,
        [Parameter(Mandatory)][datetime]$Now
    )

    $family = Get-TbFamily -Topology $Topology -Option $Option
    foreach ($name in $family) {
        if ([string]::Equals($name, 'windows', [System.StringComparison]::Ordinal) -and ($null -eq $Option.VaultId -or $null -eq $Option.CredentialName)) {
            return (New-TbOutcome -State unavailable -Reason 'key-access' -Detail 'credential-reference' -Member @{ Shell = @(); Substituted = @(); Added = @() })
        }
    }
    $eligible = Get-TbEligibleSubnet -Network $Network
    $shell = [System.Collections.Generic.List[object]]::new()
    $substituted = [System.Collections.Generic.List[object]]::new()
    $machineAdded = [System.Collections.Generic.List[object]]::new()
    $nicAdded = [System.Collections.Generic.List[object]]::new()
    $diskAdded = [System.Collections.Generic.List[object]]::new()
    $runTag = Get-ForgeRunTag -RunId $RunId -TtlMinutes $TtlMinutes -Now $Now -Role $script:ShellRole
    foreach ($name in $family) {
        $place = Get-TbShellSubnet -Topology $Topology -Eligible $eligible -Family $name
        if ($null -eq $place) { return (New-TbOutcome -State unavailable -Reason 'topology-unsupported' -Detail 'no-shell-subnet' -Member @{ Shell = @(); Substituted = @(); Added = @() }) }
        $entry = $Option.Image[$name]
        $securityType = 'Standard'
        $downgraded = $false
        if ([string]::Equals($Option.SecurityType, 'TrustedLaunch', [System.StringComparison]::Ordinal)) {
            if ([string]::Equals($entry.hyperVGeneration, 'V2', [System.StringComparison]::Ordinal)) { $securityType = 'TrustedLaunch' } else { $downgraded = $true }
        }
        $windowsFamily = [string]::Equals($name, 'windows', [System.StringComparison]::Ordinal)
        $auth = $(if ($windowsFamily) { [ordered]@{ kind = 'keyVaultSecret'; adminCredentialVaultId = $Option.VaultId; adminCredentialName = $Option.CredentialName } } else { [ordered]@{ kind = 'ssh' } })
        for ($index = 1; $index -le $Option.ShellsPerOsFamily; $index++) {
            $shellName = Get-TwinComputerName -RunId $RunId -OsFamily $name -Index $index
            $shell.Add([pscustomobject][ordered]@{
                    name         = $shellName
                    osFamily     = $name
                    size         = $Option.ShellSize
                    image        = [pscustomobject][ordered]@{ publisher = $entry.publisher; offer = $entry.offer; sku = $entry.sku; version = $entry.version }
                    securityType = $securityType
                    subnetRef    = ('{0}/{1}' -f $place.Network, $place.Subnet)
                    auth         = [pscustomobject]$auth
                    tags         = [pscustomobject](New-TbTagSet -Base $Option.Tag -Run $runTag -OsFamily $name)
                })
            if ($downgraded) { $substituted.Add([pscustomobject][ordered]@{ kind = 'securityType'; ref = $shellName; from = 'TrustedLaunch'; to = 'Standard'; reason = 'gen1-image' }) }
            $machineAdded.Add([pscustomobject][ordered]@{ kind = 'virtualMachine'; ref = $shellName; reason = 'compute-shell' })
            $nicAdded.Add([pscustomobject][ordered]@{ kind = 'networkInterface'; ref = ('{0}-nic' -f $shellName); reason = 'compute-shell' })
            $diskAdded.Add([pscustomobject][ordered]@{ kind = 'disk'; ref = ('{0}-osdisk' -f $shellName); reason = 'compute-shell' })
        }
    }
    $added = [System.Collections.Generic.List[object]]::new()
    $added.AddRange($machineAdded)
    $added.AddRange($nicAdded)
    $added.AddRange($diskAdded)
    New-TbOutcome -State complete -Member @{ Shell = $shell.ToArray(); Substituted = $substituted.ToArray(); Added = $added.ToArray() }
}

# ---- the flavor ----

function Get-TwinFlavor {
    <#
    .SYNOPSIS
        handwritten, or avm exactly when Resolve-StageProfile over the manifest, the CELL type and the stage deploy lists an enabled row avm-blocks that the orchestrator would run.

    .DESCRIPTION
        The profile is read once. A manifest that names a module whose descriptor does not exist makes Resolve-StageProfile raise the typed StageProfileInvalid: that one error is read as handwritten (no
        such descriptor exists), every other error is the caller's. A row that is enabled and carries a reason (a module of maturity planned) is not run, so it is not avm either.

    .PARAMETER Context
        The stage context: Manifest and CellType are read.

    .PARAMETER CatalogRoot
        A catalog root of its own, for a test. The default is that of Resolve-StageProfile.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Context, [string]$CatalogRoot)

    $arguments = @{ Manifest = (Get-TbMember -InputObject $Context -Name 'Manifest'); CellType = (Get-TbText -InputObject $Context -Name 'CellType'); Stage = 'deploy' }
    if ($PSBoundParameters.ContainsKey('CatalogRoot')) { $arguments['CatalogRoot'] = $CatalogRoot }
    try { $profileRow = Resolve-StageProfile @arguments }
    catch {
        if ([string]::Equals($_.FullyQualifiedErrorId, 'StageProfileInvalid', [System.StringComparison]::Ordinal)) { return 'handwritten' }
        throw
    }
    foreach ($row in $profileRow) {
        $enabled = Get-TbMember -InputObject $row -Name 'enabled'
        if ((Test-TbEqual -Left (Get-TbText -InputObject $row -Name 'id') -Right $script:AvmModuleId) -and $enabled -is [bool] -and $enabled -and $null -eq (Get-TbMember -InputObject $row -Name 'reason')) { return 'avm' }
    }
    'handwritten'
}

# ---- the plan ----

function Get-TbGroupDetail {
    # $null when the name of the group suits the state that the caller read, else the Detail of the conflict (the reasons of Test-TwinGroupAdoptable): the source group first, then in create mode
    # anything but the exact derived name, in adopt mode a malformed name and a name without an allowed prefix.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][string]$Name, [Parameter(Mandatory)][string]$RunId, [AllowNull()][string]$SourceCellRg, [Parameter(Mandatory)][string]$State)

    if (-not [string]::IsNullOrWhiteSpace($SourceCellRg) -and (Test-TbEqual -Left $Name -Right $SourceCellRg.Trim() -IgnoreCase)) { return 'source-group' }
    if (Test-TbEqual -Left $State -Right 'absent') {
        if (Test-TbEqual -Left $Name -Right ($script:CreateGroupPrefix + $RunId)) { return $null }
        return 'group-name'
    }
    if (-not (Test-TbText -Value $Name -Pattern $script:GroupNamePattern)) { return 'group-name' }
    foreach ($prefix in $script:AllowedGroupPrefix) {
        if ($Name.Length -gt $prefix.Length -and $Name.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    }
    'prefix'
}

function Test-TwinGroupName {
    <#
    .SYNOPSIS
        Whether the name of the twin group can be used in any state of the group, judged before the group is read: {Create, Adopt, Detail}.

    .DESCRIPTION
        Create is true for exactly rg-forge-dt-16c-<RunId> (the twin role of Get-TwinGroupName); Adopt is true for a well-formed name with an allowed prefix; the source group (SourceCellRg, ignoring
        case) is neither. Detail is $null when either is true, else source-group or group-name: a name that no state of the group accepts is a conflict that needs no read of the group, which is
        what keeps the stage module from reading a group that it may not touch. It is the check that New-TwinPlan makes once the state is known, taken for both states.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Name,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$RunId,
        [AllowNull()][AllowEmptyString()][string]$SourceCellRg
    )

    if (-not (Test-TbText -Value $RunId -Pattern $script:RunIdPattern)) { throw [System.ArgumentException]::new('The run id is 1 to 40 lower-case letters, digits and hyphens, and starts with a letter or a digit.', 'RunId') }
    $asCreate = Get-TbGroupDetail -Name $Name -RunId $RunId -SourceCellRg $SourceCellRg -State 'absent'
    $asAdopt = Get-TbGroupDetail -Name $Name -RunId $RunId -SourceCellRg $SourceCellRg -State 'owned-by-run'
    [pscustomobject][ordered]@{
        Create = ($null -eq $asCreate)
        Adopt  = ($null -eq $asAdopt)
        Detail = $(if ($null -eq $asCreate -or $null -eq $asAdopt) { $null } else { $asCreate })
    }
}

function Get-TbContextProblem {
    # The first problem of the context that the plan reads, as {Detail, RunId, Region, Ttl}: run-id, region or ttl (customer-config); Detail is $null when the context is usable.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Context)

    $runId = Get-TbText -InputObject $Context -Name 'RunId'
    $region = Get-TbText -InputObject $Context -Name 'Region'
    $ttl = (Get-TbEntry -InputObject (Get-TbMember -InputObject $Context -Name 'Extension') -Name 'TtlMinutes').Value
    $detail = $null
    if (-not (Test-TbText -Value $runId -Pattern $script:RunIdPattern)) { $detail = 'run-id' }
    elseif (-not (Test-TbText -Value $region -Pattern $script:RegionPattern)) { $detail = 'region' }
    elseif (($ttl -isnot [int] -and $ttl -isnot [long]) -or $ttl -lt $script:MinTtlMinutes -or $ttl -gt $script:MaxTtlMinutes) { $detail = 'ttl' }
    [pscustomobject]@{ Detail = $detail; RunId = $runId; Region = $region; Ttl = $(if ($null -eq $detail) { [int]$ttl } else { 0 }) }
}

function New-TwinPlan {
    <#
    .SYNOPSIS
        Builds the plan of the twin from a SourceTopology: {State, Reason, Detail, Plan, Scope}. Pure: it reads nothing and writes nothing.

    .DESCRIPTION
        The order of the checks is the order of the parameters: the context (run id, region, ttl: customer-config), the options (Test-TwinBuilderOption), the group (twin-group-conflict with the Detail of
        the reason), the network (Get-IsolatedNetworkPlan: topology-unsupported with the Detail unknown-next-hop or rule-ports) and the shells (Get-TwinComputeShell: key-access, or
        topology-unsupported with the Detail no-shell-subnet). A refusal is State unavailable with Plan and Scope $null.

        State is complete when only by-design omissions and substitutions happened; partial with the Reason max-items when limits.truncated of the topology is not empty, else with the Reason
        topology-unsupported for more than one network (Detail several-networks) or for a security rule that names an application security group (Detail asg-reference). Scope is {unit kind, total 8,
        inspected 8 less the kinds that were cut}. Both artifacts are written for complete and for partial.

        The group is the TwinRg of the context. GroupState is what the caller read with Get-TwinGroupState and decided with Test-TwinGroupAdoptable: absent (mode create: the name must be exactly
        rg-forge-dt-16c-<RunId>), owned-by-run (mode adopt: an allowed prefix) or other (a conflict, whose Detail the caller gives in -GroupDetail). The source group is never used.

    .PARAMETER Topology
        A parsed, valid SourceTopology (Test-SourceTopology).

    .PARAMETER Context
        The stage context: RunId, Region, TwinRg, SourceCellRg and Extension.TtlMinutes are read.

    .PARAMETER Options
        The options of the module (Test-TwinBuilderOption).

    .PARAMETER Tags
        The twelve ForgeTags. When it is not given the option tags is read.

    .PARAMETER Now
        The one instant that every call of Get-ForgeRunTag counts the expiry from (a UTC or local time, never of the kind Unspecified). The entrypoint reads the clock once and passes it; when it is not given
        the clock is read once here.

    .PARAMETER Flavor
        handwritten (default) or avm (Get-TwinFlavor).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes nothing.')]
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Topology,
        [Parameter(Mandatory)][AllowNull()][object]$Context,
        [Parameter(Mandatory)][AllowNull()][object]$Options,
        [AllowNull()][object]$Tags,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$GroupState,
        [datetime]$Now,
        [AllowNull()][AllowEmptyString()][string]$Flavor = 'handwritten',
        [AllowNull()][AllowEmptyString()][string]$GroupDetail
    )

    if ($null -eq $Topology -or $Topology -is [string] -or $Topology -is [System.ValueType] -or $Topology -is [System.Collections.IList]) { throw [System.ArgumentException]::new('The topology is not an object.', 'Topology') }
    if ($null -eq $GroupState -or -not $script:GroupStateSet.Contains($GroupState)) { throw [System.ArgumentException]::new('The group state is absent, owned-by-run or other.', 'GroupState') }
    if ($null -eq $Flavor -or -not $script:FlavorSet.Contains($Flavor)) { throw [System.ArgumentException]::new('The flavor is handwritten or avm.', 'Flavor') }
    if (-not [string]::IsNullOrEmpty($GroupDetail) -and -not $script:ConflictDetailSet.Contains($GroupDetail)) { throw [System.ArgumentException]::new('The group detail is a reason of Test-TwinGroupAdoptable or group-unreadable.', 'GroupDetail') }
    $instant = $(if ($PSBoundParameters.ContainsKey('Now')) { $Now } else { [datetime]::UtcNow })

    $facts = Get-TbContextProblem -Context $Context
    if ($null -ne $facts.Detail) { return (New-TbRefusal -Reason 'customer-config' -Detail $facts.Detail) }
    $optionArguments = @{ Options = $Options }
    if ($PSBoundParameters.ContainsKey('Tags')) { $optionArguments['Tags'] = $Tags }
    $option = Test-TwinBuilderOption @optionArguments
    if ($option.Valid -eq $false) { return (New-TbRefusal -Reason $option.Reason -Detail $option.Detail -Member @{ Key = $option.Key }) }

    $groupName = Get-TbText -InputObject $Context -Name 'TwinRg'
    $conflict = $(if (Test-TbEqual -Left $GroupState -Right 'other') { $(if ([string]::IsNullOrEmpty($GroupDetail)) { 'group-name' } else { $GroupDetail }) } else { Get-TbGroupDetail -Name $groupName -RunId $facts.RunId -SourceCellRg (Get-TbText -InputObject $Context -Name 'SourceCellRg') -State $GroupState })
    if ($null -ne $conflict) { return (New-TbRefusal -Reason 'twin-group-conflict' -Detail $conflict) }

    $network = Get-IsolatedNetworkPlan -Topology $Topology
    if ($network.State -ceq 'unavailable') { return (New-TbRefusal -Reason $network.Reason -Detail $network.Detail) }
    $shell = Get-TwinComputeShell -Topology $Topology -Network $network.Network -Option $option.Option -RunId $facts.RunId -TtlMinutes $facts.Ttl -Now $instant
    if ($shell.State -ceq 'unavailable') { return (New-TbRefusal -Reason $shell.Reason -Detail $shell.Detail) }

    $runArguments = @{ RunId = $facts.RunId; TtlMinutes = $facts.Ttl; Now = $instant }
    if ($null -ne $option.Option.Lab) { $runArguments['Lab'] = $option.Option.Lab }
    $groupTag = New-TbTagSet -Base $option.Option.Tag -Run (Get-ForgeRunTag @runArguments)
    $identityName = $script:IdentityNamePrefix + (Get-TbHash -RunId $facts.RunId)
    $added = [System.Collections.Generic.List[object]]::new()
    $added.Add([pscustomobject][ordered]@{ kind = 'identity'; ref = $identityName; reason = 'twin-only' })
    $added.AddRange([object[]]$shell.Added)

    $plan = [pscustomobject][ordered]@{
        schemaVersion = $script:SchemaVersion
        runId         = $facts.RunId
        group         = [pscustomobject][ordered]@{ name = $groupName; mode = $(if (Test-TbEqual -Left $GroupState -Right 'absent') { 'create' } else { 'adopt' }); region = $facts.Region }
        tags          = [pscustomobject]$groupTag
        network       = $network.Network
        compute       = [pscustomobject][ordered]@{ shells = [object[]]$shell.Shell }
        identity      = [pscustomobject][ordered]@{ name = $identityName }
        omitted       = [object[]]$network.Omitted
        substituted   = [object[]](@($network.Substituted) + @($shell.Substituted))
        added         = $added.ToArray()
        addOns        = [object[]]@()
        flavor        = $Flavor
    }

    $truncated = Get-TbItem -InputObject (Get-TbMember -InputObject $Topology -Name 'limits') -Name 'truncated'
    $cut = [System.Math]::Min($truncated.Count, $script:TopologyKindTotal)
    $scope = [pscustomobject][ordered]@{ unit = 'kind'; total = $script:TopologyKindTotal; inspected = ($script:TopologyKindTotal - $cut) }
    $networkCount = (Get-TbItem -InputObject $Topology -Name 'networks').Count
    $outcome = @{ State = 'complete' }
    if ($truncated.Count -gt 0) { $outcome = @{ State = 'partial'; Reason = 'max-items' } }
    elseif ($networkCount -gt 1) { $outcome = @{ State = 'partial'; Reason = 'topology-unsupported'; Detail = 'several-networks' } }
    elseif (@($network.Omitted | Where-Object { Test-TbEqual -Left $_.kind -Right 'securityRule' }).Count -gt 0) { $outcome = @{ State = 'partial'; Reason = 'topology-unsupported'; Detail = 'asg-reference' } }
    New-TbOutcome @outcome -Member @{ Plan = $plan; Scope = $scope; Key = $null }
}

# ---- the check of a plan ----

function Add-TbDuplicateProblem {
    # Adds the token once when two items of the list have the same name (ordinal, ignoring case: Azure names do not differ by case).
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem, [AllowNull()][object[]]$Item, [Parameter(Mandatory)][string]$Token)

    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in @($Item)) {
        $name = Get-TbText -InputObject $entry -Name 'name'
        if ($null -ne $name -and -not $seen.Add($name)) { $Problem.Add($Token); return }
    }
}

function Get-TbReferenceProblem {
    # The references between the parts of a plan and the names that must be unique: tokens reference:<what>, duplicate:<what>, rule-priority and computer-name.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$Plan)

    $problem = [System.Collections.Generic.List[string]]::new()
    $comparer = [System.StringComparer]::OrdinalIgnoreCase
    $network = Get-TbMember -InputObject $Plan -Name 'network'
    $vnets = Get-TbItem -InputObject $network -Name 'vnets'
    $groups = Get-TbItem -InputObject $network -Name 'securityGroups'
    $tables = Get-TbItem -InputObject $network -Name 'routeTables'
    $zones = Get-TbItem -InputObject $network -Name 'privateDnsZones'
    $shells = Get-TbItem -InputObject (Get-TbMember -InputObject $Plan -Name 'compute') -Name 'shells'
    $groupName = [System.Collections.Generic.HashSet[string]]::new($comparer)
    foreach ($entry in $groups) { $null = $groupName.Add([string](Get-TbText -InputObject $entry -Name 'name')) }
    $tableName = [System.Collections.Generic.HashSet[string]]::new($comparer)
    foreach ($entry in $tables) { $null = $tableName.Add([string](Get-TbText -InputObject $entry -Name 'name')) }
    $vnetName = [System.Collections.Generic.HashSet[string]]::new($comparer)
    $subnetKey = [System.Collections.Generic.HashSet[string]]::new($comparer)
    foreach ($vnet in $vnets) {
        $name = [string](Get-TbText -InputObject $vnet -Name 'name')
        $null = $vnetName.Add($name)
        $subnets = Get-TbItem -InputObject $vnet -Name 'subnets'
        Add-TbDuplicateProblem -Problem $problem -Item $subnets -Token 'duplicate:subnet'
        foreach ($subnet in $subnets) {
            $null = $subnetKey.Add(('{0}/{1}' -f $name, [string](Get-TbText -InputObject $subnet -Name 'name')))
            $nsg = Get-TbText -InputObject $subnet -Name 'nsg'
            if ($null -ne $nsg -and -not $groupName.Contains($nsg)) { $problem.Add('reference:nsg') }
            $table = Get-TbText -InputObject $subnet -Name 'routeTable'
            if ($null -ne $table -and -not $tableName.Contains($table)) { $problem.Add('reference:route-table') }
        }
    }
    foreach ($zone in $zones) {
        foreach ($linked in (Get-TbItem -InputObject $zone -Name 'linkedVnets')) { if ($linked -isnot [string] -or -not $vnetName.Contains($linked)) { $problem.Add('reference:zone-link') } }
    }
    foreach ($group in $groups) {
        $rules = Get-TbItem -InputObject $group -Name 'rules'
        Add-TbDuplicateProblem -Problem $problem -Item $rules -Token 'duplicate:rule'
        $priority = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($rule in $rules) {
            if (-not $priority.Add(('{0}/{1}' -f (Get-TbText -InputObject $rule -Name 'direction'), (Get-TbMember -InputObject $rule -Name 'priority')))) { $problem.Add('rule-priority') }
        }
    }
    foreach ($table in $tables) { Add-TbDuplicateProblem -Problem $problem -Item (Get-TbItem -InputObject $table -Name 'routes') -Token 'duplicate:route' }
    Add-TbDuplicateProblem -Problem $problem -Item $vnets -Token 'duplicate:network'
    Add-TbDuplicateProblem -Problem $problem -Item $groups -Token 'duplicate:security-group'
    Add-TbDuplicateProblem -Problem $problem -Item $tables -Token 'duplicate:route-table'
    Add-TbDuplicateProblem -Problem $problem -Item $zones -Token 'duplicate:zone'
    Add-TbDuplicateProblem -Problem $problem -Item $shells -Token 'duplicate:shell'
    foreach ($shell in $shells) {
        if (-not $subnetKey.Contains([string](Get-TbText -InputObject $shell -Name 'subnetRef'))) { $problem.Add('reference:subnet-ref') }
        $shellName = [string](Get-TbText -InputObject $shell -Name 'name')
        if ((Test-TbEqual -Left (Get-TbText -InputObject $shell -Name 'osFamily') -Right 'windows') -and $shellName.Length -gt $script:MaxWindowsComputerNameLength) { $problem.Add('computer-name') }
    }
    , [string[]]$problem.ToArray()
}

function Get-TbTagProblem {
    # The tags of a plan: the run tags of the group agree with the run id, and every shell carries the run, the expiry and the twelve ForgeTags of the group and its own family: tokens tags:<what>.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$Plan)

    $problem = [System.Collections.Generic.List[string]]::new()
    $runId = Get-TbText -InputObject $Plan -Name 'runId'
    $tag = Get-TbMember -InputObject $Plan -Name 'tags'
    $text = { param($Source, [string]$Name) ConvertTo-TbTagText -Value (Get-TbMember -InputObject $Source -Name $Name) }
    if (-not (Test-TbEqual -Left (& $text $tag 'drillId') -Right $runId) -or -not (Test-TbEqual -Left (& $text $tag 'forge-drill-id') -Right $runId)) { $problem.Add('tags:run-id') }
    $ttl = & $text $tag 'forge-ttl-minutes'
    if (-not (Test-TbText -Value $ttl -Pattern '\A[1-9][0-9]{0,4}\z') -or [int]$ttl -gt $script:MaxTtlMinutes) { $problem.Add('tags:ttl') }
    $expires = & $text $tag 'forge-expires-utc'
    if (-not (Test-TbText -Value $expires -Pattern '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z')) { $problem.Add('tags:expires') }
    foreach ($shell in (Get-TbItem -InputObject (Get-TbMember -InputObject $Plan -Name 'compute') -Name 'shells')) {
        $own = Get-TbMember -InputObject $shell -Name 'tags'
        if (-not (Test-TbEqual -Left (& $text $own 'drillId') -Right $runId) -or -not (Test-TbEqual -Left (& $text $own 'forge-expires-utc') -Right $expires)) { $problem.Add('tags:shell-run') }
        foreach ($key in $script:TagKey) { if (-not (Test-TbEqual -Left (& $text $own $key) -Right (& $text $tag $key))) { $problem.Add('tags:shell-forge-tags'); break } }
        if (-not (Test-TbEqual -Left (& $text $own $script:OsFamilyTag) -Right (Get-TbText -InputObject $shell -Name 'osFamily'))) { $problem.Add('tags:shell-os-family') }
    }
    , [string[]]$problem.ToArray()
}

function Get-TbAddedProblem {
    # The added items of a plan are exactly the identity and, for each shell, its machine, network interface and OS disk (as New-TwinPlan lists them): the token added:mismatch.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$Plan)

    $expected = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $null = $expected.Add(('identity|{0}|twin-only' -f (Get-TbText -InputObject (Get-TbMember -InputObject $Plan -Name 'identity') -Name 'name')))
    foreach ($shell in (Get-TbItem -InputObject (Get-TbMember -InputObject $Plan -Name 'compute') -Name 'shells')) {
        $name = [string](Get-TbText -InputObject $shell -Name 'name')
        $null = $expected.Add(('virtualMachine|{0}|compute-shell' -f $name))
        $null = $expected.Add(('networkInterface|{0}-nic|compute-shell' -f $name))
        $null = $expected.Add(('disk|{0}-osdisk|compute-shell' -f $name))
    }
    $actual = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $items = Get-TbItem -InputObject $Plan -Name 'added'
    foreach ($item in $items) { $null = $actual.Add(('{0}|{1}|{2}' -f (Get-TbText -InputObject $item -Name 'kind'), (Get-TbText -InputObject $item -Name 'ref'), (Get-TbText -InputObject $item -Name 'reason'))) }
    if ($items.Count -ne $expected.Count -or -not $actual.SetEquals($expected)) { return , [string[]]@('added:mismatch') }
    , [string[]]@()
}

function Test-TbSchema {
    # Whether the text of a plan satisfies twin-plan.schema.json. Test-Json has a five second regular-expression limit and answers false for a process that is starved, so a false is asked again.
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][string]$Text)

    for ($attempt = 1; $attempt -le $script:SchemaAttempts; $attempt++) {
        try { $valid = Test-Json -Json $Text -SchemaFile $script:SchemaPath -ErrorAction SilentlyContinue }
        catch [System.Management.Automation.RuntimeException] { $valid = $false }
        if ($valid -eq $true) { return $true }
    }
    $false
}

function Test-TwinPlan {
    <#
    .SYNOPSIS
        Judges a plan (-Plan, -Json or -Path): {Valid, Errors}. Errors are short tokens that name no value, ordered ordinally.

    .DESCRIPTION
        The schema first (token schema, and nothing else is judged for a plan that breaks it), then the references between the parts (reference:<what>, duplicate:<what>, rule-priority,
        computer-name), the tags (tags:<what>), the added items (added:mismatch), the name of the group in mode create (group-name) and the one isolation rule table of IsolatedReip.psm1
        (isolation:<rule>). -Json and -Path judge the text as written, so the date that ConvertFrom-Json makes of an expiry tag never alters what the schema sees; -Plan serialises the object first
        (ConvertTo-ScanJson, depth 20). A missing or unreadable file, an empty text and a plan that is not JSON are the token schema.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Plan')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Plan')][AllowNull()][object]$Plan,
        [Parameter(Mandatory, ParameterSetName = 'Json')][AllowNull()][AllowEmptyString()][string]$Json,
        [Parameter(Mandatory, ParameterSetName = 'Path')][AllowNull()][AllowEmptyString()][string]$Path
    )

    $verdict = { param([string[]]$Token) [pscustomobject][ordered]@{ Valid = ($Token.Count -eq 0); Errors = [string[]]$Token } }
    $text = $null
    switch ($PSCmdlet.ParameterSetName) {
        'Plan' { if ($null -ne $Plan) { $text = ConvertTo-ScanJson -InputObject $Plan -Depth 20 } }
        'Json' { $text = $Json }
        'Path' {
            try { $text = [System.IO.File]::ReadAllText($Path) }
            catch [System.Management.Automation.RuntimeException] { $text = $null }
        }
    }
    if ([string]::IsNullOrEmpty($text) -or -not (Test-TbSchema -Text $text)) { return (& $verdict @('schema')) }
    $document = ConvertFrom-Json -InputObject $text
    $problem = [System.Collections.Generic.List[string]]::new()
    $problem.AddRange([string[]](Get-TbReferenceProblem -Plan $document))
    $problem.AddRange([string[]](Get-TbTagProblem -Plan $document))
    $problem.AddRange([string[]](Get-TbAddedProblem -Plan $document))
    $group = Get-TbMember -InputObject $document -Name 'group'
    if ((Test-TbEqual -Left (Get-TbText -InputObject $group -Name 'mode') -Right 'create') -and -not (Test-TbEqual -Left (Get-TbText -InputObject $group -Name 'name') -Right ($script:CreateGroupPrefix + (Get-TbText -InputObject $document -Name 'runId')))) { $problem.Add('group-name') }
    foreach ($violation in (Test-TwinIsolation -Plan $document).Violation) { $problem.Add(('isolation:{0}' -f $violation.Rule)) }
    $unique = [System.Collections.Generic.SortedSet[string]]::new($problem, [System.StringComparer]::Ordinal)
    & $verdict ([string[]]@($unique))
}

# ---- the parameters of the stack template ----

function Copy-TbTag {
    # A tag set as an ordered dictionary of text (a date that ConvertFrom-Json made of an ISO text is written back as text).
    [CmdletBinding()]
    param([AllowNull()][object]$Tags)

    $copy = [ordered]@{}
    $name = Get-TbMemberName -InputObject $Tags
    if ($null -eq $name) { return $copy }
    foreach ($key in $name) {
        $value = (Get-TbEntry -InputObject $Tags -Name $key).Value
        $text = ConvertTo-TbTagText -Value $value
        $copy[$key] = $(if ($null -ne $text) { $text } else { [string]$value })
    }
    $copy
}

function Get-TbParameterShell {
    # The shells as the template takes them: the members of the plan without auth (the Key Vault pair is two parameters of its own), the tags as text.
    [CmdletBinding()]
    param([AllowNull()][object]$Plan)

    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($shell in (Get-TbItem -InputObject (Get-TbMember -InputObject $Plan -Name 'compute') -Name 'shells')) {
        $image = Get-TbMember -InputObject $shell -Name 'image'
        $list.Add([pscustomobject][ordered]@{
                name         = Get-TbText -InputObject $shell -Name 'name'
                osFamily     = Get-TbText -InputObject $shell -Name 'osFamily'
                size         = Get-TbText -InputObject $shell -Name 'size'
                image        = [pscustomobject][ordered]@{ publisher = (Get-TbText -InputObject $image -Name 'publisher'); offer = (Get-TbText -InputObject $image -Name 'offer'); sku = (Get-TbText -InputObject $image -Name 'sku'); version = (Get-TbText -InputObject $image -Name 'version') }
                securityType = Get-TbText -InputObject $shell -Name 'securityType'
                subnetRef    = Get-TbText -InputObject $shell -Name 'subnetRef'
                tags         = [pscustomobject](Copy-TbTag -Tags (Get-TbMember -InputObject $shell -Name 'tags'))
            })
    }
    , $list.ToArray()
}

function ConvertTo-TwinBicepParameters {
    <#
    .SYNOPSIS
        Turns a plan into the parameters file of main.bicep: {State, Reason, Detail, Parameters}, Parameters being { parameters: { <name>: { value } } }.

    .DESCRIPTION
        The parameters are the param names of main.bicep: location (the region of the group), groupName, groupMode, tags (the group tag set), vnets, securityGroups, routeTables, privateDnsZones, shells (the
        shells without auth), identityName and primaryVnetName (the network of the first shell, else the first network, else empty: the template returns its id as vnetId); adminSshPublicKey when a Linux
        shell is planned; adminCredentialVaultId and adminCredentialName when a Windows shell is planned; networkFlavor only for the flavor avm. The file has no $schema member and holds no password,
        secret or key: the SSH public key is the one named exception, and a Linux shell without a key of the accepted shape is unavailable(customer-config) with the Detail ssh-key. The key is
        never returned anywhere but in Parameters, and a message never repeats it. A Windows shell whose Key Vault pair is missing, or differs from that of another Windows shell, is unavailable(key-access)
        with the Detail credential-reference.

    .PARAMETER SshPublicKey
        The public key line of the Linux shells; ignored when the plan has none.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is part of the interface of the module.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][object]$Plan, [AllowNull()][object]$SshPublicKey)

    $refuse = { param([string]$Reason, [string]$Detail) New-TbOutcome -State unavailable -Reason $Reason -Detail $Detail -Member @{ Parameters = $null } }
    $shells = Get-TbItem -InputObject (Get-TbMember -InputObject $Plan -Name 'compute') -Name 'shells'
    $hasLinux = $false
    $vaultId = $null
    $credentialName = $null
    foreach ($shell in $shells) {
        $family = Get-TbText -InputObject $shell -Name 'osFamily'
        if (Test-TbEqual -Left $family -Right 'linux') { $hasLinux = $true; continue }
        $auth = Get-TbMember -InputObject $shell -Name 'auth'
        $shellVault = Get-TbText -InputObject $auth -Name 'adminCredentialVaultId'
        $shellName = Get-TbText -InputObject $auth -Name 'adminCredentialName'
        if ($null -eq $shellVault -or $null -eq $shellName) { return (& $refuse 'key-access' 'credential-reference') }
        if ($null -eq $vaultId) { $vaultId = $shellVault; $credentialName = $shellName }
        elseif (-not (Test-TbEqual -Left $vaultId -Right $shellVault) -or -not (Test-TbEqual -Left $credentialName -Right $shellName)) { return (& $refuse 'key-access' 'credential-reference') }
    }
    if ($hasLinux -and -not (Test-TwinSshPublicKey -Value $SshPublicKey)) { return (& $refuse 'customer-config' 'ssh-key') }

    $group = Get-TbMember -InputObject $Plan -Name 'group'
    $network = Get-TbMember -InputObject $Plan -Name 'network'
    $vnets = Get-TbItem -InputObject $network -Name 'vnets'
    $primary = ''
    if (@($shells).Count -gt 0) { $primary = ([string](Get-TbText -InputObject @($shells)[0] -Name 'subnetRef')).Split('/')[0] }
    elseif (@($vnets).Count -gt 0) { $primary = [string](Get-TbText -InputObject @($vnets)[0] -Name 'name') }

    $value = [ordered]@{
        location        = Get-TbText -InputObject $group -Name 'region'
        groupName       = Get-TbText -InputObject $group -Name 'name'
        groupMode       = Get-TbText -InputObject $group -Name 'mode'
        tags            = [pscustomobject](Copy-TbTag -Tags (Get-TbMember -InputObject $Plan -Name 'tags'))
        vnets           = [object[]]$vnets
        securityGroups  = [object[]](Get-TbItem -InputObject $network -Name 'securityGroups')
        routeTables     = [object[]](Get-TbItem -InputObject $network -Name 'routeTables')
        privateDnsZones = [object[]](Get-TbItem -InputObject $network -Name 'privateDnsZones')
        shells          = [object[]](Get-TbParameterShell -Plan $Plan)
        identityName    = Get-TbText -InputObject (Get-TbMember -InputObject $Plan -Name 'identity') -Name 'name'
        primaryVnetName = $primary
    }
    if ($hasLinux) { $value['adminSshPublicKey'] = [string]$SshPublicKey }
    if ($null -ne $vaultId) { $value['adminCredentialVaultId'] = $vaultId; $value['adminCredentialName'] = $credentialName }
    if (Test-TbEqual -Left (Get-TbText -InputObject $Plan -Name 'flavor') -Right 'avm') { $value['networkFlavor'] = 'avm' }

    $parameter = [ordered]@{}
    foreach ($name in $value.Keys) { $parameter[$name] = [pscustomobject][ordered]@{ value = $value[$name] } }
    New-TbOutcome -State complete -Member @{ Parameters = [pscustomobject][ordered]@{ parameters = [pscustomobject]$parameter } }
}

Export-ModuleMember -Function New-TwinPlan, Get-TwinComputeShell, Get-TwinComputerName, Test-TwinPlan, ConvertTo-TwinBicepParameters, Get-TwinFlavor, Test-TwinBuilderOption, Test-TwinSshPublicKey, Test-TwinGroupName
