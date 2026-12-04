#Requires -Version 7.4

# Helpers of the RecoveryCollectors*.Tests.ps1 files. Dot-source this file from a BeforeAll block; it is not a module, it runs nothing when it is loaded and it
# sets no strict mode. Every name here carries the noun Collector, so that no function shares a name with another support file in the one Pester process that CI runs.
# What it gives: the repository's module imports with the leak rule (a module that this file's import did not load is never removed), the fixtures of tests/scoring/fixtures/collectors
# with their placeholders turned into concrete invented names, a fake of Invoke-ScanAzRest that behaves as the wrapper does (the answer is ConvertFrom-Json of the text, the characters
# that the wrapper refuses are refused, a failure is the real [ScanAzRestFailed] in an ErrorRecord), a builder of the Restore member that New-StageContext accepts, and the redaction check.

$script:CollectorSupportRoot = $PSScriptRoot
$script:CollectorModuleName = 'RecoveryCollectors'
$script:CollectorSubscription = '00000000-0000-0000-0000-000000000000'

# The instants of the scenario of the run tests: the drill requested the restore at 15:30:00, the data could be read at 16:10:00 and the run read the clock at 18:00:00.
$script:CollectorRequestedAt = [datetimeoffset]::new(2026, 11, 3, 15, 30, 0, [timespan]::Zero)
$script:CollectorDataReadyAt = [datetimeoffset]::new(2026, 11, 3, 16, 10, 0, [timespan]::Zero)
$script:CollectorNow = [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero)

# The names that stand for the placeholders of the fixtures; a number that is not listed gives res-<n>.
$script:CollectorNameMap = @{ 3 = 'rg-contoso'; 4 = 'rsv-contoso'; 5 = 'bv-contoso'; 6 = 'inst-contoso'; 7 = 'bi-contoso'; 11 = 'vm-contoso'; 12 = 'vm-fabrikam'; 13 = 'vm-asr'; 14 = 'inst-other'; 15 = 'bi-other'; 17 = 'fabric-one'; 18 = 'container-one'; 19 = 'vm-asr-two' }

# Templates of the resource ids that the tests hand over; Expand-CollectorText turns the placeholders into the same invented names as in the fixtures.
$script:CollectorRsVaultTemplate = '/subscriptions/<guid-1>/resourceGroups/<name-3>/providers/Microsoft.RecoveryServices/vaults/<name-4>'
$script:CollectorDpVaultTemplate = '/subscriptions/<guid-1>/resourceGroups/<name-3>/providers/Microsoft.DataProtection/backupVaults/<name-5>'
$script:CollectorRsPointTemplate = $script:CollectorRsVaultTemplate + '/backupFabrics/Azure/protectionContainers/IaasVMContainer;iaasvmcontainerv2;<name-3>;<name-11>/protectedItems/VM;iaasvmcontainerv2;<name-3>;<name-11>/recoveryPoints/1103801683491530'
$script:CollectorDpPointTemplate = $script:CollectorDpVaultTemplate + '/backupInstances/<name-7>/recoveryPoints/<guid-34>'
$script:CollectorAsrPointTemplate = $script:CollectorRsVaultTemplate + '/replicationFabrics/<name-17>/replicationProtectionContainers/<name-18>/replicationProtectedItems/<name-13>/recoveryPoints/<guid-46>'

function Get-CollectorRepoRoot {
    [CmdletBinding()]
    [OutputType([string])]
    param()

    (Resolve-Path -LiteralPath (Join-Path $script:CollectorSupportRoot '..' '..' '..')).Path
}

function Get-CollectorLibPath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)

    Join-Path (Get-CollectorRepoRoot) 'src' 'scripts' 'dr-pipeline' 'lib' "$Name.psm1"
}

function Import-CollectorModule {
    # Plain imports of the repository copies, the libraries first (a library that is already loaded stays the loaded one). The record says which of the names were loaded before this call,
    # so that Remove-CollectorModule can leave them alone. -Orchestrator also loads the two modules that New-StageContext needs.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([switch]$Orchestrator)

    $names = @('ScanJson', 'ScanEngine.Common', 'StageModule.Common')
    if ($Orchestrator) { $names += @('StageProfile', 'StageOrchestrator') }
    $names += $script:CollectorModuleName
    $before = @(Get-Module -All | ForEach-Object { $_.Name })
    foreach ($name in $names) { Import-Module -Name (Get-CollectorLibPath -Name $name) -ErrorAction Stop }
    [pscustomobject]@{ Before = $before; Name = $names }
}

