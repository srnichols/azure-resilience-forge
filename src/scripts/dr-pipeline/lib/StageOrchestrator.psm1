#Requires -Version 7.4

<#
.SYNOPSIS
    The stage orchestrator of the stage-module framework: the one
    constructor of a stage context, the twin lookup, the sequential in-process runner of stage modules and the gate outcome.

.DESCRIPTION
    The functions that this module exports, and what each one is for:

        New-StageContext      the only constructor of a StageContext. A caller, a live script included, never builds the object by hand.
        Resolve-TwinContext   the Twin member of a context: the run's own subscription, group and region, and the one virtual network.
        Invoke-StageModules   runs the enabled modules of a profile, one after the other, in this process, and returns their results, the
                              coverage lists and the gate.
        Get-StageGateOutcome  says whether a set of results fails the stage (the verdict of Get-ScanGateOutcome, for stage-module results).

    New-StageContext checks every input before it builds or reads anything, names the parameter that it refuses and never repeats the value,
    so a refusal can be logged. The messages of a refusal carry names of parameters, of members and of extension keys (the last two only when
    they are plain identifiers) and nothing else.

    Invoke-StageModules is sequential and in-process, so Pester mocks work and a module sees the same session as the caller. A module that
    throws, returns the wrong thing, fails its preflight, runs past its deadline or is not implemented becomes an unavailable result and the
    others still run: the orchestrator fails closed, and a result that breaks the stage-result contract is never kept as it is. The deadline is cooperative: nothing
    watches the clock, and a module that never returns hangs the stage (the help of Invoke-StageModules lists the limits of a run). Each result
    is also written to <ArtifactsDir>/stage-modules/<stage>/<id>.json, and nothing is written anywhere else.

    The helpers of this module are private. It imports ScanJson, ScanEngine.Common, StageModule.Common and DrPipeline.Common without -Force, so
    a test that mocks a function of one of them keeps its mock, and it reaches Azure through Invoke-ScanAzRest and nowhere else.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force on any import: a mock in another module's scope must survive, and a second load would replace a module that the others hold.
Import-Module (Join-Path $PSScriptRoot 'ScanJson.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'DrPipeline.Common.psm1')

$script:Invariant = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:InvariantIgnoreCase = [System.Text.RegularExpressions.RegexOptions]::CultureInvariant -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
$script:Utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)

# Every set is ordinal: ValidateSet compares with the culture, so a value with an ignorable character can pass it.
$script:Stages = [System.Collections.Generic.HashSet[string]]::new([string[]]@('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond'), [System.StringComparer]::Ordinal)
$script:CellTypes = [System.Collections.Generic.HashSet[string]]::new([string[]]@('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics'), [System.StringComparer]::Ordinal)
$script:RestoreMembers = [System.Collections.Generic.HashSet[string]]::new([string[]]@('Provider', 'RecoveryPoint', 'Timings', 'RestoredRefs', 'CleanupRefs'), [System.StringComparer]::Ordinal)

# Patterns end in \z and are used without IgnoreCase, so they are case-sensitive and a trailing line feed does not pass.
$script:GuidPattern = '^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z'
# A resource group name is ASCII here on purpose: a name that holds a letter of another script could be told from the source group by eye only.
$script:GroupNamePattern = '^[A-Za-z0-9_().-]{1,90}\z'
$script:WorkspacePattern = '^/subscriptions/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/resourcegroups/[^/\s]+/providers/microsoft\.operationalinsights/workspaces/[^/\s]+\z'
$script:PlainNamePattern = '^[A-Za-z_][A-Za-z0-9_]{0,39}\z'
$script:RestoredRefSchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', 'schema', 'restored-ref.schema.json'))
$script:CheckedSchemas = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
# The API version of the one list that Resolve-TwinContext reads; the Bicep of the CELL network deploys virtualNetworks at this version.
$script:VnetListApiVersion = '2025-09-01'

# The run of the stage modules.
$script:TokenPattern = '^[a-z0-9][a-z0-9-]{0,63}\z'
$script:InvariantCulture = [System.Globalization.CultureInfo]::InvariantCulture
$script:Modes = [System.Collections.Generic.HashSet[string]]::new([string[]]@('gate', 'advisory'), [System.StringComparer]::Ordinal)
$script:RowSources = [System.Collections.Generic.HashSet[string]]::new([string[]]@('default', 'manifest', 'profile', 'blueprint'), [System.StringComparer]::Ordinal)
$script:States = [System.Collections.Generic.HashSet[string]]::new([string[]]@('complete', 'partial', 'skipped', 'unavailable', 'not-applicable'), [System.StringComparer]::Ordinal)
$script:IncompleteStates = [System.Collections.Generic.HashSet[string]]::new([string[]]@('partial', 'skipped', 'unavailable'), [System.StringComparer]::Ordinal)
$script:BlockingSeverities = [System.Collections.Generic.HashSet[string]]::new([string[]]@('critical', 'high'), [System.StringComparer]::Ordinal)
$script:KnownSeverities = [System.Collections.Generic.HashSet[string]]::new([string[]]@('critical', 'high', 'medium', 'low', 'info'), [System.StringComparer]::Ordinal)
$script:AiTriageClass = 'ai-triage'
$script:MaxCopyDepth = 20

# The closed list of the extension keys of a stage context, pinned in stage-surface.json (extensionKeys). A stage's list is
# TtlMinutes first and then the keys that only that stage has, in this order. A consumer adds a key only by a change of this list.
$script:ExtensionBase = @(
    @{ Name = 'TtlMinutes'; Type = 'int'; Min = 30; Max = 1440; Default = 480 }
)
$script:ExtensionByStage = @{
    restore    = @(
        @{ Name = 'OssSubstrate'; Type = 'string'; Values = [string[]]@('aks', 'fixture'); Default = 'aks' }
        @{ Name = 'OssFixtureDir'; Type = 'string'; MaxLength = 260; Default = '' }
        @{ Name = 'OssTestRepositoryGroup'; Type = 'string'; MaxLength = 90; Default = '' }
    )
    functional = @(
        @{ Name = 'AddressPrefixes'; Type = 'string[]'; MaxItems = 64; ItemPattern = '^[0-9A-Fa-f:.]{2,45}/[0-9]{1,3}\z'; Default = $null }
    )
    score      = @(
        @{ Name = 'StageResults'; Type = 'any'; Default = $null }
        @{ Name = 'Recommended'; Type = 'any'; Default = $null }
        @{ Name = 'Weights'; Type = 'any'; Default = $null }
        @{ Name = 'Gates'; Type = 'any'; Default = $null }
        @{ Name = 'Measured'; Type = 'any'; Default = $null }
        @{ Name = 'Targets'; Type = 'any'; Default = $null }
    )
}

function New-OrchestratorError {
    # A typed error. With -ParamName the exception is an ArgumentException that names the parameter; the message never holds a caller's value.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$ErrorId,
        [Parameter(Mandatory)][string]$Message,
        [string]$ParamName
    )

    $exception = if ($PSBoundParameters.ContainsKey('ParamName')) { [System.ArgumentException]::new($Message, $ParamName) } else { [System.InvalidOperationException]::new($Message) }
    [System.Management.Automation.ErrorRecord]::new($exception, $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
}

function Get-OrchestratorMember {
    # The value of a member of a dictionary or of an object, or $null when there is none. The value is handed back as the one object it is
    # (an array stays an array): a function that outputs an array gives its caller the elements, so the value is wrapped once.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    $value = $null
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { $value = $InputObject[$Name] }
    }
    elseif ($null -ne $InputObject) {
        $property = $InputObject.PSObject.Properties[$Name]
        if ($null -ne $property) { $value = $property.Value }
    }
    , $value
}

function Test-OrchestratorMemberName {
    # True when a dictionary holds the key, or an object has the property, even when its value is $null (Get-OrchestratorMember cannot tell the two apart).
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($InputObject -is [System.Collections.IDictionary]) { return [bool]$InputObject.Contains($Name) }
    if ($null -eq $InputObject) { return $false }
    $null -ne $InputObject.PSObject.Properties[$Name]
}

