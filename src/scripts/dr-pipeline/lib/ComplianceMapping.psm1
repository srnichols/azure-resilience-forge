#Requires -Version 7.4

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'StageModule.Common.psm1')

if (-not ('ComplianceCatalogInvalid' -as [type])) {
    Add-Type -TypeDefinition @'
public sealed class ComplianceCatalogInvalid : System.Exception {
    public string Reason { get; private set; }
    public ComplianceCatalogInvalid(string reason, string message) : base(message) { Reason = reason; }
}
'@
}
if (-not ('ComplianceWordingRejected' -as [type])) {
    Add-Type -TypeDefinition @'
public sealed class ComplianceWordingRejected : System.Exception {
    public string Pattern { get; private set; }
    public ComplianceWordingRejected(string pattern, string message) : base(message) { Pattern = pattern; }
}
'@
}

$script:ComplianceMappingFileName = 'compliance-mapping.json'
$script:ComplianceArtifactPath = 'evidence/work/compliance-mapping.json'
$script:DefaultCatalogDirectory = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'manifests', 'catalog', 'compliance'))
$script:Utf8 = [System.Text.UTF8Encoding]::new($false)
$script:SourceKinds = [System.Collections.Generic.HashSet[string]]::new([string[]]@('defender', 'azure-policy', 'purview-portal-only', 'none'), [System.StringComparer]::Ordinal)
$script:ControlSelection = [System.Collections.Generic.HashSet[string]]::new([string[]]@('curated', 'keyword-candidate'), [System.StringComparer]::Ordinal)
$script:ReviewStatus = [System.Collections.Generic.HashSet[string]]::new([string[]]@('unreviewed', 'reviewed'), [System.StringComparer]::Ordinal)
$script:ForbiddenWording = @(
    [pscustomobject]@{ Name = 'compliant'; Expression = [regex]::new('\bcompliant\b', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) }
    [pscustomobject]@{ Name = 'certified'; Expression = [regex]::new('\bcertified\b', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) }
    [pscustomobject]@{ Name = 'achieves compliance'; Expression = [regex]::new('\bachieves\s+compliance\b', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) }
    [pscustomobject]@{ Name = 'meets the requirements'; Expression = [regex]::new('\bmeets\s+the\s+requirements\b', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) }
    [pscustomobject]@{ Name = 'satisfies'; Expression = [regex]::new('\bsatisfies\b', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) }
)

function Get-ComplianceMember {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in @($InputObject.Keys)) {
            if ([string]::Equals([string]$key, $Name, [System.StringComparison]::OrdinalIgnoreCase)) { return $InputObject[$key] }
        }
        return $null
    }
    $property = @($InputObject.PSObject.Properties | Where-Object { [string]::Equals($_.Name, $Name, [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
    if ($property.Count -eq 0) { return $null }
    $property[0].Value
}

function Get-ComplianceMemberName {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][object]$InputObject)

    if ($InputObject -is [System.Collections.IDictionary]) {
        return [string[]]@($InputObject.Keys | ForEach-Object { [string]$_ })
    }
    [string[]]@($InputObject.PSObject.Properties | ForEach-Object { $_.Name })
}

function ConvertFrom-ComplianceJsonElement {
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    switch ($Element.ValueKind) {
        ([System.Text.Json.JsonValueKind]::Object) {
            $map = [ordered]@{}
            foreach ($property in $Element.EnumerateObject()) {
                $map[$property.Name] = ConvertFrom-ComplianceJsonElement -Element $property.Value
            }
            return [pscustomobject]$map
        }
        ([System.Text.Json.JsonValueKind]::Array) {
            $items = [System.Collections.Generic.List[object]]::new()
            foreach ($item in $Element.EnumerateArray()) {
                $items.Add((ConvertFrom-ComplianceJsonElement -Element $item))
            }
            return (, [object[]]$items.ToArray())
        }
        ([System.Text.Json.JsonValueKind]::String) { return $Element.GetString() }
        ([System.Text.Json.JsonValueKind]::Number) {
            $integer = [long]0
            if ($Element.TryGetInt64([ref]$integer)) { return $integer }
            return $Element.GetDouble()
        }
        ([System.Text.Json.JsonValueKind]::True) { return $true }
        ([System.Text.Json.JsonValueKind]::False) { return $false }
        ([System.Text.Json.JsonValueKind]::Null) { return $null }
        default { throw [ComplianceCatalogInvalid]::new('json-value', 'The compliance JSON contains an unsupported value.') }
    }
}

function Read-ComplianceJson {
    [CmdletBinding()]
    [OutputType([object])]
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw [ComplianceCatalogInvalid]::new('catalog-missing', 'A compliance catalog file was not found.')
    }
    try {
        $text = [System.IO.File]::ReadAllText($Path, $script:Utf8)
        $options = [System.Text.Json.JsonDocumentOptions]::new()
        $options.CommentHandling = [System.Text.Json.JsonCommentHandling]::Disallow
        $options.AllowTrailingCommas = $false
        $document = [System.Text.Json.JsonDocument]::Parse($text, $options)
    }
    catch {
        throw [ComplianceCatalogInvalid]::new('catalog-json', 'A compliance catalog file is not valid UTF-8 JSON.')
    }
    try { ConvertFrom-ComplianceJsonElement -Element $document.RootElement }
    finally { $document.Dispose() }
}

