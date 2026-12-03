#Requires -Version 7.4

# Helpers of the ScoreV2*.Tests.ps1 files. Dot-source this file from a BeforeAll block; it is not a module, it runs nothing when it is loaded and it sets no
# strict mode. Every noun starts with Score so that no name meets a name of another support file in the one Pester process that CI runs.

$script:ScoreSupportRoot = $PSScriptRoot

# The sixteen cases of the fixture folder and the seven that are golden (hand computed, with a derivation).
$script:ScoreCaseName = @(
    's01-all-complete-pass', 's02-partial-coverage', 's03-recommended-not-run', 's04-missed-rto-cap', 's05-unknown-rpo', 's06-gate-high-finding', 's07-rounding-midpoint-even'
    's08-scan-only', 's09-required-incomplete', 's10-corroboration-no-effect', 's11-self-reported-ignored', 's12-empty-dimension', 's13-not-applicable-and-weight-zero'
    's14-severity-table', 's15-missed-and-unknown', 's16-stage-gate-failed'
)
$script:ScoreGoldenCount = 7

# ---- where things are ----

function Get-ScoreRepoRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    (Resolve-Path -LiteralPath (Join-Path $script:ScoreSupportRoot '..' '..' '..')).Path
}

function Get-ScoreV2ModulePath {
    # The module under test: the copy that FORGE_SCOREV2_MODULE names (a mutant of the harness) or the repository's.
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $override = [System.Environment]::GetEnvironmentVariable('FORGE_SCOREV2_MODULE')
    if (-not [string]::IsNullOrWhiteSpace($override)) { return $override }
    Join-Path (Get-ScoreRepoRoot) 'src' 'scripts' 'dr-pipeline' 'lib' 'ScoreV2.psm1'
}

function Get-ScoreSiblingPath {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    Join-Path (Get-ScoreRepoRoot) 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanEngine.Common.psm1'
}

function Get-ScoreFixtureFolder {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    Join-Path (Get-ScoreRepoRoot) 'tests' 'scoring' 'fixtures' 'score'
}

function Get-ScoreFixturePath {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('input', 'expected')][string]$Kind
    )

    Join-Path (Get-ScoreFixtureFolder) "$Name.$Kind.json"
}

# ---- loading the module ----

function Import-ScoreV2Module {
    # The repository copy of ScanEngine.Common is imported first, plainly (so that a copy of the module in another folder, a mutant, finds the two helpers through the caller),
    # then the module under test. What was loaded before is recorded, so that Remove-ScoreV2Module takes away only what this call loaded.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $before = @(Get-Module -All -Name 'ScanEngine.Common', 'ScoreV2' | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Path = $_.Path } })
    Import-Module -Name (Get-ScoreSiblingPath) -ErrorAction Stop
    $path = Get-ScoreV2ModulePath
    $mutant = -not [string]::IsNullOrWhiteSpace([System.Environment]::GetEnvironmentVariable('FORGE_SCOREV2_MODULE'))
    if ($mutant) { Import-Module -Name $path -Force -ErrorAction Stop }
    else { Import-Module -Name $path -ErrorAction Stop }
    [pscustomobject]@{ Path = $path; Before = $before; Mutant = $mutant }
}

function Remove-ScoreV2Module {
    # Removes the module under test and the sibling only when this file's import loaded them: a module that was loaded before belongs to whoever loaded it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    if (@($State.Before | Where-Object { $_.Name -ceq 'ScoreV2' }).Count -eq 0) { Remove-Module -Name 'ScoreV2' -Force -ErrorAction SilentlyContinue }
    if (@($State.Before | Where-Object { $_.Name -ceq 'ScanEngine.Common' }).Count -eq 0) { Remove-Module -Name 'ScanEngine.Common' -Force -ErrorAction SilentlyContinue }
}

# ---- JSON: a tree of ordered dictionaries with every string kept as text ----

