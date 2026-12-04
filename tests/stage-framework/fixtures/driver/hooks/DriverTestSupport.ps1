#Requires -Version 7.4

# Helpers that the stage integration tests share with the tests of the stage hooks of the drill driver. Dot-source this file in BeforeAll; it is not a module, it defines
# functions only and changes nothing when it is loaded. This repository has the helpers that the stage integration tests use; the helpers of the driver tests arrive with the driver.
#
#   Get-ModuleTable      the modules that are loaded now, name to path: take it before a file loads anything and give it to Restore-ModuleTable.
#   Restore-ModuleTable  leaves the module table as the file found it.
#   Test-RecordSchema    whether a JSON text validates against a schema file, as { Valid, Errors }.

Set-StrictMode -Version Latest

function Get-ModuleTable {
    <#
    .SYNOPSIS
        The modules that are loaded now, name to path (a module that another module imported too). Take it before a file loads anything and give it to Restore-ModuleTable.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    $table = @{}
    foreach ($module in @(Get-Module -All -ErrorAction SilentlyContinue)) {
        if ($module.Path -and -not $table.ContainsKey($module.Name)) { $table[$module.Name] = $module.Path }
    }
    $table
}

function Restore-ModuleTable {
    <#
    .SYNOPSIS
        Leaves the module table as the file found it: a module of the repository that was not loaded before is removed, and one that was loaded before and is gone
        now (removing a module takes the modules that it was the first to load with it) is imported again, plainly, from its path.

    .DESCRIPTION
        CI runs every file of tests/unit in one Pester process, so a module that a file leaves loaded or removes breaks a later file.
        Nothing is imported with -Force here, because a module that another module imports must not be replaced.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Before,
        [Parameter(Mandatory)][string]$RepoRoot
    )

    $own = @(Get-Module -All -ErrorAction SilentlyContinue | Where-Object { $_.Path -and -not $Before.ContainsKey($_.Name) -and $_.Path.StartsWith($RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    foreach ($module in $own) { Remove-Module -ModuleInfo $module -Force -ErrorAction SilentlyContinue }
    foreach ($name in $Before.Keys) {
        if ($null -eq (Get-Module -All -Name $name -ErrorAction SilentlyContinue)) { Import-Module -Name $Before[$name] -ErrorAction Stop }
    }
}

function Test-RecordSchema {
    <#
    .SYNOPSIS
        Whether a JSON text validates against a schema file, as { Valid, Errors }. Test-Json has a regular-expression time limit that a starved machine can pass, so a
        refusal is tried again twice before it counts.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$Json,
        [Parameter(Mandatory)][string]$SchemaPath
    )

    $problem = @()
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $problem = @()
        $valid = Test-Json -Json $Json -SchemaFile $SchemaPath -ErrorAction SilentlyContinue -ErrorVariable problem
        if ($valid) { return [pscustomobject]@{ Valid = $true; Errors = [string[]]@() } }
    }
    [pscustomobject]@{ Valid = $false; Errors = [string[]]@($problem | ForEach-Object { $_.ToString() }) }
}