function Remove-CollectorModule {
    # Removes only the modules that the matching import added: a module that was loaded before it belongs to whoever loaded it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    $added = @($State.Name | Where-Object { $_ -notin $State.Before })
    [array]::Reverse($added)
    foreach ($name in $added) { Get-Module -Name $name | Remove-Module -Force -ErrorAction SilentlyContinue }
}

function Expand-CollectorText {
    # The text with every placeholder of the fixtures turned into a concrete invented value: <guid-1> is the all-zero subscription id, another <guid-n> is a made-up id, <name-n> is a
    # name from the map (or res-n) unless -Name overrides it, and <host-n> is a host of the reserved .invalid zone.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text, [hashtable]$Name = @{})

    $override = $Name
    [regex]::Replace($Text, '<(?<kind>guid|name|host)-(?<n>[0-9]+)>', {
            param($found)
            $number = [int]$found.Groups['n'].Value
            switch ($found.Groups['kind'].Value) {
                'guid' { if ($number -eq 1) { $script:CollectorSubscription } else { '{0:x8}-0000-4000-8000-{0:x12}' -f $number } }
                'name' {
                    if ($override.ContainsKey($number)) { [string]$override[$number] }
                    elseif ($script:CollectorNameMap.ContainsKey($number)) { [string]$script:CollectorNameMap[$number] }
                    else { "res-$number" }
                }
                default { 'arm.example.invalid' }
            }
        })
}

function Get-CollectorFixturePath {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name)

    Join-Path (Get-CollectorRepoRoot) 'tests' 'scoring' 'fixtures' 'collectors' $Name
}

function Get-CollectorFixtureText {
    # The text of a fixture with its placeholders expanded.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name, [hashtable]$NameMap = @{})

    Expand-CollectorText -Text ([System.IO.File]::ReadAllText((Get-CollectorFixturePath -Name $Name))) -Name $NameMap
}

function Get-CollectorFixture {
    # The fixture as ConvertFrom-Json gives it: an ISO 8601 text with a zone becomes a [datetime]. Every call returns a new object.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, [hashtable]$NameMap = @{})

    ConvertFrom-Json -InputObject (Get-CollectorFixtureText -Name $Name -NameMap $NameMap) -Depth 30
}

function ConvertTo-CollectorJson {
    # The JSON text of a tree that a test edited (hashtables, ordered dictionaries, lists), for a route of the fake.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowNull()][object]$InputObject)

    ConvertTo-Json -InputObject $InputObject -Depth 30 -Compress
}

function Format-CollectorInstant {
    # The stage-result contract text of an instant, with seven fractional digits and the letter Z, whatever the culture of the machine is.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetimeoffset]$Value)

    $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fffffff'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function ConvertFrom-CollectorJsonElement {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    $kind = $Element.ValueKind
    if ($kind -eq [System.Text.Json.JsonValueKind]::Object) {
        $map = [System.Collections.Specialized.OrderedDictionary]::new([System.StringComparer]::Ordinal)
        foreach ($property in $Element.EnumerateObject()) { $map.Add($property.Name, (ConvertFrom-CollectorJsonElement -Element $property.Value)) }
        return $map
    }
    if ($kind -eq [System.Text.Json.JsonValueKind]::Array) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Element.EnumerateArray()) { $items.Add((ConvertFrom-CollectorJsonElement -Element $item)) }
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

function ConvertFrom-CollectorJsonText {
    # The tree of a JSON text as ordered dictionaries and lists with every string kept as the text that was written (a date stays text), so that a test can edit it and write it back.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Text)

    $document = [System.Text.Json.JsonDocument]::Parse($Text)
    try { ConvertFrom-CollectorJsonElement -Element $document.RootElement }
    finally { $document.Dispose() }
}

function Get-CollectorTree {
    # A fixture as a tree that a test can edit; ConvertTo-CollectorJson writes it back.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name, [hashtable]$NameMap = @{})

    ConvertFrom-CollectorJsonText -Text (Get-CollectorFixtureText -Name $Name -NameMap $NameMap)
}

function Copy-CollectorTree {
    # A deep copy of a tree (through its JSON text), so that a test can derive a second job from the first.
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowNull()][object]$Tree)

    ConvertFrom-CollectorJsonText -Text (ConvertTo-CollectorJson -InputObject $Tree)
}

function New-CollectorFake {
    # The state of the fake: the calls that were made and the routes that answer them.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()

    @{ Calls = [System.Collections.Generic.List[object]]::new(); Routes = [System.Collections.Generic.List[hashtable]]::new() }
}