function Get-OrchestratorSafeName {
    # A name that may appear in a message: a plain identifier, or a question mark, so that no text of a caller reaches a message through a name.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Name)

    if ($Name -is [string] -and [regex]::IsMatch($Name, $script:PlainNamePattern, $script:Invariant)) { return $Name }
    '?'
}

function Test-ContextObject {
    # True for a custom object or a dictionary, which is what JSON and a hashtable make; false for a string, a number, an array and the rest.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $false }
    $base = $Value.PSObject.BaseObject
    ($base -is [System.Management.Automation.PSCustomObject]) -or ($base -is [System.Collections.IDictionary])
}

function Get-ContextMemberName {
    # The member names of a custom object or of a dictionary; a key that is no string has the empty name, which no closed list holds.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][object]$InputObject)

    if ($InputObject -is [System.Collections.IDictionary]) {
        return [string[]]@($InputObject.Keys | ForEach-Object { if ($_ -is [string]) { $_ } else { '' } })
    }
    [string[]]@($InputObject.PSObject.Properties | ForEach-Object { $_.Name })
}

function Assert-ContextChoice {
    # The value is one of the allowed values, compared ordinally.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Parameter,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Value,
        [Parameter(Mandatory)][System.Collections.Generic.HashSet[string]]$Allowed,
        [string]$ErrorId = 'StageContextInvalid'
    )

    if (-not $Allowed.Contains($Value)) {
        throw (New-OrchestratorError -ErrorId $ErrorId -ParamName $Parameter -Message "-$Parameter is not one of the values that this function allows.")
    }
}

function ConvertTo-ContextSubscriptionId {
    # A subscription id (a GUID of the form 8-4-4-4-12) in lower case.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Parameter,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Value
    )

    if (-not [regex]::IsMatch($Value, $script:GuidPattern, $script:Invariant)) {
        throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName $Parameter -Message "-$Parameter must be a GUID of the form 8-4-4-4-12.")
    }
    $Value.ToLowerInvariant()
}

function Assert-ContextGroupName {
    # A resource group name: 1 to 90 ASCII letters, digits, hyphens, underscores, periods and parentheses, not ending in a period. The group
    # need not exist.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Parameter,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Value
    )

    if (-not [regex]::IsMatch($Value, $script:GroupNamePattern, $script:Invariant) -or $Value.EndsWith('.', [System.StringComparison]::Ordinal)) {
        throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName $Parameter -Message "-$Parameter must be a resource group name: 1 to 90 ASCII letters, digits, hyphens, underscores, periods and parentheses, not ending in a period.")
    }
}

function ConvertTo-ContextArtifactsDir {
    # The full path of the artifacts folder, resolved against the current location of the caller. The folder is never created here.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Value,
        [Parameter(Mandatory)][System.Management.Automation.PSCmdlet]$Cmdlet
    )

    $invalid = [System.IO.Path]::GetInvalidPathChars()
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value.IndexOfAny($invalid) -ge 0) {
        throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'ArtifactsDir' -Message '-ArtifactsDir must be a folder path that is not empty and holds no control or reserved character.')
    }
    try { [System.IO.Path]::GetFullPath($Cmdlet.GetUnresolvedProviderPathFromPSPath($Value)) }
    catch { throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'ArtifactsDir' -Message '-ArtifactsDir is not a path that can be resolved to a full path.') }
}

function Assert-ContextUtcTime {
    # A time is empty or a [datetime] of the kind Utc. PowerShell reads the text 2026-11-04T10:00:00Z as local time, so text is refused too.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Parameter,
        [AllowNull()][Nullable[datetime]]$Value
    )

    if ($null -eq $Value) { return }
    if ($Value.Kind -ne [System.DateTimeKind]::Utc) {
        throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName $Parameter -Message "-$Parameter must be a UTC time: a [datetime] of the kind Utc.")
    }
}

function Assert-ContextWorkspaceId {
    # Empty, or the resource id of a Log Analytics workspace.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)

    if ($Value.Length -eq 0) { return }
    if (-not [regex]::IsMatch($Value, $script:WorkspacePattern, $script:InvariantIgnoreCase)) {
        throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'WorkspaceResourceId' -Message '-WorkspaceResourceId must be empty or the resource id of a Log Analytics workspace.')
    }
}

function Get-RestoredRefSchemaText {
    # The text of restored-ref.schema.json, read on every call and proved once for each distinct text: Test-Json answers true for every input
    # when the schema cannot be parsed, so a schema that accepts an empty object is refused instead of trusted.
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not (Test-Path -LiteralPath $script:RestoredRefSchemaPath -PathType Leaf)) {
        throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -Message 'The schema restored-ref.schema.json was not found.')
    }
    try { $text = [System.IO.File]::ReadAllText($script:RestoredRefSchemaPath, $script:Utf8Strict) }
    catch { throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -Message 'The schema restored-ref.schema.json cannot be read as UTF-8 text.') }
    $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($text)))
    if (-not $script:CheckedSchemas.Contains($hash)) {
        if (Test-Json -Json '{}' -Schema $text -ErrorAction SilentlyContinue) {
            throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -Message 'The schema restored-ref.schema.json accepts an empty object, so it cannot be trusted.')
        }
        $null = $script:CheckedSchemas.Add($hash)
    }
    $text
}

function Assert-ContextRestoredRef {
    # One item of Restore.RestoredRefs is a restored reference (restored-ref.schema.json). The message holds the index and nothing of the item.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Item,
        [Parameter(Mandatory)][int]$Index
    )

    $valid = $false
    if ($null -ne $Item) {
        try { $json = ConvertTo-ScanJson -InputObject $Item -Depth 5 -Compress }
        catch { $json = $null }
        if ($null -ne $json) { $valid = [bool](Test-Json -Json $json -Schema (Get-RestoredRefSchemaText) -ErrorAction SilentlyContinue) }
    }
    if (-not $valid) {
        throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'Restore' -Message "-Restore.RestoredRefs[$Index] is not a restored reference (restored-ref.schema.json).")
    }
}

function Assert-ContextCleanupRef {
    # One item of Restore.CleanupRefs: an object with a kind, a resourceId and the id of this run in createdByRunId, compared ordinally. Other
    # members (the proof of the ref, for example a job id) are allowed.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Item,
        [Parameter(Mandatory)][int]$Index,
        [Parameter(Mandatory)][string]$RunId
    )

    $place = "-Restore.CleanupRefs[$Index]"
    if (-not (Test-ContextObject -Value $Item)) {
        throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'Restore' -Message "$place must be an object.")
    }
    foreach ($name in @('kind', 'resourceId')) {
        $value = Get-OrchestratorMember -InputObject $Item -Name $name
        if ($value -isnot [string] -or $value.Length -eq 0) {
            throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'Restore' -Message "$place has no $name.")
        }
    }
    $owner = Get-OrchestratorMember -InputObject $Item -Name 'createdByRunId'
    if ($owner -isnot [string] -or -not [string]::Equals($owner, $RunId, [System.StringComparison]::Ordinal)) {
        throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'Restore' -Message "$place was not created by this run (createdByRunId).")
    }
}

function ConvertTo-ContextRefList {
    # A list of refs as a new [object[]]; null is the empty list. A string, an object and anything that is no list is refused. The array is
    # handed back as the one value it is (see Get-OrchestratorMember), so call this without @().
    [CmdletBinding()]
    [OutputType([object[]])]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$Place
    )

    if ($null -eq $Value) { return , [object[]]@() }
    if ($Value -is [string] -or $Value -isnot [System.Collections.IList]) {
        throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'Restore' -Message "-Restore.$Place must be a list.")
    }
    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Value) { $items.Add($item) }
    , $items.ToArray()
}

