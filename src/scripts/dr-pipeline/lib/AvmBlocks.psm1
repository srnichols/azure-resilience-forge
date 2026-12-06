#Requires -Version 7.4

<#
.SYNOPSIS
    The AVM building blocks of the twin network: the exact pins of the two Azure Verified Modules, the probe of the registry and the module cache, the compile check of network.avm.bicep and
    the plan that records what was found.

.DESCRIPTION
    The module follows the stage-result contract and the stage-descriptor contract. The pins are data of the descriptor avm-blocks.json (the option pins) and are checked here: Test-AvmPins accepts a version only as three
    numbers (1 to 9 digits each, no leading zero) and refuses latest, a range (^, ~, *, a comparison, a wildcard, a comma), an empty or missing version and a pin that is missing, with unavailable(unpinned-module) and a
    detail that names the module (one of the two of the closed set, never the value). Get-AvmBlockPlan asks a probe, for each pin, whether the Bicep module cache or the registry can serve it; the probe is a script
    block parameter (tests inject both answers) and its default, Invoke-AvmRegistryProbe, looks in the cache first and then makes one HTTPS GET of the tag list of the pinned module (5 seconds, no redirect): it is the
    one place of the module that makes a web call. When every pin can be served the file network.avm.bicep is built and linted with the local az bicep (compile passed or failed); otherwise nothing is built and the
    state is skipped with the reason registry-unreachable. The plan {schemaVersion, flavor, pins, compile} is what TwinStage.psm1 reads to decide the network flavour.

    unverified: that a run that has the registry (or a cache that holds the pins) compiles network.avm.bicep without an error: the file never compiled against the registry, because neither the registry nor a cache
    was there when it was written. The shape of the tag list of the registry (a JSON object with a tags list) is the one of the registry API and was not read from a live answer in this module either.

    The module is ASCII.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---- constants ----

# The two modules of the closed set, in the order in which a missing or a loose pin is reported: the module references of network.avm.bicep and the names of avmPins of the API manifest.
$script:ModuleSet = [string[]]@('br/public:avm/res/network/virtual-network', 'br/public:avm/res/network/network-security-group')
$script:RegistryPrefix = 'br/public:'
$script:RegistryHost = 'mcr.microsoft.com'
# Three numbers of 1 to 9 digits with no leading zero: the form of every tag of the two modules. A pre-release or a build part is not a pin of this module.
$script:VersionPattern = '\A(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\z'
$script:ProbeTimeoutSeconds = 5
$script:OptionSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('pins'), [System.StringComparer]::Ordinal)
$script:PinMemberSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@('module', 'version'), [System.StringComparer]::Ordinal)
$script:DefaultBicepPath = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'bicep', 'foundation', 'twin-builder', 'network.avm.bicep'))
$script:CliUnsafe = '[&%^|<>"\r\n]'

# ---- small helpers (private) ----

function Get-AvmEntry {
    # {Has, Value} of a member of a dictionary or an object, the name compared as it is written (a Hashtable and the properties of an object are case-insensitive in PowerShell, so the names are walked).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory)][string]$Name)

    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) {
            if ($key -is [string] -and [string]::Equals($key, $Name, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Has = $true; Value = $InputObject[$key] } }
        }
    }
    elseif ($null -ne $InputObject -and $InputObject -isnot [string] -and $InputObject -isnot [System.ValueType]) {
        foreach ($property in $InputObject.PSObject.Properties) {
            if ([string]::Equals($property.Name, $Name, [System.StringComparison]::Ordinal)) { return [pscustomobject]@{ Has = $true; Value = $property.Value } }
        }
    }
    [pscustomobject]@{ Has = $false; Value = $null }
}

function Get-AvmMemberName {
    # The names of the members of a dictionary or an object, as written (call it inside @()).
    [CmdletBinding()]
    [OutputType([object[]])]
    param([AllowNull()][object]$InputObject)

    if ($InputObject -is [System.Collections.IDictionary]) { foreach ($key in $InputObject.Keys) { $key } }
    elseif ($null -ne $InputObject -and $InputObject -isnot [string] -and $InputObject -isnot [System.ValueType]) { foreach ($property in $InputObject.PSObject.Properties) { $property.Name } }
}

function Get-AvmShownName {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Name)

    $text = $(if ($Name -is [string]) { $Name } else { '' })
    $shown = [regex]::Replace($text, '[^\x20-\x7E]', '?')
    if ($shown.Length -gt 40) { $shown = $shown.Substring(0, 40) + '...' }
    $shown
}