function ConvertFrom-ScoreJsonElement {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    $kind = $Element.ValueKind
    if ($kind -eq [System.Text.Json.JsonValueKind]::Object) {
        $map = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($property in $Element.EnumerateObject()) { $map.Add($property.Name, (ConvertFrom-ScoreJsonElement -Element $property.Value)) }
        return $map
    }
    if ($kind -eq [System.Text.Json.JsonValueKind]::Array) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Element.EnumerateArray()) { $items.Add((ConvertFrom-ScoreJsonElement -Element $item)) }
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

function Read-ScoreJsonText {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)

    $document = [System.Text.Json.JsonDocument]::Parse($Text)
    try { ConvertFrom-ScoreJsonElement -Element $document.RootElement }
    finally { $document.Dispose() }
}

function Read-ScoreFixture {
    # A case file as a text tree (ordered dictionaries; the form of a caller that read the file with System.Text.Json) or as ConvertFrom-Json gives it (custom objects).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][ValidateSet('input', 'expected')][string]$Kind,
        [ValidateSet('text', 'json')][string]$As = 'text'
    )

    $raw = [System.IO.File]::ReadAllText((Get-ScoreFixturePath -Name $Name -Kind $Kind))
    if ($As -ceq 'json') { return (ConvertFrom-Json -InputObject $raw -Depth 30) }
    Read-ScoreJsonText -Text $raw
}

function Read-ScoreDefinition {
    [CmdletBinding()]
    param()

    Read-ScoreJsonText -Text ([System.IO.File]::ReadAllText((Join-Path (Get-ScoreFixtureFolder) 'definition.json')))
}

function Get-ScoreConstantDifference {
    # One line for each difference between definition.json (as a text tree) and the constants block of the module under test: empty when the two agree. The constants are script
    # variables of the module, so they are read through its own session state.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)]$Definition,
        [Parameter(Mandatory)][System.Management.Automation.PSModuleInfo]$Module
    )

    $read = { param($name) Get-Variable -Name $name -Scope Script -ValueOnly }
    $same = { param($left, $right) [double]$left -eq [double]$right }
    $line = [System.Collections.Generic.List[string]]::new()

    if ((& $Module $read 'ScoreVersion') -cne $Definition['version']) { $line.Add('version') }
    $weight = & $Module $read 'DimensionWeight'
    if ($weight.Count -ne $Definition['dimensionWeights'].Count) { $line.Add('dimensionWeights: the count') }
    foreach ($key in $Definition['dimensionWeights'].Keys) {
        if (-not $weight.ContainsKey($key) -or -not (& $same $weight[$key] $Definition['dimensionWeights'][$key])) { $line.Add("dimensionWeights.$key") }
    }
    $map = & $Module $read 'StageDimension'
    if ($map.Count -ne $Definition['stageDimension'].Count) { $line.Add('stageDimension: the count') }
    foreach ($key in $Definition['stageDimension'].Keys) {
        if (-not $map.ContainsKey($key) -or $map[$key] -cne $Definition['stageDimension'][$key]) { $line.Add("stageDimension.$key") }
    }
    $order = & $Module $read 'StageOrder'
    if (($order -join ',') -cne ($Definition['stageOrder'] -join ',')) { $line.Add('stageOrder') }
    $outside = @($order | Where-Object { -not $map.ContainsKey($_) })
    if (($outside -join ',') -cne ($Definition['outsideEveryDimension'] -join ',')) { $line.Add('outsideEveryDimension') }
    if (-not (& $same (& $Module $read 'PassThreshold') $Definition['passThreshold'])) { $line.Add('passThreshold') }
    $grade = & $Module $read 'Grade'
    $expected = @($Definition['grades'])
    if (@($grade).Count -ne $expected.Count) { $line.Add('grades: the count') }
    else {
        for ($index = 0; $index -lt $expected.Count; $index++) {
            if (@($grade)[$index].Name -cne $expected[$index]['name'] -or -not (& $same @($grade)[$index].From $expected[$index]['from'])) { $line.Add("grades[$index]") }
        }
    }
    if (-not (& $same (& $Module $read 'RecoveryCap') $Definition['recoveryCap'])) { $line.Add('recoveryCap') }
    if (-not (& $same (& $Module $read 'DimensionDecimals') $Definition['dimensionDecimals'])) { $line.Add('dimensionDecimals') }
    if (-not (& $same (& $Module $read 'OverallDecimals') $Definition['overallDecimals'])) { $line.Add('overallDecimals') }
    if ((& $Module $read 'Rounding').ToString() -cne $Definition['rounding']) { $line.Add('rounding') }
    if (-not (& $same (& $Module $read 'ReasonLimit') $Definition['reasonLimit'])) { $line.Add('reasonLimit') }
    $template = & $Module $read 'ReasonTemplate'
    if ((@($template.PSObject.Properties | ForEach-Object { $_.Value }) -join '|') -cne ($Definition['reasonCodes'] -join '|')) { $line.Add('reasonCodes') }
    $corroboration = & $Module $read 'CorroborationModule'
    if ($corroboration.Count -ne $Definition['corroborationModules'].Count) { $line.Add('corroborationModules: the count') }
    foreach ($name in $Definition['corroborationModules']) { if (-not $corroboration.Contains($name)) { $line.Add("corroborationModules.$name") } }
    $line.ToArray()
}

