#Requires -Version 7.4

<#
.SYNOPSIS
    scenario template validation and resolution.

.DESCRIPTION
    Loads bounded scenario templates, validates them against the closed schema and the stage-module catalog,
    and resolves each scenario through the stage-module framework's Get-StageModuleCatalog and Resolve-StageProfile. A result is
    deterministic and contains no timestamp. The module performs no Azure call.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'StageProfile.psm1')

$script:ScenarioStages = [string[]]@('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
$script:ScenarioStageSet = [System.Collections.Generic.HashSet[string]]::new($script:ScenarioStages, [System.StringComparer]::Ordinal)
$script:ScenarioCellTypes = [string[]]@('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')
$script:ScenarioCellTypeSet = [System.Collections.Generic.HashSet[string]]::new($script:ScenarioCellTypes, [System.StringComparer]::Ordinal)
$script:ScenarioMaxEntries = 60
$script:ScenarioMaxStageEntries = 30
$script:DefaultScenarioCatalogRoot = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'manifests', 'catalog'))
$script:ScenarioSchemaPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'manifests', 'schema', 'scenario-template.schema.json'))
$script:ScenarioUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
$script:ScenarioModuleIdPattern = '^[a-z0-9][a-z0-9-]{0,63}\z'

if (-not ('ScenarioNotFound' -as [type])) {
    Add-Type -TypeDefinition @'
public class ScenarioNotFound : System.Exception {
    public ScenarioNotFound(string message) : base(message) { }
}
public class ScenarioInvalid : System.Exception {
    public ScenarioInvalid(string message) : base(message) { }
}
public class CellTypeUnknown : System.Exception {
    public CellTypeUnknown(string message) : base(message) { }
}
'@
}

function New-ScenarioErrorRecord {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][ValidateSet('ScenarioNotFound', 'ScenarioInvalid', 'CellTypeUnknown')][string]$ErrorId,
        [Parameter(Mandatory)][string[]]$Message,
        [AllowNull()][object]$Target = $null
    )

    $text = $Message -join '; '
    $exception = switch ($ErrorId) {
        'ScenarioNotFound' { [ScenarioNotFound]::new($text); break }
        'ScenarioInvalid' { [ScenarioInvalid]::new($text); break }
        'CellTypeUnknown' { [CellTypeUnknown]::new($text); break }
    }
    [System.Management.Automation.ErrorRecord]::new($exception, $ErrorId, [System.Management.Automation.ErrorCategory]::InvalidData, $Target)
}

function Get-ScenarioMemberName {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$InputObject)

    if ($null -eq $InputObject) { return [string[]]@() }
    if ($InputObject -is [System.Collections.IDictionary]) {
        return [string[]]@($InputObject.Keys | ForEach-Object { [string]$_ })
    }
    if ($null -ne $InputObject.PSObject.Methods['ContainsKey'] -and $null -ne $InputObject.PSObject.Properties['Keys']) {
        return [string[]]@($InputObject.Keys | ForEach-Object { [string]$_ })
    }
    if ($InputObject -is [System.Management.Automation.PSCustomObject] -or $InputObject.PSObject.Properties.Count -gt 0) {
        return [string[]]@($InputObject.PSObject.Properties | ForEach-Object { $_.Name })
    }
    [string[]]@()
}

function Get-ScenarioMember {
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
    if ($null -ne $InputObject.PSObject.Methods['ContainsKey']) {
        if ($InputObject.ContainsKey($Name)) { return , $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    , $property.Value
}

function Test-ScenarioObject {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $false }
    ($Value -is [System.Management.Automation.PSCustomObject] -or
        $Value -is [System.Collections.IDictionary] -or
        $null -ne $Value.PSObject.Methods['ContainsKey'])
}

function ConvertTo-ScenarioJson {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$InputObject, [switch]$Compress)

    ConvertTo-Json -InputObject $InputObject -Depth 100 -Compress:$Compress
}

function ConvertTo-ScenarioObject {
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()][object]$InputObject)

    try {
        if (Test-ScenarioObject -Value $InputObject) {
            return ConvertFrom-Json -InputObject (ConvertTo-ScenarioJson -InputObject $InputObject -Compress) -Depth 100 -NoEnumerate
        }
        if ($InputObject -is [string]) {
            $text = [string]$InputObject
            if ((Test-Path -LiteralPath $text -PathType Leaf -ErrorAction SilentlyContinue)) {
                $text = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $text).Path, $script:ScenarioUtf8)
            }
            $duplicates = @(Get-ScenarioRawDuplicate -Text $text)
            if ($duplicates.Count -gt 0) {
                throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message @("The scenario repeats a module id in one stage: $($duplicates -join ', ')") -Target $duplicates)
            }
            $document = ConvertFrom-Json -InputObject $text -Depth 100 -NoEnumerate -ErrorAction Stop
            if (-not (Test-ScenarioObject -Value $document)) {
                throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message 'A scenario must be a JSON object.')
            }
            return $document
        }
        throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message 'A scenario must be a JSON object or JSON text.')
    }
    catch {
        if ($_.Exception -is [ScenarioInvalid]) { throw }
        throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message 'The scenario is not valid JSON or cannot be read.')
    }
}

