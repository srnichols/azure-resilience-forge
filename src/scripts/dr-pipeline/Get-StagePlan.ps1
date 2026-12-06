#Requires -Version 7.4

<#
.SYNOPSIS
    Preflight plan of the stage modules: which modules each stage of a drill would run, which it would skip and why, and what each one bills.

.DESCRIPTION
    Resolves the profile of each stage as Resolve-StageProfile does (the defaults of the catalog, then the manifest, then an optional profile
    file) and gives one row for each module of the stages it plans, ordered by stage (protect, deploy, restore, integrity, scan, functional,
    score, respond) and then by id (ordinal). It runs no module body. The only call a module script ever gets is -Preflight, and it is marked
    as Context.PreflightMode = plan. The Azure wrapper permits GET and the known read-query POST endpoints in that mode and refuses every
    other REST request before the Azure CLI starts. The real orchestrator leaves the marker absent. A module that is switched off, or has
    no script, is never called. The plan does not look at -WhatIf. This is not a sandbox for a module that bypasses the wrapper.

    The stage scan is not planned here: its rows are the rows of Get-ScanPlan.ps1 -Format Json, for the same CELL type, catalog and
    scan profile file, with the maturity, tier and native of the descriptor added. A scan module therefore gets exactly the reason and the
    prerequisites that the scan plan gives it. Every other stage is planned here with the rules of Get-ScanPlan.ps1: the same reasons in the same
    order of precedence, and the same cleaning of what a module says.

    With the placeholder subscription (the default, the all-zero GUID, or a value that is not a GUID) the plan is offline: no module of the shipped catalog
    can reach Azure, whatever a profile switches on. Invoke-ScanAzRest, the wrapper of az rest that the modules call Azure through, refuses without starting az, and for the time of the plan
    the Azure CLI on the PATH refuses and AZURE_CONFIG_DIR is a new empty folder (AzureOffline.psm1), so a preflight that needs Azure reports what it reports
    on a machine with no signed-in CLI, and a placeholder is never sent to Azure with the identity of the user who is signed in. This is not a sandbox: a module
    that someone adds and that reaches the network without that door and without az is not stopped (AzureOffline.psm1 says so too). Give a real
    -SubscriptionId, -TwinRg and the other run parameters of the drill to let the preflights read Azure with the signed-in CLI: only then can a plan
    find what a drill would find. The context of a module is built by New-StageContext, the one constructor. The twin lookup of New-StageContext,
    which would read Azure, is given a placeholder network of the twin group as the network of Stage 1, so a prerequisite on the twin network
    (target-vnet) is not judged by this plan: it can only be judged by a drill that has a twin. The table says so under its title. Nothing is
    written but the short-lived folder of the offline CLI (in the temporary folder, removed when the plan ends), and the artifacts folder is not created.

    A row has these members, in this order:
      stage          the stage of the module
      id             the catalog id of the module
      willRun        true when nothing known before the drill stops the module: it is switched on, its script is there and its preflight
                     passes. It cannot say what only a run knows (what the restore returns, the network of the twin, quota).
      skipReason     null when it would run, else: disabled (switched off); not-implemented (no script); the id of the first prerequisite
                     that is not met; engine-error (the preflight threw, or its first row that is not a pass could not be read); timeout
                     (the preflight ran past its deadline). Invoke-StageModules gives the same module the same reason.
      mode           gate or advisory
      required       whether a gate module has to be complete for the drill to pass
      maturity       ga, preview, oss or planned, as the descriptor says (a scan descriptor: ga when its status is available, else planned)
      tier           P1 to P4 (a scan descriptor: its priority)
      native         whether the module is a native one (a scan module always is)
      prerequisites  what the preflight returned, in order: id, kind, ok, message and remediation of each row that could be read. Empty
                     when no preflight ran. A provider returns { checks[{id, state, reason}] }: each check becomes a row with ok true for
                     the state pass and false for the state unavailable, no kind and no remediation, and the reason as the message.
                     Messages are cleaned by ConvertTo-ScanRedactedMessage of ScanEngine.Common, as the orchestrator cleans the ones it
                     keeps: bearer tokens, JWTs, the query string and the user name and password of a URL, Authorization and Cookie
                     headers, and the value of anything named like a credential become <redacted>; control characters become spaces; 300
                     characters at most. That is a best-effort cleaning of the shapes it knows, not a promise that no secret is left. The
                     warnings and the host text that a preflight writes are not cleaned at all: they pass through as the module wrote them.
      estimatedCost  model, unit and notes of the billing of the descriptor, and an estimate: none for a module that bills nothing, else
                     "metered after run", because the catalog holds no prices and what a drill uses is not known before it ran.

    -Format Table (the default) prints the rows as text for an operator. -Format Json prints one JSON document with the same data:
    schemaVersion (1.0), cellType, stages (the stages that were planned, in order), rows, requiredUnmet (the ids of the modules behind the
    exit code) and warnings (the hints of the resolvers for keys that look like a typo). The document holds no time and no identifier of its
    own, so the same inputs give the same text.

    Exit code: 0 when the plan was made and no required module that is switched on fails its prerequisite check. 1 when a module that is
    switched on and required fails it (a check that is not met, a preflight that threw or ran past its deadline, or a row that could not be
    read); the plan is printed first. A required module that is switched off, or has no script, does not set it: no prerequisite check was
    made for it, and its row says so. 2 when the plan could not be made (a parameter or a file that is refused, a catalog or a profile that is
    invalid): the reason goes to the error stream and nothing goes to the output. PowerShell itself refuses a parameter that does not bind
    (an unknown name, a missing value) before the script runs, with its own exit code.