function ConvertTo-ScoreTree {
    # What a function returned, as the text tree that a case file gives (the JSON text is the contract of the output).
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()]$InputObject)

    Read-ScoreJsonText -Text (ConvertTo-Json -InputObject $InputObject -Depth 30 -Compress)
}

function Compare-ScoreTree {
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
            Compare-ScoreTree -Expected $Expected[$key] -Actual $Actual[$key] -Path "$Path.$key"
        }
        foreach ($key in $Actual.Keys) { if (-not $Expected.Contains($key)) { "$Path.$key : unexpected member" } }
        return
    }
    if ($Expected -is [System.Array]) {
        if ($Actual -isnot [System.Array]) { "$Path : expected a list"; return }
        if ($Expected.Length -ne $Actual.Length) { "$Path : expected $($Expected.Length) item(s), got $($Actual.Length)"; return }
        for ($index = 0; $index -lt $Expected.Length; $index++) { Compare-ScoreTree -Expected $Expected[$index] -Actual $Actual[$index] -Path "$Path[$index]" }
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

function Edit-ScoreTree {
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
            # Plain assignments: an if used as an expression would unroll a list of one item into the item.
            if ($node -is [System.Array]) { $node = $node[[int]$segments[$index]] } else { $node = $node[$segments[$index]] }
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

# ---- the schemas ----

function Get-ScoreV2SchemaText {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    [System.IO.File]::ReadAllText((Join-Path (Get-ScoreRepoRoot) 'src' 'scripts' 'dr-pipeline' 'schema' 'score-v2-result.schema.json'))
}

function Get-ScoreC204SchemaText {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    [System.IO.File]::ReadAllText((Join-Path (Get-ScoreRepoRoot) 'src' 'scripts' 'dr-pipeline' 'schema' 'measured-recovery-metrics.schema.json'))
}

function Test-ScoreDocument {
    # The verdict of Test-Json for one document, as a boolean. A schema that cannot be parsed answers True for everything, so the callers prove first that the schema refuses {}.
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Json,
        [Parameter(Mandatory)][string]$SchemaText
    )

    [bool](Test-Json -Json $Json -Schema $SchemaText -ErrorAction SilentlyContinue)
}

function Remove-ScoreDerivation {
    # The JSON text of a case file without its top-level derivation member, which is the one member of an expected file that the closed schema does not know. A text without the member
    # comes back as it is, and nothing else is removed: a member that the schema does not know still fails the validation afterwards.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Json)

    $tree = Read-ScoreJsonText -Text $Json
    if ($tree -is [System.Collections.IDictionary] -and $tree.Contains('derivation')) { $tree.Remove('derivation') }
    ConvertTo-Json -InputObject $tree -Depth 30 -Compress
}

function Get-ScoreReasonPattern {
    # The pattern of each reason template of definition.json, as the schema holds it: ^ then the literal parts escaped and each <name> as its token class, then \z; and the pattern of the
    # entry that counts the reasons that were left out.
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][string[]]$Template,
        [Parameter(Mandatory)][string[]]$Stage,
        [Parameter(Mandatory)][string[]]$Dimension,
        [Parameter(Mandatory)][string[]]$Reason
    )

    $class = @{
        stage     = '(?:' + ($Stage -join '|') + ')'
        module    = '[a-z0-9][a-z0-9-]{0,63}'
        dimension = '(?:' + ($Dimension -join '|') + ')'
        workload  = '[^/]{1,128}'
        metric    = '(?:rto|rpo)'
        reason    = '(?:' + ($Reason -join '|') + ')'
        count     = '[1-9][0-9]*'
    }
    $all = @($Template) + @('reasons-truncated:<count>')
    foreach ($text in $all) {
        $builder = [System.Text.StringBuilder]::new('^')
        $position = 0
        while ($true) {
            $open = $text.IndexOf('<', $position, [System.StringComparison]::Ordinal)
            if ($open -lt 0) { [void]$builder.Append([regex]::Escape($text.Substring($position))); break }
            $close = $text.IndexOf('>', $open, [System.StringComparison]::Ordinal)
            [void]$builder.Append([regex]::Escape($text.Substring($position, $open - $position))).Append($class[$text.Substring($open + 1, $close - $open - 1)])
            $position = $close + 1
        }
        [void]$builder.Append('\z')
        $builder.ToString()
    }
}