function Copy-ScenarioObject {
    [CmdletBinding()]
    param([AllowNull()][object]$InputObject)

    if ($null -eq $InputObject) { return $null }
    ConvertFrom-Json -InputObject (ConvertTo-ScenarioJson -InputObject $InputObject -Compress) -Depth 100 -NoEnumerate
}

function Get-ScenarioOrdinalMemberName {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object]$InputObject)

    $name = [string[]]@(Get-ScenarioMemberName -InputObject $InputObject)
    [System.Array]::Sort($name, [System.StringComparer]::Ordinal)
    $name
}

function Get-ScenarioSchemaText {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    if (-not (Test-Path -LiteralPath $script:ScenarioSchemaPath -PathType Leaf)) {
        throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message 'The scenario-template schema was not found.')
    }
    [System.IO.File]::ReadAllText($script:ScenarioSchemaPath, $script:ScenarioUtf8)
}

function Get-ScenarioStageEntry {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Scenario)

    $entries = [System.Collections.Generic.List[object]]::new()
    $stages = Get-ScenarioMember -InputObject $Scenario -Name 'stages'
    if (-not (Test-ScenarioObject -Value $stages)) { return $entries.ToArray() }
    foreach ($stageName in $script:ScenarioStages) {
        $stageValue = Get-ScenarioMember -InputObject $stages -Name $stageName
        $modules = Get-ScenarioMember -InputObject $stageValue -Name 'modules'
        if (-not (Test-ScenarioObject -Value $modules)) { continue }
        foreach ($moduleId in Get-ScenarioOrdinalMemberName -InputObject $modules) {
            $entries.Add([pscustomobject][ordered]@{
                    Stage = $stageName
                    Id = $moduleId
                    Entry = Get-ScenarioMember -InputObject $modules -Name $moduleId
                })
        }
    }
    $entries.ToArray()
}

function Test-ScenarioRequiredEntry {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Entry)

    $required = Get-ScenarioMember -InputObject $Entry -Name 'required'
    $required -is [bool] -and $required
}

function Get-ScenarioRawDuplicate {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Text)

    $duplicates = [System.Collections.Generic.List[string]]::new()
    $document = [System.Text.Json.JsonDocument]::Parse($Text)
    try {
        $stages = $null
        foreach ($rootProperty in $document.RootElement.EnumerateObject()) {
            if ([string]::Equals($rootProperty.Name, 'stages', [System.StringComparison]::Ordinal)) { $stages = $rootProperty.Value; break }
        }
        if ($null -eq $stages -or $stages.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { return $duplicates.ToArray() }
        foreach ($stageProperty in $stages.EnumerateObject()) {
            $modules = $null
            foreach ($stageMember in $stageProperty.Value.EnumerateObject()) {
                if ([string]::Equals($stageMember.Name, 'modules', [System.StringComparison]::Ordinal)) { $modules = $stageMember.Value; break }
            }
            if ($null -eq $modules -or $modules.ValueKind -ne [System.Text.Json.JsonValueKind]::Object) { continue }
            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
            foreach ($moduleProperty in $modules.EnumerateObject()) {
                if (-not $seen.Add($moduleProperty.Name)) { $duplicates.Add("$($stageProperty.Name)/$($moduleProperty.Name)") }
            }
        }
        $duplicates.ToArray()
    }
    finally { $document.Dispose() }
}

function Get-ScenarioCatalogDescriptor {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$CatalogRoot)

    try { @(Get-StageModuleCatalog -CatalogRoot $CatalogRoot) }
    catch {
        $messages = if ($_.TargetObject -is [string[]]) { [string[]]$_.TargetObject } else { [string[]]@($_.Exception.Message) }
        throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message $messages)
    }
}

