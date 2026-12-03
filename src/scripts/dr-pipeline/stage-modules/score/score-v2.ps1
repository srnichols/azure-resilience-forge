#Requires -Version 7.4

<#
.SYNOPSIS
    The score-v2 stage module (stage score): the ScoreV2 result of the drill, written to score-v2-result.json.

.DESCRIPTION
    Follows the module entrypoint: -Context, -Options and -Preflight. A normal run returns one native stage-module result for the module score-v2 in the stage score. It reads
    Context.Extension.StageResults, Measured, Targets, Recommended, Weights and Gates (all six, handed over by Stage 6, which derives them with Get-ScoreV2Input and Get-MeasuredRecovery)
    and Context.ArtifactsDir, calls Get-ScoreV2 once, and writes score-v2-result.json inside ArtifactsDir only: the file is written to a temporary file in that folder, checked against
    schema/score-v2-result.schema.json (after the schema was shown not to accept an empty object) and then moved into place. The bytes are the same for the same input (UTF-8 without a byte
    order mark, line feeds, one line feed at the end). The result of the module is complete, with no finding and no measurement, and its evidence is the name of the file as artifactPath
    (the stage-result contract evidence object holds pointers to artifacts and queries only, so no hash of the file is kept). There is no scores member anywhere.

    The module is advisory by its descriptor and the profile decides whether it runs: ScoreV2 is opt-in. A value of the extension that is null or of the wrong kind (a list where a list is
    wanted, an object where an object is wanted), an ArtifactsDir that is no existing folder, and a file that does not satisfy the schema are unavailable(input-format) or, for the file,
    unavailable(engine-error); a throw inside Get-ScoreV2 is unavailable(engine-error) and the typed error name (InvalidScoreInput) is the only text of it that reaches the result, in one
        finding of severity info (an error with no typed name gets a fixed text). The module never creates the artifacts folder, never throws, and no message, value, path or id of the input
        reaches its result. It takes no option: an option that is given is unavailable(customer-config).

    -WhatIf. The module writes one file, and the answer is the one that the collectors give: Stage 6 never runs a module under -WhatIf (it runs no flow at all), so the common
    parameter is accepted and this script does not look at it. It makes no ShouldProcess call; the suppression below is the one that rto-collector.ps1 and defender-ti.ps1 carry.

.PARAMETER Context
    The stage context (New-StageContext) of the second call of Stage 6. Extension and ArtifactsDir are read.

.PARAMETER Options
    None: the options schema of the descriptor is closed and empty.

.PARAMETER Preflight
    Returns the prerequisite rows, which are none, and does nothing else.

.EXAMPLE
    & ./score-v2.ps1 -Context $context -Options @{}
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSShouldProcess', '')]
[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][pscustomobject]$Context,
    [hashtable]$Options = @{},
    [switch]$Preflight
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Plain imports without a forced reload: a test that mocks a function of a module keeps its mock.
$libDir = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'lib'
$schemaPath = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'schema' 'score-v2-result.schema.json'
Import-Module (Join-Path $libDir 'StageModule.Common.psm1')
Import-Module (Join-Path $libDir 'ScoreV2.psm1')

$moduleId = 'score-v2'
$fileName = 'score-v2-result.json'

function Test-ScoreModuleRecord {
    # A record: a dictionary or a custom object (what ConvertFrom-Json makes).
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $false }
    if ($Value -is [System.Collections.IDictionary]) { return $true }
    $Value.PSObject.BaseObject -is [System.Management.Automation.PSCustomObject]
}

function Get-ScoreModuleMember {
    # The value of the member of exactly this name, or $null when it is absent. A list value stays a list, so call this without @().
    param([Parameter(Mandatory)][object]$Record, [Parameter(Mandatory)][string]$Name)

    if ($Record -is [System.Collections.IDictionary]) {
        foreach ($key in $Record.Keys) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::Ordinal)) { return , $Record[$key] }
        }
        return $null
    }
    foreach ($property in $Record.PSObject.Properties) {
        if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { return , $property.Value }
    }
    $null
}

function Get-ScoreModuleInput {
    # The six values of the extension, each of the kind that Get-ScoreV2 takes (a list, a record), or $null when one is missing or of another kind.
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $property = $Context.PSObject.Properties['Extension']
    if ($null -eq $property -or -not (Test-ScoreModuleRecord -Value $property.Value)) { return $null }
    $extension = $property.Value
    $kind = [ordered]@{ StageResults = 'list'; Measured = 'record'; Targets = 'list'; Recommended = 'list'; Weights = 'record'; Gates = 'list' }
    $values = [ordered]@{}
    foreach ($name in $kind.Keys) {
        $value = Get-ScoreModuleMember -Record $extension -Name $name
        if ($null -eq $value) { return $null }
        if ([string]::Equals($kind[$name], 'list', [System.StringComparison]::Ordinal)) { if ($value -isnot [System.Collections.IList]) { return $null } }
        elseif (-not (Test-ScoreModuleRecord -Value $value)) { return $null }
        $values[$name] = $value
    }
    $values
}

