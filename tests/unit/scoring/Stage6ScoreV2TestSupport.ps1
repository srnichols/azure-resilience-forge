#Requires -Version 7.4

# Helpers of the unit tests of the two score stage modules, target-comparison.ps1 and score-v2.ps1. Dot-source this file from a BeforeAll block; it is not a module, it runs nothing when it is loaded and it sets no strict mode.
# Every noun starts with Stage6 so that no name meets a name of another support file in the one Pester process that CI runs.

$script:Stage6SupportRoot = $PSScriptRoot
$script:Stage6RunId = 'dr-20261111-5ba5e001'
$script:Stage6Subscription = '00000000-0000-0000-0000-000000000000'
$script:Stage6ModuleLibraryName = @('ScanJson', 'ScanEngine.Common', 'StageModule.Common', 'StageProfile', 'StageOrchestrator', 'DrPipeline.Common', 'MeasuredRecovery', 'ScoreV2', 'ScoreInput')

function Get-Stage6RepoRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    (Resolve-Path -LiteralPath (Join-Path $script:Stage6SupportRoot '..' '..' '..')).Path
}

function Get-Stage6ModuleScriptPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Id)

    Join-Path (Get-Stage6RepoRoot) 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' "$Id.ps1"
}

function Get-Stage6ModuleDescriptorPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Id)

    Join-Path (Get-Stage6RepoRoot) 'src' 'manifests' 'catalog' 'stage-modules' 'score' "$Id.json"
}

function Import-Stage6ModuleLibrary {
    # Plain imports of the repository copies, the libraries first (a library that is already loaded stays the loaded one). The record says which of the names were loaded before this call, so that
    # Remove-Stage6ModuleLibrary can leave them alone.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $before = @(Get-Module -All | ForEach-Object { $_.Name })
    foreach ($name in $script:Stage6ModuleLibraryName) { Import-Module -Name (Join-Path (Get-Stage6RepoRoot) 'src' 'scripts' 'dr-pipeline' 'lib' "$name.psm1") -ErrorAction Stop }
    [pscustomobject]@{ Before = $before; Name = $script:Stage6ModuleLibraryName }
}

function Remove-Stage6ModuleLibrary {
    # Removes only the modules that the matching import added: a module that was loaded before it belongs to whoever loaded it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    $added = @($State.Name | Where-Object { $_ -notin $State.Before })
    [array]::Reverse($added)
    foreach ($name in $added) { Get-Module -Name $name | Remove-Module -Force -ErrorAction SilentlyContinue }
}

function Get-Stage6ModuleTree {
    # The syntax tree of an entrypoint; throws when the script does not parse.
    [CmdletBinding()]
    [OutputType([System.Management.Automation.Language.ScriptBlockAst])]
    param([Parameter(Mandatory)][string]$Id)

    $problem = $null
    $tree = [System.Management.Automation.Language.Parser]::ParseFile((Get-Stage6ModuleScriptPath -Id $Id), [ref]$null, [ref]$problem)
    if (@($problem).Count -gt 0) { throw "the script $Id does not parse" }
    $tree
}

function New-Stage6ModuleContext {
    # A context that New-StageContext builds (never by hand) for the stage score. -Extension carries the six values of the second call of Stage 6; without it the six are null, as in the pool call.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([hashtable]$Extension = $null, [Parameter(Mandatory)][string]$ArtifactsDir)

    $base = "/subscriptions/$script:Stage6Subscription/resourceGroups/rg-twin/providers"
    $arguments = @{
        Stage          = 'score'
        RunId          = 'entry-001'
        SubscriptionId = $script:Stage6Subscription
        Region         = 'westus3'
        SourceCellRg   = 'rg-source'
        TwinRg         = 'rg-twin'
        CellType       = 'validation-twin'
        Stage1Result   = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "$base/Microsoft.Network/virtualNetworks/vnet-entry" } } }
        ArtifactsDir   = $ArtifactsDir
    }
    if ($null -ne $Extension) { $arguments['Extension'] = $Extension }
    New-StageContext @arguments
}

