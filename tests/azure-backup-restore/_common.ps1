#Requires -Version 7.4

# Shared helpers of the offline tests of the Azure Backup restore code. Dot-source this file; it is not a module:
#     . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')        from a test in tests/unit/azure-backup-restore
# It dot-sources the shared helpers of the core-security tests and of the stage-framework tests first (the offline guard is the one of the stage-framework tests, reused and never a
# second one), defines functions only and changes no environment variable: nothing else runs when it is loaded.
#
#   Get-RestoreTestRepoRoot      the root of the repository that holds this file.
#   Get-TestExitCodeState        the exit code of the last native command in the global scope, for Restore-TestExitCodeState.
#   Restore-TestExitCodeState    puts it back (every answer of the fake az sets it, as az does).
#   Remove-TestModuleSince       removes only the modules a test file loaded itself.
#   New-RestoreTestContext       a restore-stage context made by New-StageContext, with a twin network that needs no read.
#   New-AzRestState              the state of the fake az: routes, the calls it received, the calls it refused.
#   Set-AzRestRoutes             adds routes (a method and a path pattern mapped to a body, JSON text, a failure, a reply or a sequence) and, the first time, shadows az in the
#                                scope of ScanEngine.Common, where the real Invoke-ScanAzRest calls it.
#   Disable-LiveAzureCalls       an extra on top of the offline guard: az, Invoke-RestMethod and Invoke-WebRequest throw, in the scope of the caller and of the modules that are named.
#   Skip-WhenNoRecording         skips the running test, with the reason, when a recorded answer of a live read is not there. The recorded answers are not part of this repository.
#   Import-AzureBackupFixture    reads one recorded answer, tests/azure-backup-restore/fixtures/api/<Module>/<Name>.json, as an object or as text (after Skip-WhenNoRecording).
#   Get-SpikeOutcome             reads the recorded manifest of the live reads, tests/azure-backup-restore/fixtures/api/outcome.json (after Skip-WhenNoRecording).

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

function Import-AzureBackupFixture {
    <#
    .SYNOPSIS
        Reads one recorded answer of a live read, tests/azure-backup-restore/fixtures/api/<Module>/<Name>.json, as an object or, with -AsText, as the text of the file.

    .DESCRIPTION
        Module is a folder of the recorded answers and Name a file without .json: both are checked, so that neither can hold a separator or a drive. The file is read as it is; it throws when
        the file is not there, which a test avoids by calling Skip-WhenNoRecording first.
    #>
    [CmdletBinding()]
    [OutputType([object])]
    param(
        [Parameter(Mandatory)][ValidatePattern('\A[a-z][a-z0-9-]{0,39}\z', Options = 'None')][string]$Module,
        [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z0-9][A-Za-z0-9._-]{0,79}\z', Options = 'None')][string]$Name,
        [switch]$AsText
    )

    $path = Join-Path (Get-RestoreTestRepoRoot) 'tests' 'azure-backup-restore' 'fixtures' 'api' $Module "$Name.json"
    $text = [System.IO.File]::ReadAllText($path)
    if ($AsText) { return $text }
    ConvertFrom-Json -InputObject $text
}

function Get-SpikeOutcome {
    <#
    .SYNOPSIS
        Reads the recorded manifest of the live reads, tests/azure-backup-restore/fixtures/api/outcome.json, as an object.

    .DESCRIPTION
        It throws when the file is not there, which a test avoids by calling Skip-WhenNoRecording first.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $path = Join-Path (Get-RestoreTestRepoRoot) 'tests' 'azure-backup-restore' 'fixtures' 'api' 'outcome.json'
    ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path))
}

