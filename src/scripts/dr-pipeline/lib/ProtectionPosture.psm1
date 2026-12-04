#Requires -Version 7.4

<#
.SYNOPSIS
    The protection posture reader: the baseline, the findings, the overrides, the gate decision and the posture report.

.DESCRIPTION
        Read-PostureBaseline        -Path <string>                                                          PIF-2
        New-PostureFinding          -Check -Vault -Baseline [-Preview] [-Detail]                            PIF-3
        Resolve-PostureOverride     -Findings -Overrides [-NowUtc]                                          PIF-4
        Get-ProtectionPosture       -Scope [-Baseline] [-Context] [-ModuleResults] [-Profile]               PIF-5
        Get-PostureGateDecision     -Results -Profile [-Applied] [-NowUtc]                                  PIF-6

    The reader never changes a setting: it reads module results and the artifacts that the posture modules write, calls Get-VaultFacts and the
    functions of the stage, and writes only a folder of its own under the temporary folder, which it removes. The one block of constants of the group
    comes first below: the states, severities, check ids, override tokens, reasons and the owner of each vault fact.

    Baseline. Read-PostureBaseline returns { id, version, settings, checks }: checks maps each check id to { severity, title, remediation } and,
    for a check that has variants, severityByDetail (the severity of a variant, keyed by the detail that a module passes to New-PostureFinding,
    compared without regard to case). A file that is missing, is not UTF-8, is not JSON or breaks posture-baseline.schema.json raises BaselineInvalid,
    which a module turns into unavailable(baseline-invalid).

    Findings. New-PostureFinding returns a stage-result finding: the severity of the check (of its variant when -Detail names one), capped at medium by
    -Preview, the title (with the detail in brackets), the category of the module that owns the check and the remediation of the baseline.

    Overrides. An override is { checkId, vaultId, reason, approvedBy, approvedAtUtc, expiresUtc }; a valid one lowers each matching finding
    above info to info and is recorded in applied (with the number of findings it lowered); a rejected one, with the first token that fires (missing-
    member, bad-timestamp, bad-vault, unknown-check, approved-in-future, over-90-days, expired), changes no finding, is recorded in rejected (never with
    the approver) and adds one medium override-invalid finding. A timestamp is a string of exactly the form yyyy-MM-ddTHH:mm:ssZ, or a [datetime] that
    is not of kind Unspecified or a [datetimeoffset] (ConvertFrom-Json reads a date text as a date before the reader sees it), with no fraction of a
    second.

    Gate decision. The block rule is the one of Get-StageGateOutcome (a gate-mode module with a high or critical finding, or a
    gate-mode required module whose coverage is partial, skipped or unavailable); the profile row of a module, when there is one, gives its mode and
    required, otherwise the result's own do. pass needs at least one result, every coverage complete or not-applicable, no applied override and no finding
    of severity low or higher; anything else that is not a block is warn; no result is warn with no-module-ran. The reasons are <code>:<module-id> in
    module id order (ordinal): gate-finding and required-incomplete first, then advisory-finding and coverage-incomplete (a blocked module gives no
    warning of its own), then override:<checkId> for each applied override. NowUtc is listed by PIF-6 and has no effect.

    Report. Called with module results and a context, Get-ProtectionPosture reads posture/<module-id>.json of each module that
    has a result, takes each vault fact from the module that owns it (an owner with no artifact gives the Unknown fact), fills items from the
    inventory (protected and neverDrilled only when its coverage is complete and neverDrilled is at most protected), and decides the gate. Called with
    a context only, it runs the protect stage and counts every enabled row of the profile (the profile is then the operator's decision about what the
    stage includes, and the gate is the gate of the protect stage); called with neither, it builds a placeholder context, keeps only the rows of the modules
    whose descriptor says group protection-posture, the eight of this reader (a placeholder context cannot read anything for a module of another group, so
    such a module would add reasons and findings and no information, and a row of it that is gate and required would turn a posture that it cannot read
    into a block; the same selection holds when a standalone call is given a -Profile), runs the stage with useTwinContext false on the rows
    of restore-readiness and air-gap-pattern, reads the vault facts once first when the scope names vaults and copies them to the rows whose
    descriptor declares vaultIds, and removes its folder in finally. The report is checked against protection-posture.schema.json before it is
    returned. The report ends with modulesCounted: the id of each module whose result it counted, each once, in ordinal order (a call with results lists the ids that it
    was given, a call with a context the results of every enabled row that the stage returned, a call with neither the results of the rows of group protection-posture that the stage ran).
    An artifact that is not valid raises PostureArtifactInvalid.

    Typed errors (an ErrorRecord whose id is the name; no message repeats a value): BaselineInvalid, PostureArgumentInvalid, PostureArtifactInvalid,
    PostureReportInvalid and PostureSchemaInvalid (a schema that is missing or would accept an empty object). The module is ASCII, holds no GUID literal
    and exports the five functions.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# A plain import, no -Force: a test that mocks a function of these modules in the scope of this module keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageProfile.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageOrchestrator.psm1')
Import-Module (Join-Path $PSScriptRoot 'VaultFacts.psm1')

# ---- the one block of constants of the group: states, severities, check ids, override tokens, reasons, owners ----

$script:CoverageState = [string[]]@('complete', 'partial', 'skipped', 'unavailable', 'not-applicable')
$script:IncompleteState = [string[]]@('partial', 'skipped', 'unavailable')
$script:Severity = [string[]]@('critical', 'high', 'medium', 'low', 'info')
$script:BlockingSeverity = [string[]]@('critical', 'high')
$script:GateDecision = [string[]]@('pass', 'warn', 'block')
$script:Mode = [string[]]@('gate', 'advisory')

# The check registry: <module>.<check>. override-invalid is not a check of the baseline: the reader builds that finding.
$script:CheckId = [string[]]@(
    'vault-immutability.state', 'vault-immutability.duration'
    'vault-resource-guard.association', 'vault-resource-guard.isolation'
    'vault-soft-delete.state', 'vault-soft-delete.retention'
    'vault-network.restore-path', 'vault-network.public-access'
    'vault-cmk.key-choice', 'vault-cmk.key-vault-protection'
    'restore-readiness.cross-region', 'restore-readiness.cross-subscription', 'restore-readiness.zonal', 'restore-readiness.vault-tier'
    'air-gap-pattern.vault-isolation', 'air-gap-pattern.guard-isolation', 'air-gap-pattern.drill-isolation', 'air-gap-pattern.evidence-immutability'
    'recoverability-inventory.unprotected', 'recoverability-inventory.backup-failing', 'recoverability-inventory.never-drilled'
    'recoverability-inventory.last-drill-failed', 'recoverability-inventory.overdue'
)
$script:OverrideInvalidId = 'override-invalid'
$script:OverrideInvalidSeverity = 'medium'
$script:OverrideInvalidRemediation = 'Correct the override in the manifest: it names a check of the baseline, a vault id or *, a reason and an approver, and its approval and its expiry are UTC times (yyyy-MM-ddTHH:mm:ssZ) at most 90 days apart, the approval not in the future and the expiry not past.'
$script:OverrideMaxDays = 90
$script:OverrideReason = [string[]]@('missing-member', 'bad-timestamp', 'bad-vault', 'unknown-check', 'approved-in-future', 'over-90-days', 'expired')

