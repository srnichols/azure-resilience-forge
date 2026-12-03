#Requires -Version 7.4

# The defender-storage-scan engine and its descriptor.
#
# What it guards: the descriptor of the module (in-development, the roles, the options and their schema); the scope rule (only a
# restored reference with shape files and kind blob-container or file-share is scanned; the others are not); the scan lifecycle
# (the size cap before an unfiltered start, the filter rule, a scan that is already running, 409, every status,
# the deadline, a refused filtered start that never falls back); the coverage arithmetic (total = scanned + skipped + failed,
# a skipped or failed object is never complete, zero objects is never complete); the findings (counts only, a malicious count
# gives a critical malware finding, the results table is a late optional channel that never turns a missing row into a clean
# blob); the safety rules (the one write is the scan start, remediation is none, -WhatIf passed to the script calls nothing); the cost.
#
# How: az is never reached. A guard puts a shim az that exits 9 first on the PATH, and ONE Mock az for the scope of
# ScanEngine.Common stands in for it for the whole file. The fake is as strict as the real az behind the Windows shim (an
# argument that cmd.exe reads as syntax is a violation, so is a flag the wrapper never passes, an unknown url, an api-version
# or a body that the measured service would not take), it reads each @file while the file exists, and it answers from replies
# that a test scripts per account and per step. The answers are the base replies in tests/core-security/fixtures/replies/
# defender-storage-scan and, where a case needs another answer, the variants in tests/core-security/fixtures/defender-storage-scan
# whose names start with synthetic-. Start-Sleep is a mock too, so a poll interval is observed and not waited for.
#
# The calls of the whole file are collected and the last test compares them with callset.json. No
# test writes that file.

BeforeDiscovery {
    $script:CellTypeRow = @(
        @{ CellType = 'validation-twin'; IsRequired = $false }
        @{ CellType = 'recovery-twin-ephemeral'; IsRequired = $true }
        @{ CellType = 'recovery-twin-persistent'; IsRequired = $true }
        @{ CellType = 'forensic'; IsRequired = $true }
        @{ CellType = 'analytics'; IsRequired = $false }
    )
    $script:InvalidOptionRow = @(
        @{ Label = 'a remediation other than none'; Name = 'remediation'; Value = 'quarantine' }
        @{ Label = 'a remediation that is not a text'; Name = 'remediation'; Value = 1 }
        @{ Label = 'a pollSeconds of 0'; Name = 'pollSeconds'; Value = 0 }
        @{ Label = 'a pollSeconds above 300'; Name = 'pollSeconds'; Value = 301 }
        @{ Label = 'a pollSeconds that is not a whole number'; Name = 'pollSeconds'; Value = 1.5 }
        @{ Label = 'a pollSeconds that is a text'; Name = 'pollSeconds'; Value = '30' }
        @{ Label = 'a maxFindings of 0'; Name = 'maxFindings'; Value = 0 }
        @{ Label = 'a maxFindings above 1000'; Name = 'maxFindings'; Value = 1001 }
        @{ Label = 'a maxScanGb of 0'; Name = 'maxScanGb'; Value = 0 }
        @{ Label = 'a maxScanGb above 10000'; Name = 'maxScanGb'; Value = 10001 }
        @{ Label = 'a maxScanGb that is a text'; Name = 'maxScanGb'; Value = '500' }
    )
    $script:SkipFailRow = @(
        @{ Skipped = 1; Failed = 0 }
        @{ Skipped = 0; Failed = 1 }
        @{ Skipped = 2; Failed = 3 }
        @{ Skipped = 1000; Failed = 0 }
    )
    $script:StatusRow = @(
        @{ Status = 'Failed' }
        @{ Status = 'failed' }
        @{ Status = 'Cancelled' }
        @{ Status = 'Canceled' }
        @{ Status = 'Error' }
    )
    $script:ApiVersionRow = @(
        @{ ConstantName = 'StableApiVersion'; Expected = '2025-06-01' }
        @{ ConstantName = 'PreviewApiVersion'; Expected = '2026-01-01-preview' }
        @{ ConstantName = 'MetricsApiVersion'; Expected = '2018-01-01' }
    )
    # Pester reads a -ForEach list during discovery; one that holds a null is declared here, where no run-phase assignment of
    # $null (the discard idiom) can make Pester read it as a variable that only a BeforeAll fills.
    $script:WholeAccountRow = @(
        @{ Label = 'a container and a prefix that ends in a slash'; Container = 'c1'; Prefix = 'docs/' }
        @{ Label = 'a container alone'; Container = 'c1'; Prefix = $null }
        @{ Label = 'a container and an empty prefix'; Container = 'c1'; Prefix = '' }
        @{ Label = 'a prefix and no container'; Container = $null; Prefix = 'a.txt' }
        @{ Label = 'neither a container nor a prefix'; Container = $null; Prefix = $null }
    )
    $script:SummaryEditRow = @(
        @{ Label = 'no failedBlobsCount'; Edit = { param($a) $a['scanSummary']['blobs'].Remove('failedBlobsCount') } }
        @{ Label = 'no maliciousBlobsCount'; Edit = { param($a) $a['scanSummary']['blobs'].Remove('maliciousBlobsCount') } }
        @{ Label = 'no skippedBlobsCount'; Edit = { param($a) $a['scanSummary']['blobs'].Remove('skippedBlobsCount') } }
        @{ Label = 'no totalBlobsScanned'; Edit = { param($a) $a['scanSummary']['blobs'].Remove('totalBlobsScanned') } }
        @{ Label = 'a total that is a text'; Edit = { param($a) $a['scanSummary']['blobs']['totalBlobsScanned'] = '3' } }
        @{ Label = 'a negative skipped count'; Edit = { param($a) $a['scanSummary']['blobs']['skippedBlobsCount'] = -1 } }
        @{ Label = 'a fractional total'; Edit = { param($a) $a['scanSummary']['blobs']['totalBlobsScanned'] = 1.5 } }
        @{ Label = 'a null malicious count'; Edit = { param($a) $a['scanSummary']['blobs']['maliciousBlobsCount'] = $null } }
        @{ Label = 'no blobs part'; Edit = { param($a) $a['scanSummary'].Remove('blobs') } }
        @{ Label = 'no summary'; Edit = { param($a) $a.Remove('scanSummary') } }
    )
}

