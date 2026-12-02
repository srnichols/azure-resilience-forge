#Requires -Version 7.4

<#
.SYNOPSIS
    The stage-module catalog and the stage profile resolver.

.DESCRIPTION
    The catalog has two folders under one root: scan-engines (the scan-descriptor contract descriptors that the scan foundation reads) and
    stage-modules/<stage> (the stage-descriptor descriptors of the other stages). Each descriptor is validated with its own schema when it is
    loaded, its id must equal its file name, and a stage-module descriptor must sit in the folder of its stage. Get-StageModuleCatalog
    reads both and adds to a scan descriptor only stage 'scan', maturity (ga when its status is available, else planned), tier (its
    priority) and native $true, so every module is one shape for the callers.

    Resolve-StageProfile returns one row for each module of a stage, ordered by id (ordinal):
        { id, stage, enabled, mode, required, options, source, reason, class, recommended, weight }
    source is default (the descriptor), manifest (spec.modules, and for the stages integrity and functional spec.validation.<stage>) or
    profile (the -ProfilePath document); blueprint is written by the blueprint runner only and never here. reason is $null, disabled, or
    for a row that is not a scan row maturity-planned (an enabled module whose descriptor maturity is planned). class is the class of the
    descriptor. recommended and weight are read from the descriptor and never from a manifest or a profile file: recommended is $true
    when the default of the descriptor for the CELL type is enabled (the test of Get-ScanEngineRow in the scan foundation), so a module that a profile
    switches off is still recommended and one that it switches on need not be; weight is the descriptor's weight as a [double], and 1 when the
    descriptor has none or it is no finite number (the reading of Get-ScanEngineRow). Invoke-StageModules reads both for coverage and the gate.

    For the stage scan the rows are the entries of Resolve-ScanProfile for the same CELL type and profile file, projected to the row
    (the Scan resolver's override is profile): the Scan station takes its profile from the profile file alone and reads no manifest, so
    -Manifest is not read for the stage scan, and a profile file that names a module of another stage is refused as the Scan resolver
    refuses it. For every other stage the highest layer that names a module decides its whole entry over the descriptor default: the
    profile file over the manifest over the default. An entry is never merged with the entry of a lower layer, so a row has one source.
    enabled:false keeps the default mode and required flag of the descriptor, as the Scan resolver does.

    One module id in two places of one document (spec.modules and spec.validation.<stage>) is an error, and so is a module of another stage
    under spec.validation.<stage>. A key that is not a module id and has the shape of an entry (it holds mode, required or options) is an
    unknown module. Any other key passes through, with a warning when it is within two edits of a module id (a probable typo).

    The errors are typed: StageCatalogInvalid and StageProfileInvalid are ErrorRecords whose TargetObject lists the messages and whose
    exception message joins them; StageManifestFormat is an exception with .Reason. A message names modules, keys and options (cut to 64
    characters, control characters replaced) and never a value of a document. Ids and keys are compared with ordinal operations only.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force: the orchestrator and the Scan station load the same modules, and a second load would replace the ones they hold.
Import-Module (Join-Path $PSScriptRoot 'ScanJson.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'ScanProfile.psm1')

# The typed error of ConvertTo-StageManifest, declared once per process (a second import finds the type and keeps it).
if (-not ('StageManifestFormat' -as [type])) {
    Add-Type -TypeDefinition @'
public class StageManifestFormat : System.Exception {
    public string Reason { get; private set; }
    public StageManifestFormat(string reason, string message) : base(message) { Reason = reason; }
}
'@
}

function New-StageSet {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.HashSet[string]])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Value)

    # The comma keeps an empty set from being unrolled to nothing by the pipeline.
    , [System.Collections.Generic.HashSet[string]]::new($Value, [System.StringComparer]::Ordinal)
}

$script:Stages = @('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
$script:StageSet = New-StageSet -Value $script:Stages
# The folders of stage-modules: scan is not one of them, because the scan modules live in scan-engines.
$script:StageFolderSet = New-StageSet -Value @('protect', 'deploy', 'restore', 'integrity', 'functional', 'score', 'respond')
$script:CellTypes = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
$script:CellTypeSet = New-StageSet -Value $script:CellTypes
$script:EntryKeys = New-StageSet -Value @('enabled', 'mode', 'required', 'options')
$script:Modes = New-StageSet -Value @('gate', 'advisory')
# a module of these classes is advisory only, never a gate and never required.
$script:AdvisoryOnlyClasses = New-StageSet -Value @('classification', 'ai-triage')
$script:DefaultCatalogRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'manifests', 'catalog'))
$script:DescriptorSchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'manifests', 'schema', 'stage-module-descriptor.schema.json'))
$script:MaxMessageTextLength = 64
$script:Utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)
$script:ValidatedDescriptors = New-StageSet -Value @()
$script:CheckedSchemas = New-StageSet -Value @()
# The three places of a manifest where a module entry may sit, in the order in which a document is read.
$script:Section = @(
    [pscustomobject]@{ Place = 'spec.modules'; Path = @('modules'); Stage = '' }
    [pscustomobject]@{ Place = 'spec.validation.integrity'; Path = @('validation', 'integrity'); Stage = 'integrity' }
    [pscustomobject]@{ Place = 'spec.validation.functional'; Path = @('validation', 'functional'); Stage = 'functional' }
)

function New-StageErrorRecord {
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

function New-StageOrdinalMap {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param()

    [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
}

function Get-StageSortedName {
    [CmdletBinding()]
    param([AllowEmptyCollection()][string[]]$Name = @())

    $copy = [string[]]@($Name)
    [System.Array]::Sort($copy, [System.StringComparer]::Ordinal)
    $copy
}

function ConvertTo-StageSafeText {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $clean = [System.Text.RegularExpressions.Regex]::Replace($Text, '[\p{C}\p{Zl}\p{Zp}]', '?')
    if ($clean.Length -gt $script:MaxMessageTextLength) { $clean = $clean.Substring(0, $script:MaxMessageTextLength) + '...' }
    $clean
}

function Get-StageTextHash {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Text)

    [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Text)))
}