function New-ComplianceCatalogError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Message
    )

    [System.Management.Automation.ErrorRecord]::new(
        [ComplianceCatalogInvalid]::new($Reason, $Message),
        'ComplianceCatalogInvalid',
        [System.Management.Automation.ErrorCategory]::InvalidData,
        $null)
}

function Assert-ComplianceText {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value,
        [Parameter(Mandatory)][string]$Member,
        [string]$Reason = 'catalog-member'
    )

    if ($Value -isnot [string] -or ([string]$Value).Length -eq 0) {
        throw (New-ComplianceCatalogError -Reason $Reason -Message "The compliance catalog member '$Member' must be non-empty text.")
    }
}

function Assert-ComplianceCatalogEntry {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Entry)

    $rootNames = @(Get-ComplianceMemberName -InputObject $Entry | Sort-Object)
    $expectedRoot = @('controls', 'evidenceCategories', 'framework', 'retentionHints', 'sources')
    if (($rootNames -join ',') -cne ($expectedRoot -join ',')) {
        throw (New-ComplianceCatalogError -Reason 'catalog-members' -Message 'A compliance catalog entry has an unexpected member set.')
    }

    $framework = Get-ComplianceMember -InputObject $Entry -Name 'framework'
    $frameworkId = Get-ComplianceMember -InputObject $framework -Name 'id'
    Assert-ComplianceText -Value $frameworkId -Member 'framework.id' -Reason 'framework-id'
    if ([string]$frameworkId -cnotmatch '^[a-z0-9][a-z0-9-]{0,63}$') {
        throw (New-ComplianceCatalogError -Reason 'framework-id' -Message 'A compliance framework id is malformed.')
    }
    Assert-ComplianceText -Value (Get-ComplianceMember -InputObject $framework -Name 'label') -Member 'framework.label'
    $aliases = @(Get-ComplianceMember -InputObject $framework -Name 'aliases')
    if ($aliases.Count -eq 0) {
        throw (New-ComplianceCatalogError -Reason 'framework-aliases' -Message 'A compliance framework has no alias.')
    }
    foreach ($alias in $aliases) { Assert-ComplianceText -Value $alias -Member 'framework.aliases' }

    $sources = @(Get-ComplianceMember -InputObject $Entry -Name 'sources')
    if ($sources.Count -eq 0) {
        throw (New-ComplianceCatalogError -Reason 'sources' -Message 'A compliance catalog entry has no source.')
    }
    foreach ($source in $sources) {
        $kind = [string](Get-ComplianceMember -InputObject $source -Name 'kind')
        if (-not $script:SourceKinds.Contains($kind)) {
            throw (New-ComplianceCatalogError -Reason 'source-kind' -Message 'A compliance source kind is unknown.')
        }
        foreach ($name in @('standardId', 'displayName', 'version', 'retrievedOn', 'url')) {
            Assert-ComplianceText -Value (Get-ComplianceMember -InputObject $source -Name $name) -Member ('sources.' + $name)
        }
        if ([string](Get-ComplianceMember -InputObject $source -Name 'standardId') -cmatch '[<>]') {
            throw (New-ComplianceCatalogError -Reason 'source-standard-id' -Message 'A compliance source standard id is a redaction placeholder, not an identifier.')
        }
        $date = [string](Get-ComplianceMember -InputObject $source -Name 'retrievedOn')
        if ($date -cnotmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}$') {
            throw (New-ComplianceCatalogError -Reason 'source-date' -Message 'A compliance source has a malformed retrieval date.')
        }
        $url = [string](Get-ComplianceMember -InputObject $source -Name 'url')
        if ($url -cnotmatch '^https://[^\s?]+$') {
            throw (New-ComplianceCatalogError -Reason 'source-url' -Message 'A compliance source URL is malformed.')
        }
    }

    $hasNone = @($sources | Where-Object { (Get-ComplianceMember -InputObject $_ -Name 'kind') -ceq 'none' }).Count -gt 0
    $controls = @(Get-ComplianceMember -InputObject $Entry -Name 'controls')
    if ($hasNone -and ($sources.Count -ne 1 -or $controls.Count -ne 0)) {
        throw (New-ComplianceCatalogError -Reason 'none-source' -Message 'A framework with no source must contain no controls or second source.')
    }
    $sourceKinds = @($sources | ForEach-Object { [string](Get-ComplianceMember -InputObject $_ -Name 'kind') })
    foreach ($control in $controls) {
        foreach ($name in @('id', 'source', 'title', 'selection', 'reviewStatus')) {
            Assert-ComplianceText -Value (Get-ComplianceMember -InputObject $control -Name $name) -Member ('controls.' + $name)
        }
        $controlSource = [string](Get-ComplianceMember -InputObject $control -Name 'source')
        if ($controlSource -cnotin $sourceKinds -or $controlSource -ceq 'none') {
            throw (New-ComplianceCatalogError -Reason 'control-source' -Message 'A compliance control names a source that the entry does not contain.')
        }
        $selection = [string](Get-ComplianceMember -InputObject $control -Name 'selection')
        if (-not $script:ControlSelection.Contains($selection)) {
            throw (New-ComplianceCatalogError -Reason 'control-selection' -Message 'A compliance control has an unknown selection.')
        }
        $reviewStatus = [string](Get-ComplianceMember -InputObject $control -Name 'reviewStatus')
        if (-not $script:ReviewStatus.Contains($reviewStatus)) {
            throw (New-ComplianceCatalogError -Reason 'control-review' -Message 'A compliance control has an unknown review status.')
        }
        $reviewedBy = Get-ComplianceMember -InputObject $control -Name 'reviewedBy'
        $reviewedOn = Get-ComplianceMember -InputObject $control -Name 'reviewedOn'
        if ($reviewStatus -ceq 'reviewed') {
            Assert-ComplianceText -Value $reviewedBy -Member 'controls.reviewedBy' -Reason 'control-review'
            Assert-ComplianceText -Value $reviewedOn -Member 'controls.reviewedOn' -Reason 'control-review'
            if ([string]$reviewedOn -cnotmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}$') {
                throw (New-ComplianceCatalogError -Reason 'control-review' -Message 'A reviewed compliance control has a malformed review date.')
            }
        }
        elseif ($null -ne $reviewedBy -or $null -ne $reviewedOn) {
            throw (New-ComplianceCatalogError -Reason 'control-review' -Message 'An unreviewed compliance control has reviewer metadata.')
        }
        foreach ($evidence in @(Get-ComplianceMember -InputObject $control -Name 'evidence')) {
            Assert-ComplianceText -Value (Get-ComplianceMember -InputObject $evidence -Name 'kind') -Member 'controls.evidence.kind'
            Assert-ComplianceText -Value (Get-ComplianceMember -InputObject $evidence -Name 'ref') -Member 'controls.evidence.ref'
        }
    }

    $categories = @(Get-ComplianceMember -InputObject $Entry -Name 'evidenceCategories')
    if ($categories.Count -eq 0) {
        throw (New-ComplianceCatalogError -Reason 'evidence-categories' -Message 'A compliance catalog entry has no evidence category.')
    }
    foreach ($category in $categories) {
        Assert-ComplianceText -Value $category -Member 'evidenceCategories'
    }

    foreach ($hint in @(Get-ComplianceMember -InputObject $Entry -Name 'retentionHints')) {
        $days = Get-ComplianceMember -InputObject $hint -Name 'days'
        if ($days -isnot [long] -and $days -isnot [int]) {
            throw (New-ComplianceCatalogError -Reason 'retention-hint' -Message 'A compliance retention hint has no whole-day count.')
        }
        if ([long]$days -lt 1 -or [long]$days -gt 146000) {
            throw (New-ComplianceCatalogError -Reason 'retention-hint' -Message 'A compliance retention hint is outside the allowed day range.')
        }
        Assert-ComplianceText -Value (Get-ComplianceMember -InputObject $hint -Name 'source') -Member 'retentionHints.source'
        if (-not $script:ReviewStatus.Contains([string](Get-ComplianceMember -InputObject $hint -Name 'reviewStatus'))) {
            throw (New-ComplianceCatalogError -Reason 'retention-hint' -Message 'A compliance retention hint has an unknown review status.')
        }
    }
}