# The coverage reasons of the group: the new ones of this group, then the ones of the scan foundation and the stage-module framework that it reuses.
$script:CoverageReason = [string[]]@('no-vaults-found', 'provider-not-azure-backup', 'vault-limit', 'drill-history-unattributed', 'baseline-invalid', 'rbac', 'customer-config', 'timeout', 'engine-error', 'region')

$script:GateFinding = 'gate-finding'
$script:RequiredIncomplete = 'required-incomplete'
$script:AdvisoryFinding = 'advisory-finding'
$script:CoverageIncomplete = 'coverage-incomplete'
$script:OverrideCode = 'override'
$script:NoModuleRan = 'no-module-ran'

$script:RecoveryModule = [string[]]@('restore-readiness', 'recoverability-inventory')
$script:InventoryModule = 'recoverability-inventory'
$script:TwinFreeModule = [string[]]@('restore-readiness', 'air-gap-pattern')
$script:VaultIdsOption = 'vaultIds'
$script:TwinContextOption = 'useTwinContext'
$script:PlaceholderSourceGroup = 'posture-scope'
$script:PlaceholderTwinGroup = 'posture-no-twin'
$script:OwnGroup = 'protection-posture'

# Which module owns which vault fact, in the order of the members of a vault of the posture report.
$script:FactOwner = [ordered]@{
    immutability             = 'vault-immutability'
    resourceGuard            = 'vault-resource-guard'
    softDelete               = 'vault-soft-delete'
    cmk                      = 'vault-cmk'
    publicAccess             = 'vault-network'
    privateEndpoint          = 'vault-network'
    redundancy               = 'restore-readiness'
    crossRegionRestore       = 'restore-readiness'
    crossSubscriptionRestore = 'restore-readiness'
}
$script:FactMember = @{
    immutability    = [string[]]@('state', 'configuration', 'durationInDays', 'longestPolicyRetentionDays', 'evidence')
    resourceGuard   = [string[]]@('state', 'isolation')
    softDelete      = [string[]]@('state', 'retentionDays', 'previewRegion')
    cmk             = [string[]]@('keySource', 'infrastructureEncryption', 'evidence')
    privateEndpoint = [string[]]@('supported', 'approvedCount', 'evidence')
}
$script:FindingMember = [string[]]@('id', 'severity', 'category', 'title', 'resourceRef', 'evidenceRef', 'remediation', 'confidence')

$script:DetailLimit = 80
$script:TextLimit = 200

$script:SeverityRank = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
for ($index = 0; $index -lt $script:Severity.Count; $index++) { $script:SeverityRank[$script:Severity[$index]] = $script:Severity.Count - 1 - $index }

# ---- patterns and paths ----

$script:Exact = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:IgnoreCase = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:AsciiPattern = [regex]::new('\A[\x21-\x7E]{1,512}\z', $script:Exact)
$script:GuidText = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
$script:GuidPattern = [regex]::new('\A' + $script:GuidText + '\z', $script:IgnoreCase)
$script:GroupPattern = [regex]::new('\A[a-z0-9._()-]{1,90}\z', $script:IgnoreCase)
$script:VaultIdPattern = [regex]::new('\A/subscriptions/' + $script:GuidText + '/resourcegroups/[a-z0-9._()-]{1,90}/providers/microsoft\.(?:recoveryservices/vaults|dataprotection/backupvaults)/[a-z0-9][a-z0-9-]{1,49}\z', $script:IgnoreCase)
$script:TokenPattern = [regex]::new('\A[a-z0-9][a-z0-9-]{0,63}\z', $script:Exact)
$script:StrictTimestamp = [regex]::new('\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z', $script:Exact)
$script:TimestampFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
$script:Invariant = [System.Globalization.CultureInfo]::InvariantCulture
$script:Utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)

$script:SchemaFolder = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'schema'))
$script:BaselineSchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'manifests', 'schema', 'posture-baseline.schema.json'))
$script:CatalogRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'manifests', 'catalog'))
$script:StageFolder = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'stage-modules', 'protect'))
$script:SchemaVerified = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

# ---- small helpers ----

function New-PostureError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([Parameter(Mandatory)][string]$ErrorId, [Parameter(Mandatory)][string]$Message)

    [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
}

function Get-PostureNow {
    # The clock of the module, in one place so that a test can fix it.
    [CmdletBinding()]
    [OutputType([datetime])]
    param()

    [datetime]::UtcNow
}

function Get-PostureMember {
    # The member of an object or a dictionary by name, compared without regard to case; $null when it is not there. A list comes back unrolled by the
    # pipeline (a list of one is its item), so a caller that has to tell the two apart passes -NoEnumerate and assigns the result.
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name, [switch]$NoEnumerate)

    $value = $null
    if ($null -ne $InputObject -and $InputObject -isnot [string] -and $InputObject -isnot [System.ValueType] -and $InputObject -isnot [System.Array]) {
        if ($InputObject -is [System.Collections.IDictionary]) {
            foreach ($key in $InputObject.Keys) { if ([string]::Equals([string]$key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { $value = $InputObject[$key]; break } }
        }
        else {
            foreach ($property in $InputObject.PSObject.Properties) { if ([string]::Equals($property.Name, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { $value = $property.Value; break } }
        }
    }
    if ($NoEnumerate) { return , $value }
    $value
}

function Get-PostureMemberName {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$InputObject)

    if ($null -eq $InputObject -or $InputObject -is [string] -or $InputObject -is [System.ValueType] -or $InputObject -is [System.Array]) { return [string[]]@() }
    if ($InputObject -is [System.Collections.IDictionary]) { return [string[]]@($InputObject.Keys | ForEach-Object { [string]$_ }) }
    [string[]]@($InputObject.PSObject.Properties | ForEach-Object { $_.Name })
}

function Get-CleanText {
    # A text without control characters, the white space folded to single spaces, trimmed and cut at a limit.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value, [int]$Limit = 200)

    if ($Value -isnot [string]) { return '' }
    $folded = [regex]::Replace($Value, '[\x00-\x20\x7F]+', ' ', $script:Exact).Trim()
    if ($folded.Length -gt $Limit) { $folded = $folded.Substring(0, $Limit) }
    $folded
}

function Test-PostureVaultId {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Id)

    $Id -is [string] -and $script:AsciiPattern.IsMatch($Id) -and $script:VaultIdPattern.IsMatch($Id)
}

function ConvertTo-PostureInstant {
    # An instant in UTC from a string of the form yyyy-MM-ddTHH:mm:ssZ, a [datetime] that is not of kind Unspecified or a [datetimeoffset], with no
    # fraction of a second; $null for anything else.
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$Value)

    if ($Value -is [string]) {
        if (-not $script:StrictTimestamp.IsMatch($Value)) { return $null }
        $parsed = [datetime]::MinValue
        $style = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        if ([datetime]::TryParseExact($Value, $script:TimestampFormat, $script:Invariant, $style, [ref]$parsed)) { return $parsed }
        return $null
    }
    $utc = $null
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        $utc = $Value.ToUniversalTime()
    }
    elseif ($Value -is [datetimeoffset]) { $utc = $Value.UtcDateTime }
    if ($null -eq $utc -or ($utc.Ticks % [System.TimeSpan]::TicksPerSecond) -ne 0) { return $null }
    $utc
}