function Get-RestoreTestRepoRoot {
    <#
    .SYNOPSIS
        The root of the repository that holds tests/azure-backup-restore/_common.ps1.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()

    (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..' '..')).Path
}

function Get-TestExitCodeState {
    <#
    .SYNOPSIS
        The exit code of the last native command in the global scope and whether it was set, for Restore-TestExitCodeState. The answers of the
        fake az set it there, as az does, so a test file that uses the fake takes it in its BeforeAll and gives it back in its AfterAll.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $variable = Get-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue
    [pscustomobject]@{ IsSet = ($null -ne $variable); Value = $(if ($null -ne $variable) { $variable.Value } else { $null }) }
}

function Restore-TestExitCodeState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$State)

    if ($State.IsSet) { $global:LASTEXITCODE = $State.Value }
    else { Remove-Variable -Name LASTEXITCODE -Scope Global -ErrorAction SilentlyContinue }
}

function Remove-TestModuleSince {
    <#
    .SYNOPSIS
        Removes the modules of this repository that were loaded after a record of module names was taken, and leaves every module that was loaded
        before it as it was.

    .DESCRIPTION
        A test file records the names of Get-Module -All before it loads anything and calls this in AfterAll. A module that another file, or a
        module of another file, holds (ScanEngine.Common) has to stay: removing it orphans the modules that still hold the old instance, and a Mock
        on the next instance does not reach them (the failure of pull request 217). Remove-Module also removes, transitively, the modules that the
        removed module imported, unless they were imported at the top level, so a lib that was loaded before and that only a module imported
        (ScanJson; ScanEngine.Common after a file that imported ScanQuery) would go with a module of this file. The modules of the record are
        therefore made read-only while the others are removed (Remove-Module without -Force skips a read-only module) and each gets its access
        mode back. A module that is loaded only inside a module of the record cannot be found by name and stays.

    .PARAMETER Before
        The names of the modules that were loaded before the file loaded anything: @(Get-Module -All | ForEach-Object { $_.Name }).

    .PARAMETER RepoRoot
        The root of the repository: only modules whose file is below it are looked at, never a module of PowerShell or of Pester.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Before,
        [Parameter(Mandatory)][string]$RepoRoot
    )

    $root = [System.IO.Path]::GetFullPath($RepoRoot)
    $loaded = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) })
    $since = @($loaded | Where-Object { $_.Name -notin $Before } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = [System.Collections.Generic.List[object]]::new()
    foreach ($module in @($loaded | Where-Object { $_.Name -in $Before -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })) {
        $shielded.Add([pscustomobject]@{ Module = $module; Mode = $module.AccessMode })
        $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly
    }
    try { if ($since.Count -gt 0) { Remove-Module -Name $since -ErrorAction SilentlyContinue } }
    finally { foreach ($entry in $shielded) { $entry.Module.AccessMode = $entry.Mode } }
}

function New-RestoreTestContext {
    <#
    .SYNOPSIS
        A restore-stage context made by New-StageContext, the one constructor of the pipeline: never an object literal.

    .DESCRIPTION
        The defaults are synthetic: a run id of the shape of Get-ForgeRunTag, two subscription-free group names and an all-ones subscription id.
        The Stage1Result names a network inside the twin group, so that Resolve-TwinContext reads nothing. StageOrchestrator.psm1 is imported
        plainly (no -Force), by the path of this repository.

    .PARAMETER RunId
        ^[a-z0-9][a-z0-9-]{0,39}\z.

    .PARAMETER SubscriptionId
        A GUID; the context stores it in lower case.

    .PARAMETER TtlMinutes
        The TtlMinutes of the context extension.

    .PARAMETER Restore
        A closed Restore object for New-StageContext; the empty one when it is not given.

    .PARAMETER ArtifactsDir
        A path that is never created: New-StageContext only stores it.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$RunId = 'dr-20261105-0a1b2c3d',
        [string]$SubscriptionId = '00000000-0000-0000-0000-000000000003',
        [string]$Region = 'westus',
        [string]$SourceCellRg = 'rg-forge-cell-src',
        [string]$TwinRg = 'rg-forge-dt-test',
        [int]$TtlMinutes = 480,
        [pscustomobject]$Restore = $null,
        [string]$ArtifactsDir = (Join-Path ([System.IO.Path]::GetTempPath()) 'forge-restore-test-artifacts')
    )

    Import-Module -Name (Join-Path (Get-RestoreTestRepoRoot) 'src' 'scripts' 'dr-pipeline' 'lib' 'StageOrchestrator.psm1') -ErrorAction Stop
    $network = "/subscriptions/$SubscriptionId/resourceGroups/$TwinRg/providers/Microsoft.Network/virtualNetworks/vnet-twin"
    $stageOne = [pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $network } } }
    $argument = @{
        Stage          = 'restore'
        RunId          = $RunId
        SubscriptionId = $SubscriptionId
        Region         = $Region
        SourceCellRg   = $SourceCellRg
        TwinRg         = $TwinRg
        CellType       = 'validation-twin'
        ArtifactsDir   = $ArtifactsDir
        Stage1Result   = $stageOne
        Extension      = @{ TtlMinutes = $TtlMinutes }
    }
    if ($null -ne $Restore) { $argument['Restore'] = $Restore }
    New-StageContext @argument
}