function Read-ComplianceCatalog {
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][object]$Catalog)

    $entries = [System.Collections.Generic.List[object]]::new()
    if ($Catalog -is [string]) {
        if (Test-Path -LiteralPath $Catalog -PathType Container) {
            $paths = @(Get-ChildItem -LiteralPath $Catalog -File -Filter '*.json' | Sort-Object -Property FullName)
            if ($paths.Count -eq 0) {
                throw (New-ComplianceCatalogError -Reason 'catalog-empty' -Message 'The compliance catalog directory has no JSON entry.')
            }
            foreach ($path in $paths) {
                $entry = Read-ComplianceJson -Path $path.FullName
                Assert-ComplianceCatalogEntry -Entry $entry
                $entries.Add($entry)
            }
        }
        elseif (Test-Path -LiteralPath $Catalog -PathType Leaf) {
            $entry = Read-ComplianceJson -Path $Catalog
            Assert-ComplianceCatalogEntry -Entry $entry
            $entries.Add($entry)
        }
        else {
            throw (New-ComplianceCatalogError -Reason 'catalog-missing' -Message 'The compliance catalog path was not found.')
        }
    }
    else {
        foreach ($entry in @($Catalog)) {
            if ($null -eq $entry) { continue }
            Assert-ComplianceCatalogEntry -Entry $entry
            $entries.Add($entry)
        }
    }
    if ($entries.Count -eq 0) {
        throw (New-ComplianceCatalogError -Reason 'catalog-empty' -Message 'The compliance catalog is empty.')
    }
    [object[]]$entries.ToArray()
}