function Format-PostureInstant {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Instant)

    $Instant.ToUniversalTime().ToString($script:TimestampFormat, $script:Invariant)
}

function ConvertTo-ReportInstant {
    # A time of an artifact or a result (text of the stage-result contract, or the date that ConvertFrom-Json made of it) as the UTC text of the posture report, or $null.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -is [datetime]) { return (Format-PostureInstant -Instant $Value) }
    if ($Value -is [datetimeoffset]) { return (Format-PostureInstant -Instant $Value.UtcDateTime) }
    if ($Value -is [string]) {
        $parsed = [datetimeoffset]::MinValue
        if ([datetimeoffset]::TryParse($Value, $script:Invariant, [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)) { return (Format-PostureInstant -Instant $parsed.UtcDateTime) }
    }
    $null
}

function Get-UnknownFactSet {
    # The facts of a vault that no module could read. Get-VaultFacts holds the same text, and a test keeps the two equal.
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    [ordered]@{
        immutability             = [pscustomobject][ordered]@{ state = 'Unknown'; configuration = $null; durationInDays = $null; longestPolicyRetentionDays = $null }
        resourceGuard            = [pscustomobject][ordered]@{ state = 'Unknown'; isolation = 'unknown' }
        softDelete               = [pscustomobject][ordered]@{ state = 'Unknown'; retentionDays = $null; previewRegion = $false }
        cmk                      = [pscustomobject][ordered]@{ keySource = 'Unknown'; infrastructureEncryption = $null }
        publicAccess             = 'Unknown'
        privateEndpoint          = [pscustomobject][ordered]@{ supported = $null; approvedCount = $null }
        redundancy               = 'Unknown'
        crossRegionRestore       = 'Unknown'
        crossSubscriptionRestore = 'Unknown'
    }
}

function Get-DefaultBaselinePath {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    Join-Path $PSScriptRoot '..' '..' '..' 'manifests' 'catalog' 'posture-baselines' 'forge-protection-baseline.json'
}

function Get-PostureSchemaText {
    # The text of one of the three schemas. A schema that is missing or that accepts an empty object would pass every document, so it is refused.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][ValidateSet('report', 'artifact', 'baseline')][string]$Kind)

    $path = switch ($Kind) {
        'report' { Join-Path $script:SchemaFolder 'protection-posture.schema.json' }
        'artifact' { Join-Path $script:SchemaFolder 'posture-module-artifact.schema.json' }
        default { $script:BaselineSchemaPath }
    }
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { throw (New-PostureError -ErrorId 'PostureSchemaInvalid' -Message "The schema of the $Kind is missing.") }
    try { $text = [System.IO.File]::ReadAllText($path, $script:Utf8Strict) }
    catch { throw (New-PostureError -ErrorId 'PostureSchemaInvalid' -Message "The schema of the $Kind cannot be read as UTF-8 text.") }
    $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($text)))
    if ($script:SchemaVerified.Contains($hash)) { return $text }
    $acceptsEmpty = $true
    try { $acceptsEmpty = [bool](Test-Json -Json '{}' -Schema $text -ErrorAction SilentlyContinue) }
    catch { throw (New-PostureError -ErrorId 'PostureSchemaInvalid' -Message "The schema of the $Kind is not a usable JSON schema.") }
    if ($acceptsEmpty) { throw (New-PostureError -ErrorId 'PostureSchemaInvalid' -Message "The schema of the $Kind accepts an empty object, so it would pass every document.") }
    $null = $script:SchemaVerified.Add($hash)
    $text
}

function Test-PostureJson {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Json, [Parameter(Mandatory)][string]$SchemaText)

    try { [bool](Test-Json -Json $Json -Schema $SchemaText -ErrorAction SilentlyContinue) }
    catch { $false }
}

# ---- PIF-2: the baseline ----

function Read-PostureBaseline {
    <#
    .SYNOPSIS
        Reads a posture baseline file and returns { id, version, settings, checks }; an invalid file raises BaselineInvalid.

    .DESCRIPTION
        The file must be UTF-8 JSON that satisfies posture-baseline.schema.json, and its checks must be the checks of the registry. checks is an ordered
        dictionary from a check id to { severity, title, remediation } and, for a check with variants, severityByDetail (a dictionary that compares
        its keys without regard to case). The message of the error repeats neither the path nor a value.

    .PARAMETER Path
        The baseline file; a relative path is read from the current location.

    .EXAMPLE
        $baseline = Read-PostureBaseline -Path (Join-Path $PSScriptRoot 'forge-protection-baseline.json')
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Path)

    $failure = 'The baseline file is missing, is not UTF-8 JSON or does not satisfy posture-baseline.schema.json.'
    $full = $null
    try { $full = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path) }
    catch { throw (New-PostureError -ErrorId 'BaselineInvalid' -Message $failure) }
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { throw (New-PostureError -ErrorId 'BaselineInvalid' -Message $failure) }
    $text = $null
    try { $text = [System.IO.File]::ReadAllText($full, $script:Utf8Strict) }
    catch { throw (New-PostureError -ErrorId 'BaselineInvalid' -Message $failure) }
    if (-not (Test-PostureJson -Json $text -SchemaText (Get-PostureSchemaText -Kind baseline))) { throw (New-PostureError -ErrorId 'BaselineInvalid' -Message $failure) }

    $tree = ConvertFrom-Json -InputObject $text
    $checks = [ordered]@{}
    foreach ($property in $tree.checks.PSObject.Properties) {
        $entry = $property.Value
        $item = [ordered]@{ severity = [string]$entry.severity; title = [string]$entry.title; remediation = [string]$entry.remediation }
        $variant = $entry.PSObject.Properties['severityByDetail']
        if ($null -ne $variant) {
            $map = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($detail in $variant.Value.PSObject.Properties) { $map[$detail.Name] = [string]$detail.Value }
            $item['severityByDetail'] = $map
        }
        $checks[$property.Name] = [pscustomobject]$item
    }
    $given = [string[]]@($checks.Keys)
    $expected = [string[]]@($script:CheckId)
    [System.Array]::Sort($given, [System.StringComparer]::Ordinal)
    [System.Array]::Sort($expected, [System.StringComparer]::Ordinal)
    if (-not [string]::Equals(($given -join '|'), ($expected -join '|'), [System.StringComparison]::Ordinal)) { throw (New-PostureError -ErrorId 'BaselineInvalid' -Message $failure) }

    [pscustomobject][ordered]@{
        id       = [string]$tree.id
        version  = [string]$tree.version
        settings = [pscustomobject][ordered]@{
            minimumSoftDeleteRetentionDays = [int]$tree.settings.minimumSoftDeleteRetentionDays
            requireCustomerManagedKey      = [bool]$tree.settings.requireCustomerManagedKey
        }
        checks   = $checks
    }
}

# ---- PIF-3: a finding ----

function Get-CheckCategory {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Check)

    $module = $Check.Substring(0, $Check.IndexOf('.'))
    if ($script:RecoveryModule -ccontains $module) { return 'recovery' }
    'posture'
}

function Get-BaselineCheck {
    # The entry of a check in a baseline, found by the ordinal id; a baseline that was built by hand may hold a dictionary or an object.
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][AllowNull()][object]$Baseline, [Parameter(Mandatory)][string]$Check)

    $checks = Get-PostureMember -InputObject $Baseline -Name 'checks'
    foreach ($name in @(Get-PostureMemberName -InputObject $checks)) {
        if ([string]::Equals($name, $Check, [System.StringComparison]::Ordinal)) { return (Get-PostureMember -InputObject $checks -Name $name) }
    }
    $null
}

