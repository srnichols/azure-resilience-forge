#Requires -Version 7.4

<#
.SYNOPSIS
    Preflight scan plan: which scan modules a drill would run, which it would skip and why, and what each one bills.

.DESCRIPTION
    Resolves the scan profile of a CELL type as stage 4 does (the defaults of the catalog, then the overrides of an optional JSON
    profile file) and gives one row for each module of the catalog, in id order. It scans nothing. The only call a module ever gets
    is -Preflight, marked as Context.PreflightMode = plan. The Azure wrapper permits GET and the known read-query
    POST endpoints in that mode and refuses every other REST request before the Azure CLI starts. A real orchestrator leaves the marker absent.
    A module is called only when it is switched on, names a script that is a plain file name, and that script is under the
    engine root. A module that is switched off, has no script or has one that is not
    there is never called. The plan does not look at -WhatIf. Invoke-DrDrill.ps1 prints it, and so calls those preflights, also when
    it is run with -WhatIf and a scan parameter. The preflight inherits -WhatIf, so a cmdlet that supports ShouldProcess only says
    what it would do, but -WhatIf does not stop a call to az: the subscription does. With the placeholder subscription (empty, which is
    the default, the all-zero GUID, or a value that is not a GUID) the plan is offline: no module of the shipped catalog can reach Azure,
    whatever a profile switches on. Invoke-ScanAzRest, the wrapper of az rest that the modules call Azure through, refuses without starting the Azure CLI, and for the time of the plan the CLI on
    the PATH refuses and AZURE_CONFIG_DIR is a new empty folder (AzureOffline.psm1). A preflight that needs Azure then reports what it
    reports on a machine with no signed-in CLI. This is not a sandbox: a module that someone adds and that reaches the network without that door and without
    the CLI is not stopped (AzureOffline.psm1 says so too). Give the id of a real subscription to let the preflights read Azure with the signed-in
    CLI. The core-security group, which builds the first module whose preflight calls Azure, revisits what -WhatIf means for it.

    A row has these members:
      id             the catalog id of the module
      enabled        whether the resolved profile switches it on
      mode           gate or advisory
      required       whether a gate module has to be complete for the drill to pass
      options        the resolved options of the module
      source         default, or override when the profile file has an entry for the module
      willRun        true when nothing known before the drill stops the module: it is switched on, its script is there and its
                     preflight passes. It cannot say what only a run knows. A module that reads restored data also needs references
                     from the restore stage, which has not run when a plan is made, and the orchestrator makes it unavailable
                     (no-restored-refs) when the restore returned none. The table says so under its title.
      skipReason     null when it would run, else: disabled (switched off); not-implemented (no script, or the script is not under
                     the engine root); the id of the first prerequisite that is not met; engine-error (the script name is not a
                     plain file name, the preflight threw, or its first row that is not a pass could not be read); timeout (the
                     preflight ran past its deadline). The orchestrator gives the same module the same reason, except
                     no-restored-refs, which only a run can know.
      prerequisites  what the preflight returned, in order: id, kind, ok, message and remediation of each row that could be read.
                     Empty when no preflight ran. Messages are cleaned by the function that cleans the ones the orchestrator keeps
                     (ConvertTo-ScanRedactedMessage in ScanEngine.Common): bearer tokens, JWTs, the query string and the user name and
                     password of a URL, Authorization and Cookie headers, and the value of anything named like a credential (token,
                     key, secret, password, signature and the like) become <redacted>; control characters become spaces; 300
                     characters at most. That is a best-effort cleaning of the shapes it knows, not a promise that no secret is left.
                     The warnings and the host text that a preflight writes are not cleaned at all: they pass through to the
                     caller as the module wrote them.
      estimatedCost  model, unit and notes of the billing of the descriptor, and an estimate: none for a module that bills nothing,
                     else "metered after run", because the catalog holds no prices and what a drill uses is not known before it ran.

    -Format Table (the default) prints the rows as text for an operator. -Format Json prints one JSON document with the same data:
    schemaVersion (1.0), cellType, profile (defaults, or the file name of the profile), rows, requiredUnmet (the ids of the
    modules behind the exit code) and warnings (the hints of the resolver for keys that look like a typo).

    The module context is built as stage 4 builds it, from the parameters of this script: no restored references, no workspace and no
    drill window (the driver gives the stage no more), a deadline of 15 minutes for each module, or options.timeoutMinutes, and no
    prior results. Nothing is written but the short-lived folder of the offline CLI (in the temporary folder, removed when the plan ends), the
    artifacts folder is not created, and Azure is reached only by a module of its own accord and only when a real -SubscriptionId was given.

    Exit code: 1 when a module that is switched on and required fails its prerequisite check (a check that is not met, a preflight
    that threw or ran past its deadline, or a row that could not be read). The plan is printed first. In every other case 0, so
    a required module that is switched off, or has no script, does not set it: no prerequisite check was made for it. The row
    says so.