function ConvertTo-ComplianceAliasKey {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$Value)) { return '' }
    [regex]::Replace(([string]$Value).Trim().ToLowerInvariant(), '[^a-z0-9]+', '')
}

function Get-ComplianceFrameworkIndex {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object[]]$Entry)

    $index = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $idSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $Entry) {
        $framework = Get-ComplianceMember -InputObject $item -Name 'framework'
        $id = [string](Get-ComplianceMember -InputObject $framework -Name 'id')
        if (-not $idSet.Add($id)) {
            throw (New-ComplianceCatalogError -Reason 'framework-duplicate' -Message 'The compliance catalog repeats a framework id.')
        }
        $names = @($id) + @([string](Get-ComplianceMember -InputObject $framework -Name 'label')) + @(Get-ComplianceMember -InputObject $framework -Name 'aliases')
        foreach ($name in $names) {
            $key = ConvertTo-ComplianceAliasKey -Value $name
            if ($key.Length -eq 0) { continue }
            if ($index.ContainsKey($key) -and -not [object]::ReferenceEquals($index[$key], $item)) {
                throw (New-ComplianceCatalogError -Reason 'alias-duplicate' -Message 'The compliance catalog gives one alias to more than one framework.')
            }
            $index[$key] = $item
        }
    }
    $index
}

