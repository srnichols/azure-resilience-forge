#Requires -Version 7.4

# Offline support for the Forge Connect unit tests. Dot-source this file; it is not a module.
# It defines only the retained mock, canary, metadata-stub, state-cleanup and parameter-surface helpers.

Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot '..' 'core-security' '_common.ps1')
. (Join-Path $PSScriptRoot '..' 'stage-framework' '_common.ps1')

$script:HybridConnectRepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path

function Get-ConnectMockStatusPhrase {
    <#
    .SYNOPSIS
        The reason phrase that az prints for an HTTP status, or $null for a status that the fake az does not know.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][int]$Status)

    $phrase = @{
        400 = 'Bad Request'; 401 = 'Unauthorized'; 403 = 'Forbidden'; 404 = 'Not Found'; 405 = 'Method Not Allowed'; 408 = 'Request Timeout'
        409 = 'Conflict'; 410 = 'Gone'; 412 = 'Precondition Failed'; 422 = 'Unprocessable Entity'; 429 = 'Too Many Requests'
        500 = 'Internal Server Error'; 502 = 'Bad Gateway'; 503 = 'Service Unavailable'; 504 = 'Gateway Timeout'
    }
    if ($phrase.ContainsKey($Status)) { return $phrase[$Status] }
    $null
}

function Add-ConnectMockRoute {
    <#
    .SYNOPSIS
        Adds one route to a mock: the calls whose method is Method and whose address matches PathPattern (and whose body matches BodyPattern) are answered.

    .DESCRIPTION
        Exactly one answer: Body (an object, sent as JSON), Json (the text, an empty one answers nothing, as a 204 does) or Status with Code (a failure
        in the form of az, so that the real wrapper raises ScanAzRestFailed with that status and service code). A route is a regular expression
        that is matched anywhere in the address, which holds the query parameters that the call passed. The first route that matches answers.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Mock,
        [string]$Method = 'GET',
        [string]$PathPattern,
        [string]$BodyPattern,
        [object]$Body,
        [string]$Json,
        [int]$Status,
        [string]$Code
    )

    $verb = @('GET', 'PUT', 'POST', 'PATCH', 'DELETE')
    if ($Method -cnotin $verb) { throw [System.ArgumentException]::new('A route names one of GET, PUT, POST, PATCH or DELETE.', 'Method') }
    if ([string]::IsNullOrEmpty($PathPattern)) { throw [System.ArgumentException]::new('A route needs a path pattern.', 'PathPattern') }
    [void][regex]::new($PathPattern)
    if (-not [string]::IsNullOrEmpty($BodyPattern)) { [void][regex]::new($BodyPattern) }
    $answers = @($PSBoundParameters.ContainsKey('Body'), $PSBoundParameters.ContainsKey('Json'), $PSBoundParameters.ContainsKey('Status')) | Where-Object { $_ }
    if (@($answers).Count -ne 1) { throw [System.ArgumentException]::new('A route names exactly one answer: Body, Json or Status with Code.', 'Body') }
    $kind = 'body'
    if ($PSBoundParameters.ContainsKey('Json')) { $kind = 'json' }
    if ($PSBoundParameters.ContainsKey('Status')) {
        $kind = 'status'
        if ($null -eq (Get-ConnectMockStatusPhrase -Status $Status)) { throw [System.ArgumentException]::new('The status has no phrase in the error form of az.', 'Status') }
        if ([string]::IsNullOrEmpty($Code)) { throw [System.ArgumentException]::new('A failure route needs the service code.', 'Code') }
    }
    $Mock.Routes.Add(@{ Method = $Method; PathPattern = $PathPattern; BodyPattern = $BodyPattern; Kind = $kind; Body = $Body; Json = $Json; Status = $Status; Code = $Code })
}

function Get-ConnectMockCall {
    <#
    .SYNOPSIS
        The calls that a mock recorded, in order, optionally of one method. Each is { Method, Url, UriParameter, Body, BodyPath, Headers, Resource, Matched }; BodyPath is the file that the wrapper wrote the body to ('' when none).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Mock,
        [string]$Method
    )

    foreach ($call in $Mock.Calls) {
        if ([string]::IsNullOrEmpty($Method) -or [string]::Equals($call.Method, $Method, [System.StringComparison]::Ordinal)) { $call }
    }
}

