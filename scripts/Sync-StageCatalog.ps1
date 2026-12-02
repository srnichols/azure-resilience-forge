#Requires -Version 7.4

<#
.SYNOPSIS
    Copies the stage-module descriptors and the scenario templates into the control plane, or with -Check verifies that the copies are current.

.DESCRIPTION
    The descriptors in src/manifests/catalog/stage-modules (one folder for each stage, and the canonical registry beside them) and the scenario
    templates in src/manifests/catalog/scenarios are the source of truth. The control plane image is built from
    src/control-plane, which cannot see src/manifests, so the control plane ships a copy of each under
    src/control-plane/src/Forge.ControlPlane/Catalog/stage-modules and .../Catalog/scenarios (the same pattern as Sync-ScanCatalog.ps1).
    This script is the only writer of the two copies: never edit a file in one by hand. A change to a descriptor or a scenario is followed
    by a run of this script and a commit of the copies; StageCatalogParityTests and -Check fail until it is.

    Only .json files are compared, copied and removed. The stage modules are read at any depth (the folder of a stage and the registry at the root of
    the folder), the scenarios at the top level of their folder only. The two destination folders belong to this script: a .json file in one that is
    not at the source is removed, and so is a folder that this leaves empty (use -WhatIf to preview). A file of another type is never touched. A copy
    is made byte for byte, line endings and a byte order mark included, and a file that is already identical is left alone, so the build does not copy
    it again. A source folder that does not exist, or that holds no .json file, is refused before anything is written, so a wrong path cannot empty a
    copy.

    With -Check nothing is written. It prints one line for each file that differs, is missing from the destination or is extra there
    ("differs: stage-modules/protect/a.json", "missing: scenarios/b.json", "extra: stage-modules/c.json": the files of the stage modules, then those
    of the scenarios, in each the files of the source in ordinal order and then the extra ones) and exits 1 when there is any, and 0 when both copies
    are current.
.PARAMETER StageModulesSource
    The folder of the stage-module descriptors. Defaults to src/manifests/catalog/stage-modules.
.PARAMETER StageModulesDestination
    The folder of the copy. Defaults to src/control-plane/src/Forge.ControlPlane/Catalog/stage-modules.
.PARAMETER ScenariosSource
    The folder of the scenario templates. Defaults to src/manifests/catalog/scenarios.
.PARAMETER ScenariosDestination
    The folder of the copy. Defaults to src/control-plane/src/Forge.ControlPlane/Catalog/scenarios.
.PARAMETER Check
    Verify instead of copy: write nothing, list the differences, exit 0 (current) or 1 (drift).
.EXAMPLE
    ./scripts/Sync-StageCatalog.ps1
    # Brings the control plane's two copies up to date after a descriptor or a scenario changed.
.EXAMPLE
    ./scripts/Sync-StageCatalog.ps1 -Check
    # Exits 0 when both copies are identical to their sources, 1 (and lists the files) otherwise.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateNotNullOrEmpty()]
    [string]$StageModulesSource = (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'src/manifests/catalog/stage-modules'),

    [ValidateNotNullOrEmpty()]
    [string]$StageModulesDestination = (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'src/control-plane/src/Forge.ControlPlane/Catalog/stage-modules'),

    [ValidateNotNullOrEmpty()]
    [string]$ScenariosSource = (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'src/manifests/catalog/scenarios'),

    [ValidateNotNullOrEmpty()]
    [string]$ScenariosDestination = (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'src/control-plane/src/Forge.ControlPlane/Catalog/scenarios'),

    [switch]$Check
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Relative path (with forward slashes) to SHA-256 of every .json file of a folder, at any depth with -Recurse; an absent folder holds none.
function Get-JsonFileHash {
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, string]])]
    param(
        [Parameter(Mandatory)][string]$Folder,
        [switch]$Recurse
    )

    $map = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    if (Test-Path -LiteralPath $Folder -PathType Container) {
        foreach ($file in Get-ChildItem -LiteralPath $Folder -File -Recurse:$Recurse.IsPresent) {
            if ([string]::Equals($file.Extension, '.json', [System.StringComparison]::OrdinalIgnoreCase)) {
                $relative = [System.IO.Path]::GetRelativePath($Folder, $file.FullName).Replace('\', '/')
                $map.Add($relative, (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)
            }
        }
    }
    # The comma keeps the dictionary whole instead of letting the pipeline enumerate it.
    , $map
}

function Get-OrdinalSortedName {
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][System.Collections.Generic.Dictionary[string, string]]$Map)

    $names = [string[]]@($Map.Keys)
    [System.Array]::Sort($names, [System.StringComparer]::Ordinal)
    , $names
}

# The path of a file of a copy, normalized: a name with forward slashes becomes a path of the platform.
function Get-CopyPath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Folder,
        [Parameter(Mandatory)][string]$Name
    )

    [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($Folder, $Name))
}