function Get-ComplianceFrameworksFromRun {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$Run)

    $manifest = Get-ComplianceMember -InputObject $Run -Name 'Manifest'
    if ($null -eq $manifest) { $manifest = $Run }
    $spec = Get-ComplianceMember -InputObject $manifest -Name 'spec'
    $evidence = Get-ComplianceMember -InputObject $spec -Name 'evidence'
    $compliance = Get-ComplianceMember -InputObject $spec -Name 'compliance'
    [string[]]@(
        @(Get-ComplianceMember -InputObject $evidence -Name 'frameworks')
        @(Get-ComplianceMember -InputObject $compliance -Name 'frameworks')
    ) | Where-Object { $_ -is [string] -and -not [string]::IsNullOrWhiteSpace($_) }
}

function ConvertTo-ComplianceMapping {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Entry)

    $framework = Get-ComplianceMember -InputObject $Entry -Name 'framework'
    $sources = @(Get-ComplianceMember -InputObject $Entry -Name 'sources')
    $mappedSources = [System.Collections.Generic.List[object]]::new()
    foreach ($source in $sources) {
        $mappedSources.Add([pscustomobject][ordered]@{
                kind        = [string](Get-ComplianceMember -InputObject $source -Name 'kind')
                standardId  = [string](Get-ComplianceMember -InputObject $source -Name 'standardId')
                displayName = [string](Get-ComplianceMember -InputObject $source -Name 'displayName')
                version     = [string](Get-ComplianceMember -InputObject $source -Name 'version')
                retrievedOn = [string](Get-ComplianceMember -InputObject $source -Name 'retrievedOn')
                url         = [string](Get-ComplianceMember -InputObject $source -Name 'url')
            })
    }

    $mappedControls = [System.Collections.Generic.List[object]]::new()
    foreach ($control in @(Get-ComplianceMember -InputObject $Entry -Name 'controls')) {
        $mappedEvidence = [System.Collections.Generic.List[object]]::new()
        foreach ($evidence in @(Get-ComplianceMember -InputObject $control -Name 'evidence')) {
            $mappedEvidence.Add([pscustomobject][ordered]@{
                    kind = [string](Get-ComplianceMember -InputObject $evidence -Name 'kind')
                    ref  = [string](Get-ComplianceMember -InputObject $evidence -Name 'ref')
                })
        }
        $mappedControls.Add([pscustomobject][ordered]@{
                id           = [string](Get-ComplianceMember -InputObject $control -Name 'id')
                source       = [string](Get-ComplianceMember -InputObject $control -Name 'source')
                title        = [string](Get-ComplianceMember -InputObject $control -Name 'title')
                evidence     = [object[]]$mappedEvidence.ToArray()
                reviewStatus = [string](Get-ComplianceMember -InputObject $control -Name 'reviewStatus')
            })
    }

    $hasMicrosoftSource = @($mappedSources | Where-Object { $_.kind -cne 'none' }).Count -gt 0
    $note = if ($hasMicrosoftSource) {
        $pieces = @('Source metadata is read from the Forge compliance catalog, which records the retrieval date of each source; review status is carried per control')
        if (@($mappedSources | Where-Object { $_.kind -ceq 'purview-portal-only' }).Count -gt 0) { $pieces += 'Purview assessments are portal-only and carry no control identifiers here' }
        if (@($mappedSources | Where-Object { $_.kind -ceq 'defender' }).Count -eq 0) { $pieces += 'no Defender regulatory standard is mapped for this framework' }
        ($pieces -join '; ') + '.'
    }
    else {
        'No Microsoft control identifiers; mapped to Forge evidence categories only'
    }

    [pscustomobject][ordered]@{
        id                 = [string](Get-ComplianceMember -InputObject $framework -Name 'id')
        label              = [string](Get-ComplianceMember -InputObject $framework -Name 'label')
        microsoftSource    = $hasMicrosoftSource
        sources            = [object[]]$mappedSources.ToArray()
        controls           = [object[]]$mappedControls.ToArray()
        evidenceCategories = [string[]]@(Get-ComplianceMember -InputObject $Entry -Name 'evidenceCategories')
        note               = $note
    }
}

function Get-ComplianceString {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject)

    if ($null -eq $InputObject) { return }
    if ($InputObject -is [string]) {
        $InputObject
        return
    }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($value in $InputObject.Values) { Get-ComplianceString -InputObject $value }
        return
    }
    if ($InputObject -is [System.Collections.IEnumerable] -and $InputObject -isnot [char[]]) {
        foreach ($value in $InputObject) { Get-ComplianceString -InputObject $value }
        return
    }
    foreach ($property in $InputObject.PSObject.Properties) { Get-ComplianceString -InputObject $property.Value }
}

