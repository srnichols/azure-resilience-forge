#Requires -Version 7.4

# Helpers of the ScoreSignals*.Tests.ps1 files. Dot-source this file from a BeforeAll block; it is not a module, it runs nothing when it is loaded and it sets no strict
# mode. Every name here carries the noun Signal, so that no function shares a name with another support file in the one Pester process that CI runs.
# What it gives: the repository's module imports with the leak rule (a module that this file's import did not load is never removed), the fixtures of tests/scoring/fixtures/signals with
# their placeholders turned into concrete invented names, a fake of Invoke-ScanAzRest that behaves as the wrapper does (the answer is ConvertFrom-Json of the text, the characters that the
# wrapper refuses are refused, a failure is the real [ScanAzRestFailed] in an ErrorRecord), a stand-in for az that lets the REAL wrapper run (so that a test sees what the real parser makes of
# an error text), a context that New-StageContext builds, the benchmark files of the WARA module, and the redaction check.

$script:SignalSupportRoot = $PSScriptRoot
$script:SignalModuleName = 'ScoreSignals'
$script:SignalSubscription = '00000000-0000-0000-0000-000000000000'
$script:SignalModuleIds = @('wara-benchmark', 'advisor-signal', 'secure-score-signal')

# The three labels that a fixture of the signals may carry: no fixture is observed by a live run of a module (no test of this group calls Azure), so the bare word observed is not one of them.
$script:SignalFixtureLabel = @('documented', 'derived', 'observed-shape')

# The names that stand for the placeholders of the fixtures; a number that is not listed gives res-<n>. They are invented and belong to no environment.
$script:SignalNameMap = @{ 3 = 'rg-synthetic'; 31 = 'vm-synthetic-01'; 32 = 'vnet-synthetic-01'; 33 = 'st-synthetic-01'; 34 = 'kv-synthetic-01'; 35 = 'disk-synthetic-01'; 37 = 'res-synthetic-37' }

function Get-SignalRepoRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    (Resolve-Path -LiteralPath (Join-Path $script:SignalSupportRoot '..' '..' '..')).Path
}

function Get-SignalLibPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)

    Join-Path (Get-SignalRepoRoot) 'src' 'scripts' 'dr-pipeline' 'lib' "$Name.psm1"
}

function Import-SignalModule {
    # Plain imports of the repository copies, the libraries first (a library that is already loaded stays the loaded one). The record says which of the names were loaded before this call, so that
    # Remove-SignalModule can leave them alone. -Orchestrator also loads the two modules that New-StageContext needs; -LibraryOnly loads the libraries and not the module under test.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([switch]$Orchestrator, [switch]$LibraryOnly)

    $names = @('ScanJson', 'ScanEngine.Common', 'StageModule.Common')
    if ($Orchestrator) { $names += @('StageProfile', 'StageOrchestrator') }
    if (-not $LibraryOnly) { $names += $script:SignalModuleName }
    $before = @(Get-Module -All | ForEach-Object { $_.Name })
    foreach ($name in $names) { Import-Module -Name (Get-SignalLibPath -Name $name) -ErrorAction Stop }
    [pscustomobject]@{ Before = $before; Name = $names }
}

function Remove-SignalModule {
    # Removes only the modules that the matching import added: a module that was loaded before it belongs to whoever loaded it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    $added = @($State.Name | Where-Object { $_ -notin $State.Before })
    [array]::Reverse($added)
    foreach ($name in $added) { Get-Module -Name $name | Remove-Module -Force -ErrorAction SilentlyContinue }
}

function Expand-SignalText {
    # The text with every placeholder of the fixtures turned into a concrete invented value: <guid-1> is the all-zero subscription id, another <guid-n> is a made-up id, <name-n> is a name from the
    # map (or res-n) unless -Name overrides it, and <host-n> is a host of the reserved .invalid zone.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [hashtable]$Name = @{})

    $override = $Name
    [regex]::Replace($Text, '<(?<kind>guid|name|host)-(?<n>[0-9]+)>', {
            param($found)
            $number = [int]$found.Groups['n'].Value
            switch ($found.Groups['kind'].Value) {
                'guid' { if ($number -eq 1) { $script:SignalSubscription } else { '{0:x8}-0000-4000-8000-{0:x12}' -f $number } }
                'name' {
                    if ($override.ContainsKey($number)) { [string]$override[$number] }
                    elseif ($script:SignalNameMap.ContainsKey($number)) { [string]$script:SignalNameMap[$number] }
                    else { "res-$number" }
                }
                default { 'arm.example.invalid' }
            }
        })
}