.PARAMETER Stage
    The stages to plan: any of protect, deploy, restore, integrity, scan, functional, score and respond. The default is all eight. The plan lists
    them in that order whatever the order of the call, and each once.

.PARAMETER CellType
    validation-twin (the default), recovery-twin-ephemeral, recovery-twin-persistent, forensic or analytics.

.PARAMETER ManifestPath
    A JSON manifest (a document with a spec member) or a bare map of module ids to entries, read by ConvertTo-StageManifest. It is the manifest
    of the context and the manifest layer of the profile. Omit it for the empty manifest.

.PARAMETER StageProfilePath
    A JSON profile file for the stages other than scan: a bare map of module ids to enabled, mode, required and options, or a manifest. It wins
    over the manifest and the defaults. Omit it to plan the manifest and the defaults.

.PARAMETER ScanProfilePath
    A scan profile file for the stage scan, as Get-ScanPlan.ps1 takes it. Omit it to plan the defaults.

.PARAMETER Format
    Table (the default) or Json.

.PARAMETER SubscriptionId
    The subscription of the module context, a GUID. The default is the all-zero GUID, which is a placeholder: the plan is then offline (see above). A value that is
    not a GUID is a placeholder too. Give the id of a real subscription to let the preflights read Azure.

.PARAMETER Region
    The region of the module context. The default is plan.

.PARAMETER SourceCellRg
    The source CELL group of the module context. The default is rg-plan-source.

.PARAMETER TwinRg
    The twin group of the module context. The default is rg-plan-twin.

.PARAMETER RunId
    The run identifier of the module context. The default is plan.

.PARAMETER ArtifactsDir
    The ArtifactsDir of the module context. The default is artifacts/stage-framework/plan under the repository root. The plan never creates it.
    The six parameters above are checked by New-StageContext for every stage that is planned, the stage scan included. The scan plan is given
    only the ones that were given to this script.

.PARAMETER CatalogRoot
    The catalog folder that holds scan-engines and stage-modules. The default is src/manifests/catalog.

.PARAMETER StageModuleRoot
    The folder that holds one folder of module scripts for each stage. The default is stage-modules next to this script.

.PARAMETER EngineRoot
    The folder of scan module scripts, as Get-ScanPlan.ps1 takes it. The default is scan-engines next to this script.

.EXAMPLE
    .\Get-StagePlan.ps1 -CellType recovery-twin-ephemeral