function Test-ComplianceWording {
    [CmdletBinding(DefaultParameterSetName = 'Object')]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0, ParameterSetName = 'Object')][AllowNull()][object]$InputObject,
        [Parameter(Mandatory, Position = 0, ParameterSetName = 'Text')][AllowEmptyString()][string]$Text
    )

    $value = if ($PSCmdlet.ParameterSetName -ceq 'Text') { $Text } else { $InputObject }
    foreach ($textValue in @(Get-ComplianceString -InputObject $value)) {
        foreach ($forbidden in $script:ForbiddenWording) {
            if ($forbidden.Expression.IsMatch([string]$textValue)) {
                throw [ComplianceWordingRejected]::new($forbidden.Name, 'Compliance wording rejected: mapper output cannot make an affirmative framework claim.')
            }
        }
    }
    $true
}

function Get-ComplianceRetentionHint {
    <#
    .SYNOPSIS
        The largest reviewed retention hint among the frameworks that a run asks for, or nothing.

    .DESCRIPTION
        The names are resolved to catalog entries by id, label or alias exactly as Resolve-ComplianceMapping resolves them, so the hint covers the frameworks that the mapper mapped and no other; a name that the
        catalog does not know adds nothing. -Run reads the names from the manifest of a run or stage context (spec.evidence.frameworks and spec.compliance.frameworks), -Frameworks takes them directly. A hint is
        a reviewed entry of one framework file and the files ship none, so the answer is empty until someone adds a sourced and reviewed number. Without -Catalog the shipped catalog is read, and a missing
        shipped catalog gives no hint.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Run')]
    [OutputType([pscustomobject])]
    param(
        [object]$Catalog = $script:DefaultCatalogDirectory,
        [Parameter(Mandatory, ParameterSetName = 'Frameworks')][string[]]$Frameworks,
        [Parameter(Mandatory, ParameterSetName = 'Run')][object]$Run
    )

    if (-not $PSBoundParameters.ContainsKey('Catalog') -and -not (Test-Path -LiteralPath $script:DefaultCatalogDirectory -PathType Container)) { return $null }
    $entries = @(Read-ComplianceCatalog -Catalog $Catalog)
    $index = Get-ComplianceFrameworkIndex -Entry $entries
    $requested = if ($PSCmdlet.ParameterSetName -ceq 'Frameworks') { [string[]]@($Frameworks) } else { [string[]]@(Get-ComplianceFrameworksFromRun -Run $Run) }
    $selected = [System.Collections.Generic.HashSet[object]]::new([System.Collections.Generic.ReferenceEqualityComparer]::Instance)
    foreach ($name in $requested) {
        $key = ConvertTo-ComplianceAliasKey -Value $name
        if ($key.Length -gt 0 -and $index.ContainsKey($key)) { [void]$selected.Add($index[$key]) }
    }
    $best = $null
    foreach ($entry in $selected) {
        foreach ($hint in @(Get-ComplianceMember -InputObject $entry -Name 'retentionHints')) {
            if ((Get-ComplianceMember -InputObject $hint -Name 'reviewStatus') -cne 'reviewed') { continue }
            $candidate = [pscustomobject][ordered]@{
                days         = [long](Get-ComplianceMember -InputObject $hint -Name 'days')
                source       = [string](Get-ComplianceMember -InputObject $hint -Name 'source')
                reviewStatus = 'reviewed'
            }
            if ($null -eq $best -or $candidate.days -gt $best.days) { $best = $candidate }
        }
    }
    $best
}

