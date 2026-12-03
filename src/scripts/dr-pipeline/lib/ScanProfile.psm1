#Requires -Version 7.4

<#
.SYNOPSIS
    The scan catalog and the scan profile resolver of the Scan station.

.DESCRIPTION
    The catalog is one JSON descriptor per scan module in src/manifests/catalog/scan-engines. Each descriptor is
    validated against src/manifests/schema/scan-engine-descriptor.schema.json when it is loaded, and its id must equal
    its file name. defaults.byCellType in a descriptor is the only place the CELL-type defaults live.

    A scan profile is a JSON file that maps module ids to entries, the shape of spec.modules in a manifest:

        { "defender-storage-scan": { "enabled": true, "options": { "maxScanGb": 100 } },
          "defender-ti": { "enabled": false },
          "partner-scan": { "enabled": true, "partner": "example" } }

    Resolve-ScanProfile merges the defaults of a CELL type with the entries of such a file and returns one entry for
    each catalog module. An entry is a scan entry when its key is in the catalog or it carries mode, required or options.
    A scan entry with an unknown key is refused. Any other key passes through untouched, with a warning when it is within
    two edits of a scan id (a probable typo). The rules and messages repeat the scan-profile contract and are repeated by the control plane from the expectations this resolver writes.

    This module is deterministic, reads only the files it is given, makes no network call and needs no YAML reader.
    Ids and keys are compared with ordinal operations only.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force: the orchestrator and ScanEngine.Common load the same JSON module, and a second load would replace the one they hold.
Import-Module (Join-Path $PSScriptRoot 'ScanJson.psm1')

$script:CellTypes = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
$script:CellTypeSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$script:CellTypes, [System.StringComparer]::Ordinal)
# The groups in the order of the catalogue (core security first); their names do not sort in that order.
$script:GroupOrder = @('core-security', 'data-governance', 'environment-assurance', 'advanced-security')
$script:EntryKeys = [System.Collections.Generic.HashSet[string]]::new([string[]]@('enabled', 'mode', 'required', 'options'), [System.StringComparer]::Ordinal)
$script:Modes = [System.Collections.Generic.HashSet[string]]::new([string[]]@('gate', 'advisory'), [System.StringComparer]::Ordinal)
# a module of these classes is advisory only, never a gate and never required.
$script:AdvisoryOnlyClasses = [System.Collections.Generic.HashSet[string]]::new([string[]]@('classification', 'ai-triage'), [System.StringComparer]::Ordinal)
$script:DefaultCatalogPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'manifests', 'catalog', 'scan-engines'))
$script:DescriptorSchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'manifests', 'schema', 'scan-engine-descriptor.schema.json'))
$script:MaxProfileLength = 262144
$script:MaxMessageTextLength = 64
$script:Utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)
$script:ValidatedDescriptors = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
$script:CheckedSchemas = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

function New-ScanErrorRecord {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$ErrorId,
        [Parameter(Mandatory)][string[]]$Message
    )

    $exception = [System.InvalidOperationException]::new(($Message -join '; '))
    [System.Management.Automation.ErrorRecord]::new($exception, $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidData, $Message)
}

function New-ScanOrdinalMap {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
}

function Get-ScanSortedName {
    [CmdletBinding()]
    param([AllowEmptyCollection()][string[]]$Name = @())

    $copy = [string[]]@($Name)
    [System.Array]::Sort($copy, [System.StringComparer]::Ordinal)
    $copy
}

function ConvertTo-ScanSafeText {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $clean = [System.Text.RegularExpressions.Regex]::Replace($Text, '[\p{C}\p{Zl}\p{Zp}]', '?')
    if ($clean.Length -gt $script:MaxMessageTextLength) {
        $clean = $clean.Substring(0, $script:MaxMessageTextLength) + '...'
    }
    $clean
}

function Get-ScanTextHash {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Text)

    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Text)))
}

function ConvertTo-ScanRuleText {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Message,
        [switch]$StripPath
    )

    $text = [System.Text.RegularExpressions.Regex]::Replace($Message, '^The JSON is not valid with the schema: ', '')
    if ($StripPath) {
        $text = [System.Text.RegularExpressions.Regex]::Replace($text, ' at ''[^'']*''$', '')
    }
    $text
}