# ---- the cases ----

function Get-ScoreV2Argument {
    # The arguments of Get-ScoreV2 that one case input holds, whether the tree is a dictionary (what System.Text.Json gives) or what ConvertFrom-Json gives.
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Case)

    $read = {
        param($Tree, [string]$Name)
        if ($Tree -is [System.Collections.IDictionary]) {
            if ($Tree.Contains($Name)) { return , $Tree[$Name] }
            return $null
        }
        $property = $Tree.PSObject.Properties[$Name]
        if ($null -ne $property) { return , $property.Value }
        $null
    }
    @{
        StageResults = (& $read $Case 'stageResults'); Measurements = (& $read $Case 'measurements'); Targets = (& $read $Case 'targets')
        Recommended = (& $read $Case 'recommended'); Weights = (& $read $Case 'weights'); Gates = (& $read $Case 'gates')
    }
}

function Get-ScoreCaseFile {
    # The names of the JSON files of the fixture folder, and the cases that they make: every <case>.input.json has a <case>.expected.json and the other way round, and the only other
    # file is definition.json. Returns the case names; throws a sentence that names what is wrong.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([string]$Folder = (Get-ScoreFixtureFolder))

    $names = @(Get-ChildItem -LiteralPath $Folder -File | ForEach-Object { $_.Name })
    $cases = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $names) {
        if ([string]::Equals($name, 'definition.json', [System.StringComparison]::Ordinal)) { continue }
        if ($name -cmatch '\A([a-z0-9][a-z0-9-]*)\.(input|expected)\.json\z') { if ($Matches[2] -ceq 'input') { $cases.Add($Matches[1]) } }
        else { throw "the fixture folder holds a file that is no definition.json, <case>.input.json or <case>.expected.json: $name" }
    }
    foreach ($case in $cases) { if ("$case.expected.json" -cnotin $names) { throw "the case $case has an input and no expected file" } }
    foreach ($name in $names) { if ($name.EndsWith('.expected.json', [System.StringComparison]::Ordinal) -and ($name -creplace '\.expected\.json\z', '') -cnotin $cases) { throw "the file $name has no input" } }
    [string[]]@($cases | Sort-Object)
}

# ---- made-up inputs ----

function New-ScoreFinding {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Severity)

    @{ id = "f-$Severity"; severity = $Severity; category = 'posture'; title = 'A made-up finding' }
}

function New-ScoreModule {
    # One module result in the members that the engine reads (a stage-module result, abridged).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Stage,
        [Parameter(Mandatory)][string]$Id,
        [string]$Mode = 'advisory',
        [bool]$Required = $false,
        [string]$State = 'complete',
        [double]$Fraction = 1.0,
        [string[]]$Severity = @()
    )

    @{
        stage = $Stage; module = @{ id = $Id }; mode = $Mode; required = $Required
        coverage = @{ state = $State; fraction = $Fraction }
        findings = [object[]]@($Severity | ForEach-Object { New-ScoreFinding -Severity $_ })
    }
}

