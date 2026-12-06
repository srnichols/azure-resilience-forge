#Requires -Version 7.4

# Shared helpers of the offline tests of the twin-fidelity code: the topology reader, the isolated network, the twin builder and its stack, the drift engine and the coherence of the nine deploy modules. Dot-source this file; it is not a module:
#     . (Join-Path $PSScriptRoot '_common.ps1')                              from a harness in tests/twin-fidelity
#     . (Join-Path $PSScriptRoot '..' '..' 'twin-fidelity' '_common.ps1')    from a test in tests/unit/twin-fidelity
# It dot-sources the shared helpers of the core-security tests (the fixture redaction and its leak check) and of the stage-framework tests (the offline guard and the pattern scan of the scripts) first; both stay unmodified.
# It then dot-sources the two files of this folder that hold the rest. It defines functions only: nothing else runs when it is loaded, and it changes no environment variable.
#
#   Remove-TwinFidelityModuleSince  the shield that a test file calls in AfterAll: removes the modules it loaded and leaves every other one.
#   _json.ps1                       an ordered, case-sensitive JSON reader: ConvertFrom-JsonElementOrdered, ConvertFrom-SpikeManifestText and Get-JsonMemberEntry.
#   _topology.ps1                   ConvertTo-RedactedTopologyFixture, Assert-RedactedTopologyFixture, Get-JsonKeyPath and Compare-JsonKeyPaths.

Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot '..' 'core-security' '_common.ps1')
. (Join-Path $PSScriptRoot '..' 'stage-framework' '_common.ps1')

function Remove-TwinFidelityModuleSince {
    <#
    .SYNOPSIS
        Removes the modules of this repository that were loaded after a record of module names was taken, and leaves every module that was loaded before it as it was.

    .DESCRIPTION
        A test file records the names of Get-Module -All before it loads anything and calls this in AfterAll. A module that another file, or a module of
        another file, holds (ScanEngine.Common) has to stay: removing it orphans the modules that still hold the old instance, and a Mock on the next
        instance does not reach them. Remove-Module also removes, transitively, the modules that the removed module imported, unless they were imported at
        the top level, so the modules of the record are made read-only while the others are removed (Remove-Module without -Force skips a read-only module)
        and each gets its access mode back. A module that is loaded only inside a module of the record cannot be found by name and stays.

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

. (Join-Path $PSScriptRoot '_json.ps1')
. (Join-Path $PSScriptRoot '_topology.ps1')