function New-AvmVerdict {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([bool]$Valid = $true, [string]$Reason = '', [string]$Detail = '', [string]$Key = '', [object[]]$Pin = @())

    [pscustomobject][ordered]@{
        Valid  = $Valid
        Reason = $(if ($Reason.Length -eq 0) { $null } else { $Reason })
        Detail = $(if ($Detail.Length -eq 0) { $null } else { $Detail })
        Key    = $Key
        Pin    = [pscustomobject[]]@($Pin)
    }
}

function Get-AvmRepository {
    # The repository path of a module of the closed set in the registry: bicep/avm/res/network/virtual-network.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Module)

    'bicep/' + $Module.Substring($script:RegistryPrefix.Length)
}

# ---- the pins ----

function Test-AvmPins {
    <#
    .SYNOPSIS
        Checks the list of pins: {Valid, Reason, Detail, Key, Pin}, the pins in the order of the closed set when they are valid.

    .DESCRIPTION
        The pins are a list of objects (dictionaries or objects) with exactly the members module and version, compared by name as written. The checks run in this order and the first failure is the answer:
        pins-option (not a list), pin-shape (an item that is not an object with exactly those two text-or-missing members, or with a module that is not text), unknown-module (a module of another name or of another letter
        case; Key is the shown name, never a version), duplicate-pin (a module twice), and then, for each module of the closed set in its order, unpinned-module (a missing pin, or a version that is not exactly three
        numbers: latest, a range, a wildcard, a comma, an empty text, a number, null): its Detail is the name of that module and never the value. The reason of the first four is customer-config.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The plural name is part of the interface of the module: the function checks the list of pins.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Pin)

    if ($Pin -is [string] -or $Pin -is [System.Collections.IDictionary] -or $Pin -isnot [System.Collections.IEnumerable]) { return (New-AvmVerdict -Valid $false -Reason 'customer-config' -Detail 'pins-option' -Key 'pins') }
    $found = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
    foreach ($item in $Pin) {
        $names = @(Get-AvmMemberName -InputObject $item)
        $module = Get-AvmEntry -InputObject $item -Name 'module'
        if ($null -eq $item -or $item -is [string] -or $item -is [System.ValueType] -or -not $module.Has -or $module.Value -isnot [string]) { return (New-AvmVerdict -Valid $false -Reason 'customer-config' -Detail 'pin-shape' -Key 'pins') }
        foreach ($name in $names) { if ($name -isnot [string] -or -not $script:PinMemberSet.Contains($name)) { return (New-AvmVerdict -Valid $false -Reason 'customer-config' -Detail 'pin-shape' -Key 'pins') } }
        if ($script:ModuleSet -cnotcontains $module.Value) { return (New-AvmVerdict -Valid $false -Reason 'customer-config' -Detail 'unknown-module' -Key (Get-AvmShownName -Name $module.Value)) }
        if (-not $found.TryAdd($module.Value, (Get-AvmEntry -InputObject $item -Name 'version'))) { return (New-AvmVerdict -Valid $false -Reason 'customer-config' -Detail 'duplicate-pin' -Key 'pins') }
    }
    $pins = [System.Collections.Generic.List[object]]::new()
    foreach ($module in $script:ModuleSet) {
        $version = $null
        if ($found.ContainsKey($module)) { $version = $found[$module].Value }
        if ($version -isnot [string] -or -not [regex]::IsMatch($version, $script:VersionPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
            return (New-AvmVerdict -Valid $false -Reason 'unpinned-module' -Detail $module -Key $module)
        }
        $pins.Add([pscustomobject][ordered]@{ module = $module; version = $version })
    }
    New-AvmVerdict -Pin $pins.ToArray()
}

function Test-AvmOption {
    <#
    .SYNOPSIS
        Checks the options of the module avm-blocks by name (case-sensitive) and type: {Valid, Reason, Detail, Key, Pin}.

    .DESCRIPTION
        The only option is pins (the descriptor gives its default, so the option is required here: the orchestrator merges the defaults before it calls the module). A problem is unavailable(customer-config) with a
        Detail that names the option and never its value: options (not a dictionary), unknown-option (Key is the shown name), pins-option and the details of Test-AvmPins; an inexact pin is
        unavailable(unpinned-module). A valid option returns the pins in the order of the closed set.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Options)

    if ($null -eq $Options) { $Options = [ordered]@{} }
    if ($Options -isnot [System.Collections.IDictionary]) { return (New-AvmVerdict -Valid $false -Reason 'customer-config' -Detail 'options' -Key 'options') }
    foreach ($key in $Options.Keys) {
        if ($key -isnot [string] -or -not $script:OptionSet.Contains($key)) { return (New-AvmVerdict -Valid $false -Reason 'customer-config' -Detail 'unknown-option' -Key (Get-AvmShownName -Name $key)) }
    }
    $pins = Get-AvmEntry -InputObject $Options -Name 'pins'
    if (-not $pins.Has) { return (New-AvmVerdict -Valid $false -Reason 'customer-config' -Detail 'pins-option' -Key 'pins') }
    Test-AvmPins -Pin $pins.Value
}