.PARAMETER CellType
    validation-twin (the default), recovery-twin-ephemeral, recovery-twin-persistent, forensic or analytics.

.PARAMETER ScanProfilePath
    A JSON file that maps module ids to enabled, mode, required and options, as for stage 4. Omit it to plan the defaults.

.PARAMETER Format
    Table (the default) or Json.

.PARAMETER SubscriptionId
    Azure subscription ID for the module context. Empty by default, which is a placeholder: the plan is then offline (see above). The all-zero
    GUID and a value that is not a GUID are placeholders too. Give the id of a real subscription to let the preflights read Azure.

.PARAMETER Region
    Azure region for the module context. Empty by default.

.PARAMETER SourceCellRg
    Source CELL resource group for the module context. Empty by default.

.PARAMETER TwinRg
    Twin resource group for the module context. Empty by default.

.PARAMETER RunId
    Drill run identifier for the module context. Empty by default.

.PARAMETER ArtifactsDir
    The ArtifactsDir of the module context. Defaults to artifacts/drill-pipeline under the repository root, as for stage 4. The plan never
    creates it.

.PARAMETER CatalogPath
    The catalog folder. Defaults to src/manifests/catalog/scan-engines.

.PARAMETER EngineRoot
    The folder of module scripts. Defaults to scan-engines next to this script.

.EXAMPLE
    .\Get-ScanPlan.ps1 -CellType recovery-twin-ephemeral

.EXAMPLE
    .\Get-ScanPlan.ps1 -ScanProfilePath .\drill-profile.json -Format Json
#>

[CmdletBinding()]
param(
    [Parameter()]
    [ValidateSet('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics', IgnoreCase = $false)]
    [string]$CellType = 'validation-twin',

    [Parameter()] [ValidateNotNullOrEmpty()] [string]$ScanProfilePath,
    [Parameter()] [ValidateSet('Table', 'Json')] [string]$Format = 'Table',
    [Parameter()] [string]$SubscriptionId = '',
    [Parameter()] [string]$Region = '',
    [Parameter()] [string]$SourceCellRg = '',
    [Parameter()] [string]$TwinRg = '',
    [Parameter()] [string]$RunId = '',
    [Parameter()] [string]$ArtifactsDir = '',
    [Parameter()] [ValidateNotNullOrEmpty()] [string]$CatalogPath,
    [Parameter()] [ValidateNotNullOrEmpty()] [string]$EngineRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-PlanMember {
    # The value of a member of a dictionary or an object, or $null when there is none (strict mode throws on an absent member).
    [CmdletBinding()]
    param(
        [AllowNull()] [object]$InputObject,
        [Parameter(Mandatory)] [string]$Name
    )

    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    $property.Value
}

function ConvertTo-PlanText {
    # What a module said, made fit to print: the one cleaning that the orchestrator applies to the messages it keeps, in ScanEngine.Common.
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()] [AllowEmptyString()] [string]$Text)

    ConvertTo-ScanRedactedMessage -Text $Text
}

function Get-PlanCost {
    # The billing of the descriptor as it states it, and an estimate: none for a module that bills nothing. The catalog holds no prices
    # and what a drill uses is not known before it ran, so every other module is metered after the run. A model that nobody recognises
    # is never read as free.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()] [object]$Billing)

    $model = Get-PlanMember -InputObject $Billing -Name 'model'
    $unit = Get-PlanMember -InputObject $Billing -Name 'unit'
    $notes = Get-PlanMember -InputObject $Billing -Name 'notes'
    $free = ($model -is [string]) -and [string]::Equals($model, 'none', [System.StringComparison]::Ordinal)
    [pscustomobject]@{
        model    = if ($null -eq $model) { $null } else { [string]$model }
        unit     = if ($null -eq $unit) { $null } else { [string]$unit }
        notes    = if ($null -eq $notes) { $null } else { [string]$notes }
        estimate = if ($free) { 'none' } else { 'metered after run' }
    }
}