function New-PostureFinding {
    <#
    .SYNOPSIS
        A stage-result finding for a check that failed on a vault: severity, title and remediation come from the baseline.

    .DESCRIPTION
        The severity is the one of the check, or of its variant when -Detail names one that the baseline lists (compared without regard to case), and
        -Preview caps it at medium: a check on a preview feature never gates. The title is the title of the check with the detail in brackets, the
        detail cleaned of control characters and cut at 80 characters. category is posture for the vault and air-gap checks and recovery for the
        checks of restore-readiness and the inventory. A check that is not in the registry or not in the baseline raises PostureArgumentInvalid.

    .PARAMETER Check
        The check id, <module>.<check>.

    .PARAMETER Vault
        The vault object of Get-VaultFacts; its id becomes resourceRef.

    .PARAMETER Baseline
        What Read-PostureBaseline returned.

    .PARAMETER Preview
        The check is on a preview feature: the severity is at most medium.

    .PARAMETER Detail
        The variant of the check, for example the state that was read.

    .EXAMPLE
        New-PostureFinding -Check 'vault-immutability.state' -Vault $vault -Baseline $baseline -Detail 'Unlocked'
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes nothing.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Check,
        [Parameter(Mandatory)][pscustomobject]$Vault,
        [Parameter(Mandatory)][pscustomobject]$Baseline,
        [switch]$Preview,
        [string]$Detail
    )

    if ($script:CheckId -cnotcontains $Check) { throw (New-PostureError -ErrorId 'PostureArgumentInvalid' -Message 'The check is not one of the checks of the registry.') }
    $entry = Get-BaselineCheck -Baseline $Baseline -Check $Check
    if ($null -eq $entry) { throw (New-PostureError -ErrorId 'PostureArgumentInvalid' -Message 'The baseline has no entry for the check.') }

    $severity = [string](Get-PostureMember -InputObject $entry -Name 'severity')
    $detailText = Get-CleanText -Value $Detail -Limit $script:DetailLimit
    if ($detailText.Length -gt 0) {
        $variants = Get-PostureMember -InputObject $entry -Name 'severityByDetail'
        foreach ($name in @(Get-PostureMemberName -InputObject $variants)) {
            if ([string]::Equals($name, $detailText, [System.StringComparison]::OrdinalIgnoreCase)) { $severity = [string](Get-PostureMember -InputObject $variants -Name $name); break }
        }
    }
    if (-not $script:SeverityRank.ContainsKey($severity)) { throw (New-PostureError -ErrorId 'PostureArgumentInvalid' -Message 'The baseline holds a severity that is not one of the five.') }
    if ($Preview -and $script:SeverityRank[$severity] -gt $script:SeverityRank['medium']) { $severity = 'medium' }

    $title = [string](Get-PostureMember -InputObject $entry -Name 'title')
    if ($detailText.Length -gt 0) { $title = $title + ' (' + $detailText + ')' }
    $finding = [ordered]@{ id = $Check; severity = $severity; category = (Get-CheckCategory -Check $Check); title = $title }
    $vaultId = Get-PostureMember -InputObject $Vault -Name 'id'
    if ($vaultId -is [string] -and [regex]::IsMatch($vaultId, '\A[\x21-\x7E]{1,512}\z', $script:Exact)) { $finding['resourceRef'] = $vaultId }
    $finding['remediation'] = [string](Get-PostureMember -InputObject $entry -Name 'remediation')
    [pscustomobject]$finding
}

# ---- PIF-4: overrides ----

function Copy-PostureFinding {
    # A finding as an ordered dictionary of its own, whatever it was (an object or a dictionary); a caller's finding is never changed.
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([AllowNull()][object]$Finding)

    $copy = [ordered]@{}
    foreach ($name in @(Get-PostureMemberName -InputObject $Finding)) { $copy[$name] = Get-PostureMember -InputObject $Finding -Name $name }
    $copy
}

function Test-PostureOverride {
    # The verdict on one override: the first token that fires, or $null, with the values that the caller needs.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Override, [Parameter(Mandatory)][datetime]$Now)

    $text = { param($name) $value = Get-PostureMember -InputObject $Override -Name $name; if ($value -is [string] -and -not [string]::IsNullOrWhiteSpace($value)) { $value } else { $null } }
    $checkId = & $text 'checkId'
    $vaultId = & $text 'vaultId'
    $reason = & $text 'reason'
    $approvedBy = & $text 'approvedBy'
    $approvedRaw = Get-PostureMember -InputObject $Override -Name 'approvedAtUtc'
    $expiresRaw = Get-PostureMember -InputObject $Override -Name 'expiresUtc'
    $blank = { param($value) $null -eq $value -or ($value -is [string] -and [string]::IsNullOrWhiteSpace($value)) }
    $result = [ordered]@{ Token = $null; CheckId = $checkId; VaultId = $vaultId; Reason = $reason; ApprovedBy = $approvedBy; Approved = $null; Expires = $null }

    if ($null -eq $checkId -or $null -eq $vaultId -or $null -eq $reason -or $null -eq $approvedBy -or (& $blank $approvedRaw) -or (& $blank $expiresRaw)) { $result['Token'] = 'missing-member'; return [pscustomobject]$result }
    $approved = ConvertTo-PostureInstant -Value $approvedRaw
    $expires = ConvertTo-PostureInstant -Value $expiresRaw
    if ($null -eq $approved -or $null -eq $expires) { $result['Token'] = 'bad-timestamp'; return [pscustomobject]$result }
    $result['Approved'] = $approved
    $result['Expires'] = $expires
    if (-not [string]::Equals($vaultId, '*', [System.StringComparison]::Ordinal) -and -not (Test-PostureVaultId -Id $vaultId)) { $result['Token'] = 'bad-vault'; return [pscustomobject]$result }
    if ($script:CheckId -cnotcontains $checkId) { $result['Token'] = 'unknown-check'; return [pscustomobject]$result }
    if ($approved -gt $Now) { $result['Token'] = 'approved-in-future'; return [pscustomobject]$result }
    if ($expires -gt $approved.AddDays($script:OverrideMaxDays)) { $result['Token'] = 'over-90-days'; return [pscustomobject]$result }
    if ($expires -le $Now) { $result['Token'] = 'expired'; return [pscustomobject]$result }
    [pscustomobject]$result
}

