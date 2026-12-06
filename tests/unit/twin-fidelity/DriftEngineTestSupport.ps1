#Requires -Version 7.4

# The setup that the tests of the drift engine share: DriftEngine.Tests.ps1, DriftEngine.Controls.Tests.ps1 (not in this repository yet), DriftEngine.Door.Tests.ps1 and DriftEngine.Stage.Tests.ps1 (no file of the
# repository may pass 3,000 lines, so the tests are four files). Each of them dot-sources this file from its own BeforeAll and calls Restore-DriftEngineTestEnvironment from its own AfterAll. What follows is
# the root BeforeAll that the tests had when they were one file, moved here as it was (the paths of the repository, the modules, the stand-in for az and the helpers that read a fixture and edit a document),
# and then the BeforeAll of the Describe of the Resource Graph door, which two of the files need (the faked door, the context of a run, the plan and the clock). Dot-source it, never run it with & or from a
# function: what it creates belongs to the scope that dot-sources it, and so does what the script that it dot-sources sets, strict mode Latest among them.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The fakes and the handlers take the arguments of the command that they stand for, and use some of them')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'New-* here build test data and change no state')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Get-AnswerRows returns the rows of every table that the faked door answers with')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalFunctions', '', Justification = 'A stand-in for az must be global for a command that calls az to find it')]
param()

$script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
# Recorded before anything is loaded: Restore-DriftEngineTestEnvironment removes the repository modules that this file added and no module that was loaded before it.
$script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
. (Join-Path $script:RepoRoot 'tests' 'twin-fidelity' '_common.ps1')

$script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
$script:DriftDir = Join-Path $script:RepoRoot 'tests' 'twin-fidelity' 'fixtures' 'drift'
$script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'twin-drift-result.schema.json'
$script:SchemaText = [System.IO.File]::ReadAllText($script:SchemaPath)
$script:ModulePath = Join-Path $script:LibDir 'DriftEngine.psm1'
# A real az must never run here: a call that no mock answers stops at this stand-in, which Mock needs in order to find the command.
function global:az { $global:LASTEXITCODE = 99; throw 'az was called: the drift tests must not reach Azure' }
# No -Force on any import: a Mock in the scope of a shared module is kept, and another file may hold the same modules.
Import-Module (Join-Path $script:LibDir 'ScanJson.psm1')
Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1')
Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1')
Import-Module (Join-Path $script:LibDir 'StageOrchestrator.psm1')
Import-Module (Join-Path $script:LibDir 'TopologyReader.psm1')
Import-Module $script:ModulePath
$script:Module = Get-Module -Name 'DriftEngine'

function Get-Fixture {
    param([Parameter(Mandatory)][string]$Relative)
    [System.IO.File]::ReadAllText((Join-Path $script:DriftDir ($Relative -replace '/', [System.IO.Path]::DirectorySeparatorChar)))
}

function Get-Verdict {
    # The boolean of Test-Json, which is the only reliable verdict: a violation of "not" gives false and no message.
    param([Parameter(Mandatory)][string]$Json, [string]$SchemaText = $script:SchemaText)
    [bool]($Json | Test-Json -Schema $SchemaText -ErrorAction SilentlyContinue)
}

function Get-Node {
    param([Parameter(Mandatory)][System.Text.Json.Nodes.JsonNode]$Root, [AllowEmptyCollection()][object[]]$Path = @())
    $node = $Root
    foreach ($segment in $Path) {
        # A plain assignment in each branch: an if used as an expression would unroll a JsonArray into its items.
        if ($segment -is [int]) { $node = $node[[int]$segment] } else { $node = $node[[string]$segment] }
    }
    # A JsonObject or a JsonArray that leaves a function is unrolled into its pairs or items, so it leaves with a comma.
    , $node
}