# ---- the probe ----

function Invoke-AvmRegistryProbe {
    <#
    .SYNOPSIS
        The default probe: {Cache, Registry} for one pin, the Bicep module cache first and the registry only when the cache does not hold the pin.

    .DESCRIPTION
        The pin must be one of the closed set with an exact version (an ArgumentException otherwise), so that the path and the address below are built from checked parts only. Cache is true when the Bicep module
        cache (CacheRoot, by default .bicep in the home folder) holds main.json of that version of that module. When it does not, one HTTPS GET of the tag list of the module is made (the only web call of this
        module; 5 seconds to connect and 5 seconds for each read, no redirect) and Registry is true for an answer 200 whose tags list holds the version exactly; any failure, another status, a tag list that is not JSON
        or does not hold the version is false. Nothing is written and no sign-in is used.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][object]$Pin, [string]$CacheRoot = [System.IO.Path]::Combine([System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::UserProfile), '.bicep'))

    $module = Get-AvmEntry -InputObject $Pin -Name 'module'
    $version = Get-AvmEntry -InputObject $Pin -Name 'version'
    if ($module.Value -isnot [string] -or $script:ModuleSet -cnotcontains $module.Value -or $version.Value -isnot [string] -or
        -not [regex]::IsMatch($version.Value, $script:VersionPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) {
        throw [System.ArgumentException]::new('The pin is not one of the two modules with an exact version.', 'Pin')
    }
    $repository = Get-AvmRepository -Module $module.Value
    # The layout of the Bicep module cache: br/<registry>/<repository with $ for the slashes>/<tag>$/main.json.
    $cached = [System.IO.Path]::Combine($CacheRoot, 'br', $script:RegistryHost, ($repository.Replace('/', '$')), ($version.Value + '$'), 'main.json')
    if ([System.IO.File]::Exists($cached)) { return [pscustomobject]@{ Cache = $true; Registry = $false } }

    $registry = $false
    try {
        $answer = Invoke-WebRequest -Uri "https://$($script:RegistryHost)/v2/$repository/tags/list" -Method Get -ConnectionTimeoutSeconds $script:ProbeTimeoutSeconds -OperationTimeoutSeconds $script:ProbeTimeoutSeconds -MaximumRedirection 0 -ErrorAction Stop
        if ($answer.StatusCode -eq 200) {
            $tags = (ConvertFrom-Json -InputObject ([string]$answer.Content) -ErrorAction Stop).tags
            $registry = ($tags -is [System.Array] -and $tags -ccontains $version.Value)
        }
    }
    catch { $registry = $false }
    [pscustomobject]@{ Cache = $false; Registry = $registry }
}

# ---- the compile check ----

function Invoke-AvmBicepCommand {
    # The only function that starts az: the local az bicep commands, with the arguments they are given. {ExitCode, Output, ErrorOutput}: the lines of the two streams, apart.
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string[]]$Argument)

    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $all = @(& az @Argument 2>&1) }
    finally { $ErrorActionPreference = $saved }
    $exitVariable = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    $exit = $(if ($null -ne $exitVariable -and $null -ne $exitVariable.Value) { [int]$exitVariable.Value } else { 0 })
    $out = [System.Collections.Generic.List[string]]::new()
    $err = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $all) {
        # The message of the exception and not ToString(): on pwsh 7.4 an empty line of the error stream turns into the name of the exception type there.
        if ($item -is [System.Management.Automation.ErrorRecord]) { $err.Add([string]$item.Exception.Message) }
        else { $out.Add([string]$item) }
    }
    [pscustomobject]@{ ExitCode = $exit; Output = [string[]]$out.ToArray(); ErrorOutput = [string[]]$err.ToArray() }
}

