#Requires -Version 7.4

# Helpers of the unit tests of the score trend (ScoreTrend*.Tests.ps1). Dot-source this file from a BeforeAll block; it is not a module, it runs nothing when it is loaded and it sets no strict mode.
# Every noun starts with Telemetry so that no name meets a name of another support file in the one Pester process that CI runs.

$script:TelemetrySupportRoot = $PSScriptRoot

function Get-TelemetryRepoRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    (Resolve-Path -LiteralPath (Join-Path $script:TelemetrySupportRoot '..' '..' '..')).Path
}

function New-TelemetryTrendRow {
    # A telemetry row of one drill as Invoke-ScanLogQuery gives it: TimeGenerated (a [datetime] of the kind Utc, Day days after 2026-10-01 02:00), ValidationId, ScoreVersion, ConfidenceScore and the
    # two measured objects. Rto and Rpo are lists of @{ w = workload; v = seconds or $null; verdict = 'met' (the default), 'missed' or 'unknown' (the default for a null v) }; none gives a null column.
    # -DrillLevel leaves out byWorkload (the point goes to the workload drill) and -AsJson holds the objects as JSON text.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [string]$Version = '2.0',
        [Parameter(Mandatory)][int]$Day,
        [object[]]$Rto = @(),
        [object[]]$Rpo = @(),
        [AllowNull()][object]$Confidence = 90,
        [switch]$DrillLevel,
        [switch]$AsJson
    )

    $build = {
        param([object[]]$Entry, [string]$Basis, [bool]$Drill, [bool]$Json)
        if ($Entry.Count -eq 0) { return $null }
        $items = @($Entry | ForEach-Object {
                $verdict = if ($_.ContainsKey('verdict')) { $_.verdict } elseif ($null -eq $_.v) { 'unknown' } else { 'met' }
                [ordered]@{ workload = $_.w; valueSeconds = $_.v; targetSeconds = 100000; verdict = $verdict }
            })
        $first = $items[0]
        $object = [ordered]@{ basis = $Basis; valueSeconds = $first.valueSeconds; targetSeconds = 100000; verdict = $first.verdict }
        if ($first.verdict -ceq 'unknown') { $object['reason'] = 'not-measured' }
        $object['source'] = 'platform'
        $object['confidence'] = 'high'
        $object['bound'] = 'exact'
        if (-not $Drill) { $object['byWorkload'] = [object[]]$items }
        if ($Json) { return (ConvertTo-Json -InputObject $object -Depth 10 -Compress) }
        [pscustomobject]$object
    }
    $time = [datetime]::new(2026, 10, 1, 2, 0, 0, [System.DateTimeKind]::Utc).AddDays($Day)
    [pscustomobject][ordered]@{
        TimeGenerated   = $time
        ValidationId    = ('val-{0}-{1:000}' -f $Version, $Day)
        ScoreVersion    = $Version
        ConfidenceScore = $Confidence
        MeasuredRto     = & $build $Rto 'rto-app' $DrillLevel.IsPresent $AsJson.IsPresent
        MeasuredRpo     = & $build $Rpo 'rpo' $DrillLevel.IsPresent $AsJson.IsPresent
    }
}

function Import-TelemetryTrendModule {
    # Plain imports of the repository copies, the libraries first (a library that is loaded already stays the loaded one). The record says which modules of the repository were loaded before this call, so that
    # Remove-TelemetryTrendModule leaves them alone: a module that another file loaded belongs to that file. -Orchestrator also loads the two modules that New-StageContext needs.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([switch]$Orchestrator)

    $root = Get-TelemetryRepoRoot
    $lib = Join-Path $root 'src' 'scripts' 'dr-pipeline' 'lib'
    $before = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) } | ForEach-Object { $_.Name })
    $name = @('ScanJson', 'ScanEngine.Common', 'ScanQuery', 'StageModule.Common')
    if ($Orchestrator) { $name += @('StageProfile', 'StageOrchestrator') }
    $name += 'ScoreTrend'
    foreach ($item in $name) { Import-Module -Name (Join-Path $lib "$item.psm1") -ErrorAction Stop }
    [pscustomobject]@{ Root = $root; Before = $before }
}