function Invoke-ConnectMockAz {
    <#
    .SYNOPSIS
        What the fake az does with one call: it records it and answers from the first matching route, or throws.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Argument
    )

    $known = @('--method', '--url', '--body', '--headers', '--uri-parameters', '--resource')
    $option = @{}
    for ($index = 0; $index -lt $Argument.Count - 1; $index++) {
        if ($Argument[$index] -cin $known) { $option[$Argument[$index]] = $Argument[$index + 1]; $index++ }
    }
    $isRest = $Argument.Count -gt 0 -and [string]::Equals($Argument[0], 'rest', [System.StringComparison]::Ordinal)
    if (-not $isRest) {
        $label = 'az ' + $(if ($Argument.Count -gt 0) { $Argument[0] } else { '' })
        $State.Unmatched.Add($label)
        $State.Calls.Add([pscustomobject]@{ Method = ''; Url = ''; UriParameter = $null; Body = $null; BodyPath = ''; Headers = @(); Resource = ''; Matched = $false })
        $global:LASTEXITCODE = 1
        throw [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new("The fake az was called with no route for: $label"), 'ConnectMockUnmatchedCall', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
    }

    $method = if ($option.ContainsKey('--method')) { $option['--method'].ToUpperInvariant() } else { 'GET' }
    $url = if ($option.ContainsKey('--url')) { $option['--url'] } else { '' }
    $body = $null
    $bodyPath = ''
    if ($option.ContainsKey('--body') -and $option['--body'].StartsWith('@', [System.StringComparison]::Ordinal)) {
        $bodyFile = $option['--body'].Substring(1)
        $bodyPath = $bodyFile
        if (Test-Path -LiteralPath $bodyFile) { $body = [System.IO.File]::ReadAllText($bodyFile) }
    }
    $uriParameter = $null
    $target = $url
    if ($option.ContainsKey('--uri-parameters') -and $option['--uri-parameters'].StartsWith('@', [System.StringComparison]::Ordinal)) {
        $parameterFile = $option['--uri-parameters'].Substring(1)
        if (Test-Path -LiteralPath $parameterFile) {
            $uriParameter = [System.IO.File]::ReadAllText($parameterFile) | ConvertFrom-Json -AsHashtable
            foreach ($name in $uriParameter.Keys) { $target += $(if ($target.Contains('?')) { '&' } else { '?' }) + "$name=$($uriParameter[$name])" }
        }
    }
    $headers = @()
    if ($option.ContainsKey('--headers') -and $option['--headers'].StartsWith('@', [System.StringComparison]::Ordinal) -and (Test-Path -LiteralPath $option['--headers'].Substring(1))) {
        $headers = @(([System.IO.File]::ReadAllText($option['--headers'].Substring(1)) | ConvertFrom-Json -AsHashtable).Keys)
    }
    $call = [pscustomobject]@{ Method = $method; Url = $url; UriParameter = $uriParameter; Body = $body; BodyPath = $bodyPath; Headers = $headers; Resource = $(if ($option.ContainsKey('--resource')) { $option['--resource'] } else { '' }); Matched = $false }
    $State.Calls.Add($call)

    foreach ($route in $State.Routes) {
        if (-not [string]::Equals($route.Method, $method, [System.StringComparison]::Ordinal)) { continue }
        if (-not [regex]::IsMatch($target, $route.PathPattern)) { continue }
        if (-not [string]::IsNullOrEmpty($route.BodyPattern) -and ($null -eq $body -or -not [regex]::IsMatch($body, $route.BodyPattern))) { continue }
        $call.Matched = $true
        if ($route.Kind -ceq 'status') {
            $global:LASTEXITCODE = 1
            return ('ERROR: {0}({{"error":{{"code":"{1}","message":"The service answered."}}}})' -f (Get-ConnectMockStatusPhrase -Status $route.Status), $route.Code)
        }
        $global:LASTEXITCODE = 0
        if ($route.Kind -ceq 'json') { return $route.Json }
        return (ConvertTo-Json -InputObject $route.Body -Depth 20 -Compress)
    }
    $State.Unmatched.Add("$method $url")
    $global:LASTEXITCODE = 1
    throw [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new("The fake az was called with no route for: $method $url"), 'ConnectMockUnmatchedCall', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function New-ConnectMock {
    <#
    .SYNOPSIS
        Fakes az in the scope of ScanEngine.Common, where the real Invoke-ScanAzRest and Invoke-ScanAzGraph call it, and returns the state that records the calls.

    .DESCRIPTION
        Call it from a BeforeAll, BeforeEach or It of a Pester file that has imported ScanEngine.Common: the Mock lives as long as that block does.
        Because the real wrappers run, their own refusals and their error shape are exercised. A call that no route names is recorded in Unmatched
        and throws ConnectMockUnmatchedCall: it never reaches the real az. The state is
        { Calls, Routes, Unmatched }; a test reads it through Get-ConnectMockCall and the two Assert functions. The call changes LASTEXITCODE:
        keep Get-ExitCodeState and Restore-ExitCodeState around it.

    .PARAMETER Route
        Routes as hashtables with the keys of Add-ConnectMockRoute (Method, PathPattern, BodyPattern, Body, Json, Status, Code).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([hashtable[]]$Route = @())

    $state = [pscustomobject]@{
        Calls     = [System.Collections.Generic.List[object]]::new()
        Routes    = [System.Collections.Generic.List[hashtable]]::new()
        Unmatched = [System.Collections.Generic.List[string]]::new()
    }
    foreach ($entry in $Route) { Add-ConnectMockRoute -Mock $state @entry }
    $handler = ${function:Invoke-ConnectMockAz}
    Mock az -ModuleName ScanEngine.Common -MockWith ({ & $handler $state @($args | ForEach-Object { "$_" }) }.GetNewClosure())
    $state
}

function Assert-NoWriteCall {
    <#
    .SYNOPSIS
        Fails when a mock recorded a call that is not a GET, apart from a POST to Resource Graph (or to an address that the caller allows).

    .DESCRIPTION
        A call that no route answered counts too, by its method. The message names the number and the verb of each call, never its address.

    .PARAMETER AllowPostPattern
        Regular expressions of the addresses that a POST may go to. The default is the Resource Graph endpoint, the one POST that reads.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Mock,
        [string[]]$AllowPostPattern = @('/providers/Microsoft\.ResourceGraph/resources')
    )

    $findings = [System.Collections.Generic.List[string]]::new()
    $number = 0
    foreach ($call in $Mock.Calls) {
        $number++
        if ([string]::IsNullOrEmpty($call.Method) -or [string]::Equals($call.Method, 'GET', [System.StringComparison]::Ordinal)) { continue }
        if ([string]::Equals($call.Method, 'POST', [System.StringComparison]::Ordinal) -and @($AllowPostPattern | Where-Object { [regex]::IsMatch($call.Url, $_) }).Count -gt 0) { continue }
        $findings.Add("call $number is a $($call.Method)")
    }
    if ($findings.Count -gt 0) { throw [System.InvalidOperationException]::new("The mock recorded a write ($($findings.Count)): $($findings -join '; ')") }
}

function Assert-NoUnmatchedCall {
    <#
    .SYNOPSIS
        Fails when a mock was called with something that no route names.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Mock)

    if ($Mock.Unmatched.Count -gt 0) { throw [System.InvalidOperationException]::new("The mock was called $($Mock.Unmatched.Count) time(s) with no route: $($Mock.Unmatched -join '; ')") }
}

