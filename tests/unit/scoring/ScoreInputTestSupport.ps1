#Requires -Version 7.4

# Helpers of the ScoreInput*.Tests.ps1 files. Dot-source this file from a BeforeAll block; it is not a module, it runs nothing when it is loaded and it sets no strict mode.
# Every noun starts with ScoreInput so that no name meets a name of another support file in the one Pester process that CI runs.

$script:ScoreInputSupportRoot = $PSScriptRoot
$script:ScoreInputCellTypes = @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')

# ---- where things are, and loading the module ----

function Get-ScoreInputRepoRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    (Resolve-Path -LiteralPath (Join-Path $script:ScoreInputSupportRoot '..' '..' '..')).Path
}

function Get-ScoreInputModulePath {
    # The module under test: the copy that FORGE_SCOREINPUT_MODULE names (a mutant of the campaign) or the repository's.
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $override = [System.Environment]::GetEnvironmentVariable('FORGE_SCOREINPUT_MODULE')
    if (-not [string]::IsNullOrWhiteSpace($override)) { return $override }
    Join-Path (Get-ScoreInputRepoRoot) 'src' 'scripts' 'dr-pipeline' 'lib' 'ScoreInput.psm1'
}

function Import-ScoreInputModule {
    # Plain import of the module; a copy named by FORGE_SCOREINPUT_MODULE is a mutant and is imported with -Force. What was loaded before is recorded, so that Remove-ScoreInputModule takes away
    # only what this call loaded.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $before = @(Get-Module -All -Name 'ScoreInput' | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Path = $_.Path } })
    $path = Get-ScoreInputModulePath
    $mutant = -not [string]::IsNullOrWhiteSpace([System.Environment]::GetEnvironmentVariable('FORGE_SCOREINPUT_MODULE'))
    if ($mutant) { Import-Module -Name $path -Force -ErrorAction Stop }
    else { Import-Module -Name $path -ErrorAction Stop }
    [pscustomobject]@{ Path = $path; Before = $before; Mutant = $mutant }
}

function Remove-ScoreInputModule {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    if (@($State.Before).Count -eq 0) { Remove-Module -Name 'ScoreInput' -Force -ErrorAction SilentlyContinue }
}

function Get-ScoreInputThrown {
    # The ErrorRecord that a call throws, or $null when it throws nothing.
    [CmdletBinding()]
    param([Parameter(Mandatory)][scriptblock]$Call)

    try { & $Call } catch { return $_ }
    $null
}

# ---- made-up inputs ----

function Get-ScoreInputResult {
    # One module result in the members that the engine reads (a stage-module result, abridged); -Engine makes a scan result (an engine id and no stage).
    [CmdletBinding()]
    param(
        [string]$Stage = 'scan',
        [Parameter(Mandatory)][string]$Id,
        [switch]$Engine,
        [string]$State = 'complete',
        [string[]]$Severity = @(),
        [object]$Scores
    )

    $findings = [object[]]@($Severity | ForEach-Object { @{ id = "f-$_"; severity = $_; category = 'posture'; title = 'A made-up finding' } })
    $result = @{ mode = 'advisory'; required = $false; coverage = @{ state = $State; fraction = 1.0 }; findings = $findings }
    if ($Engine) { $result['engine'] = @{ id = $Id } }
    else { $result['stage'] = $Stage; $result['module'] = @{ id = $Id } }
    if ($PSBoundParameters.ContainsKey('Scores')) { $result['scores'] = $Scores }
    $result
}

function Get-ScoreInputRecordEntry {
    # One entry of -Records: the stage and a record with the members that the caller names (module results, engines, a scores object, a gate outcome).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Stage,
        [object[]]$ModuleResult,
        [object[]]$Engine,
        [object]$Scores,
        [object]$GateOutcome,
        [object]$Data
    )

    $record = [ordered]@{ schemaVersion = '2.0'; runId = 'dr-20261111-5ba5e001'; status = 'success' }
    if ($PSBoundParameters.ContainsKey('Scores')) { $record['scores'] = $Scores }
    if ($PSBoundParameters.ContainsKey('Data')) { $record['data'] = $Data }
    if ($PSBoundParameters.ContainsKey('GateOutcome')) { $record['data'] = @{ gate = @{ outcome = $GateOutcome; reasons = @() } } }
    if ($PSBoundParameters.ContainsKey('ModuleResult')) { $record['moduleResults'] = [object[]]@($ModuleResult) }
    if ($PSBoundParameters.ContainsKey('Engine')) { $record['engines'] = [object[]]@($Engine) }
    @{ Stage = $Stage; Record = $record }
}