# One change to a document: set a member to the JSON text Json, or remove it. Returns the text of the changed document.
function Edit-Document {
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][object[]]$Path,
        [string]$Json,
        [switch]$Remove
    )
    $root = [System.Text.Json.Nodes.JsonNode]::Parse($Text)
    $parentPath = @(if ($Path.Count -gt 1) { $Path[0..($Path.Count - 2)] })
    $parent = Get-Node -Root $root -Path $parentPath
    $last = $Path[$Path.Count - 1]
    if ($Remove) { $null = $parent.AsObject().Remove([string]$last) }
    else {
        $value = [System.Text.Json.Nodes.JsonNode]::Parse($Json)
        if ($last -is [int]) {
            if ($last -ge $parent.AsArray().Count) { $parent.AsArray().Add($value) } else { $parent[[int]$last] = $value }
        }
        else { $parent[[string]$last] = $value }
    }
    $root.ToJsonString()
}

# The schema with every additionalProperties false taken out, so that only the other keywords are left to say that a member is refused.
function Get-OpenSchemaText {
    $root = [System.Text.Json.Nodes.JsonNode]::Parse($script:SchemaText)
    $walk = $null
    $walk = {
        param($Node)
        if ($Node -is [System.Text.Json.Nodes.JsonObject]) {
            $null = $Node.Remove('additionalProperties')
            $key = [System.Collections.Generic.List[string]]::new()
            foreach ($pair in $Node) { $key.Add($pair.Key) }
            foreach ($name in $key) { & $walk $Node[$name] }
        }
        elseif ($Node -is [System.Text.Json.Nodes.JsonArray]) { foreach ($item in $Node) { & $walk $item } }
    }
    & $walk $root
    $root.ToJsonString()
}

$script:Subscription = '00000000-0000-0000-0000-000000000000'
$script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'deploy' 'drift-engine.json'
$script:Descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:DescriptorPath)) -Depth 40
$script:OptionsSchemaText = ConvertTo-Json -InputObject $script:Descriptor.options.schema -Depth 40

function Get-AnswerRows {
    $load = { param($Name) , @((ConvertFrom-Json -InputObject (Get-Fixture -Relative "rows/$Name") -Depth 50).rows) }
    @{
        'resources:rg-1'              = & $load 'source-resources.json'
        'resources:rg-2'              = & $load 'twin-resources.json'
        'authorizationresources:rg-1' = & $load 'source-authorization.json'
        'authorizationresources:rg-2' = & $load 'twin-authorization.json'
        'policyresources:rg-1'        = & $load 'source-policy.json'
        'policyresources:rg-2'        = & $load 'twin-policy.json'
    }
}

function New-DriftContext {
    param(
        [string]$SourceCellRg = 'rg-1',
        [string]$TwinRg = 'rg-2',
        [object]$Manifest = $null,
        [Nullable[datetime]]$DeadlineUtc = $null,
        [string]$ArtifactsDir = (Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))),
        [string]$SubscriptionId = $script:Subscription
    )
    $arguments = @{
        Stage          = 'deploy'
        RunId          = 'drift-001'
        SubscriptionId = $SubscriptionId
        Region         = 'westus'
        SourceCellRg   = $SourceCellRg
        TwinRg         = $TwinRg
        CellType       = 'validation-twin'
        ArtifactsDir   = $ArtifactsDir
        Stage1Result   = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "/subscriptions/$SubscriptionId/resourceGroups/$TwinRg/providers/Microsoft.Network/virtualNetworks/vnet-twin" } } }
    }
    if ($null -ne $Manifest) { $arguments['Manifest'] = $Manifest }
    if ($null -ne $DeadlineUtc) { $arguments['DeadlineUtc'] = $DeadlineUtc }
    New-StageContext @arguments
}

function Install-Plan {
    param([Parameter(Mandatory)][object]$Context, [string]$Text = (Get-Fixture -Relative 'plan/twin-builder.plan.json'))
    $directory = Join-Path $Context.ArtifactsDir 'stage-modules' 'deploy'
    [void][System.IO.Directory]::CreateDirectory($directory)
    [System.IO.File]::WriteAllText((Join-Path $directory 'twin-builder.plan.json'), $Text)
}