function Resolve-PostureOverride {
    <#
    .SYNOPSIS
        Applies the overrides of a module to its findings: a valid one lowers the matching findings to info, a rejected one leaves them and adds a finding.

    .DESCRIPTION
        See the module help for the form of an override and the seven tokens. It returns { findings, applied, rejected }: findings are copies
        (the input is never changed) with the findings of the rejected overrides after them, one override-invalid of severity medium for each, in the
        order of the overrides; applied holds { checkId, vaultId, reason, approvedBy, approvedAtUtc, expiresUtc, lowered } for each override that lowered
        a finding; rejected holds { checkId, vaultId, reason } (null for a member that was missing; the approver is never copied). An override that
        matches no finding, or only findings that are already info, is in neither list.

    .PARAMETER Findings
        The findings of a module (stage-result findings, objects or dictionaries).

    .PARAMETER Overrides
        The overrides of the module's options (spec.modules.<id>.options.overrides).

    .PARAMETER NowUtc
        The time to judge by; the clock of the module when it is not given.

    .EXAMPLE
        $resolved = Resolve-PostureOverride -Findings $findings -Overrides $Options.overrides
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Findings,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Overrides,
        [datetime]$NowUtc
    )

    $now = if ($PSBoundParameters.ContainsKey('NowUtc')) { $NowUtc.ToUniversalTime() } else { (Get-PostureNow).ToUniversalTime() }
    $working = [System.Collections.Generic.List[object]]::new()
    foreach ($finding in @($Findings)) { if ($null -ne $finding) { $working.Add((Copy-PostureFinding -Finding $finding)) } }
    $applied = [System.Collections.Generic.List[object]]::new()
    $rejected = [System.Collections.Generic.List[object]]::new()
    $added = [System.Collections.Generic.List[object]]::new()

    foreach ($override in @($Overrides)) {
        $verdict = Test-PostureOverride -Override $override -Now $now
        if ($null -ne $verdict.Token) {
            $safeCheck = Get-CleanText -Value (Get-PostureMember -InputObject $override -Name 'checkId') -Limit $script:TextLimit
            $safeVault = Get-CleanText -Value (Get-PostureMember -InputObject $override -Name 'vaultId') -Limit $script:TextLimit
            $rejected.Add([pscustomobject][ordered]@{
                    checkId = $(if ($null -eq $verdict.CheckId) { $null } else { $safeCheck })
                    vaultId = $(if ($null -eq $verdict.VaultId) { $null } else { $safeVault })
                    reason  = $verdict.Token
                })
            $invalid = [ordered]@{ id = $script:OverrideInvalidId; severity = $script:OverrideInvalidSeverity; category = 'posture'; title = ('An override is not valid: ' + $verdict.Token) }
            if (Test-PostureVaultId -Id $verdict.VaultId) { $invalid['resourceRef'] = $verdict.VaultId }
            $invalid['remediation'] = $script:OverrideInvalidRemediation
            $added.Add($invalid)
            continue
        }
        $lowered = 0
        foreach ($finding in $working) {
            if (-not [string]::Equals([string]$finding['id'], $verdict.CheckId, [System.StringComparison]::Ordinal)) { continue }
            $matchesVault = [string]::Equals($verdict.VaultId, '*', [System.StringComparison]::Ordinal) -or
                ($finding.Contains('resourceRef') -and [string]::Equals([string]$finding['resourceRef'], $verdict.VaultId, [System.StringComparison]::OrdinalIgnoreCase))
            if (-not $matchesVault) { continue }
            $current = [string]$finding['severity']
            if ($script:SeverityRank.ContainsKey($current) -and $script:SeverityRank[$current] -gt $script:SeverityRank['info']) { $finding['severity'] = 'info'; $lowered++ }
        }
        if ($lowered -gt 0) {
            $applied.Add([pscustomobject][ordered]@{
                    checkId       = $verdict.CheckId
                    vaultId       = $verdict.VaultId
                    reason        = $verdict.Reason
                    approvedBy    = $verdict.ApprovedBy
                    approvedAtUtc = (Format-PostureInstant -Instant $verdict.Approved)
                    expiresUtc    = (Format-PostureInstant -Instant $verdict.Expires)
                    lowered       = $lowered
                })
        }
    }
    foreach ($finding in $added) { $working.Add($finding) }
    [pscustomobject][ordered]@{
        findings = [object[]]@($working | ForEach-Object { [pscustomobject]$_ })
        applied  = [object[]]$applied.ToArray()
        rejected = [object[]]$rejected.ToArray()
    }
}

# ---- PIF-6: the gate decision ----

function Get-GateInput {
    # What the decision needs of one result: its id, the mode and required that count, the coverage state and the two findings flags.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Result, [Parameter(Mandatory)][AllowNull()][System.Collections.Generic.Dictionary[string, object]]$Row)

    $invalid = { throw (New-PostureError -ErrorId 'PostureArgumentInvalid' -Message 'A result has no module id, no mode and required that the stage-result contract names, no coverage state or a finding with no known severity.') }
    if ($null -eq $Result -or $Result -is [string] -or $Result -is [System.ValueType] -or $Result -is [System.Array]) { & $invalid }
    $module = Get-PostureMember -InputObject $Result -Name 'module'
    if ($null -eq $module) { $module = Get-PostureMember -InputObject $Result -Name 'engine' }
    $id = Get-PostureMember -InputObject $module -Name 'id'
    if ($id -isnot [string] -or $id.Length -eq 0) { & $invalid }

    $mode = Get-PostureMember -InputObject $Result -Name 'mode'
    $required = Get-PostureMember -InputObject $Result -Name 'required'
    $profileRow = $null
    if ($Row.TryGetValue($id, [ref]$profileRow)) {
        $mode = Get-PostureMember -InputObject $profileRow -Name 'mode'
        $required = Get-PostureMember -InputObject $profileRow -Name 'required'
    }
    if ($mode -isnot [string] -or $script:Mode -cnotcontains $mode -or $required -isnot [bool]) { & $invalid }
    $state = Get-PostureMember -InputObject (Get-PostureMember -InputObject $Result -Name 'coverage') -Name 'state'
    if ($state -isnot [string] -or $script:CoverageState -cnotcontains $state) { & $invalid }

    $blocking = $false
    $warning = $false
    foreach ($finding in @(Get-PostureMember -InputObject $Result -Name 'findings')) {
        if ($null -eq $finding) { continue }
        $severity = Get-PostureMember -InputObject $finding -Name 'severity'
        if ($severity -isnot [string] -or -not $script:SeverityRank.ContainsKey($severity)) { & $invalid }
        if ($script:BlockingSeverity -ccontains $severity) { $blocking = $true }
        if ($script:SeverityRank[$severity] -gt $script:SeverityRank['info']) { $warning = $true }
    }
    $isGate = [string]::Equals($mode, 'gate', [System.StringComparison]::Ordinal)
    [pscustomobject]@{
        Id         = $id
        Block      = ($isGate -and $blocking)
        Incomplete = ($isGate -and $required -and ($script:IncompleteState -ccontains $state))
        Finding    = $warning
        Gap        = ($script:IncompleteState -ccontains $state)
    }
}