function Get-PlanRow {
    # One row of the plan for one entry of the resolved profile, and whether an unmet prerequisite of the module fails the exit code.
    # The only call a module script gets is -Preflight, and only when the entry is on and the script is a plain file name that exists
    # under the engine root. The rules are the orchestrator's: the same reasons, in the same order of precedence.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [object]$Entry,
        [Parameter(Mandatory)] [string]$EngineRoot,
        [Parameter(Mandatory)] [pscustomobject]$Context
    )

    $scriptNamePattern = '^[A-Za-z0-9][A-Za-z0-9._-]*\.ps1(?![\s\S])'
    $tokenPattern = '^[a-z0-9][a-z0-9-]{0,63}(?![\s\S])'

    $id = Get-PlanMember -InputObject $Entry -Name 'id'
    $enabled = Get-PlanMember -InputObject $Entry -Name 'enabled'
    $required = Get-PlanMember -InputObject $Entry -Name 'required'
    $mode = Get-PlanMember -InputObject $Entry -Name 'mode'
    $descriptor = Get-PlanMember -InputObject $Entry -Name 'descriptor'
    if ($id -isnot [string] -or $id -cnotmatch $tokenPattern -or $enabled -isnot [bool] -or $required -isnot [bool] -or $mode -isnot [string] -or $null -eq $descriptor) {
        throw 'A scan profile entry needs a token id, a mode, boolean enabled and required members, and its descriptor.'
    }

    $skipReason = $null
    $preflightFailed = $false
    $checks = [System.Collections.Generic.List[object]]::new()
    $entryOptions = Get-PlanMember -InputObject $Entry -Name 'options'

    if (-not $enabled) {
        $skipReason = 'disabled'
    }
    else {
        $scriptName = Get-PlanMember -InputObject (Get-PlanMember -InputObject $descriptor -Name 'implementation') -Name 'script'
        $path = $null
        if ($scriptName -isnot [string] -or $scriptName.Length -eq 0) {
            $skipReason = 'not-implemented'
        }
        elseif ($scriptName -cnotmatch $scriptNamePattern) {
            $skipReason = 'engine-error'
        }
        else {
            $path = [System.IO.Path]::Combine($EngineRoot, $scriptName)
            if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { $skipReason = 'not-implemented' }
        }

        if ($null -eq $skipReason) {
            $options = @{}
            if ($entryOptions -is [System.Collections.IDictionary]) {
                foreach ($name in $entryOptions.Keys) { $options[[string]$name] = $entryOptions[$name] }
            }
            $moduleContext = New-PlanPreflightContext -Context $Context `
                -DeadlineUtc (Get-ScanDeadline -Start ([datetime]::UtcNow) -Option $options) `
                -PriorResults @()

            $returned = @()
            try {
                $returned = @(& $path -Context $moduleContext -Options $options -Preflight)
            }
            catch {
                $skipReason = if ($_.Exception -is [ScanDeadlineExceeded]) { 'timeout' } else { 'engine-error' }
                $preflightFailed = $true
            }

            # Every row that can be read is kept. The first row that is not a pass decides the reason, as in the orchestrator: a failing row
            # with a token id gives that id, and anything else that is not a pass gives engine-error. A row that cannot be read is dropped.
            foreach ($item in $returned) {
                $ok = Get-PlanMember -InputObject $item -Name 'ok'
                $checkId = [string](Get-PlanMember -InputObject $item -Name 'id')
                $readable = ($ok -is [bool]) -and ($ok -or $checkId -cmatch $tokenPattern)
                if (-not $readable) {
                    if ($null -eq $skipReason) { $skipReason = 'engine-error'; $preflightFailed = $true }
                    continue
                }
                $kind = Get-PlanMember -InputObject $item -Name 'kind'
                $message = Get-PlanMember -InputObject $item -Name 'message'
                $remediation = Get-PlanMember -InputObject $item -Name 'remediation'
                $checks.Add([pscustomobject]@{
                        id          = ConvertTo-PlanText -Text $checkId
                        kind        = if ($null -eq $kind) { $null } else { ConvertTo-PlanText -Text ([string]$kind) }
                        ok          = $ok
                        message     = if ($null -eq $message) { $null } else { ConvertTo-PlanText -Text ([string]$message) }
                        remediation = if ($null -eq $remediation) { $null } else { ConvertTo-PlanText -Text ([string]$remediation) }
                    })
                if (-not $ok -and $null -eq $skipReason) { $skipReason = $checkId; $preflightFailed = $true }
            }
        }
    }

    $row = [pscustomobject]@{
        id            = $id
        enabled       = $enabled
        mode          = $mode
        required      = $required
        options       = $(if ($entryOptions -is [System.Collections.IDictionary]) { $entryOptions } else { [ordered]@{} })
        source        = [string](Get-PlanMember -InputObject $Entry -Name 'source')
        willRun       = ($null -eq $skipReason)
        skipReason    = $skipReason
        prerequisites = $checks.ToArray()
        estimatedCost = Get-PlanCost -Billing (Get-PlanMember -InputObject $descriptor -Name 'billing')
    }
    [pscustomobject]@{ Row = $row; Unmet = ($required -and $preflightFailed) }
}