function Add-CollectorRoute {
    # One answer of the fake. -Path is a regular expression over the path of the -Uri (the part before the question mark), -Parameter requires parameters of -UriParameter (a name and a regular
    # expression for the value each) or, as 'none', no -UriParameter at all, -Json is the text of the answer, -Form says how the times of the answer arrive (default: as ConvertFrom-Json gives
    # them; text: as text; local: a [datetime] of the kind Local; unspecified: of the kind Unspecified), -Status makes the call fail with that HTTP status (and -Code is the service code),
    # -Deadline makes it fail with ScanDeadlineExceeded, -Times limits how often the route answers (-1: always).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Fake,
        [Parameter(Mandatory)][string]$Path,
        [object]$Parameter = $null,
        [string]$Json = '{}',
        [ValidateSet('default', 'text', 'local', 'unspecified')][string]$Form = 'default',
        [int]$Status = 0,
        [string]$Code = '',
        [switch]$Deadline,
        [int]$Times = -1
    )

    $Fake.Routes.Add(@{ Path = $Path; Parameter = $Parameter; Json = $Json; Form = $Form; Status = $Status; Code = $Code; Deadline = [bool]$Deadline; Times = $Times })
}

function ConvertTo-CollectorTimeForm {
    # Rewrites every [datetime] of a parsed answer into the form that a reader of this repository can meet: the text that ConvertFrom-Json read it from, or a date of another kind.
    [CmdletBinding()]
    param([AllowNull()][object]$Node, [Parameter(Mandatory)][string]$Form)

    if ($null -eq $Node) { return $null }
    if ($Node -is [datetime]) {
        switch ($Form) {
            'text' { return Format-CollectorInstant -Value ([datetimeoffset]::new($Node.ToUniversalTime())) }
            'local' { return $Node.ToUniversalTime().ToLocalTime() }
            'unspecified' { return [datetime]::SpecifyKind($Node.ToUniversalTime(), [System.DateTimeKind]::Unspecified) }
        }
        return $Node
    }
    if ($Node -is [string] -or $Node -is [ValueType]) { return $Node }
    if ($Node -is [System.Collections.IList]) {
        $items = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Node) { $items.Add((ConvertTo-CollectorTimeForm -Node $item -Form $Form)) }
        return , $items.ToArray()
    }
    foreach ($property in @($Node.PSObject.Properties)) { $property.Value = ConvertTo-CollectorTimeForm -Node $property.Value -Form $Form }
    $Node
}

function Invoke-CollectorFakeRest {
    # What the mock of Invoke-ScanAzRest does. The mock hands over every parameter of the wrapper as the mock sees it (a parameter that the module did not pass is $null there, and
    # $PSBoundParameters is empty inside a mock body), so a test can see which parameters the module passed. It records the call, refuses the characters that the wrapper refuses, finds
    # the first route that matches (no route throws, like the default mock that every filtered mock needs), and answers like the wrapper: the text of the route through ConvertFrom-Json,
    # or the real typed error.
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
        if ($route.Status -ne 0) {
            $failure = [ScanAzRestFailed]::new(1, $route.Status, $(if ($route.Code.Length -gt 0) { $route.Code } else { $null }), [string[]]@(), "az rest GET failed: exit code 1, status $($route.Status), service code none.")
            throw [System.Management.Automation.ErrorRecord]::new($failure, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
        }
        $parsed = ConvertFrom-Json -InputObject $route.Json -Depth 30
        if ($route.Form -cne 'default') { $parsed = ConvertTo-CollectorTimeForm -Node $parsed -Form $route.Form }
        return $parsed
    }
    throw "the fake has no route for a GET of $path"
}

function New-CollectorContext {
    # A context that New-StageContext builds (never by hand) for the stage score. The Restore member carries what a test gives; the one restored ref has the vault id when -SourceVaultId is
    # given (an id or a list of ids: one ref for each). -Restore is the whole Restore member, for a test that wants a provider or a recovery point of an odd shape.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Provider = 'contract',
        [AllowNull()][object]$RecoveryPoint = $null,
        [AllowNull()][object]$Timing = $null,
        [string[]]$SourceVaultId = @(),
        [Nullable[datetime]]$DeadlineUtc = $null,
        [Parameter(Mandatory)][string]$ArtifactsDir,
        [object]$Restore = $null
    )

    $base = "/subscriptions/$script:CollectorSubscription/resourceGroups/rg-twin/providers"
    $ref = @([pscustomobject]@{ kind = 'vm'; shape = 'vm-disk'; resourceId = "$base/Microsoft.Compute/virtualMachines/vm1" })
    if (@($SourceVaultId).Count -gt 0) {
        $ref = @($SourceVaultId | ForEach-Object { [pscustomobject]@{ kind = 'vm'; shape = 'vm-disk'; resourceId = "$base/Microsoft.Compute/virtualMachines/vm1"; sourceVaultId = $_ } })
    }
    if ($null -eq $Restore) { $Restore = [pscustomobject]@{ Provider = $Provider; RecoveryPoint = $RecoveryPoint; Timings = $Timing; RestoredRefs = $ref } }
    $arguments = @{
        Stage          = 'score'
        RunId          = 'collector-001'
        SubscriptionId = $script:CollectorSubscription
        Region         = 'westus3'
        SourceCellRg   = 'rg-source'
        TwinRg         = 'rg-twin'
        CellType       = 'recovery-twin-ephemeral'
        Stage1Result   = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = "$base/Microsoft.Network/virtualNetworks/vnet-collector" } } }
        Restore        = $Restore
        ArtifactsDir   = $ArtifactsDir
        DeadlineUtc    = $(if ($null -ne $DeadlineUtc) { $DeadlineUtc } else { [datetime]::UtcNow.AddMinutes(5) })
    }
    New-StageContext @arguments
}