.EXAMPLE
    .\Get-StagePlan.ps1 -Stage protect, restore -StageProfilePath .\drill-profile.json -Format Json
#>

[CmdletBinding()]
param(
    [Parameter()] [string[]]$Stage,
    [Parameter()] [string]$CellType = 'validation-twin',
    [Parameter()] [string]$ManifestPath,
    [Parameter()] [string]$StageProfilePath,
    [Parameter()] [string]$ScanProfilePath,
    [Parameter()] [string]$Format = 'Table',
    [Parameter()] [string]$SubscriptionId = '00000000-0000-0000-0000-000000000000',
    [Parameter()] [string]$Region = 'plan',
    [Parameter()] [string]$SourceCellRg = 'rg-plan-source',
    [Parameter()] [string]$TwinRg = 'rg-plan-twin',
    [Parameter()] [string]$RunId = 'plan',
    [Parameter()] [string]$ArtifactsDir,
    [Parameter()] [string]$CatalogRoot,
    [Parameter()] [string]$StageModuleRoot,
    [Parameter()] [string]$EngineRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# No -Force: a test that mocks a function of these modules keeps its mock.
Import-Module (Join-Path $PSScriptRoot 'lib' 'ScanEngine.Common.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib' 'AzureOffline.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib' 'StageProfile.psm1')
Import-Module (Join-Path $PSScriptRoot 'lib' 'StageOrchestrator.psm1')

$script:StageOrder = [string[]]@('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond')
$script:StageSet = [System.Collections.Generic.HashSet[string]]::new($script:StageOrder, [System.StringComparer]::Ordinal)
$script:CellTypeSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics'), [System.StringComparer]::Ordinal)
$script:TokenPattern = '^[a-z0-9][a-z0-9-]{0,63}\z'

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
    # The billing of the descriptor as it states it, and an estimate: none for a module that bills nothing. The catalog holds no prices and
    # what a drill uses is not known before it ran, so every other module is metered after the run. A model that nobody recognises is never
    # read as free. It is the rule of Get-ScanPlan.ps1, which keeps its function private.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()] [object]$Billing)

    $model = Get-PlanMember -InputObject $Billing -Name 'model'
    $unit = Get-PlanMember -InputObject $Billing -Name 'unit'
    $notes = Get-PlanMember -InputObject $Billing -Name 'notes'
    $free = ($model -is [string]) -and [string]::Equals($model, 'none', [System.StringComparison]::Ordinal)
    [pscustomobject][ordered]@{
        model    = if ($null -eq $model) { $null } else { [string]$model }
        unit     = if ($null -eq $unit) { $null } else { [string]$unit }
        notes    = if ($null -eq $notes) { $null } else { [string]$notes }
        estimate = if ($free) { 'none' } else { 'metered after run' }
    }
}

function Get-PlanStageName {
    # The stages to plan: the ones that were asked for, each once, in the order of the stages; all eight when none was asked for.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [bool]$Given,
        [AllowNull()] [object[]]$Requested
    )

    if (-not $Given) { return $script:StageOrder }
    $names = @($Requested)
    if ($names.Count -eq 0) { throw 'The parameter Stage names no stage.' }
    foreach ($name in $names) {
        if ($name -isnot [string] -or -not $script:StageSet.Contains($name)) {
            throw "The parameter Stage must name stages of this list: $($script:StageOrder -join ', ')."
        }
    }
    [string[]]@($script:StageOrder | Where-Object { $names -ccontains $_ })
}

function Resolve-PlanFolder {
    # The full path of a folder parameter, resolved against the current location, or the default when the caller gave none. A blank value is
    # refused. The folder need not exist: a missing folder of modules gives not-implemented, and a missing catalog is refused by its reader.
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [bool]$Given,
        [AllowNull()] [string]$Value,
        [Parameter(Mandatory)] [string]$Default
    )

    if (-not $Given) { return $Default }
    if ([string]::IsNullOrWhiteSpace($Value)) { throw "The parameter $Name must not be blank." }
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Value)
}