function Get-ScoreStandardResult {
    # The seven modules of the golden cases, all complete with no finding (the two scan modules and nothing else may be given another id or state by the caller afterwards).
    [CmdletBinding()]
    param()

    , @(
        (New-ScoreModule -Stage 'restore' -Id 'restore-provider')
        (New-ScoreModule -Stage 'integrity' -Id 'integrity-check')
        (New-ScoreModule -Stage 'protect' -Id 'protection-posture')
        (New-ScoreModule -Stage 'deploy' -Id 'twin-builder')
        (New-ScoreModule -Stage 'functional' -Id 'functional-probes')
        (New-ScoreModule -Stage 'scan' -Id 'malware-scan')
        (New-ScoreModule -Stage 'scan' -Id 'posture-scan')
    )
}

function New-ScoreFourModuleResult {
    # Four modules, one for each dimension, each complete with no finding unless the caller gives the arguments of New-ScoreModule for it (Severity, State, Fraction).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([hashtable]$Data = @{}, [hashtable]$Infra = @{}, [hashtable]$Recovery = @{}, [hashtable]$Security = @{})

    , @(
        (New-ScoreModule -Stage 'restore' -Id 'restore-provider' @Data)
        (New-ScoreModule -Stage 'protect' -Id 'protection-posture' @Infra)
        (New-ScoreModule -Stage 'functional' -Id 'functional-probes' @Recovery)
        (New-ScoreModule -Stage 'scan' -Id 'malware-scan' @Security)
    )
}

function Add-ScoreModuleResult {
    # The list of module results with more results at its end.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][object[]]$Result, [Parameter(Mandatory)][object[]]$Add)

    $list = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $Result) { $list.Add($item) }
    foreach ($item in $Add) { $list.Add($item) }
    , $list.ToArray()
}

function Get-ScoreComponentOf {
    # The one component of a dimension with an id (the letter case counts); throws a sentence when there is none or more than one.
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Result, [Parameter(Mandatory)][string]$Dimension, [Parameter(Mandatory)][string]$Id)

    $found = @($Result.dimensions | Where-Object { $_.name -ceq $Dimension } | ForEach-Object { $_.components } | Where-Object { $_.id -ceq $Id })
    if ($found.Count -ne 1) { throw "the dimension $Dimension holds $($found.Count) component(s) with the id $Id" }
    $found[0]
}

function Get-ScoreComponentIdOf {
    # The ids of the components of a dimension, in the order of the result.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)]$Result, [Parameter(Mandatory)][string]$Dimension)

    [string[]]@($Result.dimensions | Where-Object { $_.name -ceq $Dimension } | ForEach-Object { $_.components } | ForEach-Object { $_.id })
}

function ConvertTo-ScoreShape {
    # A deep copy of a tree of dictionaries and lists in another shape of record and list: hashtable and array (the plain form), ordered (ordered dictionaries), object (custom objects),
    # dictionary (Dictionary[string, object] and List[object]) and json (what ConvertFrom-Json gives for the same text).
    [CmdletBinding()]
    param(
        [AllowNull()]$Value,
        [Parameter(Mandatory)][ValidateSet('hashtable', 'ordered', 'object', 'dictionary', 'json')][string]$Shape
    )

    if ($Shape -ceq 'json') { return , (ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 30 -Compress) -Depth 30 -NoEnumerate) }
    if ($Value -is [System.Collections.IDictionary]) {
        $copy = switch ($Shape) {
            'ordered' { [ordered]@{} }
            'dictionary' { [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal) }
            default { [ordered]@{} }
        }
        foreach ($key in $Value.Keys) { $copy[[string]$key] = ConvertTo-ScoreShape -Value $Value[$key] -Shape $Shape }
        if ($Shape -ceq 'object') { return [pscustomobject]$copy }
        if ($Shape -ceq 'hashtable') { return [hashtable]$copy }
        return $copy
    }
    if ($Value -is [System.Collections.IList]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) { $items.Add((ConvertTo-ScoreShape -Value $item -Shape $Shape)) }
        if ($Shape -ceq 'dictionary') { return , $items }
        return , $items.ToArray()
    }
    $Value
}