function New-ConnectCanary {
    <#
    .SYNOPSIS
        A unique secret-shaped string for a canary test: put it where a secret must never go, run the code, and look for its unique part.

    .DESCRIPTION
        Every kind holds a run of 20 or more lower-case hex digits that no other canary holds, so a test finds it by that run. The text is built
        from pieces at run time and no literal of this file has the shape of a secret, so the secret scan of a commit stays quiet.

    .PARAMETER Kind
        jwt (the default), sas, account-key or private-key: the kinds that Test-ConnectSecretFree reports.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([string])]
    param([ValidateSet('jwt', 'sas', 'account-key', 'private-key')][string]$Kind = 'jwt')

    $hex = ([guid]::NewGuid().ToString('N')) + ([guid]::NewGuid().ToString('N')) + ([guid]::NewGuid().ToString('N'))
    switch ($Kind) {
        'jwt' { return ('ey' + 'J' + $hex.Substring(0, 14) + '.' + 'ey' + 'J' + $hex.Substring(14, 14) + '.' + $hex.Substring(28, 22)) }
        'sas' { return ('sv=2024-11-04&sp=r&se=2099-01-01T00%3A00%3A00Z&' + 'si' + 'g=' + $hex.Substring(0, 40)) }
        'account-key' { return ('DefaultEndpointsProtocol=https;AccountName=canary;' + 'Account' + 'Key=' + $hex.Substring(0, 64) + ';EndpointSuffix=core.windows.net') }
        default { return ('-----BEGIN ' + 'PRIVATE ' + 'KEY-----' + "`n" + $hex.Substring(0, 64) + "`n" + $hex.Substring(32, 64) + "`n" + '-----END ' + 'PRIVATE ' + 'KEY-----') }
    }
}