function ConvertTo-ContextRestore {
    # The Restore member of a context: a new object with the five members of a restore, in order. A caller's Restore is a closed object, so
    # an unknown member (or one in another letter case) is refused; a member that is left out, or null, takes the empty value.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$RunId
    )

    $provider = $null
    $recoveryPoint = $null
    $timings = $null
    $restoredRefs = $null
    $cleanupRefs = $null
    if ($null -ne $Value) {
        if (-not (Test-ContextObject -Value $Value)) {
            throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'Restore' -Message '-Restore must be an object with the members of a restore.')
        }
        foreach ($name in @(Get-ContextMemberName -InputObject $Value)) {
            if (-not $script:RestoreMembers.Contains($name)) {
                throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'Restore' -Message "-Restore has a member '$(Get-OrchestratorSafeName -Name $name)' that a restore does not have.")
            }
        }
        $provider = Get-OrchestratorMember -InputObject $Value -Name 'Provider'
        $recoveryPoint = Get-OrchestratorMember -InputObject $Value -Name 'RecoveryPoint'
        $timings = Get-OrchestratorMember -InputObject $Value -Name 'Timings'
        $restoredRefs = Get-OrchestratorMember -InputObject $Value -Name 'RestoredRefs'
        $cleanupRefs = Get-OrchestratorMember -InputObject $Value -Name 'CleanupRefs'
    }

    $restored = ConvertTo-ContextRefList -Value $restoredRefs -Place 'RestoredRefs'
    for ($index = 0; $index -lt $restored.Count; $index++) { Assert-ContextRestoredRef -Item $restored[$index] -Index $index }
    $cleanup = ConvertTo-ContextRefList -Value $cleanupRefs -Place 'CleanupRefs'
    for ($index = 0; $index -lt $cleanup.Count; $index++) { Assert-ContextCleanupRef -Item $cleanup[$index] -Index $index -RunId $RunId }

    $timingsValue = $timings
    if ($null -eq $timingsValue) { $timingsValue = [pscustomobject]@{} }
    [pscustomobject][ordered]@{
        Provider      = $provider
        RecoveryPoint = $recoveryPoint
        Timings       = $timingsValue
        RestoredRefs  = $restored
        CleanupRefs   = $cleanup
    }
}

function Get-ExtensionProblem {
    # Why a value does not fit the spec of an extension key, as a phrase that holds no value, or $null when it fits.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][hashtable]$Spec,
        [AllowNull()][object]$Value
    )

    switch ($Spec.Type) {
        'int' {
            if ($Value -isnot [int] -or $Value -lt $Spec.Min -or $Value -gt $Spec.Max) { return "must be an integer from $($Spec.Min) to $($Spec.Max)" }
        }
        'string' {
            if ($Value -isnot [string]) { return 'must be a string' }
            if ($Spec.ContainsKey('Values')) {
                $listed = $false
                foreach ($allowed in $Spec.Values) { if ([string]::Equals($Value, $allowed, [System.StringComparison]::Ordinal)) { $listed = $true } }
                if (-not $listed) { return "must be one of: $($Spec.Values -join ', ')" }
            }
            if ($Spec.ContainsKey('MaxLength') -and $Value.Length -gt $Spec.MaxLength) { return "must be at most $($Spec.MaxLength) characters" }
        }
        'string[]' {
            if ($Value -is [string] -or $Value -isnot [System.Collections.IList]) { return 'must be a list of strings' }
            if ($Value.Count -gt $Spec.MaxItems) { return "must hold at most $($Spec.MaxItems) items" }
            foreach ($item in $Value) {
                if ($item -isnot [string] -or -not [regex]::IsMatch($item, $Spec.ItemPattern, $script:Invariant)) { return 'must hold only address prefixes such as 10.0.0.0/16' }
            }
        }
    }
    $null
}

function ConvertTo-ExtensionValue {
    # A value that fits its spec, as it is stored: an int as an int and a list as a new [string[]]. A value of an any key is stored unchanged.
    # The result is handed back as the one value it is, so call this without @().
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Spec,
        [AllowNull()][object]$Value
    )

    if ($Spec.Type -ceq 'string[]') {
        $items = [System.Collections.Generic.List[string]]::new()
        foreach ($item in $Value) { $items.Add([string]$item) }
        return , $items.ToArray()
    }
    if ($Spec.Type -ceq 'int') { return , [int]$Value }
    , $Value
}

function ConvertTo-ContextExtension {
    # The Extension member: one property per key of the stage's closed list, in list order, holding the supplied value or the default. An
    # unknown key (matched ordinally), a key of another stage, a value of the wrong type or range is refused, naming the key and the stage.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Stage,
        [AllowNull()][hashtable]$Value
    )

    $specs = [System.Collections.Generic.List[object]]::new()
    foreach ($spec in $script:ExtensionBase) { $specs.Add($spec) }
    if ($script:ExtensionByStage.ContainsKey($Stage)) { foreach ($spec in $script:ExtensionByStage[$Stage]) { $specs.Add($spec) } }
    $byName = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($spec in $specs) { $byName[$spec.Name] = $spec }

    $supplied = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    if ($null -ne $Value) {
        foreach ($key in @($Value.Keys)) {
            if ($key -isnot [string] -or -not $byName.ContainsKey($key)) {
                throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'Extension' -Message "-Extension has the key '$(Get-OrchestratorSafeName -Name $key)', which the stage $Stage does not list.")
            }
            $problem = Get-ExtensionProblem -Spec $byName[$key] -Value $Value[$key]
            if ($null -ne $problem) {
                throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'Extension' -Message "-Extension key '$key' of the stage $Stage $problem.")
            }
            $supplied[$key] = ConvertTo-ExtensionValue -Spec $byName[$key] -Value $Value[$key]
        }
    }

    $members = [ordered]@{}
    foreach ($spec in $specs) {
        if ($supplied.ContainsKey($spec.Name)) { $stored = $supplied[$spec.Name] }
        elseif ($spec.Type -ceq 'string[]') { $stored = [string[]]@() }
        else { $stored = $spec.Default }
        $members[$spec.Name] = $stored
    }
    [pscustomobject]$members
}