function Get-PostureGateDecision {
    <#
    .SYNOPSIS
        The gate decision of the protect stage for a set of module results: pass, warn or block, with the reasons.

    .DESCRIPTION
        See the module help for the rule and the order of the reasons. A result that has no module id, mode and required, coverage state or known
        severity raises PostureArgumentInvalid, because nothing is passed by default. The function never changes its input and reads no clock.

    .PARAMETER Results
        The stage-module results of the modules.

    .PARAMETER Profile
        The rows of Resolve-StageProfile: the mode and required of a module that has a row are the ones that count.

    .PARAMETER Applied
        The overrides that the modules applied (the overrides of their artifacts); each is named in the reasons.

    .PARAMETER NowUtc
        Listed by PIF-6; it has no effect.

    .EXAMPLE
        Get-PostureGateDecision -Results $run.results -Profile $rows -Applied $applied
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidAssignmentToAutomaticVariable', '', Justification = 'The parameter name Profile is fixed by PIF-6; the function never reads the automatic variable.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'PIF-6 lists NowUtc and gives it no effect.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Results,
        [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Profile,
        [AllowNull()][AllowEmptyCollection()][object[]]$Applied = @(),
        [datetime]$NowUtc
    )

    $rows = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($row in @($Profile)) {
        $rowId = Get-PostureMember -InputObject $row -Name 'id'
        if ($rowId -is [string] -and $rowId.Length -gt 0) { $rows[$rowId] = $row }
    }
    $inputs = [System.Collections.Generic.List[object]]::new()
    foreach ($result in @($Results)) { if ($null -ne $result) { $inputs.Add((Get-GateInput -Result $result -Row $rows)) } }
    $overrideReason = [System.Collections.Generic.List[string]]::new()
    foreach ($item in @($Applied)) {
        $checkId = Get-PostureMember -InputObject $item -Name 'checkId'
        if ($checkId -isnot [string] -or [string]::IsNullOrWhiteSpace($checkId)) { throw (New-PostureError -ErrorId 'PostureArgumentInvalid' -Message 'An applied override has no check id.') }
        $overrideReason.Add($script:OverrideCode + ':' + $checkId)
    }

    if ($inputs.Count -eq 0) { return [pscustomobject][ordered]@{ decision = 'warn'; reasons = [string[]]@($script:NoModuleRan) } }
    $inputs.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.Id, [string]$right.Id) })
    $block = [System.Collections.Generic.List[string]]::new()
    $warn = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $inputs) {
        if ($entry.Block) { $block.Add($script:GateFinding + ':' + $entry.Id) }
        if ($entry.Incomplete) { $block.Add($script:RequiredIncomplete + ':' + $entry.Id) }
    }
    foreach ($entry in $inputs) {
        if ($entry.Block -or $entry.Incomplete) { continue }
        if ($entry.Finding) { $warn.Add($script:AdvisoryFinding + ':' + $entry.Id) }
        if ($entry.Gap) { $warn.Add($script:CoverageIncomplete + ':' + $entry.Id) }
    }
    $reasons = [string[]]@(@($block) + @($warn) + @($overrideReason))
    $decision = 'pass'
    if ($block.Count -gt 0) { $decision = 'block' }
    elseif ($warn.Count -gt 0 -or $overrideReason.Count -gt 0) { $decision = 'warn' }
    [pscustomobject][ordered]@{ decision = $decision; reasons = $reasons }
}

# ---- PIF-5: the report ----

function Test-PostureScope {
    # The scope, validated and normalized: the subscription in lower case, an optional group and an optional list of vault ids.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Scope)

    $invalid = { param($message) throw (New-PostureError -ErrorId 'PostureArgumentInvalid' -Message $message) }
    $known = @('subscriptionId', 'sourceCellRg', 'vaultIds')
    foreach ($name in @(Get-PostureMemberName -InputObject $Scope)) {
        if (@($known | Where-Object { [string]::Equals($_, $name, [System.StringComparison]::OrdinalIgnoreCase) }).Count -eq 0) { & $invalid 'The scope has a member that the scope does not define.' }
    }
    $subscription = Get-PostureMember -InputObject $Scope -Name 'subscriptionId'
    if ($subscription -isnot [string] -or -not $script:GuidPattern.IsMatch($subscription)) { & $invalid 'The scope needs a subscriptionId that is a subscription id.' }

    $group = $null
    $groupValue = Get-PostureMember -InputObject $Scope -Name 'sourceCellRg'
    if ($null -ne $groupValue) {
        if ($groupValue -isnot [string] -or -not $script:AsciiPattern.IsMatch($groupValue) -or -not $script:GroupPattern.IsMatch($groupValue)) { & $invalid 'The sourceCellRg of the scope is not the name of a resource group.' }
        if ([string]::Equals($groupValue, $script:PlaceholderTwinGroup, [System.StringComparison]::OrdinalIgnoreCase)) { & $invalid 'The sourceCellRg of the scope names the placeholder group of the twin.' }
        $group = $groupValue
    }
    $vaultIds = [System.Collections.Generic.List[string]]::new()
    $listValue = Get-PostureMember -InputObject $Scope -Name 'vaultIds' -NoEnumerate
    $hasList = $null -ne $listValue
    if ($hasList) {
        if ($listValue -is [string] -or $listValue -is [System.Collections.IDictionary] -or $listValue -isnot [System.Collections.IEnumerable]) { & $invalid 'The vaultIds of the scope are a list of vault resource ids.' }
        $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($item in $listValue) {
            if (-not (Test-PostureVaultId -Id $item)) { & $invalid 'The vaultIds of the scope hold a value that is not the resource id of a vault.' }
            if ($seen.Add($item)) { $vaultIds.Add($item) }
        }
    }
    $report = [ordered]@{ subscriptionId = $subscription.ToLowerInvariant() }
    if ($null -ne $group) { $report['sourceCellRg'] = $group }
    if ($hasList) { $report['vaultIds'] = [string[]]$vaultIds.ToArray() }
    [pscustomobject]@{ SubscriptionId = $subscription.ToLowerInvariant(); SourceGroup = $group; VaultId = [string[]]$vaultIds.ToArray(); Report = [pscustomobject]$report }
}

function Copy-StageRow {
    # A copy of a profile row with an options dictionary of its own, so that the rows of the resolver are never changed.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Row)

    $copy = [ordered]@{}
    foreach ($name in @(Get-PostureMemberName -InputObject $Row)) { $copy[$name] = Get-PostureMember -InputObject $Row -Name $name }
    $options = [ordered]@{}
    $source = Get-PostureMember -InputObject $Row -Name 'options'
    foreach ($name in @(Get-PostureMemberName -InputObject $source)) { $options[$name] = Get-PostureMember -InputObject $source -Name $name }
    $copy['options'] = $options
    [pscustomobject]$copy
}

function Get-PostureGroupModuleId {
    # The ids of the modules of the protect stage whose descriptor says group protection-posture, the group of this reader: its eight modules. The key is the member group of the descriptor, read
    # from the catalog that Get-StageRowForRun reads; a descriptor that has no id, no group or a group that is not the text protection-posture (compared ordinally) names no module of the group.
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.HashSet[string]])]
    param()

    $own = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($descriptor in @(Get-StageModuleCatalog -CatalogRoot $script:CatalogRoot -Stage protect)) {
        $descriptorId = Get-PostureMember -InputObject $descriptor -Name 'id' -NoEnumerate
        $group = Get-PostureMember -InputObject $descriptor -Name 'group' -NoEnumerate
        if ($descriptorId -is [string] -and $group -is [string] -and [string]::Equals($group, $script:OwnGroup, [System.StringComparison]::Ordinal)) { $null = $own.Add($descriptorId) }
    }
    , $own
}