function Assert-NoRegistryReaderCopy {
    <#
    .SYNOPSIS
        Fails when a file under the given paths defines Get-CanonicalMeasurementName, holds a private measurement-table heading that a parser has to
        find, or names the registry file.

    .DESCRIPTION
        A pattern scan and not a reader. Forge Connect keeps no reader, copy or table parser of the canonical registry.
        A PowerShell file is read by its syntax tree: a definition is a hit, a call or a string is not (a string that holds the table heading is,
        by the second rule). The two other rules read the text of every file, without regard to letter case. The two files that hold the scan and
        its scan text, tests/hybrid-connect/_common.ps1 is the only exception. It throws once with every hit
        as a path and a rule, never the text of a line. A path that does not exist, or a PowerShell file that does not parse, is an error too.

    .PARAMETER Path
        Files and folders (searched recursively), absolute or relative to the repository root.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$Path,
        [string]$RepoRoot = $script:HybridConnectRepoRoot
    )

    $exempt = @('tests/hybrid-connect/_common.ps1')
    $heading = 'Canonical measurement names'
    $registryFile = 'canonical-registry.json'
    $functionName = 'Get-CanonicalMeasurementName'
    $comparison = [System.StringComparison]::OrdinalIgnoreCase

    $files = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $Path) {
        $full = if ([System.IO.Path]::IsPathRooted($entry)) { $entry } else { Join-Path $RepoRoot $entry }
        if (-not (Test-Path -LiteralPath $full)) { throw [System.IO.FileNotFoundException]::new('The path to scan does not exist.', $entry) }
        $item = Get-Item -LiteralPath $full -Force
        if ($item.PSIsContainer) { foreach ($file in @(Get-ChildItem -LiteralPath $item.FullName -Recurse -File -Force | Sort-Object -Property FullName)) { $files.Add($file.FullName) } }
        else { $files.Add($item.FullName) }
    }

    $hits = [System.Collections.Generic.List[string]]::new()
    foreach ($file in $files) {
        $relative = [System.IO.Path]::GetRelativePath($RepoRoot, $file).Replace('\', '/')
        if (@($exempt | Where-Object { [string]::Equals($_, $relative, $comparison) }).Count -gt 0) { continue }
        $text = [System.IO.File]::ReadAllText($file)
        if ($text.IndexOf($heading, $comparison) -ge 0) { $hits.Add("${relative}: holds the heading of the measurement table") }
        if ($text.IndexOf($registryFile, $comparison) -ge 0) { $hits.Add("${relative}: names the registry file") }
        if ($file -imatch '\.(ps1|psm1)\z') {
            $parseErrors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$parseErrors)
            if (@($parseErrors).Count -gt 0) { throw [System.FormatException]::new("The file does not parse and cannot be scanned: $relative") }
            foreach ($definition in @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))) {
                $name = [regex]::Replace($definition.Name, '^(global|script|local|private):', '', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
                if ([string]::Equals($name, $functionName, $comparison)) { $hits.Add("${relative}: defines $functionName") }
            }
        }
    }
    if ($hits.Count -gt 0) { throw [System.InvalidOperationException]::new("The registry reader scan found $($hits.Count) hit(s):`n  " + ($hits -join "`n  ")) }
}