function ConvertTo-StageRuleText {
    # The text of a Test-Json error without its fixed prefix and, with -StripPath, without the place at its end.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Message,
        [switch]$StripPath
    )

    $text = [System.Text.RegularExpressions.Regex]::Replace($Message, '^The JSON is not valid with the schema: ', '')
    if ($StripPath) { $text = [System.Text.RegularExpressions.Regex]::Replace($text, ' at ''[^'']*''$', '') }
    $text
}

function Get-StageEditDistance {
    # The Levenshtein distance of two strings, by ordinal comparison of their characters.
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

function Get-StageTypoHint {
    # The known id that is nearest to a name, when it is within two edits; the first of equals in the order given.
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
        $distance = Get-StageEditDistance -Left $Name -Right $candidate
        if ($distance -lt $bestDistance) {
            $best = $candidate
            $bestDistance = $distance
        }
    }
    $best
}

function Test-StageObject {
    # True for a custom object or a dictionary, which is what a JSON object becomes.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $false }
    $base = $Value.PSObject.BaseObject
    $base -is [System.Management.Automation.PSCustomObject] -or $base -is [System.Collections.IDictionary]
}

function Get-StageMemberName {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$InputObject)

    if (-not (Test-StageObject -Value $InputObject)) { return [string[]]@() }
    $base = $InputObject.PSObject.BaseObject
    if ($base -is [System.Collections.IDictionary]) { return [string[]]@($base.Keys | ForEach-Object { [string]$_ }) }
    # The members of a custom object are on the object that wraps it: its base object is an empty placeholder.
    [string[]]@($InputObject.PSObject.Properties | ForEach-Object { $_.Name })
}

function Get-StageMember {
    # The value of a member by exact name, or $null when there is none.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )

    if (@(Get-StageMemberName -InputObject $InputObject) -cnotcontains $Name) { return $null }
    $base = $InputObject.PSObject.BaseObject
    # The comma keeps a list that is the value from being unrolled into the pipeline (an empty list would become nothing).
    if ($base -is [System.Collections.IDictionary]) { return , $base[$Name] }
    , $InputObject.PSObject.Properties[$Name].Value
}

function ConvertTo-StagePlain {
    # A copy of a value as plain data: an object becomes an ordinal dictionary with its keys in ordinal order, a list an array.
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value,
        [int]$Level = 0
    )

    if ($null -eq $Value) { return $null }
    $base = $Value.PSObject.BaseObject
    if ($base -is [string] -or $base -is [ValueType] -or $Level -gt 64) { return $base }
    if (Test-StageObject -Value $base) {
        $map = New-StageOrdinalMap
        foreach ($name in Get-StageSortedName -Name @(Get-StageMemberName -InputObject $Value)) {
            $map.Add($name, (ConvertTo-StagePlain -Value (Get-StageMember -InputObject $Value -Name $name) -Level ($Level + 1)))
        }
        return $map
    }
    if ($base -is [System.Collections.IEnumerable]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $base) { $items.Add((ConvertTo-StagePlain -Value $item -Level ($Level + 1))) }
        return , $items.ToArray()
    }
    $base
}

function Test-StageEntryShape {
    # An entry is a dictionary that holds mode, required or options: that is what tells a module entry from other content of spec.modules.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($Value -isnot [System.Collections.IDictionary]) { return $false }
    foreach ($key in @('mode', 'required', 'options')) {
        if ($Value.Contains($key)) { return $true }
    }
    $false
}

function Get-StageDescriptorSchemaText {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not (Test-Path -LiteralPath $script:DescriptorSchemaPath -PathType Leaf)) {
        throw (New-StageErrorRecord -ErrorId 'StageCatalogInvalid' -Message 'The stage-module descriptor schema stage-module-descriptor.schema.json was not found')
    }
    $text = [System.IO.File]::ReadAllText($script:DescriptorSchemaPath, $script:Utf8Strict)
    $hash = Get-StageTextHash -Text $text
    if (-not $script:CheckedSchemas.Contains($hash)) {
        # Test-Json answers true for every input when the schema text cannot be parsed, so prove the schema is JSON and refuses an empty object first.
        $parsable = $true
        try { $null = ConvertFrom-Json -InputObject $text }
        catch { $parsable = $false }
        if (-not $parsable) { throw (New-StageErrorRecord -ErrorId 'StageCatalogInvalid' -Message 'The stage-module descriptor schema is not valid JSON') }
        if (Test-Json -Json '{}' -Schema $text -ErrorAction SilentlyContinue) {
            throw (New-StageErrorRecord -ErrorId 'StageCatalogInvalid' -Message 'The stage-module descriptor schema accepts an empty object, so it cannot be trusted')
        }
        $null = $script:CheckedSchemas.Add($hash)
    }
    $text
}

function Get-StageDescriptorProblem {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$SchemaText
    )

    # Only a pass is remembered, keyed by the content of schema and descriptor, so a changed file is always checked again.
    $cacheKey = Get-StageTextHash -Text ($SchemaText + "`n" + $Text)
    if ($script:ValidatedDescriptors.Contains($cacheKey)) { return }

    $schemaErrors = @()
    $isValid = Test-Json -Json $Text -Schema $SchemaText -ErrorAction SilentlyContinue -ErrorVariable schemaErrors
    if ($isValid) {
        $null = $script:ValidatedDescriptors.Add($cacheKey)
        return
    }
    $messages = @($schemaErrors | ForEach-Object { ConvertTo-StageRuleText -Message $_.Exception.Message })
    if ($messages.Count -eq 0) { 'does not match the descriptor schema' } else { $messages }
}