function Get-ScanEditDistance {
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Left,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Right
    )

    if ([string]::Equals($Left, $Right, [System.StringComparison]::Ordinal)) { return 0 }
    if ($Left.Length -eq 0) { return $Right.Length }
    if ($Right.Length -eq 0) { return $Left.Length }

    $previous = [int[]]::new($Right.Length + 1)
    $current = [int[]]::new($Right.Length + 1)
    for ($column = 0; $column -le $Right.Length; $column++) { $previous[$column] = $column }
    for ($row = 1; $row -le $Left.Length; $row++) {
        $current[0] = $row
        for ($column = 1; $column -le $Right.Length; $column++) {
            $cost = if ([int]$Left[$row - 1] -eq [int]$Right[$column - 1]) { 0 } else { 1 }
            $current[$column] = [System.Math]::Min([System.Math]::Min($current[$column - 1] + 1, $previous[$column] + 1), $previous[$column - 1] + $cost)
        }
        $swap = $previous
        $previous = $current
        $current = $swap
    }
    $previous[$Right.Length]
}

function Get-ScanTypoHint {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string[]]$KnownId
    )

    $best = $null
    $bestDistance = 3
    foreach ($candidate in $KnownId) {
        if ([System.Math]::Abs($candidate.Length - $Name.Length) -gt 2) { continue }
        $distance = Get-ScanEditDistance -Left $Name -Right $candidate
        if ($distance -lt $bestDistance) {
            $best = $candidate
            $bestDistance = $distance
        }
    }
    $best
}

function Get-ScanDescriptorSchemaText {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not (Test-Path -LiteralPath $script:DescriptorSchemaPath -PathType Leaf)) {
        throw (New-ScanErrorRecord -ErrorId 'ScanCatalogInvalid' -Message 'The scan descriptor schema scan-engine-descriptor.schema.json was not found')
    }
    $text = [System.IO.File]::ReadAllText($script:DescriptorSchemaPath, $script:Utf8Strict)
    $hash = Get-ScanTextHash -Text $text
    if (-not $script:CheckedSchemas.Contains($hash)) {
        # Test-Json answers true for every input when the schema text cannot be parsed, so prove the schema is JSON and refuses an empty object first.
        $parsable = $true
        try {
            $null = ConvertFrom-Json -InputObject $text
        }
        catch {
            $parsable = $false
        }
        if (-not $parsable) {
            throw (New-ScanErrorRecord -ErrorId 'ScanCatalogInvalid' -Message 'The scan descriptor schema is not valid JSON')
        }
        if (Test-Json -Json '{}' -Schema $text -ErrorAction SilentlyContinue) {
            throw (New-ScanErrorRecord -ErrorId 'ScanCatalogInvalid' -Message 'The scan descriptor schema accepts an empty object, so it cannot be trusted')
        }
        $null = $script:CheckedSchemas.Add($hash)
    }
    $text
}

function Get-ScanDescriptorProblem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$SchemaText
    )

    # Only a pass is remembered, keyed by the content of schema and descriptor, so a changed file is always checked again.
    $cacheKey = Get-ScanTextHash -Text ($SchemaText + "`n" + $Text)
    if ($script:ValidatedDescriptors.Contains($cacheKey)) { return }

    $schemaErrors = @()
    $isValid = Test-Json -Json $Text -Schema $SchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaErrors
    if ($isValid) {
        $null = $script:ValidatedDescriptors.Add($cacheKey)
        return
    }
    $messages = @($schemaErrors | ForEach-Object { ConvertTo-ScanRuleText -Message $_.Exception.Message })
    if ($messages.Count -eq 0) { 'does not match the descriptor schema' } else { $messages }
}

function ConvertFrom-ScanJsonElement {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][System.Text.Json.JsonElement]$Element,
        [Parameter(Mandatory)][string]$Label
    )

    switch ($Element.ValueKind.ToString()) {
        'Object' {
            $map = New-ScanOrdinalMap
            foreach ($property in $Element.EnumerateObject()) {
                if ($map.Contains($property.Name)) {
                    throw (New-ScanErrorRecord -ErrorId 'ScanProfileInvalid' -Message ("Scan profile '{0}' has the key '{1}' more than once" -f $Label, (ConvertTo-ScanSafeText -Text $property.Name)))
                }
                $map.Add($property.Name, (ConvertFrom-ScanJsonElement -Element $property.Value -Label $Label))
            }
            return $map
        }
        'Array' {
            $items = [System.Collections.Generic.List[object]]::new()
            foreach ($item in $Element.EnumerateArray()) {
                $items.Add((ConvertFrom-ScanJsonElement -Element $item -Label $Label))
            }
            return , $items.ToArray()
        }
        'String' { return $Element.GetString() }
        'Number' {
            $whole = 0L
            if ($Element.TryGetInt64([ref]$whole)) { return $whole }
            return $Element.GetDouble()
        }
        'True' { return $true }
        'False' { return $false }
        default { return $null }
    }
}

