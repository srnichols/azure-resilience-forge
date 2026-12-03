#Requires -Version 7.4

# Helpers of the MeasuredRecovery*.Tests.ps1 files. Dot-source this file from a BeforeAll block; it is not a module, it runs nothing
# when it is loaded and it sets no strict mode. A fixture is read in two representations: as text (System.Text.Json, so that an instant stays text,
# in ordered dictionaries) and as ConvertFrom-Json gives it (an instant becomes a [datetime] of a kind that the text decides).

$script:MeasuredSupportRoot = $PSScriptRoot

# The test's own copy of the eight clock names and their units (the oracle that the module's constants block is compared with).
$script:MeasuredClockUnit = [ordered]@{
    'restore.requested'             = 'utc'
    'restore.job.started'           = 'utc'
    'restore.job.completed'         = 'utc'
    'restore.data.ready'            = 'utc'
    'restore.recoverypoint.created' = 'utc'
    'restore.recoverypoint.age'     = 's'
    'replication.rpo'               = 's'
    'app.ready'                     = 'utc'
}

function Get-MeasuredRepoRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    (Resolve-Path -LiteralPath (Join-Path $script:MeasuredSupportRoot '..' '..' '..')).Path
}

function Get-MeasuredModulePath {
    # The module under test: the copy that FORGE_MEASURED_MODULE names (a mutant of the harness) or the repository's.
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $override = [System.Environment]::GetEnvironmentVariable('FORGE_MEASURED_MODULE')
    if (-not [string]::IsNullOrWhiteSpace($override)) { return $override }
    Join-Path (Get-MeasuredRepoRoot) 'src' 'scripts' 'dr-pipeline' 'lib' 'MeasuredRecovery.psm1'
}

function Import-MeasuredModule {
    # Plain import of the repository copy. A copy named by FORGE_MEASURED_MODULE is imported with -Force: it is a mutant and runs in a child pwsh of its own.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $path = Get-MeasuredModulePath
    $before = @(Get-Module -All -Name 'MeasuredRecovery')
    $mutant = -not [string]::IsNullOrWhiteSpace([System.Environment]::GetEnvironmentVariable('FORGE_MEASURED_MODULE'))
    if ($mutant) { Import-Module -Name $path -Force -ErrorAction Stop }
    else { Import-Module -Name $path -ErrorAction Stop }
    [pscustomobject]@{ Path = $path; Before = $before; Mutant = $mutant }
}

function Remove-MeasuredModule {
    # Removes the module only when this file's import loaded it: a module that was loaded before belongs to whoever loaded it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    if (@($State.Before).Count -eq 0) { Remove-Module -Name 'MeasuredRecovery' -Force -ErrorAction SilentlyContinue }
}

function ConvertFrom-MeasuredJsonElement {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    $kind = $Element.ValueKind
    if ($kind -eq [System.Text.Json.JsonValueKind]::Object) {
        $map = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($property in $Element.EnumerateObject()) { $map.Add($property.Name, (ConvertFrom-MeasuredJsonElement -Element $property.Value)) }
        return $map
    }
    if ($kind -eq [System.Text.Json.JsonValueKind]::Array) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Element.EnumerateArray()) { $items.Add((ConvertFrom-MeasuredJsonElement -Element $item)) }
        return , $items.ToArray()
    }
    if ($kind -eq [System.Text.Json.JsonValueKind]::String) { return $Element.GetString() }
    if ($kind -eq [System.Text.Json.JsonValueKind]::True) { return $true }
    if ($kind -eq [System.Text.Json.JsonValueKind]::False) { return $false }
    if ($kind -eq [System.Text.Json.JsonValueKind]::Number) {
        $whole = 0L
        if ($Element.GetRawText() -cmatch '\A-?(0|[1-9][0-9]*)\z' -and $Element.TryGetInt64([ref]$whole)) { return $whole }
        return $Element.GetDouble()
    }
    $null
}

function Read-MeasuredJsonText {
    # The tree of a JSON text with every string kept as text.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)

    $document = [System.Text.Json.JsonDocument]::Parse($Text)
    try { ConvertFrom-MeasuredJsonElement -Element $document.RootElement }
    finally { $document.Dispose() }
}

function Get-MeasuredFixturePath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('input', 'expected')][string]$Kind
    )

    Join-Path (Get-MeasuredRepoRoot) 'tests' 'scoring' 'fixtures' 'measured' "$Name.$Kind.json"
}