function Resolve-ComplianceMapping {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string[]]$Frameworks,
        [Parameter(Mandatory)][object]$Catalog,
        [Parameter(Mandatory)][object]$Run
    )

    $entries = @(Read-ComplianceCatalog -Catalog $Catalog)
    $index = Get-ComplianceFrameworkIndex -Entry $entries
    $requested = if ($PSBoundParameters.ContainsKey('Frameworks')) { [string[]]@($Frameworks) } else { [string[]]@(Get-ComplianceFrameworksFromRun -Run $Run) }

    $unique = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($framework in $requested) {
        if ([string]::IsNullOrWhiteSpace($framework)) { continue }
        $key = ConvertTo-ComplianceAliasKey -Value $framework
        if ($key.Length -gt 0 -and $seen.Add($key)) { $unique.Add([string]$framework) }
    }

    $mappings = [System.Collections.Generic.List[object]]::new()
    $findings = [System.Collections.Generic.List[object]]::new()
    $unknown = 0
    $unknownIndex = 0
    foreach ($framework in $unique) {
        $key = ConvertTo-ComplianceAliasKey -Value $framework
        if (-not $index.ContainsKey($key)) {
            $unknown++
            $unknownIndex++
            $findings.Add([ordered]@{
                    id       = ('compliance-framework-unknown-{0:D3}' -f $unknownIndex)
                    severity = 'info'
                    category = 'compliance'
                    title    = 'A requested framework is not present in the local compliance catalog.'
                })
            continue
        }
        $mappings.Add((ConvertTo-ComplianceMapping -Entry $index[$key]))
    }

    $total = $unique.Count
    $inspected = $mappings.Count
    $fraction = if ($total -eq 0) { 0.0 } else { [double]$inspected / [double]$total }
    $coverage = [ordered]@{
        state  = if ($unknown -gt 0) { 'partial' } else { 'complete' }
        scope  = [pscustomobject][ordered]@{
            unit      = 'framework'
            total     = $total
            inspected = $inspected
            skipped   = $unknown
            timedOut  = 0
            failed    = 0
        }
        fraction = $fraction
    }
    if ($unknown -gt 0) { $coverage['reason'] = 'customer-config' }

    $resolution = [pscustomobject][ordered]@{
        mappings = [object[]]$mappings.ToArray()
        findings = [object[]]$findings.ToArray()
        coverage = [pscustomobject]$coverage
    }
    $null = Test-ComplianceWording -InputObject $resolution
    $resolution
}

function Get-ComplianceMapperPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [Parameter(Mandatory)][hashtable]$Options
    )

    $problem = $null
    if ($Options.Count -ne 0) { $problem = 'The module takes no option.' }
    $artifactsText = Get-ComplianceMember -InputObject $Context -Name 'ArtifactsDir'
    if ($null -eq $problem -and ($artifactsText -isnot [string] -or [string]::IsNullOrWhiteSpace([string]$artifactsText))) {
        $problem = 'The context has no artifacts folder.'
    }
    $manifest = Get-ComplianceMember -InputObject $Context -Name 'Manifest'
    if ($null -eq $problem -and $null -eq $manifest) { $problem = 'The context has no manifest.' }
    $frameworks = if ($null -eq $problem) { @(Get-ComplianceFrameworksFromRun -Run $Context) } else { @() }
    if ($null -eq $problem -and @($frameworks).Count -eq 0) { $problem = 'The manifest has no framework in either compliance framework list.' }
    if ($null -eq $problem -and -not (Test-Path -LiteralPath $script:DefaultCatalogDirectory -PathType Container)) {
        $problem = 'The local compliance catalog is unavailable.'
    }

    [pscustomobject][ordered]@{
        Problem      = $problem
        Frameworks   = [string[]]$frameworks
        ArtifactsDir = if ($null -ne $artifactsText) { [string]$artifactsText } else { $null }
    }
}

function Get-CompliancePreflight {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Plan)

    if ([string]::IsNullOrEmpty([string]$Plan.Problem)) {
        return [pscustomobject][ordered]@{
            id      = 'customer-config'
            ok      = $true
            kind    = 'customer-config'
            message = 'The manifest and local compliance catalog are ready.'
        }
    }
    [pscustomobject][ordered]@{
        id          = 'customer-config'
        ok          = $false
        kind        = 'customer-config'
        message     = [string]$Plan.Problem
        remediation = 'Set a framework list in the manifest, remove module options and make the local catalog available.'
    }
}

function Get-ComplianceMapperNow {
    [CmdletBinding()]
    [OutputType([datetime])]
    param()
    [datetime]::UtcNow
}