function Get-StageRowForRun {
    # The rows that the stage runs: a standalone call keeps only the rows of the modules of group protection-posture (its placeholder context cannot read anything for a module of another
    # group, so such a module would add reasons and findings and no information, and a row of it that is gate and required would turn a posture that it cannot read into a block), turns
    # the twin off for the two modules that read it, and the vault ids of the scope go to each row whose descriptor declares the option. A call with a context keeps every row.
    # Rows that need none of this are returned as copies, unchanged.
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$Row,
        [Parameter(Mandatory)][bool]$Standalone,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$VaultId
    )

    $own = if ($Standalone) { Get-PostureGroupModuleId } else { $null }
    $declares = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    if ($VaultId.Count -gt 0) {
        foreach ($descriptor in @(Get-StageModuleCatalog -CatalogRoot $script:CatalogRoot -Stage protect)) {
            $properties = Get-PostureMember -InputObject (Get-PostureMember -InputObject (Get-PostureMember -InputObject $descriptor -Name 'options') -Name 'schema') -Name 'properties'
            $descriptorId = Get-PostureMember -InputObject $descriptor -Name 'id'
            if ($descriptorId -is [string] -and @(Get-PostureMemberName -InputObject $properties) -ccontains $script:VaultIdsOption) { $null = $declares.Add($descriptorId) }
        }
    }
    $rows = [System.Collections.Generic.List[object]]::new()
    # The loop variable has its own name: $row would be the typed parameter Row (variable names ignore case) and would turn each item into a list.
    foreach ($item in @($Row)) {
        if ($null -eq $item) { continue }
        $copy = Copy-StageRow -Row $item
        $id = [string]$copy.id
        if ($null -ne $own -and -not $own.Contains($id)) { continue }
        if ($Standalone -and $script:TwinFreeModule -ccontains $id) {
            $isDefault = [string]::Equals([string]$copy.source, 'default', [System.StringComparison]::Ordinal)
            if ($isDefault -or -not $copy.options.Contains($script:TwinContextOption)) { $copy.options[$script:TwinContextOption] = $false }
        }
        if ($declares.Contains($id)) { $copy.options[$script:VaultIdsOption] = [string[]]@($VaultId) }
        $rows.Add($copy)
    }
    , $rows.ToArray()
}

function Read-ModuleArtifact {
    # posture/<module-id>.json of one module: $null when the file is not there; PostureArtifactInvalid when it is and is not valid.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$ArtifactsDir, [Parameter(Mandatory)][string]$ModuleId)

    $path = Join-Path (Join-Path $ArtifactsDir 'posture') ($ModuleId + '.json')
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    $failure = "The artifact of the module '$ModuleId' is not valid."
    $text = $null
    try { $text = [System.IO.File]::ReadAllText($path, $script:Utf8Strict) }
    catch { throw (New-PostureError -ErrorId 'PostureArtifactInvalid' -Message $failure) }
    if (-not (Test-PostureJson -Json $text -SchemaText (Get-PostureSchemaText -Kind artifact))) { throw (New-PostureError -ErrorId 'PostureArtifactInvalid' -Message $failure) }
    $tree = ConvertFrom-Json -InputObject $text
    if (-not [string]::Equals([string]$tree.moduleId, $ModuleId, [System.StringComparison]::Ordinal)) { throw (New-PostureError -ErrorId 'PostureArtifactInvalid' -Message $failure) }
    $tree
}

function Copy-FactObject {
    # A fact of an artifact as an object of its own, with the members of the shape and no other (an optional member only when it is there).
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][string]$Fact, [AllowNull()][object]$Value)

    if ($script:FactMember.ContainsKey($Fact)) {
        $copy = [ordered]@{}
        foreach ($member in $script:FactMember[$Fact]) {
            $property = $Value.PSObject.Properties[$member]
            if ($null -ne $property) { $copy[$member] = $property.Value }
        }
        return [pscustomobject]$copy
    }
    $Value
}

function Get-ItemCount {
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$Value)

    if (($Value -is [int] -or $Value -is [long]) -and $Value -ge 0) { return [long]$Value }
    $null
}

function New-PostureReport {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidAssignmentToAutomaticVariable', '', Justification = 'The parameter name Profile follows PIF-6; the function never reads the automatic variable.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Scope,
        [Parameter(Mandatory)][pscustomobject]$Baseline,
        [AllowNull()][object]$Context,
        [AllowNull()][AllowEmptyCollection()][object[]]$Results,
        [AllowNull()][AllowEmptyCollection()][object[]]$Profile
    )

    $modules = [System.Collections.Generic.List[object]]::new()
    foreach ($result in @($Results)) {
        if ($null -eq $result) { continue }
        $check = Test-StageModuleResult -Result $result
        if (-not $check.Valid) { throw (New-PostureError -ErrorId 'PostureArgumentInvalid' -Message 'A module result is not a valid stage-module result.') }
        $moduleId = [string](Get-PostureMember -InputObject (Get-PostureMember -InputObject $result -Name 'module') -Name 'id')
        $modules.Add([pscustomobject]@{ Id = $moduleId; Result = $result; Artifact = $null })
    }
    $modules.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.Id, [string]$right.Id) })
    $directory = Get-PostureMember -InputObject $Context -Name 'ArtifactsDir'
    foreach ($module in $modules) {
        if ($directory -is [string] -and $directory.Length -gt 0 -and $script:TokenPattern.IsMatch($module.Id)) { $module.Artifact = Read-ModuleArtifact -ArtifactsDir $directory -ModuleId $module.Id }
    }

    # The vaults: every vault that an artifact names, once, in id order; each fact from its owner.
    $table = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($module in $modules) {
        if ($null -eq $module.Artifact) { continue }
        foreach ($vault in @($module.Artifact.vaults)) {
            $key = ([string]$vault.id).ToLowerInvariant()
            if (-not $table.ContainsKey($key)) { $table[$key] = [pscustomobject]@{ Id = [string]$vault.id; Type = [string]$vault.type; Entry = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal) } }
            $table[$key].Entry[$module.Id] = $vault
        }
    }
    $keys = [string[]]@($table.Keys)
    [System.Array]::Sort($keys, [System.StringComparer]::Ordinal)
    $vaults = [System.Collections.Generic.List[object]]::new()
    foreach ($key in $keys) {
        $record = $table[$key]
        $unknown = Get-UnknownFactSet
        $vault = [ordered]@{ id = $record.Id; type = $record.Type }
        foreach ($fact in $script:FactOwner.Keys) {
            $owner = $script:FactOwner[$fact]
            $value = $unknown[$fact]
            $entry = $null
            if ($record.Entry.TryGetValue($owner, [ref]$entry)) {
                $property = $entry.PSObject.Properties[$fact]
                if ($null -ne $property -and $null -ne $property.Value) { $value = Copy-FactObject -Fact $fact -Value $property.Value }
            }
            $vault[$fact] = $value
        }
        $vaults.Add([pscustomobject]$vault)
    }

    # The items: from the inventory, and the two counts only when its coverage is complete and the counts are consistent.
    $inventory = @($modules | Where-Object { [string]::Equals($_.Id, $script:InventoryModule, [System.StringComparison]::Ordinal) })
    $items = [ordered]@{ total = $null; protected = $null; neverDrilled = $null; lastDrillAt = $null }
    if ($inventory.Count -gt 0 -and $null -ne $inventory[0].Artifact -and $null -ne $inventory[0].Artifact.PSObject.Properties['items']) {
        $source = $inventory[0].Artifact.items
        $items['total'] = Get-ItemCount -Value $source.total
        $items['lastDrillAt'] = ConvertTo-ReportInstant -Value $source.lastDrillAt
        $state = [string](Get-PostureMember -InputObject (Get-PostureMember -InputObject $inventory[0].Result -Name 'coverage') -Name 'state')
        $protected = Get-ItemCount -Value $source.protected
        $never = Get-ItemCount -Value $source.neverDrilled
        if ([string]::Equals($state, 'complete', [System.StringComparison]::Ordinal) -and $null -ne $protected -and $null -ne $never -and $never -le $protected) {
            $items['protected'] = $protected
            $items['neverDrilled'] = $never
        }
    }

    $findings = [System.Collections.Generic.List[object]]::new()
    $applied = [System.Collections.Generic.List[object]]::new()
    $latest = $null
    foreach ($module in $modules) {
        foreach ($finding in @(Get-PostureMember -InputObject $module.Result -Name 'findings')) {
            if ($null -eq $finding) { continue }
            $copy = [ordered]@{}
            foreach ($member in $script:FindingMember) {
                $value = Get-PostureMember -InputObject $finding -Name $member
                if ($null -ne $value) { $copy[$member] = $value }
            }
            $findings.Add([pscustomobject]$copy)
        }
        if ($null -ne $module.Artifact) { foreach ($override in @($module.Artifact.overrides)) { $applied.Add($override) } }
        $completed = ConvertTo-ReportInstant -Value (Get-PostureMember -InputObject $module.Result -Name 'completedAt')
        if ($null -ne $completed -and ($null -eq $latest -or [string]::CompareOrdinal($completed, $latest) -gt 0)) { $latest = $completed }
    }
    if ($null -eq $latest) { $latest = Format-PostureInstant -Instant (Get-PostureNow) }

    # The modules that the report counted, as ids: $modules is in id order, so the two results of one module are one id.
    $counted = [System.Collections.Generic.List[string]]::new()
    foreach ($module in $modules) {
        if ($counted.Count -eq 0 -or -not [string]::Equals($counted[$counted.Count - 1], $module.Id, [System.StringComparison]::Ordinal)) { $counted.Add($module.Id) }
    }

    $gate = Get-PostureGateDecision -Results @($modules | ForEach-Object { $_.Result }) -Profile @($Profile) -Applied $applied.ToArray()
    [pscustomobject][ordered]@{
        scope          = $Scope.Report
        checkedAt      = $latest
        baseline       = [pscustomobject][ordered]@{ id = $Baseline.id; version = $Baseline.version }
        vaults         = [object[]]$vaults.ToArray()
        items          = [pscustomobject]$items
        findings       = [object[]]$findings.ToArray()
        gate           = $gate
        modulesCounted = [string[]]$counted.ToArray()
    }
}