function Get-SignalFixtureFolder {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    Join-Path (Get-SignalRepoRoot) 'tests' 'scoring' 'fixtures' 'signals'
}

function Get-SignalFixturePath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)

    Join-Path (Get-SignalFixtureFolder) $Name
}

function Get-SignalFixtureText {
    # The text of a fixture with its placeholders expanded.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name, [hashtable]$NameMap = @{})

    Expand-SignalText -Text ([System.IO.File]::ReadAllText((Get-SignalFixturePath -Name $Name))) -Name $NameMap
}

function Get-SignalFixture {
    # The fixture as ConvertFrom-Json gives it: an ISO 8601 text with a zone becomes a [datetime]. Every call returns a new object.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, [hashtable]$NameMap = @{})

    ConvertFrom-Json -InputObject (Get-SignalFixtureText -Name $Name -NameMap $NameMap) -Depth 30
}

function ConvertTo-SignalJson {
    # The JSON text of a tree that a test edited (hashtables, ordered dictionaries, lists), for a route of the fake or a file of the WARA module.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()][object]$InputObject)

    ConvertTo-Json -InputObject $InputObject -Depth 30 -Compress
}

function ConvertFrom-SignalJsonElement {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    $kind = $Element.ValueKind
    if ($kind -eq [System.Text.Json.JsonValueKind]::Object) {
        $map = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($property in $Element.EnumerateObject()) { $map.Add($property.Name, (ConvertFrom-SignalJsonElement -Element $property.Value)) }
        return $map
    }
    if ($kind -eq [System.Text.Json.JsonValueKind]::Array) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Element.EnumerateArray()) { $items.Add((ConvertFrom-SignalJsonElement -Element $item)) }
        return , $items.ToArray()
    }
    if ($kind -eq [System.Text.Json.JsonValueKind]::String) { return $Element.GetString() }
    if ($kind -eq [System.Text.Json.JsonValueKind]::True) { return $true }
    if ($kind -eq [System.Text.Json.JsonValueKind]::False) { return $false }
    if ($kind -eq [System.Text.Json.JsonValueKind]::Number) {
        $whole = 0L
        if ($Element.TryGetInt64([ref]$whole)) { return $whole }
        return $Element.GetDouble()
    }
    $null
}

function ConvertFrom-SignalJsonText {
    # The tree of a JSON text as ordered dictionaries and lists with every string kept as the text that was written (a date stays text), so that a test can edit it and write it back.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)

    $document = [System.Text.Json.JsonDocument]::Parse($Text)
    try { ConvertFrom-SignalJsonElement -Element $document.RootElement }
    finally { $document.Dispose() }
}

function Get-SignalTree {
    # A fixture as a tree that a test can edit; ConvertTo-SignalJson writes it back.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, [hashtable]$NameMap = @{})

    ConvertFrom-SignalJsonText -Text (Get-SignalFixtureText -Name $Name -NameMap $NameMap)
}

function Copy-SignalTree {
    # A deep copy of a tree (through its JSON text).
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()][object]$Tree)

    ConvertFrom-SignalJsonText -Text (ConvertTo-SignalJson -InputObject $Tree)
}

function New-SignalFake {
    # The state of the fake: the calls that were made and the routes that answer them.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    @{ Calls = [System.Collections.Generic.List[object]]::new(); Routes = [System.Collections.Generic.List[hashtable]]::new() }
}