function Read-ScanProfileFile {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Path)

    $full = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)
    $leaf = [System.IO.Path]::GetFileName($full)
    $safeLeaf = ConvertTo-ScanSafeText -Text $leaf
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        throw (New-ScanErrorRecord -ErrorId 'ScanProfileInvalid' -Message "Scan profile file not found: $safeLeaf")
    }
    try {
        $text = [System.IO.File]::ReadAllText($full, $script:Utf8Strict)
    }
    catch {
        throw (New-ScanErrorRecord -ErrorId 'ScanProfileInvalid' -Message "Scan profile '$safeLeaf' cannot be read as UTF-8 text")
    }
    if ($text.Length -gt $script:MaxProfileLength) {
        throw (New-ScanErrorRecord -ErrorId 'ScanProfileInvalid' -Message "Scan profile '$safeLeaf' is longer than 262,144 characters")
    }

    $parseOptions = [System.Text.Json.JsonDocumentOptions]::new()
    $parseOptions.MaxDepth = 64
    $parseOptions.CommentHandling = [System.Text.Json.JsonCommentHandling]::Disallow
    $parseOptions.AllowTrailingCommas = $false
    try {
        $document = [System.Text.Json.JsonDocument]::Parse($text, $parseOptions)
    }
    catch {
        $reason = if ($null -ne $_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
        throw (New-ScanErrorRecord -ErrorId 'ScanProfileInvalid' -Message ("Scan profile '{0}' is not valid JSON: {1}" -f $safeLeaf, $reason))
    }
    try {
        if ($document.RootElement.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) {
            throw (New-ScanErrorRecord -ErrorId 'ScanProfileInvalid' -Message "Scan profile '$safeLeaf' must be a JSON object that maps module ids to entries")
        }
        ConvertFrom-ScanJsonElement -Element $document.RootElement -Label $safeLeaf
    }
    finally {
        $document.Dispose()
    }
}

function ConvertTo-ScanPlainValue {
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    if ($Value -is [pscustomobject]) {
        $map = New-ScanOrdinalMap
        foreach ($name in Get-ScanSortedName -Name @($Value.PSObject.Properties.Name)) {
            $map.Add($name, (ConvertTo-ScanPlainValue -Value $Value.$name))
        }
        return $map
    }
    if ($Value -is [System.Collections.IList]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) { $items.Add((ConvertTo-ScanPlainValue -Value $item)) }
        return , $items.ToArray()
    }
    $Value
}

function ConvertTo-ScanOptionMap {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([AllowNull()][object]$Source)

    $map = New-ScanOrdinalMap
    if ($null -ne $Source) {
        foreach ($name in Get-ScanSortedName -Name @($Source.PSObject.Properties.Name)) {
            $map.Add($name, (ConvertTo-ScanPlainValue -Value $Source.$name))
        }
    }
    $map
}

function Test-ScanEntryShape {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [System.Collections.IDictionary]) { return $false }
    foreach ($key in @('mode', 'required', 'options')) {
        if ($Value.Contains($key)) { return $true }
    }
    $false
}

function Get-ScanOptionRuleViolation {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][object]$Schema,
        [AllowNull()][object]$Value
    )

    $schemaText = ConvertTo-ScanJson -InputObject $Schema -Depth 20 -Compress
    $valueText = ConvertTo-ScanJson -InputObject $Value -Depth 20 -Compress
    $schemaErrors = @()
    $isValid = Test-Json -Json $valueText -Schema $schemaText -ErrorAction SilentlyContinue -ErrorVariable schemaErrors
    if ($isValid) { return $null }
    $rules = @($schemaErrors | ForEach-Object { ConvertTo-ScanRuleText -Message $_.Exception.Message -StripPath })
    if ($rules.Count -eq 0) { return 'does not match the option schema' }
    $rules -join ', '
}