function Read-StageDescriptorFolder {
    # The descriptors of one stage folder, checked. A problem is added to -Problem and the file is left out.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$SchemaText,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[object]]$Descriptor,
        [Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, string]]$Seen,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    $files = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
    foreach ($file in Get-ChildItem -LiteralPath $Path -Filter '*.json' -File) {
        if ([string]::Equals($file.Extension, '.json', [System.StringComparison]::OrdinalIgnoreCase)) { $files.Add($file) }
    }
    if ($files.Count -eq 0) {
        $Problem.Add("Catalog folder has no descriptors: $(ConvertTo-StageSafeText -Text $Label)")
        return
    }
    $files.Sort([System.Comparison[System.IO.FileInfo]] { param($left, $right) [string]::CompareOrdinal($left.Name, $right.Name) })

    $folder = [System.IO.Path]::GetFileName($Path)
    foreach ($file in $files) {
        $name = ConvertTo-StageSafeText -Text "$folder/$($file.Name)"
        try { $text = [System.IO.File]::ReadAllText($file.FullName, $script:Utf8Strict) }
        catch {
            $Problem.Add("Descriptor '$name' cannot be read as UTF-8 text")
            continue
        }
        $fileProblem = @(Get-StageDescriptorProblem -Text $text -SchemaText $SchemaText)
        if ($fileProblem.Count -gt 0) {
            $Problem.Add(("Descriptor '{0}' is invalid: {1}" -f $name, ($fileProblem -join ', ')))
            continue
        }
        $parsed = ConvertFrom-Json -InputObject $text -Depth 50
        $id = [string]$parsed.id
        if (-not [string]::Equals($id, [System.IO.Path]::GetFileNameWithoutExtension($file.Name), [System.StringComparison]::Ordinal)) {
            $Problem.Add(("Descriptor '{0}' has the id '{1}', which must equal its file name" -f $name, (ConvertTo-StageSafeText -Text $id)))
            continue
        }
        if (-not [string]::Equals([string]$parsed.stage, $folder, [System.StringComparison]::Ordinal)) {
            $Problem.Add(("Descriptor '{0}' has the stage '{1}', which must equal its folder" -f $name, (ConvertTo-StageSafeText -Text ([string]$parsed.stage))))
            continue
        }
        if ($Seen.ContainsKey($id)) {
            $Problem.Add(("Descriptor '{0}' repeats the id '{1}' of '{2}'" -f $name, $id, $Seen[$id]))
            continue
        }
        $Seen.Add($id, $name)
        $Descriptor.Add($parsed)
    }
}

function Get-StageModuleCatalog {
    <#
    .SYNOPSIS
        Loads the scan descriptors and the stage-module descriptors of a catalog root, validated and in ordinal id order.

    .DESCRIPTION
        The root holds scan-engines (the scan-descriptor contract descriptors, read with Get-ScanCatalog) and stage-modules/<stage> (stage-descriptor
        descriptors, one folder for each of protect, deploy, restore, integrity, functional, score and respond). A scan descriptor gets four
        members and no other change: stage 'scan', maturity (ga when its status is available, else planned), tier (its priority) and native
        $true. A stage-module descriptor is returned as its file holds it. With -Stage only that stage's folder is read, so a defect in
        another folder does not hide it.

        Every problem of every file is reported in one StageCatalogInvalid error whose TargetObject lists the messages. A descriptor must
        satisfy its schema, have the id of its file name and the stage of its folder, and an id is used once in the whole catalog. A file
        that is not JSON (a README, the canonical registry) is ignored; a folder under stage-modules that names no stage, or that holds no
        descriptor, is an error. Callers that need an array wrap the call in @().

    .PARAMETER CatalogRoot
        The folder that holds scan-engines and stage-modules.

    .PARAMETER Stage
        Read this stage only: one of protect, deploy, restore, integrity, scan, functional, score and respond.

    .EXAMPLE
        @(Get-StageModuleCatalog -CatalogRoot ./src/manifests/catalog -Stage restore) | ForEach-Object { $_.id }
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$CatalogRoot,
        [ValidateSet('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond', IgnoreCase = $false)][string]$Stage
    )

    # ValidateSet compares with the culture, so a name with an ignorable character (a soft hyphen) can pass it: check again, ordinally.
    $wantAll = -not $PSBoundParameters.ContainsKey('Stage')
    if (-not $wantAll -and -not $script:StageSet.Contains($Stage)) {
        throw (New-StageErrorRecord -ErrorId 'StageCatalogInvalid' -Message ("Unknown stage '{0}'. Valid values: {1}" -f (ConvertTo-StageSafeText -Text $Stage), ($script:Stages -join ', ')))
    }

    $root = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($CatalogRoot)
    $leaf = ConvertTo-StageSafeText -Text ([System.IO.Path]::GetFileName($root.TrimEnd([char[]]@('\', '/'))))
    if (-not (Test-Path -LiteralPath $root -PathType Container)) {
        throw (New-StageErrorRecord -ErrorId 'StageCatalogInvalid' -Message "Catalog root folder not found: $leaf")
    }
    $scanPath = Join-Path $root 'scan-engines'
    $stagePath = Join-Path $root 'stage-modules'
    $hasScan = Test-Path -LiteralPath $scanPath -PathType Container
    $hasStages = Test-Path -LiteralPath $stagePath -PathType Container
    if (-not $hasScan -and -not $hasStages) {
        throw (New-StageErrorRecord -ErrorId 'StageCatalogInvalid' -Message "Catalog root has neither a scan-engines folder nor a stage-modules folder: $leaf")
    }

    $problems = [System.Collections.Generic.List[string]]::new()
    $descriptors = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    $wantScan = $wantAll -or [string]::Equals($Stage, 'scan', [System.StringComparison]::Ordinal)
    if ($wantScan -and $hasScan) {
        try {
            foreach ($descriptor in @(Get-ScanCatalog -Path $scanPath)) {
                $maturity = if ([string]::Equals([string]$descriptor.status, 'available', [System.StringComparison]::Ordinal)) { 'ga' } else { 'planned' }
                $descriptor | Add-Member -NotePropertyName stage -NotePropertyValue 'scan'
                $descriptor | Add-Member -NotePropertyName maturity -NotePropertyValue $maturity
                $descriptor | Add-Member -NotePropertyName tier -NotePropertyValue ([string]$descriptor.priority)
                $descriptor | Add-Member -NotePropertyName native -NotePropertyValue $true
                $seen[[string]$descriptor.id] = "scan-engines/$($descriptor.id).json"
                $descriptors.Add($descriptor)
            }
        }
        catch {
            $messages = if ($_.TargetObject -is [string[]]) { $_.TargetObject } else { @($_.Exception.Message) }
            foreach ($message in $messages) { $problems.Add([string]$message) }
        }
    }
    elseif ($wantScan -and -not $wantAll) {
        $problems.Add('Scan catalog folder not found: scan-engines')
    }

    if ($hasStages) {
        $schemaText = $null
        $folders = [string[]]@(Get-ChildItem -LiteralPath $stagePath -Directory | ForEach-Object { $_.Name })
        [System.Array]::Sort($folders, [System.StringComparer]::Ordinal)
        foreach ($folder in $folders) {
            if (-not $script:StageFolderSet.Contains($folder)) {
                if ($wantAll) { $problems.Add("Unknown stage folder '$(ConvertTo-StageSafeText -Text $folder)' in stage-modules") }
                continue
            }
            if (-not $wantAll -and -not [string]::Equals($Stage, $folder, [System.StringComparison]::Ordinal)) { continue }
            if ($null -eq $schemaText) { $schemaText = Get-StageDescriptorSchemaText }
            Read-StageDescriptorFolder -Path (Join-Path $stagePath $folder) -Label "stage-modules/$folder" -SchemaText $schemaText -Descriptor $descriptors -Seen $seen -Problem $problems
        }
    }

    if ($problems.Count -gt 0) { throw (New-StageErrorRecord -ErrorId 'StageCatalogInvalid' -Message $problems.ToArray()) }
    $descriptors.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.id, [string]$right.id) })
    $descriptors.ToArray()
}