function New-StageContext {
    <#
    .SYNOPSIS
        Builds the one object that every stage module receives: the scan-module-context contract fields plus Stage, Manifest, Twin, Restore and Extension.

    .DESCRIPTION
        The only constructor of a StageContext. A caller never builds the object by hand: a test over src/scripts/dr-pipeline
        finds no object literal that holds both a Twin and a Restore member outside this function. Every input is checked, in the order of the
        parameters, before anything is read or built, and the first problem stops the call with the typed StageContextInvalid (an
        ArgumentException that names the parameter) or with the binding error of PowerShell. A message never repeats a value. The function
        writes nothing, never creates the artifacts folder and reaches Azure only through Resolve-TwinContext, once, as the last step.

        The members, in order: RunId, SubscriptionId (in lower case), Region, SourceCellRg, TwinRg, CellType, WorkspaceResourceId,
        DrillWindow{Start, End}, RestoredRefs (the items of Restore.RestoredRefs), WorkloadShapes (their distinct shapes, ordinal),
        PriorResults (empty, the orchestrator fills it), ArtifactsDir (a full path), DeadlineUtc, Stage, Manifest (an empty document when
        none is given), Twin{SubscriptionId, ResourceGroup, Region, VnetId}, Restore{Provider, RecoveryPoint, Timings, RestoredRefs,
        CleanupRefs} and Extension. There is no TenantId.

        Patterns end in \z and are case-sensitive. A resource group name is ASCII. A time is a [datetime] of the kind Utc: PowerShell reads
        the text 2026-11-04T10:00:00Z as local time, so pass a value that already has the kind Utc.

    .PARAMETER Stage
        One of protect, deploy, restore, integrity, scan, functional, score, respond.

    .PARAMETER RunId
        ^[a-z0-9][a-z0-9-]{0,39}\z, the rule of Get-ForgeRunTag.

    .PARAMETER SubscriptionId
        A GUID. It is stored in lower case.

    .PARAMETER Region
        ^[a-z][a-z0-9]{2,29}\z.

    .PARAMETER SourceCellRg
        The source CELL group: 1 to 90 ASCII letters, digits, hyphens, underscores, periods and parentheses, not ending in a period.

    .PARAMETER TwinRg
        The twin group, by the same rule. Assert-NotSourceCellRg must pass.

    .PARAMETER CellType
        One of validation-twin, recovery-twin-ephemeral, recovery-twin-persistent, forensic, analytics.

    .PARAMETER ArtifactsDir
        A folder path that is not empty. It is stored as a full path and is never created here.

    .PARAMETER Manifest
        A custom object or a hashtable; null means an empty document. A string, a number and an array are refused.

    .PARAMETER Stage1Result
        The result of Stage 1, handed to Resolve-TwinContext.

    .PARAMETER Restore
        A closed object with Provider, RecoveryPoint, Timings, RestoredRefs and CleanupRefs; an unknown member is refused. Every item of
        RestoredRefs must satisfy restored-ref.schema.json and every item of CleanupRefs needs kind, resourceId and a createdByRunId equal
        to -RunId.

    .PARAMETER WorkspaceResourceId
        Empty, or the resource id of a Log Analytics workspace.

    .PARAMETER DrillStartUtc
        A [datetime] of the kind Utc, not after -DrillEndUtc.

    .PARAMETER DrillEndUtc
        A [datetime] of the kind Utc.

    .PARAMETER DeadlineUtc
        A [datetime] of the kind Utc.

    .PARAMETER Extension
        A hashtable with keys of the closed list of the stage: TtlMinutes for every stage; OssSubstrate, OssFixtureDir and
        OssTestRepositoryGroup for restore; AddressPrefixes for functional; StageResults, Recommended, Weights, Gates, Measured and Targets
        for score. An unknown key, a key of another stage and a wrong value are refused.

    .EXAMPLE
        $context = New-StageContext -Stage protect -RunId run-1 -SubscriptionId $sub -Region westeurope -SourceCellRg rg-cell -TwinRg rg-twin -CellType validation-twin -ArtifactsDir $dir
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory and changes nothing.')]
    [CmdletBinding(PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond', IgnoreCase = $false)][string]$Stage,
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9][a-z0-9-]{0,39}\z', Options = 'None')][string]$RunId,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9]{2,29}\z', Options = 'None')][string]$Region,
        [Parameter(Mandatory)][string]$SourceCellRg,
        [Parameter(Mandatory)][string]$TwinRg,
        [Parameter(Mandatory)][ValidateSet('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics', IgnoreCase = $false)][string]$CellType,
        [Parameter(Mandatory)][string]$ArtifactsDir,
        [pscustomobject]$Manifest = $null,
        [pscustomobject]$Stage1Result = $null,
        [pscustomobject]$Restore = $null,
        [string]$WorkspaceResourceId = '',
        [Nullable[datetime]]$DrillStartUtc = $null,
        [Nullable[datetime]]$DrillEndUtc = $null,
        [Nullable[datetime]]$DeadlineUtc = $null,
        [hashtable]$Extension = $null
    )

    # ValidateSet compares with the culture, so the two sets are checked again, ordinally.
    Assert-ContextChoice -Parameter 'Stage' -Value $Stage -Allowed $script:Stages
    $subscription = ConvertTo-ContextSubscriptionId -Parameter 'SubscriptionId' -Value $SubscriptionId
    Assert-ContextGroupName -Parameter 'SourceCellRg' -Value $SourceCellRg
    Assert-ContextGroupName -Parameter 'TwinRg' -Value $TwinRg
    try { Assert-NotSourceCellRg -TwinRg $TwinRg -SourceCellRg $SourceCellRg }
    catch { throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'TwinRg' -Message '-TwinRg must not be the source CELL group that -SourceCellRg names.') }
    Assert-ContextChoice -Parameter 'CellType' -Value $CellType -Allowed $script:CellTypes
    $artifacts = ConvertTo-ContextArtifactsDir -Value $ArtifactsDir -Cmdlet $PSCmdlet

    $manifestDocument = $Manifest
    if ($null -eq $manifestDocument) { $manifestDocument = [pscustomobject]@{} }
    elseif (-not (Test-ContextObject -Value $manifestDocument)) {
        throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'Manifest' -Message '-Manifest must be a custom object or a hashtable, never a string, a number or an array.')
    }
    $restoreObject = ConvertTo-ContextRestore -Value $Restore -RunId $RunId
    Assert-ContextWorkspaceId -Value $WorkspaceResourceId
    Assert-ContextUtcTime -Parameter 'DrillStartUtc' -Value $DrillStartUtc
    Assert-ContextUtcTime -Parameter 'DrillEndUtc' -Value $DrillEndUtc
    if ($null -ne $DrillStartUtc -and $null -ne $DrillEndUtc -and $DrillStartUtc -gt $DrillEndUtc) {
        throw (New-OrchestratorError -ErrorId 'StageContextInvalid' -ParamName 'DrillStartUtc' -Message '-DrillStartUtc must not be later than -DrillEndUtc.')
    }
    Assert-ContextUtcTime -Parameter 'DeadlineUtc' -Value $DeadlineUtc
    $extensionObject = ConvertTo-ContextExtension -Stage $Stage -Value $Extension

    $shapes = [System.Collections.Generic.SortedSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($ref in $restoreObject.RestoredRefs) { $null = $shapes.Add([string](Get-OrchestratorMember -InputObject $ref -Name 'shape')) }

    # The one read of Azure, last: nothing above it reads or builds anything. Only the network id of the answer is used, so a member that
    # the answer adds never reaches the context.
    $resolved = Resolve-TwinContext -SubscriptionId $subscription -ResourceGroup $TwinRg -Region $Region -Stage1Result $Stage1Result
    $vnetId = $null
    $candidate = Get-OrchestratorMember -InputObject $resolved -Name 'VnetId'
    if ($candidate -is [string] -and $candidate.Length -gt 0) { $vnetId = $candidate }
    $twinObject = [pscustomobject][ordered]@{ SubscriptionId = $subscription; ResourceGroup = $TwinRg; Region = $Region; VnetId = $vnetId }

    [pscustomobject][ordered]@{
        RunId               = $RunId
        SubscriptionId      = $subscription
        Region              = $Region
        SourceCellRg        = $SourceCellRg
        TwinRg              = $TwinRg
        CellType            = $CellType
        WorkspaceResourceId = $WorkspaceResourceId
        DrillWindow         = [pscustomobject][ordered]@{ Start = $DrillStartUtc; End = $DrillEndUtc }
        RestoredRefs        = $restoreObject.RestoredRefs
        WorkloadShapes      = [string[]]@($shapes)
        PriorResults        = [object[]]@()
        ArtifactsDir        = $artifacts
        DeadlineUtc         = $DeadlineUtc
        Stage               = $Stage
        Manifest            = $manifestDocument
        Twin                = $twinObject
        Restore             = $restoreObject
        Extension           = $extensionObject
    }
}

function Test-TwinVnetId {
    # True when the id is the id of a virtual network of the twin group: the subscription and the group compared without regard to case, as
    # Azure compares them, and nothing after the name of the network (no subnet, no query, no line break).
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()][object]$Id,
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroup
    )

    if ($Id -isnot [string]) { return $false }
    $pattern = '^/subscriptions/' + [regex]::Escape($SubscriptionId) + '/resourcegroups/' + [regex]::Escape($ResourceGroup) + '/providers/microsoft\.network/virtualnetworks/[A-Za-z0-9_.-]{1,80}\z'
    [regex]::IsMatch($Id, $pattern, $script:InvariantIgnoreCase)
}

function Get-TwinVnetList {
    # The seam of the twin lookup: one GET of the virtual networks of the twin group through the one Azure door. It returns the parsed
    # response (value[] and nextLink) and throws when the call fails. A test mocks it, or mocks az below Invoke-ScanAzRest.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroup
    )

    $uri = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroup/providers/Microsoft.Network/virtualNetworks?api-version=$($script:VnetListApiVersion)"
    Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri $uri
}