function Get-ScoreInputDescriptor {
    # A descriptor in the members that the builder reads: id, stage, class, weight and defaults.byCellType.<type>.enabled, true for the CELL types of -RecommendedFor.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Stage,
        [string]$Class = 'metrics-collector',
        [object]$Weight = 1,
        [switch]$NoWeight,
        [string[]]$RecommendedFor = @()
    )

    $byCellType = [ordered]@{}
    foreach ($type in $script:ScoreInputCellTypes) { $byCellType[$type] = @{ enabled = ($type -cin $RecommendedFor); mode = 'advisory'; required = $false } }
    $descriptor = [ordered]@{ id = $Id; stage = $Stage; class = $Class }
    if (-not $NoWeight) { $descriptor['weight'] = $Weight }
    $descriptor['defaults'] = @{ byCellType = $byCellType }
    $descriptor
}

function Get-ScoreInputRow {
    # A row of the resolved profile in the members that the builder reads.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][string]$Stage,
        [object]$Enabled = $true,
        [object]$Recommended,
        [object]$Weight,
        [string]$Class
    )

    $row = [ordered]@{ id = $Id; stage = $Stage; enabled = $Enabled; mode = 'advisory'; required = $false }
    if ($PSBoundParameters.ContainsKey('Recommended')) { $row['recommended'] = $Recommended }
    if ($PSBoundParameters.ContainsKey('Weight')) { $row['weight'] = $Weight }
    if ($PSBoundParameters.ContainsKey('Class')) { $row['class'] = $Class }
    $row
}

function Get-ScoreInputPool {
    # The object that Invoke-StageModules returns, abridged to the members that the builder reads.
    [CmdletBinding()]
    param([object[]]$Result = @(), [object]$GateOutcome)

    $pool = [ordered]@{ results = [object[]]@($Result); coverage = @{ recommended = @(); incomplete = @(); requiredIncomplete = @() } }
    if ($PSBoundParameters.ContainsKey('GateOutcome')) { $pool['gate'] = @{ outcome = $GateOutcome; reasons = @() } }
    $pool['diagnostics'] = [object[]]@()
    $pool
}

function ConvertTo-ScoreInputCanonical {
    # A copy of a value in which every dictionary and every object has its members in the ordinal order of their names: the order of the members of a result that the builder hands on as it
    # got it is no fact of the output. A list keeps its order. The list is handed back as the one value it is, so call this by plain assignment, never through @( ) or a pipe.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value -or $Value -is [string] -or $Value -is [System.ValueType]) { return $Value }
    if ($Value -is [System.Collections.IDictionary]) {
        $names = [string[]]@($Value.Keys)
        [array]::Sort($names, [System.StringComparer]::Ordinal)
        $copy = [ordered]@{}
        foreach ($name in $names) { $copy[$name] = ConvertTo-ScoreInputCanonical -Value $Value[$name] }
        return $copy
    }
    if ($Value -is [System.Collections.IList]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) { $items.Add((ConvertTo-ScoreInputCanonical -Value $item)) }
        return , $items.ToArray()
    }
    $members = [ordered]@{}
    foreach ($property in $Value.PSObject.Properties) { $members[$property.Name] = $property.Value }
    ConvertTo-ScoreInputCanonical -Value $members
}

function ConvertTo-ScoreInputText {
    # A value as compact JSON, for comparing two outputs; -Sorted puts the members of every dictionary and object in the ordinal order first.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value, [switch]$Sorted)

    $shown = $Value
    if ($Sorted) { $shown = ConvertTo-ScoreInputCanonical -Value $Value }
    ConvertTo-Json -InputObject $shown -Depth 30 -Compress
}
