#Requires -Version 7.4

# Shared helpers of the offline tests of the data-service restore code: the providers for Azure SQL, Cosmos DB, MySQL and PostgreSQL flexible servers, AKS backups and SQL Server on a virtual machine, their shared library and their cleanup handlers. Dot-source this file; it is not a module:
#     . (Join-Path $PSScriptRoot '..' '..' 'data-service-restore' '_common.ps1')        from a test in tests/unit/data-service-restore
# It dot-sources the shared helpers of the core-security tests (the fixture redaction and its leak check) and of the stage-framework tests (the offline guard: this code writes no guard of its own); both stay unmodified.
# It defines functions only: nothing else runs when it is loaded, and it changes no environment variable.
#
#   New-DataRestoreMock              a strict fake of az in the scope of ScanEngine.Common: the real Invoke-ScanAzRest and Invoke-ScanAzGraph run over it, every call is recorded, and a request that no route answers is a violation and throws.
#   Get-DataRestoreCallLog           the calls that the fake saw; Add-DataRestoreRoute adds routes (the later ones win).
#   Assert-OnlyTwinWrites            every call that is not a GET lies in the twin group, but the calls that are allowed by name.
#   Assert-NoSecretInResult          a result holds no key, password, SAS token, connection string or token.
#   New-DataRestoreTestContext       a StageContext made by New-StageContext (the only constructor) with the twin network given, so no call is made.
#   Get-DataRestoreTestId, Get-DataRestoreTagsBody
#                                    an ARM resource id from its parts, and the answer of the Tags API for a tag set.
#   Get-DataRestoreModuleState, Remove-DataRestoreModuleSince
#                                    a test file takes the repository modules that are loaded before it loads anything, and removes only its own in AfterAll (CI runs every file of tests/unit in one Pester process).
#   Get-DataRestoreExitCodeState, Restore-DataRestoreExitCodeState
#                                    the fake az sets $global:LASTEXITCODE as az does; a test file gives it back.
#   Skip-WhenNoRecording             skips the running test, with the reason, when a recorded answer of a live read is not there. The recorded answers are not part of this repository.

Set-StrictMode -Version Latest

. (Join-Path $PSScriptRoot '..' 'core-security' '_common.ps1')
. (Join-Path $PSScriptRoot '..' 'stage-framework' '_common.ps1')

function Skip-WhenNoRecording {
    <#
    .SYNOPSIS
        Skips the running test, with the reason, when a recorded answer of a live read is not there, and says whether it did.

    .DESCRIPTION
        The recorded answers of live reads are not part of this repository, so a test that needs one calls this first and returns when the answer is $true. The same test runs, unchanged,
        wherever the recording exists.

    .PARAMETER Path
        The file or the folder of the recorded answer.

    .PARAMETER Because
        The reason that the skipped test shows.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$Because = 'the recorded answers of the live reads are not part of this repository'
    )

    if (Test-Path -LiteralPath $Path) { return $false }
    Set-ItResult -Skipped -Because $Because
    $true
}

function Get-DataRestoreTestRepoRoot {
    <#
    .SYNOPSIS
        The root of the repository that holds tests/data-service-restore/_common.ps1.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..' '..')).Path
}

function Get-DataRestoreExitCodeState {
    <#
    .SYNOPSIS
        The exit code of the last native command in the global scope and whether it was set, for Restore-DataRestoreExitCodeState. The fake az sets it
        there, as az does, so a test file takes it in its BeforeAll and gives it back in its AfterAll.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $variable = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    [pscustomobject]@{ IsSet = ($null -ne $variable); Value = $(if ($null -ne $variable) { $variable.Value } else { $null }) }
}

function Restore-DataRestoreExitCodeState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    if ($State.IsSet) { $global:LASTEXITCODE = $State.Value }
    else { Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue }
}

function Get-DataRestoreModuleState {
    <#
    .SYNOPSIS
        The modules of this repository that are loaded now, by name and path, for Remove-DataRestoreModuleSince. A test file takes it before it loads
        anything.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string]$RepoRoot = (Get-DataRestoreTestRepoRoot))

    $root = [System.IO.Path]::GetFullPath($RepoRoot)
    $state = @{}
    foreach ($module in @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) })) {
        if (-not $state.ContainsKey($module.Name)) { $state[$module.Name] = $module.Path }
    }
    $state
}