function Find-TwinVnetId {
    # Stage 1's network id when it lies in the twin group, else the id of the single network of the group; $null for none, for several, for
    # a list that cannot be read as one page and for an id that lies outside the group.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroup,
        [AllowNull()][object]$Stage1Result
    )

    $data = Get-OrchestratorMember -InputObject $Stage1Result -Name 'data'
    $twin = Get-OrchestratorMember -InputObject $data -Name 'twin'
    $fromStage1 = Get-OrchestratorMember -InputObject $twin -Name 'vnetId'
    if (Test-TwinVnetId -Id $fromStage1 -SubscriptionId $SubscriptionId -ResourceGroup $ResourceGroup) { return [string]$fromStage1 }

    $response = Get-TwinVnetList -SubscriptionId $SubscriptionId -ResourceGroup $ResourceGroup
    if ($null -eq $response -or $response -is [string]) { return $null }
    $nextLink = Get-OrchestratorMember -InputObject $response -Name 'nextLink'
    if ($null -ne $nextLink -and "$nextLink".Length -gt 0) { return $null }
    $networks = Get-OrchestratorMember -InputObject $response -Name 'value'
    if ($networks -is [string] -or $networks -isnot [System.Collections.IList] -or $networks.Count -ne 1) { return $null }
    $id = Get-OrchestratorMember -InputObject $networks[0] -Name 'id'
    if (Test-TwinVnetId -Id $id -SubscriptionId $SubscriptionId -ResourceGroup $ResourceGroup) { return [string]$id }
    $null
}

function Resolve-TwinContext {
    <#
    .SYNOPSIS
        The Twin member of a stage context: the run's own subscription, group and region, and the id of the one virtual network of the twin.

    .DESCRIPTION
        SubscriptionId, ResourceGroup and Region are the run's own parameters, as given; they never come from Stage 1's data.twin. VnetId is
        the vnetId of Stage 1 (data.twin.vnetId) when it names a virtual network of the twin group of this run, with no read; otherwise
        it is the id of the single virtual network of the twin group, read once through the seam Get-TwinVnetList (a GET through
        Invoke-ScanAzRest; a second item or a nextLink means several). No network, several, a list that cannot be read, an id outside the
        twin group (another group or subscription, in any letter case) and a failed read leave VnetId null, which a module reports as
        unavailable(target-vnet). The lookup never throws. The two identifiers are checked first, because they are put in a URL: a
        subscription id that is no GUID or a group name that breaks the group rule raises StageContextInvalid and nothing is read.

    .PARAMETER SubscriptionId
        The subscription of the twin, a GUID.

    .PARAMETER ResourceGroup
        The twin group.

    .PARAMETER Region
        The region of the run.

    .PARAMETER Stage1Result
        The result of Stage 1. Only data.twin.vnetId is read, and only when it lies in the twin group.

    .EXAMPLE
        $twin = Resolve-TwinContext -SubscriptionId $sub -ResourceGroup $twinRg -Region westeurope -Stage1Result $stage1
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroup,
        [Parameter(Mandatory)][string]$Region,
        [pscustomobject]$Stage1Result = $null
    )

    $null = ConvertTo-ContextSubscriptionId -Parameter 'SubscriptionId' -Value $SubscriptionId
    Assert-ContextGroupName -Parameter 'ResourceGroup' -Value $ResourceGroup

    $vnetId = $null
    try { $vnetId = Find-TwinVnetId -SubscriptionId $SubscriptionId -ResourceGroup $ResourceGroup -Stage1Result $Stage1Result }
    catch { Write-Verbose 'The virtual network of the twin group could not be read, so VnetId stays empty (target-vnet).' }

    [pscustomobject][ordered]@{ SubscriptionId = $SubscriptionId; ResourceGroup = $ResourceGroup; Region = $Region; VnetId = $vnetId }
}

function Get-OrchestratorItem {
    # The items of a list member, one at a time (so call it inside @()): none when the member is absent or null, one for a value that is no
    # list. A dictionary is one value and not a list of entries.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    $value = Get-OrchestratorMember -InputObject $InputObject -Name $Name
    if ($null -eq $value) { return }
    if ($value -is [System.Collections.IList] -and $value -isnot [string]) { foreach ($item in $value) { $item } }
    else { $value }
}

function Get-OrchestratorSafeId {
    # A module id that may appear in a message: a token, or a question mark.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Id)

    if ($Id -is [string] -and [regex]::IsMatch($Id, $script:TokenPattern, $script:Invariant)) { return $Id }
    '?'
}

function ConvertTo-OrchestratorPlain {
    # A deep copy of a value, ready to be kept and written: a date is its UTC text with seven fractional digits (the form of the stage-result contract), an object
    # or a dictionary is a [pscustomobject] with its members in order, a list is an [object[]]. A value of any other type is kept as it is. The
    # copy is handed back as the one value it is, so call this without @().
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value,
        [int]$Level = 0
    )

    if ($Level -gt $script:MaxCopyDepth) { throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -Message 'A result is nested deeper than 20 levels.') }
    if ($null -eq $Value) { return , $null }
    if ($Value -is [datetime]) { return , $Value.ToUniversalTime().ToString('o', $script:InvariantCulture) }
    if ($Value -is [datetimeoffset]) { return , $Value.UtcDateTime.ToString('o', $script:InvariantCulture) }
    if ($Value -is [string] -or $Value -is [ValueType]) { return , $Value }
    if ($Value -is [System.Collections.IDictionary]) {
        $members = [ordered]@{}
        foreach ($key in $Value.Keys) { $members[[string]$key] = ConvertTo-OrchestratorPlain -Value $Value[$key] -Level ($Level + 1) }
        return , [pscustomobject]$members
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) { $items.Add((ConvertTo-OrchestratorPlain -Value $item -Level ($Level + 1))) }
        return , $items.ToArray()
    }
    if ($Value.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]) {
        $members = [ordered]@{}
        foreach ($property in $Value.PSObject.Properties) { $members[$property.Name] = ConvertTo-OrchestratorPlain -Value $property.Value -Level ($Level + 1) }
        return , [pscustomobject]$members
    }
    , $Value
}

function ConvertTo-StageRunUtc {
    # The UTC instant of a context's DeadlineUtc, or $null when there is none or it cannot be read as a date.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    try { ([datetime]$Value).ToUniversalTime() }
    catch { $null }
}

function ConvertTo-StageRunRow {
    # One normalised row of the profile: what the orchestrator needs and nothing it has to look up again. A row that does not say what it must
    # say is refused, and the message names the row by its id when the id is a token.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Item,
        [Parameter(Mandatory)][int]$Index,
        [Parameter(Mandatory)][string]$Stage
    )

    $place = "-Profile[$Index]"
    if (-not (Test-ContextObject -Value $Item)) {
        throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'Profile' -Message "$place must be an object.")
    }
    $id = Get-OrchestratorMember -InputObject $Item -Name 'id'
    if ($id -isnot [string] -or -not [regex]::IsMatch($id, $script:TokenPattern, $script:Invariant)) {
        throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'Profile' -Message "$place has no id that is a token (lowercase letters, digits and hyphens, at most 64).")
    }
    $place = "-Profile row '$id'"
    $enabled = Get-OrchestratorMember -InputObject $Item -Name 'enabled'
    $required = Get-OrchestratorMember -InputObject $Item -Name 'required'
    if ($enabled -isnot [bool] -or $required -isnot [bool]) {
        throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'Profile' -Message "$place needs the boolean members enabled and required.")
    }
    $mode = Get-OrchestratorMember -InputObject $Item -Name 'mode'
    if ($mode -isnot [string] -or -not $script:Modes.Contains($mode)) {
        throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'Profile' -Message "$place needs a mode of gate or advisory.")
    }
    $rowStage = Get-OrchestratorMember -InputObject $Item -Name 'stage'
    if ($null -ne $rowStage -and ($rowStage -isnot [string] -or -not [string]::Equals($rowStage, $Stage, [System.StringComparison]::Ordinal))) {
        throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'Profile' -Message "$place is a row of another stage than the one that -Stage names.")
    }
    $options = Get-OrchestratorMember -InputObject $Item -Name 'options'
    if ($null -ne $options -and $options -isnot [System.Collections.IDictionary]) {
        throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'Profile' -Message "$place has options that are no dictionary.")
    }
    $class = Get-OrchestratorMember -InputObject $Item -Name 'class'
    if ($null -ne $class -and $class -isnot [string]) {
        throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'Profile' -Message "$place has a class that is no string.")
    }
    $source = Get-OrchestratorMember -InputObject $Item -Name 'source'
    if ($null -eq $source) { $source = 'default' }
    if ($source -isnot [string] -or -not $script:RowSources.Contains($source)) {
        throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'Profile' -Message "$place has a source that is none of default, manifest, profile and blueprint.")
    }
    # recommended and weight are what Resolve-StageProfile reads from the descriptor. A row that a caller builds by hand and that names neither is
    # not recommended and has the weight 1. A row that names recommended must give a boolean (as it must for enabled): a value that is not one is refused,
    # because a gate that guesses what the descriptor recommended can be switched off by a typo. A weight that is no finite number counts as 1, as in the scan foundation.
    $recommended = $false
    if (Test-OrchestratorMemberName -InputObject $Item -Name 'recommended') {
        $recommended = Get-OrchestratorMember -InputObject $Item -Name 'recommended'
        if ($recommended -isnot [bool]) {
            throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'Profile' -Message "$place has a recommended member that is no boolean.")
        }
    }
    $weight = ConvertTo-ScanDouble -Value (Get-OrchestratorMember -InputObject $Item -Name 'weight')
    [pscustomobject][ordered]@{
        Id          = $id
        Enabled     = $enabled
        Mode        = $mode
        Required    = $required
        Options     = $options
        Class       = [string]$class
        Recommended = $recommended
        Weight      = $(if ($null -ne $weight) { [double]$weight } else { 1.0 })
    }
}

