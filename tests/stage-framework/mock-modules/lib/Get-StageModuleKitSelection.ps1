#Requires -Version 7.4

<#
.SYNOPSIS
    Which modules the stage module contract kit exercises, and whether that selection is sound.

.DESCRIPTION
    Dot-source this file; it defines two functions and nothing else. The kit (tests/unit/stage-framework/StageModuleContract.Tests.ps1) takes three
    optional inputs as Pester container data, ModuleRoot, Stage and ModuleId, and one more, CatalogRoot, that this file adds (it is optional too):

        ModuleRoot    the folder of the module scripts, <id>.ps1 directly under it. A script whose name is not a module id (a helper, the shared
                      mock implementation) is not a module and is never run by the kit.
        Stage         the stage of the modules; the descriptors are those of stage-modules/<Stage> in the catalog (scan-engines for the stage scan).
        ModuleId      the ids to run. When it is given the kit runs exactly those ids, and a script that is missing, or an id that the catalog
                      does not have, fails the kit naming the id; a group that shares a stage folder with another passes the ids of its own
                      module list and never the folder. Without it the kit runs every module script under ModuleRoot, and a script that has
                      no descriptor fails the kit.
        CatalogRoot   the catalog that holds stage-modules/<Stage>. It defaults to ModuleRoot/catalog when that folder exists (the mock modules
                      keep their descriptors beside them) and to src/manifests/catalog otherwise.

    Both functions are pure: they read the folders and write nothing.
#>

function Get-StageModuleKitSelection {
    <#
    .SYNOPSIS
        The modules that the kit exercises: { Units, Unmatched, Unnamed, CatalogError, CatalogRoot, Roots }.

    .DESCRIPTION
        Units has one record { Id, Class, Path, Defaults } for each selected id that has both a script and a descriptor. Unmatched holds the ids
        that were asked for (-ModuleId) and lack one of the two. Unnamed holds the ids of the module scripts that have no descriptor, and is
        looked at only when no id was asked for. CatalogError is the text of the failure when the descriptors of the stage could not be read (an
        invalid descriptor), and empty otherwise. Roots says which folders were read, for the message of a failed guard.

    .PARAMETER ModuleRoot
        The folder of the scripts.

    .PARAMETER Stage
        The stage of the modules.

    .PARAMETER ModuleId
        The ids to run; empty means every module script under the folder.

    .PARAMETER CatalogRoot
        The catalog; empty means the default above.

    .PARAMETER RepoRoot
        The root of the repository, for the default catalog.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ModuleRoot,
        [Parameter(Mandatory)][string]$Stage,
        [string[]]$ModuleId = @(),
        [string]$CatalogRoot = '',
        [Parameter(Mandatory)][string]$RepoRoot
    )

    Import-Module (Join-Path $RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'StageProfile.psm1')
    $beside = Join-Path $ModuleRoot 'catalog'
    $catalog = if ($CatalogRoot.Length -gt 0) { $CatalogRoot } elseif (Test-Path -LiteralPath $beside -PathType Container) { $beside } else { Join-Path $RepoRoot 'src' 'manifests' 'catalog' }

    $descriptors = @{}
    $catalogError = ''
    # The modules of the stage scan are described in scan-engines, those of every other stage in stage-modules/<stage>.
    $stageFolder = if ([string]::Equals($Stage, 'scan', [System.StringComparison]::Ordinal)) { Join-Path $catalog 'scan-engines' } else { Join-Path $catalog 'stage-modules' $Stage }
    if (Test-Path -LiteralPath $stageFolder -PathType Container) {
        try {
            foreach ($descriptor in @(Get-StageModuleCatalog -CatalogRoot $catalog -Stage $Stage)) { $descriptors[[string]$descriptor.id] = $descriptor }
        }
        catch { $catalogError = "the catalog '$catalog' could not be read for the stage '$Stage': $($_.Exception.Message)" }
    }
    $scriptIds = [System.Collections.Generic.List[string]]::new()
    if (Test-Path -LiteralPath $ModuleRoot -PathType Container) {
        foreach ($file in @(Get-ChildItem -LiteralPath $ModuleRoot -Filter '*.ps1' -File | Sort-Object -Property Name)) {
            if ([regex]::IsMatch($file.BaseName, '^[a-z0-9][a-z0-9-]{0,63}\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $scriptIds.Add($file.BaseName) }
        }
    }

    $wanted = @($ModuleId | Where-Object { $_ } | Select-Object -Unique)
    $selected = if ($wanted.Count -gt 0) { $wanted } else { @($scriptIds) }
    $units = [System.Collections.Generic.List[object]]::new()
    $unmatched = [System.Collections.Generic.List[string]]::new()
    foreach ($id in $selected) {
        $path = Join-Path $ModuleRoot "$id.ps1"
        if (-not $descriptors.ContainsKey($id) -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { $unmatched.Add($id); continue }
        $descriptor = $descriptors[$id]
        $units.Add(@{ Id = $id; Class = [string]$descriptor.class; Path = $path; Defaults = $descriptor.options.defaults })
    }
    $unnamed = @()
    if ($wanted.Count -eq 0) { $unnamed = @($scriptIds | Where-Object { -not $descriptors.ContainsKey($_) }) }

    [pscustomobject]@{
        Units        = $units.ToArray()
        Unmatched    = $unmatched.ToArray()
        Unnamed      = [string[]]$unnamed
        CatalogError = $catalogError
        CatalogRoot  = $catalog
        Roots        = "module root '$ModuleRoot', catalog '$catalog', stage '$Stage'"
    }
}

function Get-StageModuleKitGuardProblem {
    <#
    .SYNOPSIS
        Why a selection of the kit is not sound, as one line each; none when it is.

    .DESCRIPTION
        A selection is not sound when the catalog could not be read, when nothing was exercised, when an id that was asked for has no script or
        no descriptor, or, when no id was asked for, when a module script has no descriptor. The ids are tokens, so the lines may name them.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][pscustomobject]$Selection)

    $problems = [System.Collections.Generic.List[string]]::new()
    if ($Selection.CatalogError.Length -gt 0) { $problems.Add($Selection.CatalogError) }
    if (@($Selection.Units).Count -eq 0) { $problems.Add("nothing was exercised: no module has both its script and its descriptor ($($Selection.Roots))") }
    foreach ($id in @($Selection.Unmatched)) { $problems.Add("the module id '$id' has no script under the module root or no descriptor in the catalog") }
    foreach ($id in @($Selection.Unnamed)) { $problems.Add("the script '$id.ps1' has no descriptor in the catalog: name the modules of the group with ModuleId, or add the descriptor") }
    [string[]]$problems.ToArray()
}