$script:ContainerMetadataStubSource = [ordered]@{
    'ConvertTo-ContainerMetadata'  = @'
param([Parameter(Mandatory)][hashtable]$RunTag)
$map = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$map['drillId'] = 'drillId'
$map['forge-expires-utc'] = 'forge_expires_utc'
$map['forge-ttl-minutes'] = 'forge_ttl_minutes'
$map['forge-role'] = 'forge_role'
$map['forge-lab'] = 'forge_lab'
$fail = { param([string]$Message) throw [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new($Message), 'ContainerMetadataNameInvalid', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null) }
$byText = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
foreach ($item in $RunTag.GetEnumerator()) { $byText[[string]$item.Key] = $item.Value }
[string[]]$names = @($byText.Keys)
[System.Array]::Sort($names, [System.StringComparer]::Ordinal)
$result = @{}
$used = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
foreach ($name in $names) {
    $dropped = [string]::Equals($name, 'forge-drill-id', [System.StringComparison]::OrdinalIgnoreCase)
    $mapped = $null
    if (-not $dropped -and -not $map.TryGetValue($name, [ref]$mapped)) { & $fail 'The tag has no container metadata name.' }
    $value = $byText[$name]
    if ($value -isnot [string]) { & $fail 'The value of a tag is not a string.' }
    if ($value -cmatch '[^\x20-\x7E]') { & $fail 'The value of a tag holds a character outside printable ASCII.' }
    if ($dropped) { continue }
    if ($mapped -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*\z') { & $fail 'The container metadata name is not valid.' }
    if (-not $used.Add($mapped)) { & $fail 'Two tags map to one container metadata name.' }
    $result[$mapped] = $value
}
$result
'@
    'Assert-ContainerMetadataName' = @'
param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Name)
if ($Name -cnotmatch '^[A-Za-z_][A-Za-z0-9_]*\z') {
    throw [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('The container metadata name is not valid.'), 'ContainerMetadataNameInvalid', [System.Management.Automation.ErrorCategory]::InvalidArgument, $null)
}
$Name
'@
}

function Get-ContainerMetadataStubDefinition {
    <#
    .SYNOPSIS
        The definition of one stub function of the container-metadata surface, as a script block with its parameter block.
    #>
    [CmdletBinding()]
    [OutputType([scriptblock])]
    param([Parameter(Mandatory)][ValidateSet('ConvertTo-ContainerMetadata', 'Assert-ContainerMetadataName')][string]$Name)

    [scriptblock]::Create($script:ContainerMetadataStubSource[$Name])
}

function Register-ContainerMetadataSurface {
    <#
    .SYNOPSIS
        Returns real when ConvertTo-ContainerMetadata and Assert-ContainerMetadataName exist, and otherwise defines the missing one as a global stub and returns stub.

    .DESCRIPTION
        Get-Command decides, and a command that exists is never replaced. The stub has the signature of the real function (-RunTag of type
        hashtable, -Name of type string) and implements the public metadata contract. It defines global functions, so a test that reaches the stub branch
        runs in a child process, or removes them in finally. The parity check
        Test-ContainerMetadataStubParity fails when the real surface drifts from it.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    [OutputType([string])]
    param()

    $defined = $false
    foreach ($name in $script:ContainerMetadataStubSource.Keys) {
        if ($null -ne (Get-Command -Name $name -ErrorAction SilentlyContinue)) { continue }
        Set-Item -Path "Function:\global:$name" -Value (Get-ContainerMetadataStubDefinition -Name $name)
        $defined = $true
    }
    if ($defined) { return 'stub' }
    'real'
}