function New-StageRunResult {
    # The result that the orchestrator writes for a module that did not give one: unavailable or skipped, with a reason, the row's mode and
    # required flag and a version of 0.0.0.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Row,
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][ValidateSet('skipped', 'unavailable', IgnoreCase = $false)][string]$State,
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][datetime]$StartedAt
    )

    $result = New-StageModuleResult -Stage $Stage -ModuleId $Row.Id -ModuleVersion '0.0.0' -Mode $Row.Mode -Required $Row.Required -StartedAt $StartedAt -CompletedAt ([datetime]::UtcNow) -CoverageState $State -Reason $Reason
    ConvertTo-OrchestratorPlain -Value $result
}

function Resolve-StageModuleOutput {
    # What a module returned, as { Result, Problem }: the native result that the run keeps, or the first way in which the output breaks the stage-result contract or
    # the rules of the row. The profile decides mode and required, so both are stamped on the copy that is kept; the module's own are dropped.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Output,
        [Parameter(Mandatory)][pscustomobject]$Row,
        [Parameter(Mandatory)][string]$Stage
    )

    if ($null -eq $Output -or $Output -is [string] -or $Output -is [ValueType]) {
        return [pscustomobject]@{ Result = $null; Problem = 'the module did not return a result object' }
    }
    # Whatever the check of the result does, a failure of it is this module's and nobody else's: the text of the exception is dropped, because
    # the module wrote what the exception is about.
    try {
        $native = $Output
        if ([string]::Equals([string](Get-OrchestratorMember -InputObject $Output -Name 'schemaVersion'), '1.0', [System.StringComparison]::Ordinal)) {
            if (-not [string]::Equals($Stage, 'scan', [System.StringComparison]::Ordinal)) {
                return [pscustomobject]@{ Result = $null; Problem = 'a result of schemaVersion 1.0 is a scan result, and only the stage scan takes one' }
            }
            try { $native = ConvertTo-StageModuleResultFromScan -ScanResult $Output }
            catch { return [pscustomobject]@{ Result = $null; Problem = 'the scan result cannot be read as a stage result' } }
        }
        else {
            $check = Test-StageModuleResult -Result $Output
            if (-not $check.Valid) { return [pscustomobject]@{ Result = $null; Problem = ('the result breaks the stage-result contract: ' + [string]@($check.Errors)[0]) } }
        }

        $copy = ConvertTo-OrchestratorPlain -Value $native
        $resultStage = Get-OrchestratorMember -InputObject $copy -Name 'stage'
        if ($resultStage -isnot [string] -or -not [string]::Equals($resultStage, $Stage, [System.StringComparison]::Ordinal)) {
            return [pscustomobject]@{ Result = $null; Problem = 'the stage of the result is not the stage of the run' }
        }
        $moduleId = Get-OrchestratorMember -InputObject (Get-OrchestratorMember -InputObject $copy -Name 'module') -Name 'id'
        if ($moduleId -isnot [string] -or -not [string]::Equals($moduleId, $Row.Id, [System.StringComparison]::Ordinal)) {
            return [pscustomobject]@{ Result = $null; Problem = 'the module id of the result is not the id of the row' }
        }
        $isTriage = [string]::Equals($Row.Class, $script:AiTriageClass, [System.StringComparison]::Ordinal)
        foreach ($finding in @(Get-OrchestratorItem -InputObject $copy -Name 'findings')) {
            $category = [string](Get-OrchestratorMember -InputObject $finding -Name 'category')
            $severity = [string](Get-OrchestratorMember -InputObject $finding -Name 'severity')
            if (-not $isTriage -and [string]::Equals($category, 'advisory', [System.StringComparison]::Ordinal)) {
                return [pscustomobject]@{ Result = $null; Problem = 'the category advisory is reserved for ai-triage modules' }
            }
            if ($isTriage -and -not [string]::Equals($severity, 'info', [System.StringComparison]::Ordinal)) {
                return [pscustomobject]@{ Result = $null; Problem = 'an ai-triage module never reports a finding above info' }
            }
        }
        $copy.mode = $Row.Mode
        $copy.required = $Row.Required
    }
    catch { return [pscustomobject]@{ Result = $null; Problem = 'the result could not be checked' } }
    [pscustomobject]@{ Result = $copy; Problem = $null }
}

function Write-StageResultArtifact {
    # Writes one result to <ArtifactsDir>/stage-modules/<stage>/<id>.json. It never throws: a result that is valid and cannot be written is still
    # a result, so the failure comes back as a diagnostic, or $null when the file was written (or there is no folder to write to).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][AllowEmptyString()][string]$ArtifactsDir,
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][pscustomobject]$Result
    )

    if ([string]::IsNullOrEmpty($ArtifactsDir)) { return $null }
    try {
        $folder = [System.IO.Path]::Combine($ArtifactsDir, 'stage-modules', $Stage)
        $null = [System.IO.Directory]::CreateDirectory($folder)
        [System.IO.File]::WriteAllText([System.IO.Path]::Combine($folder, "$Id.json"), (ConvertTo-ScanJson -InputObject $Result -Depth 20), [System.Text.UTF8Encoding]::new($false))
    }
    catch { return [pscustomobject]@{ id = $Id; reason = 'artifact-not-written'; message = (ConvertTo-ScanRedactedMessage -Text "The result could not be written: $($_.Exception.Message)") } }
    $null
}