function Invoke-ScoreV2 {
    # Get-ScoreV2 with the defaults of a drill that measured nothing and has no target: the standard results, no measurements, no target.
    [CmdletBinding()]
    param(
        [object]$Result = (Get-ScoreStandardResult),
        [AllowNull()][object]$Measurement = $null,
        [object]$Target = @(),
        [object]$Recommended = @(),
        [object]$Weights = @{},
        [object]$Gates = @()
    )

    Get-ScoreV2 -StageResults $Result -Measurements $Measurement -Targets $Target -Recommended $Recommended -Weights $Weights -Gates $Gates
}

function New-ScoreComparisonRow {
    # One row of the comparison of a measured-recovery object: the members that the engine reads and the rest that the schema asks for.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Workload,
        [Parameter(Mandatory)][ValidateSet('rto', 'rpo')][string]$Metric,
        [Parameter(Mandatory)][ValidateSet('met', 'missed', 'unknown')][string]$Verdict,
        [string]$Reason = 'not-measured'
    )

    $row = [ordered]@{
        workload = $Workload; metric = $Metric; basis = $(if ($Metric -ceq 'rto') { 'rto-app' } else { 'rpo' }); targetSeconds = 1800
        valueSeconds = $(if ($Verdict -ceq 'unknown') { $null } else { 900 }); verdict = $Verdict
    }
    if ($Verdict -ceq 'unknown') { $row['reason'] = $Reason }
    $row['source'] = $(if ($Verdict -ceq 'unknown') { 'none' } else { 'platform' })
    $row['confidence'] = $(if ($Verdict -ceq 'unknown') { 'none' } else { 'high' })
    $row['bound'] = $(if ($Verdict -ceq 'unknown') { 'none' } else { 'exact' })
    $row
}

function New-ScoreMeasurement {
    # A measured-recovery object whose comparison holds the given rows (already sorted); the clocks are made up and only the comparison is read by the engine.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([AllowEmptyCollection()][object[]]$Row = @())

    $none = [ordered]@{ valueSeconds = $null; source = 'none'; confidence = 'none'; bound = 'none'; reason = 'not-measured' }
    [ordered]@{
        schemaVersion = '1.0'; t0 = $null
        clocks = [ordered]@{ rtoData = $none; rtoApp = $none; rpo = $none }
        comparison = [object[]]@($Row)
        drill = [ordered]@{ rto = $null; rpo = $null }
    }
}

function ConvertTo-ScoreShuffledCopy {
    # A deep copy of a value in which every dictionary has its keys in a random order and every list its items in a random order (an input in another order). A seeded [System.Random]
    # gives the order, so that a run can be repeated.
    [CmdletBinding()]
    param([AllowNull()]$Value, [Parameter(Mandatory)][System.Random]$Random)

    if ($Value -is [System.Collections.IDictionary]) {
        $keys = [System.Collections.Generic.List[object]]::new(@($Value.Keys))
        for ($position = $keys.Count - 1; $position -gt 0; $position--) {
            $swap = $Random.Next($position + 1)
            $held = $keys[$position]
            $keys[$position] = $keys[$swap]
            $keys[$swap] = $held
        }
        $copy = [ordered]@{}
        foreach ($key in $keys) { $copy[$key] = ConvertTo-ScoreShuffledCopy -Value $Value[$key] -Random $Random }
        return $copy
    }
    if ($Value -is [System.Collections.IList]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Value) { $items.Add((ConvertTo-ScoreShuffledCopy -Value $item -Random $Random)) }
        for ($position = $items.Count - 1; $position -gt 0; $position--) {
            $swap = $Random.Next($position + 1)
            $held = $items[$position]
            $items[$position] = $items[$swap]
            $items[$swap] = $held
        }
        return , $items.ToArray()
    }
    $Value
}