function Get-ScenarioScenarioRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$CatalogRoot)

    $root = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($CatalogRoot)
    if ([string]::Equals([System.IO.Path]::GetFileName($root.TrimEnd('\', '/')), 'scenarios', [System.StringComparison]::Ordinal)) { return $root }
    Join-Path $root 'scenarios'
}

function Test-ScenarioTemplate {
    <#
    .SYNOPSIS
        Validates a scenario template and reports Valid, Errors, Warnings and NotInCatalog.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Scenario,
        [string]$CatalogRoot
    )

    $errors = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $notInCatalog = [System.Collections.Generic.List[string]]::new()
    try { $document = ConvertTo-ScenarioObject -InputObject $Scenario }
    catch {
        $errors.Add($_.Exception.Message)
        return [pscustomobject][ordered]@{ Valid = $false; Errors = $errors.ToArray(); Warnings = $warnings.ToArray(); NotInCatalog = $notInCatalog.ToArray() }
    }

    try {
        $schemaText = Get-ScenarioSchemaText
        $schemaErrors = @()
        $valid = Test-Json -Json (ConvertTo-ScenarioJson -InputObject $document -Compress) -Schema $schemaText -ErrorAction SilentlyContinue -ErrorVariable schemaErrors
        if (-not $valid) {
            $messages = @($schemaErrors | ForEach-Object { $_.Exception.Message })
            if ($messages.Count -eq 0) { $messages = @('does not match the scenario-template schema') }
            foreach ($message in $messages) { $errors.Add([string]$message) }
        }
    }
    catch { $errors.Add($_.Exception.Message) }

    $entries = @(Get-ScenarioStageEntry -Scenario $document)
    if ($entries.Count -gt $script:ScenarioMaxEntries) {
        $errors.Add("The scenario has $($entries.Count) module entries, more than 60 in all.")
    }
    foreach ($stageName in $script:ScenarioStages) {
        $stageEntries = @($entries | Where-Object { [string]::Equals($_.Stage, $stageName, [System.StringComparison]::Ordinal) })
        if ($stageEntries.Count -gt $script:ScenarioMaxStageEntries) {
            $errors.Add("Stage '$stageName' has $($stageEntries.Count) module entries, more than 30.")
        }
    }

    $seenScenarioIds = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $entries) {
        if (-not $seenScenarioIds.Add([string]$entry.Id)) {
            $errors.Add("Module '$($entry.Id)' appears in more than one stage.")
        }
    }

    if ($PSBoundParameters.ContainsKey('CatalogRoot') -and -not [string]::IsNullOrWhiteSpace($CatalogRoot)) {
        try {
            $descriptors = @(Get-ScenarioCatalogDescriptor -CatalogRoot $CatalogRoot)
            $byId = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
            foreach ($descriptor in $descriptors) { $byId[[string]$descriptor.id] = $descriptor }
            foreach ($entry in $entries) {
                if (-not $byId.ContainsKey([string]$entry.Id)) {
                    if (-not $notInCatalog.Contains([string]$entry.Id)) { $notInCatalog.Add([string]$entry.Id) }
                    continue
                }
                $descriptor = $byId[[string]$entry.Id]
                $descriptorStage = [string]$descriptor.stage
                if (-not [string]::Equals($descriptorStage, [string]$entry.Stage, [System.StringComparison]::Ordinal)) {
                    $errors.Add("Module '$($entry.Id)' belongs to the stage '$descriptorStage', not '$($entry.Stage)'.")
                }
                if ([string]::Equals([string]$descriptor.maturity, 'preview', [System.StringComparison]::Ordinal) -and (Test-ScenarioRequiredEntry -Entry $entry.Entry)) {
                    $errors.Add("Module '$($entry.Id)' is a preview module and cannot be required.")
                }
            }
        }
        catch {
            $errors.Add($_.Exception.Message)
        }
    }

    $notInCatalog.Sort([System.StringComparer]::Ordinal)
    [pscustomobject][ordered]@{
        Valid = ($errors.Count -eq 0)
        Errors = [string[]]$errors.ToArray()
        Warnings = [string[]]$warnings.ToArray()
        NotInCatalog = [string[]]$notInCatalog.ToArray()
    }
}

function Get-ScenarioTemplate {
    <#
    .SYNOPSIS
        Loads one scenario by id, or every scenario in ordinal id order.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$CatalogRoot = $script:DefaultScenarioCatalogRoot,
        [string]$Id
    )

    $scenarioRoot = Get-ScenarioScenarioRoot -CatalogRoot $CatalogRoot
    if (-not (Test-Path -LiteralPath $scenarioRoot -PathType Container)) {
        throw (New-ScenarioErrorRecord -ErrorId ScenarioNotFound -Message "The scenario catalog folder '$scenarioRoot' was not found.")
    }

    $files = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
    if ($PSBoundParameters.ContainsKey('Id')) {
        if ($Id -cnotmatch '^[a-z][a-z0-9-]{1,62}\z') {
            throw (New-ScenarioErrorRecord -ErrorId ScenarioNotFound -Message "Scenario id '$Id' is invalid.")
        }
        $path = Join-Path $scenarioRoot ($Id + '.json')
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw (New-ScenarioErrorRecord -ErrorId ScenarioNotFound -Message "Scenario '$Id' was not found.")
        }
        $files.Add([System.IO.FileInfo]::new($path))
    }
    else {
        foreach ($file in @(Get-ChildItem -LiteralPath $scenarioRoot -File -Filter '*.json')) { $files.Add($file) }
        $files.Sort([System.Comparison[System.IO.FileInfo]] { param($left, $right) [string]::CompareOrdinal($left.Name, $right.Name) })
    }

    foreach ($file in $files) {
        $text = [System.IO.File]::ReadAllText($file.FullName, $script:ScenarioUtf8)
        try {
            $duplicates = @(Get-ScenarioRawDuplicate -Text $text)
            if ($duplicates.Count -gt 0) {
                throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message @("Scenario '$($file.Name)' repeats a module id in one stage: $($duplicates -join ', ')") -Target $duplicates)
            }
            $scenario = ConvertFrom-Json -InputObject $text -Depth 100 -NoEnumerate -ErrorAction Stop
        }
        catch {
            if ($_.FullyQualifiedErrorId -ceq 'ScenarioInvalid') { throw }
            throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message "Scenario '$($file.Name)' is not valid JSON." -Target $file.FullName)
        }
        $check = Test-ScenarioTemplate -Scenario $scenario -CatalogRoot $CatalogRoot
        if (-not $check.Valid) {
            throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message $check.Errors -Target $check.Errors)
        }
        $scenario
    }
}