function Get-HybridConnectParameterTable {
    <#
    .SYNOPSIS
        The parameters of a command, a script block or the text of one, as name to type: the common parameters are left out.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][object]$Source)

    $table = [ordered]@{}
    if ($Source -is [string]) { $Source = [scriptblock]::Create($Source) }
    if ($Source -is [scriptblock]) {
        $block = $Source.Ast.ParamBlock
        if ($null -ne $block) {
            foreach ($parameter in $block.Parameters) { $table[$parameter.Name.VariablePath.UserPath] = $parameter.StaticType.FullName }
        }
        return $table
    }
    $common = @([System.Management.Automation.Cmdlet]::CommonParameters) + @([System.Management.Automation.Cmdlet]::OptionalCommonParameters)
    foreach ($entry in $Source.Parameters.GetEnumerator()) {
        if ($entry.Key -cin $common) { continue }
        $table[$entry.Key] = $entry.Value.ParameterType.FullName
    }
    $table
}

function Test-ContainerMetadataStubParity {
    <#
    .SYNOPSIS
        Compares the parameter names and types of the real command with those of the stub definition: { match, differences[] }.

    .DESCRIPTION
        A missing command or definition is a difference, so a real surface that disappears or drifts from the stub is never papered over.

    .PARAMETER Real
        The real command (Get-Command), or $null when it is missing.

    .PARAMETER Stub
        The stub definition: a script block, the text of one, or a command; $null when it is missing.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [AllowNull()][object]$Real,
        [AllowNull()][object]$Stub
    )

    $differences = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Real) { $differences.Add('the real command is missing') }
    if ($null -eq $Stub) { $differences.Add('the stub definition is missing') }
    if ($null -ne $Real -and $null -ne $Stub) {
        $realTable = Get-HybridConnectParameterTable -Source $Real
        $stubTable = Get-HybridConnectParameterTable -Source $Stub
        foreach ($name in $realTable.Keys) {
            if (-not $stubTable.Contains($name)) { $differences.Add("the stub has no parameter $name") }
            elseif (-not [string]::Equals($realTable[$name], $stubTable[$name], [System.StringComparison]::Ordinal)) { $differences.Add("the type of parameter $name is $($realTable[$name]) in the real command and $($stubTable[$name]) in the stub") }
        }
        foreach ($name in $stubTable.Keys) {
            if (-not $realTable.Contains($name)) { $differences.Add("the stub has the extra parameter $name") }
        }
    }
    [pscustomobject]@{ match = ($differences.Count -eq 0); differences = [string[]]$differences.ToArray() }
}

function Remove-ModuleLoadedSince {
    <#
    .SYNOPSIS
        Removes the modules of the repository that were loaded after the list of names was taken; the modules that were loaded before stay.

    .DESCRIPTION
        CI runs every file of tests/unit in one Pester process, so a file removes only what it loaded. Removing a module also removes the modules
        that only it imported, so the ones that were there before are made read-only for the time of the removal.

    .PARAMETER Before
        The names of the modules that were loaded before the file started: @(Get-Module -All | ForEach-Object Name).

    .PARAMETER Root
        The repository root; only modules whose file lies under it are considered.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Before,
        [string]$Root = $script:HybridConnectRepoRoot
    )

    $rootPath = [System.IO.Path]::GetFullPath($Root)
    $loaded = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($rootPath, [System.StringComparison]::OrdinalIgnoreCase) })
    $since = @($loaded | Where-Object { $_.Name -notin $Before } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = [System.Collections.Generic.List[object]]::new()
    foreach ($module in @($loaded | Where-Object { $_.Name -in $Before -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })) {
        $shielded.Add([pscustomobject]@{ Module = $module; Mode = $module.AccessMode })
        $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly
    }
    try { if ($since.Count -gt 0) { Remove-Module -Name $since -ErrorAction SilentlyContinue } }
    finally { foreach ($entry in $shielded) { $entry.Module.AccessMode = $entry.Mode } }
}

function Get-ExitCodeState {
    <#
    .SYNOPSIS
        The state of the global LASTEXITCODE: whether it is set and its value, for Restore-ExitCodeState.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $variable = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    [pscustomobject]@{ Set = ($null -ne $variable); Value = $(if ($null -ne $variable) { $variable.Value } else { 0 }) }
}

function Restore-ExitCodeState {
    <#
    .SYNOPSIS
        Puts the global LASTEXITCODE back as Get-ExitCodeState found it: its value, or no variable at all.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    if ($State.Set) { $global:LASTEXITCODE = $State.Value }
    else { Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue }
}