function Remove-DataRestoreModuleSince {
    <#
    .SYNOPSIS
        Removes the modules of this repository that were loaded after Get-DataRestoreModuleState was taken, and leaves every module that was loaded
        before it as it was.

    .DESCRIPTION
        CI runs every file of tests/unit in ONE Pester process. A module that another file holds (ScanEngine.Common) has to stay: removing it
        orphans the modules that still hold the old instance, and a Mock -ModuleName on the next instance does not reach them (the failure of pull
        request 217). Remove-Module also removes, transitively, the modules that the removed module imported, so the modules of the record are made
        read-only while the others are removed (Remove-Module without -Force skips a read-only module), each gets its access mode back, and a
        module of the record that the removal took anyway is imported again, plainly, from its path.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][hashtable]$State,
        [string]$RepoRoot = (Get-DataRestoreTestRepoRoot)
    )

    $root = [System.IO.Path]::GetFullPath($RepoRoot)
    $loaded = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) })
    $since = @($loaded | Where-Object { -not $State.ContainsKey($_.Name) } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = [System.Collections.Generic.List[object]]::new()
    foreach ($module in @($loaded | Where-Object { $State.ContainsKey($_.Name) -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })) {
        $shielded.Add([pscustomobject]@{ Module = $module; Mode = $module.AccessMode })
        $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly
    }
    try { if ($since.Count -gt 0) { Remove-Module -Name $since -ErrorAction SilentlyContinue } }
    finally { foreach ($entry in $shielded) { $entry.Module.AccessMode = $entry.Mode } }
    foreach ($name in @($State.Keys)) {
        if ($null -eq (Get-Module -All -Name $name -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $State[$name] -PathType Leaf)) {
            Import-Module -Name $State[$name] -ErrorAction Stop
        }
    }
}

function Get-DataRestoreMockPhrase {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][int]$Status)

    switch ($Status) {
        400 { 'Bad Request' }
        401 { 'Unauthorized' }
        403 { 'Forbidden' }
        404 { 'Not Found' }
        405 { 'Method Not Allowed' }
        408 { 'Request Timeout' }
        409 { 'Conflict' }
        412 { 'Precondition Failed' }
        429 { 'Too Many Requests' }
        500 { 'Internal Server Error' }
        502 { 'Bad Gateway' }
        503 { 'Service Unavailable' }
        504 { 'Gateway Timeout' }
        default { '' }
    }
}

function Get-DataRestoreMockFailureText {
    <#
    .SYNOPSIS
        What az prints for a failed request: ERROR: <reason phrase>(<json with the service code, the inner codes and a message>). A status with no
        phrase is written as a number and the words Client Error, and a status of $null as Operation failed, so that the wrapper reads none.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()][object]$Status,
        [string]$Code = '',
        [string[]]$Inner = @(),
        [string]$Message = 'the service refused the request'
    )

    $detail = [ordered]@{ message = $Message }
    if ($Code.Length -gt 0) { $detail = [ordered]@{ code = $Code; message = $Message } }
    if ($Inner.Count -gt 0) { $detail['details'] = @($Inner | ForEach-Object { [ordered]@{ code = $_ } }) }
    $json = ConvertTo-Json -InputObject ([ordered]@{ error = $detail }) -Depth 6 -Compress
    if ($null -eq $Status) { return "ERROR: Operation failed($json)" }
    $phrase = Get-DataRestoreMockPhrase -Status ([int]$Status)
    if ($phrase.Length -gt 0) { return "ERROR: $phrase($json)" }
    "ERROR: $Status Client Error: x ($json)"
}

function ConvertFrom-DataRestoreJsonElement {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Text.Json.JsonElement]$Element)

    switch ($Element.ValueKind) {
        'Object' {
            $table = @{}
            foreach ($property in $Element.EnumerateObject()) { $table[$property.Name] = ConvertFrom-DataRestoreJsonElement -Element $property.Value }
            $table
        }
        'Array' {
            $items = [System.Collections.Generic.List[object]]::new()
            foreach ($item in $Element.EnumerateArray()) { $items.Add((ConvertFrom-DataRestoreJsonElement -Element $item)) }
            , $items.ToArray()
        }
        'String' { $Element.GetString() }
        'Number' {
            $small = 0
            $large = 0L
            if ($Element.TryGetInt32([ref]$small)) { $small }
            elseif ($Element.TryGetInt64([ref]$large)) { $large }
            else { $Element.GetDouble() }
        }
        'True' { $true }
        'False' { $false }
        default { $null }
    }
}

function ConvertFrom-DataRestoreJson {
    <#
    .SYNOPSIS
        JSON text as hashtables, object arrays, numbers and booleans, with every text kept as the text that it is.

    .DESCRIPTION
        ConvertFrom-Json turns a text that looks like a date into a [datetime]; the switch that stops it, -DateKind, is PowerShell 7.5 and the floor of the
        repository is 7.4. A body that a module sends carries the expiry tag (2026-11-08T01:06:59Z), and a fake that hands the test a [datetime] in its
        place shows a tag that no longer passes Test-ForgeRunTag. This reader goes through System.Text.Json and builds the shapes of -AsHashtable: an
        object is a hashtable, an array is an object array (an empty one stays empty, a one-item one stays an array), a number is an int, a long or a double.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)

    $document = [System.Text.Json.JsonDocument]::Parse($Text)
    try { , (ConvertFrom-DataRestoreJsonElement -Element $document.RootElement) }
    finally { $document.Dispose() }
}