function Get-ScoreModuleFolder {
    # The artifacts folder of the context when it is the full path of a folder that exists, else $null. The folder is never created here.
    param([Parameter(Mandatory)][pscustomobject]$Context)

    $property = $Context.PSObject.Properties['ArtifactsDir']
    if ($null -eq $property -or $property.Value -isnot [string] -or $property.Value.Length -eq 0) { return $null }
    try {
        if (-not [System.IO.Path]::IsPathFullyQualified($property.Value)) { return $null }
        $full = [System.IO.Path]::GetFullPath($property.Value)
        if (-not [System.IO.Directory]::Exists($full)) { return $null }
        $full
    }
    catch { $null }
}

function Get-ScoreEngineFinding {
    # The one info finding of an error of the engine. The title names the typed error when the error is one (the engine throws InvalidScoreInput and nothing else) and holds no other text of any error.
    param([AllowNull()][string]$ErrorId)

    $title = 'The ScoreV2 engine failed with an error that has no typed name'
    if ([string]::Equals($ErrorId, 'InvalidScoreInput', [System.StringComparison]::Ordinal)) { $title = 'The ScoreV2 engine refused its input: InvalidScoreInput' }
    @{ id = 'score-v2-engine-error'; severity = 'info'; category = 'configuration'; title = $title }
}

function Get-ScoreModuleResult {
    # One result of the module: complete with the file as its evidence, or unavailable with a reason (and, for an error of the engine, the finding of Get-ScoreEngineFinding).
    param(
        [Parameter(Mandatory)][datetime]$Started,
        [Parameter(Mandatory)][ValidateSet('complete', 'unavailable', IgnoreCase = $false)][string]$State,
        [string]$Reason,
        [object]$Finding
    )

    $argument = @{
        Stage         = 'score'
        ModuleId      = $moduleId
        ModuleVersion = '1.0.0'
        ModuleClass   = 'score-engine'
        Maturity      = 'ga'
        StartedAt     = $Started
        CompletedAt   = [datetime]::UtcNow
        CoverageState = $State
    }
    if ([string]::Equals($State, 'complete', [System.StringComparison]::Ordinal)) {
        $argument['Scope'] = @{ unit = 'result'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
        $argument['ArtifactPath'] = $fileName
    }
    else {
        $argument['Reason'] = $Reason
        if ($null -ne $Finding) { $argument['Finding'] = @($Finding) }
    }
    New-StageModuleResult @argument
}

function Write-ScoreModuleFile {
    # Writes the text to the file of the folder through a temporary file of the same folder, after the schema accepted it. Returns $true when the file is in place.
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][string]$Schema)

    $target = [System.IO.Path]::Combine($Folder, $fileName)
    $parent = [System.IO.Path]::GetDirectoryName([System.IO.Path]::GetFullPath($target))
    if (-not [string]::Equals([System.IO.Path]::TrimEndingDirectorySeparator($parent), [System.IO.Path]::TrimEndingDirectorySeparator($Folder), [System.StringComparison]::Ordinal)) { return $false }
    # Test-Json says yes to every input when it cannot parse its schema, so a schema that accepts an empty object is refused before it is used.
    if (Test-Json -Json '{}' -Schema $Schema -ErrorAction SilentlyContinue) { return $false }
    if (-not (Test-Json -Json $Text -Schema $Schema -ErrorAction SilentlyContinue)) { return $false }
    $temporary = [System.IO.Path]::Combine($Folder, "$fileName.$([guid]::NewGuid().ToString('N')).tmp")
    try {
        [System.IO.File]::WriteAllText($temporary, $Text, [System.Text.UTF8Encoding]::new($false))
        [System.IO.File]::Move($temporary, $target, $true)
    }
    finally { if ([System.IO.File]::Exists($temporary)) { [System.IO.File]::Delete($temporary) } }
    $true
}

if ($Preflight) { return }

$started = [datetime]::UtcNow
try {
    if ($Options.Count -gt 0) { return (Get-ScoreModuleResult -Started $started -State 'unavailable' -Reason 'customer-config') }
    $given = Get-ScoreModuleInput -Context $Context
    $folder = Get-ScoreModuleFolder -Context $Context
    if ($null -eq $given -or $null -eq $folder) { return (Get-ScoreModuleResult -Started $started -State 'unavailable' -Reason 'input-format') }

    $score = $null
    try { $score = Get-ScoreV2 -StageResults $given['StageResults'] -Measurements $given['Measured'] -Targets $given['Targets'] -Recommended $given['Recommended'] -Weights $given['Weights'] -Gates $given['Gates'] }
    catch { return (Get-ScoreModuleResult -Started $started -State 'unavailable' -Reason 'engine-error' -Finding (Get-ScoreEngineFinding -ErrorId ([string]$_.FullyQualifiedErrorId))) }

    $text = (ConvertTo-Json -InputObject $score -Depth 30) -replace "`r`n", "`n"
    if (-not (Write-ScoreModuleFile -Folder $folder -Text ($text + "`n") -Schema ([System.IO.File]::ReadAllText($schemaPath, [System.Text.UTF8Encoding]::new($false, $true))))) {
        return (Get-ScoreModuleResult -Started $started -State 'unavailable' -Reason 'engine-error')
    }
    return (Get-ScoreModuleResult -Started $started -State 'complete')
}
catch { return (Get-ScoreModuleResult -Started $started -State 'unavailable' -Reason 'engine-error') }