function Merge-ScanOption {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param(
        [Parameter(Mandatory)][object]$Descriptor,
        [Parameter(Mandatory)][System.Collections.Specialized.OrderedDictionary]$Option,
        [AllowNull()][object]$Override,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    $id = [string]$Descriptor.id
    $schema = $Descriptor.options.schema
    $propertyNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    if ($null -ne $schema.PSObject.Properties['properties']) {
        foreach ($propertyName in $schema.properties.PSObject.Properties.Name) { $null = $propertyNames.Add($propertyName) }
    }
    $additional = $schema.PSObject.Properties['additionalProperties']
    $closed = ($null -ne $additional) -and ($additional.Value -is [bool]) -and (-not $additional.Value)

    if ($null -ne $Override) {
        foreach ($name in Get-ScanSortedName -Name @($Override.Keys)) {
            $value = $Override[$name]
            $safeName = ConvertTo-ScanSafeText -Text $name
            if ($propertyNames.Contains($name)) {
                $rule = Get-ScanOptionRuleViolation -Schema $schema.properties.$name -Value $value
                if ($null -ne $rule) {
                    $Problem.Add("Module '$id': option '$safeName' is invalid: $rule")
                }
                else {
                    $Option[$name] = $value
                }
            }
            elseif ($closed) {
                $Problem.Add("Module '$id': unknown option '$safeName'")
            }
            else {
                $Option[$name] = $value
            }
        }
    }

    $required = $schema.PSObject.Properties['required']
    if ($null -ne $required) {
        foreach ($name in Get-ScanSortedName -Name @($required.Value | ForEach-Object { [string]$_ })) {
            if (-not $Option.Contains($name)) {
                $Problem.Add("Module '$id': option '$(ConvertTo-ScanSafeText -Text $name)' is required")
            }
        }
    }

    $sorted = New-ScanOrdinalMap
    foreach ($name in Get-ScanSortedName -Name @($Option.Keys)) { $sorted.Add($name, $Option[$name]) }
    $sorted
}

function Get-ScanDefaultEntry {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Descriptor,
        [Parameter(Mandatory)][string]$CellType
    )

    $default = $Descriptor.defaults.byCellType.$CellType
    [pscustomobject]@{
        id         = [string]$Descriptor.id
        enabled    = [bool]$default.enabled
        mode       = [string]$default.mode
        required   = [bool]$default.required
        options    = ConvertTo-ScanOptionMap -Source $Descriptor.options.defaults
        source     = 'default'
        descriptor = $Descriptor
    }
}