function Add-SignalRoute {
    # One answer of the fake. -Path is a regular expression over the path of the -Uri (the part before the question mark), -Parameter requires parameters of -UriParameter (a name and a regular
    # expression for the value each) or, as 'none', no -UriParameter at all, -Json is the text of the answer, -Status makes the call fail with that HTTP status (and -Code is the service code),
    # -Deadline makes it fail with ScanDeadlineExceeded, -Plain makes it fail with a plain exception (what the stand-in for az of the stage-module framework kit throws), -Times limits how often the route answers
    # (-1: always).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Fake,
        [Parameter(Mandatory)][string]$Path,
        [object]$Parameter = $null,
        [string]$Json = '{}',
        [int]$Status = 0,
        [string]$Code = '',
        [switch]$Deadline,
        [switch]$Plain,
        [int]$Times = -1
    )

    $Fake.Routes.Add(@{ Path = $Path; Parameter = $Parameter; Json = $Json; Status = $Status; Code = $Code; Deadline = [bool]$Deadline; Plain = [bool]$Plain; Times = $Times })
}

function Invoke-SignalFakeRest {
    # What the mock of Invoke-ScanAzRest does. The mock hands over every parameter of the wrapper as the mock sees it (a parameter that the module did not pass is $null there, and
    # $PSBoundParameters is empty inside a mock body), so a test can see which parameters the module passed. It records the call, refuses the characters that the wrapper refuses, finds the
    # first route that matches (no route throws, like the default mock that every filtered mock needs), and answers like the wrapper: the text of the route through ConvertFrom-Json, or the
    # real typed error.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Fake,
        [AllowNull()][object]$Context = $null,
        [AllowNull()][object]$Uri = $null,
        [AllowNull()][object]$Method = $null,
        [AllowNull()][object]$Body = $null,
        [AllowNull()][object]$UriParameter = $null,
        [AllowNull()][object]$Headers = $null,
        [AllowNull()][object]$Resource = $null
    )

    $given = [ordered]@{ Context = $Context; Uri = $Uri; Method = $Method; Body = $Body; UriParameter = $UriParameter; Headers = $Headers; Resource = $Resource }
    $bound = @($given.Keys | Where-Object { $null -ne $given[$_] } | Sort-Object)
    $text = [string]$Uri
    $parameter = $UriParameter
    $question = $text.IndexOf('?', [System.StringComparison]::Ordinal)
    $path = if ($question -ge 0) { $text.Substring(0, $question) } else { $text }
    $query = if ($question -ge 0) { $text.Substring($question + 1) } else { '' }
    $Fake.Calls.Add([pscustomobject]@{ Uri = $text; Path = $path; Query = $query; Parameter = $parameter; Method = $Method; Bound = $bound })
    if ([regex]::IsMatch($text, '[&%^|<>()"\r\n]')) {
        throw [System.Management.Automation.ErrorRecord]::new([ScanAzRestRefused]::new('The parameter -Uri cannot be passed to az safely.'), 'ScanAzRestRefused', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
    }
    foreach ($route in $Fake.Routes) {
        if ($route.Times -eq 0) { continue }
        if (-not [regex]::IsMatch($path, $route.Path, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) { continue }
        $wanted = $route.Parameter
        if ($wanted -is [string] -and $wanted -ceq 'none') { if ($null -ne $parameter -and @($parameter.Keys).Count -gt 0) { continue } }
        elseif ($wanted -is [hashtable]) {
            $fits = $null -ne $parameter
            foreach ($key in $wanted.Keys) {
                if ($fits -and -not ($parameter.ContainsKey($key) -and [regex]::IsMatch([string]$parameter[$key], [string]$wanted[$key]))) { $fits = $false }
            }
            if (-not $fits) { continue }
        }
        if ($route.Times -gt 0) { $route.Times-- }
        if ($route.Deadline) {
            throw [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
        }
        if ($route.Plain) { throw 'az was called: a stand-in that must not reach Azure' }
        if ($route.Status -ne 0) {
            $failure = [ScanAzRestFailed]::new(1, $route.Status, $(if ($route.Code.Length -gt 0) { $route.Code } else { $null }), [string[]]@(), "az rest GET failed: exit code 1, status $($route.Status), service code none.")
            throw [System.Management.Automation.ErrorRecord]::new($failure, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
        }
        return (ConvertFrom-Json -InputObject $route.Json -Depth 30)
    }
    throw "the fake has no route for a GET of $path"
}

function New-SignalContext {
    # A context that New-StageContext builds (never by hand) for the stage score. The subscription is the all-zero one; a signal module reads the subscription, the deadline and nothing else.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Nullable[datetime]]$DeadlineUtc = $null,
        [Parameter(Mandatory)][string]$ArtifactsDir
    )

    $base = "/subscriptions/$script:SignalSubscription/resourceGroups/rg-twin/providers"
    $arguments = @{
        Stage          = 'score'
        RunId          = 'signal-001'
        SubscriptionId = $script:SignalSubscription
        Region         = 'westus3'
        SourceCellRg   = 'rg-source'
        TwinRg         = 'rg-twin'
        CellType       = 'recovery-twin-ephemeral'
        Stage1Result   = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "$base/Microsoft.Network/virtualNetworks/vnet-signal" } } }
        ArtifactsDir   = $ArtifactsDir
        DeadlineUtc    = $(if ($null -ne $DeadlineUtc) { $DeadlineUtc } else { [datetime]::UtcNow.AddMinutes(5) })
    }
    New-StageContext @arguments
}