# Removes the folders that a removed file left empty, up to (and never including) the root of the copy.
function Remove-EmptyParent {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Root
    )

    $rootFull = [System.IO.Path]::TrimEndingDirectorySeparator([System.IO.Path]::GetFullPath($Root))
    $parent = [System.IO.Path]::GetDirectoryName($Path)
    while (-not [string]::IsNullOrEmpty($parent) -and -not [string]::Equals([System.IO.Path]::TrimEndingDirectorySeparator($parent), $rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        if (-not (Test-Path -LiteralPath $parent -PathType Container)) { break }
        if ($null -ne (Get-ChildItem -LiteralPath $parent -Force | Select-Object -First 1)) { break }
        if ($PSCmdlet.ShouldProcess($parent, 'Remove a folder that is now empty')) { Remove-Item -LiteralPath $parent }
        $parent = [System.IO.Path]::GetDirectoryName($parent)
    }
}

# One copy: the stage modules (at any depth) or the scenarios (top level).
function Get-CopyPlan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$SourcePath,
        [Parameter(Mandatory)][string]$DestinationPath,
        [switch]$Recurse
    )

    $fromHash = Get-JsonFileHash -Folder $SourcePath -Recurse:$Recurse.IsPresent
    $toHash = Get-JsonFileHash -Folder $DestinationPath -Recurse:$Recurse.IsPresent
    [pscustomobject]@{
        Label = $Label
        SourcePath = $SourcePath
        DestinationPath = $DestinationPath
        FromHash = $fromHash
        ToHash = $toHash
        SourceName = Get-OrdinalSortedName -Map $fromHash
        DestinationName = Get-OrdinalSortedName -Map $toHash
    }
}

# .NET calls resolve a relative path against the process directory, not the PowerShell location, so resolve first.
$resolved = @(
    @{ Label = 'stage-modules'; Noun = 'stage-module'; Source = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($StageModulesSource); Destination = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($StageModulesDestination); Recurse = $true }
    @{ Label = 'scenarios'; Noun = 'scenario'; Source = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($ScenariosSource); Destination = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($ScenariosDestination); Recurse = $false }
)

# Both sources are judged before anything is written, so a wrong path cannot empty a copy or leave one half done.
$plans = foreach ($item in $resolved) {
    if (-not (Test-Path -LiteralPath $item.Source -PathType Container)) {
        throw "Source folder not found: $($item.Source)"
    }
    $plan = Get-CopyPlan -Label $item.Label -SourcePath $item.Source -DestinationPath $item.Destination -Recurse:$item.Recurse
    if ($plan.FromHash.Count -eq 0) {
        throw "The $($item.Noun) source folder holds no file (*.json): $($item.Source)"
    }
    $plan
}

if ($Check) {
    $difference = [System.Collections.Generic.List[string]]::new()
    foreach ($plan in $plans) {
        foreach ($name in $plan.SourceName) {
            if (-not $plan.ToHash.ContainsKey($name)) { $difference.Add("missing: $($plan.Label)/$name") }
            elseif (-not [string]::Equals($plan.ToHash[$name], $plan.FromHash[$name], [System.StringComparison]::Ordinal)) { $difference.Add("differs: $($plan.Label)/$name") }
        }
        foreach ($name in $plan.DestinationName) {
            if (-not $plan.FromHash.ContainsKey($name)) { $difference.Add("extra: $($plan.Label)/$name") }
        }
    }
    foreach ($line in $difference) { Write-Output $line }
    if ($difference.Count -gt 0) { exit 1 }
    exit 0
}

foreach ($plan in $plans) {
    foreach ($name in $plan.SourceName) {
        # An identical file keeps its time stamp, so the build does not copy it again for nothing.
        if ($plan.ToHash.ContainsKey($name) -and [string]::Equals($plan.ToHash[$name], $plan.FromHash[$name], [System.StringComparison]::Ordinal)) { continue }
        $target = Get-CopyPath -Folder $plan.DestinationPath -Name $name
        if ($PSCmdlet.ShouldProcess($target, 'Copy the file')) {
            $null = [System.IO.Directory]::CreateDirectory([System.IO.Path]::GetDirectoryName($target))
            [System.IO.File]::Copy((Get-CopyPath -Folder $plan.SourcePath -Name $name), $target, $true)
            Write-Verbose "Copied $($plan.Label)/$name"
        }
    }
    foreach ($name in $plan.DestinationName) {
        if (-not $plan.FromHash.ContainsKey($name)) {
            $stale = Get-CopyPath -Folder $plan.DestinationPath -Name $name
            if ($PSCmdlet.ShouldProcess($stale, 'Remove a file that is no longer at the source')) {
                Remove-Item -LiteralPath $stale
                Write-Verbose "Removed $($plan.Label)/$name"
                Remove-EmptyParent -Path $stale -Root $plan.DestinationPath
            }
        }
    }
}