function Resolve-ScanModuleOverride {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Descriptor,
        [Parameter(Mandatory)][string]$CellType,
        [AllowNull()][object]$Override,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    $id = [string]$Descriptor.id
    if ($Override -isnot [System.Collections.IDictionary]) {
        $Problem.Add("Module '$id': entry must be an object")
        return $null
    }

    # Shape first: a bad shape is reported on its own and the rules are not applied to it.
    $before = $Problem.Count
    foreach ($name in Get-ScanSortedName -Name @($Override.Keys)) {
        if (-not $script:EntryKeys.Contains($name)) {
            $Problem.Add("Module '$id': unknown key '$(ConvertTo-ScanSafeText -Text $name)'")
        }
    }
    if (-not $Override.Contains('enabled') -or $Override['enabled'] -isnot [bool]) {
        $Problem.Add("Module '$id': enabled must be true or false")
    }
    if ($Override.Contains('mode')) {
        $overrideMode = $Override['mode']
        if ($overrideMode -isnot [string] -or -not $script:Modes.Contains($overrideMode)) {
            $Problem.Add("Module '$id': mode must be 'gate' or 'advisory'")
        }
    }
    if ($Override.Contains('required') -and $Override['required'] -isnot [bool]) {
        $Problem.Add("Module '$id': required must be true or false")
    }
    if ($Override.Contains('options') -and $Override['options'] -isnot [System.Collections.IDictionary]) {
        $Problem.Add("Module '$id': options must be an object")
    }
    if ($Problem.Count -gt $before) { return $null }

    $default = $Descriptor.defaults.byCellType.$CellType
    $enabled = [bool]$Override['enabled']
    $mode = [string]$default.mode
    $isRequired = [bool]$default.required
    $options = ConvertTo-ScanOptionMap -Source $Descriptor.options.defaults

    # enabled:false ignores the rest of the entry, so the default mode and required flag stay: a module that is off but
    # required by default is still visible to the gate as one that was recommended and is not covered.
    if ($enabled) {
        if ($Override.Contains('mode')) { $mode = [string]$Override['mode'] }
        if ($Override.Contains('required')) { $isRequired = [bool]$Override['required'] }
        # what the entry asks for is refused for a class that is advisory only, and then the generic rule below has nothing to add.
        $class = [string]$Descriptor.class
        $refused = $false
        if ($script:AdvisoryOnlyClasses.Contains($class)) {
            if ($Override.Contains('mode') -and [string]::Equals($mode, 'gate', [System.StringComparison]::Ordinal)) {
                $Problem.Add("Module '$id': class $class is advisory only: mode 'gate' is not allowed")
                $refused = $true
            }
            if ($Override.Contains('required') -and $isRequired) {
                $Problem.Add("Module '$id': class $class is advisory only: required:true is not allowed")
                $refused = $true
            }
        }
        if (-not $refused -and $isRequired -and -not [string]::Equals($mode, 'gate', [System.StringComparison]::Ordinal)) {
            $Problem.Add("Module '$id': required:true needs mode 'gate'")
        }
        $optionOverride = if ($Override.Contains('options')) { $Override['options'] } else { $null }
        $options = Merge-ScanOption -Descriptor $Descriptor -Option $options -Override $optionOverride -Problem $Problem
    }
    if ($Problem.Count -gt $before) { return $null }

    [pscustomobject]@{
        id         = $id
        enabled    = $enabled
        mode       = $mode
        required   = $isRequired
        options    = $options
        source     = 'override'
        descriptor = $Descriptor
    }
}

function Get-ScanCellDefaultText {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][object]$Default)

    if (-not $Default.enabled) { return 'Off' }
    $text = if ([string]::Equals([string]$Default.mode, 'gate', [System.StringComparison]::Ordinal)) { 'On, gate' } else { 'On, advisory' }
    if ($Default.required) { $text += ', required' }
    $text
}

function Get-ScanCatalog {
    <#
    .SYNOPSIS
        Loads the scan engine descriptors of a catalog folder, validated and in ordinal id order.

    .DESCRIPTION
        Reads every *.json file in the folder, validates it against scan-engine-descriptor.schema.json and
        requires its id to equal its file name. Every problem of every file is reported in one ScanCatalogInvalid error
        whose TargetObject lists the messages. Callers that need an array wrap the call in @().

    .PARAMETER Path
        The catalog folder. Defaults to src/manifests/catalog/scan-engines.

    .OUTPUTS
        One descriptor object for each file, ordered by id.

    .EXAMPLE
        @(Get-ScanCatalog) | ForEach-Object { $_.id }
    #>
    [CmdletBinding()]
    param([ValidateNotNullOrEmpty()][string]$Path = $script:DefaultCatalogPath)

    $full = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path)
    $folder = [System.IO.Path]::GetFileName($full.TrimEnd([char[]]@('\', '/')))
    if (-not (Test-Path -LiteralPath $full -PathType Container)) {
        throw (New-ScanErrorRecord -ErrorId 'ScanCatalogInvalid' -Message "Scan catalog folder not found: $(ConvertTo-ScanSafeText -Text $folder)")
    }
    $schemaText = Get-ScanDescriptorSchemaText

    $files = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
    foreach ($file in Get-ChildItem -LiteralPath $full -Filter '*.json' -File) {
        if ([string]::Equals($file.Extension, '.json', [System.StringComparison]::OrdinalIgnoreCase)) { $files.Add($file) }
    }
    if ($files.Count -eq 0) {
        throw (New-ScanErrorRecord -ErrorId 'ScanCatalogInvalid' -Message "Scan catalog folder has no descriptors: $(ConvertTo-ScanSafeText -Text $folder)")
    }
    $files.Sort([System.Comparison[System.IO.FileInfo]] { param($left, $right) [string]::CompareOrdinal($left.Name, $right.Name) })

    $descriptors = [System.Collections.Generic.List[object]]::new()
    $problems = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $files) {
        $name = ConvertTo-ScanSafeText -Text $file.Name
        try {
            $text = [System.IO.File]::ReadAllText($file.FullName, $script:Utf8Strict)
        }
        catch {
            $problems.Add("Descriptor '$name' cannot be read as UTF-8 text")
            continue
        }
        $fileProblems = @(Get-ScanDescriptorProblem -Text $text -SchemaText $schemaText)
        if ($fileProblems.Count -gt 0) {
            $problems.Add(("Descriptor '{0}' is invalid: {1}" -f $name, ($fileProblems -join ', ')))
            continue
        }
        $descriptor = ConvertFrom-Json -InputObject $text -Depth 50
        if (-not [string]::Equals([string]$descriptor.id, [System.IO.Path]::GetFileNameWithoutExtension($file.Name), [System.StringComparison]::Ordinal)) {
            $problems.Add(("Descriptor '{0}' has the id '{1}', which must equal its file name" -f $name, (ConvertTo-ScanSafeText -Text ([string]$descriptor.id))))
            continue
        }
        $descriptors.Add($descriptor)
    }
    if ($problems.Count -gt 0) {
        throw (New-ScanErrorRecord -ErrorId 'ScanCatalogInvalid' -Message $problems.ToArray())
    }

    $descriptors.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.id, [string]$right.id) })
    $descriptors.ToArray()
}