function Get-ScenarioExplicitEntry {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Manifest)

    $entries = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $spec = Get-ScenarioMember -InputObject $Manifest -Name 'spec'
    if (-not (Test-ScenarioObject -Value $spec)) { return $entries }

    $modules = Get-ScenarioMember -InputObject $spec -Name 'modules'
    if (Test-ScenarioObject -Value $modules) {
        foreach ($moduleId in Get-ScenarioOrdinalMemberName -InputObject $modules) {
            $entries[$moduleId] = [pscustomobject][ordered]@{ Place = 'spec.modules'; Entry = Get-ScenarioMember -InputObject $modules -Name $moduleId }
        }
    }
    $validation = Get-ScenarioMember -InputObject $spec -Name 'validation'
    if (Test-ScenarioObject -Value $validation) {
        foreach ($stageName in @('integrity', 'functional')) {
            $section = Get-ScenarioMember -InputObject $validation -Name $stageName
            if (-not (Test-ScenarioObject -Value $section)) { continue }
            foreach ($moduleId in Get-ScenarioOrdinalMemberName -InputObject $section) {
                $entries[$moduleId] = [pscustomobject][ordered]@{ Place = "spec.validation.$stageName"; Entry = Get-ScenarioMember -InputObject $section -Name $moduleId }
            }
        }
    }
    $entries
}

function Add-ScenarioObjectMember {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$InputObject,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][object]$Value
    )

    $existing = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $existing) { return $existing.Value }
    Add-Member -InputObject $InputObject -MemberType NoteProperty -Name $Name -Value $Value
    $Value
}

function Remove-ScenarioManifestEntry {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Manifest,
        [Parameter(Mandatory)][string]$Id
    )

    $spec = Get-ScenarioMember -InputObject $Manifest -Name 'spec'
    if (-not (Test-ScenarioObject -Value $spec)) { return }
    $sections = [System.Collections.Generic.List[object]]::new()
    $modules = Get-ScenarioMember -InputObject $spec -Name 'modules'
    if (Test-ScenarioObject -Value $modules) { $sections.Add($modules) }
    $validation = Get-ScenarioMember -InputObject $spec -Name 'validation'
    foreach ($stageName in @('integrity', 'functional')) {
        $section = Get-ScenarioMember -InputObject $validation -Name $stageName
        if (Test-ScenarioObject -Value $section) { $sections.Add($section) }
    }
    foreach ($section in $sections) {
        if ($section -is [System.Collections.IDictionary]) {
            if ($section.Contains($Id)) { $section.Remove($Id) }
        }
        else {
            $property = $section.PSObject.Properties[$Id]
            if ($null -ne $property) { $section.PSObject.Properties.Remove($Id) }
        }
    }
}

function Set-ScenarioManifestEntry {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Manifest,
        [Parameter(Mandatory)][object]$Item
    )

    if ([string]::Equals([string]$Item.Stage, 'scan', [System.StringComparison]::Ordinal)) { return }
    $spec = Add-ScenarioObjectMember -InputObject $Manifest -Name 'spec' -Value ([pscustomobject][ordered]@{})
    $container = $null
    if ([string]$Item.Stage -in @('integrity', 'functional')) {
        $validation = Add-ScenarioObjectMember -InputObject $spec -Name 'validation' -Value ([pscustomobject][ordered]@{})
        $container = Add-ScenarioObjectMember -InputObject $validation -Name ([string]$Item.Stage) -Value ([pscustomobject][ordered]@{})
    }
    else { $container = Add-ScenarioObjectMember -InputObject $spec -Name 'modules' -Value ([pscustomobject][ordered]@{}) }
    $copy = Copy-ScenarioObject -InputObject $Item.Entry
    $property = $container.PSObject.Properties[[string]$Item.Id]
    if ($null -ne $property) { $property.Value = $copy }
    else { Add-Member -InputObject $container -MemberType NoteProperty -Name ([string]$Item.Id) -Value $copy }
}

function ConvertTo-ScenarioPreflightMap {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()][object[]]$Result)

    $map = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($item in @($Result)) {
        if (-not (Test-ScenarioObject -Value $item)) {
            throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message 'A pre-flight result must be an object.')
        }
        $id = Get-ScenarioMember -InputObject $item -Name 'id'
        $ok = Get-ScenarioMember -InputObject $item -Name 'ok'
        if ($id -isnot [string] -or $id -cnotmatch $script:ScenarioModuleIdPattern -or $ok -isnot [bool]) {
            throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message 'A pre-flight result needs a token id and a Boolean ok member.')
        }
        if ($map.ContainsKey($id)) { throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message "Pre-flight result '$id' is listed more than once.") }
        $map[$id] = [pscustomobject][ordered]@{
            id = $id
            ok = $ok
            kind = Get-ScenarioMember -InputObject $item -Name 'kind'
            message = Get-ScenarioMember -InputObject $item -Name 'message'
            remediation = Get-ScenarioMember -InputObject $item -Name 'remediation'
        }
    }
    $map
}

function Get-ScenarioStageSelection {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowNull()][object[]]$Stage, [Parameter(Mandatory)][bool]$Given)

    if (-not $Given) { return $script:ScenarioStages }
    $requested = @($Stage | ForEach-Object { [string]$_ })
    if ($requested.Count -eq 0) { throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message 'Stage names no stage.') }
    foreach ($name in $requested) {
        if (-not $script:ScenarioStageSet.Contains($name)) {
            throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message "Stage '$name' is not one of: $($script:ScenarioStages -join ', ').")
        }
    }
    [string[]]@($script:ScenarioStages | Where-Object { $requested -ccontains $_ })
}