function Read-DataRestoreMockFile {
    <#
    .SYNOPSIS
        The JSON that an @file argument of az names, as a hashtable; $null when there is no such file or it holds no object or array.
    #>
    [CmdletBinding()]
    param([AllowNull()][string]$Path)

    if ([string]::IsNullOrEmpty($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $text = [System.IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    ConvertFrom-DataRestoreJson -Text $text
}

function Invoke-DataRestoreMockRequest {
    <#
    .SYNOPSIS
        Answers one az call as the fake: reads --method, --url, --resource, --body @file and --uri-parameters @file as az does, records the call, and
        answers with the first route that matches the method, the path (and, for a Resource Graph query, its text). A call that is not an az rest, one
        that the real wrapper never builds, and one that no route matches are recorded in Violations and throw.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Argument
    )

    $method = ''
    $url = ''
    $resource = ''
    $bodyFile = $null
    $parameterFile = $null
    for ($index = 0; $index -lt $Argument.Count - 1; $index++) {
        switch -CaseSensitive ($Argument[$index]) {
            '--method' { $method = $Argument[$index + 1].ToUpperInvariant() }
            '--url' { $url = $Argument[$index + 1] }
            '--resource' { $resource = $Argument[$index + 1] }
            '--body' { $bodyFile = $Argument[$index + 1].Substring(1) }
            '--uri-parameters' { $parameterFile = $Argument[$index + 1].Substring(1) }
        }
    }
    $isRest = $Argument.Count -gt 0 -and [string]::Equals($Argument[0], 'rest', [System.StringComparison]::Ordinal)
    $path = $url
    $query = ''
    $queryAt = $url.IndexOf('?', [System.StringComparison]::Ordinal)
    if ($queryAt -ge 0) {
        $path = $url.Substring(0, $queryAt)
        $query = $url.Substring($queryAt + 1)
    }
    $versionMatch = [regex]::Match($query, '\Aapi-version=(?<version>[0-9]{4}-[0-9]{2}-[0-9]{2}(?:-preview)?)\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $apiVersion = $(if ($versionMatch.Success) { $versionMatch.Groups['version'].Value } else { '' })
    $uriParameter = Read-DataRestoreMockFile -Path $parameterFile
    if ($null -eq $uriParameter) { $uriParameter = @{} }
    $body = Read-DataRestoreMockFile -Path $bodyFile
    $graphQuery = ''
    if ($body -is [System.Collections.IDictionary] -and $body.Contains('query') -and $body['query'] -is [string]) { $graphQuery = [string]$body['query'] }
    $call = [pscustomobject]@{
        Index        = $State.Calls.Count
        Method       = $method
        Path         = $path
        Url          = $url
        ApiVersion   = $apiVersion
        Body         = $body
        GraphQuery   = $graphQuery
        UriParameter = $uriParameter
        Resource     = $resource
    }
    $State.Calls.Add($call)

    # An ARM call carries api-version in its query. The Microsoft Graph takes its version in the path (/v1.0/) and no query at all: its parameters
    # travel in --uri-parameters, so a Graph call with a query in the url is a call that the real wrapper never makes.
    $isGraph = $path.StartsWith('https://graph.microsoft.com/v1.0/', [System.StringComparison]::Ordinal)
    $badQuery = $(if ($isGraph) { $query.Length -gt 0 } else { $apiVersion.Length -eq 0 })
    if (-not $isRest -or $url.Length -eq 0 -or $path -match '[&%^|<>()"\s]' -or $badQuery) {
        $State.Violations.Add(('a call that the real wrapper never makes: {0} {1}' -f $method, $path))
        throw 'DataRestoreMock: a call that the real wrapper never makes reached az'
    }

    foreach ($route in $State.Routes) {
        if ($route.Method -cne '*' -and -not [string]::Equals($route.Method, $method, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if (-not $route.Regex.IsMatch($path)) { continue }
        if ($null -ne $route.QueryRegex -and -not $route.QueryRegex.IsMatch($graphQuery)) { continue }
        if ($null -ne $route.RequireParameter -and -not $uriParameter.ContainsKey($route.RequireParameter)) { continue }
        $route.Hits = $route.Hits + 1
        switch ($route.Kind) {
            'Fail' {
                $global:LASTEXITCODE = 1
                $fail = $route.Fail
                $inner = [string[]]@()
                if ($fail.ContainsKey('Inner') -and $null -ne $fail['Inner']) { $inner = [string[]]@($fail['Inner']) }
                $message = 'the service refused the request'
                if ($fail.ContainsKey('Message')) { $message = [string]$fail['Message'] }
                return (Get-DataRestoreMockFailureText -Status $fail['Status'] -Code ([string]$fail['Code']) -Inner $inner -Message $message)
            }
            'Json' { $global:LASTEXITCODE = 0; return [string]$route.Json }
            'Reply' {
                $global:LASTEXITCODE = 0
                $reply = & $route.Reply $call
                if ($null -eq $reply) { return }
                if ($reply -is [System.Collections.IDictionary] -and $reply.Contains('DataRestoreMockFail')) {
                    $global:LASTEXITCODE = 1
                    return (Get-DataRestoreMockFailureText -Status $reply['DataRestoreMockFail']['Status'] -Code ([string]$reply['DataRestoreMockFail']['Code']))
                }
                return (ConvertTo-Json -InputObject $reply -Depth 20 -Compress)
            }
            'Sequence' {
                $global:LASTEXITCODE = 0
                $position = [math]::Min([int]($route.Hits - 1), [int]($route.Sequence.Count - 1))
                $item = $route.Sequence[$position]
                if ($item -is [hashtable] -and $item.ContainsKey('Fail')) {
                    $global:LASTEXITCODE = 1
                    return (Get-DataRestoreMockFailureText -Status $item['Fail']['Status'] -Code ([string]$item['Fail']['Code']))
                }
                return (ConvertTo-Json -InputObject $item -Depth 20 -Compress)
            }
            default {
                $global:LASTEXITCODE = 0
                if ($null -eq $route.Body) { return }
                return (ConvertTo-Json -InputObject $route.Body -Depth 20 -Compress)
            }
        }
    }
    $State.Violations.Add(('a call that no route answers: {0} {1}' -f $method, $path))
    throw 'DataRestoreMock: a call that no route answers reached az'
}

function Get-DataRestoreMockFailure {
    <#
    .SYNOPSIS
        What a Reply script block returns to make the fake answer as az does for a failed request (exit code 1, the text of the error): a 404 for a
        resource that is not there, a 403 for a call that is not allowed.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][int]$Status, [string]$Code = '')

    @{ DataRestoreMockFail = @{ Status = $Status; Code = $Code } }
}

function New-DataRestoreMockRoute {
    <#
    .SYNOPSIS
        Checks one route (a closed set of keys, exactly one answer) and compiles its patterns.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Entry)

    $known = @('Method', 'Pattern', 'QueryPattern', 'Body', 'Json', 'Fail', 'Reply', 'Sequence', 'RequireParameter')
    foreach ($key in $Entry.Keys) {
        if ($key -isnot [string] -or $known -cnotcontains $key) { throw [System.ArgumentException]::new('A route has a key that is not one of: ' + ($known -join ', '), 'Route') }
    }
    if (-not $Entry.ContainsKey('Pattern') -or $Entry['Pattern'] -isnot [string]) { throw [System.ArgumentException]::new('A route needs a Pattern.', 'Route') }
    $kinds = @('Body', 'Json', 'Fail', 'Reply', 'Sequence' | Where-Object { $Entry.ContainsKey($_) })
    if ($kinds.Count -ne 1) { throw [System.ArgumentException]::new('A route needs exactly one of Body, Json, Fail, Reply and Sequence.', 'Route') }
    if ($Entry.ContainsKey('Fail')) {
        foreach ($key in $Entry['Fail'].Keys) {
            if (@('Status', 'Code', 'Inner', 'Message') -cnotcontains $key) { throw [System.ArgumentException]::new('Fail holds Status, Code, Inner and Message only.', 'Route') }
        }
    }
    if ($Entry.ContainsKey('Sequence') -and ($Entry['Sequence'] -isnot [System.Collections.IList] -or $Entry['Sequence'].Count -eq 0)) {
        throw [System.ArgumentException]::new('A Sequence is a list with at least one answer.', 'Route')
    }
    $method = $(if ($Entry.ContainsKey('Method')) { [string]$Entry['Method'] } else { '*' })
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $queryRegex = $null
    if ($Entry.ContainsKey('QueryPattern')) { $queryRegex = [regex]::new([string]$Entry['QueryPattern'], $options) }
    [pscustomobject]@{
        Method           = $method
        Regex            = [regex]::new([string]$Entry['Pattern'], $options)
        QueryRegex       = $queryRegex
        Kind             = $kinds[0]
        Body             = $(if ($Entry.ContainsKey('Body')) { $Entry['Body'] } else { $null })
        Json             = $(if ($Entry.ContainsKey('Json')) { [string]$Entry['Json'] } else { $null })
        Fail             = $(if ($Entry.ContainsKey('Fail')) { $Entry['Fail'] } else { $null })
        Reply            = $(if ($Entry.ContainsKey('Reply')) { $Entry['Reply'] } else { $null })
        Sequence         = $(if ($Entry.ContainsKey('Sequence')) { @($Entry['Sequence']) } else { $null })
        RequireParameter = $(if ($Entry.ContainsKey('RequireParameter')) { [string]$Entry['RequireParameter'] } else { $null })
        Hits             = 0
    }
}

function ConvertFrom-DataRestoreFixtureFile {
    <#
    .SYNOPSIS
        The routes of a fixture file: { "routes": [ { "method", "pattern", "queryPattern", "requireParameter", and one of "body", "file" (a JSON file
        next to the fixture file) or "fail" { "status", "code" } } ] }, in the order of the file.
    #>
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param([Parameter(Mandatory)][string]$Path)

    $text = [System.IO.File]::ReadAllText($Path)
    $document = ConvertFrom-DataRestoreJson -Text $text
    if ($document -isnot [System.Collections.IDictionary] -or -not $document.Contains('routes') -or $document['routes'] -isnot [System.Collections.IList]) {
        throw [System.ArgumentException]::new('A fixture file holds an object with a routes list.', 'Path')
    }
    $folder = Split-Path -Parent ([System.IO.Path]::GetFullPath($Path))
    $routes = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($entry in $document['routes']) {
        $route = @{ Pattern = [string]$entry['pattern'] }
        if ($entry.Contains('method')) { $route['Method'] = [string]$entry['method'] }
        if ($entry.Contains('queryPattern')) { $route['QueryPattern'] = [string]$entry['queryPattern'] }
        if ($entry.Contains('requireParameter')) { $route['RequireParameter'] = [string]$entry['requireParameter'] }
        if ($entry.Contains('fail')) { $route['Fail'] = @{ Status = $entry['fail']['status']; Code = [string]$entry['fail']['code'] } }
        elseif ($entry.Contains('file')) {
            $name = [string]$entry['file']
            if ($name -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,79}\z' -or $name.Contains('..')) { throw [System.ArgumentException]::new('A fixture file name has no separator and no dot segment.', 'Path') }
            $route['Json'] = [System.IO.File]::ReadAllText((Join-Path $folder $name))
        }
        elseif ($entry.Contains('body')) { $route['Body'] = $entry['body'] }
        else { throw [System.ArgumentException]::new('A route of a fixture file needs body, file or fail.', 'Path') }
        $routes.Add($route)
    }
    $routes.ToArray()
}

function New-DataRestoreMock {
    <#
    .SYNOPSIS
        A strict fake of az for the tests of this group: routes keyed by method and path pattern, every call recorded, and a request that no route
        answers is a violation and throws.

    .DESCRIPTION
        Invoke-ScanAzRest and Invoke-ScanAzGraph are not replaced: the native az is shadowed with Pester's Mock in the scope of the module that
        calls it (ScanEngine.Common, imported first and without -Force), so the real wrapper, the real Resource Graph
        wrapper and the real functions of the stage-module framework that import the wrapper inside their own body (Test-RunTagProvenance, Invoke-CleanupDelete) all run over
        the fake and are seen by it. The Mock has no parameter filter: it is the one default Mock, and what no route answers throws, as the Pester 6
        rule asks of a filtered one. Call it from a test, BeforeEach or BeforeAll, with Pester loaded.

        A route is a hashtable: Method (an HTTP verb, or * for any: the default), Pattern (a regex that is matched, ignoring case, against the path
        of the url without its query), QueryPattern (a regex against the text of a Resource Graph query), RequireParameter (the route applies only
        when that query parameter was sent) and exactly one answer: Body (an object that becomes JSON), Json (JSON text), Fail (@{ Status; Code;
        Inner; Message }: az's error text and exit code 1), Reply (a script block that gets the call and returns the object to answer with) and
        Sequence (a list of bodies: the first match answers the first, the next the next, the last one every match after; an item that is
        @{ Fail = @{ Status; Code } } fails). A Reply that returns Get-DataRestoreMockFailure fails too. The first route that matches answers, so a
        later call of Add-DataRestoreRoute wins over an earlier one.

    .PARAMETER Route
        The routes to start with.

    .PARAMETER FixturePath
        A fixture file whose routes come after those of -Route (see ConvertFrom-DataRestoreFixtureFile).

    .PARAMETER ModuleName
        The module in whose scope az is called.

    .OUTPUTS
        The state: Calls, Violations and Routes.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [hashtable[]]$Route = @(),
        [string]$FixturePath,
        [string]$ModuleName = 'ScanEngine.Common'
    )

    $state = [pscustomobject]@{
        Calls      = [System.Collections.Generic.List[object]]::new()
        Violations = [System.Collections.Generic.List[string]]::new()
        Routes     = [System.Collections.Generic.List[object]]::new()
        Handle     = (Get-Command -Name Invoke-DataRestoreMockRequest -CommandType Function).ScriptBlock
    }
    $entries = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($entry in $Route) { $entries.Add($entry) }
    if (-not [string]::IsNullOrEmpty($FixturePath)) { foreach ($entry in @(ConvertFrom-DataRestoreFixtureFile -Path $FixturePath)) { $entries.Add($entry) } }
    foreach ($entry in $entries) { $state.Routes.Add((New-DataRestoreMockRoute -Entry $entry)) }
    $handle = $state.Handle
    $fake = $state
    Mock az -ModuleName $ModuleName -MockWith ({ & $handle $fake @($args | ForEach-Object { "$_" }) }.GetNewClosure())
    $state
}

function Add-DataRestoreRoute {
    <#
    .SYNOPSIS
        Adds routes to a fake az; they come before the routes that exist, so the last call wins.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Mock,
        [Parameter(Mandatory)][hashtable[]]$Route
    )

    $fresh = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Route) { $fresh.Add((New-DataRestoreMockRoute -Entry $entry)) }
    $Mock.Routes.InsertRange(0, $fresh)
}

