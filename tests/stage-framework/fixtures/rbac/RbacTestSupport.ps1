#Requires -Version 7.4

# Helpers of the tests of the restore roles. Dot-source it; it holds functions only. This repository has the one helper that other tests use to put the loaded modules back:
#
#   Remove-ModuleLoadedSince  removes the modules of the repository that a test file loaded and leaves every module that was loaded before it.

Set-StrictMode -Version Latest

function Remove-ModuleLoadedSince {
    <#
    .SYNOPSIS
        Removes the modules of this repository that were loaded after a record of module names was taken, and leaves every module that was loaded before it as it was.
    .DESCRIPTION
        A test file records the names of Get-Module -All before it loads anything and calls this in AfterAll. A module that another file, or a module of another file, holds (ScanEngine.Common) has to stay:
        removing it orphans the modules that still hold the old instance, and a Mock on the next instance does not reach them. Remove-Module also removes, transitively,
        the modules that the removed module imported, unless they were imported at the top level, so a lib that was loaded before and that only a module imported (ScanJson; ScanEngine.Common after a file
        that imported ScanQuery) would go with a module of this file. The modules of the record are therefore made read-only while the others are removed (Remove-Module without -Force skips a read-only
        module) and each gets its access mode back. A module that is loaded only inside a module of the record (a lazy Import-Module -Scope Local) cannot be found by name and stays.
    .PARAMETER Before
        The names of the modules that were loaded before the file loaded anything: @(Get-Module -All | ForEach-Object { $_.Name }).
    .PARAMETER RepoRoot
        The root of the repository: only modules whose file is below it are looked at, never a module of PowerShell or of Pester.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Before,
        [Parameter(Mandatory)][string]$RepoRoot
    )

    $root = [System.IO.Path]::GetFullPath($RepoRoot)
    $loaded = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) })
    $since = @($loaded | Where-Object { $_.Name -notin $Before } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = [System.Collections.Generic.List[object]]::new()
    foreach ($module in @($loaded | Where-Object { $_.Name -in $Before -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })) {
        $shielded.Add([pscustomobject]@{ Module = $module; Mode = $module.AccessMode })
        $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly
    }
    try { if ($since.Count -gt 0) { Remove-Module -Name $since -ErrorAction SilentlyContinue } }
    finally { foreach ($entry in $shielded) { $entry.Module.AccessMode = $entry.Mode } }
}