function Install-Topology {
    param([Parameter(Mandatory)][object]$Context, [Parameter(Mandatory)][string]$Text)
    $directory = Join-Path $Context.ArtifactsDir 'stage-modules' 'deploy'
    [void][System.IO.Directory]::CreateDirectory($directory)
    [System.IO.File]::WriteAllText((Join-Path $directory 'topology-reader.topology.json'), $Text)
}

function New-ScanFailure {
    param([Parameter(Mandatory)][int]$Status, [string]$Code = 'RateLimiting')
    [ScanAzRestFailed]::new(1, $Status, $Code, [string[]]@(), "az rest POST failed: exit code 1, status $Status, service code $Code.")
}

# A clock that only the sleeper moves, and the seconds that it was asked to wait.
function New-FakeClock {
    param([datetime]$Start = [datetime]::new(2026, 11, 11, 10, 0, 0, [System.DateTimeKind]::Utc))
    $clock = [pscustomobject]@{ Now = $Start; Sleep = [System.Collections.Generic.List[double]]::new() }
    $clock | Add-Member -NotePropertyName UtcNow -NotePropertyValue ({ $clock.Now }.GetNewClosure())
    $clock | Add-Member -NotePropertyName Sleeper -NotePropertyValue ({ param([double]$Seconds) $clock.Sleep.Add($Seconds); $clock.Now = $clock.Now.AddSeconds($Seconds) }.GetNewClosure())
    $clock
}

# Mock of the one Resource Graph door in the scope of the engine. The handler gets the table, the group, the number of the call, the state and the query, and returns an answer {Rows,
# Truncated}, nothing (the fixture rows are answered; the row of a group that is in MissingGroup is not) or throws. Every call is recorded.
function Install-GraphFake {
    param([scriptblock]$Handler = $null, [string[]]$MissingGroup = @())
    $state = [pscustomobject]@{ Call = [System.Collections.Generic.List[object]]::new(); Handler = $Handler; Missing = $MissingGroup; Rows = (Get-AnswerRows) }
    Mock Invoke-ScanAzGraph -ModuleName DriftEngine -MockWith ({
            param($Context, $Query, $SubscriptionId, $PageSize, $MaxPages)
            $table = ($Query -split ' ')[0]
            $group = [regex]::Match($Query, "resourceGroups/([^'/]+)'|(?:name|resourceGroup|properties\.resourceGroup\)) =~ '([^']*)'")
            $name = $group.Groups[1].Value + $group.Groups[2].Value
            $index = $state.Call.Count
            $state.Call.Add([pscustomobject]@{ Table = $table; Group = $name; Query = $Query; PageSize = $PageSize; MaxPages = $MaxPages; Index = $index })
            if ($null -ne $state.Handler) {
                $answer = & $state.Handler $table $name $index $state $Query
                if ($null -ne $answer) { return $answer }
            }
            if ($table -ceq 'resourcecontainers') {
                if ($state.Missing -contains $name) { return [pscustomobject]@{ Rows = @(); Truncated = $false } }
                return [pscustomobject]@{ Rows = @([pscustomobject]@{ id = "/subscriptions/<subscription-id>/resourceGroups/$name"; name = $name; type = 'microsoft.resources/subscriptions/resourcegroups'; location = 'westus' }); Truncated = $false }
            }
            $rows = $state.Rows["$table`:$name"]
            if ($null -eq $rows) { $rows = @() }
            [pscustomobject]@{ Rows = @($rows); Truncated = $false }
        }.GetNewClosure())
    $state
}

function Get-CallLine {
    param([Parameter(Mandatory)][object]$State)
    @($State.Call | ForEach-Object { '{0}:{1}' -f $_.Table, $_.Group })
}

function Invoke-Engine {
    param([Parameter(Mandatory)][object]$Context, [System.Collections.IDictionary]$Options = @{}, [object]$Clock = $null, [switch]$Preflight)
    if ($null -eq $Clock) { $Clock = New-FakeClock }
    Invoke-DriftEngine -Context $Context -Options $Options -Preflight:$Preflight -Sleeper $Clock.Sleeper -UtcNow $Clock.UtcNow
}