function Get-SignalFixtureLeakClass {
    # The classes of value that a text still holds (Get-FixtureLeak of the core-security group: GUID, address, host, email, URL, known name, secret), after masking exactly the all-zero GUID that stands alone, which is
    # the one id that a fixture of the signals may hold. A GUID of another value, a host and a URL still count.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [string[]]$KnownName = @())

    $masked = [regex]::Replace($Text, '(?<![0-9A-Fa-f-])0{8}-0{4}-0{4}-0{4}-0{12}(?![0-9A-Fa-f-])', '<guid-0>')
    [string[]]@(Get-FixtureLeak -Text $masked -KnownName $KnownName)
}

function Get-SignalCanaryName {
    # A unique name that holds no secret shape: built from pieces at run time, short and low in entropy.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Prefix)

    $Prefix + 'zq' + ([guid]::NewGuid().ToString('N').Substring(0, 6) -replace '[0-9]', 'k')
}

function New-SignalBenchmarkFile {
    # A benchmark file for the WARA module in a folder of the test: the fixture text with its placeholders expanded (or -Text), written as UTF-8 with no byte order mark. Returns the full path.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Folder,
        [string]$Fixture = 'wara-valid.json',
        [AllowNull()][object]$Text = $null,
        [string]$Name = ('benchmark-' + [guid]::NewGuid().ToString('N') + '.json'),
        [hashtable]$NameMap = @{}
    )

    [void][System.IO.Directory]::CreateDirectory($Folder)
    $body = $Text
    if ($null -eq $body) { $body = Get-SignalFixtureText -Name $Fixture -NameMap $NameMap }
    $path = Join-Path $Folder $Name
    [System.IO.File]::WriteAllText($path, [string]$body, [System.Text.UTF8Encoding]::new($false))
    $path
}

function Get-SignalCallProblem {
    # What is wrong with the calls that the stand-in for az recorded: one line per broken rule, never a value. A call is a GET and nothing else: the method is exactly get, there is no body, no
    # header and no resource, and the url is a path of the subscription that holds no host.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Call)

    $found = [System.Collections.Generic.List[string]]::new()
    $index = 0
    foreach ($item in $Call) {
        $index++
        $list = [string[]]@($item.Argument)
        if ($list.Count -lt 5 -or $list[0] -cne 'rest') { $found.Add("call $index is not an az rest call"); continue }
        $method = [System.Collections.Generic.List[string]]::new()
        $url = [System.Collections.Generic.List[string]]::new()
        for ($position = 0; $position -lt $list.Count - 1; $position++) {
            if ($list[$position] -ceq '--method') { $method.Add($list[$position + 1]) }
            if ($list[$position] -ceq '--url') { $url.Add($list[$position + 1]) }
        }
        if ($method.Count -ne 1 -or $method[0] -cne 'get') { $found.Add("call $index does not have exactly one method that is get") }
        foreach ($flag in '--body', '--headers', '--resource') { if ($list -ccontains $flag) { $found.Add("call $index has $flag") } }
        if ($url.Count -ne 1 -or $url[0] -cnotmatch '\A/subscriptions/[0-9a-f-]{36}/providers/Microsoft\.(?:Advisor|Security)/') { $found.Add("call $index has a url that is not a path of the subscription") }
        elseif ($url[0].Contains('://')) { $found.Add("call $index has a host") }
    }
    $found.ToArray()
}