function Get-ProtectionPosture {
    <#
    .SYNOPSIS
        The protection posture report for a subscription, assembled from module results and artifacts, or from a run of the protect stage.

    .DESCRIPTION
        See the module help. With -ModuleResults (which needs -Context) it only assembles; with -Context alone it runs the protect stage with that
        context and counts every enabled row of its profile; with neither it builds a placeholder context, keeps only the rows of the modules of group protection-posture and runs the stage, and removes its folder at the end. -Profile defaults to what Resolve-StageProfile gives for the protect stage and
        the CELL type of the context. The report is checked against its schema before it is returned.

    .PARAMETER Scope
        { subscriptionId (mandatory), sourceCellRg, vaultIds }; another member is refused.

    .PARAMETER Baseline
        The baseline file; the default is src/manifests/catalog/posture-baselines/forge-protection-baseline.json.

    .PARAMETER Context
        The StageContext of the run.

    .PARAMETER ModuleResults
        The stage-module results of the protect modules; needs -Context.

    .PARAMETER Profile
        The rows of Resolve-StageProfile for the protect stage. A call with no -Context keeps only the rows of the modules of group protection-posture, whether the rows
        come from the resolver or from this parameter; a call with -Context counts every enabled row.

    .EXAMPLE
        Get-ProtectionPosture -Scope ([pscustomobject]@{ subscriptionId = $subscriptionId }) | Select-Object -ExpandProperty gate
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidAssignmentToAutomaticVariable', '', Justification = 'The parameter name Profile is fixed by the public surface of the reader; the function never reads the automatic variable.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Scope,
        [string]$Baseline,
        [pscustomobject]$Context,
        [pscustomobject[]]$ModuleResults,
        [object[]]$Profile
    )

    $scopeInfo = Test-PostureScope -Scope $Scope
    $hasContext = $PSBoundParameters.ContainsKey('Context') -and $null -ne $Context
    $hasResults = $PSBoundParameters.ContainsKey('ModuleResults')
    if ($hasResults -and -not $hasContext) { throw (New-PostureError -ErrorId 'PostureArgumentInvalid' -Message '-ModuleResults needs -Context.') }
    $baselinePath = if ($PSBoundParameters.ContainsKey('Baseline') -and -not [string]::IsNullOrWhiteSpace($Baseline)) { $Baseline } else { Get-DefaultBaselinePath }
    $baselineObject = Read-PostureBaseline -Path $baselinePath

    $folder = $null
    try {
        $standalone = -not $hasContext
        $runContext = $Context
        if ($standalone) {
            $folder = Join-Path ([System.IO.Path]::GetTempPath()) ('forge-posture-' + [guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $folder
            $sourceGroup = if ($null -ne $scopeInfo.SourceGroup) { $scopeInfo.SourceGroup } else { $script:PlaceholderSourceGroup }
            $runId = 'posture-' + (Get-PostureNow).ToString('yyyyMMddHHmmss', $script:Invariant)
            $runContext = New-StageContext -Stage protect -RunId $runId -SubscriptionId $scopeInfo.SubscriptionId -Region global -SourceCellRg $sourceGroup -TwinRg $script:PlaceholderTwinGroup -CellType validation-twin -ArtifactsDir $folder
        }

        $rows = $null
        if ($PSBoundParameters.ContainsKey('Profile')) { $rows = @($Profile) }
        else {
            $manifest = Get-PostureMember -InputObject $runContext -Name 'Manifest'
            if ($null -eq $manifest) { $manifest = [pscustomobject]@{} }
            $cellType = [string](Get-PostureMember -InputObject $runContext -Name 'CellType')
            $rows = @(Resolve-StageProfile -Manifest $manifest -CellType $cellType -Stage protect)
        }

        $results = $null
        if ($hasResults) { $results = @($ModuleResults) }
        else {
            $rows = Get-StageRowForRun -Row $rows -Standalone $standalone -VaultId $scopeInfo.VaultId
            if ($scopeInfo.VaultId.Count -gt 0) { $null = Get-VaultFacts -Context $runContext -Options @{ vaultIds = [string[]]$scopeInfo.VaultId } }
            $run = Invoke-StageModules -Stage protect -ModuleRoot $script:StageFolder -Profile $rows -Context $runContext
            $results = @($run.results)
        }

        $report = New-PostureReport -Scope $scopeInfo -Baseline $baselineObject -Context $runContext -Results $results -Profile $rows
        $json = ConvertTo-Json -InputObject $report -Depth 20
        if (-not (Test-PostureJson -Json $json -SchemaText (Get-PostureSchemaText -Kind report))) {
            throw (New-PostureError -ErrorId 'PostureReportInvalid' -Message 'The report does not satisfy protection-posture.schema.json.')
        }
        $report
    }
    finally {
        if ($null -ne $folder) { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Export-ModuleMember -Function Read-PostureBaseline, New-PostureFinding, Resolve-PostureOverride, Get-ProtectionPosture, Get-PostureGateDecision