function ConvertTo-OptionTable {
    # The option document as a hashtable, the way the entrypoint receives it (a JSON object read with -AsHashtable).
    param([Parameter(Mandatory)][string]$Json)
    ConvertFrom-Json -InputObject $Json -AsHashtable -Depth 20
}

function Get-DocText {
    param([Parameter(Mandatory)][object]$Document)
    ConvertTo-ScanJson -InputObject $Document -Depth 20
}

function Get-GoldenDocText {
    param([Parameter(Mandatory)][string]$Name)
    Get-DocText -Document (ConvertFrom-Json -InputObject (Get-Fixture -Relative "results/$Name") -Depth 40)
}

function New-ReadyContext {
    param([object]$Manifest = $null)
    $context = New-DriftContext -Manifest $Manifest
    Install-Plan -Context $context
    $context
}

function Step-Node {
    param([object]$Node, [string]$Segment)
    $match = [regex]::Match($Segment, '^(?<name>[^\[]+)\[(?<key>[a-z]+)=(?<value>[^\]]+)\]$')
    if ($match.Success) { return @($Node.($match.Groups['name'].Value) | Where-Object { $_.($match.Groups['key'].Value) -ceq $match.Groups['value'].Value })[0] }
    $Node.$Segment
}

# Sets one member of one row (found by its name) to the JSON text Json; a dotted path, and name[key=value] picks an item of a list by one of its members.
function Set-RowValue {
    param([Parameter(Mandatory)][object[]]$Row, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Json)
    $node = @($Row | Where-Object { $_.name -ceq $Name })[0]
    $segment = $Path.Split('.')
    for ($index = 0; $index -lt $segment.Count - 1; $index++) { $node = Step-Node -Node $node -Segment $segment[$index] }
    $last = $segment[$segment.Count - 1]
    $value = ConvertFrom-Json -InputObject $Json -Depth 20 -NoEnumerate
    if ($null -ne $node.PSObject.Properties[$last]) { $node.$last = $value } else { Add-Member -InputObject $node -NotePropertyName $last -NotePropertyValue $value }
}

function Get-CategoryRun {
    param([Parameter(Mandatory)][object]$Run, [Parameter(Mandatory)][string]$Id)
    @($Run.Drift.categories | Where-Object { $_.id -ceq $Id })[0]
}

# The topology document for the source rows of the fixtures: what the topology reader would have written for the source group.
function New-TopologyText {
    $row = (ConvertFrom-Json -InputObject (Get-Fixture -Relative 'rows/source-resources.json') -Depth 50).rows
    $of = { param($Pattern) @($row | Where-Object { $_.type -like $Pattern }) }
    $table = @{
        group            = @([pscustomobject]@{ id = '/subscriptions/<subscription-id>/resourceGroups/rg-1'; name = 'rg-1'; type = 'microsoft.resources/subscriptions/resourcegroups'; location = 'westus' })
        networks         = @(& $of 'microsoft.network/virtualnetworks')
        securityGroups   = @(& $of 'microsoft.network/networksecuritygroups')
        routeTables      = @(& $of 'microsoft.network/routetables')
        privateEndpoints = @(& $of 'microsoft.network/privateendpoints')
        privateDnsZones  = @(& $of 'microsoft.network/privatednszones*')
        identities       = @(& $of 'microsoft.managedidentity/userassignedidentities')
        nics             = @(& $of 'microsoft.network/networkinterfaces')
        compute          = @(& $of 'microsoft.compute/*')
    }
    $topology = ConvertTo-SourceTopology -Rows $table -CapturedAtUtc ([datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc)) -MaxItems 500 -Truncated @()
    ConvertTo-ScanJson -InputObject $topology -Depth 20
}

# What every file of the tests does in its AfterAll (one definition for the four files): the stand-in for az and the repository modules that this setup loaded.
function Restore-DriftEngineTestEnvironment {
    Remove-Item -LiteralPath 'Function:\az' -Force -ErrorAction SilentlyContinue
    Remove-TwinFidelityModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
}