function Get-DataRestoreCallLog {
    <#
    .SYNOPSIS
        The calls that the fake saw, in order, optionally of one method and of a path that contains a text (compared without regard to letter case).

    .DESCRIPTION
        The calls come out one by one: wrap the call in @() to count them, and never rely on a one-item list staying a list.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Mock,
        [string]$Method,
        [string]$PathLike
    )

    foreach ($call in $Mock.Calls.ToArray()) {
        if (-not [string]::IsNullOrEmpty($Method) -and -not [string]::Equals($call.Method, $Method, [System.StringComparison]::Ordinal)) { continue }
        if (-not [string]::IsNullOrEmpty($PathLike) -and $call.Path.IndexOf($PathLike, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $call
    }
}

function Assert-OnlyTwinWrites {
    <#
    .SYNOPSIS
        Fails when a call that is not a GET lies outside the twin group, except a call that is allowed by name.

    .DESCRIPTION
        A write is every call whose method is not GET. It has to target a path below /subscriptions/<twin subscription>/resourceGroups/<twin
        group>/ (the subscription and the group compared without regard to letter case, as Azure compares them, and a group that only starts like
        the twin group is another group). The Resource Graph query is a POST that only reads and is allowed by name; -AllowedCall adds more: each is
        @{ Name; Method; PathPattern }, for the one call that a vault-based provider is allowed to send (the restore trigger). The message names
        the method and the path with the subscription replaced, never a body.

    .PARAMETER Mock
        What New-DataRestoreMock returned.

    .PARAMETER Context
        The context of the run: Twin.SubscriptionId and Twin.ResourceGroup.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name says what the helper asserts: every write lies in the twin group.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Mock,
        [Parameter(Mandatory)][pscustomobject]$Context,
        [hashtable[]]$AllowedCall = @()
    )

    $allowed = @(@(@{ Name = 'resource-graph-query'; Method = 'POST'; PathPattern = '/providers/Microsoft\.ResourceGraph/resources\z' }) + @($AllowedCall))
    $prefix = '/subscriptions/{0}/resourceGroups/{1}/' -f $Context.Twin.SubscriptionId, $Context.Twin.ResourceGroup
    foreach ($call in $Mock.Calls.ToArray()) {
        if ([string]::Equals($call.Method, 'GET', [System.StringComparison]::Ordinal)) { continue }
        $path = [string]$call.Path
        $slash = $path.IndexOf('/subscriptions/', [System.StringComparison]::OrdinalIgnoreCase)
        $local = $(if ($slash -ge 0) { $path.Substring($slash) } else { $path })
        $isAllowed = $false
        foreach ($rule in $allowed) {
            if ([string]::Equals($call.Method, [string]$rule.Method, [System.StringComparison]::Ordinal) -and [regex]::IsMatch($local, [string]$rule.PathPattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { $isAllowed = $true }
        }
        if ($isAllowed) { continue }
        if ($local.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $shown = [regex]::Replace($local, '(?i)^/subscriptions/[^/]+', '/subscriptions/{subscription}')
        throw "A $($call.Method) call lies outside the twin group: $shown"
    }
}

function Get-DataRestoreSecretValueRule {
    [CmdletBinding()]
    [OutputType([pscustomobject[]])]
    param()

    @(
        [pscustomobject]@{ Name = 'a JWT'; Pattern = 'eyJ[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]{5,}\.[A-Za-z0-9_-]*' }
        [pscustomobject]@{ Name = 'a bearer token'; Pattern = '(?i)\bBearer\s+[A-Za-z0-9._~+/=-]{8,}' }
        [pscustomobject]@{ Name = 'a SAS signature'; Pattern = '(?i)(?:^|[?&;\s])sig=[^&\s;]{6,}' }
        [pscustomobject]@{ Name = 'a SAS token'; Pattern = '(?i)(?:^|[?&])sv=[0-9]{4}-[0-9]{2}-[0-9]{2}' }
        [pscustomobject]@{ Name = 'a connection string key'; Pattern = '(?i)\b(?:AccountKey|SharedAccessKey|SharedAccessSignature|AccountEndpoint|DefaultEndpointsProtocol)\s*=' }
        [pscustomobject]@{ Name = 'a password in a connection string'; Pattern = '(?i)(?:^|;)\s*(?:password|pwd)\s*=\s*[^;\s]+' }
        [pscustomobject]@{ Name = 'a database URI with credentials'; Pattern = '(?i)\b[a-z][a-z0-9+.-]*://[^/\s:@]+:[^/\s@]+@' }
        [pscustomobject]@{ Name = 'a PEM block'; Pattern = '-----BEGIN [A-Z0-9 ]+-----' }
        [pscustomobject]@{ Name = 'a base64 key of 64 bytes'; Pattern = '[A-Za-z0-9+/]{86}==' }
    )
}

function Test-DataRestoreSecretName {
    <#
    .SYNOPSIS
        Whether a member name says that it holds a secret: its words (camel case, digits and separators split a name) include password, passwd, pwd,
        secret, credential, token, sas or connectionstring, or the word key stands alone or follows account, access, primary, secondary, master,
        api, shared, connection, private or encryption.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Name)

    $spaced = [regex]::Replace($Name, '(?<=[a-z0-9])(?=[A-Z])', ' ', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
    $words = @($spaced -split '[^A-Za-z0-9]+' | Where-Object { $_.Length -gt 0 } | ForEach-Object { $_.ToLowerInvariant() })
    foreach ($word in $words) {
        if ($word -cin @('password', 'passwd', 'pwd', 'secret', 'secrets', 'credential', 'credentials', 'token', 'sas', 'connectionstring', 'privatekey')) { return $true }
    }
    for ($index = 0; $index -lt $words.Count; $index++) {
        if ($words[$index] -cne 'key') { continue }
        if ($words.Count -eq 1) { return $true }
        if ($index -gt 0 -and $words[$index - 1] -cin @('account', 'access', 'primary', 'secondary', 'master', 'api', 'shared', 'connection', 'private', 'encryption')) { return $true }
    }
    ($words -join '') -cmatch '(?:accountkey|accesskey|primarykey|secondarykey|masterkey|sharedaccesskey|connectionstring|privatekey)'
}

function Test-DataRestoreSecretNode {
    [CmdletBinding()]
    param([AllowNull()][object]$Node, [Parameter(Mandatory)][string]$Path, [int]$Depth)

    if ($null -eq $Node -or $Depth -gt 20) { return }
    if ($Node -is [string]) {
        foreach ($rule in @(Get-DataRestoreSecretValueRule)) {
            if ([regex]::IsMatch($Node, $rule.Pattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { throw "$Path holds a value shaped like $($rule.Name)." }
        }
        return
    }
    if ($Node -is [System.ValueType]) { return }
    if ($Node -is [System.Collections.IDictionary]) {
        foreach ($key in @($Node.Keys)) {
            if (Test-DataRestoreSecretName -Name ([string]$key)) { throw "$Path has a member that is named like a secret: $key" }
            Test-DataRestoreSecretNode -Node $Node[$key] -Path ('{0}.{1}' -f $Path, $key) -Depth ($Depth + 1)
        }
        return
    }
    if ($Node -is [System.Collections.IEnumerable]) {
        $index = 0
        foreach ($item in $Node) { Test-DataRestoreSecretNode -Node $item -Path ('{0}[{1}]' -f $Path, $index) -Depth ($Depth + 1); $index++ }
        return
    }
    foreach ($property in @($Node.PSObject.Properties)) {
        if (Test-DataRestoreSecretName -Name $property.Name) { throw "$Path has a member that is named like a secret: $($property.Name)" }
        Test-DataRestoreSecretNode -Node $property.Value -Path ('{0}.{1}' -f $Path, $property.Name) -Depth ($Depth + 1)
    }
}

function Assert-NoSecretInResult {
    <#
    .SYNOPSIS
        Fails when a result holds a key, a password, a SAS token, a connection string or a token, in a member name or in a value, at any depth.

    .DESCRIPTION
        The result is walked, not searched as text, so the message names the path of the member (for example restoredRefs[0].password) and the class
        that matched, and never the value. A member name is judged by whole words (camel case and separators split it): password, secret, token,
        credential, sas and connection string are refused, and so is key when it stands alone or follows account, access, primary, secondary,
        master, api, shared, connection, private or encryption, while keyVaultId and monkey are not (a word that only contains key is no key). A
        value is refused when it is shaped like a bearer token, a JWT, a SAS signature or token, a connection string (an AccountKey, a
        SharedAccessKey, a password inside a connection string, an AccountEndpoint, a database URI with credentials), a PEM block or a base64 key
        of 64 bytes. The result is not changed.

    .PARAMETER Result
        Any object, dictionary or list.

    .PARAMETER Path
        The prefix of the reported path.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Result,
        [string]$Path = 'result'
    )

    Test-DataRestoreSecretNode -Node $Result -Path $Path -Depth 0
}

function New-DataRestoreTestContext {
    <#
    .SYNOPSIS
        A StageContext for the restore stage, made by New-StageContext (its only constructor), with the twin network given so that no call is made.

    .DESCRIPTION
        StageOrchestrator.psm1 must be imported by the caller. The subscription is the all-zero placeholder, the twin group is rg-forge-vtwin-<run>,
        the source CELL group rg-forge-cell-src, the manifest names the production group in spec.source.production and the options in
        spec.restore.options, and Stage1Result carries the twin network id, which New-StageContext takes without reading Azure. The deadline is one
        hour away, in UTC.

    .PARAMETER Option
        The options of spec.restore (a hashtable): sourceResourceId, targetManagedInstanceId, delegatedSubnetId and so on.

    .PARAMETER VnetId
        The id of the twin network; the one virtual network of the twin group by default.

    .PARAMETER DeadlineUtc
        The deadline of the context, in UTC; one hour from now by default. A test that needs a deadline that has passed gives a time in the past.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [ValidatePattern('^[a-z0-9][a-z0-9-]{0,39}\z', Options = 'None')][string]$RunId = 'dr-20261107-0a1b2c3d',
        [string]$SubscriptionId = '00000000-0000-0000-0000-000000000000',
        [string]$Region = 'westus',
        [string]$SourceCellRg = 'rg-forge-cell-src',
        [string]$ProductionGroup = 'rg-prod-app',
        [hashtable]$Option = @{},
        [string]$VnetId,
        [Parameter(Mandatory)][string]$ArtifactsDir,
        [int]$TtlMinutes = 480,
        [datetime]$DeadlineUtc
    )

    if ($null -eq (Get-Command -Name New-StageContext -ErrorAction SilentlyContinue)) {
        throw [System.InvalidOperationException]::new('Import StageOrchestrator.psm1 before New-DataRestoreTestContext: New-StageContext is the only constructor of a context.')
    }
    $twinRg = 'rg-forge-vtwin-' + $RunId
    if (-not $PSBoundParameters.ContainsKey('VnetId')) {
        $VnetId = '/subscriptions/{0}/resourceGroups/{1}/providers/Microsoft.Network/virtualNetworks/vnet-forge-twin' -f $SubscriptionId, $twinRg
    }
    if (-not $PSBoundParameters.ContainsKey('DeadlineUtc')) { $DeadlineUtc = [datetime]::UtcNow.AddHours(1) }
    $manifest = [pscustomobject]@{
        spec = [pscustomobject]@{
            source  = [pscustomobject]@{ production = $ProductionGroup; backupProvider = 'azure-backup' }
            restore = [pscustomobject]@{ provider = 'azure-sql-restore'; options = [pscustomobject]$Option }
        }
    }
    $stage1 = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $VnetId } } }
    New-StageContext -Stage restore -RunId $RunId -SubscriptionId $SubscriptionId -Region $Region -SourceCellRg $SourceCellRg -TwinRg $twinRg -CellType validation-twin `
        -ArtifactsDir $ArtifactsDir -Manifest $manifest -Stage1Result $stage1 -DeadlineUtc $DeadlineUtc -Extension @{ TtlMinutes = $TtlMinutes }
}

function Get-DataRestoreTestId {
    <#
    .SYNOPSIS
        An ARM resource id from its parts: /subscriptions/<s>/resourceGroups/<g>/providers/<Type>/<Name> and, for a child, /<type>/<name> pairs.

    .PARAMETER Type
        The namespace and the first type, for example Microsoft.Sql/servers.

    .PARAMETER Child
        The pairs below the resource, flat: @('databases', 'db1', 'backupLongTermRetentionPolicies', 'default').
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [string]$Subscription = '00000000-0000-0000-0000-000000000000',
        [Parameter(Mandatory)][string]$Group,
        [Parameter(Mandatory)][string]$Type,
        [Parameter(Mandatory)][string]$Name,
        [string[]]$Child = @()
    )

    $id = '/subscriptions/{0}/resourceGroups/{1}/providers/{2}/{3}' -f $Subscription, $Group, $Type, $Name
    if ($Child.Count -gt 0) { $id += '/' + ($Child -join '/') }
    $id
}

function Get-DataRestoreTagsBody {
    <#
    .SYNOPSIS
        The answer of the Tags API (GET <id>/providers/Microsoft.Resources/tags/default) for a tag set; $null gives an answer with no tags member.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([AllowNull()][hashtable]$Tag)

    $properties = @{}
    if ($null -ne $Tag) { $properties['tags'] = $Tag }
    @{ id = '/x/providers/Microsoft.Resources/tags/default'; name = 'default'; type = 'Microsoft.Resources/tags'; properties = $properties }
}