function ConvertTo-StageOptionMap {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([AllowNull()][object]$Source)

    $map = New-StageOrdinalMap
    if ($null -ne $Source) {
        $plain = ConvertTo-StagePlain -Value $Source
        foreach ($name in $plain.Keys) { $map.Add($name, $plain[$name]) }
    }
    $map
}

function Get-StageOptionRuleViolation {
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
    $rules = @($schemaErrors | ForEach-Object { ConvertTo-StageRuleText -Message $_.Exception.Message -StripPath })
    if ($rules.Count -eq 0) { return 'does not match the option schema' }
    $rules -join ', '
}

function Test-StageTimeout {
    # A whole number of minutes from 1 to 1440. A boolean, text and null are not numbers here.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or $Value -is [bool]) { return $false }
    if (-not ($Value -is [int] -or $Value -is [long] -or $Value -is [double])) { return $false }
    $number = [double]$Value
    if ([double]::IsNaN($number) -or [double]::IsInfinity($number)) { return $false }
    $number -ge 1 -and $number -le 1440 -and $number -eq [System.Math]::Floor($number)
}

function Merge-StageOption {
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
    $propertyNames = New-StageSet -Value @()
    if ($null -ne $schema.PSObject.Properties['properties']) {
        foreach ($propertyName in @(Get-StageMemberName -InputObject $schema.properties)) { $null = $propertyNames.Add($propertyName) }
    }
    $additional = $schema.PSObject.Properties['additionalProperties']
    $closed = ($null -ne $additional) -and ($additional.Value -is [bool]) -and (-not $additional.Value)

    if ($null -ne $Override) {
        $timeoutRejected = $false
        foreach ($name in Get-StageSortedName -Name @($Override.Keys)) {
            $value = $Override[$name]
            $safeName = ConvertTo-StageSafeText -Text $name
            if ($propertyNames.Contains($name)) {
                $rule = Get-StageOptionRuleViolation -Schema $schema.properties.$name -Value $value
                if ($null -ne $rule) {
                    $Problem.Add("Module '$id': option '$safeName' is invalid: $rule")
                    if ([string]::Equals($name, 'timeoutMinutes', [System.StringComparison]::Ordinal)) { $timeoutRejected = $true }
                }
                else { $Option[$name] = $value }
            }
            elseif ($closed) { $Problem.Add("Module '$id': unknown option '$safeName'") }
            else { $Option[$name] = $value }
        }
        if (-not $timeoutRejected -and $Override.Contains('timeoutMinutes') -and -not (Test-StageTimeout -Value $Override['timeoutMinutes'])) {
            $Problem.Add("Module '$id': timeoutMinutes must be a whole number from 1 to 1440")
        }
    }

    $required = $schema.PSObject.Properties['required']
    if ($null -ne $required) {
        foreach ($name in Get-StageSortedName -Name @($required.Value | ForEach-Object { [string]$_ })) {
            if (-not $Option.Contains($name)) { $Problem.Add("Module '$id': option '$(ConvertTo-StageSafeText -Text $name)' is required") }
        }
    }

    $sorted = New-StageOrdinalMap
    foreach ($name in Get-StageSortedName -Name @($Option.Keys)) { $sorted.Add($name, $Option[$name]) }
    $sorted
}