function ConvertTo-PlanPreflightItem {
    # What a preflight returned, as the rows to judge. A provider returns one object with a checks member, { checks[{id, state, reason}] }:
    # each check becomes a row with ok true for the state pass, false for the state unavailable and null (a row that cannot be read) for
    # anything else. Any other output is the array of rows of the scan-module-context contract and is judged as it is.
    [CmdletBinding()]
    param([AllowNull()] [AllowEmptyCollection()] [object[]]$Returned)

    $items = @($Returned)
    if ($items.Count -ne 1) { return $items }
    $checkList = Get-PlanMember -InputObject $items[0] -Name 'checks'
    if ($null -eq $checkList -or $checkList -is [string]) { return $items }

    foreach ($check in @($checkList)) {
        $state = Get-PlanMember -InputObject $check -Name 'state'
        $ok = $null
        if ($state -is [string] -and [string]::Equals($state, 'pass', [System.StringComparison]::Ordinal)) { $ok = $true }
        elseif ($state -is [string] -and [string]::Equals($state, 'unavailable', [System.StringComparison]::Ordinal)) { $ok = $false }
        [pscustomobject]@{
            id          = Get-PlanMember -InputObject $check -Name 'id'
            ok          = $ok
            kind        = $null
            message     = Get-PlanMember -InputObject $check -Name 'reason'
            remediation = $null
        }
    }
}

function Invoke-PlanPreflight {
    # The one call a module script gets: -Preflight, for a switched-on entry whose script is a file. The rules are the orchestrator's: every row
    # that can be read is kept, the first row that is not a pass decides the reason (its id when that is a token, else engine-error), a throw is
    # engine-error and a throw of the deadline is timeout. Failed says that a preflight was made and did not pass.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string]$ModulePath,
        [Parameter(Mandatory)] [pscustomobject]$Entry,
        [Parameter(Mandatory)] [pscustomobject]$Context
    )

    $checks = [System.Collections.Generic.List[object]]::new()
    if (-not (Test-Path -LiteralPath $ModulePath -PathType Leaf)) {
        return [pscustomobject]@{ SkipReason = 'not-implemented'; Failed = $false; Check = $checks.ToArray() }
    }

    $options = @{}
    if ($Entry.options -is [System.Collections.IDictionary]) {
        foreach ($name in $Entry.options.Keys) { $options[[string]$name] = $Entry.options[$name] }
    }
    $moduleContext = New-PlanPreflightContext -Context $Context `
        -DeadlineUtc (Get-ScanDeadline -Start ([datetime]::UtcNow) -Option $options) `
        -PriorResults @()

    $skipReason = $null
    $failed = $false
    $returned = @()
    try { $returned = @(& $ModulePath -Context $moduleContext -Options $options -Preflight) }
    catch {
        $skipReason = if ($_.Exception -is [ScanDeadlineExceeded]) { 'timeout' } else { 'engine-error' }
        $failed = $true
    }

    foreach ($item in @(ConvertTo-PlanPreflightItem -Returned $returned)) {
        $ok = Get-PlanMember -InputObject $item -Name 'ok'
        $checkId = [string](Get-PlanMember -InputObject $item -Name 'id')
        $readable = ($ok -is [bool]) -and ($ok -or $checkId -cmatch $script:TokenPattern)
        if (-not $readable) {
            if ($null -eq $skipReason) { $skipReason = 'engine-error'; $failed = $true }
            continue
        }
        $kind = Get-PlanMember -InputObject $item -Name 'kind'
        $message = Get-PlanMember -InputObject $item -Name 'message'
        $remediation = Get-PlanMember -InputObject $item -Name 'remediation'
        $checks.Add([pscustomobject][ordered]@{
                id          = ConvertTo-PlanText -Text $checkId
                kind        = if ($null -eq $kind) { $null } else { ConvertTo-PlanText -Text ([string]$kind) }
                ok          = $ok
                message     = if ($null -eq $message) { $null } else { ConvertTo-PlanText -Text ([string]$message) }
                remediation = if ($null -eq $remediation) { $null } else { ConvertTo-PlanText -Text ([string]$remediation) }
            })
        if (-not $ok -and $null -eq $skipReason) { $skipReason = $checkId; $failed = $true }
    }
    [pscustomobject]@{ SkipReason = $skipReason; Failed = $failed; Check = $checks.ToArray() }
}