function Get-ScenarioState {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Option)

    $states = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Option.Entry) {
        $explicit = $Option.Explicit.ContainsKey([string]$item.Id)
        $descriptor = if ($Option.Descriptor.ContainsKey([string]$item.Id)) { $Option.Descriptor[[string]$item.Id] } else { $null }
        $reason = $null
        if (-not $Option.Applicable) { $reason = 'cell-type-not-applicable' }
        elseif ($null -eq $descriptor) { $reason = 'not-in-catalog' }
        elseif (-not [string]::Equals([string]$descriptor.status, 'available', [System.StringComparison]::Ordinal)) { $reason = "not-available:$([string]$descriptor.status)" }
        elseif (-not $explicit) {
            $licence = $descriptor.PSObject.Properties['licence']
            if ($null -ne $licence -and [string]::Equals([string]$licence.Value.class, 'customer-opt-in', [System.StringComparison]::Ordinal)) {
                $reason = 'licence-opt-in-required'
            }
        }
        if ($null -eq $reason -and $Option.Preflight.ContainsKey([string]$item.Id) -and -not [bool]$Option.Preflight[[string]$item.Id].ok) {
            $reason = 'prerequisite-unmet'
        }
        $states.Add([pscustomobject][ordered]@{
                Stage = [string]$item.Stage
                Id = [string]$item.Id
                Entry = $item.Entry
                Descriptor = $descriptor
                Explicit = $explicit
                Reason = $reason
                Apply = ($null -eq $reason)
            })
    }
    $states.ToArray()
}

function Get-ScenarioProfileMap {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Mode,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$State,
        [Parameter(Mandatory)][object]$Explicit,
        [Parameter(Mandatory)][object]$Descriptor
    )

    $map = [ordered]@{}
    foreach ($id in Get-ScenarioOrdinalMemberName -InputObject $Explicit) {
        if ($Descriptor.ContainsKey($id) -and [string]::Equals([string]$Descriptor[$id].stage, 'scan', [System.StringComparison]::Ordinal)) {
            $map[$id] = Copy-ScenarioObject -InputObject $Explicit[$id].Entry
        }
    }
    foreach ($item in $State | Where-Object { [string]::Equals($_.Stage, 'scan', [System.StringComparison]::Ordinal) -and $_.Apply }) {
        if ([string]::Equals($Mode, 'before', [System.StringComparison]::Ordinal)) { continue }
        if ([string]::Equals($Mode, 'actual', [System.StringComparison]::Ordinal) -and $item.Explicit) { continue }
        $map[[string]$item.Id] = Copy-ScenarioObject -InputObject $item.Entry
    }
    $map
}

function New-ScenarioOverlay {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Manifest,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$State,
        [Parameter(Mandatory)][string]$Mode
    )

    $copy = Copy-ScenarioObject -InputObject $Manifest
    foreach ($item in $State | Where-Object { $_.Apply }) {
        if ($item.Explicit -and [string]::Equals($Mode, 'desired', [System.StringComparison]::Ordinal)) {
            Remove-ScenarioManifestEntry -Manifest $copy -Id ([string]$item.Id)
        }
        if ($item.Explicit -and [string]::Equals($Mode, 'actual', [System.StringComparison]::Ordinal)) { continue }
        Set-ScenarioManifestEntry -Manifest $copy -Item $item
    }
    $copy
}

function New-ScenarioProfileFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary]$ProfileDocument)

    $path = Join-Path ([System.IO.Path]::GetTempPath()) ('forge-scenario-profile-' + [guid]::NewGuid().ToString('N') + '.json')
    [System.IO.File]::WriteAllText($path, (ConvertTo-ScenarioJson -InputObject $ProfileDocument -Compress) + "`n", $script:ScenarioUtf8)
    $path
}

function Resolve-ScenarioStageProfile {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Option)

    $rows = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    $profilePaths = [System.Collections.Generic.List[string]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    try {
        $beforeScan = Get-ScenarioProfileMap -Mode before -State $Option.State -Explicit $Option.Explicit -Descriptor $Option.Descriptor
        $desiredScan = Get-ScenarioProfileMap -Mode desired -State $Option.State -Explicit $Option.Explicit -Descriptor $Option.Descriptor
        $actualScan = Get-ScenarioProfileMap -Mode actual -State $Option.State -Explicit $Option.Explicit -Descriptor $Option.Descriptor
        $beforeScanPath = New-ScenarioProfileFile -ProfileDocument $beforeScan
        $desiredScanPath = New-ScenarioProfileFile -ProfileDocument $desiredScan
        $actualScanPath = New-ScenarioProfileFile -ProfileDocument $actualScan
        $profilePaths.AddRange([string[]]@($beforeScanPath, $desiredScanPath, $actualScanPath))

        foreach ($stageName in $Option.Stage) {
            $arguments = @{
                Manifest = $Option.Manifest
                CellType = $Option.CellType
                Stage = $stageName
                CatalogRoot = $Option.CatalogRoot
                WarningVariable = 'stageWarning'
                WarningAction = 'SilentlyContinue'
            }
            $desiredArguments = $arguments.Clone()
            $desiredArguments.Manifest = $Option.DesiredManifest
            $actualArguments = $arguments.Clone()
            $actualArguments.Manifest = $Option.ActualManifest
            if ([string]::Equals($stageName, 'scan', [System.StringComparison]::Ordinal)) {
                $arguments.ProfilePath = $beforeScanPath
                $desiredArguments.ProfilePath = $desiredScanPath
                $actualArguments.ProfilePath = $actualScanPath
            }
            $stageWarning = @()
            try {
                $before = @(Resolve-StageProfile @arguments)
                $desired = @(Resolve-StageProfile @desiredArguments)
                $actual = @(Resolve-StageProfile @actualArguments)
            }
            catch {
                $messages = if ($_.TargetObject -is [string[]]) { [string[]]$_.TargetObject } else { [string[]]@($_.Exception.Message) }
                throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message $messages -Target $_.TargetObject)
            }
            foreach ($warning in @($stageWarning)) { $warnings.Add([string]$warning) }
            $rows[$stageName] = [pscustomobject]@{ Before = $before; Desired = $desired; Actual = $actual }
        }
        [pscustomobject][ordered]@{ ByStage = $rows; Warnings = [string[]]$warnings.ToArray() }
    }
    finally {
        foreach ($path in $profilePaths) { if (Test-Path -LiteralPath $path -PathType Leaf) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue } }
    }
}