function Invoke-StageModuleEntry {
    # Runs one enabled module. It always returns Result; Diagnostic is set when the orchestrator replaced what the module gave.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Row,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][string]$ModuleRoot,
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$PriorResult
    )

    $start = [datetime]::UtcNow
    $replace = {
        param([string]$Reason, [string]$Message)
        [pscustomobject]@{
            Result     = New-StageRunResult -Row $Row -Stage $Stage -State unavailable -Reason $Reason -StartedAt $start
            Diagnostic = [pscustomobject]@{ id = $Row.Id; reason = $Reason; message = (ConvertTo-ScanRedactedMessage -Text $Message) }
        }
    }

    $path = [System.IO.Path]::Combine($ModuleRoot, "$($Row.Id).ps1")
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return (& $replace 'not-implemented' 'The module script does not exist under the module root.') }

    # DeadlineUtc is the module's start plus options.timeoutMinutes (15 minutes when it has none, the rule that Get-ScanDeadline gives stage 4),
    # or the context's own deadline when that is earlier. The module gets a shallow copy of the context: DeadlineUtc and PriorResults are its
    # own, but the objects inside the copy are the caller's. A real-run copy has no plan marker.
    $deadline = Get-ScanDeadline -Start $start -Option $Row.Options
    $contextDeadline = ConvertTo-StageRunUtc -Value (Get-OrchestratorMember -InputObject $Context -Name 'DeadlineUtc')
    if ($null -ne $contextDeadline -and $contextDeadline -lt $deadline) { $deadline = $contextDeadline }
    $moduleContext = $Context.PSObject.Copy()
    Add-Member -InputObject $moduleContext -NotePropertyName 'DeadlineUtc' -NotePropertyValue $deadline -Force
    Add-Member -InputObject $moduleContext -NotePropertyName 'PriorResults' -NotePropertyValue ([object[]]@($PriorResult)) -Force
    $options = @{}
    if ($Row.Options -is [System.Collections.IDictionary]) { foreach ($name in $Row.Options.Keys) { $options[[string]$name] = $Row.Options[$name] } }

    try {
        foreach ($check in @(& $path -Context $moduleContext -Options $options -Preflight)) {
            $ok = Get-OrchestratorMember -InputObject $check -Name 'ok'
            if ($ok -is [bool] -and $ok) { continue }
            $checkId = Get-OrchestratorMember -InputObject $check -Name 'id'
            if ($ok -isnot [bool] -or $checkId -isnot [string] -or -not [regex]::IsMatch($checkId, $script:TokenPattern, $script:Invariant)) {
                return (& $replace 'engine-error' 'The preflight returned a row with no ok flag or no token id.')
            }
            return [pscustomobject]@{ Result = New-StageRunResult -Row $Row -Stage $Stage -State unavailable -Reason $checkId -StartedAt $start; Diagnostic = $null }
        }
    }
    catch {
        if ($_.Exception -is [ScanDeadlineExceeded]) { return (& $replace 'timeout' 'The module deadline passed during the preflight.') }
        return (& $replace 'engine-error' "The preflight threw: $($_.Exception.Message)")
    }

    try { $output = @(& $path -Context $moduleContext -Options $options) }
    catch {
        if ($_.Exception -is [ScanDeadlineExceeded]) { return (& $replace 'timeout' 'The module deadline passed.') }
        return (& $replace 'engine-error' "The module threw: $($_.Exception.Message)")
    }
    if ($output.Count -ne 1) { return (& $replace 'engine-error' "The module returned $($output.Count) objects; it must return one result.") }
    $resolved = Resolve-StageModuleOutput -Output $output[0] -Row $Row -Stage $Stage
    if ($null -ne $resolved.Problem) { return (& $replace 'engine-error' "The module result was refused: $($resolved.Problem).") }
    [pscustomobject]@{ Result = $resolved.Result; Diagnostic = $null }
}

function Get-StageGateOutcome {
    <#
    .SYNOPSIS
        Says whether a set of stage module results fails the stage.

    .DESCRIPTION
        The verdict of Get-ScanGateOutcome, for stage-module results; a scan result of schemaVersion 1.0 is read too. The
        outcome is failed when a module in gate mode has a high or critical finding, or a module in gate mode that is required has the coverage
        state partial, skipped or unavailable (a recommended module that is switched off is a skipped result, so it counts). A required module that
        is not-applicable never blocks, an advisory module never blocks in any state, and an empty list passes. The weight of a module is
        irrelevant: it only decides membership of the score. reasons holds one <code>:<module-id> entry for each way a module fails, ordered by
        module id (ordinal) whatever the order of -Result, with gate-finding before required-incomplete for a module that fails both ways.

        A result with no module id, no mode of gate or advisory, no boolean required, no known coverage state, or a finding with no known
        severity throws StageGateInputInvalid: nothing is passed by default. The message names the module only when its id is a token.

    .PARAMETER Result
        Stage module results. A null item is skipped.

    .EXAMPLE
        (Get-StageGateOutcome -Result $run.results).outcome
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Result)

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($item in @($Result)) {
        if ($null -eq $item) { continue }
        $module = Get-OrchestratorMember -InputObject $item -Name 'module'
        if ($null -eq $module) { $module = Get-OrchestratorMember -InputObject $item -Name 'engine' }
        $id = Get-OrchestratorMember -InputObject $module -Name 'id'
        $mode = Get-OrchestratorMember -InputObject $item -Name 'mode'
        $required = Get-OrchestratorMember -InputObject $item -Name 'required'
        $state = Get-OrchestratorMember -InputObject (Get-OrchestratorMember -InputObject $item -Name 'coverage') -Name 'state'
        if ($id -isnot [string] -or $id.Length -eq 0 -or $mode -isnot [string] -or -not $script:Modes.Contains($mode) -or $required -isnot [bool] -or $state -isnot [string] -or -not $script:States.Contains($state)) {
            throw (New-OrchestratorError -ErrorId 'StageGateInputInvalid' -Message 'A result has no module id, mode, required flag or coverage state that the stage-result contract names.')
        }
        $blocking = $false
        foreach ($finding in @(Get-OrchestratorItem -InputObject $item -Name 'findings')) {
            if ($null -eq $finding) { continue }
            $severity = Get-OrchestratorMember -InputObject $finding -Name 'severity'
            if ($severity -isnot [string] -or -not $script:KnownSeverities.Contains($severity)) {
                throw (New-OrchestratorError -ErrorId 'StageGateInputInvalid' -Message "The result of '$(Get-OrchestratorSafeId -Id $id)' has a finding with no severity or one that is unknown.")
            }
            if ($script:BlockingSeverities.Contains($severity)) { $blocking = $true }
        }
        $isGate = [string]::Equals($mode, 'gate', [System.StringComparison]::Ordinal)
        $rows.Add([pscustomobject]@{
                Id         = $id
                Finding    = ($isGate -and $blocking)
                Incomplete = ($isGate -and $required -and $script:IncompleteStates.Contains($state))
            })
    }
    $rows.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.Id, [string]$right.Id) })
    $reasons = [System.Collections.Generic.List[string]]::new()
    foreach ($row in $rows) {
        if ($row.Finding) { $reasons.Add("gate-finding:$($row.Id)") }
        if ($row.Incomplete) { $reasons.Add("required-incomplete:$($row.Id)") }
    }
    [pscustomobject][ordered]@{
        outcome = if ($reasons.Count -gt 0) { 'failed' } else { 'passed' }
        reasons = [string[]]$reasons.ToArray()
    }
}