function Get-PlanModuleRow {
    # One row of the plan for one entry of a resolved stage profile, and whether an unmet prerequisite of the module fails the exit code.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [string]$StageName,
        [Parameter(Mandatory)] [pscustomobject]$Entry,
        [Parameter(Mandatory)] [pscustomobject]$Descriptor,
        [Parameter(Mandatory)] [string]$ModuleRoot,
        [Parameter(Mandatory)] [pscustomobject]$Context
    )

    $id = [string]$Entry.id
    $preflight = if ($Entry.enabled) {
        Invoke-PlanPreflight -ModulePath ([System.IO.Path]::Combine($ModuleRoot, "$id.ps1")) -Entry $Entry -Context $Context
    }
    else {
        [pscustomobject]@{ SkipReason = 'disabled'; Failed = $false; Check = [object[]]@() }
    }

    $row = [pscustomobject][ordered]@{
        stage         = $StageName
        id            = $id
        willRun       = ($null -eq $preflight.SkipReason)
        skipReason    = $preflight.SkipReason
        mode          = [string]$Entry.mode
        required      = [bool]$Entry.required
        maturity      = [string](Get-PlanMember -InputObject $Descriptor -Name 'maturity')
        tier          = [string](Get-PlanMember -InputObject $Descriptor -Name 'tier')
        native        = [bool](Get-PlanMember -InputObject $Descriptor -Name 'native')
        prerequisites = $preflight.Check
        estimatedCost = Get-PlanCost -Billing (Get-PlanMember -InputObject $Descriptor -Name 'billing')
    }
    [pscustomobject]@{ Row = $row; Unmet = ([bool]$Entry.required -and $preflight.Failed) }
}

function ConvertFrom-PlanJsonElement {
    # A JSON value as plain values: an ordered dictionary, an array, a string, a boolean, a number or $null. ConvertFrom-Json is not used because
    # it reads a string that looks like a date as a date, and a message of a module must reach the plan exactly as the scan plan printed it.
    [CmdletBinding()]
    param([Parameter(Mandatory)] [System.Text.Json.JsonElement]$Element)

    switch ($Element.ValueKind) {
        'Object' {
            $table = [ordered]@{}
            foreach ($property in $Element.EnumerateObject()) { $table[$property.Name] = ConvertFrom-PlanJsonElement -Element $property.Value }
            $table
        }
        'Array' {
            $list = [System.Collections.Generic.List[object]]::new()
            foreach ($item in $Element.EnumerateArray()) { $list.Add((ConvertFrom-PlanJsonElement -Element $item)) }
            , $list.ToArray()
        }
        'String' { $Element.GetString() }
        'True' { $true }
        'False' { $false }
        'Number' { [double]::Parse($Element.GetRawText(), [System.Globalization.CultureInfo]::InvariantCulture) }
        default { $null }
    }
}

function Get-PlanScanDocument {
    # The plan of the stage scan as Get-ScanPlan.ps1 -Format Json prints it, as plain values. Only the parameters that are in -Argument are
    # passed on, so the scan plan keeps its own defaults for the rest. Its exit code is not read: requiredUnmet of the document says the same.
    [CmdletBinding()]
    [OutputType([System.Collections.IDictionary])]
    param(
        [Parameter(Mandatory)] [string]$ScanPlanPath,
        [Parameter(Mandatory)] [hashtable]$Argument
    )

    $printed = @(& $ScanPlanPath @Argument | Where-Object { $_ -is [string] })
    if ($printed.Count -eq 0) { throw 'Get-ScanPlan.ps1 printed no plan.' }
    $document = [System.Text.Json.JsonDocument]::Parse(($printed -join "`n"))
    try { ConvertFrom-PlanJsonElement -Element $document.RootElement }
    finally { $document.Dispose() }
}