function Resolve-ScanProfile {
    <#
    .SYNOPSIS
        Resolves the scan profile of a CELL type: the catalog defaults plus the overrides of an optional JSON file.

    .DESCRIPTION
        Returns an object with these members:
          cellType     the CELL type that was resolved
          source       'defaults', or the file name of the profile
          entries      one object for each catalog module, ordered by id: id, enabled, mode, required, options,
                       source ('default' or 'override') and descriptor
          passthrough  every key of the file that is not a scan entry, with its value, ordered by key
          warnings     a hint for each pass-through key within two edits of a scan id

        An entry the file does not mention keeps the default of its descriptor for the CELL type. For an entry the file
        mentions, enabled is required; mode, required and options override the defaults, and the merged entry is judged:
        required:true needs mode 'gate'. A classification or ai-triage module is advisory only: mode 'gate' and required:true
        are refused for it, whatever the CELL type. enabled:false ignores the rest of the entry. A scan entry
        with an unknown key, an unknown option or an invalid option value is refused. Every problem is reported in one
        ScanProfileInvalid error whose TargetObject lists the messages in key order.

    .PARAMETER CellType
        validation-twin, recovery-twin-ephemeral, recovery-twin-persistent, forensic or analytics.

    .PARAMETER ProfilePath
        A JSON file that maps module ids to entries. Omit it to resolve the defaults alone.

    .PARAMETER CatalogPath
        The catalog folder. Defaults to src/manifests/catalog/scan-engines.

    .EXAMPLE
        Resolve-ScanProfile -CellType recovery-twin-ephemeral -ProfilePath ./drill-profile.json
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics', IgnoreCase = $false)]
        [string]$CellType,

        [ValidateNotNullOrEmpty()]
        [string]$ProfilePath,

        [ValidateNotNullOrEmpty()]
        [string]$CatalogPath = $script:DefaultCatalogPath
    )

    # ValidateSet compares with the culture, so a name with an ignorable character (a soft hyphen) can pass it: check again, ordinally.
    if (-not $script:CellTypeSet.Contains($CellType)) {
        throw (New-ScanErrorRecord -ErrorId 'ScanCellTypeInvalid' -Message ("Unknown CELL type '{0}'. Valid values: {1}" -f (ConvertTo-ScanSafeText -Text $CellType), ($script:CellTypes -join ', ')))
    }

    $catalog = @(Get-ScanCatalog -Path $CatalogPath)
    $knownIds = [string[]]@($catalog | ForEach-Object { [string]$_.id })
    $knownList = $knownIds -join ', '
    $byId = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($descriptor in $catalog) { $byId.Add([string]$descriptor.id, $descriptor) }

    $source = 'defaults'
    $profileMap = New-ScanOrdinalMap
    if ($PSBoundParameters.ContainsKey('ProfilePath')) {
        $profileMap = Read-ScanProfileFile -Path $ProfilePath
        $source = [System.IO.Path]::GetFileName($PSCmdlet.GetUnresolvedProviderPathFromPSPath($ProfilePath))
    }

    $problems = [System.Collections.Generic.List[string]]::new()
    $resolved = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $passthrough = New-ScanOrdinalMap
    $warnings = [System.Collections.Generic.List[string]]::new()
    foreach ($name in Get-ScanSortedName -Name @($profileMap.Keys)) {
        $value = $profileMap[$name]
        if ($byId.ContainsKey($name)) {
            $entry = Resolve-ScanModuleOverride -Descriptor $byId[$name] -CellType $CellType -Override $value -Problem $problems
            if ($null -ne $entry) { $resolved.Add($name, $entry) }
        }
        elseif (Test-ScanEntryShape -Value $value) {
            $problems.Add(("Unknown scan module '{0}'. Known: {1}" -f (ConvertTo-ScanSafeText -Text $name), $knownList))
        }
        else {
            $passthrough.Add($name, $value)
            $hint = Get-ScanTypoHint -Name $name -KnownId $knownIds
            if ($null -ne $hint) {
                $warnings.Add(("Module key '{0}' is not a scan module and passes through unchanged; did you mean '{1}'?" -f (ConvertTo-ScanSafeText -Text $name), $hint))
            }
        }
    }
    if ($problems.Count -gt 0) {
        throw (New-ScanErrorRecord -ErrorId 'ScanProfileInvalid' -Message $problems.ToArray())
    }

    $entries = [System.Collections.Generic.List[object]]::new()
    foreach ($descriptor in $catalog) {
        $id = [string]$descriptor.id
        if ($resolved.ContainsKey($id)) {
            $entries.Add($resolved[$id])
        }
        else {
            $entries.Add((Get-ScanDefaultEntry -Descriptor $descriptor -CellType $CellType))
        }
    }

    [pscustomobject]@{
        cellType    = $CellType
        source      = $source
        entries     = $entries.ToArray()
        passthrough = $passthrough
        warnings    = $warnings.ToArray()
    }
}