function Invoke-AvmCompile {
    <#
    .SYNOPSIS
        Builds and lints a Bicep file with the local az bicep: {Passed, Detail}.

    .DESCRIPTION
        az bicep build --file <path> --stdout must exit with 0 and print a JSON template, and az bicep lint --file <path> --diagnostics-format sarif must exit with 0 (it exits with 1 for a file with an error; warnings
        do not fail it). Detail of a failure: file-missing, unsafe-path (a character that the Windows az.cmd shim damages), build-failed or lint-failed; it is empty for a pass. The text of az is never kept.
        The registry or a cache that holds the pins is needed for a file that references the modules: the caller asks the probe first.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Path)

    if ([regex]::IsMatch($Path, $script:CliUnsafe)) { return [pscustomobject]@{ Passed = $false; Detail = 'unsafe-path' } }
    if (-not [System.IO.File]::Exists($Path)) { return [pscustomobject]@{ Passed = $false; Detail = 'file-missing' } }
    $build = Invoke-AvmBicepCommand -Argument @('bicep', 'build', '--file', $Path, '--stdout')
    $template = $null
    if ($build.ExitCode -eq 0) {
        $text = [string]::Join("`n", @($build.Output | ForEach-Object { [string]$_ }))
        $start = $text.IndexOf('{', [System.StringComparison]::Ordinal)
        if ($start -ge 0) {
            try { $template = ConvertFrom-Json -InputObject $text.Substring($start) -ErrorAction Stop }
            catch { $template = $null }
        }
    }
    if ($build.ExitCode -ne 0 -or $null -eq $template) { return [pscustomobject]@{ Passed = $false; Detail = 'build-failed' } }
    $lint = Invoke-AvmBicepCommand -Argument @('bicep', 'lint', '--file', $Path, '--diagnostics-format', 'sarif')
    if ($lint.ExitCode -ne 0) { return [pscustomobject]@{ Passed = $false; Detail = 'lint-failed' } }
    [pscustomobject]@{ Passed = $true; Detail = '' }
}

# ---- the plan ----

function Get-AvmBlockPlan {
    <#
    .SYNOPSIS
        Checks the pins, asks the probe whether the registry or the cache can serve them, compiles network.avm.bicep when they can, and returns {State, Reason, Detail, Plan}.

    .DESCRIPTION
        State is unavailable (Reason customer-config or unpinned-module with the Detail of Test-AvmOption, no Plan), complete (every pin can be served and the compile passed), skipped (some pin can be served by neither
        the cache nor the registry: Reason registry-unreachable, Detail the module that could not be served, nothing is built) or unavailable with the reason engine-error and the detail compile-failed (the compile
        ran and failed). Every state but the first has a Plan: {schemaVersion 1, flavor avm, pins [{module, version}], compile passed, skipped or failed}, which is what the entrypoint writes.
        Probe is a script block that takes the pin and returns {Cache, Registry}, two booleans; the default is Invoke-AvmRegistryProbe. An answer that is not an object with a true Cache or a true Registry, and a probe
        that throws, mean that the pin cannot be served. The probe is asked once for each pin, in the order of the closed set, and the answers are all collected before a decision is made. BicepPath is the file to compile
        (by default network.avm.bicep beside the other Bicep files of the twin builder).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowNull()][object]$Options, [scriptblock]$Probe, [string]$BicepPath = $script:DefaultBicepPath)

    $verdict = Test-AvmOption -Options $Options
    if (-not $verdict.Valid) { return [pscustomobject][ordered]@{ State = 'unavailable'; Reason = $verdict.Reason; Detail = $verdict.Detail; Plan = $null } }

    $unserved = $null
    foreach ($pin in $verdict.Pin) {
        $answer = $null
        try { $answer = $(if ($null -ne $Probe) { & $Probe $pin } else { Invoke-AvmRegistryProbe -Pin $pin }) }
        catch { $answer = $null }
        $cache = Get-AvmEntry -InputObject $answer -Name 'Cache'
        $registry = Get-AvmEntry -InputObject $answer -Name 'Registry'
        $served = ($cache.Value -is [bool] -and $cache.Value) -or ($registry.Value -is [bool] -and $registry.Value)
        if (-not $served -and $null -eq $unserved) { $unserved = [string]$pin.module }
    }

    $compile = 'skipped'
    if ($null -eq $unserved) { $compile = $(if ((Invoke-AvmCompile -Path $BicepPath).Passed) { 'passed' } else { 'failed' }) }
    $plan = [pscustomobject][ordered]@{ schemaVersion = 1; flavor = 'avm'; pins = [pscustomobject[]]@($verdict.Pin); compile = $compile }
    if ([string]::Equals($compile, 'passed', [System.StringComparison]::Ordinal)) { return [pscustomobject][ordered]@{ State = 'complete'; Reason = $null; Detail = $null; Plan = $plan } }
    if ([string]::Equals($compile, 'failed', [System.StringComparison]::Ordinal)) { return [pscustomobject][ordered]@{ State = 'unavailable'; Reason = 'engine-error'; Detail = 'compile-failed'; Plan = $plan } }
    [pscustomobject][ordered]@{ State = 'skipped'; Reason = 'registry-unreachable'; Detail = $unserved; Plan = $plan }
}

Export-ModuleMember -Function Test-AvmPins, Test-AvmOption, Invoke-AvmRegistryProbe, Get-AvmBlockPlan