function Enable-SignalAzStandIn {
    # Puts a function named az in front of the real command, in the global scope (as the stage-module framework kit does), so that the REAL Invoke-ScanAzRest runs: its method, its files, its parsing of an error and
    # its ConvertFrom-Json are the real ones. The function answers from a queue of answers, in the order of the calls, and records each call: the arguments, the method, the url and the
    # content of the file that --uri-parameters names (the wrapper removes the file after the call). An answer is @{ Json = '<text>' } or @{ Error = '<text of an error line>' } or @{ Plain = $true }.
    # It returns what Disable-SignalAzStandIn needs to give the session back as it was. The record lives in one global variable because a function of the global scope cannot see the script
    # scope of a test file.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'A function of the global scope cannot see the script scope of a test file, and the variable is removed again by Disable-SignalAzStandIn')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Answer)

    $existing = Get-Item -LiteralPath 'Function:\az' -ErrorAction SilentlyContinue
    $saved = [pscustomobject]@{
        Definition = $(if ($null -ne $existing) { [string]$existing.Definition } else { $null })
        Exit       = (Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue)
        ExitValue  = $(if ($null -ne (Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue)) { $global:LASTEXITCODE } else { $null })
    }
    $global:SignalAzWorld = @{ Answer = [System.Collections.Generic.Queue[object]]::new(@($Answer)); Call = [System.Collections.Generic.List[object]]::new() }
    function global:az {
        $list = [string[]]@($args | ForEach-Object { [string]$_ })
        $world = $global:SignalAzWorld
        $method = ''
        $url = ''
        $parameter = $null
        for ($position = 0; $position -lt $list.Count - 1; $position++) {
            if ($list[$position] -ceq '--method') { $method = $list[$position + 1] }
            if ($list[$position] -ceq '--url') { $url = $list[$position + 1] }
            if ($list[$position] -ceq '--uri-parameters') {
                $file = $list[$position + 1]
                if ($file.StartsWith('@', [System.StringComparison]::Ordinal)) { $parameter = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($file.Substring(1))) -AsHashtable }
            }
        }
        $world.Call.Add([pscustomobject]@{ Argument = $list; Method = $method; Url = $url; UriParameter = $parameter })
        if ($world.Answer.Count -eq 0) {
            $global:LASTEXITCODE = 1
            'ERROR: the stand-in for az has no answer left'
            return
        }
        $answer = $world.Answer.Dequeue()
        if ($answer.ContainsKey('Plain') -and $answer['Plain']) { $global:LASTEXITCODE = 99; throw 'az was called: a stand-in that must not reach Azure' }
        if ($answer.ContainsKey('Error')) {
            $global:LASTEXITCODE = 1
            [string]$answer['Error']
            return
        }
        $global:LASTEXITCODE = 0
        [string]$answer['Json']
    }
    $saved
}

function Disable-SignalAzStandIn {
    # Gives the session back as it was: the stand-in and its record are removed, and a function named az that was there before is defined again from its text.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'It removes the global variable that Enable-SignalAzStandIn made')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    Remove-Item -LiteralPath 'Function:\az' -Force -ErrorAction SilentlyContinue
    Remove-Variable -Name SignalAzWorld -Scope Global -Force -ErrorAction SilentlyContinue
    if ($null -ne $State.Definition) { . ([scriptblock]::Create('function global:az {' + $State.Definition + '}')) }
    if ($null -ne $State.Exit) { $global:LASTEXITCODE = $State.ExitValue }
    else { Remove-Variable -Name LASTEXITCODE -Scope Global -Force -ErrorAction SilentlyContinue }
}

function Get-SignalAzCall {
    # The calls that the stand-in for az recorded, as a list (a list of one stays a list). Call it by plain assignment, never through @( ) or a pipe.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'It reads the global variable that Enable-SignalAzStandIn made')]
    [CmdletBinding()]
    [OutputType([object[]])]
    param()

    , [object[]]@($global:SignalAzWorld.Call)
}