function ConvertTo-PlanScanRow {
    # A row of the scan plan as a row of this plan: the same prerequisites and cost, with the stage and the maturity, tier and native of the
    # catalog descriptor of the module.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary]$Item,
        [AllowNull()] [object]$Descriptor
    )

    $prerequisites = [System.Collections.Generic.List[object]]::new()
    foreach ($check in @(Get-PlanMember -InputObject $Item -Name 'prerequisites')) {
        $prerequisites.Add([pscustomobject][ordered]@{
                id          = Get-PlanMember -InputObject $check -Name 'id'
                kind        = Get-PlanMember -InputObject $check -Name 'kind'
                ok          = Get-PlanMember -InputObject $check -Name 'ok'
                message     = Get-PlanMember -InputObject $check -Name 'message'
                remediation = Get-PlanMember -InputObject $check -Name 'remediation'
            })
    }
    $cost = Get-PlanMember -InputObject $Item -Name 'estimatedCost'
    [pscustomobject][ordered]@{
        stage         = 'scan'
        id            = [string]$Item['id']
        willRun       = [bool]$Item['willRun']
        skipReason    = Get-PlanMember -InputObject $Item -Name 'skipReason'
        mode          = [string]$Item['mode']
        required      = [bool]$Item['required']
        maturity      = [string](Get-PlanMember -InputObject $Descriptor -Name 'maturity')
        tier          = [string](Get-PlanMember -InputObject $Descriptor -Name 'tier')
        native        = [bool](Get-PlanMember -InputObject $Descriptor -Name 'native')
        prerequisites = $prerequisites.ToArray()
        estimatedCost = [pscustomobject][ordered]@{
            model    = Get-PlanMember -InputObject $cost -Name 'model'
            unit     = Get-PlanMember -InputObject $cost -Name 'unit'
            notes    = Get-PlanMember -InputObject $cost -Name 'notes'
            estimate = Get-PlanMember -InputObject $cost -Name 'estimate'
        }
    }
}