function Format-PlanTable {
    # The plan as lines of text: a title, one line for each module, and a section for each thing worth saying after them.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Row,
        [Parameter(Mandatory)] [string]$CellType,
        [Parameter(Mandatory)] [string]$ProfileName,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$RequiredUnmet,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Warning,
        [Parameter()] [switch]$Offline
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $running = @($Row | Where-Object { $_.willRun }).Count
    $lines.Add("Scan plan for CELL type '$CellType' (profile: $ProfileName): $running of $(@($Row).Count) modules will run")
    # Will run cannot know what only a run knows: whether the restore returns the references that a module reads.
    $lines.Add('Note: "Will run" says that nothing known before the drill stops the module. A module that reads restored data also needs references from the restore, or a run skips it as no-restored-refs.')
    # The second note says which way the plan was made, in the words of Get-StagePlan.ps1: offline (a placeholder subscription) or with the signed-in CLI (a real one).
    $lines.Add($(if ($Offline) { 'Note: this plan is offline: it reads no Azure, and a module that needs a read reports what it reports without a signed-in CLI; give a real -SubscriptionId to let the preflights read Azure.' } else { 'Note: the preflights can read Azure with the signed-in CLI; plan REST requests are limited to GET and known read-query POSTs, and the plan does not run a guest command.' }))

    $table = [System.Collections.Generic.List[string[]]]::new()
    $table.Add([string[]]@('Module', 'Mode', 'Required', 'Will run', 'Skip reason', 'Estimated cost'))
    foreach ($item in $Row) {
        $cost = [string]$item.estimatedCost.estimate
        if (-not [string]::Equals($cost, 'none', [System.StringComparison]::Ordinal)) {
            $meters = @($item.estimatedCost.model, $item.estimatedCost.unit | Where-Object { -not [string]::IsNullOrEmpty($_) })
            if ($meters.Count -gt 0) { $cost = "$cost ($($meters -join ', '))" }
        }
        $table.Add([string[]]@(
                [string]$item.id
                [string]$item.mode
                $(if ($item.required) { 'yes' } else { 'no' })
                $(if ($item.willRun) { 'yes' } else { 'no' })
                $(if ($item.skipReason) { [string]$item.skipReason } else { '-' })
                $cost))
    }
    $widths = foreach ($column in 0..4) { (@($table | ForEach-Object { $_[$column].Length }) | Measure-Object -Maximum).Maximum + 2 }
    foreach ($cells in $table) {
        $lines.Add((@(foreach ($column in 0..4) { $cells[$column].PadRight($widths[$column]) }) -join '') + $cells[5])
    }

    $unmet = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $Row) {
        foreach ($check in @($item.prerequisites | Where-Object { -not $_.ok })) {
            $text = "  $($item.id): $($check.id)"
            if (-not [string]::IsNullOrEmpty($check.kind)) { $text += " ($($check.kind))" }
            if (-not [string]::IsNullOrEmpty($check.message)) { $text += " - $($check.message)" }
            $unmet.Add($text)
            if (-not [string]::IsNullOrEmpty($check.remediation)) { $unmet.Add("    Fix: $($check.remediation)") }
        }
    }
    if ($unmet.Count -gt 0) {
        $lines.Add('')
        $lines.Add('Unmet prerequisites:')
        $lines.AddRange($unmet)
    }
    if ($RequiredUnmet.Count -gt 0) {
        $lines.Add('')
        $lines.Add("Required modules with an unmet prerequisite: $($RequiredUnmet -join ', ')")
    }
    if ($Warning.Count -gt 0) {
        $lines.Add('')
        $lines.Add('Warnings:')
        foreach ($text in $Warning) { $lines.Add("  $text") }
    }
    $lines.ToArray()
}