function New-Stage6ComparisonRow {
    # One row of the comparison of a measured-recovery object, in the members and the order that Get-MeasuredRecovery writes. A missed or met row holds a value; an unknown row holds none and a reason.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [string]$Workload = 'drill',
        [ValidateSet('rto', 'rpo')][string]$Metric = 'rto',
        [Parameter(Mandatory)][ValidateSet('met', 'missed', 'unknown')][string]$Verdict,
        [double]$ValueSeconds = 900,
        [double]$TargetSeconds = 1800,
        [string]$Source = 'platform',
        [string]$Confidence = 'high',
        [string]$Reason = 'not-measured'
    )

    $row = [ordered]@{ workload = $Workload; metric = $Metric; basis = $(if ($Metric -ceq 'rto') { 'rto-app' } else { 'rpo' }); targetSeconds = $TargetSeconds }
    $row['valueSeconds'] = $(if ($Verdict -ceq 'unknown') { $null } else { $ValueSeconds })
    $row['verdict'] = $Verdict
    if ($Verdict -ceq 'unknown') { $row['reason'] = $Reason }
    $row['source'] = $(if ($Verdict -ceq 'unknown') { 'none' } else { $Source })
    $row['confidence'] = $(if ($Verdict -ceq 'unknown') { 'none' } else { $Confidence })
    $row['bound'] = $(if ($Verdict -ceq 'unknown') { 'none' } else { 'exact' })
    [pscustomobject]$row
}

function New-Stage6MeasuredObject {
    # A measured-recovery object (what Get-MeasuredRecovery returns, as an object) whose comparison holds the given rows; the clocks are made up and only the comparison is read by target-comparison.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]]$Row = @())

    $none = [pscustomobject][ordered]@{ valueSeconds = $null; source = 'none'; confidence = 'none'; bound = 'none'; reason = 'not-measured' }
    [pscustomobject][ordered]@{
        schemaVersion = '1.0'
        t0            = $null
        clocks        = [pscustomobject][ordered]@{ rtoData = $none; rtoApp = $none; rpo = $none }
        comparison    = [object[]]@($Row)
        drill         = [pscustomobject][ordered]@{ rto = $null; rpo = $null }
    }
}

function Get-Stage6ModuleStageResult {
    # The seven module results of a drill in the members that the engine reads (a stage-module result, abridged), all complete and with no finding unless -Severity gives severities for malware-scan.
    # The list is handed back as the one value it is, so call this by plain assignment, never through @( ) or a pipe.
    [CmdletBinding()]
    param([string[]]$Severity = @())

    $make = {
        param([string]$Stage, [string]$Id, [string[]]$Level)
        @{
            stage    = $Stage; module = @{ id = $Id }; mode = 'advisory'; required = $false; coverage = @{ state = 'complete'; fraction = 1.0 }
            findings = [object[]]@($Level | ForEach-Object { @{ id = "f-$_"; severity = $_; category = 'posture'; title = 'A made-up finding' } })
        }
    }
    , @(
        (& $make 'restore' 'restore-provider' @())
        (& $make 'integrity' 'integrity-check' @())
        (& $make 'protect' 'protection-posture' @())
        (& $make 'deploy' 'twin-builder' @())
        (& $make 'functional' 'functional-probes' @())
        (& $make 'scan' 'malware-scan' $Severity)
        (& $make 'scan' 'posture-scan' @())
    )
}

function Get-Stage6ModuleExtension {
    # The six values of Context.Extension of the second call of Stage 6, made up and valid: the seven standard results, the measured-recovery object of the rows, no target, nothing recommended, no weight and
    # no gate. -Override replaces members by name (a null stays a null).
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowEmptyCollection()][object[]]$ComparisonRow = @(), [hashtable]$Override = @{})

    $extension = @{
        StageResults = (Get-Stage6ModuleStageResult)
        Measured     = (New-Stage6MeasuredObject -Row $ComparisonRow)
        Targets      = [object[]]@()
        Recommended  = [object[]]@()
        Weights      = @{}
        Gates        = [object[]]@()
    }
    foreach ($name in $Override.Keys) { $extension[$name] = $Override[$name] }
    $extension
}

function Invoke-Stage6Module {
    # Runs the entrypoint of a module with the context and the options, and any other argument in -Extra (Preflight, WhatIf).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Id,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable]$Option = @{},
        [hashtable]$Extra = @{}
    )

    $argument = @{ Context = $Context; Options = $Option }
    foreach ($name in $Extra.Keys) { $argument[$name] = $Extra[$name] }
    & (Get-Stage6ModuleScriptPath -Id $Id) @argument
}

function Get-Stage6FileState {
    # The names, the sizes and the hashes of the files of a folder (and of every folder below it), for a before-and-after comparison; an empty list when the folder does not exist.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][string]$Folder)

    if (-not (Test-Path -LiteralPath $Folder -PathType Container)) { return [string[]]@() }
    [string[]]@(Get-ChildItem -LiteralPath $Folder -Recurse -Force | Sort-Object -Property FullName | ForEach-Object {
            if ($_.PSIsContainer) { 'D ' + $_.FullName.Substring($Folder.Length) }
            else { 'F ' + $_.FullName.Substring($Folder.Length) + ' ' + (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }
        })
}
