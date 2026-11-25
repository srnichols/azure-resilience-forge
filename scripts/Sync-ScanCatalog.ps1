#Requires -Version 7.4

<#
.SYNOPSIS
    Copies the scan engine descriptors into the control plane, or with -Check verifies that the copy is current.

.DESCRIPTION
    The descriptors in src/manifests/catalog/scan-engines are the source of truth. The control plane image
    is built from src/control-plane, which cannot see src/manifests, so the control plane ships a copy under
    src/control-plane/src/Forge.ControlPlane/Catalog/scan-engines. This script is the only writer of that
    copy: never edit a file in it by hand. A descriptor change is followed by a run of this script and a commit
    of the copy; ScanCatalogParityTests and -Check fail until it is.

    Only .json files are compared, copied and removed, and the destination folder belongs to this script: a .json file in it
    that is not at the source is removed (use -WhatIf to preview). The copy is made byte for byte, line endings and a byte
    order mark included, and a file that is already identical is left alone. A source folder that does not exist, or that
    holds no descriptor, is refused, so a wrong path cannot empty the copy.

    With -Check nothing is written. It prints one line for each file that differs, is missing from the destination or is extra
    there ("differs: a.json", "missing: b.json", "extra: c.json": the files of the source in ordinal order, then the extra
    ones) and exits 1 when there is any, and 0 when the copy is current.
.PARAMETER Source
    The folder of the descriptors. Defaults to src/manifests/catalog/scan-engines.
.PARAMETER Destination
    The folder of the copy. Defaults to src/control-plane/src/Forge.ControlPlane/Catalog/scan-engines.
.PARAMETER Check
    Verify instead of copy: write nothing, list the differences, exit 0 (current) or 1 (drift).
.EXAMPLE
    ./scripts/Sync-ScanCatalog.ps1
    # Brings the control plane's copy up to date after a descriptor changed.
.EXAMPLE
    ./scripts/Sync-ScanCatalog.ps1 -Check
    # Exits 0 when the copy is identical to the source, 1 (and lists the files) otherwise.
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateNotNullOrEmpty()]
    [string]$Source = (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'src/manifests/catalog/scan-engines'),

    [ValidateNotNullOrEmpty()]
    [string]$Destination = (Join-Path -Path (Split-Path -Parent $PSScriptRoot) -ChildPath 'src/control-plane/src/Forge.ControlPlane/Catalog/scan-engines'),

    [switch]$Check
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# File name to SHA-256 of every descriptor (.json file) of a folder; an absent folder holds none.
function Get-DescriptorHash {
    [CmdletBinding()]
    [OutputType([System.Collections.Generic.Dictionary[string, string]])]
    param([Parameter(Mandatory)][string]$Folder)

    $map = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    if (Test-Path -LiteralPath $Folder -PathType Container) {
        foreach ($file in Get-ChildItem -LiteralPath $Folder -File) {
            if ([string]::Equals($file.Extension, '.json', [System.StringComparison]::OrdinalIgnoreCase)) {
                $map.Add($file.Name, (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash)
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

# .NET calls resolve a relative path against the process directory, not the PowerShell location, so resolve first.
$sourcePath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Source)
$destinationPath = $PSCmdlet.GetUnresolvedProviderPathFromPSPath($Destination)

if (-not (Test-Path -LiteralPath $sourcePath -PathType Container)) {
    throw "Source folder not found: $sourcePath"
}
$fromHash = Get-DescriptorHash -Folder $sourcePath
if ($fromHash.Count -eq 0) {
    throw "The source folder holds no descriptor (*.json): $sourcePath"
}
$toHash = Get-DescriptorHash -Folder $destinationPath
$sourceName = Get-OrdinalSortedName -Map $fromHash
$destinationName = Get-OrdinalSortedName -Map $toHash

if ($Check) {
    $difference = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $sourceName) {
        if (-not $toHash.ContainsKey($name)) { $difference.Add("missing: $name") }
        elseif (-not [string]::Equals($toHash[$name], $fromHash[$name], [System.StringComparison]::Ordinal)) { $difference.Add("differs: $name") }
    }
    foreach ($name in $destinationName) {
        if (-not $fromHash.ContainsKey($name)) { $difference.Add("extra: $name") }
    }
    foreach ($line in $difference) { Write-Output $line }
    if ($difference.Count -gt 0) { exit 1 }
    exit 0
}

if (-not (Test-Path -LiteralPath $destinationPath -PathType Container)) {
    if ($PSCmdlet.ShouldProcess($destinationPath, 'Create the destination folder')) {
        New-Item -ItemType Directory -Path $destinationPath | Out-Null
    }
}
foreach ($name in $sourceName) {
    # An identical file keeps its time stamp, so the build does not copy it again for nothing.
    if ($toHash.ContainsKey($name) -and [string]::Equals($toHash[$name], $fromHash[$name], [System.StringComparison]::Ordinal)) { continue }
    $target = Join-Path -Path $destinationPath -ChildPath $name
    if ($PSCmdlet.ShouldProcess($target, 'Copy the descriptor')) {
        [System.IO.File]::Copy((Join-Path -Path $sourcePath -ChildPath $name), $target, $true)
        Write-Verbose "Copied $name"
    }
}
foreach ($name in $destinationName) {
    if (-not $fromHash.ContainsKey($name)) {
        $stale = Join-Path -Path $destinationPath -ChildPath $name
        if ($PSCmdlet.ShouldProcess($stale, 'Remove a descriptor that is no longer at the source')) {
            Remove-Item -LiteralPath $stale
            Write-Verbose "Removed $name"
        }
    }
}