function Remove-TelemetryTrendModule {
    # Removes only the repository modules that the matching import added. Remove-Module also removes the modules that the removed one imported, so a module that was loaded before the import is made
    # read-only while the others go (the way the other files of this folder do it): an earlier file keeps its instance, and a mock that it made keeps working.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    $loaded = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($State.Root, [System.StringComparison]::OrdinalIgnoreCase) })
    $added = @($loaded | Where-Object { $_.Name -notin $State.Before } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = @($loaded | Where-Object { $_.Name -in $State.Before -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
    foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
    try { if ($added.Count -gt 0) { Remove-Module -Name $added -ErrorAction SilentlyContinue } }
    finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
}

function New-TelemetryTrendContext {
    # A context of the stage score that New-StageContext builds (never by hand: the Stage1Result keeps it from reading Azure), with a workspace and the CELL id that a caller adds (New-StageContext has no
    # such member). -OmitCell leaves the CellId member out, -CellId $null gives a member that is null, and a CELL id of any type can be given.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$ArtifactsDir,
        [AllowEmptyString()][string]$Workspace = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-logs/providers/Microsoft.OperationalInsights/workspaces/law-contoso',
        [AllowNull()][object]$CellId = 'vtwin-dev-001',
        [switch]$OmitCell,
        [Nullable[datetime]]$DeadlineUtc = $null
    )

    $subscription = '00000000-0000-0000-0000-000000000000'
    $arguments = @{
        Stage               = 'score'
        RunId               = 'trend-001'
        SubscriptionId      = $subscription
        Region              = 'westus3'
        SourceCellRg        = 'rg-source'
        TwinRg              = 'rg-twin'
        CellType            = 'validation-twin'
        Stage1Result        = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "/subscriptions/$subscription/resourceGroups/rg-twin/providers/Microsoft.Network/virtualNetworks/vnet-trend" } } }
        ArtifactsDir        = $ArtifactsDir
        WorkspaceResourceId = $Workspace
        DeadlineUtc         = $(if ($null -ne $DeadlineUtc) { $DeadlineUtc } else { [datetime]::new(2099, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc) })
    }
    $context = New-StageContext @arguments
    if (-not $OmitCell) { Add-Member -InputObject $context -NotePropertyName 'CellId' -NotePropertyValue $CellId }
    $context
}

function New-TelemetryTrendFailure {
    # The errors that Invoke-ScanLogQuery lets through, as the real door makes them. -Kind status gives the ScanAzRestFailed of the HTTP status -Status, deadline a ScanDeadlineExceeded, table the typed TableNotFound
    # (an InvalidOperationException in an ErrorRecord whose id is exactly TableNotFound) and workspace the ArgumentException that Get-WorkspaceCustomerId throws for an id that is no workspace (-ParamName names the parameter).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param(
        [Parameter(Mandatory)][ValidateSet('status', 'deadline', 'table', 'workspace', IgnoreCase = $false)][string]$Kind,
        [int]$Status = 500,
        [string]$ParamName = 'Context'
    )

    $invalid = [System.Management.Automation.ErrorCategory]::InvalidOperation
    switch ($Kind) {
        'status' {
            $failure = [ScanAzRestFailed]::new(1, $Status, $null, [string[]]@(), "az rest POST failed: exit code 1, status $Status, service code none.")
            return [System.Management.Automation.ErrorRecord]::new($failure, 'ScanAzRestFailed', $invalid, $null)
        }
        'deadline' { return [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.'), 'ScanDeadlineExceeded', $invalid, $null) }
        'table' { return [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('The table does not exist.'), 'TableNotFound', [System.Management.Automation.ErrorCategory]::ObjectNotFound, 'BCDRValidationResult_CL') }
        default { return [System.Management.Automation.ErrorRecord]::new([System.ArgumentException]::new('The context needs a WorkspaceResourceId that is the resource id of a Log Analytics workspace.', $ParamName), 'ArgumentException', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null) }
    }
}

function Invoke-TelemetryTrendRun {
    # One run of Invoke-ScoreTrend over a context that New-TelemetryTrendContext builds: -ContextArgument holds the parameters of that function, -Option the options of the module.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ArtifactsDir,
        [hashtable]$Option = @{},
        [hashtable]$ContextArgument = @{},
        [switch]$Preflight
    )

    $context = New-TelemetryTrendContext -ArtifactsDir $ArtifactsDir @ContextArgument
    $arguments = @{ Context = $context; Options = $Option }
    if ($Preflight) { $arguments['Preflight'] = $true }
    Invoke-ScoreTrend @arguments
}

function Get-TelemetryTrendWarning {
    # The warnings that the check of a result gives (the registry warning of an unavailable reason that the registry does not list is the one that counts).
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][object]$Result)

    [string[]]@((Test-StageModuleResult -Result $Result).Warnings)
}

function New-TelemetryTrendGolden {
    # Five drills of one CELL, newest first as the query answers them: the RTO of web jumps in the last drill (100, 100, 100, 100, 200), the RPO of db falls (200, 200, 200, 200, 100), the RTO of db and the
    # confidence stay (100 and 90), and cache has the last two drills only. The series, in order: cache rto (2 points, too few), db rpo (improving), db rto (stable), drill confidence (stable), web rto (worsening).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([object[]])]
    param()

    $web = @(100, 100, 100, 100, 200)
    $dbRpo = @(200, 200, 200, 200, 100)
    $row = foreach ($day in 0..4) {
        $rto = @(@{ w = 'web'; v = $web[$day] }, @{ w = 'db'; v = 100 })
        if ($day -ge 3) { $rto += @{ w = 'cache'; v = 10 } }
        New-TelemetryTrendRow -Day $day -Rto $rto -Rpo @(@{ w = 'db'; v = $dbRpo[$day] }) -Confidence 90
    }
    [object[]]@($row | Sort-Object -Property TimeGenerated -Descending)
}