function Resolve-StageEntry {
    # Judges the entry of one module (shape, then the rules) and returns the merged { enabled, mode, required, options }, or $null when a
    # problem was added. With a -CellType the default of the descriptor for it is the base; with none (Test-StageProfile has no CELL type)
    # only what the entry says is judged, and a rule that needs the default mode is not applied.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Descriptor,
        [string]$CellType = '',
        [AllowNull()][object]$Entry,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem
    )

    $id = [string]$Descriptor.id
    if ($Entry -isnot [System.Collections.IDictionary]) {
        $Problem.Add("Module '$id': entry must be an object")
        return $null
    }

    # Shape first: a bad shape is reported on its own and the rules are not applied to it.
    $before = $Problem.Count
    foreach ($name in Get-StageSortedName -Name @($Entry.Keys)) {
        if (-not $script:EntryKeys.Contains($name)) { $Problem.Add("Module '$id': unknown key '$(ConvertTo-StageSafeText -Text $name)'") }
    }
    if (-not $Entry.Contains('enabled') -or $Entry['enabled'] -isnot [bool]) { $Problem.Add("Module '$id': enabled must be true or false") }
    if ($Entry.Contains('mode') -and ($Entry['mode'] -isnot [string] -or -not $script:Modes.Contains($Entry['mode']))) { $Problem.Add("Module '$id': mode must be 'gate' or 'advisory'") }
    if ($Entry.Contains('required') -and $Entry['required'] -isnot [bool]) { $Problem.Add("Module '$id': required must be true or false") }
    if ($Entry.Contains('options') -and $Entry['options'] -isnot [System.Collections.IDictionary]) { $Problem.Add("Module '$id': options must be an object") }
    if ($Problem.Count -gt $before) { return $null }

    $enabled = [bool]$Entry['enabled']
    $mode = $null
    $isRequired = $null
    if (-not [string]::IsNullOrEmpty($CellType)) {
        $default = $Descriptor.defaults.byCellType.$CellType
        $mode = [string]$default.mode
        $isRequired = [bool]$default.required
    }
    $options = ConvertTo-StageOptionMap -Source $Descriptor.options.defaults

    # enabled:false ignores the rest of the entry, so the default mode and required flag stay: a module that is off but required by
    # default is still visible to the gate as one that was recommended and is not covered.
    if ($enabled) {
        $namesMode = $Entry.Contains('mode')
        $namesRequired = $Entry.Contains('required')
        if ($namesMode) { $mode = [string]$Entry['mode'] }
        if ($namesRequired) { $isRequired = [bool]$Entry['required'] }
        $class = [string]$Descriptor.class
        $refused = $false
        if ($script:AdvisoryOnlyClasses.Contains($class)) {
            if ($namesMode -and [string]::Equals($mode, 'gate', [System.StringComparison]::Ordinal)) {
                $Problem.Add("Module '$id': class $class is advisory only: mode 'gate' is not allowed")
                $refused = $true
            }
            if ($namesRequired -and $isRequired) {
                $Problem.Add("Module '$id': class $class is advisory only: required:true is not allowed")
                $refused = $true
            }
        }
        if ($namesRequired -and $isRequired -and [string]::Equals([string]$Descriptor.maturity, 'preview', [System.StringComparison]::Ordinal)) {
            $Problem.Add("Module '$id': a preview module cannot be required")
            $refused = $true
        }
        if (-not $refused -and $isRequired -eq $true -and $null -ne $mode -and -not [string]::Equals($mode, 'gate', [System.StringComparison]::Ordinal)) {
            $Problem.Add("Module '$id': required:true needs mode 'gate'")
        }
        $optionOverride = if ($Entry.Contains('options')) { $Entry['options'] } else { $null }
        $options = Merge-StageOption -Descriptor $Descriptor -Option $options -Override $optionOverride -Problem $Problem
    }
    if ($Problem.Count -gt $before) { return $null }

    [pscustomobject]@{ enabled = $enabled; mode = $mode; required = $isRequired; options = $options }
}

function Get-StageDocumentEntry {
    # The module entries that one manifest-shaped document holds for a stage (every stage with -Stage ''), as { Descriptor, Entry, Place }.
    # What it finds wrong with the document itself goes to -Problem (a section that is no object, a module in two places, a module of another
    # stage under spec.validation, an unknown module) and a probable typo to -Warning. The keys of a section are read in ordinal order.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Document,
        [Parameter(Mandatory)][object[]]$Catalog,
        [string]$Stage = '',
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Problem,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Warning
    )

    $byId = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($descriptor in $Catalog) { $byId[[string]$descriptor.id] = $descriptor }
    $knownId = Get-StageSortedName -Name @($byId.Keys)
    $knownList = $knownId -join ', '

    $found = [System.Collections.Generic.List[object]]::new()
    $spec = Get-StageMember -InputObject $Document -Name 'spec'
    if ($null -eq $spec) { return $found.ToArray() }
    if (-not (Test-StageObject -Value $spec)) {
        $Problem.Add('spec must be an object')
        return $found.ToArray()
    }

    $placeOf = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    foreach ($section in $script:Section) {
        if ($Stage.Length -gt 0 -and $section.Stage.Length -gt 0 -and -not [string]::Equals($section.Stage, $Stage, [System.StringComparison]::Ordinal)) { continue }
        $node = $spec
        $walked = 'spec'
        foreach ($step in $section.Path) {
            $node = Get-StageMember -InputObject $node -Name $step
            $walked = "$walked.$step"
            if ($null -eq $node) { break }
            if (-not (Test-StageObject -Value $node)) {
                $Problem.Add("$walked must be an object")
                $node = $null
                break
            }
        }
        if ($null -eq $node) { continue }

        $plain = ConvertTo-StagePlain -Value $node
        foreach ($key in $plain.Keys) {
            $value = $plain[$key]
            if ($byId.ContainsKey($key)) {
                $descriptor = $byId[$key]
                $moduleStage = [string]$descriptor.stage
                if ($section.Stage.Length -gt 0 -and -not [string]::Equals($moduleStage, $section.Stage, [System.StringComparison]::Ordinal)) {
                    $Problem.Add("Module '$key' belongs to the stage '$moduleStage', not to '$($section.Stage)'")
                    continue
                }
                if ($Stage.Length -gt 0 -and -not [string]::Equals($moduleStage, $Stage, [System.StringComparison]::Ordinal)) { continue }
                if ($placeOf.ContainsKey($key)) {
                    $Problem.Add("Module '$key' is set in two places: $($placeOf[$key]) and $($section.Place)")
                    continue
                }
                $placeOf[$key] = $section.Place
                $found.Add([pscustomobject]@{ Descriptor = $descriptor; Entry = $value; Place = $section.Place })
            }
            elseif (Test-StageEntryShape -Value $value) {
                $Problem.Add("Unknown stage module '$(ConvertTo-StageSafeText -Text $key)'. Known: $knownList")
            }
            else {
                $hint = Get-StageTypoHint -Name $key -KnownId $knownId
                if ($null -ne $hint) { $Warning.Add("Module key '$(ConvertTo-StageSafeText -Text $key)' is not a stage module and passes through unchanged; did you mean '$hint'?") }
            }
        }
    }
    $found.ToArray()
}