Describe 'defender-storage-scan engine' {

    BeforeAll {
        . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')
        $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
        $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
        $script:CommonPath = Join-Path $script:LibDir 'ScanEngine.Common.psm1'
        $script:QueryPath = Join-Path $script:LibDir 'ScanQuery.psm1'
        $script:EnginePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'scan-engines' 'defender-storage-scan.ps1'
        $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'scan-engines' 'defender-storage-scan.json'
        $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'scan-engine-descriptor.schema.json'
        $script:ResultSchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'scan-engine-result.schema.json'
        $script:ReplyDir = Join-Path $script:RepoRoot 'tests' 'core-security' 'fixtures' 'replies' 'defender-storage-scan'
        $script:WrapperDir = Join-Path $script:RepoRoot 'tests' 'core-security' 'fixtures' 'replies' 'wrapper'
        $script:SliceDir = Join-Path $script:RepoRoot 'tests' 'core-security' 'fixtures' 'defender-storage-scan'
        $script:Sub = '00000000-0000-0000-0000-000000000001'
        $script:CustomerId = '00000000-0000-0000-0000-000000000004'
        $script:Workspace = "/subscriptions/$script:Sub/resourceGroups/rg-twin/providers/Microsoft.OperationalInsights/workspaces/log-twin"
        $script:ArmHost = 'https://management.azure.com'
        $script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

        # No real az: a shim first on the PATH that exits 9, and an empty Azure configuration folder.
        $script:Guard = Enter-NoAzureGuard -Root $TestDrive

        # The wrapper writes its temporary files to the temp folder: point that at $TestDrive so that a leftover is visible.
        $script:SavedTemp = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
        $script:TempFolder = Join-Path $TestDrive 'tmp'
        $null = New-Item -ItemType Directory -Path $script:TempFolder -Force
        $env:TMP = $script:TempFolder
        $env:TEMP = $script:TempFolder
        $env:TMPDIR = $script:TempFolder

        # No -Force after a Mock exists: a forced import would discard the mock. The engine imports both modules itself, by path.
        Import-Module $script:CommonPath
        Import-Module $script:QueryPath

        $script:BaseOption = @{ pollSeconds = 30; maxFindings = 100; maxScanGb = 500; remediation = 'none'; timeoutMinutes = 30 }
        $script:AllResult = [System.Collections.Generic.List[object]]::new()

        # The four tests that end at a deadline run on the real clock: the engine reads [datetime]::UtcNow itself, and so does the module that
        # refuses every call after the deadline, so there is no clock to mock. A budget is wall time from before the engine script is parsed
        # until the engine has reached the state that the test is about (a scan that runs, a 409, the first account done). That takes the
        # engine 0.3 to 0.5 seconds on a busy machine and several times that when the machine is starved; 10 seconds leave it twenty times
        # what it needs. Each of the four tests lasts about as long as its budget.
        $script:DeadlineBudgetSeconds = 10

        # What the fake az keeps: the calls of the running test, its violations, the scripted replies, and the distinct requests
        # of the whole file (url without the query string and the method), which the last test compares with callset.json.
        $script:Fake = @{
            Calls      = [System.Collections.Generic.List[object]]::new()
            Violations = [System.Collections.Generic.List[string]]::new()
            Reply      = @{}
            Sleep      = [System.Collections.Generic.List[int]]::new()
            Recorded   = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        }
        $fake = $script:Fake

        # One fake az for the scope of ScanEngine.Common, where Invoke-ScanAzRest calls it. A handler body runs inside the mock
        # and cannot call a function of this file, so everything it needs is in $fake or in the body itself.
        Mock az -ModuleName ScanEngine.Common -MockWith ({
                $arguments = @($args | ForEach-Object { "$_" })
                $call = [pscustomobject]@{ Method = ''; Url = ''; Path = ''; Query = ''; Resource = $null; Body = $null; Parameter = $null; Operation = 'unknown'; Account = '*' }
                foreach ($argument in $arguments) {
                    if (-not $argument.StartsWith('@') -and $argument -match '[&%^|<>()"\r\n]') { $fake.Violations.Add('an argument holds a character that cmd.exe reads as syntax') }
                }
                $index = 0
                if ($arguments.Count -eq 0 -or $arguments[0] -cne 'rest') { $fake.Violations.Add('the first argument is not rest') } else { $index = 1 }
                while ($index -lt $arguments.Count) {
                    $flag = $arguments[$index]
                    $value = if ($index + 1 -lt $arguments.Count) { $arguments[$index + 1] } else { '' }
                    switch -CaseSensitive ($flag) {
                        '--method' { $call.Method = $value.ToUpperInvariant(); $index += 2 }
                        '--url' { $call.Url = $value; $index += 2 }
                        '--resource' { $call.Resource = $value; $index += 2 }
                        '--body' {
                            $file = $value.Substring(1)
                            if (Test-Path -LiteralPath $file -PathType Leaf) { $call.Body = [System.IO.File]::ReadAllText($file) } else { $fake.Violations.Add('the body file does not exist') }
                            $index += 2
                        }
                        '--uri-parameters' {
                            $file = $value.Substring(1)
                            if (Test-Path -LiteralPath $file -PathType Leaf) { $call.Parameter = [System.IO.File]::ReadAllText($file) } else { $fake.Violations.Add('the uri-parameters file does not exist') }
                            $index += 2
                        }
                        '--only-show-errors' { $index += 1 }
                        '-o' { if ($value -cne 'json') { $fake.Violations.Add('the output format is not json') }; $index += 2 }
                        default { $fake.Violations.Add("an argument that the wrapper never passes: $flag"); $index += 1 }
                    }
                }
                $split = $call.Url -split '\?', 2
                $call.Path = $split[0]
                $call.Query = if ($split.Count -gt 1) { $split[1] } else { '' }
                $armBase = '^https://management\.azure\.com/subscriptions/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/resourceGroups/[A-Za-z0-9._-]+/providers/'
                $settingsTail = '/providers/Microsoft.Security/defenderForStorageSettings/current'
                $isGet = $call.Method -ceq 'GET'
                $isPost = $call.Method -ceq 'POST'
                $stable = 'api-version=2025-06-01'
                $preview = 'api-version=2026-01-01-preview'
                if ($call.Path -match ($armBase + 'Microsoft\.Storage/storageAccounts/(?<account>[a-z0-9]{3,24})(?<rest>/.*)?$')) {
                    $call.Account = $Matches['account']
                    $rest = [string]$Matches['rest']
                    if ($isGet -and $rest -ceq $settingsTail) { $call.Operation = 'settings' }
                    elseif ($isGet -and $rest -ceq ($settingsTail + '/malwareScans/latest')) { $call.Operation = 'latest' }
                    elseif ($isPost -and $rest -ceq ($settingsTail + '/startMalwareScan')) { $call.Operation = if ($call.Query -ceq $preview) { 'start-filtered' } else { 'start' } }
                    elseif ($isGet -and $rest -ceq '/providers/Microsoft.Insights/metrics') { $call.Operation = 'metrics' }
                }
                elseif ($isGet -and $call.Path -match ($armBase + 'Microsoft\.OperationalInsights/workspaces/[a-z0-9-]+$')) { $call.Operation = 'workspace' }
                elseif ($isPost -and $call.Path -match '^https://api\.loganalytics\.io/v1/workspaces/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/query$') {
                    $queryText = ''
                    if ($null -ne $call.Body) { $queryText = [string](ConvertFrom-Json -InputObject $call.Body).query }
                    $call.Operation = if ($queryText -match '\|\s*take\s+1\s*$' -and $queryText -notmatch 'where') { 'query-probe' } elseif ($queryText -match 'summarize') { 'query-count' } else { 'query-rows' }
                }
                switch ($call.Operation) {
                    'unknown' { $fake.Violations.Add("a call that the engine must never make: $($call.Method) $($call.Path)") }
                    { $_ -in @('settings', 'latest') } {
                        if ($call.Query -cne $stable -or $null -ne $call.Body -or $null -ne $call.Parameter) { $fake.Violations.Add("a read of $_ that is not api-version 2025-06-01 with no body and no uri-parameters") }
                    }
                    'start' {
                        if ($call.Query -cne $stable -or $null -ne $call.Body -or $null -ne $call.Parameter) { $fake.Violations.Add('the unfiltered start is not api-version 2025-06-01 with no body and no uri-parameters') }
                    }
                    'start-filtered' {
                        $shapeOk = $false
                        if ($null -ne $call.Body -and $null -eq $call.Parameter) {
                            $body = ConvertFrom-Json -InputObject $call.Body
                            $blobs = $body.properties.filters.blobs
                            $shapeOk = (@($body.PSObject.Properties.Name) -join ',') -ceq 'properties' -and (@($body.properties.PSObject.Properties.Name) -join ',') -ceq 'filters' -and
                                (@($body.properties.filters.PSObject.Properties.Name) -join ',') -ceq 'blobs' -and (@($blobs.PSObject.Properties.Name) -join ',') -ceq 'container,blob' -and
                                $blobs.container.match -ceq 'Exact' -and $blobs.blob.match -ceq 'Exact' -and $blobs.container.value -is [string] -and $blobs.blob.value -is [string]
                        }
                        if (-not $shapeOk) { $fake.Violations.Add('the filtered start is not the body shape that the service accepted (properties.filters.blobs{container,blob} with Exact)') }
                    }
                    'metrics' {
                        $parameter = if ($null -ne $call.Parameter) { ConvertFrom-Json -InputObject $call.Parameter } else { $null }
                        $parameterOk = $null -ne $parameter -and $parameter.metricnames -ceq 'UsedCapacity' -and $parameter.aggregation -ceq 'Average' -and $parameter.interval -ceq 'PT1H' -and
                            ([string]$parameter.timespan) -cmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
                        if ($call.Query -cne 'api-version=2018-01-01' -or $null -ne $call.Body -or -not $parameterOk) { $fake.Violations.Add('the size read is not the measured UsedCapacity read') }
                    }
                    'workspace' {
                        if ($call.Query -cne 'api-version=2026-03-01' -or $null -ne $call.Body) { $fake.Violations.Add('the workspace read is not api-version 2026-03-01 with no body') }
                    }
                    { $_ -like 'query-*' } {
                        if ($call.Resource -cne 'https://api.loganalytics.io' -or $null -eq $call.Body -or $call.Query.Length -gt 0) { $fake.Violations.Add('a Log Analytics query without the audience or without a body') }
                    }
                }
                $fake.Calls.Add($call)
                $null = $fake.Recorded.Add(('{0} {1}' -f $call.Path, $call.Method))
                $key = '{0}|{1}' -f $call.Account, $call.Operation
                if (-not $fake.Reply.ContainsKey($key)) {
                    $fake.Violations.Add("no scripted reply for $key")
                    $global:LASTEXITCODE = 1
                    return 'ERROR: Not Found'
                }
                $entry = $fake.Reply[$key]
                $reply = $entry.Item[[Math]::Min($entry.Next, $entry.Item.Count - 1)]
                $entry.Next++
                # A reply that throws stands for az itself failing in a way that is not an az rest failure (what the contract suite does).
                if ($reply.ContainsKey('Throw')) { throw [string]$reply.Throw }
                $global:LASTEXITCODE = $reply.ExitCode
                $reply.Output
            }.GetNewClosure())

        # The poll interval is observed, not waited for: every Start-Sleep of the engine is recorded and costs a few milliseconds. The body
        # runs in the scope of the engine script, where $script: is not this file's, so the log is reached through a global variable.
        Set-Variable -Name DssSleepLog -Scope Global -Value $fake.Sleep
        Mock Start-Sleep -MockWith {
            (Get-Variable -Name DssSleepLog -Scope Global -ValueOnly).Add([int]$Milliseconds)
            [System.Threading.Thread]::Sleep(20)
        }

        function Read-FixtureText {
            param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Name)
            [System.IO.File]::ReadAllText((Join-Path $Folder $Name))
        }

        # A successful answer: the JSON text of a fixture, or of an object that a test built, as the output of az.
        function Get-AzReply {
            param([AllowNull()][object]$Body = $null, [string]$Text = '')
            $line = if ($Text.Length -gt 0) { $Text } else { ConvertTo-Json -InputObject $Body -Depth 20 -Compress }
            @{ ExitCode = 0; Output = @($line) }
        }

        # A failure in the text that az rest prints: ERROR: <phrase>({"error":{"code":..,"details":[{"code":..}]}}).
        function Get-AzFailure {
            param([Parameter(Mandatory)][int]$Status, [string]$Code = 'Failure', [string[]]$Inner = @())
            $phrase = @{ 400 = 'Bad Request'; 401 = 'Unauthorized'; 403 = 'Forbidden'; 404 = 'Not Found'; 409 = 'Conflict'; 429 = 'Too Many Requests'; 500 = 'Internal Server Error'; 503 = 'Service Unavailable' }[$Status]
            $details = @($Inner | ForEach-Object { '{"code":"' + $_ + '"}' }) -join ','
            @{ ExitCode = 1; Output = @('ERROR: {0}({{"error":{{"code":"{1}","details":[{2}]}}}})' -f $phrase, $Code, $details) }
        }

        # The failure that an error reply fixture describes (status, service code and inner codes), as az would print it.
        function Get-AzFailureOfFixture {
            param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Name)
            $fixture = ConvertFrom-Json -InputObject (Read-FixtureText -Folder $Folder -Name $Name)
            Get-AzFailure -Status ([int]$fixture.statusCode) -Code ([string]$fixture.serviceErrorCode) -Inner @($fixture.innerErrorCodes | ForEach-Object { "$_" })
        }

        function Get-BaseReply {
            param([Parameter(Mandatory)][string]$Name)
            Get-AzReply -Text (Read-FixtureText -Folder $script:ReplyDir -Name $Name)
        }

        function Get-SyntheticReply {
            param([Parameter(Mandatory)][string]$Name)
            Get-AzReply -Text (Read-FixtureText -Folder $script:SliceDir -Name $Name)
        }

        # A base answer of malwareScans/latest with one member changed in memory (the scan id, the status or a count).
        function Get-ScanReply {
            param(
                [Parameter(Mandatory)][string]$Name,
                [string]$ScanId,
                [string]$Status,
                [hashtable]$Blob = @{}
            )
            $answer = ConvertFrom-Json -InputObject (Read-FixtureText -Folder $script:ReplyDir -Name $Name) -AsHashtable
            if ($ScanId) { $answer['scanId'] = $ScanId }
            if ($Status) { $answer['scanStatus'] = $Status }
            foreach ($key in $Blob.Keys) { $answer['scanSummary']['blobs'][$key] = $Blob[$key] }
            Get-AzReply -Body $answer
        }

        # The base settings answer with the two switches that the engine reads set as the test says (the answer is wrapped in
        # properties, as the service answers; -Flat gives the same members at the top level, the form that the engine tolerates).
        function Get-SettingsReply {
            param([bool]$IsEnabled = $true, [bool]$OnUpload = $true, [switch]$Flat)
            $answer = ConvertFrom-Json -InputObject (Read-FixtureText -Folder $script:ReplyDir -Name 'settings.json') -AsHashtable
            $answer['properties']['isEnabled'] = $IsEnabled
            $answer['properties']['malwareScanning']['onUpload']['isEnabled'] = $OnUpload
            Get-AzReply -Body $(if ($Flat) { $answer['properties'] } else { $answer })
        }

        # The same, edited by a script block that receives the answer as a nested hashtable (to remove a member or break a type).
        function Get-EditedScanReply {
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][scriptblock]$Edit)
            $answer = ConvertFrom-Json -InputObject (Read-FixtureText -Folder $script:ReplyDir -Name $Name) -AsHashtable
            & $Edit $answer
            Get-AzReply -Body $answer
        }

        # The rows that a results query answers, as Log Analytics does: the two projected columns, one array per row.
        function Get-ResultsReply {
            param([AllowEmptyCollection()][object[]]$Row = @())
            Get-LogReply -Column @('ScanResultType', 'ScannedObjectUri') -Row @($Row | ForEach-Object { , @($_.ScanResultType, $_.ScannedObjectUri) })
        }

        # The answer of the counting query: the number of rows of the scan and the number of them that are not clean.
        function Get-CountReply {
            param([Parameter(Mandatory)][int]$Rows, [Parameter(Mandatory)][int]$NotClean)
            Get-LogReply -Column @('Rows', 'NotClean') -Row @(, @($Rows, $NotClean))
        }

        # The Log Analytics answer for a table of columns and rows.
        function Get-LogReply {
            param([string[]]$Column = @(), [object[]]$Row = @())
            Get-AzReply -Body ([ordered]@{ tables = @([ordered]@{ name = 'PrimaryResult'; columns = @($Column | ForEach-Object { [ordered]@{ name = $_; type = 'string' } }); rows = @($Row) }) })
        }

        # Scripts the replies of one step of one account: each call takes the next reply and the last one stays.
        function Add-FakeReply {
            param([Parameter(Mandatory)][string]$Account, [Parameter(Mandatory)][string]$Operation, [Parameter(Mandatory)][hashtable[]]$Reply)
            $script:Fake.Reply[('{0}|{1}' -f $Account, $Operation)] = @{ Item = @($Reply); Next = 0 }
        }

        # The base session for one account: settings on, a never-scanned account, the metric, the unfiltered scan from
        # its first read (WaitingForCompletion) to its final one (Completed).
        function Add-HappyScript {
            param([string]$Account = 'sttwin01', [switch]$NoMetric)
            Add-FakeReply -Account $Account -Operation 'settings' -Reply @(Get-BaseReply 'settings.json')
            if (-not $NoMetric) { Add-FakeReply -Account $Account -Operation 'metrics' -Reply @(Get-BaseReply 'account-size.json') }
            Add-FakeReply -Account $Account -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-BaseReply 'scan-latest-first.json'), (Get-BaseReply 'scan-latest-final.json'))
            Add-FakeReply -Account $Account -Operation 'start' -Reply @(Get-BaseReply 'scan-start-stable.json')
        }

        # The base filtered scan of one blob: the preview start and its two reads.
        function Add-FilteredScript {
            param([string]$Account = 'sttwin01')
            Add-FakeReply -Account $Account -Operation 'start-filtered' -Reply @(Get-BaseReply 'scan-start-filtered-properties-filters-blobs-container-blob.json')
            Add-FakeReply -Account $Account -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-BaseReply 'scan-latest-filtered-properties-filters-blobs-container-blob-first.json'), (Get-BaseReply 'scan-latest-filtered-properties-filters-blobs-container-blob-final.json'))
            Add-FakeReply -Account $Account -Operation 'settings' -Reply @(Get-BaseReply 'settings.json')
        }

        # The happy script under another scan id: the start answer and the final read of latest both carry it. The engine takes the scan
        # for its own when the two agree, and that same id is the one that may go into the results query.
        function Add-ScanIdScript {
            param([Parameter(Mandatory)][string]$ScanId, [string]$Account = 'sttwin01')
            Add-HappyScript -Account $Account
            Add-FakeReply -Account $Account -Operation 'start' -Reply @(Get-AzReply -Body ([pscustomobject]@{ scanId = $ScanId; scanStatus = 'Queued' }))
            Add-FakeReply -Account $Account -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-ScanReply -Name 'scan-latest-final.json' -ScanId $ScanId))
        }

        # The engine script read once: its text, its AST and its code without comments (the tokens that are not comments, joined).
        function Read-EngineSource {
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:EnginePath, [ref]$tokens, [ref]$errors)
            $errors | Should -HaveCount 0 -Because 'the engine script parses'
            [pscustomobject]@{
                Text = [System.IO.File]::ReadAllText($script:EnginePath)
                Ast  = $ast
                Code = (@($tokens | Where-Object { $_.Kind -ne [System.Management.Automation.Language.TokenKind]::Comment } | ForEach-Object { $_.Text }) -join "`n")
            }
        }

        function Get-AccountId {
            param([string]$Account = 'sttwin01')
            "/subscriptions/$script:Sub/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/$Account"
        }

        # A restored reference. A container-form resource id by default; -AccountForm gives the id of the account itself.
        function Get-Ref {
            param(
                [string]$Kind = 'blob-container',
                [string]$Account = 'sttwin01',
                [string]$Container,
                [string]$Prefix,
                [string]$ResourceId,
                [string]$Shape = 'files'
            )
            $id = if ($ResourceId) { $ResourceId } elseif ($Kind -ceq 'file-share') { (Get-AccountId -Account $Account) + '/fileServices/default/shares/s1' } else { (Get-AccountId -Account $Account) + '/blobServices/default/containers/' + $(if ($Container) { $Container } else { 'c1' }) }
            $ref = [ordered]@{ kind = $Kind; shape = $Shape; resourceId = $id }
            if ($Container) { $ref['container'] = $Container }
            if ($PSBoundParameters.ContainsKey('Prefix')) { $ref['prefix'] = $Prefix }
            [pscustomobject]$ref
        }

        function Get-TestContext {
            param(
                [AllowNull()][object[]]$Ref = @(),
                [string[]]$Shape = @('files'),
                [switch]$WithWorkspace,
                [AllowNull()][object]$DeadlineUtc = $null
            )
            [pscustomobject]@{
                RunId               = 'run-test-001'
                SubscriptionId      = $script:Sub
                Region              = 'westus3'
                SourceCellRg        = 'rg-source'
                TwinRg              = 'rg-twin'
                CellType            = 'recovery-twin-ephemeral'
                WorkspaceResourceId = $(if ($WithWorkspace) { $script:Workspace } else { '' })
                DrillWindow         = [pscustomobject]@{ Start = $null; End = $null }
                RestoredRefs        = @($Ref)
                WorkloadShapes      = @($Shape)
                PriorResults        = @()
                ArtifactsDir        = ''
                DeadlineUtc         = $(if ($null -ne $DeadlineUtc) { $DeadlineUtc } else { [datetime]::UtcNow.AddMinutes(5) })
            }
        }

        function Get-TestOption {
            param([hashtable]$Override = @{})
            $table = $script:BaseOption.Clone()
            foreach ($key in $Override.Keys) { $table[$key] = $Override[$key] }
            $table
        }

        # The result of one run of the engine. It must be exactly one object, and it is kept for the schema test.
        function Invoke-Engine {
            param(
                [Parameter(Mandatory)][pscustomobject]$Context,
                [hashtable]$Override = @{},
                [switch]$WhatIfRun
            )
            $options = Get-TestOption -Override $Override
            $output = if ($WhatIfRun) { @(& $script:EnginePath -Context $Context -Options $options -WhatIf) } else { @(& $script:EnginePath -Context $Context -Options $options) }
            $output | Should -HaveCount 1 -Because 'the engine returns exactly one scan result'
            $script:AllResult.Add($output[0])
            $output[0]
        }

        function Invoke-Preflight {
            param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Override = @{})
            @(& $script:EnginePath -Context $Context -Options (Get-TestOption -Override $Override) -Preflight)
        }

        # The calls of the running test as one line each: "<account> <method> <step>".
        function Get-CallLine {
            @($script:Fake.Calls | ForEach-Object { '{0} {1} {2}' -f $_.Account, $_.Method, $_.Operation })
        }

        function Get-FindingOf {
            param([Parameter(Mandatory)][object]$Result, [string]$Severity, [string]$Category, [string]$TitlePattern)
            @($Result.findings | Where-Object {
                    ([string]::IsNullOrEmpty($Severity) -or $_.severity -ceq $Severity) -and ([string]::IsNullOrEmpty($Category) -or $_.category -ceq $Category) -and
                    ([string]::IsNullOrEmpty($TitlePattern) -or $_.title -match $TitlePattern)
                })
        }

        function Assert-State {
            param([Parameter(Mandatory)][object]$Result, [Parameter(Mandatory)][string]$State, [string]$Reason)
            $actualReason = if ($null -ne $Result.coverage.PSObject.Properties['reason']) { $Result.coverage.reason } else { '' }
            $because = 'the result says {0}({1}) and its findings are: {2}' -f $Result.coverage.state, $actualReason, (@($Result.findings | ForEach-Object { $_.title }) -join ' | ')
            $Result.coverage.state | Should -BeExactly $State -Because $because
            if (-not [string]::IsNullOrEmpty($Reason)) { $actualReason | Should -BeExactly $Reason -Because $because }
        }

        function Assert-Scope {
            param([Parameter(Mandatory)][object]$Result, [long]$Total, [long]$Inspected, [long]$Skipped = 0, [long]$Failed = 0)
            $Result.coverage.scope.unit | Should -BeExactly 'objects'
            $Result.coverage.scope.total | Should -Be $Total
            $Result.coverage.scope.inspected | Should -Be $Inspected
            $Result.coverage.scope.skipped | Should -Be $Skipped
            $Result.coverage.scope.timedOut | Should -Be 0
            $Result.coverage.scope.failed | Should -Be $Failed
        }

        # The wrapper refuses every call after the deadline, so a loop of the engine that missed its own deadline check would spin until
        # something else stopped it: the engine has to be back soon after the deadline, never long after it.
        function Assert-StoppedAtDeadline {
            param([Parameter(Mandatory)][datetime]$Deadline)
            ([datetime]::UtcNow - $Deadline).TotalSeconds | Should -BeLessThan 2.5 -Because 'the engine stops at the deadline and does not keep looping past it'
        }

        # The first run of the engine in a process parses and compiles its script and warms up the modules and the mock: a second or more
        # before its first call on a busy machine, against about 0.15 seconds for every later run. It is paid here, so that no test pays it
        # out of a deadline of its own (a deadline test that happened to run first, or alone, lost its whole budget to it).
        Add-HappyScript
        $null = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
        $script:Fake.Violations | Should -HaveCount 0 -Because 'the warm-up run is an ordinary run of the engine'
    }

    BeforeEach {
        $script:Fake.Calls.Clear()
        $script:Fake.Violations.Clear()
        $script:Fake.Reply.Clear()
        $script:Fake.Sleep.Clear()
        # The customer id of the workspace is cached by ScanQuery; a test that reads a table starts without it, so the calls are the same each time.
        & (Get-Module ScanQuery) { $script:WorkspaceIdCache.Clear() }
        Add-FakeReply -Account '*' -Operation 'workspace' -Reply @(Get-AzReply -Body ([pscustomobject]@{ properties = [pscustomobject]@{ customerId = $script:CustomerId } }))
    }

    AfterEach {
        $script:Fake.Violations | Should -HaveCount 0 -Because 'the fake az rejects what the real one would damage and any call that the engine must not make'
        $leftover = @(Get-ChildItem -LiteralPath $script:TempFolder -Force)
        foreach ($item in $leftover) { Remove-Item -LiteralPath $item.FullName -Force }
        $leftover | Should -HaveCount 0 -Because 'the wrapper removes its temporary files in a finally block and the engine writes none'
    }

    AfterAll {
        Exit-NoAzureGuard -Saved $script:Guard
        Remove-Variable -Name DssSleepLog -Scope Global -ErrorAction SilentlyContinue
        foreach ($name in @('TMP', 'TEMP', 'TMPDIR')) {
            if ($null -eq $script:SavedTemp[$name]) { Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:\$name" -Value $script:SavedTemp[$name] }
        }
    }

    Describe 'the descriptor' {

        BeforeAll {
            $script:DescriptorText = Get-Content -LiteralPath $script:DescriptorPath -Raw
            $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText -Depth 50
            $script:DescriptorSchema = Get-Content -LiteralPath $script:DescriptorSchemaPath -Raw
            $script:OptionSchemaText = $script:Descriptor.options.schema | ConvertTo-Json -Depth 20 -Compress
        }

        It 'validates against the scan-descriptor schema' {
            $problems = $null
            $valid = $script:DescriptorText | Test-Json -Schema $script:DescriptorSchema -ErrorAction SilentlyContinue -ErrorVariable problems
            $detail = if (@($problems).Count -gt 0) { $problems[0].Exception.Message } else { 'no detail' }
            $valid | Should -BeTrue -Because $detail
        }

        It 'is in-development, not ready, and names the script that sits in the engine folder' {
            $script:Descriptor.status | Should -BeExactly 'in-development'
            $script:Descriptor.implementation.script | Should -BeExactly 'defender-storage-scan.ps1'
            Test-Path -LiteralPath (Join-Path (Split-Path -Parent $script:EnginePath) $script:Descriptor.implementation.script) -PathType Leaf | Should -BeTrue
        }

        It 'keeps the identity of the module: id, class malware, applies to files, weight 3, cloud-side verdict, P1 of group core-security' {
            $script:Descriptor.id | Should -BeExactly 'defender-storage-scan'
            $script:Descriptor.class | Should -BeExactly 'malware'
            @($script:Descriptor.appliesTo) -join ',' | Should -BeExactly 'files'
            $script:Descriptor.weight | Should -Be 3
            $script:Descriptor.verdictSource | Should -BeExactly 'cloud-side'
            $script:Descriptor.priority | Should -BeExactly 'P1'
            $script:Descriptor.group | Should -BeExactly 'core-security'
        }

        It 'follows the defaults for <CellType>: enabled and gate, required only for the recovery twins and forensic' -ForEach $script:CellTypeRow {
            $cell = $script:Descriptor.defaults.byCellType.$CellType
            $cell.enabled | Should -BeTrue
            $cell.mode | Should -BeExactly 'gate'
            $cell.required | Should -Be $IsRequired
        }

        It 'has exactly the options of the descriptor, with their defaults' {
            $defaults = $script:Descriptor.options.defaults
            (@($defaults.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'maxFindings,maxScanGb,pollSeconds,remediation,timeoutMinutes'
            foreach ($key in $script:BaseOption.Keys) { $defaults.$key | Should -Be $script:BaseOption[$key] -Because "the default of $key" }
            $script:Descriptor.options.schema.additionalProperties | Should -BeFalse
            (@($script:Descriptor.options.schema.properties.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'maxFindings,maxScanGb,pollSeconds,remediation,timeoutMinutes'
        }

        It 'has an options schema that accepts its own defaults' {
            ($script:Descriptor.options.defaults | ConvertTo-Json -Depth 20 -Compress) | Test-Json -Schema $script:OptionSchemaText -ErrorAction SilentlyContinue | Should -BeTrue
        }

        It 'has an options schema that refuses <Label>' -ForEach $script:InvalidOptionRow {
            (@{ $Name = $Value } | ConvertTo-Json -Compress) | Test-Json -Schema $script:OptionSchemaText -ErrorAction SilentlyContinue | Should -BeFalse
        }

        It 'has an options schema that refuses an option it does not know' {
            '{"cancel":true}' | Test-Json -Schema $script:OptionSchemaText -ErrorAction SilentlyContinue | Should -BeFalse
        }

        It 'has the three prerequisites: defender-plan, rbac and region' {
            $ids = @($script:Descriptor.prerequisites | ForEach-Object { '{0}:{1}' -f $_.id, $_.kind })
            $ids -join ',' | Should -BeExactly 'defender-plan:defender-plan,rbac:rbac,region:region'
        }

        It 'bills episodically per GB scanned and says what else is billed, and declares no egress' {
            $script:Descriptor.billing.model | Should -BeExactly 'episodic'
            $script:Descriptor.billing.unit | Should -BeExactly 'GB scanned'
            $script:Descriptor.billing.notes | Should -Match 'blob indexing'
            $script:Descriptor.billing.notes | Should -Match 'Event Grid'
            @($script:Descriptor.egress) | Should -HaveCount 0
        }

        It 'asks for the custom role with exactly the three documented actions, Reader on the group and Log Analytics Reader on the workspace' {
            $roles = @($script:Descriptor.identityRoles)
            $roles | Should -HaveCount 3
            $roles[0].kind | Should -BeExactly 'custom'
            $roles[0].name | Should -BeExactly 'Forge Scan Runner - Storage Malware'
            $roles[0].scope | Should -BeExactly 'twin-resource-group'
            (@($roles[0].actions) -join ',') | Should -BeExactly 'Microsoft.Security/defenderForStorageSettings/startMalwareScan/action,Microsoft.Security/defenderForStorageSettings/malwareScans/read,Microsoft.Security/defenderForStorageSettings/malwareScans/cancelMalwareScan/action'
            ('{0}:{1}:{2}' -f $roles[1].kind, $roles[1].name, $roles[1].scope) | Should -BeExactly 'builtin:Reader:twin-resource-group'
            ('{0}:{1}:{2}' -f $roles[2].kind, $roles[2].name, $roles[2].scope) | Should -BeExactly 'builtin:Log Analytics Reader:workspace'
        }

        It 'names the documentation surfaces' {
            (@($script:Descriptor.docs) -join ',') | Should -BeExactly 'S01,S05,S06,S07,S12,S13'
        }
    }

    Describe 'the engine script' {

        BeforeAll {
            $script:Source = Read-EngineSource
        }

        It 'follows the entrypoint of the scan-module-context contract: a mandatory -Context, -Options, -Preflight and SupportsShouldProcess' {
            $command = Get-Command -Name $script:EnginePath -ErrorAction Stop
            $command.Parameters['Context'].ParameterType | Should -Be ([System.Management.Automation.PSObject])
            $command.Parameters['Options'].ParameterType | Should -Be ([hashtable])
            $command.Parameters['Preflight'].ParameterType | Should -Be ([System.Management.Automation.SwitchParameter])
            @($command.Parameters['Context'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }) | Should -HaveCount 1
            $command.Parameters.ContainsKey('WhatIf') | Should -BeTrue
        }

        It 'imports ScanEngine.Common and ScanQuery by full path and never with -Force (a mock of the tests would be lost)' {
            $script:Source.Code | Should -Match 'Import-Module\s+\(\s*Join-Path\s+\$libraryFolder\s+''ScanEngine\.Common\.psm1''\s*\)'
            $script:Source.Code | Should -Match 'Import-Module\s+\(\s*Join-Path\s+\$libraryFolder\s+''ScanQuery\.psm1''\s*\)'
            $script:Source.Code | Should -Not -Match 'Import-Module[^\n]*-Force'
            $script:Source.Code | Should -Match 'GetFullPath'
        }

        It 'names the api-version <ConstantName> once, as a constant of the version that a live read measured' -ForEach $script:ApiVersionRow {
            $pattern = '\$script:' + $ConstantName + '\s*=\s*''(?<version>[^'']+)'''
            $found = @([regex]::Matches($script:Source.Code, $pattern))
            $found | Should -HaveCount 1
            $found[0].Groups['version'].Value | Should -BeExactly $Expected
        }

        It 'holds no api-version literal other than the three constants, and uses the preview one in the filtered start and in the source label only' {
            @([regex]::Matches($script:Source.Code, '''[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?''')) | Should -HaveCount 3
            @([regex]::Matches($script:Source.Code, '\$script:PreviewApiVersion')) | Should -HaveCount 3 -Because 'its definition, the filtered start and the source label of the result'
            $start = @($script:Source.Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-ScanStartRequest' }, $true))
            $start | Should -HaveCount 1
            @([regex]::Matches($start[0].Extent.Text, '\$script:PreviewApiVersion')) | Should -HaveCount 1
            $label = @($script:Source.Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'ConvertTo-EngineResult' }, $true))
            @([regex]::Matches($label[0].Extent.Text, '\$source \+= [^\r\n]*\$script:PreviewApiVersion')) | Should -HaveCount 1
        }

        It 'is ASCII, holds no GUID literal and no secret-shaped text, and no Write-Host' {
            [regex]::IsMatch($script:Source.Text, '[^\x00-\x7F]') | Should -BeFalse
            [regex]::IsMatch($script:Source.Text, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') | Should -BeFalse -Because 'no script under src/scripts/dr-pipeline may hold a GUID literal'
            foreach ($pattern in (Get-FixtureRule).Secret) { [regex]::IsMatch($script:Source.Text, $pattern) | Should -BeFalse }
            $script:Source.Code | Should -Not -Match '\bWrite-Host\b'
        }
    }

    Describe 'preflight' {

        It 'answers three passing rows and calls nothing when the context holds no restored reference' {
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @())
            ($rows.id -join ',') | Should -BeExactly 'defender-plan,rbac,region'
            @($rows | Where-Object { $_.ok -ne $true }) | Should -HaveCount 0
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'answers three passing rows and calls nothing when the shapes of the drill hold no files shape' {
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref)) -Shape @('database', 'vm-disk'))
            @($rows | Where-Object { $_.ok -ne $true }) | Should -HaveCount 0
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'answers rows of the documented shape: id, ok, kind equal to the prerequisite, message, and a remediation only on a failure' {
            Add-HappyScript
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref)))
            $rows | Should -HaveCount 3
            foreach ($row in $rows) {
                (@($row.PSObject.Properties.Name | Where-Object { $_ -cnotin @('id', 'ok', 'kind', 'message', 'remediation') })) | Should -HaveCount 0
                $row.ok | Should -BeOfType [bool]
                $row.kind | Should -BeExactly $row.id
                $row.message | Should -Not -BeNullOrEmpty
                $row.PSObject.Properties.Name | Should -Not -Contain 'remediation' -Because 'a passing row has no remediation'
            }
        }

        It 'passes when the plan is on and the account was never scanned (404 ScanNotFound is no earlier scan), and reads only: no POST' {
            Add-HappyScript
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref)))
            @($rows | Where-Object { $_.ok -ne $true }) | Should -HaveCount 0
            (Get-CallLine) -join ',' | Should -BeExactly 'sttwin01 GET settings,sttwin01 GET latest'
        }

        It 'reads the same setting from an answer without the properties wrapper' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(Get-SettingsReply -Flat)
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref)))
            @($rows | Where-Object { $_.ok -ne $true }) | Should -HaveCount 0
        }

        It 'fails defender-plan, naming the account and asking an operator to enable it, when the account setting is off' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(Get-SettingsReply -IsEnabled $false)
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref)))
            $plan = @($rows | Where-Object { $_.id -ceq 'defender-plan' })
            $plan[0].ok | Should -BeFalse
            $plan[0].kind | Should -BeExactly 'defender-plan'
            $plan[0].message | Should -Match 'sttwin01'
            $plan[0].message | Should -Match 'is off'
            $plan[0].remediation | Should -Match 'operator'
            $plan[0].remediation | Should -Match 'never'
            @($rows | Where-Object { $_.id -cne 'defender-plan' -and $_.ok -ne $true }) | Should -HaveCount 0
        }

        It 'fails defender-plan when on-upload malware scanning is off' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(Get-SettingsReply -OnUpload $false)
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref)))
            (@($rows | Where-Object { $_.id -ceq 'defender-plan' })[0]).ok | Should -BeFalse
        }

        It 'fails defender-plan when the settings answer holds neither switch (nothing is assumed on), and says that it could not be read, not that it is off' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(Get-AzReply -Body ([pscustomobject]@{ name = 'current' }))
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref)))
            $plan = @($rows | Where-Object { $_.id -ceq 'defender-plan' })
            $plan[0].ok | Should -BeFalse
            $plan[0].message | Should -Match 'could not be read'
            $plan[0].message | Should -Not -Match 'is off'
        }

        It 'fails rbac, naming the missing settings read, on a 403 of the settings read' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(Get-AzFailure -Status 403 -Code 'AuthorizationFailed')
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref)))
            $rbac = @($rows | Where-Object { $_.id -ceq 'rbac' })
            $rbac[0].ok | Should -BeFalse
            $rbac[0].message | Should -Match 'Microsoft\.Security/defenderForStorageSettings/read'
            (@($rows | Where-Object { $_.id -ceq 'defender-plan' })[0]).ok | Should -BeTrue -Because 'a plan that could not be read is not a plan that is off'
        }

        It 'fails rbac, naming the missing scan read, on a 403 of the read of the latest scan' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @(Get-AzFailure -Status 403 -Code 'AuthorizationFailed')
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref)))
            $rbac = @($rows | Where-Object { $_.id -ceq 'rbac' })
            $rbac[0].ok | Should -BeFalse
            $rbac[0].message | Should -Match 'Microsoft\.Security/defenderForStorageSettings/malwareScans/read'
        }

        It 'fails defender-plan, and does not throw, when the settings cannot be read for another reason (500)' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(Get-AzFailure -Status 500 -Code 'InternalServerError')
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref)))
            $plan = @($rows | Where-Object { $_.id -ceq 'defender-plan' })
            $plan[0].ok | Should -BeFalse
            $plan[0].message | Should -Match 'could not be read'
        }

        It 'fails defender-plan, and does not throw, when az itself fails with an error that is not an az rest failure' {
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(@{ Throw = 'az was called' })
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref)))
            (@($rows | Where-Object { $_.id -ceq 'defender-plan' })[0]).ok | Should -BeFalse
        }

        It 'lets the typed ScanDeadlineExceeded out when the deadline has passed (the orchestrator turns it into unavailable(timeout)), with no call made' {
            Add-HappyScript
            $failure = try { $null = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref)) -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-1))); $null } catch { $_ }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception.GetType().Name | Should -BeExactly 'ScanDeadlineExceeded'
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'passes region for every account and says that the region is not checked (no unsupported region was measured)' {
            Add-HappyScript
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref)))
            $region = @($rows | Where-Object { $_.id -ceq 'region' })
            $region[0].ok | Should -BeTrue
            $region[0].message | Should -Match 'not checked'
        }

        It 'checks every account once, in the order of their names, and names the account that fails' {
            Add-HappyScript -Account 'sttwin01'
            Add-HappyScript -Account 'sttwin02'
            Add-FakeReply -Account 'sttwin02' -Operation 'settings' -Reply @(Get-SettingsReply -IsEnabled $false)
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref -Account 'sttwin02'), (Get-Ref -Account 'sttwin01'), (Get-Ref -Account 'sttwin01' -Container 'c2')))
            (Get-CallLine) -join ',' | Should -BeExactly 'sttwin01 GET settings,sttwin01 GET latest,sttwin02 GET settings'
            $plan = @($rows | Where-Object { $_.id -ceq 'defender-plan' })
            $plan[0].ok | Should -BeFalse
            $plan[0].message | Should -Match 'sttwin02'
        }

        It 'fails the row invalid-option and calls nothing for <Label>' -ForEach $script:InvalidOptionRow {
            $rows = Invoke-Preflight -Context (Get-TestContext -Ref @((Get-Ref))) -Override @{ $Name = $Value }
            $rows[0].id | Should -BeExactly 'invalid-option'
            $rows[0].ok | Should -BeFalse
            $rows[0].kind | Should -BeExactly 'customer-config'
            $script:Fake.Calls | Should -HaveCount 0
        }
    }

    Describe 'scope' {

        It 'is not applicable, with the reason no-files-shape and no call, when the shapes of the drill hold no files shape' {
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -Shape @('database', 'vm-disk'))
            Assert-State -Result $result -State 'not-applicable' -Reason 'no-files-shape'
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'is unavailable(no-restored-refs), with no call, when the context holds no restored reference' {
            $result = Invoke-Engine -Context (Get-TestContext -Ref @() -Shape @())
            Assert-State -Result $result -State 'unavailable' -Reason 'no-restored-refs'
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'is unavailable(no-restored-refs), with no call, when no reference has shape files and kind blob-container or file-share' {
            $ref = @(
                (Get-Ref -Kind 'vm' -Shape 'vm-disk' -ResourceId "/subscriptions/$script:Sub/resourceGroups/rg-twin/providers/Microsoft.Compute/virtualMachines/vm1")
                (Get-Ref -Kind 'sql-database' -Shape 'database' -ResourceId "/subscriptions/$script:Sub/resourceGroups/rg-twin/providers/Microsoft.Sql/servers/sql1/databases/db1")
                (Get-Ref -Kind 'ai-corpus' -Shape 'ai-content' -Container 'corpus')
                (Get-Ref -Kind 'blob-container' -Shape 'ai-content' -Container 'corpus2')
                (Get-Ref -Kind 'container-registry' -Shape 'files' -ResourceId "/subscriptions/$script:Sub/resourceGroups/rg-twin/providers/Microsoft.ContainerRegistry/registries/acr1")
            )
            $result = Invoke-Engine -Context (Get-TestContext -Ref $ref -Shape @('ai-content', 'database', 'files', 'vm-disk'))
            Assert-State -Result $result -State 'unavailable' -Reason 'no-restored-refs'
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'scans only the references in scope: the blob container of the account is scanned once, the other kinds are not touched' {
            Add-HappyScript
            $ref = @(
                (Get-Ref -Kind 'vm' -Shape 'vm-disk' -ResourceId "/subscriptions/$script:Sub/resourceGroups/rg-twin/providers/Microsoft.Compute/virtualMachines/vm1")
                (Get-Ref -Kind 'blob-container')
                (Get-Ref -Kind 'ai-corpus' -Shape 'ai-content' -Container 'corpus')
            )
            $result = Invoke-Engine -Context (Get-TestContext -Ref $ref -Shape @('ai-content', 'files', 'vm-disk'))
            Assert-State -Result $result -State 'complete'
            (Get-CallLine) -join ',' | Should -BeExactly 'sttwin01 GET settings,sttwin01 GET metrics,sttwin01 GET latest,sttwin01 POST start,sttwin01 GET latest,sttwin01 GET latest'
        }

        It 'treats a container-form id, an account-form id and ids in another case (the account, the resource group) as one account: one settings read, one scan' {
            Add-HappyScript
            $ref = @(
                (Get-Ref -Container 'c1')
                (Get-Ref -ResourceId (Get-AccountId))
                (Get-Ref -ResourceId "/subscriptions/$script:Sub/resourcegroups/rg-twin/providers/microsoft.storage/storageaccounts/STTWIN01/blobservices/default/containers/c9")
                (Get-Ref -ResourceId "/subscriptions/$script:Sub/resourceGroups/RG-TWIN/providers/Microsoft.Storage/storageAccounts/sttwin01/blobServices/default/containers/c8")
            )
            $result = Invoke-Engine -Context (Get-TestContext -Ref $ref)
            Assert-State -Result $result -State 'complete'
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'settings' }) | Should -HaveCount 1
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start' }) | Should -HaveCount 1
        }

        It 'scans the accounts one after the other, in the order of their names, and counts both' {
            Add-HappyScript -Account 'sttwin01'
            Add-HappyScript -Account 'sttwin02'
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Account 'sttwin02'), (Get-Ref -Account 'sttwin01')))
            Assert-State -Result $result -State 'complete'
            Assert-Scope -Result $result -Total 6 -Inspected 6
            $lines = Get-CallLine
            ($lines | Where-Object { $_ -match 'POST start' }) -join ',' | Should -BeExactly 'sttwin01 POST start,sttwin02 POST start'
            $firstOfSecond = [array]::IndexOf($lines, 'sttwin02 GET settings')
            $lastOfFirst = [array]::LastIndexOf($lines, 'sttwin01 GET latest')
            $firstOfSecond | Should -BeGreaterThan $lastOfFirst -Because 'the second account is read after the first scan ended'
        }

        It 'is unavailable(invalid-restored-ref), with no call, when the only reference has no usable resource id' {
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -ResourceId 'not-a-resource-id')))
            Assert-State -Result $result -State 'unavailable' -Reason 'invalid-restored-ref'
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'refuses a resource id with a character that az.cmd would damage, before any call: <Label>' -ForEach @(
            @{ Label = 'a parenthesis'; Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg(1)/providers/Microsoft.Storage/storageAccounts/sttwin01' }
            @{ Label = 'an ampersand'; Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg&x/providers/Microsoft.Storage/storageAccounts/sttwin01' }
            @{ Label = 'a queue of the account'; Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/sttwin01/queueServices/default/queues/q1' }
            @{ Label = 'a query string'; Id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-twin/providers/Microsoft.Storage/storageAccounts/sttwin01?x=1' }
        ) {
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -ResourceId $Id)))
            Assert-State -Result $result -State 'unavailable' -Reason 'invalid-restored-ref'
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'scans the usable reference and ends partial(invalid-restored-ref), counting the unusable one as failed, when only one of two ids is usable' {
            Add-HappyScript
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref), (Get-Ref -ResourceId 'not-a-resource-id')))
            Assert-State -Result $result -State 'partial' -Reason 'invalid-restored-ref'
            Assert-Scope -Result $result -Total 4 -Inspected 3 -Failed 1
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start' }) | Should -HaveCount 1
        }

        It 'refuses a reference whose container holds a control character or is too long, before any call: <Label>' -ForEach @(
            @{ Label = 'a line feed'; Container = "c1`n" }
            @{ Label = 'a tab'; Container = "c`t1" }
            @{ Label = 'a delete character'; Container = "c1`u{7F}" }
            @{ Label = 'more than 1024 characters'; Container = ('c' * 1025) }
        ) {
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -ResourceId (Get-AccountId) -Container $Container -Prefix 'a.txt')))
            Assert-State -Result $result -State 'unavailable' -Reason 'invalid-restored-ref'
            $script:Fake.Calls | Should -HaveCount 0
        }
    }

    Describe 'scan lifecycle' {

        It 'scans the account once from the base session and ends complete, polling the stable api-version at pollSeconds' {
            Add-HappyScript
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'complete'
            Assert-Scope -Result $result -Total 3 -Inspected 3
            $result.coverage.fraction | Should -Be 1
            $result.engine.id | Should -BeExactly 'defender-storage-scan'
            (Get-CallLine) -join ',' | Should -BeExactly 'sttwin01 GET settings,sttwin01 GET metrics,sttwin01 GET latest,sttwin01 POST start,sttwin01 GET latest,sttwin01 GET latest'
            ($script:Fake.Sleep -join ',') | Should -BeExactly '30000' -Because 'the first read after the start is at once and the next one waits pollSeconds'
        }

        It 'uses the stable api-version for the settings, the start and the reads, and the metrics api-version for the size' {
            Add-HappyScript
            $null = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            foreach ($call in @($script:Fake.Calls | Where-Object { $_.Operation -in @('settings', 'latest', 'start') })) { $call.Query | Should -BeExactly 'api-version=2025-06-01' }
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'metrics' })[0].Query | Should -BeExactly 'api-version=2018-01-01'
        }

        It 'sends the unfiltered start with no body and no parameters' {
            Add-HappyScript
            $null = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            $start = @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start' })
            $start | Should -HaveCount 1
            $start[0].Body | Should -BeNullOrEmpty
            $start[0].Parameter | Should -BeNullOrEmpty
        }

        It 'reads the size from the UsedCapacity metric of the last 24 hours, hourly average' {
            Add-HappyScript
            $null = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            $parameter = ConvertFrom-Json -InputObject (@($script:Fake.Calls | Where-Object { $_.Operation -ceq 'metrics' })[0].Parameter)
            $parameter.metricnames | Should -BeExactly 'UsedCapacity'
            $parameter.aggregation | Should -BeExactly 'Average'
            $parameter.interval | Should -BeExactly 'PT1H'
            $window = ([string]$parameter.timespan) -split '/'
            $start = [datetime]::ParseExact($window[0], 'yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
            $end = [datetime]::ParseExact($window[1], 'yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
            ($end - $start).TotalHours | Should -Be 24
            [Math]::Abs(([datetime]::UtcNow - $end).TotalMinutes) | Should -BeLessThan 5
        }

        It 'starts nothing and ends partial(scan-cap-exceeded) when the size is above maxScanGb' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'metrics' -Reply @(Get-AzReply -Body ([ordered]@{ value = @([ordered]@{ timeseries = @([ordered]@{ data = @([ordered]@{ average = 2000000000 }) }) }) }))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref))) -Override @{ maxScanGb = 1 }
            Assert-State -Result $result -State 'partial' -Reason 'scan-cap-exceeded'
            Assert-Scope -Result $result -Total 1 -Inspected 0 -Skipped 1
            $result.coverage.fraction | Should -Be 0
            @($script:Fake.Calls | Where-Object { $_.Method -ceq 'POST' }) | Should -HaveCount 0
            @(Get-FindingOf -Result $result -TitlePattern 'larger than the scan cap') | Should -HaveCount 1
        }

        It 'starts the scan when the size is exactly the cap, and not when it is one byte above (decimal gigabytes, as the size gate)' -ForEach @(
            @{ Bytes = 1000000000; Starts = $true }
            @{ Bytes = 1000000001; Starts = $false }
        ) {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'metrics' -Reply @(Get-AzReply -Body ([ordered]@{ value = @([ordered]@{ timeseries = @([ordered]@{ data = @([ordered]@{ average = $Bytes }) }) }) }))
            $null = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref))) -Override @{ maxScanGb = 1 }
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start' }).Count -gt 0 | Should -Be $Starts
        }

        It 'takes the largest hourly average of the window, not the last one, for the cap' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'metrics' -Reply @(Get-AzReply -Body ([ordered]@{ value = @([ordered]@{ timeseries = @([ordered]@{ data = @([ordered]@{ average = 100 }, [ordered]@{ average = 3000000000 }, [ordered]@{ average = 200 }) }) }) }))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref))) -Override @{ maxScanGb = 1 }
            Assert-State -Result $result -State 'partial' -Reason 'scan-cap-exceeded'
        }

        It 'starts nothing and ends partial(account-size-unknown) when the metric holds no value yet (a new account): <Label>' -ForEach @(
            @{ Label = 'no data point'; Body = [ordered]@{ value = @([ordered]@{ timeseries = @([ordered]@{ data = @() }) }) } }
            @{ Label = 'a point with no average'; Body = [ordered]@{ value = @([ordered]@{ timeseries = @([ordered]@{ data = @([ordered]@{ timeStamp = '2026-11-02T06:57:00Z' }) }) }) } }
            @{ Label = 'no series'; Body = [ordered]@{ value = @() } }
        ) {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'metrics' -Reply @(Get-AzReply -Body $Body)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'partial' -Reason 'account-size-unknown'
            @($script:Fake.Calls | Where-Object { $_.Method -ceq 'POST' }) | Should -HaveCount 0
        }

        It 'ends partial(account-size-unknown) when the size read fails (500), and unavailable(rbac) when it is denied (403)' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'metrics' -Reply @(Get-AzFailure -Status 500 -Code 'InternalServerError')
            Assert-State -Result (Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))) -State 'partial' -Reason 'account-size-unknown'
            Add-FakeReply -Account 'sttwin01' -Operation 'metrics' -Reply @(Get-AzFailure -Status 403 -Code 'AuthorizationFailed')
            $denied = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $denied -State 'unavailable' -Reason 'rbac'
            @(Get-FindingOf -Result $denied -TitlePattern 'Microsoft\.Insights/metrics/read') | Should -HaveCount 1
            @($script:Fake.Calls | Where-Object { $_.Method -ceq 'POST' }) | Should -HaveCount 0
        }

        It 'waits for a scan that is already running at pollSeconds, and starts ours only after it ended' {
            Add-HappyScript
            $running = Get-ScanReply -Name 'scan-latest-first.json' -ScanId '<guid-4>'
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @($running, $running, (Get-SyntheticReply 'synthetic-scan-latest-previous-scan.json'), (Get-BaseReply 'scan-latest-first.json'), (Get-BaseReply 'scan-latest-final.json'))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'complete'
            (Get-CallLine) -join ',' | Should -BeExactly 'sttwin01 GET settings,sttwin01 GET metrics,sttwin01 GET latest,sttwin01 GET latest,sttwin01 GET latest,sttwin01 POST start,sttwin01 GET latest,sttwin01 GET latest'
            ($script:Fake.Sleep -join ',') | Should -BeExactly '30000,30000,30000'
        }

        It 'waits until the deadline for a scan that does not end, starts nothing and is unavailable(scan-in-progress)' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @(Get-ScanReply -Name 'scan-latest-first.json' -ScanId '<guid-4>')
            $started = [datetime]::UtcNow
            $deadline = [datetime]::UtcNow.AddSeconds($script:DeadlineBudgetSeconds)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -DeadlineUtc $deadline)
            Assert-StoppedAtDeadline -Deadline $deadline
            Assert-State -Result $result -State 'unavailable' -Reason 'scan-in-progress'
            @($script:Fake.Calls | Where-Object { $_.Method -ceq 'POST' }) | Should -HaveCount 0
            ([datetime]::UtcNow - $started).TotalSeconds | Should -BeLessThan ($script:DeadlineBudgetSeconds + 8.5) -Because 'the engine does not wait the 30 seconds of the poll interval: the wait is cut at the deadline'
            foreach ($milliseconds in $script:Fake.Sleep) { $milliseconds | Should -BeLessOrEqual ($script:DeadlineBudgetSeconds * 1000) -Because 'a wait never goes past the deadline: it is the smaller of pollSeconds and what is left' }
        }

        It 'starts nothing and waits for nothing when the deadline has already passed, and is unavailable(timeout)' {
            Add-HappyScript
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-1)))
            Assert-State -Result $result -State 'unavailable' -Reason 'timeout'
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'waits and starts again when the start answers 409 (a scan began between the read and the start)' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'start' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'scan-start-conflict.error.json'), (Get-BaseReply 'scan-start-stable.json'))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'complete'
            (Get-CallLine) -join ',' | Should -BeExactly 'sttwin01 GET settings,sttwin01 GET metrics,sttwin01 GET latest,sttwin01 POST start,sttwin01 POST start,sttwin01 GET latest,sttwin01 GET latest'
            ($script:Fake.Sleep -join ',') | Should -BeExactly '30000,30000'
        }

        It 'is unavailable(scan-in-progress) when the start keeps answering 409 until the deadline' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'start' -Reply @(Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'scan-start-conflict.error.json')
            $deadline = [datetime]::UtcNow.AddSeconds($script:DeadlineBudgetSeconds)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -DeadlineUtc $deadline)
            Assert-StoppedAtDeadline -Deadline $deadline
            Assert-State -Result $result -State 'unavailable' -Reason 'scan-in-progress'
        }

        It 'is unavailable(rbac), naming the missing start action, when the start is denied (403)' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'start' -Reply @(Get-AzFailure -Status 403 -Code 'AuthorizationFailed')
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'rbac'
            @(Get-FindingOf -Result $result -TitlePattern 'Microsoft\.Security/defenderForStorageSettings/startMalwareScan/action') | Should -HaveCount 1
        }

        It 'is unavailable(scan-failed) when the start is refused or fails: <Label>' -ForEach @(
            @{ Label = '400'; Reply = @{ Status = 400; Code = 'BadRequest' } }
            @{ Label = '500'; Reply = @{ Status = 500; Code = 'InternalServerError' } }
        ) {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'start' -Reply @(Get-AzFailure -Status $Reply.Status -Code $Reply.Code)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'scan-failed'
            @(Get-FindingOf -Result $result -TitlePattern 'refused or failed') | Should -HaveCount 1
        }

        It 'is unavailable(scan-failed) when the start answer holds no scan id' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'start' -Reply @(Get-AzReply -Body ([pscustomobject]@{ scanStatus = 'Queued' }))
            Assert-State -Result (Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))) -State 'unavailable' -Reason 'scan-failed'
        }

        # An empty scan id never reaches the results query: the engine refuses it here, so the start is the place to pin it. No deadline
        # is waited for: a later start and a later read of latest both fail, so a missing guard ends in another finding and a second call
        # within a moment, and the default deadline of the context stays far away.
        It 'is unavailable(scan-failed), and starts no second scan, when the start answer holds a scan id that is empty or not a text: <Label>' -ForEach @(
            @{ Label = 'an empty text'; Value = '' }
            @{ Label = 'a number'; Value = 5 }
        ) {
            Add-HappyScript
            $failure = Get-AzFailure -Status 500 -Code 'InternalServerError'
            Add-FakeReply -Account 'sttwin01' -Operation 'start' -Reply @((Get-AzReply -Body ([pscustomobject]@{ scanId = $Value; scanStatus = 'Queued' })), $failure)
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), $failure)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'scan-failed'
            @(Get-FindingOf -Result $result -TitlePattern 'holds no scan id') | Should -HaveCount 1
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start' }) | Should -HaveCount 1 -Because 'a start answer without a usable scan id is not answered by starting again: every start is a scan, and a scan is billed per GB'
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'latest' }) | Should -HaveCount 1 -Because 'no scan was started, so there is no scan to read after the first look'
        }

        It 'keeps polling on the statuses Queued, WaitingForCompletion and InProgress, and finishes on Completed in any letter case' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @(
                (Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json')
                (Get-ScanReply -Name 'scan-latest-first.json' -Status 'Queued')
                (Get-SyntheticReply 'synthetic-scan-latest-status-in-progress.json')
                (Get-BaseReply 'scan-latest-first.json')
                (Get-ScanReply -Name 'scan-latest-final.json' -Status 'COMPLETED')
            )
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'complete'
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'latest' }) | Should -HaveCount 5
        }

        It 'is unavailable(scan-failed) when the scan ends as <Status>, and says so, with the numbers of the summary never read as a verdict' -ForEach $script:StatusRow {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-ScanReply -Name 'scan-latest-final.json' -Status $Status))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'scan-failed'
            @(Get-FindingOf -Result $result -TitlePattern ('reported the scan as ' + $Status)) | Should -HaveCount 1
        }

        It 'reads the synthetic Failed status the same way' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-final-status-failed.json'))
            Assert-State -Result (Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))) -State 'unavailable' -Reason 'scan-failed'
        }

        It 'puts only letters, digits, spaces, underscores and hyphens of the status into the finding of a failed scan, at most 32 of them' {
            Add-HappyScript
            $status = "Failed: <b>x</b>`n" + ('y' * 50)
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-ScanReply -Name 'scan-latest-final.json' -Status $status))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'scan-failed'
            $finding = @(Get-FindingOf -Result $result -TitlePattern 'reported the scan as')
            $finding | Should -HaveCount 1
            $finding[0].title | Should -Match '^Defender for Storage reported the scan as [A-Za-z0-9 _-]{1,32}$'
        }

        It 'keeps polling while latest still shows another scan, and finishes on its own scan id' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @(
                (Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json')
                (Get-SyntheticReply 'synthetic-scan-latest-previous-scan.json')
                (Get-BaseReply 'scan-latest-first.json')
                (Get-BaseReply 'scan-latest-final.json')
            )
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'complete'
            Assert-Scope -Result $result -Total 3 -Inspected 3
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'latest' }) | Should -HaveCount 4
        }

        It 'is unavailable(scan-failed) when a read of the scan fails while polling (500), and unavailable(rbac) when it is denied (403)' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-AzFailure -Status 500 -Code 'InternalServerError'))
            $failed = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $failed -State 'unavailable' -Reason 'scan-failed'
            @(Get-FindingOf -Result $failed -TitlePattern 'scan state could not be read') | Should -HaveCount 1
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-AzFailure -Status 403 -Code 'AuthorizationFailed'))
            Assert-State -Result (Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))) -State 'unavailable' -Reason 'rbac'
        }

        It 'is unavailable(scan-failed), and not a first scan, when the first read of latest answers 404 with a code other than ScanNotFound' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @(Get-AzFailure -Status 404 -Code 'ResourceNotFound')
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'scan-failed'
            @($script:Fake.Calls | Where-Object { $_.Method -ceq 'POST' }) | Should -HaveCount 0
            @(Get-FindingOf -Result $result -TitlePattern 'scan state could not be read \(HTTP 404\)') | Should -HaveCount 1
        }

        It 'is unavailable(timeout), with the numbers so far as information only, when the deadline passes while the scan runs' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-BaseReply 'scan-latest-first.json'))
            $deadline = [datetime]::UtcNow.AddSeconds($script:DeadlineBudgetSeconds)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -DeadlineUtc $deadline)
            Assert-StoppedAtDeadline -Deadline $deadline
            Assert-State -Result $result -State 'unavailable' -Reason 'timeout'
            $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
            (Get-FindingOf -Result $result -TitlePattern 'did not finish before the deadline')[0].title | Should -Match 'scanned so far: 3, not final'
        }

        It 'ends partial(timeout) with the numbers of the first account when the second account does not finish before the deadline' {
            Add-HappyScript -Account 'sttwin01'
            Add-HappyScript -Account 'sttwin02'
            Add-FakeReply -Account 'sttwin02' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-BaseReply 'scan-latest-first.json'))
            $deadline = [datetime]::UtcNow.AddSeconds($script:DeadlineBudgetSeconds)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Account 'sttwin01'), (Get-Ref -Account 'sttwin02')) -DeadlineUtc $deadline)
            Assert-StoppedAtDeadline -Deadline $deadline
            Assert-State -Result $result -State 'partial' -Reason 'timeout'
            Assert-Scope -Result $result -Total 4 -Inspected 3 -Failed 1
        }

        It 'runs without a context deadline, taking the deadline of options.timeoutMinutes' {
            Add-HappyScript
            $context = Get-TestContext -Ref @((Get-Ref))
            $context.PSObject.Properties.Remove('DeadlineUtc')
            Assert-State -Result (Invoke-Engine -Context $context) -State 'complete'
        }
    }

    Describe 'scan filters' {

        It 'scans a reference that names one blob with the measured filter on the preview api-version, both members Exact and the case kept' {
            Add-FilteredScript
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Container 'scan-samples' -Prefix 'Clean/Report.TXT')))
            Assert-State -Result $result -State 'complete'
            Assert-Scope -Result $result -Total 1 -Inspected 1
            (Get-CallLine) -join ',' | Should -BeExactly 'sttwin01 GET settings,sttwin01 GET latest,sttwin01 POST start-filtered,sttwin01 GET latest,sttwin01 GET latest'
            $start = @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start-filtered' })
            $start[0].Query | Should -BeExactly 'api-version=2026-01-01-preview'
            $body = ConvertFrom-Json -InputObject $start[0].Body
            $body.properties.filters.blobs.container.value | Should -BeExactly 'scan-samples'
            $body.properties.filters.blobs.container.match | Should -BeExactly 'Exact'
            $body.properties.filters.blobs.blob.value | Should -BeExactly 'Clean/Report.TXT'
            $body.properties.filters.blobs.blob.match | Should -BeExactly 'Exact'
            @(Get-FindingOf -Result $result -TitlePattern 'whole storage account') | Should -HaveCount 0 -Because 'a filtered scan covers the blob that the reference names'
        }

        It 'reads the filtered scan with the stable api-version and makes no size check for it (the cap belongs to the unfiltered start)' {
            Add-FilteredScript
            $null = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Container 'c1' -Prefix 'a.txt')))
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'metrics' }) | Should -HaveCount 0
            foreach ($call in @($script:Fake.Calls | Where-Object { $_.Operation -in @('settings', 'latest') })) { $call.Query | Should -BeExactly 'api-version=2025-06-01' }
        }

        It 'is unavailable(scan-failed) and never falls back to an unfiltered scan when the filtered start is refused (400)' {
            Add-HappyScript
            Add-FilteredScript
            Add-FakeReply -Account 'sttwin01' -Operation 'start-filtered' -Reply @(Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'scan-start-filtered-properties-filters-blobs.error.json')
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Container 'c1' -Prefix 'a.txt')))
            Assert-State -Result $result -State 'unavailable' -Reason 'scan-failed'
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start' }) | Should -HaveCount 0 -Because 'an unfiltered start is a scan of the whole account, which the reference did not ask for'
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'metrics' }) | Should -HaveCount 0
            @($script:Fake.Calls | Where-Object { $_.Method -ceq 'POST' }) | Should -HaveCount 1
        }

        It 'scans the whole account once, with one information finding, for a reference that does not name one blob: <Label>' -ForEach $script:WholeAccountRow {
            Add-HappyScript
            $arguments = @{}
            if ($null -ne $Container) { $arguments['Container'] = $Container }
            if ($null -ne $Prefix) { $arguments['Prefix'] = $Prefix }
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref @arguments)))
            Assert-State -Result $result -State 'complete'
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start-filtered' }) | Should -HaveCount 0
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start' }) | Should -HaveCount 1
            $whole = @(Get-FindingOf -Result $result -TitlePattern 'whole storage account')
            $whole | Should -HaveCount 1
            $whole[0].severity | Should -BeExactly 'info'
            $whole[0].resourceRef | Should -BeExactly (Get-AccountId)
        }

        It 'scans the whole account, never a filtered blob, for a prefix that cannot be a blob name: <Label>' -ForEach @(
            @{ Label = 'a line feed'; Prefix = "a`nb" }
            @{ Label = 'a tab'; Prefix = "a`tb" }
            @{ Label = 'a delete character'; Prefix = "a`u{7F}b" }
            @{ Label = 'more than 1024 characters'; Prefix = ('a' * 1025) }
        ) {
            Add-HappyScript
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Container 'c1' -Prefix $Prefix)))
            Assert-State -Result $result -State 'complete'
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start-filtered' }) | Should -HaveCount 0
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start' }) | Should -HaveCount 1
            @(Get-FindingOf -Result $result -TitlePattern 'whole storage account') | Should -HaveCount 1
        }

        It 'filters a blob name of exactly 1024 characters, the longest that the documentation allows' {
            Add-FilteredScript
            $name = 'a' * 1024
            $null = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Container 'c1' -Prefix $name)))
            $start = @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start-filtered' })
            $start | Should -HaveCount 1
            (ConvertFrom-Json -InputObject $start[0].Body).properties.filters.blobs.blob.value | Should -BeExactly $name
        }

        It 'keeps two references that differ only in the case of the blob name as two blobs, and scans each of them once, in ordinal order' {
            Add-FilteredScript
            $ref = @((Get-Ref -Container 'c1' -Prefix 'report.TXT'), (Get-Ref -Container 'c1' -Prefix 'Report.txt'), (Get-Ref -Container 'c1' -Prefix 'Report.txt'))
            $result = Invoke-Engine -Context (Get-TestContext -Ref $ref)
            Assert-State -Result $result -State 'complete'
            $start = @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start-filtered' })
            (@($start | ForEach-Object { (ConvertFrom-Json -InputObject $_.Body).properties.filters.blobs.blob.value }) -join ',') | Should -BeExactly 'Report.txt,report.TXT'
        }

        It 'names the preview api-version as a source only when a filtered scan ran, and the stable one always' {
            Add-HappyScript
            $unfiltered = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            (@($unfiltered.engine.sources) -join ',') | Should -BeExactly 'defender-for-storage-api-2025-06-01'
            Add-FilteredScript
            $filtered = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Container 'c1' -Prefix 'a.txt')))
            (@($filtered.engine.sources) -join ',') | Should -BeExactly 'defender-for-storage-api-2025-06-01,defender-for-storage-api-2026-01-01-preview'
        }

        It 'scans the whole account once, not once per reference, when several references of it do not name a blob' {
            Add-HappyScript
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Container 'c1'), (Get-Ref -Container 'c2' -Prefix 'dir/'), (Get-Ref)))
            Assert-State -Result $result -State 'complete'
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start' }) | Should -HaveCount 1
            @(Get-FindingOf -Result $result -TitlePattern 'whole storage account') | Should -HaveCount 1
        }

        It 'scans the named blob first and the whole account after it, when one account has both kinds of reference, and adds the counts' {
            $filteredFinal = Get-BaseReply 'scan-latest-filtered-properties-filters-blobs-container-blob-final.json'
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(Get-BaseReply 'settings.json')
            Add-FakeReply -Account 'sttwin01' -Operation 'metrics' -Reply @(Get-BaseReply 'account-size.json')
            Add-FakeReply -Account 'sttwin01' -Operation 'start-filtered' -Reply @(Get-BaseReply 'scan-start-filtered-properties-filters-blobs-container-blob.json')
            Add-FakeReply -Account 'sttwin01' -Operation 'start' -Reply @(Get-BaseReply 'scan-start-stable.json')
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @(
                (Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json')
                (Get-BaseReply 'scan-latest-filtered-properties-filters-blobs-container-blob-first.json')
                $filteredFinal
                $filteredFinal
                (Get-BaseReply 'scan-latest-first.json')
                (Get-BaseReply 'scan-latest-final.json')
            )
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Container 'c1'), (Get-Ref -Container 'c2' -Prefix 'one.txt')))
            Assert-State -Result $result -State 'complete'
            Assert-Scope -Result $result -Total 4 -Inspected 4
            (Get-CallLine) -join ',' | Should -BeExactly 'sttwin01 GET settings,sttwin01 GET latest,sttwin01 POST start-filtered,sttwin01 GET latest,sttwin01 GET latest,sttwin01 GET metrics,sttwin01 GET latest,sttwin01 POST start,sttwin01 GET latest,sttwin01 GET latest'
        }

        It 'is unavailable(no-objects-matched), never complete, when the filtered scan matched no object' {
            Add-FilteredScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-filtered-final-empty.json'))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Container 'c1' -Prefix 'docs')))
            Assert-State -Result $result -State 'unavailable' -Reason 'no-objects-matched'
            @(Get-FindingOf -Result $result -TitlePattern 'No objects matched') | Should -HaveCount 1
        }

        It 'never filters a file share: it is scanned with the account, and reported as unverified, as one skipped unit' {
            Add-HappyScript
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Kind 'file-share' -Container 'share1' -Prefix 'a.txt')))
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start-filtered' }) | Should -HaveCount 0
            Assert-State -Result $result -State 'partial' -Reason 'file-share-unverified'
            Assert-Scope -Result $result -Total 4 -Inspected 3 -Skipped 1
            @(Get-FindingOf -Result $result -TitlePattern '1 file share reference\(s\) are not verified') | Should -HaveCount 1
        }

        It 'counts one skipped unit for each distinct file share of the account, and scans the account once next to a blob container' {
            Add-HappyScript
            $ref = @(
                (Get-Ref -Kind 'file-share' -ResourceId ((Get-AccountId) + '/fileServices/default/shares/s1'))
                (Get-Ref -Kind 'file-share' -ResourceId ((Get-AccountId) + '/fileServices/default/shares/s2'))
                (Get-Ref -Kind 'file-share' -ResourceId ((Get-AccountId) + '/fileServices/default/shares/S2'))
                (Get-Ref -Container 'c1')
            )
            $result = Invoke-Engine -Context (Get-TestContext -Ref $ref)
            Assert-State -Result $result -State 'partial' -Reason 'file-share-unverified'
            Assert-Scope -Result $result -Total 5 -Inspected 3 -Skipped 2
            @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'start' }) | Should -HaveCount 1
        }
    }

    Describe 'coverage' {

        It 'counts total = scanned + skipped + failed and inspected = scanned, from the scan summary, with the unit objects' {
            Add-HappyScript
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'complete'
            Assert-Scope -Result $result -Total 3 -Inspected 3
        }

        It 'ends partial(skipped-objects) with a fraction of three quarters when one object was skipped' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-final-skipped.json'))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'partial' -Reason 'skipped-objects'
            Assert-Scope -Result $result -Total 4 -Inspected 3 -Skipped 1
            $result.coverage.fraction | Should -Be 0.75
        }

        It 'ends partial(failed-objects) when one object failed to scan' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-final-failed.json'))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'partial' -Reason 'failed-objects'
            Assert-Scope -Result $result -Total 4 -Inspected 3 -Failed 1
        }

        It 'is never complete with <Skipped> skipped and <Failed> failed objects, whichever way totalBlobsScanned counts them' -ForEach $script:SkipFailRow {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-ScanReply -Name 'scan-latest-final.json' -Blob @{ skippedBlobsCount = $Skipped; failedBlobsCount = $Failed }))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly $(if ($Skipped -gt 0) { 'skipped-objects' } else { 'failed-objects' })
            Assert-Scope -Result $result -Total (3 + $Skipped + $Failed) -Inspected 3 -Skipped $Skipped -Failed $Failed
            $result.coverage.fraction | Should -BeLessThan 1
        }

        It 'is unavailable(no-objects-matched), never complete, when the scan scanned no object at all' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-ScanReply -Name 'scan-latest-final.json' -Blob @{ totalBlobsScanned = 0; scannedBlobsInGB = 0 }))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'no-objects-matched'
        }

        It 'is unavailable(summary-unreadable) when a count of the summary is missing or not a whole number: <Label>' -ForEach $script:SummaryEditRow {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-EditedScanReply -Name 'scan-latest-final.json' -Edit $Edit))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'summary-unreadable'
        }

        It 'reads an answer that carries its members in a properties wrapper (the documented form) as it reads the flat one' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'start' -Reply @((Get-AzReply -Body ([pscustomobject]@{ properties = [pscustomobject]@{ scanId = '<guid-5>'; scanStatus = 'Queued' } })))
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-final-wrapped.json'))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'complete'
            Assert-Scope -Result $result -Total 3 -Inspected 3
        }

        It 'ends partial(<Reason>) with the counts of the account that finished when another account fails or is not scanned' -ForEach @(
            @{ Reason = 'scan-failed'; Second = @{ Operation = 'start'; Status = 500 } }
            @{ Reason = 'rbac'; Second = @{ Operation = 'start'; Status = 403 } }
        ) {
            Add-HappyScript -Account 'sttwin01'
            Add-HappyScript -Account 'sttwin02'
            Add-FakeReply -Account 'sttwin02' -Operation $Second.Operation -Reply @(Get-AzFailure -Status $Second.Status -Code 'Failure')
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Account 'sttwin01'), (Get-Ref -Account 'sttwin02')))
            Assert-State -Result $result -State 'partial' -Reason $Reason
            Assert-Scope -Result $result -Total 4 -Inspected 3 -Failed 1
        }

        It 'ends partial(scan-cap-exceeded), counting the account that was not scanned as skipped, when the other account finished' {
            Add-HappyScript -Account 'sttwin01'
            Add-HappyScript -Account 'sttwin02'
            Add-FakeReply -Account 'sttwin02' -Operation 'metrics' -Reply @(Get-AzReply -Body ([ordered]@{ value = @([ordered]@{ timeseries = @([ordered]@{ data = @([ordered]@{ average = 900000000000 }) }) }) }))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Account 'sttwin01'), (Get-Ref -Account 'sttwin02')))
            Assert-State -Result $result -State 'partial' -Reason 'scan-cap-exceeded'
            Assert-Scope -Result $result -Total 4 -Inspected 3 -Skipped 1
        }

        It 'is unavailable with the first reason when no account finished and they failed for different reasons' {
            Add-HappyScript -Account 'sttwin01'
            Add-HappyScript -Account 'sttwin02'
            Add-FakeReply -Account 'sttwin01' -Operation 'start' -Reply @(Get-AzFailure -Status 500 -Code 'Failure')
            Add-FakeReply -Account 'sttwin02' -Operation 'start' -Reply @(Get-AzFailure -Status 403 -Code 'AuthorizationFailed')
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Account 'sttwin01'), (Get-Ref -Account 'sttwin02')))
            Assert-State -Result $result -State 'unavailable' -Reason 'scan-failed'
        }

        It 'reports a defender-plan that is off as unavailable(defender-plan) with an information finding, calls nothing but reads, and never sets the plan' -ForEach @(
            @{ Label = 'the account setting is off'; IsEnabled = $false; OnUpload = $true }
            @{ Label = 'on-upload scanning is off'; IsEnabled = $true; OnUpload = $false }
        ) {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(Get-SettingsReply -IsEnabled $IsEnabled -OnUpload $OnUpload)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'defender-plan'
            $off = @(Get-FindingOf -Result $result -TitlePattern 'scanning is off')
            $off | Should -HaveCount 1
            $off[0].severity | Should -BeExactly 'info'
            $off[0].resourceRef | Should -BeExactly (Get-AccountId)
            (Get-CallLine) -join ',' | Should -BeExactly 'sttwin01 GET settings'
        }

        It 'reports a settings answer that holds no usable switch as unavailable(defender-plan) and says that the setting could not be read, never that it is off: <Label>' -ForEach @(
            @{ Label = 'no member'; Body = [pscustomobject]@{ name = 'current' } }
            @{ Label = 'a text where a switch belongs'; Body = [pscustomobject]@{ properties = [pscustomobject]@{ isEnabled = 'true'; malwareScanning = [pscustomobject]@{ onUpload = [pscustomobject]@{ isEnabled = 'true' } } } } }
        ) {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(Get-AzReply -Body $Body)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'defender-plan'
            @(Get-FindingOf -Result $result -TitlePattern 'holds no switch for the plan') | Should -HaveCount 1
            @(Get-FindingOf -Result $result -TitlePattern 'scanning is off') | Should -HaveCount 0
        }

        It 'is unavailable(rbac), naming the settings read, when the settings read is denied (403) in the run' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(Get-AzFailure -Status 403 -Code 'AuthorizationFailed')
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'rbac'
            @(Get-FindingOf -Result $result -TitlePattern 'Microsoft\.Security/defenderForStorageSettings/read') | Should -HaveCount 1
        }
    }

    Describe 'findings and per-object evidence' {

        It 'reports a malicious count above zero as one critical malware finding of the scan, with counts only, and still ends complete' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-final-malicious.json'))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'complete'
            $malware = @(Get-FindingOf -Result $result -Severity 'critical' -Category 'malware')
            $malware | Should -HaveCount 1
            $malware[0].title | Should -Match '2 malicious'
            $malware[0].resourceRef | Should -BeExactly (Get-AccountId)
            $malware[0].evidenceRef | Should -BeExactly 'malwareScans/<guid-5>'
        }

        It 'adds a malicious count that sits outside the blobs part of the summary (a files part), so that no malicious count is lost' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-final-files-malicious.json'))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            $malware = @(Get-FindingOf -Result $result -Severity 'critical' -Category 'malware')
            $malware | Should -HaveCount 1
            $malware[0].title | Should -Match '1 malicious'
        }

        It 'reports no malware finding for a clean scan, and no finding above information' {
            Add-HappyScript
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            @(Get-FindingOf -Result $result -Category 'malware') | Should -HaveCount 0
            @($result.findings | Where-Object { $_.severity -cne 'info' }) | Should -HaveCount 0
        }

        It 'carries counts and pointers only: no blob name, no host, no raw member of the answer and no token in the result' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-final-malicious.json'))
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 3 -NotClean 0)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Container 'secret-container')) -WithWorkspace)
            $json = ConvertTo-Json -InputObject $result -Depth 20
            foreach ($forbidden in @('scanSummary', 'scannedBlobsInGB', 'estimatedScanCostUSD', 'ScannedObjectUri', 'ScanResultDetails', 'https://', 'Bearer', 'secret-container')) {
                $json.Contains($forbidden) | Should -BeFalse -Because "the result must not hold '$forbidden'"
            }
        }

        It 'reads no results table and says so, with an information finding, when the context holds no workspace' {
            Add-HappyScript
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            @($script:Fake.Calls | Where-Object { $_.Operation -like 'query-*' -or $_.Operation -ceq 'workspace' }) | Should -HaveCount 0
            @(Get-FindingOf -Result $result -Severity 'info' -TitlePattern 'no Log Analytics workspace') | Should -HaveCount 1
        }

        It 'reads the results table once, after the scan, with a count of its rows, and keeps the pointer to it' {
            Add-HappyScript
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 3 -NotClean 0)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            Assert-State -Result $result -State 'complete'
            (Get-CallLine) -join ',' | Should -BeExactly 'sttwin01 GET settings,sttwin01 GET metrics,sttwin01 GET latest,sttwin01 POST start,sttwin01 GET latest,sttwin01 GET latest,* GET workspace,* POST query-count'
            @($result.evidence.queryIds) -join ',' | Should -BeExactly 'StorageMalwareScanningResults:<guid-5>'
            @(Get-FindingOf -Result $result -TitlePattern 'Evidence pending') | Should -HaveCount 0
            @(Get-FindingOf -Result $result -TitlePattern 'no Log Analytics workspace') | Should -HaveCount 0
        }

        It 'filters both queries on the scan id and projects no detail column' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-final-malicious.json'))
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 3 -NotClean 2)
            Add-FakeReply -Account '*' -Operation 'query-rows' -Reply @(Get-ResultsReply -Row @())
            $null = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace) -Override @{ maxFindings = 7 }
            $count = ConvertFrom-Json -InputObject (@($script:Fake.Calls | Where-Object { $_.Operation -ceq 'query-count' })[0].Body)
            $rows = ConvertFrom-Json -InputObject (@($script:Fake.Calls | Where-Object { $_.Operation -ceq 'query-rows' })[0].Body)
            foreach ($query in @($count, $rows)) {
                $query.query | Should -Match '^StorageMalwareScanningResults\b'
                $query.query | Should -Match "AggregatedScanId == '<guid-5>'"
                $query.query | Should -Not -Match 'ScanResultDetails'
                $query.timespan | Should -BeExactly 'PT6H'
            }
            $count.query | Should -Match 'summarize'
            $rows.query | Should -Match 'project ScanResultType, ScannedObjectUri'
            $rows.query | Should -Match 'take 8$' -Because 'one row more than maxFindings, so that a longer list is known'
        }

        It 'writes the scan id into the query as an escaped literal: a quote and a backslash cannot leave it' {
            $scanId = 'a''b\c'
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'start' -Reply @(Get-AzReply -Body ([pscustomobject]@{ scanId = $scanId; scanStatus = 'Queued' }))
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-ScanReply -Name 'scan-latest-final.json' -ScanId $scanId))
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 3 -NotClean 0)
            $null = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            $query = (ConvertFrom-Json -InputObject (@($script:Fake.Calls | Where-Object { $_.Operation -ceq 'query-count' })[0].Body)).query
            $query | Should -Match ([regex]::Escape("AggregatedScanId == 'a\'b\\c'"))
        }

        It 'builds no query from a scan id that holds a control character, and says that the results could not be read' {
            $scanId = "a`nb"
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'start' -Reply @(Get-AzReply -Body ([pscustomobject]@{ scanId = $scanId; scanStatus = 'Queued' }))
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-ScanReply -Name 'scan-latest-final.json' -ScanId $scanId))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            Assert-State -Result $result -State 'complete'
            @($script:Fake.Calls | Where-Object { $_.Operation -like 'query-*' }) | Should -HaveCount 0
            @(Get-FindingOf -Result $result -TitlePattern 'results could not be read') | Should -HaveCount 1
        }

        # The literal rule has three parts: an id of at most 128 characters, no control character (0x00 to 0x1F and 0x7F), and a quote and
        # a backslash written with a backslash. The length is measured on the id, not on the escaped literal. The expected literal of
        # each row is written out here, so that the test does not repeat the way that the engine escapes.
        It 'sends the results query for a scan id of exactly 128 characters, with the whole id in the literal, escaped as the engine escapes it: <Label>' -ForEach @(
            @{ Label = 'a plain id'; Id = ('a' * 128); Literal = ('a' * 128) }
            @{ Label = 'an id with a quote and a backslash, so that its literal is longer than 128 characters'; Id = ("a'b\c" + ('x' * 123)); Literal = ("a\'b\\c" + ('x' * 123)) }
            @{ Label = 'an id with a space (0x20) and a tilde (0x7E), the printable neighbours of the control characters'; Id = (('x' * 63) + ' ~' + ('x' * 63)); Literal = (('x' * 63) + ' ~' + ('x' * 63)) }
        ) {
            $Id.Length | Should -Be 128 -Because 'the row holds the longest scan id that the engine accepts'
            Add-ScanIdScript -ScanId $Id
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 3 -NotClean 0)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            Assert-State -Result $result -State 'complete'
            $count = @($script:Fake.Calls | Where-Object { $_.Operation -ceq 'query-count' })
            $count | Should -HaveCount 1 -Because 'an id at the limit is not over it, so its results are read'
            (ConvertFrom-Json -InputObject $count[0].Body).query | Should -Match ([regex]::Escape("where AggregatedScanId == '$Literal' | summarize"))
            @($result.evidence.queryIds) -join ',' | Should -BeExactly ('StorageMalwareScanningResults:' + $Id)
            @(Get-FindingOf -Result $result -TitlePattern 'results could not be read') | Should -HaveCount 0
        }

        It 'sends no results query for a scan id that may not become a literal, says that the per-object results could not be read, and keeps the coverage of the summary: <Label>' -ForEach @(
            @{ Label = '129 characters, one more than the limit'; Id = ('a' * 129) }
            @{ Label = 'a NUL (0x00) between two letters'; Id = ('a' + [string][char]0x00 + 'b') }
            @{ Label = 'the unit separator (0x1F) between two letters'; Id = ('a' + [string][char]0x1F + 'b') }
            @{ Label = 'the delete character (0x7F) between two letters'; Id = ('a' + [string][char]0x7F + 'b') }
        ) {
            Add-ScanIdScript -ScanId $Id
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            @($script:Fake.Calls | Where-Object { $_.Operation -like 'query-*' -or $_.Operation -ceq 'workspace' }) | Should -HaveCount 0 -Because 'no query is built from a scan id that is refused, and the workspace is not read for it either'
            Assert-State -Result $result -State 'complete'
            Assert-Scope -Result $result -Total 3 -Inspected 3
            $unreadable = @($result.findings | Where-Object { $_.title -ceq 'The per-object results could not be read; the verdict rests on the scan summary' })
            $unreadable | Should -HaveCount 1
            $unreadable[0].severity | Should -BeExactly 'info'
            $unreadable[0].resourceRef | Should -BeExactly (Get-AccountId)
            @(Get-FindingOf -Result $result -TitlePattern 'Evidence pending') | Should -HaveCount 0
            @($result.findings | Where-Object { $_.severity -cne 'info' }) | Should -HaveCount 0
        }

        It 'lists each malicious object as a critical finding with the container and blob as the pointer, from the table, next to the finding of the scan' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-final-malicious.json'))
            $table = ConvertFrom-Json -InputObject (Read-FixtureText -Folder $script:SliceDir -Name 'synthetic-results-table-malicious.json')
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 3 -NotClean 2)
            Add-FakeReply -Account '*' -Operation 'query-rows' -Reply @(Get-ResultsReply -Row @($table.rows | Where-Object { $_.ScanResultType -cne 'No threats found' }))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            Assert-State -Result $result -State 'complete'
            $critical = @(Get-FindingOf -Result $result -Severity 'critical' -Category 'malware')
            $critical | Should -HaveCount 3 -Because 'one for the scan and one for each of the two objects'
            $perObject = @($critical | Where-Object { $_.title -match 'Malicious object' })
            $perObject | Should -HaveCount 2
            (@($perObject.resourceRef | Sort-Object) -join ',') | Should -BeExactly '<name-5>/clean.json,<name-5>/notes.csv'
            foreach ($finding in $perObject) { $finding.evidenceRef | Should -BeExactly 'StorageMalwareScanningResults/<guid-5>' }
        }

        It 'keeps only the container and the blob of an object uri in a finding: no host, no query string, no fragment' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-final-malicious.json'))
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 3 -NotClean 1)
            Add-FakeReply -Account '*' -Operation 'query-rows' -Reply @(Get-ResultsReply -Row @([pscustomobject]@{ ScanResultType = 'Malicious'; ScannedObjectUri = 'https://<host-2>/<name-5>/dir/file.bin?x=1#part' }))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            $perObject = @(Get-FindingOf -Result $result -Severity 'critical' -TitlePattern 'Malicious object')
            $perObject | Should -HaveCount 1
            $perObject[0].resourceRef | Should -BeExactly '<name-5>/dir/file.bin'
        }

        It 'lists at most maxFindings objects and sums up the rest in one information finding' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-final-malicious.json'))
            $table = ConvertFrom-Json -InputObject (Read-FixtureText -Folder $script:SliceDir -Name 'synthetic-results-table-malicious.json')
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 3 -NotClean 2)
            Add-FakeReply -Account '*' -Operation 'query-rows' -Reply @(Get-ResultsReply -Row @($table.rows | Where-Object { $_.ScanResultType -cne 'No threats found' }))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace) -Override @{ maxFindings = 1 }
            @(Get-FindingOf -Result $result -Severity 'critical' -TitlePattern 'Malicious object') | Should -HaveCount 1
            $more = @(Get-FindingOf -Result $result -Severity 'info' -TitlePattern 'More threat results')
            $more | Should -HaveCount 1
            @(Get-FindingOf -Result $result -Severity 'critical' -Category 'malware') | Should -HaveCount 2 -Because 'the finding of the scan itself stays'
        }

        It 'says evidence is pending, with the counts of the summary, when the table holds fewer rows than the summary counted' {
            Add-HappyScript
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 1 -NotClean 0)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            Assert-State -Result $result -State 'complete' -Reason $null
            Assert-Scope -Result $result -Total 3 -Inspected 3
            $pending = @(Get-FindingOf -Result $result -Severity 'info' -TitlePattern 'Evidence pending')
            $pending | Should -HaveCount 1
            $pending[0].title | Should -Match '1 of 3'
        }

        It 'never reads a missing row as a clean object: the malicious count of the summary stands when no row is readable yet' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-final-malicious.json'))
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 0 -NotClean 0)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            @(Get-FindingOf -Result $result -Severity 'critical' -Category 'malware') | Should -HaveCount 1
            @(Get-FindingOf -Result $result -TitlePattern 'Evidence pending') | Should -HaveCount 1
        }

        It 'trusts a malicious row over a clean summary: the object is reported, and the result is not made cleaner by the summary' {
            Add-HappyScript
            $table = ConvertFrom-Json -InputObject (Read-FixtureText -Folder $script:SliceDir -Name 'synthetic-results-table-malicious.json')
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 3 -NotClean 1)
            Add-FakeReply -Account '*' -Operation 'query-rows' -Reply @(Get-ResultsReply -Row @(@($table.rows | Where-Object { $_.ScanResultType -cne 'No threats found' })[0]))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            $critical = @(Get-FindingOf -Result $result -Severity 'critical' -Category 'malware')
            $critical | Should -HaveCount 1
            $critical[0].resourceRef | Should -BeExactly '<name-5>/notes.csv'
        }

        It 'does not read a clean row of either spelling as a threat: <Type>' -ForEach @(
            @{ Type = 'No threats found' }
            @{ Type = 'No Threat Found' }
        ) {
            Add-HappyScript
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 3 -NotClean 1)
            Add-FakeReply -Account '*' -Operation 'query-rows' -Reply @(Get-ResultsReply -Row @([pscustomobject]@{ ScanResultType = $Type; ScannedObjectUri = 'https://<host-2>/<name-5>/<name-6>' }))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            @(Get-FindingOf -Result $result -Category 'malware') | Should -HaveCount 0
            @(Get-FindingOf -Result $result -TitlePattern 'neither clean nor a threat') | Should -HaveCount 0
        }

        It 'reports a result type that is neither clean nor a threat in one information finding, not as malware' {
            Add-HappyScript
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 3 -NotClean 1)
            Add-FakeReply -Account '*' -Operation 'query-rows' -Reply @(Get-ResultsReply -Row @([pscustomobject]@{ ScanResultType = 'Unscannable'; ScannedObjectUri = 'https://<host-2>/<name-5>/<name-6>' }))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            @(Get-FindingOf -Result $result -Category 'malware') | Should -HaveCount 0
            $other = @(Get-FindingOf -Result $result -Severity 'info' -TitlePattern 'neither clean nor a threat')
            $other | Should -HaveCount 1
        }

        It 'says that the results table is not configured when it does not exist (TableNotFound), and ends complete from the summary' {
            Add-HappyScript
            $missing = Get-AzFailureOfFixture -Folder $script:WrapperDir -Name 'missing-table-probe.error.json'
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @($missing)
            Add-FakeReply -Account '*' -Operation 'query-probe' -Reply @($missing)
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            Assert-State -Result $result -State 'complete'
            @(Get-FindingOf -Result $result -Severity 'info' -TitlePattern 'results table is not configured') | Should -HaveCount 1
        }

        It 'says that the results could not be read when the query fails for another reason (500), and ends complete from the summary' {
            Add-HappyScript
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-AzFailure -Status 500 -Code 'InternalServerError')
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            Assert-State -Result $result -State 'complete'
            @(Get-FindingOf -Result $result -Severity 'info' -TitlePattern 'results could not be read') | Should -HaveCount 1
        }

        It 'says that the results could not be read when the workspace id of the context is not a workspace resource id' {
            Add-HappyScript
            $context = Get-TestContext -Ref @((Get-Ref))
            $context.WorkspaceResourceId = 'not-a-workspace'
            $result = Invoke-Engine -Context $context
            Assert-State -Result $result -State 'complete'
            @($script:Fake.Calls | Where-Object { $_.Operation -like 'query-*' -or $_.Operation -ceq 'workspace' }) | Should -HaveCount 0
            @(Get-FindingOf -Result $result -Severity 'info' -TitlePattern 'results could not be read') | Should -HaveCount 1
        }
    }

    Describe 'safety' {

        It 'asks for no write toward Azure but the scan start: every call of a rich run is a read, the scan start or a Log Analytics query' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-SyntheticReply 'synthetic-scan-latest-final-malicious.json'))
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 3 -NotClean 0)
            $null = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            foreach ($call in $script:Fake.Calls) {
                if ($call.Method -ceq 'POST') { $call.Operation | Should -BeIn @('start', 'start-filtered', 'query-count', 'query-rows', 'query-probe') }
                else { $call.Method | Should -BeExactly 'GET' }
            }
        }

        It 'has one call site that sends a POST to Defender (the scan start), in a function of its own that asks ShouldProcess, and no PUT, PATCH or DELETE and no cancel call' {
            $source = Read-EngineSource
            @([regex]::Matches($source.Code, '''POST''')) | Should -HaveCount 1
            $function = @($source.Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-ScanStartRequest' }, $true))
            $function | Should -HaveCount 1
            $function[0].Extent.Text | Should -Match '''POST'''
            $should = @($function[0].FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member.Value -ceq 'ShouldProcess' }, $true))
            $send = @($function[0].FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ceq 'Invoke-ScanAzRest' }, $true))
            $should | Should -HaveCount 1 -Because 'the start asks ShouldProcess itself'
            $send | Should -HaveCount 1
            $should[0].Extent.StartOffset | Should -BeLessThan $send[0].Extent.StartOffset -Because 'it asks before it sends'
            $source.Code | Should -Not -Match '''(PUT|PATCH|DELETE)'''
            $source.Code | Should -Not -Match '-Method\s+(POST|PUT|PATCH|DELETE)'
            $source.Code | Should -Not -Match '(?i)cancelMalwareScan'
        }

        It 'calls only Invoke-ScanAzRest and Invoke-ScanLogQuery to reach Azure, and no delete, move, write, tag or network command (pattern scan)' {
            $source = Read-EngineSource
            $commands = @($source.Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
            $forbidden = @($commands | Where-Object { [regex]::IsMatch($_, '^(Write-Host|Write-Debug|Write-Output|Out-File|Set-Content|Add-Content|New-Item|Remove-.*|Move-.*|Copy-.*|Rename-.*|Invoke-RestMethod|Invoke-WebRequest|Start-Process|Invoke-Expression|iex|curl|wget|az|Get-AzAccessToken|Start-Job|Start-ThreadJob|Invoke-Command|Set-Az.*|New-Az.*|Remove-Az.*)$', 'IgnoreCase') })
            $forbidden | Should -HaveCount 0
            $source.Code | Should -Not -Match '(?i)\b(soft.?delete|undelete|blobIndexTags|setTags)\b'
            $commands | Should -Contain 'Invoke-ScanAzRest'
            $commands | Should -Contain 'Invoke-ScanLogQuery'
        }

        It 'has no empty catch block, and every catch either returns, throws or records the failure' {
            $source = Read-EngineSource
            [regex]::IsMatch($source.Code, 'catch\s*(\[[^\]]+\]\s*)?\{\s*\}') | Should -BeFalse
            $catches = @($source.Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] }, $true))
            $catches.Count | Should -BeGreaterThan 0
            foreach ($catch in $catches) { $catch.Body.Statements.Count | Should -BeGreaterThan 0 }
        }

        It 'accepts no remediation but none, and calls nothing, for <Label>' -ForEach $script:InvalidOptionRow {
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref))) -Override @{ $Name = $Value }
            Assert-State -Result $result -State 'unavailable' -Reason 'invalid-option'
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'runs with remediation none, and without the option at all' {
            Add-HappyScript
            Assert-State -Result (Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))) -State 'complete'
            Add-HappyScript
            $options = @{ pollSeconds = 30; maxFindings = 100; maxScanGb = 500 }
            $output = @(& $script:EnginePath -Context (Get-TestContext -Ref @((Get-Ref))) -Options $options)
            $output | Should -HaveCount 1
            $output[0].coverage.state | Should -BeExactly 'complete'
            $script:AllResult.Add($output[0])
        }

        It 'under -WhatIf is skipped(what-if) and makes no call at all' {
            Add-HappyScript
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref))) -WhatIfRun
            Assert-State -Result $result -State 'skipped' -Reason 'what-if'
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'never sets the Defender setting: with the setting off it only reads' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(Get-SettingsReply -IsEnabled $false -OnUpload $false)
            $null = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            @($script:Fake.Calls | Where-Object { $_.Method -cne 'GET' }) | Should -HaveCount 0
        }

        It 'does not throw when az fails with an error that is not an az rest failure: it is unavailable(engine-error)' {
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(@{ Throw = 'az was called' })
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'engine-error'
        }

        It 'keeps the text of an error of the engine in its one finding only after the common redaction: no token and no query string' {
            $value = 'fake' + '-value-' + '12345'
            $message = 'az failed at https://example.invalid/path?' + 'sig' + '=' + $value + ' with access_' + 'token=' + $value
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(@{ Throw = $message })
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'engine-error'
            $stopped = @(Get-FindingOf -Result $result -TitlePattern 'engine stopped with an error')
            $stopped | Should -HaveCount 1
            $stopped[0].title | Should -Not -Match 'fake-value'
            $stopped[0].title | Should -Match 'redacted'
        }

        It 'does not throw when a read answers something that is not JSON: the settings read fails and the plan is reported as unreadable' {
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(Get-AzReply -Text 'not json')
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            Assert-State -Result $result -State 'unavailable' -Reason 'defender-plan'
            @(Get-FindingOf -Result $result -TitlePattern 'could not be read') | Should -HaveCount 1
        }

        It 'writes nothing: the files under the test drive are the same before and after a run' {
            Add-HappyScript
            Add-FakeReply -Account '*' -Operation 'query-count' -Reply @(Get-CountReply -Rows 3 -NotClean 0)
            $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force -File | ForEach-Object { '{0}|{1}|{2}' -f $_.FullName, $_.Length, $_.LastWriteTimeUtc.Ticks } | Sort-Object)
            $null = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)) -WithWorkspace)
            $after = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force -File | ForEach-Object { '{0}|{1}|{2}' -f $_.FullName, $_.Length, $_.LastWriteTimeUtc.Ticks } | Sort-Object)
            ($after -join "`n") | Should -BeExactly ($before -join "`n")
        }
    }

    Describe 'cost' {

        It 'reports the estimate of the summary and the metered gigabytes, in the unit GB scanned' {
            Add-HappyScript
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            $result.cost.estimatedUsd | Should -Be 2.25E-08
            $result.cost.meteredUnits | Should -Be 1.5E-07
            $result.cost.unit | Should -BeExactly 'GB scanned'
        }

        It 'adds the cost of every scan of the run' {
            Add-FakeReply -Account 'sttwin01' -Operation 'settings' -Reply @(Get-BaseReply 'settings.json')
            Add-FakeReply -Account 'sttwin01' -Operation 'metrics' -Reply @(Get-BaseReply 'account-size.json')
            Add-FakeReply -Account 'sttwin01' -Operation 'start-filtered' -Reply @(Get-BaseReply 'scan-start-filtered-properties-filters-blobs-container-blob.json')
            Add-FakeReply -Account 'sttwin01' -Operation 'start' -Reply @(Get-BaseReply 'scan-start-stable.json')
            $filteredFinal = Get-BaseReply 'scan-latest-filtered-properties-filters-blobs-container-blob-final.json'
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), $filteredFinal, $filteredFinal, (Get-BaseReply 'scan-latest-final.json'))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref -Container 'c1'), (Get-Ref -Container 'c2' -Prefix 'one.txt')))
            [Math]::Abs($result.cost.estimatedUsd - (2.25E-08 + 7.5E-09)) | Should -BeLessThan 1E-15
            [Math]::Abs($result.cost.meteredUnits - (1.5E-07 + 5.0E-08)) | Should -BeLessThan 1E-15
        }

        It 'reports the metered gigabytes alone when the finished scan gave no estimate' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'latest' -Reply @((Get-AzFailureOfFixture -Folder $script:ReplyDir -Name 'latest-before-scan.error.json'), (Get-EditedScanReply -Name 'scan-latest-final.json' -Edit { param($a) $a['scanSummary'].Remove('estimatedScanCostUSD') }))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            $result.cost.PSObject.Properties.Name | Should -Not -Contain 'estimatedUsd'
            $result.cost.meteredUnits | Should -Be 1.5E-07
        }

        It 'reports no cost when no scan was started' {
            Add-HappyScript
            Add-FakeReply -Account 'sttwin01' -Operation 'metrics' -Reply @(Get-AzReply -Body ([ordered]@{ value = @() }))
            $result = Invoke-Engine -Context (Get-TestContext -Ref @((Get-Ref)))
            $result.PSObject.Properties.Name | Should -Not -Contain 'cost'
        }
    }

    Describe 'the synthetic fixtures' {

        It 'holds no value that the leak check of the redactor finds, and no GUID: every file of the folder except the call set' {
            $files = @(Get-ChildItem -LiteralPath $script:SliceDir -Filter 'synthetic-*.json' -File)
            $files.Count | Should -BeGreaterThan 8
            foreach ($file in $files) {
                @(Get-FixtureLeak -Text ([System.IO.File]::ReadAllText($file.FullName))) | Should -HaveCount 0 -Because $file.Name
            }
        }
    }

    Describe 'result contract' {

        It 'every result that the tests above obtained is valid under the scan-result schema, names the engine and gives every state but complete a reason' {
            $script:AllResult.Count | Should -BeGreaterThan 100
            $schema = Get-Content -LiteralPath $script:ResultSchemaPath -Raw
            foreach ($result in $script:AllResult) {
                $json = ConvertTo-Json -InputObject $result -Depth 20 -Compress
                $problems = $null
                $valid = $json | Test-Json -Schema $schema -ErrorAction SilentlyContinue -ErrorVariable problems
                $valid | Should -BeTrue -Because $(if (@($problems).Count -gt 0) { $problems[0].Exception.Message } else { 'no detail' })
                $result.engine.id | Should -BeExactly 'defender-storage-scan'
                if ($result.coverage.state -cne 'complete') { $result.coverage.reason | Should -Match '^[a-z0-9][a-z0-9-]{0,63}$' }
                if ($result.coverage.state -ceq 'not-applicable') { $result.coverage.reason | Should -Not -BeIn @('engine-error', 'timeout', 'not-implemented', 'no-restored-refs') }
                $ids = @($result.findings | ForEach-Object { $_.id })
                @($ids | Select-Object -Unique).Count | Should -Be $ids.Count -Because 'a finding id is unique in its result'
            }
        }
    }

    Describe 'call set' {

        It 'zz: the distinct requests of the whole file are exactly the call set in callset.json, and the one write is the scan start' {
            $file = ConvertFrom-Json -InputObject (Get-Content -LiteralPath (Join-Path $script:SliceDir 'callset.json') -Raw)
            $file.schemaVersion | Should -BeExactly '1.0'
            $file.module | Should -BeExactly 'defender-storage-scan'
            $actual = [System.Collections.Generic.List[string]]::new()
            foreach ($entry in $script:Fake.Recorded) {
                $cut = $entry.LastIndexOf(' ')
                $actual.Add(('{0}{1}{2}' -f $entry.Substring(0, $cut), [char]9, $entry.Substring($cut + 1)))
            }
            $actual.Sort([System.StringComparer]::Ordinal)
            $expected = [string[]]@($file.calls | ForEach-Object { '{0}{1}{2}' -f $_.url, [char]9, $_.method })
            $sorted = [System.Collections.Generic.List[string]]::new($expected)
            $sorted.Sort([System.StringComparer]::Ordinal)
            ($expected -join "`n") | Should -BeExactly ($sorted -join "`n") -Because 'the file is sorted by url, then method'
            ($actual -join "`n") | Should -BeExactly ($expected -join "`n")
            foreach ($call in $file.calls) {
                $call.method | Should -BeIn @('GET', 'POST')
                $call.PSObject.Properties.Name | Should -Not -Contain 'body'
                if ($call.method -ceq 'POST') { $call.url | Should -Match '(/startMalwareScan|^https://api\.loganalytics\.io/v1/workspaces/[0-9a-f-]{36}/query)$' }
            }
        }
    }
}