function Invoke-StageModules {
    <#
    .SYNOPSIS
        Runs the enabled modules of a stage, one after the other, and returns their results, the coverage lists and the gate.

    .DESCRIPTION
        -Profile is the rows of Resolve-StageProfile ({id, stage, enabled, mode, required, options, source, reason, class, recommended, weight});
        a row that a caller builds by hand (a blueprint row) is read the same way. The script of a row is <ModuleRoot>/<id>.ps1, so -ModuleRoot is
        the folder of the stage, and -Context is the object that New-StageContext built. recommended and weight are read as Invoke-ScanEngines of
        The scan foundation reads them from a descriptor: a row that names neither is not recommended and has the weight 1; a row that names
        recommended must give a boolean (anything else is refused); a weight that is no finite number counts as 1. The weight decides what is in
        coverage.incomplete and never what blocks.

        Run order: the enabled modules in id order (ordinal), except that the modules of class ai-triage run last, themselves in id
        order; only they receive Context.PriorResults, the results of the modules that already ran (a module that was replaced counts; one that
        was skipped as disabled does not). Every other module receives an empty list. Each module gets a shallow copy of the context whose
        DeadlineUtc is its start plus Options.timeoutMinutes (15 minutes when it has none), or the deadline of the context when that is earlier. results, every id list of coverage and the reasons of the gate are in id order (ordinal) whatever the run order was.

        What a module can do wrong, and what the run says of it: a missing script is unavailable(not-implemented); a failed -Preflight is
        unavailable(<id of the first row that is not ok>) and the body never runs; a thrown ScanDeadlineExceeded is unavailable(timeout); any other
        exception, a preflight row that is no row, a wrong return value or a result that breaks the stage-result contract (or is of another stage or another id) is
        unavailable(engine-error), with a redacted message in diagnostics. A module that is not enabled and is recommended (the default of its
        descriptor for the CELL type is on, whoever switched it off: the manifest, a profile file or a blueprint) gets a skipped result for the
        reason disabled and does not run; one that is not enabled and not recommended gets no result. mode and required of a kept result are the
        row's, not the module's. For the stage scan a result of schemaVersion 1.0 (a legacy scan engine) is accepted and converted.

        It returns { results, coverage, gate, diagnostics }: results, one native stage-module result for each module that ran or was recommended
        but disabled; coverage, { recommended, incomplete, requiredIncomplete } as ids: recommended lists every row that is recommended, whether
        it ran or not; incomplete lists every row that has a result, is recommended or enabled and has a weight above 0, and whose state is
        neither complete nor not-applicable (D of the scan-scoring contract, counted as Invoke-ScanEngines counts it); requiredIncomplete holds the ids of the
        required-incomplete reasons of the gate, whatever the weight; gate, what Get-StageGateOutcome says of results; diagnostics,
        { id, reason, message } for each module that was replaced and for each artifact that could not be written, the message cleaned by
        ConvertTo-ScanRedactedMessage. Each result is also written to <ArtifactsDir>/stage-modules/<stage>/<id>.json when the context has an
        ArtifactsDir, and nothing is written anywhere else.

        A module's fault never leaves this function, but an argument that is wrong does (StageOrchestratorInvalid, naming the parameter and,
        for a row, its id): nothing runs and nothing is written then.

        Limits of a run. The modules run in this process, one at a time: there is no concurrency. The deadline is cooperative: nothing watches
        the clock and the time is not checked when a module returns, so a module that runs past its deadline becomes unavailable(timeout) only
        when it throws ScanDeadlineExceeded, which Invoke-ScanAzRest does when the deadline has passed before it sends a request; a module that
        never returns hangs the stage, and a result that comes back after the deadline is kept as it is. A module changes process-wide state
        (the working folder, $env: and $global: values) for the next module and for the caller; the objects inside the context copy are the
        caller's.

    .PARAMETER Stage
        One of protect, deploy, restore, integrity, scan, functional, score, respond. A row that names another stage is refused.

    .PARAMETER ModuleRoot
        The folder of the scripts of the stage. It need not exist: a script that is not there is unavailable(not-implemented).

    .PARAMETER Profile
        The rows of the stage. An empty list gives an empty run that passes.

    .PARAMETER Context
        The stage context of New-StageContext (a custom object).

    .EXAMPLE
        $run = Invoke-StageModules -Stage protect -ModuleRoot $moduleRoot -Profile $rows -Context $context
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name Invoke-StageModules is fixed by the stage-module specification and by the scripts that call it.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidAssignmentToAutomaticVariable', '', Justification = 'The parameter name Profile is fixed by the stage-module specification; the function never reads the automatic variable.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][ValidateSet('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond', IgnoreCase = $false)][string]$Stage,
        [Parameter(Mandatory)][string]$ModuleRoot,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Profile,
        [Parameter(Mandatory)][pscustomobject]$Context
    )

    # ValidateSet compares with the culture, so the stage is checked again, ordinally.
    Assert-ContextChoice -Parameter 'Stage' -Value $Stage -Allowed $script:Stages -ErrorId 'StageOrchestratorInvalid'
    if ([string]::IsNullOrWhiteSpace($ModuleRoot)) {
        throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'ModuleRoot' -Message '-ModuleRoot must be a folder path that is not empty.')
    }
    if ($Context.PSObject.BaseObject -isnot [System.Management.Automation.PSCustomObject]) {
        throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'Context' -Message '-Context must be the custom object that New-StageContext builds.')
    }
    try { $root = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($ModuleRoot) }
    catch { throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'ModuleRoot' -Message '-ModuleRoot is not a path that can be resolved to a full path.') }
    $artifactsDir = $null
    $configured = Get-OrchestratorMember -InputObject $Context -Name 'ArtifactsDir'
    if ($configured -is [string] -and $configured.Length -gt 0) {
        try { $artifactsDir = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($configured) }
        catch { throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'Context' -Message 'The ArtifactsDir of -Context is not a path that can be resolved to a full path.') }
    }

    $rows = [System.Collections.Generic.List[object]]::new()
    $index = 0
    foreach ($item in @($Profile)) {
        $rows.Add((ConvertTo-StageRunRow -Item $item -Index $index -Stage $Stage))
        $index++
    }
    $rows.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.Id, [string]$right.Id) })
    for ($position = 1; $position -lt $rows.Count; $position++) {
        if ([string]::Equals([string]$rows[$position].Id, [string]$rows[$position - 1].Id, [System.StringComparison]::Ordinal)) {
            throw (New-OrchestratorError -ErrorId 'StageOrchestratorInvalid' -ParamName 'Profile' -Message "-Profile has the module '$($rows[$position].Id)' twice.")
        }
    }

    # Run order: every module but ai-triage in id order, then the ai-triage modules in id order.
    $runOrder = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $rows) { if (-not [string]::Equals($row.Class, $script:AiTriageClass, [System.StringComparison]::Ordinal)) { $runOrder.Add($row) } }
    foreach ($row in $rows) { if ([string]::Equals($row.Class, $script:AiTriageClass, [System.StringComparison]::Ordinal)) { $runOrder.Add($row) } }

    $results = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $diagnostics = [System.Collections.Generic.List[object]]::new()
    $ran = [System.Collections.Generic.List[object]]::new()
    foreach ($row in $runOrder) {
        if (-not $row.Enabled) {
            if ($row.Recommended) {
                $results[$row.Id] = New-StageRunResult -Row $row -Stage $Stage -State skipped -Reason 'disabled' -StartedAt ([datetime]::UtcNow)
                $problem = Write-StageResultArtifact -ArtifactsDir $artifactsDir -Stage $Stage -Id $row.Id -Result $results[$row.Id]
                if ($null -ne $problem) { $diagnostics.Add($problem) }
            }
            continue
        }
        $prior = [object[]]@()
        if ([string]::Equals($row.Class, $script:AiTriageClass, [System.StringComparison]::Ordinal)) { $prior = $ran.ToArray() }
        $outcome = Invoke-StageModuleEntry -Row $row -Context $Context -ModuleRoot $root -Stage $Stage -PriorResult $prior
        $results[$row.Id] = $outcome.Result
        if ($null -ne $outcome.Diagnostic) { $diagnostics.Add($outcome.Diagnostic) }
        $ran.Add($outcome.Result)
        $problem = Write-StageResultArtifact -ArtifactsDir $artifactsDir -Stage $Stage -Id $row.Id -Result $outcome.Result
        if ($null -ne $problem) { $diagnostics.Add($problem) }
    }

    $ordered = [System.Collections.Generic.List[object]]::new()
    $recommended = [System.Collections.Generic.List[string]]::new()
    $incomplete = [System.Collections.Generic.List[string]]::new()
    foreach ($row in $rows) {
        if ($row.Recommended) { $recommended.Add($row.Id) }
        if (-not $results.ContainsKey($row.Id)) { continue }
        $result = $results[$row.Id]
        $ordered.Add($result)
        $state = [string]$result.coverage.state
        # D of the scan-scoring contract, as Invoke-ScanEngines of the scan foundation counts it: recommended or enabled, minus not-applicable, minus weight 0 (a weight of 0 or
        # less); a module that is complete is not incomplete. The weight decides this list and never the gate.
        if (($row.Recommended -or $row.Enabled) -and $row.Weight -gt 0 -and -not [string]::Equals($state, 'not-applicable', [System.StringComparison]::Ordinal) -and -not [string]::Equals($state, 'complete', [System.StringComparison]::Ordinal)) { $incomplete.Add($row.Id) }
    }
    $gate = Get-StageGateOutcome -Result $ordered.ToArray()
    $requiredIncomplete = [string[]]@($gate.reasons | Where-Object { $_.StartsWith('required-incomplete:', [System.StringComparison]::Ordinal) } | ForEach-Object { $_.Substring('required-incomplete:'.Length) })
    $diagnostics.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.id, [string]$right.id) })
    [pscustomobject][ordered]@{
        results     = $ordered.ToArray()
        coverage    = [pscustomobject][ordered]@{ recommended = $recommended.ToArray(); incomplete = $incomplete.ToArray(); requiredIncomplete = $requiredIncomplete }
        gate        = $gate
        diagnostics = $diagnostics.ToArray()
    }
}

Export-ModuleMember -Function Resolve-TwinContext, New-StageContext, Invoke-StageModules, Get-StageGateOutcome