function Test-StageRecommended {
    # whether the default of the descriptor for the CELL type is on, the test of the scan foundation's Get-ScanEngineRow (defaults.byCellType.<CellType>.enabled
    # is $true). Only the boolean true counts: a missing member, null, text and a number do not.
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Descriptor, [Parameter(Mandatory)][string]$CellType)

    $defaults = Get-StageMember -InputObject $Descriptor -Name 'defaults'
    $byCellType = Get-StageMember -InputObject $defaults -Name 'byCellType'
    $enabled = Get-StageMember -InputObject (Get-StageMember -InputObject $byCellType -Name $CellType) -Name 'enabled'
    ($enabled -is [bool]) -and $enabled
}

function Get-StageWeight {
    # the weight of the descriptor as a [double], read by the function that the scan foundation's Get-ScanEngineRow uses (ConvertTo-ScanDouble); a weight that is
    # missing, or is no finite number of a number type (text, a boolean, NaN, an infinity), counts as 1. A weight of 0 or less is kept as it is: it takes
    # the module out of the denominator of the score and nothing else.
    [CmdletBinding()]
    [OutputType([double])]
    param([AllowNull()][object]$Descriptor)

    $number = ConvertTo-ScanDouble -Value (Get-StageMember -InputObject $Descriptor -Name 'weight')
    if ($null -ne $number) { return [double]$number }
    1.0
}

function New-StageRow {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][object]$Descriptor,
        [Parameter(Mandatory)][bool]$Enabled,
        [Parameter(Mandatory)][string]$Mode,
        [Parameter(Mandatory)][bool]$Required,
        [Parameter(Mandatory)][object]$Options,
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$CellType,
        [switch]$Scan
    )

    $reason = $null
    if (-not $Enabled) { $reason = 'disabled' }
    elseif (-not $Scan -and [string]::Equals([string]$Descriptor.maturity, 'planned', [System.StringComparison]::Ordinal)) { $reason = 'maturity-planned' }
    $stage = if ($Scan) { 'scan' } else { [string]$Descriptor.stage }
    [pscustomobject][ordered]@{
        id          = [string]$Descriptor.id
        stage       = $stage
        enabled     = $Enabled
        mode        = $Mode
        required    = $Required
        options     = $Options
        source      = $Source
        reason      = $reason
        class       = [string]$Descriptor.class
        recommended = Test-StageRecommended -Descriptor $Descriptor -CellType $CellType
        weight      = Get-StageWeight -Descriptor $Descriptor
    }
}

function Get-StageManifestMessage {
    # The text of a StageManifestFormat reason, for a message about a profile file or a document.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Reason)

    switch ($Reason) {
        'not-an-object' { 'must be a JSON object that maps module ids to entries, or a manifest with a spec member' }
        'unreadable' { 'cannot be read' }
        'invalid-json' { 'is not valid JSON' }
        default { 'was not given in a form that can be read' }
    }
}

function ConvertTo-StageManifest {
    <#
    .SYNOPSIS
        Returns a manifest-shaped document: one that has a spec member unchanged, any other JSON object wrapped as { spec: { modules: <the object> } }.

    .DESCRIPTION
        Give exactly one of -Document (an object) and -Path (a JSON file, read with Get-Content -Raw and ConvertFrom-Json). A document with a
        spec member is a manifest, partial or not, and is returned as the same object. Any other JSON object is a bare module map (the shape
        of a profile file) and becomes the modules of a new manifest. Nothing else is validated.

        Anything else raises the typed StageManifestFormat (an exception of that name with the same ErrorId) whose .Reason is
        not-an-object (an array, text, a number, null), unreadable (the file cannot be read), invalid-json (the text is not JSON, or is
        empty) or bad-input (both inputs, or neither). The message names the reason and never the content of the file.

    .PARAMETER Document
        An object: what ConvertFrom-Json gives, or a hashtable.

    .PARAMETER Path
        A JSON file. A relative path is resolved against the current PowerShell location.

    .EXAMPLE
        $manifest = ConvertTo-StageManifest -Path ./drill-profile.json
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [pscustomobject]$Document,
        [string]$Path
    )

    $hasDocument = $PSBoundParameters.ContainsKey('Document')
    $hasPath = $PSBoundParameters.ContainsKey('Path')
    if ($hasDocument -eq $hasPath) {
        throw (New-StageManifestError -Reason 'bad-input' -Message 'Give exactly one of -Document and -Path.')
    }

    $value = $Document
    if ($hasPath) {
        $text = $null
        try {
            if ([string]::IsNullOrWhiteSpace($Path)) { throw 'no path' }
            $text = Get-Content -LiteralPath $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Path) -Raw -ErrorAction Stop
        }
        catch { throw (New-StageManifestError -Reason 'unreadable' -Message 'The manifest file cannot be read.') }
        try { $value = ConvertFrom-Json -InputObject $text -NoEnumerate -ErrorAction Stop }
        catch { throw (New-StageManifestError -Reason 'invalid-json' -Message 'The manifest file is not valid JSON.') }
    }

    if (-not (Test-StageObject -Value $value)) {
        throw (New-StageManifestError -Reason 'not-an-object' -Message 'The manifest is not a JSON object.')
    }
    if (@(Get-StageMemberName -InputObject $value) -ccontains 'spec') { return $value }
    [pscustomobject][ordered]@{ spec = [pscustomobject][ordered]@{ modules = $value } }
}