function Get-ScenarioRowMap {
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]]$Row)

    $map = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($item in @($Row)) { $map[[string]$item.id] = $item }
    $map
}

function Get-ScenarioRowProjection {
    [CmdletBinding()]
    param([AllowNull()][object]$Row, [string]$Source = '')

    if ($null -eq $Row) {
        return [pscustomobject][ordered]@{
            enabled = $false
            mode = $null
            required = $false
            options = [ordered]@{}
            source = 'not-in-catalog'
            reason = $null
        }
    }
    $sourceName = if (-not [string]::IsNullOrEmpty($Source)) { $Source } else { [string]$Row.source }
    [pscustomobject][ordered]@{
        enabled = [bool]$Row.enabled
        mode = if ($null -eq $Row.mode) { $null } else { [string]$Row.mode }
        required = [bool]$Row.required
        options = $Row.options
        source = $sourceName
        reason = $Row.reason
    }
}

function Test-ScenarioRowEqual {
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][object]$Left, [Parameter(Mandatory)][object]$Right)

    if ([bool]$Left.enabled -ne [bool]$Right.enabled -or [string]$Left.mode -cne [string]$Right.mode -or [bool]$Left.required -ne [bool]$Right.required) { return $false }
    (ConvertTo-ScenarioJson -InputObject $Left.options -Compress) -ceq (ConvertTo-ScenarioJson -InputObject $Right.options -Compress)
}

function Get-ScenarioDescriptorPrerequisite {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][object]$Descriptor,
        [AllowNull()][object]$Preflight,
        [Parameter(Mandatory)][bool]$Enabled
    )

    if ($null -ne $Preflight) {
        return [object[]]@([pscustomobject][ordered]@{
                id = [string]$Preflight.id
                kind = $Preflight.kind
                ok = [bool]$Preflight.ok
                message = $Preflight.message
                remediation = $Preflight.remediation
            })
    }
    if (-not $Enabled) { return [object[]]@() }
    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($prerequisite in @($Descriptor.prerequisites)) {
        $rows.Add([pscustomobject][ordered]@{
                id = [string]$prerequisite.id
                kind = [string]$prerequisite.kind
                ok = $null
                message = 'unverified'
                remediation = $null
            })
    }
    [object[]]$rows.ToArray()
}

function Get-ScenarioEstimatedCost {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Descriptor)

    $billing = $Descriptor.billing
    $model = [string]$billing.model
    [pscustomobject][ordered]@{
        model = $model
        unit = [string]$billing.unit
        notes = [string]$billing.notes
        estimate = if ([string]::Equals($model, 'none', [System.StringComparison]::Ordinal)) { 'none' } else { 'metered after run' }
    }
}

function Get-ScenarioPlanRow {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Option)

    $row = $Option.Row
    $descriptor = $Option.Descriptor[[string]$row.id]
    $preflight = if ($Option.Preflight.ContainsKey([string]$row.id)) { $Option.Preflight[[string]$row.id] } else { $null }
    $state = if ($Option.State.ContainsKey([string]$row.id)) { $Option.State[[string]$row.id] } else { $null }
    $prerequisites = @(Get-ScenarioDescriptorPrerequisite -Descriptor $descriptor -Preflight $preflight -Enabled ([bool]$row.enabled))
    $skipReason = $null
    if (-not [bool]$row.enabled) { $skipReason = 'disabled' }
    elseif (-not [string]::Equals([string]$descriptor.status, 'available', [System.StringComparison]::Ordinal)) { $skipReason = "not-available:$([string]$descriptor.status)" }
    elseif ($null -ne $preflight -and -not [bool]$preflight.ok) { $skipReason = 'prerequisite-unmet' }
    elseif ($null -ne $state -and -not $state.Apply) { $skipReason = [string]$state.Reason }
    elseif (-not [string]::IsNullOrEmpty([string]$row.reason)) { $skipReason = [string]$row.reason }
    [pscustomobject][ordered]@{
        stage = [string]$row.stage
        id = [string]$row.id
        willRun = ($null -eq $skipReason)
        skipReason = $skipReason
        mode = [string]$row.mode
        required = [bool]$row.required
        maturity = [string]$descriptor.maturity
        tier = [string]$descriptor.tier
        native = [bool]$descriptor.native
        prerequisites = [object[]]$prerequisites
        estimatedCost = Get-ScenarioEstimatedCost -Descriptor $descriptor
    }
}