function New-ComplianceMapperResult {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][ValidateSet('complete', 'partial', 'unavailable', 'not-applicable')][string]$State,
        [string]$Reason,
        [object]$Scope,
        [double]$Fraction,
        [object[]]$Finding = @(),
        [string]$ArtifactPath
    )

    $completed = Get-ComplianceMapperNow
    if ($completed.ToUniversalTime() -lt $Started.ToUniversalTime()) { $completed = $Started }
    $arguments = @{
        Stage         = 'score'
        ModuleId      = 'compliance-mapper'
        ModuleClass   = 'evidence-exporter'
        Maturity      = 'ga'
        Source        = @()
        StartedAt     = $Started
        CompletedAt   = $completed
        CoverageState = $State
        Finding       = $Finding
    }
    if (-not [string]::IsNullOrEmpty($Reason)) { $arguments['Reason'] = $Reason }
    if ($null -ne $Scope) { $arguments['Scope'] = $Scope }
    if ($PSBoundParameters.ContainsKey('Fraction')) { $arguments['Fraction'] = $Fraction }
    if (-not [string]::IsNullOrEmpty($ArtifactPath)) { $arguments['ArtifactPath'] = $ArtifactPath }
    New-StageModuleResult @arguments
}

function ConvertTo-ComplianceMappingJson {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowEmptyCollection()][object[]]$Mapping = @())

    $items = [object[]]@($Mapping)
    if ($items.Count -eq 0) { return '[]' }
    '[' + (($items | ForEach-Object { ConvertTo-Json -InputObject $_ -Depth 20 -Compress }) -join ',') + ']'
}

function Invoke-ComplianceMapper {
    [CmdletBinding(SupportsShouldProcess, PositionalBinding = $false)]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Options = @{},
        [switch]$Preflight
    )

    $plan = Get-ComplianceMapperPlan -Context $Context -Options $Options
    if ($Preflight) { return (Get-CompliancePreflight -Plan $plan) }
    $started = Get-ComplianceMapperNow
    if (-not [string]::IsNullOrEmpty([string]$plan.Problem)) {
        return (New-ComplianceMapperResult -Started $started -State unavailable -Reason customer-config)
    }
    if (-not $PSCmdlet.ShouldProcess($script:ComplianceArtifactPath, 'Write compliance mapping hand-off')) {
        return (New-ComplianceMapperResult -Started $started -State not-applicable -Reason whatif)
    }

    try {
        $resolution = Resolve-ComplianceMapping -Frameworks $plan.Frameworks -Catalog $script:DefaultCatalogDirectory -Run $Context
    }
    catch {
        $finding = @{
            id       = 'compliance-mapper-refused'
            severity = 'info'
            category = 'compliance'
            title    = 'The local compliance catalog was refused before a mapping hand-off was written.'
        }
        return (New-ComplianceMapperResult -Started $started -State unavailable -Reason engine-error -Finding @($finding))
    }

    $workDirectory = Join-Path (Join-Path $plan.ArtifactsDir 'evidence') 'work'
    $mappingPath = Join-Path $workDirectory $script:ComplianceMappingFileName
    try {
        [void][System.IO.Directory]::CreateDirectory($workDirectory)
        $json = ConvertTo-ComplianceMappingJson -Mapping ([object[]]$resolution.mappings)
        [System.IO.File]::WriteAllBytes($mappingPath, $script:Utf8.GetBytes($json))
    }
    catch {
        $finding = @{
            id       = 'compliance-mapper-write-failed'
            severity = 'info'
            category = 'compliance'
            title    = 'The compliance mapping hand-off could not be written.'
        }
        return (New-ComplianceMapperResult -Started $started -State unavailable -Reason engine-error -Finding @($finding))
    }

    $state = [string]$resolution.coverage.state
    $scope = $resolution.coverage.scope
    $arguments = @{
        Started      = $started
        State        = $state
        Scope        = $scope
        Fraction     = [double]$resolution.coverage.fraction
        Finding      = [object[]]$resolution.findings
        ArtifactPath = $script:ComplianceArtifactPath
    }
    if ($state -cne 'complete') { $arguments['Reason'] = [string]$resolution.coverage.reason }
    New-ComplianceMapperResult @arguments
}

Export-ModuleMember -Function Resolve-ComplianceMapping, Get-ComplianceRetentionHint, Test-ComplianceWording, Invoke-ComplianceMapper