function New-StageManifestError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][string]$Reason,
        [Parameter(Mandatory)][string]$Message
    )

    [System.Management.Automation.ErrorRecord]::new([StageManifestFormat]::new($Reason, $Message), 'StageManifestFormat', [System.Management.Automation.ErrorCategory]::InvalidData, $null)
}

function Resolve-StageScanRow {
    # The rows of the stage scan: what Resolve-ScanProfile returns for the same CELL type and profile file, projected to the row.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$CellType,
        [string]$ProfilePath,
        [Parameter(Mandatory)][string]$ScanCatalogPath
    )

    $arguments = @{ CellType = $CellType; CatalogPath = $ScanCatalogPath }
    if (-not [string]::IsNullOrEmpty($ProfilePath)) { $arguments['ProfilePath'] = $ProfilePath }
    try { $resolved = Resolve-ScanProfile @arguments }
    catch {
        $record = $_
        $messages = if ($record.TargetObject -is [string[]]) { $record.TargetObject } else { @($record.Exception.Message) }
        if ([string]::Equals($record.FullyQualifiedErrorId, 'ScanProfileInvalid', [System.StringComparison]::Ordinal)) { throw (New-StageErrorRecord -ErrorId 'StageProfileInvalid' -Message $messages) }
        if ([string]::Equals($record.FullyQualifiedErrorId, 'ScanCatalogInvalid', [System.StringComparison]::Ordinal)) { throw (New-StageErrorRecord -ErrorId 'StageCatalogInvalid' -Message $messages) }
        throw
    }

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $resolved.entries) {
        $source = if ([string]::Equals([string]$entry.source, 'override', [System.StringComparison]::Ordinal)) { 'profile' } else { 'default' }
        $rows.Add((New-StageRow -Descriptor $entry.descriptor -Enabled ([bool]$entry.enabled) -Mode ([string]$entry.mode) -Required ([bool]$entry.required) -Options $entry.options -Source $source -CellType $CellType -Scan))
    }
    foreach ($warning in $resolved.warnings) { Write-Warning $warning }
    $rows.ToArray()
}