function Format-PlanTable {
    # The plan as lines of text: a title, two notes, one line for each module, and a section for each thing worth saying after them.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Row,
        [Parameter(Mandatory)] [string]$CellType,
        [Parameter(Mandatory)] [string[]]$StageName,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$RequiredUnmet,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]]$Warning,
        [Parameter()] [switch]$Offline
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    $running = @($Row | Where-Object { $_.willRun }).Count
    $lines.Add("Stage plan for CELL type '$CellType' (stages: $($StageName -join ', ')): $running of $(@($Row).Count) modules will run")
    $lines.Add('Note: "Will run" says that nothing known before the drill stops the module. What only a run knows, such as the references that the restore returns, is not judged.')
    # The second note says which way the plan was made: offline (a placeholder subscription) or with the signed-in CLI (a real one).
    $azureNote = if ($Offline) { 'this plan is offline: it reads no Azure, and a module that needs a read reports what it reports without a signed-in CLI; give a real -SubscriptionId to let the preflights read Azure.' }
    else { 'the preflights can read Azure with the signed-in CLI; plan REST requests are limited to GET and known read-query POSTs, and the plan does not run a guest command.' }
    $lines.Add("Note: $azureNote Every module gets a placeholder network of the twin group, so a prerequisite on the twin network is not judged either.")

    $table = [System.Collections.Generic.List[string[]]]::new()
    $table.Add([string[]]@('Stage', 'Module', 'Mode', 'Required', 'Will run', 'Skip reason', 'Estimated cost'))
    foreach ($item in $Row) {
        $cost = [string]$item.estimatedCost.estimate
        if (-not [string]::Equals($cost, 'none', [System.StringComparison]::Ordinal)) {
            $meters = @($item.estimatedCost.model, $item.estimatedCost.unit | Where-Object { -not [string]::IsNullOrEmpty($_) })
            if ($meters.Count -gt 0) { $cost = "$cost ($($meters -join ', '))" }
        }
        $table.Add([string[]]@(
                [string]$item.stage
                [string]$item.id
                [string]$item.mode
                $(if ($item.required) { 'yes' } else { 'no' })
                $(if ($item.willRun) { 'yes' } else { 'no' })
                $(if ($item.skipReason) { [string]$item.skipReason } else { '-' })
                $cost))
    }
    $widths = foreach ($column in 0..5) { (@($table | ForEach-Object { $_[$column].Length }) | Measure-Object -Maximum).Maximum + 2 }
    foreach ($cells in $table) {
        $lines.Add((@(foreach ($column in 0..5) { $cells[$column].PadRight($widths[$column]) }) -join '') + $cells[6])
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

function Get-PlanErrorMessage {
    # The messages of an error, cleaned: the library errors keep their list of messages in TargetObject.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.ErrorRecord]$ErrorRecord)

    $messages = if ($ErrorRecord.TargetObject -is [string[]]) { $ErrorRecord.TargetObject } else { @($ErrorRecord.Exception.Message) }
    foreach ($message in $messages) { ConvertTo-PlanText -Text ([string]$message) }
}

$rows = [System.Collections.Generic.List[object]]::new()
$requiredUnmet = [System.Collections.Generic.List[string]]::new()
$warnings = [System.Collections.Generic.List[string]]::new()
$stageNames = [string[]]@()
$asJson = $false
# A plan with no real subscription is offline until it has been made: the door of the modules and the Azure CLI on the PATH both refuse (AzureOffline.psm1).
$offlineState = $null
try {
    if (Test-PlaceholderSubscription -SubscriptionId $SubscriptionId) { $offlineState = Enter-AzureOffline }
    $stageNames = [string[]]@(Get-PlanStageName -Given $PSBoundParameters.ContainsKey('Stage') -Requested $Stage)
    if ([string]::Equals($Format, 'Json', [System.StringComparison]::Ordinal)) { $asJson = $true }
    elseif (-not [string]::Equals($Format, 'Table', [System.StringComparison]::Ordinal)) { throw 'The parameter Format must be Table or Json.' }
    if (-not $script:CellTypeSet.Contains($CellType)) { throw 'The parameter CellType must be one of validation-twin, recovery-twin-ephemeral, recovery-twin-persistent, forensic and analytics.' }

    $repoRoot = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $catalogRoot = Resolve-PlanFolder -Name 'CatalogRoot' -Given $PSBoundParameters.ContainsKey('CatalogRoot') -Value $CatalogRoot -Default (Join-Path $repoRoot 'src' 'manifests' 'catalog')
    $moduleRoot = Resolve-PlanFolder -Name 'StageModuleRoot' -Given $PSBoundParameters.ContainsKey('StageModuleRoot') -Value $StageModuleRoot -Default (Join-Path $PSScriptRoot 'stage-modules')
    $artifactsDir = Resolve-PlanFolder -Name 'ArtifactsDir' -Given $PSBoundParameters.ContainsKey('ArtifactsDir') -Value $ArtifactsDir -Default (Join-Path $repoRoot 'artifacts' 'stage-framework' 'plan')

    $manifest = [pscustomobject]@{}
    if ($PSBoundParameters.ContainsKey('ManifestPath')) { $manifest = ConvertTo-StageManifest -Path $ManifestPath }

    # The twin lookup of New-StageContext reads Azure unless Stage 1 names a network of the twin group, so the plan names one.
    $placeholderStage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "/subscriptions/$SubscriptionId/resourceGroups/$TwinRg/providers/Microsoft.Network/virtualNetworks/plan-placeholder" } } }
    $contextArgument = @{
        RunId          = $RunId
        SubscriptionId = $SubscriptionId
        Region         = $Region
        SourceCellRg   = $SourceCellRg
        TwinRg         = $TwinRg
        CellType       = $CellType
        ArtifactsDir   = $artifactsDir
        Manifest       = $manifest
        Stage1Result   = $placeholderStage1
    }

    $scanArgument = @{ Format = 'Json'; CellType = $CellType; CatalogPath = (Join-Path $catalogRoot 'scan-engines') }
    foreach ($name in @('ScanProfilePath', 'EngineRoot', 'SubscriptionId', 'Region', 'SourceCellRg', 'TwinRg', 'RunId', 'ArtifactsDir')) {
        if ($PSBoundParameters.ContainsKey($name)) { $scanArgument[$name] = $PSBoundParameters[$name] }
    }

    foreach ($stageName in $stageNames) {
        $descriptorById = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
        foreach ($descriptor in @(Get-StageModuleCatalog -CatalogRoot $catalogRoot -Stage $stageName)) { $descriptorById[[string]$descriptor.id] = $descriptor }
        $context = New-StageContext @contextArgument -Stage $stageName
        $stageRows = [System.Collections.Generic.List[object]]::new()
        $stageUnmet = [System.Collections.Generic.List[string]]::new()

        if ([string]::Equals($stageName, 'scan', [System.StringComparison]::Ordinal)) {
            $scanPlanPath = Join-Path $PSScriptRoot 'Get-ScanPlan.ps1'
            $scanDocument = Get-PlanScanDocument -ScanPlanPath $scanPlanPath -Argument $scanArgument
            foreach ($item in @($scanDocument['rows'])) {
                $stageRows.Add((ConvertTo-PlanScanRow -Item $item -Descriptor $descriptorById[[string]$item['id']]))
            }
            foreach ($id in @($scanDocument['requiredUnmet'])) { $stageUnmet.Add([string]$id) }
            foreach ($text in @($scanDocument['warnings'])) { $warnings.Add([string]$text) }
        }
        else {
            $resolveArgument = @{ Manifest = $manifest; CellType = $CellType; Stage = $stageName; CatalogRoot = $catalogRoot }
            if ($PSBoundParameters.ContainsKey('StageProfilePath')) { $resolveArgument['ProfilePath'] = $StageProfilePath }
            $resolved = @(Resolve-StageProfile @resolveArgument -WarningAction SilentlyContinue -WarningVariable resolverWarning)
            foreach ($warning in $resolverWarning) { $warnings.Add([string]$warning) }
            foreach ($entry in $resolved) {
                $planned = Get-PlanModuleRow -StageName $stageName -Entry $entry -Descriptor $descriptorById[[string]$entry.id] -ModuleRoot (Join-Path $moduleRoot $stageName) -Context $context
                $stageRows.Add($planned.Row)
                if ($planned.Unmet) { $stageUnmet.Add([string]$planned.Row.id) }
            }
        }

        $stageRows.Sort([System.Comparison[object]] { param($left, $right) [string]::CompareOrdinal([string]$left.id, [string]$right.id) })
        $stageUnmet.Sort([System.StringComparer]::Ordinal)
        $rows.AddRange($stageRows)
        $requiredUnmet.AddRange($stageUnmet)
    }
    Write-Verbose "Stage plan for '$CellType': $($rows.Count) module(s), $($requiredUnmet.Count) required module(s) with an unmet prerequisite"
}
catch {
    foreach ($message in @(Get-PlanErrorMessage -ErrorRecord $_)) { [Console]::Error.WriteLine("Get-StagePlan.ps1: $message") }
    exit 2
}
finally {
    if ($null -ne $offlineState) { Exit-AzureOffline -State $offlineState }
}

# A warning that two stages both raise (a manifest key that looks like a typo is read for every stage) is listed once.
$distinctWarning = [string[]]@($warnings | Select-Object -Unique)
if ($asJson) {
    ConvertTo-Json -Depth 10 -InputObject ([pscustomobject][ordered]@{
            schemaVersion = '1.0'
            cellType      = $CellType
            stages        = $stageNames
            rows          = $rows.ToArray()
            requiredUnmet = $requiredUnmet.ToArray()
            warnings      = $distinctWarning
        })
}
else {
    Format-PlanTable -Row $rows.ToArray() -CellType $CellType -StageName $stageNames -RequiredUnmet $requiredUnmet.ToArray() -Warning $distinctWarning -Offline:($null -ne $offlineState)
}

if ($requiredUnmet.Count -gt 0) { exit 1 }
exit 0