function Read-MeasuredFixture {
    # The fixture as text (an ordered dictionary tree) or as ConvertFrom-Json gives it (the instants of an input become [datetime]).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('input', 'expected')][string]$Kind,
        [ValidateSet('text', 'json')][string]$As = 'text'
    )

    $raw = [System.IO.File]::ReadAllText((Get-MeasuredFixturePath -Name $Name -Kind $Kind))
    if ($As -ceq 'json') { return (ConvertFrom-Json -InputObject $raw -Depth 30) }
    Read-MeasuredJsonText -Text $raw
}

function ConvertTo-MeasuredTree {
    # What a function returned, as the text tree that a fixture file gives (the JSON text is the contract of the output).
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()]$InputObject)

    Read-MeasuredJsonText -Text (ConvertTo-Json -InputObject $InputObject -Depth 30 -Compress)
}

function Compare-MeasuredTree {
    # One line per difference, empty when the trees are equal. Objects are compared by member (not by order), numbers within 1e-9, strings ordinally.
    [CmdletBinding()]
    param(
        [AllowNull()]$Expected,
        [AllowNull()]$Actual,
        [string]$Path = '$'
    )

    if ($Expected -is [System.Collections.IDictionary]) {
        if ($Actual -isnot [System.Collections.IDictionary]) { "$Path : expected an object"; return }
        foreach ($key in $Expected.Keys) {
            if (-not $Actual.Contains($key)) { "$Path.$key : missing"; continue }
            Compare-MeasuredTree -Expected $Expected[$key] -Actual $Actual[$key] -Path "$Path.$key"
        }
        foreach ($key in $Actual.Keys) { if (-not $Expected.Contains($key)) { "$Path.$key : unexpected member" } }
        return
    }
    if ($Expected -is [System.Array]) {
        if ($Actual -isnot [System.Array]) { "$Path : expected a list"; return }
        if ($Expected.Length -ne $Actual.Length) { "$Path : expected $($Expected.Length) item(s), got $($Actual.Length)"; return }
        for ($index = 0; $index -lt $Expected.Length; $index++) { Compare-MeasuredTree -Expected $Expected[$index] -Actual $Actual[$index] -Path "$Path[$index]" }
        return
    }
    if ($null -eq $Expected) { if ($null -ne $Actual) { "$Path : expected null" }; return }
    if ($Expected -is [string]) {
        if ($Actual -isnot [string] -or -not [string]::Equals($Expected, $Actual, [System.StringComparison]::Ordinal)) { "$Path : expected the text '$Expected'" }
        return
    }
    if ($Expected -is [bool]) { if ($Actual -isnot [bool] -or $Expected -ne $Actual) { "$Path : expected $Expected" }; return }
    if ($Actual -is [string] -or $Actual -is [bool] -or $null -eq $Actual -or $Actual -is [System.Collections.IEnumerable]) { "$Path : expected the number $Expected"; return }
    if ([math]::Abs([double]$Expected - [double]$Actual) -gt 1e-9) { "$Path : expected $Expected, got $Actual" }
}

function Edit-MeasuredTree {
    # Sets members of a tree at dotted paths (a number indexes a list) and removes members; returns the tree. The tree is changed in place.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Tree,
        [hashtable]$Set = @{},
        [string[]]$Remove = @()
    )

    $walk = {
        param($Root, [string]$DottedPath)
        $segments = $DottedPath.Split('.')
        $node = $Root
        for ($index = 0; $index -lt $segments.Length - 1; $index++) {
            $node = if ($node -is [System.Array]) { $node[[int]$segments[$index]] } else { $node[$segments[$index]] }
        }
        , @($node, $segments[$segments.Length - 1])
    }
    foreach ($path in $Set.Keys) {
        $target = & $walk $Tree $path
        if ($target[0] -is [System.Array]) { $target[0][[int]$target[1]] = $Set[$path] } else { $target[0][$target[1]] = $Set[$path] }
    }
    foreach ($path in $Remove) {
        $target = & $walk $Tree $path
        $target[0].Remove($target[1])
    }
    $Tree
}

function Get-MeasuredSchemaText {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    [System.IO.File]::ReadAllText((Join-Path (Get-MeasuredRepoRoot) 'src' 'scripts' 'dr-pipeline' 'schema' 'measured-recovery-metrics.schema.json'))
}

function Get-StageResultSchemaText {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    [System.IO.File]::ReadAllText((Join-Path (Get-MeasuredRepoRoot) 'src' 'scripts' 'dr-pipeline' 'schema' 'stage-module-result.schema.json'))
}