function Get-ScanCatalogMatrix {
    <#
    .SYNOPSIS
        Prints the CELL-type default matrix of the catalog as a Markdown table, from the descriptors alone.

    .DESCRIPTION
        The table in src/manifests/catalog/README.md is exactly this output, between the two marker comments, and a
        test fails when it differs, so the matrix is never maintained by hand. Rows are ordered by group, then id.
        The text uses LF line breaks and has no line break at the end.

    .PARAMETER Path
        The catalog folder. Defaults to src/manifests/catalog/scan-engines.

    .EXAMPLE
        Get-ScanCatalogMatrix
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([ValidateNotNullOrEmpty()][string]$Path = $script:DefaultCatalogPath)

    $catalog = [System.Collections.Generic.List[object]]::new()
    foreach ($descriptor in Get-ScanCatalog -Path $Path) { $catalog.Add($descriptor) }
    $catalog.Sort([System.Comparison[object]] {
            param($left, $right)
            $byGroup = [Array]::IndexOf($script:GroupOrder, [string]$left.group).CompareTo([Array]::IndexOf($script:GroupOrder, [string]$right.group))
            if ($byGroup -ne 0) { return $byGroup }
            [string]::CompareOrdinal([string]$left.id, [string]$right.id)
        })

    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add('| Module | Group | Class | Status | Weight | ' + ($script:CellTypes -join ' | ') + ' |')
    $lines.Add('| --- | --- | --- | --- | ---: | ' + ((@($script:CellTypes | ForEach-Object { '---' })) -join ' | ') + ' |')
    foreach ($descriptor in $catalog) {
        $cells = @(foreach ($cellType in $script:CellTypes) { Get-ScanCellDefaultText -Default $descriptor.defaults.byCellType.$cellType })
        $weight = [System.Convert]::ToString($descriptor.weight, [System.Globalization.CultureInfo]::InvariantCulture)
        $lines.Add(('| `{0}` | {1} | {2} | {3} | {4} | {5} |' -f $descriptor.id, $descriptor.group, $descriptor.class, $descriptor.status, $weight, ($cells -join ' | ')))
    }
    $lines -join "`n"
}

Export-ModuleMember -Function Get-ScanCatalog, Get-ScanCatalogMatrix, Resolve-ScanProfile