function Get-ScenarioDiffRow {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Option)

    $state = $Option.State
    $beforeRow = if ($Option.Before.ContainsKey([string]$state.Id)) { $Option.Before[[string]$state.Id] } else { $null }
    $desiredRow = if ($Option.Desired.ContainsKey([string]$state.Id)) { $Option.Desired[[string]$state.Id] } else { $null }
    $actualRow = if ($Option.Actual.ContainsKey([string]$state.Id)) { $Option.Actual[[string]$state.Id] } else { $null }
    $before = Get-ScenarioRowProjection -Row $beforeRow
    $actual = Get-ScenarioRowProjection -Row $actualRow
    $desired = Get-ScenarioRowProjection -Row $desiredRow -Source scenario

    $change = ''
    $reason = $null
    $after = $actual
    if (-not $state.Apply) {
        $change = 'not-applied'
        $reason = [string]$state.Reason
        $after = $before
    }
    elseif ($state.Explicit) {
        $change = if (Test-ScenarioRowEqual -Left $before -Right $desired) { 'unchanged' } else { 'conflict' }
        if ([string]::Equals($change, 'conflict', [System.StringComparison]::Ordinal)) { $reason = 'explicit-manifest-entry' }
        $after = Get-ScenarioRowProjection -Row $beforeRow -Source manifest
    }
    elseif (-not (Test-ScenarioRowEqual -Left $before -Right $actual)) {
        $after = Get-ScenarioRowProjection -Row $actualRow -Source scenario
        if (-not [bool]$actual.enabled -and [bool]$before.enabled) { $change = 'disabled' }
        elseif ([bool]$actual.enabled -and -not [bool]$before.enabled) { $change = 'added' }
        else { $change = 'changed' }
    }
    else {
        $change = 'unchanged'
        $after = Get-ScenarioRowProjection -Row $actualRow -Source scenario
    }

    [pscustomobject][ordered]@{
        stage = [string]$state.Stage
        module = [string]$state.Id
        change = $change
        before = $before
        after = $after
        reason = $reason
    }
}

function Get-ScenarioSuggestion {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Scenario)

    $suggestions = [System.Collections.Generic.List[object]]::new()
    $defaults = Get-ScenarioMember -InputObject $Scenario -Name 'defaults'
    $schedule = Get-ScenarioMember -InputObject $defaults -Name 'schedule'
    $frequency = Get-ScenarioMember -InputObject $schedule -Name 'frequency'
    if ($null -ne $frequency) { $suggestions.Add([pscustomobject][ordered]@{ path = 'spec.schedule.frequency'; value = [string]$frequency }) }
    $restore = Get-ScenarioMember -InputObject $defaults -Name 'restore'
    $recoveryPoint = Get-ScenarioMember -InputObject $restore -Name 'recoveryPoint'
    $tier = Get-ScenarioMember -InputObject $recoveryPoint -Name 'tierPreference'
    if ($null -ne $tier) { $suggestions.Add([pscustomobject][ordered]@{ path = 'spec.restore.recoveryPoint.tierPreference'; value = [string]$tier }) }
    $suggestions.ToArray()
}