function Test-MeasuredDocument {
    # The verdict of Test-Json for one document, as a boolean. A schema that cannot be parsed answers True for everything, so the callers prove
    # first that the schema refuses an empty object.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Json,
        [Parameter(Mandatory)][string]$SchemaText
    )

    [bool](Test-Json -Json $Json -Schema $SchemaText -ErrorAction SilentlyContinue)
}

function Get-MeasuredInstantText {
    # The text of an instant a number of seconds (to the tick) after 2026-10-22T10:00:00Z, in the one form that the module writes.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][double]$AfterSeconds)

    [datetime]::new(2026, 10, 22, 10, 0, 0, [System.DateTimeKind]::Utc).AddTicks([long][math]::Round($AfterSeconds * 1e7)).ToString("yyyy-MM-dd'T'HH:mm:ss.FFFFFFF'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function New-MeasuredMeasurement {
    # One stage-result measurement as a hashtable; the unit is the one of the canonical name unless -Unit says another.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][AllowNull()]$Value,
        [string]$Source = 'platform',
        [string]$Unit = ''
    )

    $resolved = if ($Unit.Length -gt 0) { $Unit } elseif ($script:MeasuredClockUnit.Contains($Name)) { $script:MeasuredClockUnit[$Name] } else { 's' }
    [ordered]@{ name = $Name; value = $Value; unit = $resolved; source = $Source; observedAt = '2026-10-22T12:00:00Z' }
}

function New-MeasuredResult {
    # One stage-module result reduced to what the module reads: the module id and the measurements (a list, always).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [string]$ModuleId = 'restore-provider',
        [AllowEmptyCollection()][object[]]$Measurement = @()
    )

    [ordered]@{ stage = 'restore'; module = [ordered]@{ id = $ModuleId; version = '1.0.0' }; measurements = [object[]]@($Measurement) }
}

function Get-InstantMeasurement {
    [CmdletBinding()]
    param([string]$Name, [double]$At, [string]$Source = 'platform')

    New-MeasuredMeasurement -Name $Name -Value (Get-MeasuredInstantText -AfterSeconds $At) -Source $Source
}

function Get-DurationMeasurement {
    [CmdletBinding()]
    param([string]$Name, [double]$Seconds, [string]$Source = 'platform')

    New-MeasuredMeasurement -Name $Name -Value $Seconds -Source $Source
}

# The offsets (seconds after 2026-10-22T10:00:00Z) and the durations of the fixed measurements that the clock tests use.
$script:Offset = @{
    'restore.requested' = 0; 'restore.job.started' = 60; 'restore.data.ready' = 600; 'restore.job.completed' = 900
    'app.ready' = 1200; 'restore.recoverypoint.created' = -300
}
$script:Duration = @{ 'restore.recoverypoint.age' = 123; 'replication.rpo' = 77 }

function Get-FixedMeasurement {
    [CmdletBinding()]
    param([string]$Name, [string]$Source = 'platform')

    if ($script:Offset.ContainsKey($Name)) { return (Get-InstantMeasurement -Name $Name -At $script:Offset[$Name] -Source $Source) }
    Get-DurationMeasurement -Name $Name -Seconds $script:Duration[$Name] -Source $Source
}

function Invoke-Recovery {
    # The output of one call as a text tree (the one contract of the output is its JSON).
    [CmdletBinding()]
    param([object[]]$Result = @(), [object[]]$Target = @(), $Estimate = $null, $Workload = $null)

    $arguments = @{ Results = [object[]]$Result; Targets = [object[]]$Target }
    if ($null -ne $Estimate) { $arguments['Estimates'] = $Estimate }
    if ($null -ne $Workload) { $arguments['Workloads'] = $Workload }
    ConvertTo-MeasuredTree -InputObject (Get-MeasuredRecovery @arguments)
}

function Get-Row {
    # The one row of a workload and a metric, as a list of one (index it with [0]: a dictionary would answer an integer index with its first value).
    [CmdletBinding()]
    param($Output, [string]$Workload, [string]$Metric)

    $rows = @($Output['comparison'] | Where-Object { [string]::Equals($_['workload'], $Workload, [System.StringComparison]::Ordinal) -and [string]::Equals($_['metric'], $Metric, [System.StringComparison]::Ordinal) })
    if ($rows.Count -ne 1) { throw "expected one comparison row for '$Workload' and '$Metric', found $($rows.Count)" }
    , @($rows[0])
}