# ValidateSet compares with the culture, so the format is checked again, ordinally.
$asJson = [string]::Equals($Format, 'Json', [System.StringComparison]::Ordinal)
if (-not $asJson -and -not [string]::Equals($Format, 'Table', [System.StringComparison]::Ordinal)) {
    throw 'The format must be Table or Json.'
}

# No -Force: a test that mocks a function of these modules keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'lib' 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib' 'AzureOffline.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib' 'ScanProfile.psm1')

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
$artifactsDir = if ($ArtifactsDir) { $PSCmdlet.GetUnresolvedProviderPathFromPSPath($ArtifactsDir) } else { Join-Path $repoRoot 'artifacts' 'drill-pipeline' }
$engineRoot = if ($PSBoundParameters.ContainsKey('EngineRoot')) { $PSCmdlet.GetUnresolvedProviderPathFromPSPath($EngineRoot) } else { Join-Path $PSScriptRoot 'scan-engines' }

$resolveArguments = @{ CellType = $CellType }
if ($PSBoundParameters.ContainsKey('ScanProfilePath')) { $resolveArguments['ProfilePath'] = $ScanProfilePath }
if ($PSBoundParameters.ContainsKey('CatalogPath')) { $resolveArguments['CatalogPath'] = $CatalogPath }
$resolved = Resolve-ScanProfile @resolveArguments

# The context of a module as stage 4 builds it, for the parameters this script has: a restore that has not run has no references.
$baseContext = [pscustomobject]@{
    RunId               = $RunId
    SubscriptionId      = $SubscriptionId
    Region              = $Region
    SourceCellRg        = $SourceCellRg
    TwinRg              = $TwinRg
    CellType            = $resolved.cellType
    WorkspaceResourceId = ''
    DrillWindow         = [pscustomobject]@{ Start = $null; End = $null }
    RestoredRefs        = [object[]]@()
    WorkloadShapes      = [string[]]@()
    ArtifactsDir        = $artifactsDir
}

$rows = [System.Collections.Generic.List[object]]::new()
$requiredUnmet = [System.Collections.Generic.List[string]]::new()
# The preflights are the only place where a plan can reach Azure. With no real subscription they run offline: the door of the modules and the Azure CLI on the PATH both refuse (AzureOffline.psm1).
$offlineState = $null
try {
    if (Test-PlaceholderSubscription -SubscriptionId $SubscriptionId) { $offlineState = Enter-AzureOffline }
    foreach ($entry in $resolved.entries) {
        $planned = Get-PlanRow -Entry $entry -EngineRoot $engineRoot -Context $baseContext
        $rows.Add($planned.Row)
        if ($planned.Unmet) { $requiredUnmet.Add([string]$planned.Row.id) }
    }
}
finally {
    if ($null -ne $offlineState) { Exit-AzureOffline -State $offlineState }
}
Write-Verbose "Scan plan for '$($resolved.cellType)': $($rows.Count) module(s), $($requiredUnmet.Count) required module(s) with an unmet prerequisite"

if ($asJson) {
    ConvertTo-Json -Depth 10 -InputObject ([pscustomobject]@{
            schemaVersion = '1.0'
            cellType      = [string]$resolved.cellType
            profile       = [string]$resolved.source
            rows          = $rows.ToArray()
            requiredUnmet = $requiredUnmet.ToArray()
            warnings      = [string[]]@($resolved.warnings)
        })
}
else {
    Format-PlanTable -Row $rows.ToArray() -CellType ([string]$resolved.cellType) -ProfileName ([string]$resolved.source) -RequiredUnmet $requiredUnmet.ToArray() -Warning ([string[]]@($resolved.warnings)) -Offline:($null -ne $offlineState)
}

if ($requiredUnmet.Count -gt 0) { exit 1 }