function Get-AzRestPhrase {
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
        410 { 'Gone' }
        412 { 'Precondition Failed' }
        422 { 'Unprocessable Entity' }
        429 { 'Too Many Requests' }
        500 { 'Internal Server Error' }
        502 { 'Bad Gateway' }
        503 { 'Service Unavailable' }
        504 { 'Gateway Timeout' }
        default { '' }
    }
}

function Get-AzRestFailureText {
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
    $phrase = Get-AzRestPhrase -Status ([int]$Status)
    if ($phrase.Length -gt 0) { return "ERROR: $phrase($json)" }
    "ERROR: $Status Client Error: x ($json)"
}

function ConvertTo-AzRestJson {
    [CmdletBinding()]
    [OutputType([string])]
    param([AllowNull()][object]$Value)

    ConvertTo-Json -InputObject $Value -Depth 20 -Compress
}

function Read-AzRestArgumentFile {
    <#
    .SYNOPSIS
        The JSON that an @file argument of az names, as a hashtable; $null when there is no such file or it holds no object or array.
    #>
    [CmdletBinding()]
    param([AllowNull()][string]$Path)

    if ([string]::IsNullOrEmpty($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $text = [System.IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    ConvertFrom-Json -InputObject $text -AsHashtable
}

function Invoke-AzRestRequest {
    <#
    .SYNOPSIS
        Answers one az call as the fake: reads --method, --url, --body @file and --uri-parameters @file as az does, records the call, and answers with
        the first route that matches the method, the path and the parameters. A call that is not an az rest, one with a url that the real wrapper never
        builds, and one that no route matches are recorded in Violations and fail.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Argument
    )

    $method = ''
    $url = ''
    $bodyFile = $null
    $parameterFile = $null
    for ($index = 0; $index -lt $Argument.Count - 1; $index++) {
        switch -CaseSensitive ($Argument[$index]) {
            '--method' { $method = $Argument[$index + 1].ToUpperInvariant() }
            '--url' { $url = $Argument[$index + 1] }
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
    $uriParameter = Read-AzRestArgumentFile -Path $parameterFile
    if ($null -eq $uriParameter) { $uriParameter = @{} }
    $call = [pscustomobject]@{
        Index        = $State.Calls.Count
        Method       = $method
        Path         = $path
        Url          = $url
        ApiVersion   = $apiVersion
        Body         = (Read-AzRestArgumentFile -Path $bodyFile)
        UriParameter = $uriParameter
    }
    $State.Calls.Add($call)

    if (-not $isRest -or $url.Length -eq 0 -or $path -match '[&%^|<>()"\s]' -or $apiVersion.Length -eq 0) {
        $State.Violations.Add(('a call that the real wrapper never makes: {0} {1}' -f $method, $path))
        $global:LASTEXITCODE = 1
        return (Get-AzRestFailureText -Status 400 -Code 'InvalidRequest')
    }

    foreach ($route in $State.Routes) {
        if ($route.Method -cne '*' -and -not [string]::Equals($route.Method, $method, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if (-not $route.Regex.IsMatch($path)) { continue }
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
                return (Get-AzRestFailureText -Status $fail['Status'] -Code ([string]$fail['Code']) -Inner $inner -Message $message)
            }
            'Json' { $global:LASTEXITCODE = 0; return [string]$route.Json }
            'Reply' {
                $global:LASTEXITCODE = 0
                $reply = & $route.Reply $call
                if ($null -eq $reply) { return }
                return (ConvertTo-AzRestJson -Value $reply)
            }
            'Sequence' {
                $global:LASTEXITCODE = 0
                $position = [math]::Min($route.Hits - 1, $route.Sequence.Count - 1)
                return (ConvertTo-AzRestJson -Value $route.Sequence[$position])
            }
            default {
                $global:LASTEXITCODE = 0
                if ($null -eq $route.Body) { return }
                return (ConvertTo-AzRestJson -Value $route.Body)
            }
        }
    }
    $State.Violations.Add(('a call that no route answers: {0} {1}' -f $method, $path))
    $global:LASTEXITCODE = 1
    Get-AzRestFailureText -Status 404 -Code 'ResourceNotFound'
}

function New-AzRestState {
    <#
    .SYNOPSIS
        An empty fake az: the routes (first match wins), the calls it received (Method, Path, Url, ApiVersion, Body, UriParameter), the violations and
        the request handler. Hand it to Set-AzRestRoutes.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    [pscustomobject]@{
        Calls      = [System.Collections.Generic.List[object]]::new()
        Violations = [System.Collections.Generic.List[string]]::new()
        Routes     = [System.Collections.Generic.List[object]]::new()
        Installed  = $false
        Handle     = (Get-Command -Name Invoke-AzRestRequest -CommandType Function).ScriptBlock
    }
}

function New-AzRestRoute {
    <#
    .SYNOPSIS
        Checks one route table (a closed set of keys, exactly one answer) and compiles its pattern.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][hashtable]$Entry)

    $known = @('Method', 'Pattern', 'Body', 'Json', 'Fail', 'Reply', 'Sequence', 'RequireParameter')
    foreach ($key in $Entry.Keys) {
        if ($key -isnot [string] -or $known -cnotcontains $key) { throw [System.ArgumentException]::new('A route has a key that is not one of: ' + ($known -join ', '), 'Route') }
    }
    if (-not $Entry.ContainsKey('Pattern') -or $Entry['Pattern'] -isnot [string]) { throw [System.ArgumentException]::new('A route needs a Pattern.', 'Route') }
    $kinds = @('Body', 'Json', 'Fail', 'Reply', 'Sequence' | Where-Object { $Entry.ContainsKey($_) })
    if ($kinds.Count -ne 1) { throw [System.ArgumentException]::new('A route needs exactly one of Body, Json, Fail, Reply and Sequence.', 'Route') }
    $method = $(if ($Entry.ContainsKey('Method')) { [string]$Entry['Method'] } else { '*' })
    if ($Entry.ContainsKey('Fail')) {
        foreach ($key in $Entry['Fail'].Keys) {
            if (@('Status', 'Code', 'Inner', 'Message') -cnotcontains $key) { throw [System.ArgumentException]::new('Fail holds Status, Code, Inner and Message only.', 'Route') }
        }
    }
    if ($Entry.ContainsKey('Sequence') -and ($Entry['Sequence'] -isnot [System.Collections.IList] -or $Entry['Sequence'].Count -eq 0)) {
        throw [System.ArgumentException]::new('A Sequence is a list with at least one answer.', 'Route')
    }
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $body = $null
    $json = $null
    $fail = $null
    $reply = $null
    $sequence = $null
    $requireParameter = $null
    if ($Entry.ContainsKey('Body')) { $body = $Entry['Body'] }
    if ($Entry.ContainsKey('Json')) { $json = [string]$Entry['Json'] }
    if ($Entry.ContainsKey('Fail')) { $fail = $Entry['Fail'] }
    if ($Entry.ContainsKey('Reply')) { $reply = $Entry['Reply'] }
    if ($Entry.ContainsKey('Sequence')) { $sequence = @($Entry['Sequence']) }
    if ($Entry.ContainsKey('RequireParameter')) { $requireParameter = [string]$Entry['RequireParameter'] }
    [pscustomobject]@{
        Method           = $method
        Regex            = [regex]::new([string]$Entry['Pattern'], $options)
        Kind             = $kinds[0]
        Body             = $body
        Json             = $json
        Fail             = $fail
        Reply            = $reply
        Sequence         = $sequence
        RequireParameter = $requireParameter
        Hits             = 0
    }
}

function Set-AzRestRoutes {
    <#
    .SYNOPSIS
        Adds routes to a fake az and, the first time, shadows az in the scope of ScanEngine.Common with it.

    .DESCRIPTION
        The real Invoke-ScanAzRest runs over the fake (a mock of the native command, and not of Invoke-ScanAzRest, keeps the wrapper's own
        refusals, argument files and error reading in the test). ScanEngine.Common must already be imported, without -Force.
        A route is a hashtable: Method (an HTTP verb, or * for any, the default), Pattern (a regex that is matched, ignoring case, against the path of
        the url without its query), exactly one answer, and optionally RequireParameter (the route applies only when that query parameter was sent).
        The answers: Body (an object that becomes JSON, $null for an empty answer), Json (JSON text), Fail (@{ Status; Code; Inner; Message }: az's
        error text and exit code 1), Reply (a script block that gets the call and returns the object to answer with) and Sequence (a list of bodies:
        the first match answers the first, the second the second, and the last one answers every match after). The routes of one call come first, in
        their order, and a later call's routes win over earlier ones; the first route that matches answers, so list a route that has RequireParameter
        before the route that answers the same path without it.

    .PARAMETER State
        What New-AzRestState returned.

    .PARAMETER Route
        The routes to add.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is part of the surface that the tests use.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$State,
        [Parameter(Mandatory)][hashtable[]]$Route
    )

    $fresh = [System.Collections.Generic.List[object]]::new()
    foreach ($entry in $Route) { $fresh.Add((New-AzRestRoute -Entry $entry)) }
    $State.Routes.InsertRange(0, $fresh)
    if (-not $State.Installed) {
        $handle = $State.Handle
        $fake = $State
        Mock az -ModuleName ScanEngine.Common -MockWith ({ & $handle $fake @($args | ForEach-Object { "$_" }) }.GetNewClosure())
        $State.Installed = $true
    }
    $State
}

function Disable-LiveAzureCalls {
    <#
    .SYNOPSIS
        An in-process extra on top of the offline guard: az, Invoke-RestMethod and Invoke-WebRequest throw, in the scope of the caller and in the
        scope of every module that is named.

    .DESCRIPTION
        Pester mocks, so nothing leaks past the block that calls this. A mock of az needs an az to shadow: the offline guard puts a stub first on
        the PATH, and where there is no az at all a call fails by itself. Call it in BeforeAll or BeforeEach, after the modules are imported.

    .PARAMETER ModuleName
        Modules whose own calls are poisoned too (ScanEngine.Common, where the wrapper calls az, and the module under test).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'The name is part of the surface that the tests use.')]
    [CmdletBinding()]
    param([string[]]$ModuleName = @())

    $poison = { throw 'A live call was attempted inside an offline test.' }
    foreach ($command in @('az', 'Invoke-RestMethod', 'Invoke-WebRequest')) {
        if ($null -eq (Get-Command -Name $command -ErrorAction SilentlyContinue)) { continue }
        Mock -CommandName $command -MockWith $poison
        foreach ($module in $ModuleName) { Mock -CommandName $command -MockWith $poison -ModuleName $module }
    }
}