function Resolve-StageProfile {
    <#
    .SYNOPSIS
        Resolves the profile of one stage: one row for each module of the stage, from the descriptor defaults, the manifest and a profile file.

    .DESCRIPTION
        Returns rows { id, stage, enabled, mode, required, options, source, reason, class, recommended, weight }, ordered by id (ordinal). See the
        description of this module for the layers, the sources, the reasons and the two members that the descriptor supplies. For the stage
        scan the rows are those of Resolve-ScanProfile (the manifest is not read for it); for every other stage the highest layer that names a
        module decides its whole entry: the profile file over the manifest over the default of the descriptor for the CELL type. A stage with no
        module gives no row.

        Every problem is reported in one StageProfileInvalid error whose TargetObject lists the messages: the problems of the documents
        first (a module in two places, an unknown module, ...) and then those of each entry in id order. A catalog that is invalid raises
        StageCatalogInvalid. A probable typo is written as a warning.

    .PARAMETER Manifest
        The manifest document: an object whose spec.modules (and, for the stages integrity and functional, spec.validation.<stage>) names the
        modules. A partial manifest, or an empty object, is allowed.

    .PARAMETER CellType
        validation-twin, recovery-twin-ephemeral, recovery-twin-persistent, forensic or analytics.

    .PARAMETER Stage
        protect, deploy, restore, integrity, scan, functional, score or respond.

    .PARAMETER ProfilePath
        A JSON profile file: a bare map of module ids to entries, or a manifest with a spec member (ConvertTo-StageManifest reads it). For the
        stage scan it is a scan profile file, as Resolve-ScanProfile takes it.

    .PARAMETER CatalogRoot
        The catalog root. The default is an absolute path built from this module's folder: src/manifests/catalog.

    .EXAMPLE
        Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage integrity
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Manifest,
        [Parameter(Mandatory)][ValidateSet('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics', IgnoreCase = $false)][string]$CellType,
        [Parameter(Mandatory)][ValidateSet('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond', IgnoreCase = $false)][string]$Stage,
        [ValidateNotNullOrEmpty()][string]$ProfilePath,
        [ValidateNotNullOrEmpty()][string]$CatalogRoot = $script:DefaultCatalogRoot
    )

    # ValidateSet compares with the culture, so a name with an ignorable character can pass it: check again, ordinally.
    if (-not $script:CellTypeSet.Contains($CellType)) {
        throw (New-StageErrorRecord -ErrorId 'StageProfileInvalid' -Message ("Unknown CELL type '{0}'. Valid values: {1}" -f (ConvertTo-StageSafeText -Text $CellType), ($script:CellTypes -join ', ')))
    }
    if (-not $script:StageSet.Contains($Stage)) {
        throw (New-StageErrorRecord -ErrorId 'StageProfileInvalid' -Message ("Unknown stage '{0}'. Valid values: {1}" -f (ConvertTo-StageSafeText -Text $Stage), ($script:Stages -join ', ')))
    }
    if (-not (Test-StageObject -Value $Manifest)) {
        throw (New-StageErrorRecord -ErrorId 'StageProfileInvalid' -Message 'The manifest must be a JSON object')
    }

    $root = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($CatalogRoot)
    if ([string]::Equals($Stage, 'scan', [System.StringComparison]::Ordinal)) {
        $scanProfile = if ($PSBoundParameters.ContainsKey('ProfilePath')) { $ProfilePath } else { '' }
        Resolve-StageScanRow -CellType $CellType -ProfilePath $scanProfile -ScanCatalogPath (Join-Path $root 'scan-engines')
        return
    }

    $catalog = @(Get-StageModuleCatalog -CatalogRoot $root)
    $problems = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $chosen = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)

    foreach ($item in @(Get-StageDocumentEntry -Document $Manifest -Catalog $catalog -Stage $Stage -Problem $problems -Warning $warnings)) {
        $chosen[[string]$item.Descriptor.id] = [pscustomobject]@{ Entry = $item.Entry; Source = 'manifest' }
    }
    if ($PSBoundParameters.ContainsKey('ProfilePath')) {
        $leaf = ConvertTo-StageSafeText -Text ([System.IO.Path]::GetFileName($PSCmdlet.GetUnresolvedProviderPathFromPSPath($ProfilePath)))
        try { $profileDocument = ConvertTo-StageManifest -Path $ProfilePath }
        catch {
            if ($_.Exception -isnot [StageManifestFormat]) { throw }
            throw (New-StageErrorRecord -ErrorId 'StageProfileInvalid' -Message ("Stage profile '{0}' {1}" -f $leaf, (Get-StageManifestMessage -Reason $_.Exception.Reason)))
        }
        foreach ($item in @(Get-StageDocumentEntry -Document $profileDocument -Catalog $catalog -Stage $Stage -Problem $problems -Warning $warnings)) {
            $chosen[[string]$item.Descriptor.id] = [pscustomobject]@{ Entry = $item.Entry; Source = 'profile' }
        }
    }

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($descriptor in $catalog) {
        if (-not [string]::Equals([string]$descriptor.stage, $Stage, [System.StringComparison]::Ordinal)) { continue }
        $id = [string]$descriptor.id
        if ($chosen.ContainsKey($id)) {
            $resolved = Resolve-StageEntry -Descriptor $descriptor -CellType $CellType -Entry $chosen[$id].Entry -Problem $problems
            if ($null -ne $resolved) {
                $rows.Add((New-StageRow -Descriptor $descriptor -Enabled $resolved.enabled -Mode $resolved.mode -Required $resolved.required -Options $resolved.options -Source $chosen[$id].Source -CellType $CellType))
            }
        }
        else {
            $default = $descriptor.defaults.byCellType.$CellType
            $rows.Add((New-StageRow -Descriptor $descriptor -Enabled ([bool]$default.enabled) -Mode ([string]$default.mode) -Required ([bool]$default.required) -Options (ConvertTo-StageOptionMap -Source $descriptor.options.defaults) -Source 'default' -CellType $CellType))
        }
    }
    if ($problems.Count -gt 0) { throw (New-StageErrorRecord -ErrorId 'StageProfileInvalid' -Message $problems.ToArray()) }
    foreach ($warning in $warnings) { Write-Warning $warning }
    $rows.ToArray()
}

function Test-StageProfile {
    <#
    .SYNOPSIS
        Checks a profile or manifest document against the catalog, for every stage, and returns { Valid, Errors, Warnings }.

    .DESCRIPTION
        Reads spec.modules, spec.validation.integrity and spec.validation.functional (a bare module map is wrapped by ConvertTo-StageManifest
        first) and judges each entry against the descriptor of its module with the rules of Resolve-StageProfile, in the same words: the
        keys, enabled, mode, required, options (against the option schema of the descriptor), required:true needs mode 'gate' when the entry
        names a mode, a preview module cannot be required, a class that is advisory only, and timeoutMinutes, which is a whole number from 1
        to 1440. Without a CELL type the default mode of a module is not known, so a rule that needs it is left to Resolve-StageProfile.
        An unknown module is "Unknown stage module '<id>'. Known: <ids>"; one id in two places and a module of another stage under
        spec.validation.<stage> are errors; a key within two edits of a module id is a warning.

        The errors are in a fixed order (the problems of the document by section and key, then those of the entries by id), and no message
        repeats a value of the document. The function never throws for a document that is no object: it returns Valid false.

    .PARAMETER Document
        The profile or manifest document.

    .PARAMETER Catalog
        The descriptors, as Get-StageModuleCatalog returns them.

    .EXAMPLE
        (Test-StageProfile -Document $manifest -Catalog @(Get-StageModuleCatalog -CatalogRoot $root)).Errors
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Document,
        [Parameter(Mandatory)][object[]]$Catalog
    )

    $errors = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $manifest = $null
    try { $manifest = ConvertTo-StageManifest -Document $Document }
    catch {
        if ($_.Exception -isnot [StageManifestFormat]) { throw }
        $errors.Add("The document $(Get-StageManifestMessage -Reason $_.Exception.Reason)")
    }
    if ($null -ne $manifest) {
        $entries = [System.Collections.Generic.List[object]]::new()
        foreach ($item in @(Get-StageDocumentEntry -Document $manifest -Catalog $Catalog -Stage '' -Problem $errors -Warning $warnings)) { $entries.Add($item) }
        $entries.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.Descriptor.id, [string]$right.Descriptor.id) })
        foreach ($item in $entries) { $null = Resolve-StageEntry -Descriptor $item.Descriptor -Entry $item.Entry -Problem $errors }
    }
    [pscustomobject][ordered]@{ Valid = ($errors.Count -eq 0); Errors = [string[]]$errors.ToArray(); Warnings = [string[]]$warnings.ToArray() }
}

Export-ModuleMember -Function Get-StageModuleCatalog, Resolve-StageProfile, ConvertTo-StageManifest, Test-StageProfile