function Resolve-Scenario {
    <#
    .SYNOPSIS
        Resolves a scenario against a manifest and returns a stable diff, plan, cost summary, suggestions and warnings.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][AllowNull()][object]$Scenario,
        [Parameter(Mandatory)][AllowNull()][pscustomobject]$Manifest,
        [Parameter(Mandatory)][string]$CellType,
        [string]$CatalogRoot = $script:DefaultScenarioCatalogRoot,
        [AllowEmptyCollection()][object[]]$PreflightResults = @(),
        [string[]]$Stage
    )

    if (-not $script:ScenarioCellTypeSet.Contains($CellType)) {
        throw (New-ScenarioErrorRecord -ErrorId CellTypeUnknown -Message "Unknown CELL type '$CellType'. Valid values: $($script:ScenarioCellTypes -join ', ').")
    }
    if (-not (Test-ScenarioObject -Value $Manifest)) {
        throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message 'The manifest must be a JSON object.')
    }
    if ($Scenario -is [string] -and $Scenario -cmatch '^[a-z][a-z0-9-]{1,62}\z') {
        $Scenario = Get-ScenarioTemplate -CatalogRoot $CatalogRoot -Id $Scenario
    }
    $scenarioObject = ConvertTo-ScenarioObject -InputObject $Scenario
    $check = Test-ScenarioTemplate -Scenario $scenarioObject -CatalogRoot $CatalogRoot
    if (-not $check.Valid) { throw (New-ScenarioErrorRecord -ErrorId ScenarioInvalid -Message $check.Errors -Target $check.Errors) }

    $selectedStage = @(Get-ScenarioStageSelection -Stage $Stage -Given $PSBoundParameters.ContainsKey('Stage'))
    $descriptors = @(Get-ScenarioCatalogDescriptor -CatalogRoot $CatalogRoot)
    $descriptorById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($descriptor in $descriptors) { $descriptorById[[string]$descriptor.id] = $descriptor }
    $explicit = Get-ScenarioExplicitEntry -Manifest $Manifest
    $preflight = ConvertTo-ScenarioPreflightMap -Result $PreflightResults
    $scenarioEntries = @(Get-ScenarioStageEntry -Scenario $scenarioObject | Where-Object { $selectedStage -ccontains $_.Stage })
    $appliesTo = [string[]]@(
        foreach ($value in @(Get-ScenarioMember -InputObject $scenarioObject -Name 'appliesTo')) {
            foreach ($item in $value) { [string]$item }
        }
    )
    $applicable = $appliesTo -ccontains $CellType

    $states = @(Get-ScenarioState -Option ([pscustomobject]@{
                Entry = $scenarioEntries
                Explicit = $explicit
                Descriptor = $descriptorById
                Preflight = $preflight
                Applicable = $applicable
            }))
    $desiredManifest = New-ScenarioOverlay -Manifest $Manifest -State $states -Mode desired
    $actualManifest = New-ScenarioOverlay -Manifest $Manifest -State $states -Mode actual
    $resolved = Resolve-ScenarioStageProfile -Option ([pscustomobject]@{
            Manifest = $Manifest
            DesiredManifest = $desiredManifest
            ActualManifest = $actualManifest
            State = $states
            Explicit = $explicit
            Descriptor = $descriptorById
            CatalogRoot = $CatalogRoot
            CellType = $CellType
            Stage = $selectedStage
        })

    $stateById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($state in $states) { $stateById[[string]$state.Id] = $state }
    $diff = [System.Collections.Generic.List[object]]::new()
    foreach ($stageName in $selectedStage) {
        $stageRows = $resolved.ByStage[$stageName]
        $beforeMap = Get-ScenarioRowMap -Row $stageRows.Before
        $desiredMap = Get-ScenarioRowMap -Row $stageRows.Desired
        $actualMap = Get-ScenarioRowMap -Row $stageRows.Actual
        foreach ($state in @($states | Where-Object { [string]::Equals([string]$_.Stage, $stageName, [System.StringComparison]::Ordinal) })) {
            $diff.Add((Get-ScenarioDiffRow -Option ([pscustomobject]@{ State = $state; Before = $beforeMap; Desired = $desiredMap; Actual = $actualMap })))
        }
    }

    $planRows = [System.Collections.Generic.List[object]]::new()
    foreach ($stageName in $selectedStage) {
        foreach ($row in @($resolved.ByStage[$stageName].Actual)) {
            $planRows.Add((Get-ScenarioPlanRow -Option ([pscustomobject]@{
                        Row = $row
                        Descriptor = $descriptorById
                        Preflight = $preflight
                        State = $stateById
                    })))
        }
    }

    $warnings = [System.Collections.Generic.List[string]]::new()
    foreach ($warning in @($resolved.Warnings)) { if (-not $warnings.Contains([string]$warning)) { $warnings.Add([string]$warning) } }
    foreach ($row in @($planRows)) {
        foreach ($prerequisite in @($row.prerequisites)) {
            if ($null -eq $prerequisite.ok) {
                $warnings.Add("Module '$($row.id)' prerequisite '$($prerequisite.id)' is unverified; the drill-time pre-flight decides.")
            }
        }
    }

    $billing = [ordered]@{ episodic = 0; standing = 0; none = 0 }
    foreach ($row in @($planRows)) {
        $model = [string]$row.estimatedCost.model
        if ($billing.Contains($model)) { $billing[$model] = [int]$billing[$model] + 1 }
    }
    $warningSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($warning in $warnings) { $null = $warningSet.Add([string]$warning) }
    $warnings = [string[]]@($warningSet)
    [System.Array]::Sort($warnings, [System.StringComparer]::Ordinal)
    $summary = [pscustomobject][ordered]@{
        run = @($planRows | Where-Object { $_.willRun }).Count
        skipped = @($planRows | Where-Object { -not $_.willRun }).Count
        unverifiedPrerequisites = @($planRows | ForEach-Object { @($_.prerequisites | Where-Object { $null -eq $_.ok }) } ).Count
        notApplied = @($diff | Where-Object { [string]::Equals($_.change, 'not-applied', [System.StringComparison]::Ordinal) }).Count
        byBillingModel = [pscustomobject]$billing
    }
    $scenarioId = [string](Get-ScenarioMember -InputObject $scenarioObject -Name 'id')
    $scenarioTitle = [string](Get-ScenarioMember -InputObject $scenarioObject -Name 'title')
    [pscustomobject][ordered]@{
        schemaVersion = 1
        scenario = [pscustomobject][ordered]@{ id = $scenarioId; title = $scenarioTitle }
        cellType = $CellType
        applicable = $applicable
        diff = [object[]]$diff.ToArray()
        plan = [pscustomobject][ordered]@{ rows = [object[]]$planRows.ToArray(); summary = $summary }
        suggestions = [object[]]@(Get-ScenarioSuggestion -Scenario $scenarioObject)
        warnings = $warnings
    }
}

Export-ModuleMember -Function Get-ScenarioTemplate, Test-ScenarioTemplate, Resolve-Scenario