function Get-CollectorTimingObject {
    # Context.Restore.Timings of a drill that the provider timed up to the request and to the data and that holds no platform job time, with members changed by -Member (a null value is written as null) and members
    # dropped by -Remove. The instants are the stage-result contract text, as the score stage reads them from the Stage 2 artifact.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([hashtable]$Member = @{}, [string[]]$Remove = @())

    $timing = [ordered]@{
        requestedAt    = (Format-CollectorInstant -Value $script:CollectorRequestedAt)
        jobStartedAt   = $null
        jobCompletedAt = $null
        dataReadyAt    = (Format-CollectorInstant -Value $script:CollectorDataReadyAt)
    }
    foreach ($key in $Member.Keys) { $timing[$key] = $Member[$key] }
    foreach ($key in $Remove) { $timing.Remove($key) }
    [pscustomobject]$timing
}

function Get-CollectorPointObject {
    # Context.Restore.RecoveryPoint of an Azure Backup restore whose provider gave no creation time, with members changed by -Member and members dropped by -Remove.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([hashtable]$Member = @{}, [string[]]$Remove = @())

    $point = [ordered]@{
        id          = (Expand-CollectorText -Text $script:CollectorRsPointTemplate)
        createdAt   = $null
        tier        = 'snapshot'
        tierNative  = 'InstantRP'
        consistency = 'crash'
        source      = 'azure-backup'
    }
    foreach ($key in $Member.Keys) { $point[$key] = $Member[$key] }
    foreach ($key in $Remove) { $point.Remove($key) }
    [pscustomobject]$point
}

function Get-CollectorRunContext {
    # The stage context of a run of a collector, built by New-StageContext: a native provider, the recovery point and the timings of a test, and the restored refs with the vault id (the Recovery Services vault of
    # the fixtures unless -SourceVaultId says another; an empty list gives refs that name no vault).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [object]$Timing = (Get-CollectorTimingObject),
        [object]$Point = (Get-CollectorPointObject),
        [AllowNull()][object]$Provider = ([pscustomobject]@{ id = 'recovery-services-native'; version = '1.0.0'; kind = 'native' }),
        [string[]]$SourceVaultId = @((Expand-CollectorText -Text $script:CollectorRsVaultTemplate)),
        [Parameter(Mandatory)][string]$ArtifactsDir
    )

    New-CollectorContext -Provider $Provider -RecoveryPoint $Point -Timing $Timing -SourceVaultId $SourceVaultId -ArtifactsDir $ArtifactsDir
}

function Get-CollectorNamedMeasurement {
    # The measurement of a result that has the name, or $null.
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Result, [Parameter(Mandatory)][string]$Name)

    $found = @($Result.measurements | Where-Object { $_.name -ceq $Name })
    if ($found.Count -eq 0) { return $null }
    $found[0]
}

function Get-CollectorFixtureLeakClass {
    # The classes of value that a fixture text still holds (Get-FixtureLeak of the core-security group: GUID, address, host, email, URL, known name, secret), after masking exactly the all-zero GUID that stands
    # alone, which is the one id that a collector fixture may hold. A GUID of another value, a host and a URL still count.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $masked = [regex]::Replace($Text, '(?<![0-9A-Fa-f-])0{8}-0{4}-0{4}-0{4}-0{12}(?![0-9A-Fa-f-])', '<guid-0>')
    [string[]]@(Get-FixtureLeak -Text $masked)
}

function Get-CollectorCanaryName {
    # A unique name that holds no secret shape: built from pieces at run time, short and low in entropy.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Prefix)

    $Prefix + 'zq' + ([guid]::NewGuid().ToString('N').Substring(0, 6) -replace '[0-9]', 'k')
}
