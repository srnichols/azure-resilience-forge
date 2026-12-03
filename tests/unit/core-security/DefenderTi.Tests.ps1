#Requires -Version 7.4
#Requires -Modules Pester

# The defender-ti scan module.
# What it guards.
# ScanThreatIntel.psm1: Get-ThreatIntelObservableQuery builds the KQL that matches a list of observables (file hashes,
# IPv4 addresses, domain names) against the active indicators of ThreatIntelIndicators with the filters of the Sentinel
# analytics rules (the newest version of each indicator first, then IsActive, IsDeleted and Revoked, then ValidUntil),
# the key of each kind (the keys that Microsoft Learn documents; none of them was measured, both tables were missing in the workspace
# of the first reads), a join on ObservableValue, and only values that cannot break out of a KQL string; ConvertTo-ThreatIntelFinding
# maps the confidence of an indicator to a severity and carries the indicator id and nothing else of the answer.
# defender-ti.ps1: the module reads the file hashes that a backup partner wrote to its results table, matches them in batches
# against ThreatIntelIndicators, and reports what it really did. No workspace or an unusable option is unavailable(customer-config),
# no partner table or no hash in it is not-applicable(no-hash-source), a missing indicator table is
# unavailable(defender-ti-connector), a denied read is unavailable(rbac); a deadline, a failed batch and a value that is no hash
# lower the coverage and are counted, never read as clean. Azure is never reached: a shim az that exits 9 stands first on the
# PATH, az is mocked in the scope of ScanEngine.Common, where the wrapper calls it, and the fake az refuses every request that is
# not the workspace read or a Log Analytics query, so nothing here can write toward Azure. Every test writes only under $TestDrive.
# The positive paths run on synthetic answers: no indicator table existed in the workspace of the first reads, so no live answer was measured.

BeforeDiscovery {
    # The three kinds of observable, the key clause of each (documented on Microsoft Learn, not measured) and valid sample values.
    # The IPv4 samples are documentation addresses (RFC 5737).
    $script:KindCases = @(
        @{ Kind = 'file-hash'; KeyClause = "ObservableKey has 'file:hashes'"; Values = @((('0' * 63) + '1'), (('0' * 62) + 'ab')); OtherKeys = @("'ipv4-addr:value'", "'domain-name:value'") }
        @{ Kind = 'ipv4'; KeyClause = "ObservableKey == 'ipv4-addr:value'"; Values = @('192.0.2.1', '198.51.100.7'); OtherKeys = @("'file:hashes'", "'domain-name:value'") }
        @{ Kind = 'domain'; KeyClause = "ObservableKey == 'domain-name:value'"; Values = @('malicious.example', 'cdn.bad-site.example.org'); OtherKeys = @("'file:hashes'", "'ipv4-addr:value'") }
    )

    # A value that must never reach a KQL string: the kind it is offered as, why it is refused, and the value.
    $script:RefusedValueCases = @(
        @{ Kind = 'file-hash'; Why = '63 hexadecimal digits'; Bad = ('0' * 63) }
        @{ Kind = 'file-hash'; Why = '65 hexadecimal digits'; Bad = ('0' * 65) }
        @{ Kind = 'file-hash'; Why = '33 hexadecimal digits'; Bad = ('0' * 33) }
        @{ Kind = 'file-hash'; Why = 'a letter that is not a hexadecimal digit'; Bad = (('0' * 63) + 'g') }
        @{ Kind = 'file-hash'; Why = 'a trailing line feed'; Bad = (('0' * 64) + "`n") }
        @{ Kind = 'file-hash'; Why = 'a leading space'; Bad = (' ' + ('0' * 64)) }
        @{ Kind = 'file-hash'; Why = 'a fullwidth digit'; Bad = ([string][char]0xFF10 + ('0' * 63)) }
        @{ Kind = 'file-hash'; Why = 'a zero-width space'; Bad = (('0' * 64) + [string][char]0x200B) }
        @{ Kind = 'file-hash'; Why = 'a quote that closes the KQL string'; Bad = (('0' * 63) + '"') }
        @{ Kind = 'file-hash'; Why = 'a string break and a KQL comment'; Bad = '"; print 1 //' }
        @{ Kind = 'file-hash'; Why = 'a pipe and a statement'; Bad = ('0' * 60 + '| t') }
        @{ Kind = 'ipv4'; Why = 'an octet above 255'; Bad = '256.0.0.1' }
        @{ Kind = 'ipv4'; Why = 'three octets'; Bad = '1.2.3' }
        @{ Kind = 'ipv4'; Why = 'five octets'; Bad = '1.2.3.4.5' }
        @{ Kind = 'ipv4'; Why = 'a leading zero'; Bad = '01.2.3.4' }
        @{ Kind = 'ipv4'; Why = 'a prefix length'; Bad = '1.2.3.4/32' }
        @{ Kind = 'ipv4'; Why = 'a trailing line feed'; Bad = "1.2.3.4`n" }
        @{ Kind = 'ipv4'; Why = 'an Arabic-Indic digit'; Bad = ('1.2.3.' + [string][char]0x0664) }
        @{ Kind = 'ipv4'; Why = 'a quote'; Bad = '1.2.3.4"' }
        @{ Kind = 'domain'; Why = 'a space'; Bad = 'bad domain.example' }
        @{ Kind = 'domain'; Why = 'a quote'; Bad = 'bad"domain.example' }
        @{ Kind = 'domain'; Why = 'a single label'; Bad = 'nodomain' }
        @{ Kind = 'domain'; Why = 'a leading hyphen'; Bad = '-lead.example' }
        @{ Kind = 'domain'; Why = 'a trailing hyphen in a label'; Bad = 'trail-.example' }
        @{ Kind = 'domain'; Why = 'an empty label'; Bad = 'double..dot.example' }
        @{ Kind = 'domain'; Why = 'a trailing dot'; Bad = 'trailing.dot.example.' }
        @{ Kind = 'domain'; Why = 'a non-ASCII letter'; Bad = ('b' + [string][char]0x00FC + 'cher.example') }
        @{ Kind = 'domain'; Why = 'a label of 64 characters'; Bad = (('a' * 64) + '.example') }
        @{ Kind = 'domain'; Why = 'a name longer than 253 characters'; Bad = ((('a' * 60) + '.') * 5 + 'example') }
        @{ Kind = 'domain'; Why = 'a trailing line feed'; Bad = "domain.example`n" }
        @{ Kind = 'domain'; Why = 'a semicolon'; Bad = 'dom;ain.example' }
        @{ Kind = 'domain'; Why = 'a pipe'; Bad = 'a|b.example' }
    )

    # Confidence to severity with the default thresholds (80 and 50), and the unreadable values.
    $script:SeverityCases = @(
        @{ Confidence = 100; Expected = 'high' }
        @{ Confidence = 80; Expected = 'high' }
        @{ Confidence = 79; Expected = 'medium' }
        @{ Confidence = 79.5; Expected = 'medium' }
        @{ Confidence = 50; Expected = 'medium' }
        @{ Confidence = 49; Expected = 'low' }
        @{ Confidence = 0; Expected = 'low' }
        @{ Confidence = $null; Expected = 'medium' }
        @{ Confidence = 'high'; Expected = 'medium' }
        @{ Confidence = $true; Expected = 'medium' }
    )

    # A character that an indicator id must never hold (an id is data of the feed), and why. The last six are letters, digits and an
    # invisible character that a case-insensitive, culture-sensitive or Unicode-aware character class would let through.
    $script:BadIdCharCases = @(
        @{ Why = 'a single quote'; Char = [string][char]0x27 }
        @{ Why = 'a double quote'; Char = [string][char]0x22 }
        @{ Why = 'a backslash'; Char = [string][char]0x5C }
        @{ Why = 'a pipe'; Char = '|' }
        @{ Why = 'a semicolon'; Char = ';' }
        @{ Why = 'a less-than sign'; Char = '<' }
        @{ Why = 'a greater-than sign'; Char = '>' }
        @{ Why = 'a dollar sign'; Char = [string][char]0x24 }
        @{ Why = 'a backtick'; Char = [string][char]0x60 }
        @{ Why = 'a left brace'; Char = '{' }
        @{ Why = 'a right brace'; Char = '}' }
        @{ Why = 'a left bracket'; Char = '[' }
        @{ Why = 'a right bracket'; Char = ']' }
        @{ Why = 'a left parenthesis'; Char = '(' }
        @{ Why = 'a right parenthesis'; Char = ')' }
        @{ Why = 'a slash'; Char = '/' }
        @{ Why = 'a hash sign'; Char = '#' }
        @{ Why = 'a percent sign'; Char = '%' }
        @{ Why = 'an ampersand'; Char = '&' }
        @{ Why = 'an asterisk'; Char = '*' }
        @{ Why = 'a plus sign'; Char = '+' }
        @{ Why = 'an equals sign'; Char = '=' }
        @{ Why = 'a question mark'; Char = '?' }
        @{ Why = 'an exclamation mark'; Char = '!' }
        @{ Why = 'a tilde'; Char = '~' }
        @{ Why = 'a caret'; Char = '^' }
        @{ Why = 'a comma'; Char = ',' }
        @{ Why = 'an at sign'; Char = '@' }
        @{ Why = 'a space'; Char = ' ' }
        @{ Why = 'a tab'; Char = [string][char]0x09 }
        @{ Why = 'a carriage return'; Char = [string][char]0x0D }
        @{ Why = 'a line feed'; Char = [string][char]0x0A }
        @{ Why = 'a zero-width space (U+200B)'; Char = [string][char]0x200B }
        @{ Why = 'a letter with an accent (U+00E9)'; Char = [string][char]0x00E9 }
        @{ Why = 'the Kelvin sign (U+212A)'; Char = [string][char]0x212A }
        @{ Why = 'an Arabic-Indic digit (U+0663)'; Char = [string][char]0x0663 }
    )

    # The confidence of an indicator (0 to 100) and the exact fraction of 1 that a finding carries. Nothing is rounded: the values differ
    # from a one-decimal rounding at the second decimal, and 72.5 is not a whole number.
    $script:ConfidenceFractionCases = @(
        @{ Value = 0; Fraction = 0 }
        @{ Value = 1; Fraction = 0.01 }
        @{ Value = 55; Fraction = 0.55 }
        @{ Value = 72.5; Fraction = 0.725 }
        @{ Value = 73; Fraction = 0.73 }
        @{ Value = 80; Fraction = 0.8 }
        @{ Value = 99; Fraction = 0.99 }
        @{ Value = 100; Fraction = 1 }
    )

    # A failed read as az rest reports it, and what the module makes of it. Only a denied read (HTTP 401 or 403) is unavailable(rbac);
    # the status is read from a phrase or from a three-digit code, as the wrapper reads it. A 404 that is no missing table, a 429, a 500,
    # an error with no status and an answer that is no JSON (the wrapper's error then has no status at all) are engine errors.
    $script:FailedReadCases = @(
        @{ Why = 'HTTP 401 as a phrase'; ExitCode = 1; Text = 'ERROR: Unauthorized({"error":{"code":"InvalidAuthenticationToken","message":"expired"}})'; Reason = 'rbac' }
        @{ Why = 'HTTP 401 as a number'; ExitCode = 1; Text = 'ERROR: 401 Client Error: Unauthorized for url: https://api.loganalytics.io/v1/workspaces/id/query'; Reason = 'rbac' }
        @{ Why = 'HTTP 403 as a phrase'; ExitCode = 1; Text = 'ERROR: Forbidden({"error":{"code":"InsufficientAccessError","message":"denied"}})'; Reason = 'rbac' }
        @{ Why = 'HTTP 403 as a number'; ExitCode = 1; Text = 'ERROR: 403 Client Error: Forbidden for url: https://api.loganalytics.io/v1/workspaces/id/query'; Reason = 'rbac' }
        @{ Why = 'HTTP 404 that is no missing table'; ExitCode = 1; Text = 'ERROR: Not Found({"error":{"code":"PathNotFoundError","message":"no such path"}})'; Reason = 'engine-error' }
        @{ Why = 'HTTP 429'; ExitCode = 1; Text = 'ERROR: Too Many Requests({"error":{"code":"ThrottledError","message":"slow down"}})'; Reason = 'engine-error' }
        @{ Why = 'HTTP 500'; ExitCode = 1; Text = 'ERROR: Internal Server Error({"error":{"code":"InternalServerError","message":"failed"}})'; Reason = 'engine-error' }
        @{ Why = 'an error with no status'; ExitCode = 1; Text = 'ERROR: the request failed and no status was given'; Reason = 'engine-error' }
        @{ Why = 'an answer that is no JSON'; ExitCode = 0; Text = 'this is not JSON'; Reason = 'engine-error' }
    )
    $script:FailedReadSiteCases = @(foreach ($site in @('workspace read', 'partner read', 'first match batch')) {
            foreach ($case in $script:FailedReadCases) { @{ Site = $site; Why = $case.Why; ExitCode = $case.ExitCode; Text = $case.Text; Reason = $case.Reason } }
        })

    # An option that the engine refuses as unusable configuration, and why.
    $script:BadOptionCases = @(
        @{ Why = 'a medium threshold above the high threshold'; Option = @{ highConfidence = 40; mediumConfidence = 60 } }
        @{ Why = 'a high threshold above 100'; Option = @{ highConfidence = 101 } }
        @{ Why = 'a negative medium threshold'; Option = @{ mediumConfidence = -1 } }
        @{ Why = 'a threshold given as text'; Option = @{ highConfidence = 'eighty' } }
        @{ Why = 'a lookback of zero hours'; Option = @{ lookbackHours = 0 } }
        @{ Why = 'a lookback of 721 hours'; Option = @{ lookbackHours = 721 } }
        @{ Why = 'a lookback that is not a whole number'; Option = @{ lookbackHours = 1.5 } }
        @{ Why = 'a lookback given as a boolean'; Option = @{ lookbackHours = $true } }
        @{ Why = 'a finding cap of zero'; Option = @{ maxFindings = 0 } }
        @{ Why = 'a finding cap above 1000'; Option = @{ maxFindings = 1001 } }
        @{ Why = 'a finding cap given as text'; Option = @{ maxFindings = 'ten' } }
        @{ Why = 'a partner table name with a space'; Option = @{ partnerHashTable = 'bad name' } }
        @{ Why = 'a partner table name with a pipe'; Option = @{ partnerHashTable = 'Table|take' } }
        @{ Why = 'a partner table name with a trailing line feed'; Option = @{ partnerHashTable = "Partner_CL`n" } }
        @{ Why = 'an empty partner table name'; Option = @{ partnerHashTable = '' } }
        @{ Why = 'a partner table name given as a number'; Option = @{ partnerHashTable = 7 } }
    )

    # The commands that no scan engine may call, and the reasons a module may return.
    $script:ForbiddenCommandPattern = '^(Write-Host|Write-Debug|Out-File|Set-Content|Add-Content|New-Item|Remove-Item|Copy-Item|Move-Item|Rename-Item|Invoke-RestMethod|Invoke-WebRequest|Start-Process|Invoke-Expression|iex|curl|wget|az|Get-AzAccessToken|Connect-AzAccount|Invoke-Command|Start-Job|Start-ThreadJob)$'
    $script:SourceFileCases = @(
        @{ Label = 'defender-ti.ps1'; Segments = @('src', 'scripts', 'dr-pipeline', 'scan-engines', 'defender-ti.ps1') }
        @{ Label = 'ScanThreatIntel.psm1'; Segments = @('src', 'scripts', 'dr-pipeline', 'lib', 'ScanThreatIntel.psm1') }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:CommonPath = Join-Path $script:LibDir 'ScanEngine.Common.psm1'
    $script:QueryPath = Join-Path $script:LibDir 'ScanQuery.psm1'
    $script:ModulePath = Join-Path $script:LibDir 'ScanThreatIntel.psm1'
    $script:EnginePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'scan-engines' 'defender-ti.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'scan-engines' 'defender-ti.json'
    $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'scan-engine-descriptor.schema.json'
    $script:RulePath = Join-Path $script:RepoRoot 'src' 'sentinel' 'analytics-rules' 'defender-ti-ioc-matching.yaml'
    $script:ApiFixtureDir = Join-Path $script:RepoRoot 'tests' 'core-security' 'fixtures' 'replies'
    $script:CallsetPath = Join-Path $script:RepoRoot 'tests' 'core-security' 'fixtures' 'defender-ti' 'callset.json'
    $script:ResultSchema = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'scan-engine-result.schema.json') -Raw
    $script:LegacyTable = 'ThreatIntelligence' + 'Indicator'
    $script:SubscriptionId = '00000000-0000-0000-0000-000000000000'
    $script:CustomerId = '00000000-0000-0000-0000-000000000001'
    $script:Workspace = "/subscriptions/$($script:SubscriptionId)/resourceGroups/rg-test/providers/Microsoft.OperationalInsights/workspaces/log-test"
    $script:PartnerTable = 'LitwareThreatDetection_CL'
    $script:ForbiddenCommandPattern = '^(Write-Host|Write-Debug|Out-File|Set-Content|Add-Content|New-Item|Remove-Item|Copy-Item|Move-Item|Rename-Item|Invoke-RestMethod|Invoke-WebRequest|Start-Process|Invoke-Expression|iex|curl|wget|az|Get-AzAccessToken|Connect-AzAccount|Invoke-Command|Start-Job|Start-ThreadJob)$'

    # No real az: a shim first on the PATH that exits 9, and an empty Azure configuration folder.
    $script:Guard = Enter-NoAzureGuard -Root $TestDrive

    # The wrapper writes its temporary files to the temp folder: point that at $TestDrive so that a leftover shows.
    $script:SavedTemp = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
    $script:TempFolder = Join-Path $TestDrive 'tmp'
    $null = New-Item -ItemType Directory -Path $script:TempFolder -Force
    $env:TMP = $script:TempFolder
    $env:TEMP = $script:TempFolder
    $env:TMPDIR = $script:TempFolder
    $script:ArtifactsFolder = Join-Path $TestDrive 'artifacts'
    $null = New-Item -ItemType Directory -Path $script:ArtifactsFolder -Force

    # No -Force after a Mock exists: a forced import would discard the mock.
    Import-Module $script:CommonPath
    Import-Module $script:QueryPath
    Import-Module $script:ModulePath

    # A hash that is easy to read in a failure: the number in hexadecimal, padded with zeros to 64 digits.
    function New-FakeHash {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([Parameter(Mandatory)][int]$Number)
        ('{0:x}' -f $Number).PadLeft(64, '0')
    }

    function Get-Refusal {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script; $null }
        catch { $_ }
    }

    # A refusal is a deliberate one: an ArgumentException that the function raises, or a failed parameter validation.
    function Assert-Refusal {
        param([AllowNull()][object]$Failure)
        $Failure | Should -Not -BeNullOrEmpty
        $deliberate = $Failure.Exception -is [System.ArgumentException] -or $Failure.Exception -is [System.Management.Automation.ParameterBindingException]
        $deliberate | Should -BeTrue -Because "the failure should be an ArgumentException or a failed parameter binding, and it was $($Failure.Exception.GetType().FullName)"
    }

    function New-TiContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [AllowNull()][object]$Workspace = '<default>',
            [AllowNull()][object]$DeadlineUtc = '<default>'
        )
        if ($Workspace -is [string] -and $Workspace -ceq '<default>') { $Workspace = $script:Workspace }
        if ($DeadlineUtc -is [string] -and $DeadlineUtc -ceq '<default>') { $DeadlineUtc = [datetime]::UtcNow.AddMinutes(5) }
        $context = [pscustomobject]@{
            RunId        = 'run-test'
            SubscriptionId = $script:SubscriptionId
            Region       = 'westus3'
            SourceCellRg = 'rg-source'
            TwinRg       = 'rg-twin'
            CellType     = 'recovery-twin-ephemeral'
            DrillWindow  = [pscustomobject]@{ Start = $null; End = $null }
            RestoredRefs = @()
            WorkloadShapes = @()
            PriorResults = @()
            ArtifactsDir = $script:ArtifactsFolder
        }
        if ($null -ne $Workspace) { Add-Member -InputObject $context -NotePropertyName 'WorkspaceResourceId' -NotePropertyValue $Workspace }
        if ($null -ne $DeadlineUtc) { Add-Member -InputObject $context -NotePropertyName 'DeadlineUtc' -NotePropertyValue $DeadlineUtc }
        $context
    }

    # The text that az rest prints for a failure: the one the fixture of the missing-table probe holds (status, service
    # code and inner codes), so the engine meets the answer the service gives.
    $probe = Get-Content -LiteralPath (Join-Path $script:ApiFixtureDir 'wrapper' 'missing-table-probe.error.json') -Raw | ConvertFrom-Json
    $details = @($probe.innerErrorCodes | ForEach-Object { '{"code":"' + $_ + '"}' }) -join ','
    $script:MissingTableText = 'ERROR: Bad Request({"error":{"code":"' + $probe.serviceErrorCode + '","details":[' + $details + ']}})'
    $script:ForbiddenText = 'ERROR: Forbidden({"error":{"code":"InsufficientAccessError","message":"denied"}})'
    $script:ServerErrorText = 'ERROR: Internal Server Error({"error":{"code":"InternalServerError","message":"failed"}})'

    # What the fake az knows. Calls is the list of requests of the running test, Seen the distinct requests of the whole file
    # (the call set), Handlers the answers, and the rest the data that the handlers read.
    $script:State = @{
        Calls            = [System.Collections.Generic.List[object]]::new()
        Seen             = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        Violations       = [System.Collections.Generic.List[string]]::new()
        Handlers         = @()
        PartnerMode      = 'ok'
        PartnerHashes    = @()
        TiMode           = 'ok'
        Indicators       = @{}
        TiQueryCount     = 0
        FailOnQuery      = 0
        ExpireAfterQuery = 0
        Context          = $null
    }
    $state = $script:State
    $missingText = $script:MissingTableText
    $forbiddenText = $script:ForbiddenText
    $serverErrorText = $script:ServerErrorText
    $customerId = $script:CustomerId

    # One fake az for the scope of ScanEngine.Common, where Invoke-ScanAzRest calls it, kept for the whole file. It is as strict as
    # the real one behind the Windows shim (an argument that cmd.exe reads as syntax is a violation), it reads each @file while the
    # file still exists, it answers from $state.Handlers (the first whose method, url pattern and query pattern match, else a
    # violation), and it allows only the two requests that this module may make: GET of the workspace and POST of a Log Analytics
    # query. Anything else, a PUT, a PATCH, a DELETE or another address, is a violation, so no test can write toward Azure.
    Mock az -ModuleName ScanEngine.Common -MockWith ({
            $arguments = @($args | ForEach-Object { "$_" })
            $call = [pscustomobject]@{ Method = ''; Url = ''; Resource = $null; Body = $null; Query = ''; Arguments = $arguments }
            for ($index = 0; $index -lt $arguments.Count; $index++) {
                $argument = $arguments[$index]
                if ($argument.StartsWith('@')) { continue }
                if ($argument -match '[&%^|<>()"\r\n]') { $state.Violations.Add('an argument holds a character that cmd.exe reads as syntax') }
                switch -CaseSensitive ($argument) {
                    '--method' { $call.Method = $arguments[$index + 1].ToUpperInvariant() }
                    '--url' { $call.Url = $arguments[$index + 1] }
                    '--resource' { $call.Resource = $arguments[$index + 1] }
                    '--body' {
                        $file = $arguments[$index + 1].Substring(1)
                        if (Test-Path -LiteralPath $file -PathType Leaf) {
                            $call.Body = [System.IO.File]::ReadAllText($file)
                            $parsed = ConvertFrom-Json -InputObject $call.Body
                            if ($null -ne $parsed.PSObject.Properties['query']) { $call.Query = [string]$parsed.query }
                        }
                        else { $state.Violations.Add('the body file does not exist') }
                    }
                }
            }
            $null = $state.Seen.Add(('{0} {1}' -f ($call.Url -replace '\?.*$', ''), $call.Method))
            $state.Calls.Add($call)
            $isWorkspace = $call.Method -ceq 'GET' -and $call.Url -cmatch '^https://management\.azure\.com/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.OperationalInsights/workspaces/[^/?]+\?api-version=[0-9a-z.-]+$'
            $isLog = $call.Method -ceq 'POST' -and $call.Url -cmatch '^https://api\.loganalytics\.io/v1/workspaces/[^/?]+/query$' -and $call.Resource -ceq 'https://api.loganalytics.io'
            if (-not ($isWorkspace -or $isLog)) { $state.Violations.Add("a call that defender-ti must never make: $($call.Method) $($call.Url)") }
            $handler = @($state.Handlers | Where-Object { $_.Method -ceq $call.Method -and $call.Url -match $_.Pattern -and (-not $_.ContainsKey('Query') -or $call.Query -match $_.Query) }) | Select-Object -First 1
            if ($null -eq $handler) {
                $state.Violations.Add("no handler for $($call.Method) $($call.Url)")
                $global:LASTEXITCODE = 1
                return 'ERROR: Not Found'
            }
            $reply = & $handler.Respond $call
            $global:LASTEXITCODE = $reply.ExitCode
            $reply.Output
        }.GetNewClosure())

    $script:WorkspaceHandler = @{
        Method  = 'GET'
        Pattern = 'OperationalInsights/workspaces/'
        Respond = ({ @{ ExitCode = 0; Output = @(('{"properties":{"customerId":"' + $customerId + '"}}')) } }.GetNewClosure())
    }

    # The partner results table: rows of IocHash from $state.PartnerHashes, or the failure that $state.PartnerMode names.
    $script:PartnerHandler = @{
        Method  = 'POST'
        Pattern = '/query$'
        Query   = 'ThreatDetection_CL'
        Respond = ({
                switch ($state.PartnerMode) {
                    'missing-table' { return @{ ExitCode = 1; Output = @($missingText) } }
                    'forbidden' { return @{ ExitCode = 1; Output = @($forbiddenText) } }
                    'server-error' { return @{ ExitCode = 1; Output = @($serverErrorText) } }
                }
                $rows = [System.Collections.Generic.List[object]]::new()
                foreach ($value in @($state.PartnerHashes)) { $rows.Add(@($value)) }
                $table = [ordered]@{ name = 'PrimaryResult'; columns = @([ordered]@{ name = 'IocHash'; type = 'string' }); rows = $rows.ToArray() }
                $answer = [ordered]@{ tables = @($table) }
                if ($state.PartnerMode -ceq 'partial') { $answer['error'] = [ordered]@{ code = 'PartialError'; message = 'partial' } }
                @{ ExitCode = 0; Output = @(ConvertTo-Json -InputObject $answer -Depth 10 -Compress) }
            }.GetNewClosure())
    }

    # The indicator table: one row for each hash of the query that $state.Indicators knows (the fake of what the service does with
    # the join), or the failure that $state.TiMode names. A query is a match query when it carries the datatable of observables.
    $script:TiHandler = @{
        Method  = 'POST'
        Pattern = '/query$'
        Query   = 'ThreatIntelIndicators'
        Respond = ({
                param($call)
                $isMatch = $call.Query -match 'datatable'
                if ($isMatch) { $state.TiQueryCount++ }
                if ($state.TiMode -ceq 'missing-table') { return @{ ExitCode = 1; Output = @($missingText) } }
                if ($isMatch -and $state.TiMode -ceq 'forbidden') { return @{ ExitCode = 1; Output = @($forbiddenText) } }
                if ($isMatch -and $state.TiMode -ceq 'server-error') { return @{ ExitCode = 1; Output = @($serverErrorText) } }
                if ($isMatch -and $state.FailOnQuery -gt 0 -and $state.TiQueryCount -eq $state.FailOnQuery) { return @{ ExitCode = 1; Output = @($serverErrorText) } }
                $rows = [System.Collections.Generic.List[object]]::new()
                foreach ($found in [regex]::Matches($call.Query, '"([0-9a-f]{32,64})"')) {
                    $entry = $state.Indicators[$found.Groups[1].Value]
                    if ($null -ne $entry) { $rows.Add(@($entry.Id, $found.Groups[1].Value, $entry.Confidence)) }
                }
                if ($isMatch -and $state.ExpireAfterQuery -gt 0 -and $state.TiQueryCount -eq $state.ExpireAfterQuery) {
                    $state.Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1)
                }
                $columns = @(
                    [ordered]@{ name = 'IndicatorId'; type = 'string' }
                    [ordered]@{ name = 'TIObservable'; type = 'string' }
                    [ordered]@{ name = 'ConfidenceScore_TI'; type = 'int' }
                )
                $table = [ordered]@{ name = 'PrimaryResult'; columns = $columns; rows = $rows.ToArray() }
                $answer = [ordered]@{ tables = @($table) }
                if ($state.TiMode -ceq 'partial') { $answer['error'] = [ordered]@{ code = 'PartialError'; message = 'partial' } }
                @{ ExitCode = 0; Output = @(ConvertTo-Json -InputObject $answer -Depth 10 -Compress) }
            }.GetNewClosure())
    }

    # Every az call fails the way the shim of the no-Azure guard does: exit 9, and text that is not an az error.
    $script:ExitNineHandlers = @(
        @{ Method = 'GET'; Pattern = '.'; Respond = ({ @{ ExitCode = 9; Output = @('unmocked az call') } }) }
        @{ Method = 'POST'; Pattern = '.'; Respond = ({ @{ ExitCode = 9; Output = @('unmocked az call') } }) }
    )

    # The usual scenario: the workspace, the partner table and the indicator table all answer.
    function Reset-Scenario {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param(
            [string[]]$PartnerHash = @(),
            [hashtable]$Indicator = @{},
            [AllowNull()][object]$Context = $null
        )
        $state.Calls.Clear()
        $state.Violations.Clear()
        $state.PartnerMode = 'ok'
        $state.PartnerHashes = @($PartnerHash)
        $state.TiMode = 'ok'
        $state.Indicators = $Indicator
        $state.TiQueryCount = 0
        $state.FailOnQuery = 0
        $state.ExpireAfterQuery = 0
        $state.Context = $Context
        $state.Handlers = @($script:WorkspaceHandler, $script:PartnerHandler, $script:TiHandler)
        # The workspace id is cached for the life of the module; a test that counts the workspace read starts cold.
        InModuleScope ScanQuery { $script:WorkspaceIdCache.Clear() }
    }

    function Invoke-Engine {
        param(
            [Parameter(Mandatory)][pscustomobject]$Context,
            [hashtable]$Option = @{}
        )
        $output = @(& $script:EnginePath -Context $Context -Options $Option)
        $output | Should -HaveCount 1 -Because 'a module returns exactly one result'
        $output[0]
    }

    function Get-Preflight {
        param(
            [Parameter(Mandatory)][pscustomobject]$Context,
            [hashtable]$Option = @{}
        )
        @(& $script:EnginePath -Context $Context -Options $Option -Preflight)
    }

    function Get-ResultProblem {
        param([Parameter(Mandatory)][object]$Result)
        $json = ConvertTo-Json -InputObject $Result -Depth 20 -Compress
        $errors = @()
        $valid = Test-Json -Json $json -Schema $script:ResultSchema -ErrorAction SilentlyContinue -ErrorVariable errors
        if (-not $valid) { return "not valid under the scan-result schema: $(if (@($errors).Count -gt 0) { $errors[0].Exception.Message } else { 'no detail' })" }
        $parsed = $json | ConvertFrom-Json -Depth 50
        if (-not [string]::Equals([string]$parsed.engine.id, 'defender-ti', [System.StringComparison]::Ordinal)) { return 'the engine id is not defender-ti' }
        if ([string]$parsed.coverage.state -ceq 'complete' -and $parsed.coverage.scope.inspected -ne $parsed.coverage.scope.total) { return 'a complete result did not inspect everything' }
        foreach ($finding in @($parsed.findings)) {
            if ($finding.category -cne 'threat-intel') { return "a finding of category $($finding.category)" }
        }
        $null
    }

    # The queries of the running test: the text of every Log Analytics query body.
    function Get-QueryText {
        param([string]$Containing = '')
        @($state.Calls | Where-Object { $_.Method -ceq 'POST' -and $_.Query -and $_.Query.Contains($Containing) } | ForEach-Object { $_.Query })
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:Guard
    foreach ($name in @('TMP', 'TEMP', 'TMPDIR')) {
        if ($null -eq $script:SavedTemp[$name]) { Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:\$name" -Value $script:SavedTemp[$name] }
    }
}

Describe 'ScanThreatIntel.psm1' {

    Describe 'the module surface' {

        It 'exports exactly Get-ThreatIntelObservableQuery and ConvertTo-ThreatIntelFinding' {
            $exported = @((Get-Module ScanThreatIntel).ExportedFunctions.Keys | Sort-Object)
            ($exported -join ',') | Should -BeExactly 'ConvertTo-ThreatIntelFinding,Get-ThreatIntelObservableQuery'
        }

        It 'documents every parameter of both functions (a later caller reads the signature from the help)' {
            foreach ($name in @('Get-ThreatIntelObservableQuery', 'ConvertTo-ThreatIntelFinding')) {
                $help = Get-Help $name -Full
                $help.Synopsis | Should -Not -BeNullOrEmpty
                $command = Get-Command $name
                $common = [System.Management.Automation.Cmdlet]::CommonParameters + [System.Management.Automation.Cmdlet]::OptionalCommonParameters
                foreach ($parameter in @($command.Parameters.Keys | Where-Object { $_ -notin $common })) {
                    $entry = @($help.parameters.parameter | Where-Object { $_.name -ceq $parameter })
                    $entry | Should -HaveCount 1 -Because "$name documents -$parameter"
                    (@($entry[0].description | ForEach-Object { $_.Text }) -join '').Trim() | Should -Not -BeNullOrEmpty -Because "-$parameter of $name has a description"
                }
            }
        }
    }

    Describe 'Get-ThreatIntelObservableQuery' {

        Context 'the <Kind> query keeps the filters of the analytics rules' -ForEach $script:KindCases {

            BeforeAll {
                $script:Query = Get-ThreatIntelObservableQuery -Kind $Kind -Value $Values
            }

            It 'reads the ThreatIntelIndicators table' {
                $script:Query | Should -Match '\bThreatIntelIndicators\b'
            }

            It 'keeps the newest version of each indicator before it filters' {
                $script:Query | Should -Match 'arg_max\(TimeGenerated,\s*\*\)\s+by\s+Id[\s\S]*IsActive\s*==\s*true'
            }

            It 'honours IsActive, IsDeleted and Revoked' {
                $script:Query | Should -Match 'IsActive\s*==\s*true\s+and\s+IsDeleted\s*==\s*false\s+and\s+coalesce\(Revoked,\s*false\)\s*==\s*false'
            }

            It 'drops expired indicators' {
                $script:Query | Should -Match 'ValidUntil\s*>\s*now\(\)'
            }

            It 'bounds the indicator table by the indicator window, a named value of 14 days' {
                $script:Query | Should -Match '(?m)^let\s+ioc_lookBack\s*=\s*14d\s*;'
                $script:Query | Should -Match 'ThreatIntelIndicators\s*\|\s*where\s+TimeGenerated\s*>=\s*ago\(ioc_lookBack\)'
            }

            It 'selects the key of the kind: <KeyClause>' {
                $script:Query | Should -Match ('(?m)^\|\s*where\s+' + [regex]::Escape($KeyClause) + '\s+and\s+isnotempty\(ObservableValue\)\s*$')
            }

            It 'names no key of another kind' {
                foreach ($other in $OtherKeys) { $script:Query | Should -Not -Match ([regex]::Escape($other)) }
            }

            It 'joins the observables on ObservableValue and reports the indicator id, the observable and the confidence' {
                $script:Query | Should -Match 'join\s+kind=inner\s+Observables\s+on\s+\$left\.ObservableValue\s*==\s*\$right\.Observable'
                $script:Query | Should -Match 'IndicatorId\s*=\s*Id'
                $script:Query | Should -Match 'TIObservable\s*=\s*ObservableValue'
                $script:Query | Should -Match 'ConfidenceScore_TI\s*=\s*Confidence\b'
            }

            It 'no longer reads legacy-schema columns, and never names the retired table' {
                $script:Query | Should -Not -Match 'FileHashValue|ExpirationDateTime|\bConfidenceScore\b'
                $script:Query.IndexOf($script:LegacyTable, [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
            }

            It 'puts each value in a datatable of observables, in lower case, once' {
                $script:Query | Should -Match 'let\s+Observables\s*=\s*datatable\(Observable:\s*string\)\s*\['
                foreach ($value in $Values) {
                    ([regex]::Matches($script:Query, [regex]::Escape('"' + $value.ToLowerInvariant() + '"'))).Count | Should -Be 1
                }
            }
        }

        It 'repeats the four statements of the analytics rule word for word, in the same order (the rule is the source)' {
            if (-not (Test-Path -LiteralPath $script:RulePath -PathType Leaf)) {
                Set-ItResult -Skipped -Because 'the analytics rule is not part of this repository yet'
                return
            }
            $rule = Get-Content -LiteralPath $script:RulePath -Raw
            $statements = @(
                'summarize arg_max(TimeGenerated, *) by Id'
                'where IsActive == true and IsDeleted == false and coalesce(Revoked, false) == false'
                "where ObservableKey has 'file:hashes' and isnotempty(ObservableValue)"
                'where ValidUntil > now()'
            )
            $query = Get-ThreatIntelObservableQuery -Kind 'file-hash' -Value @(('0' * 63) + '1')
            $last = -1
            foreach ($statement in $statements) {
                $rule.Contains('| ' + $statement) | Should -BeTrue -Because "the rule no longer holds '$statement', so this module has to follow the rule"
                $at = $query.IndexOf('| ' + $statement, [System.StringComparison]::Ordinal)
                $at | Should -BeGreaterThan $last -Because "the query holds '$statement' after the statements before it"
                $last = $at
            }
        }

        It 'puts the lifecycle filters between the newest-version step and the join, in the order of the rule' {
            $query = Get-ThreatIntelObservableQuery -Kind 'ipv4' -Value @('192.0.2.1')
            $order = @('arg_max(TimeGenerated, *) by Id', 'IsActive == true', 'ObservableKey ==', 'ValidUntil > now()', 'join kind=inner') | ForEach-Object { $query.IndexOf($_, [System.StringComparison]::Ordinal) }
            @($order | Where-Object { $_ -lt 0 }) | Should -HaveCount 0
            ($order -join ',') | Should -BeExactly (($order | Sort-Object) -join ',')
        }

        It 'takes the lookback in days, 1 to 14, and writes it into the indicator window' {
            (Get-ThreatIntelObservableQuery -Kind 'domain' -Value @('malicious.example') -LookbackDays 3) | Should -Match '(?m)^let\s+ioc_lookBack\s*=\s*3d\s*;'
            foreach ($days in @(0, 15, -1)) {
                Assert-Refusal (Get-Refusal { Get-ThreatIntelObservableQuery -Kind 'domain' -Value @('malicious.example') -LookbackDays $days })
            }
        }

        It 'lower-cases a value, and keeps one copy of values that differ only in letter case' {
            $upper = 'ABCDEF' + ('0' * 58)
            $query = Get-ThreatIntelObservableQuery -Kind 'file-hash' -Value @($upper, $upper.ToLowerInvariant(), ('1' * 64))
            ([regex]::Matches($query, [regex]::Escape('"' + $upper.ToLowerInvariant() + '"'))).Count | Should -Be 1
            $query.Contains($upper) | Should -BeFalse
        }

        It 'accepts the three hash lengths that Learn documents (MD5, SHA-1, SHA-256) and nothing else' {
            foreach ($length in @(32, 40, 64)) {
                (Get-ThreatIntelObservableQuery -Kind 'file-hash' -Value @('a' * $length)) | Should -Match ('"a{' + $length + '}"')
            }
            foreach ($length in @(31, 41, 63, 65, 128)) {
                Assert-Refusal (Get-Refusal { Get-ThreatIntelObservableQuery -Kind 'file-hash' -Value @('a' * $length) })
            }
        }

        It 'refuses <Kind> value with <Why>' -ForEach $script:RefusedValueCases {
            Assert-Refusal (Get-Refusal { Get-ThreatIntelObservableQuery -Kind $Kind -Value @($Bad) })
        }

        It 'refuses the whole list when one value is bad, and the message holds no value' {
            $good = ('0' * 63) + '1'
            $bad = '"; print 1 //'
            $failure = Get-Refusal { Get-ThreatIntelObservableQuery -Kind 'file-hash' -Value @($good, $bad) }
            Assert-Refusal $failure
            $failure.Exception.Message | Should -Not -Match 'print'
            $failure.Exception.Message | Should -Not -Match $good
        }

        It 'refuses an empty list, a null value and a kind it does not know' {
            Assert-Refusal (Get-Refusal { Get-ThreatIntelObservableQuery -Kind 'file-hash' -Value @() })
            Assert-Refusal (Get-Refusal { Get-ThreatIntelObservableQuery -Kind 'file-hash' -Value @($null) })
            Assert-Refusal (Get-Refusal { Get-ThreatIntelObservableQuery -Kind 'ipv6' -Value @('::1') })
            Assert-Refusal (Get-Refusal { Get-ThreatIntelObservableQuery -Kind 'File-Hash' -Value @('a' * 64) })
        }

        It 'carries at most 500 values in one query, and exactly 500 is allowed' {
            $five = @(1..500 | ForEach-Object { New-FakeHash -Number $_ })
            { Get-ThreatIntelObservableQuery -Kind 'file-hash' -Value $five } | Should -Not -Throw
            Assert-Refusal (Get-Refusal { Get-ThreatIntelObservableQuery -Kind 'file-hash' -Value @(1..501 | ForEach-Object { New-FakeHash -Number $_ }) })
        }
    }

    Describe 'ConvertTo-ThreatIntelFinding' {

        BeforeAll {
            $script:Indicator = 'indicator--synthetic-0001'
        }

        It 'maps a confidence of <Confidence> to <Expected> with the default thresholds' -ForEach $script:SeverityCases {
            $finding = ConvertTo-ThreatIntelFinding -Match ([pscustomobject]@{ IndicatorId = $script:Indicator; ConfidenceScore_TI = $Confidence }) -Id 'defender-ti-001'
            $finding.severity | Should -BeExactly $Expected
        }

        It 'takes the thresholds as parameters' {
            $match = [pscustomobject]@{ IndicatorId = $script:Indicator; ConfidenceScore_TI = 60 }
            (ConvertTo-ThreatIntelFinding -Match $match -Id 'f' -HighConfidence 60 -MediumConfidence 30).severity | Should -BeExactly 'high'
            (ConvertTo-ThreatIntelFinding -Match $match -Id 'f' -HighConfidence 61 -MediumConfidence 60).severity | Should -BeExactly 'medium'
            (ConvertTo-ThreatIntelFinding -Match $match -Id 'f' -HighConfidence 90 -MediumConfidence 61).severity | Should -BeExactly 'low'
        }

        It 'lets a caller name the severity, and the confidence then does not decide it' {
            $match = [pscustomobject]@{ IndicatorId = $script:Indicator; ConfidenceScore_TI = 10 }
            (ConvertTo-ThreatIntelFinding -Match $match -Id 'f' -Severity 'high').severity | Should -BeExactly 'high'
        }

        It 'builds a threat-intel finding with the indicator id as its evidence and no other text of the answer' {
            $match = [pscustomobject]@{ IndicatorId = $script:Indicator; TIObservable = (New-FakeHash -Number 7); ConfidenceScore_TI = 90; Description = 'free text of the feed'; ThreatType_TI = 'malicious-activity' }
            $finding = ConvertTo-ThreatIntelFinding -Match $match -Id 'defender-ti-001'
            $finding.id | Should -BeExactly 'defender-ti-001'
            $finding.category | Should -BeExactly 'threat-intel'
            $finding.evidenceRef | Should -BeExactly 'ThreatIntelIndicators:indicator--synthetic-0001'
            $finding.confidence | Should -Be 0.9
            $finding.PSObject.Properties.Name | Should -Not -Contain 'resourceRef'
            $text = ConvertTo-Json -InputObject $finding -Depth 5 -Compress
            $text | Should -Not -Match 'free text'
            $text | Should -Not -Match 'malicious-activity'
            $text.Contains((New-FakeHash -Number 7)) | Should -BeFalse -Because 'a finding names the indicator, not the file hash it matched'
        }

        It 'has a fixed title for each kind, with no value in it' {
            $match = [pscustomobject]@{ IndicatorId = $script:Indicator; ConfidenceScore_TI = 90 }
            $titles = foreach ($kind in @('file-hash', 'ipv4', 'domain')) { (ConvertTo-ThreatIntelFinding -Match $match -Id 'f' -Kind $kind).title }
            @($titles | Select-Object -Unique) | Should -HaveCount 3
            foreach ($title in $titles) { $title | Should -Not -Match 'indicator--' }
        }

        It 'leaves the confidence out when the answer holds none or one outside 0 to 100' {
            foreach ($confidence in @($null, 'n/a', 101, -1)) {
                $finding = ConvertTo-ThreatIntelFinding -Match ([pscustomobject]@{ IndicatorId = $script:Indicator; ConfidenceScore_TI = $confidence }) -Id 'f'
                $finding.PSObject.Properties.Name | Should -Not -Contain 'confidence'
            }
        }

        It 'names no id that holds a character outside letters, digits and . _ : - (an id is data of the feed)' {
            foreach ($id in @("indicator--x`n", 'indicator--x y', 'indicator--x"', '', $null, ('a' * 201))) {
                $finding = ConvertTo-ThreatIntelFinding -Match ([pscustomobject]@{ IndicatorId = $id; ConfidenceScore_TI = 90 }) -Id 'f'
                $finding.evidenceRef | Should -BeExactly 'ThreatIntelIndicators:unreadable-id'
            }
        }

        It 'names no id that holds <Why>, at the start, in the middle or at the end' -ForEach $script:BadIdCharCases {
            foreach ($id in @(($Char + 'indicator--x'), ('indicator--x' + $Char + 'y'), ('indicator--x' + $Char))) {
                $finding = ConvertTo-ThreatIntelFinding -Match ([pscustomobject]@{ IndicatorId = $id; ConfidenceScore_TI = 90 }) -Id 'f'
                $finding.evidenceRef | Should -BeExactly 'ThreatIntelIndicators:unreadable-id' -Because "an id with $Why is data of the feed and is not copied"
            }
        }

        It 'copies an id of 1 to 200 letters, digits and . _ : - and no other, and 200 characters are allowed where 201 are not' {
            $allowed = 'Aa09._:-' * 25
            $allowed.Length | Should -Be 200
            foreach ($id in @('a', '0', 'Aa09._:-', 'indicator--0001', ('a' * 200), $allowed)) {
                $finding = ConvertTo-ThreatIntelFinding -Match ([pscustomobject]@{ IndicatorId = $id; ConfidenceScore_TI = 90 }) -Id 'f'
                $finding.evidenceRef | Should -BeExactly ('ThreatIntelIndicators:' + $id)
            }
            foreach ($id in @(('a' * 201), ($allowed + 'a'))) {
                $finding = ConvertTo-ThreatIntelFinding -Match ([pscustomobject]@{ IndicatorId = $id; ConfidenceScore_TI = 90 }) -Id 'f'
                $finding.evidenceRef | Should -BeExactly 'ThreatIntelIndicators:unreadable-id'
            }
        }

        It 'carries a confidence of <Value> as the fraction <Fraction> of 1, not rounded' -ForEach $script:ConfidenceFractionCases {
            $finding = ConvertTo-ThreatIntelFinding -Match ([pscustomobject]@{ IndicatorId = $script:Indicator; ConfidenceScore_TI = $Value }) -Id 'f'
            $finding.confidence | Should -Be $Fraction
        }

        It 'reads a match given as a dictionary as well as an object' {
            $finding = ConvertTo-ThreatIntelFinding -Match @{ IndicatorId = $script:Indicator; ConfidenceScore_TI = 55 } -Id 'f'
            $finding.severity | Should -BeExactly 'medium'
            $finding.evidenceRef | Should -BeExactly 'ThreatIntelIndicators:indicator--synthetic-0001'
        }

        It 'refuses a severity that the scan-result contract does not name, a threshold outside 0 to 100 and an empty id' {
            $match = [pscustomobject]@{ IndicatorId = $script:Indicator; ConfidenceScore_TI = 90 }
            Assert-Refusal (Get-Refusal { ConvertTo-ThreatIntelFinding -Match $match -Id 'f' -Severity 'urgent' })
            Assert-Refusal (Get-Refusal { ConvertTo-ThreatIntelFinding -Match $match -Id 'f' -HighConfidence 101 })
            Assert-Refusal (Get-Refusal { ConvertTo-ThreatIntelFinding -Match $match -Id 'f' -MediumConfidence -1 })
            Assert-Refusal (Get-Refusal { ConvertTo-ThreatIntelFinding -Match $match -Id '' })
        }

        It 'refuses a medium threshold above the high threshold with an ArgumentException that names it, and accepts two equal thresholds' {
            $match = [pscustomobject]@{ IndicatorId = $script:Indicator; ConfidenceScore_TI = 60 }
            $failure = Get-Refusal { ConvertTo-ThreatIntelFinding -Match $match -Id 'f' -HighConfidence 40 -MediumConfidence 41 }
            Assert-Refusal $failure
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
            $failure.Exception.ParamName | Should -BeExactly 'MediumConfidence'
            (ConvertTo-ThreatIntelFinding -Match $match -Id 'f' -HighConfidence 40 -MediumConfidence 40).severity | Should -BeExactly 'high'
        }
    }
}

Describe 'defender-ti.ps1' {

    BeforeEach {
        Reset-Scenario
    }

    AfterEach {
        $state.Violations | Should -HaveCount 0 -Because 'the fake az rejects what the real one would damage and any call this module must not make'
        $leftover = @(Get-ChildItem -LiteralPath $script:TempFolder -Force)
        foreach ($item in $leftover) { Remove-Item -LiteralPath $item.FullName -Force }
        $leftover | Should -HaveCount 0 -Because 'the wrapper removes its temporary files in a finally block'
        @(Get-ChildItem -LiteralPath $script:ArtifactsFolder -Force) | Should -HaveCount 0 -Because 'the module writes nothing, not even under ArtifactsDir'
    }

    Describe 'the answers of the live reads' {

        It 'were measured: both threat-intelligence tables were missing in the workspace of the first reads, and the seven reads ended in TableNotFound' {
            if (-not (Test-Path -LiteralPath (Join-Path $script:ApiFixtureDir 'defender-ti') -PathType Container) -or -not (Test-Path -LiteralPath (Join-Path $script:ApiFixtureDir 'outcome.json') -PathType Leaf)) {
                Set-ItResult -Skipped -Because 'the recorded answers and the outcome of the live reads are not part of this repository'
                return
            }
            $files = @(Get-ChildItem -LiteralPath (Join-Path $script:ApiFixtureDir 'defender-ti') -Filter '*.error.json' -File)
            $files | Should -HaveCount 7
            foreach ($file in $files) { (Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json).type | Should -BeExactly 'TableNotFound' -Because $file.Name }
            $outcome = Get-Content -LiteralPath (Join-Path $script:ApiFixtureDir 'outcome.json') -Raw | ConvertFrom-Json
            $outcome.defenderTi.indicatorsTable | Should -BeExactly 'table-not-found'
            $outcome.defenderTi.objectsTable | Should -BeExactly 'table-not-found'
        }

        It 'say that nothing a live indicator table holds was measured, which is why the positive paths here run on synthetic answers' {
            if (-not (Test-Path -LiteralPath (Join-Path $script:ApiFixtureDir 'outcome.json') -PathType Leaf)) {
                Set-ItResult -Skipped -Because 'the recorded outcome of the live reads is not part of this repository'
                return
            }
            $outcome = Get-Content -LiteralPath (Join-Path $script:ApiFixtureDir 'outcome.json') -Raw | ConvertFrom-Json
            foreach ($key in @('indicatorColumns', 'observableKeys', 'activeIndicators', 'validUntilEmptyOnActive', 'indicatorTypes', 'idsWithSeveralObservableKeys')) {
                $outcome.defenderTi.$key | Should -BeExactly 'not-measured' -Because $key
            }
        }

        It 'give the fake az the answer of the missing-table probe: HTTP 400, BadArgumentError, SemanticError and SEM0100' {
            $probe = Get-Content -LiteralPath (Join-Path $script:ApiFixtureDir 'wrapper' 'missing-table-probe.error.json') -Raw | ConvertFrom-Json
            $probe.statusCode | Should -Be 400
            $probe.serviceErrorCode | Should -BeExactly 'BadArgumentError'
            ($probe.innerErrorCodes -join ',') | Should -BeExactly 'SemanticError,SEM0100'
        }
    }

    Describe 'the descriptor' {

        BeforeAll {
            $script:Descriptor = Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json -Depth 50
        }

        It 'is valid under the scan-descriptor schema' {
            $errors = @()
            $valid = Test-Json -Json (Get-Content -LiteralPath $script:DescriptorPath -Raw) -Schema (Get-Content -LiteralPath $script:DescriptorSchemaPath -Raw) -ErrorAction SilentlyContinue -ErrorVariable errors
            $valid | Should -BeTrue -Because (@($errors | ForEach-Object { $_.Exception.Message }) -join '; ')
        }

        It 'is the threat-intel module: weight 1, advisory in every CELL type, on except for analytics, never required, no egress' {
            $script:Descriptor.id | Should -BeExactly 'defender-ti'
            $script:Descriptor.class | Should -BeExactly 'threat-intel'
            (@($script:Descriptor.appliesTo) -join ',') | Should -BeExactly 'files'
            $script:Descriptor.weight | Should -Be 1
            foreach ($cellType in @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic')) {
                $script:Descriptor.defaults.byCellType.$cellType.enabled | Should -BeTrue
                $script:Descriptor.defaults.byCellType.$cellType.mode | Should -BeExactly 'advisory'
                $script:Descriptor.defaults.byCellType.$cellType.required | Should -BeFalse
            }
            $script:Descriptor.defaults.byCellType.analytics.enabled | Should -BeFalse
            @($script:Descriptor.egress) | Should -HaveCount 0
        }

        It 'reads the workspace with the built-in Log Analytics Reader role and names no other role' {
            @($script:Descriptor.identityRoles) | Should -HaveCount 1
            $role = $script:Descriptor.identityRoles[0]
            $role.kind | Should -BeExactly 'builtin'
            $role.name | Should -BeExactly 'Log Analytics Reader'
            $role.scope | Should -BeExactly 'workspace'
        }

        It 'does not name the retired table, retires nothing and keeps remediation at none' {
            (Get-Content -LiteralPath $script:DescriptorPath -Raw).IndexOf($script:LegacyTable, [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
            @($script:Descriptor.retires) | Should -HaveCount 0
            $script:Descriptor.options.defaults.remediation | Should -BeExactly 'none'
        }

        It 'is in development, and it names the engine script that the contract suite runs' {
            $script:Descriptor.status | Should -BeExactly 'in-development'
            $script:Descriptor.implementation.script | Should -BeExactly 'defender-ti.ps1'
            Test-Path -LiteralPath (Join-Path (Split-Path -Parent $script:EnginePath) $script:Descriptor.implementation.script) -PathType Leaf | Should -BeTrue
        }

        It 'declares the options: lookback, thresholds and the finding cap, and the options schema accepts its own defaults' {
            $names = @($script:Descriptor.options.defaults.PSObject.Properties.Name)
            foreach ($name in @('lookbackHours', 'highConfidence', 'mediumConfidence', 'maxFindings', 'partnerHashTable', 'remediation', 'timeoutMinutes')) { $names | Should -Contain $name }
            $schema = $script:Descriptor.options.schema | ConvertTo-Json -Depth 20 -Compress
            (($script:Descriptor.options.defaults | ConvertTo-Json -Depth 20 -Compress) | Test-Json -Schema $schema -ErrorAction SilentlyContinue) | Should -BeTrue
        }

        It 'refuses an option that is unknown or out of range, as the resolver of a profile does, and accepts the boundary values' {
            $schema = $script:Descriptor.options.schema | ConvertTo-Json -Depth 20 -Compress
            foreach ($json in @('{"lookbackHours":1}', '{"lookbackHours":720}', '{"highConfidence":0}', '{"highConfidence":100}', '{"mediumConfidence":0}', '{"mediumConfidence":100}', '{"maxFindings":1}', '{"maxFindings":1000}', '{"partnerHashTable":"LitwareThreatDetection_CL"}', '{"partnerHashTable":"A"}', '{"remediation":"none"}', '{"timeoutMinutes":15}')) {
                ($json | Test-Json -Schema $schema -ErrorAction SilentlyContinue) | Should -BeTrue -Because $json
            }
            foreach ($json in @('{"unknown":1}', '{"lookbackHours":0}', '{"lookbackHours":721}', '{"lookbackHours":1.5}', '{"highConfidence":101}', '{"mediumConfidence":-1}', '{"maxFindings":0}', '{"maxFindings":1001}', '{"partnerHashTable":"bad name"}', '{"partnerHashTable":"Table|take"}', '{"partnerHashTable":"Partner_CL\n"}', '{"partnerHashTable":"1Table"}', '{"partnerHashTable":""}', '{"remediation":"delete"}')) {
                ($json | Test-Json -Schema $schema -ErrorAction SilentlyContinue) | Should -BeFalse -Because $json
            }
        }
    }

    Describe 'the engine and its defaults' {

        It 'is the entrypoint of the scan-module-context contract: Context is mandatory, Options is a hashtable, Preflight is a switch, and the script supports ShouldProcess' {
            $command = Get-Command -Name $script:EnginePath
            $command.Parameters['Context'].ParameterType | Should -Be ([System.Management.Automation.PSObject])
            $command.Parameters['Options'].ParameterType | Should -Be ([hashtable])
            $command.Parameters['Preflight'].ParameterType | Should -Be ([System.Management.Automation.SwitchParameter])
            @($command.Parameters['Context'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] -and $_.Mandatory }) | Should -HaveCount 1
            $command.Parameters.ContainsKey('WhatIf') | Should -BeTrue
        }

        It 'behaves with no options as it does with the options of the descriptor (the two copies of the defaults agree)' {
            $descriptor = Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json -Depth 50
            $defaults = @{}
            foreach ($property in $descriptor.options.defaults.PSObject.Properties) { $defaults[$property.Name] = $property.Value }
            $indicators = @{ (New-FakeHash -Number 1) = @{ Id = 'indicator--synthetic-0001'; Confidence = 80 }; (New-FakeHash -Number 2) = @{ Id = 'indicator--synthetic-0002'; Confidence = 79 }; (New-FakeHash -Number 3) = @{ Id = 'indicator--synthetic-0003'; Confidence = 50 }; (New-FakeHash -Number 4) = @{ Id = 'indicator--synthetic-0004'; Confidence = 49 } }
            $hashes = @(1..4 | ForEach-Object { New-FakeHash -Number $_ })
            $answers = foreach ($option in @(@{}, $defaults)) {
                Reset-Scenario -PartnerHash $hashes -Indicator $indicators
                $result = Invoke-Engine -Context (New-TiContext) -Option $option
                [pscustomobject]@{
                    Findings = (ConvertTo-Json -InputObject @($result.findings) -Depth 10 -Compress)
                    Coverage = (ConvertTo-Json -InputObject $result.coverage -Depth 10 -Compress)
                    Queries  = (@($state.Calls | ForEach-Object { $_.Body }) -join '|')
                }
            }
            @($answers)[1].Findings | Should -BeExactly @($answers)[0].Findings
            @($answers)[1].Coverage | Should -BeExactly @($answers)[0].Coverage
            @($answers)[1].Queries | Should -BeExactly @($answers)[0].Queries
            (ConvertFrom-Json -InputObject @($answers)[0].Findings | ForEach-Object { $_.severity }) -join ',' | Should -BeExactly 'high,medium,medium,low'
        }

        It 'has the seven option defaults in the descriptor, and no other: 24, 80, 50, 100, LitwareThreatDetection_CL, none, 15' {
            $defaults = (Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json -Depth 50).options.defaults
            (@($defaults.PSObject.Properties.Name | Sort-Object) -join ',') | Should -BeExactly 'highConfidence,lookbackHours,maxFindings,mediumConfidence,partnerHashTable,remediation,timeoutMinutes'
            $defaults.lookbackHours | Should -Be 24
            $defaults.highConfidence | Should -Be 80
            $defaults.mediumConfidence | Should -Be 50
            $defaults.maxFindings | Should -Be 100
            $defaults.partnerHashTable | Should -BeExactly 'LitwareThreatDetection_CL'
            $defaults.remediation | Should -BeExactly 'none'
            $defaults.timeoutMinutes | Should -Be 15
        }

        It 'lists as many findings as the maxFindings default of the descriptor when no option is given, and says how many it left out' {
            $limit = [int](Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json -Depth 50).options.defaults.maxFindings
            # More matches than the larger of the descriptor's cap and the cap of the finding list, so that whichever of the two is lower decides.
            $count = [System.Math]::Max($limit, 100) + 1
            $indicators = @{}
            foreach ($number in 1..$count) { $indicators[(New-FakeHash -Number $number)] = @{ Id = ('indicator--synthetic-{0:D4}' -f $number); Confidence = 90 } }
            Reset-Scenario -PartnerHash @(1..$count | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $result = Invoke-Engine -Context (New-TiContext)
            $listed = @($result.findings | Where-Object { $_.id -cne 'defender-ti-cap' })
            $listed | Should -HaveCount $limit -Because 'the engine lists as many findings as the descriptor says'
            $listed | Should -HaveCount 100 -Because 'the cap of the finding list is 100'
            $cap = @($result.findings | Where-Object { $_.id -ceq 'defender-ti-cap' })
            $cap | Should -HaveCount 1
            $cap[0].title | Should -BeExactly '1 further match is not listed (maxFindings is 100)'
            $result.coverage.state | Should -BeExactly 'complete'
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
        }

        It 'reads the partner table and the lookback that the descriptor names when no option is given' {
            $defaults = (Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json -Depth 50).options.defaults
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $null = Invoke-Engine -Context (New-TiContext)
            $partner = @($state.Calls | Where-Object { $_.Query -match 'IocHashes' })
            $partner | Should -HaveCount 1
            $partner[0].Query | Should -MatchExactly ('^' + [regex]::Escape([string]$defaults.partnerHashTable) + '\r?\n')
            $partner[0].Query | Should -MatchExactly '^LitwareThreatDetection_CL\r?\n'
            $partner[0].Query | Should -MatchExactly ('TimeGenerated\s*>=\s*ago\(' + [int]$defaults.lookbackHours + 'h\)')
            (ConvertFrom-Json -InputObject $partner[0].Body).timespan | Should -BeExactly 'P1D'
        }

        It 'draws the severity lines at the confidences that the descriptor names when no option is given' {
            $defaults = (Get-Content -LiteralPath $script:DescriptorPath -Raw | ConvertFrom-Json -Depth 50).options.defaults
            $high = [double]$defaults.highConfidence
            $medium = [double]$defaults.mediumConfidence
            $lines = @(@($high, 'high'), @(($high - 1), 'medium'), @($medium, 'medium'), @(($medium - 1), 'low'))
            $indicators = @{}
            for ($index = 0; $index -lt $lines.Count; $index++) {
                $indicators[(New-FakeHash -Number ($index + 1))] = @{ Id = ('indicator--synthetic-{0:D4}' -f ($index + 1)); Confidence = $lines[$index][0] }
            }
            Reset-Scenario -PartnerHash @(1..$lines.Count | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $result = Invoke-Engine -Context (New-TiContext)
            for ($index = 0; $index -lt $lines.Count; $index++) {
                $finding = @($result.findings | Where-Object { $_.evidenceRef -ceq ('ThreatIntelIndicators:indicator--synthetic-{0:D4}' -f ($index + 1)) })
                $finding | Should -HaveCount 1
                $finding[0].severity | Should -BeExactly $lines[$index][1] -Because "a confidence of $($lines[$index][0]) is $($lines[$index][1]) with the thresholds of the descriptor"
            }
        }
    }

    Describe 'the preflight' {

        It 'says customer-config is not met when the context names no workspace, and makes no call' {
            $rows = @(Get-Preflight -Context (New-TiContext -Workspace '') )
            $rows | Should -HaveCount 1
            $rows[0].id | Should -BeExactly 'customer-config'
            $rows[0].ok | Should -BeFalse
            $rows[0].kind | Should -BeExactly 'customer-config'
            $rows[0].message | Should -Not -BeNullOrEmpty
            $rows[0].remediation | Should -Match 'WorkspaceResourceId'
            $state.Calls | Should -HaveCount 0
        }

        It 'says customer-config is not met when the context has no workspace member at all, or a workspace that is no text' {
            foreach ($workspace in @($null, 7, '   ')) {
                $rows = @(Get-Preflight -Context (New-TiContext -Workspace $workspace))
                $rows | Should -HaveCount 1
                $rows[0].ok | Should -BeFalse
            }
            $state.Calls | Should -HaveCount 0
        }

        It 'says customer-config is met when a workspace is named, and still makes no call (a preflight must scan nothing)' {
            $rows = @(Get-Preflight -Context (New-TiContext))
            $rows | Should -HaveCount 1
            $rows[0].id | Should -BeExactly 'customer-config'
            $rows[0].ok | Should -BeTrue
            $rows[0].PSObject.Properties.Name | Should -Not -Contain 'remediation'
            $state.Calls | Should -HaveCount 0
        }

        It 'says customer-config is not met for an unusable option (<Why>), because the run would refuse it too' -ForEach $script:BadOptionCases {
            $rows = @(Get-Preflight -Context (New-TiContext) -Option $Option)
            $rows | Should -HaveCount 1
            $rows[0].id | Should -BeExactly 'customer-config'
            $rows[0].ok | Should -BeFalse
            $rows[0].remediation | Should -Not -BeNullOrEmpty
            $state.Calls | Should -HaveCount 0
        }

        It 'returns rows of the documented shape only: id, ok, kind, message and, when it is not met, remediation' {
            foreach ($workspace in @('', '<default>')) {
                $rows = @(Get-Preflight -Context (New-TiContext -Workspace $workspace))
                foreach ($row in $rows) {
                    @($row.PSObject.Properties.Name | Where-Object { $_ -cnotin @('id', 'ok', 'kind', 'message', 'remediation') }) | Should -HaveCount 0
                    $row.id | Should -MatchExactly '^[a-z0-9][a-z0-9-]{0,63}\z'
                    $row.ok | Should -BeOfType [bool]
                }
            }
        }
    }

    Describe 'unavailable(customer-config)' {

        It 'is the result when the context names no workspace, and nothing is asked of Azure' {
            $result = Invoke-Engine -Context (New-TiContext -Workspace '')
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'customer-config'
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
            $state.Calls | Should -HaveCount 0
        }

        It 'is the result when the workspace is not a Log Analytics workspace id, and no query is sent' {
            foreach ($workspace in @('not-a-workspace', '/subscriptions/x/resourceGroups/rg/providers/Microsoft.Storage/storageAccounts/st')) {
                Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
                $result = Invoke-Engine -Context (New-TiContext -Workspace $workspace)
                $result.coverage.state | Should -BeExactly 'unavailable'
                $result.coverage.reason | Should -BeExactly 'customer-config'
                $state.Calls | Should -HaveCount 0
            }
        }

        It 'is the result for an unusable option (<Why>), and nothing is asked of Azure' -ForEach $script:BadOptionCases {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $result = Invoke-Engine -Context (New-TiContext) -Option $Option
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'customer-config'
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
            $state.Calls | Should -HaveCount 0
        }
    }

    Describe 'not-applicable(no-hash-source)' {

        It 'is the result when the partner results table does not exist, and the indicator table is not asked' {
            $state.PartnerMode = 'missing-table'
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'not-applicable'
            $result.coverage.reason | Should -BeExactly 'no-hash-source'
            $result.findings | Should -HaveCount 0
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
            @(Get-QueryText -Containing 'ThreatIntelIndicators') | Should -HaveCount 0
        }

        It 'is the result when the partner table holds no hash in the lookback, and the indicator table is not asked' {
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'not-applicable'
            $result.coverage.reason | Should -BeExactly 'no-hash-source'
            @(Get-QueryText -Containing 'ThreatIntelIndicators') | Should -HaveCount 0
        }

        It 'is also the result when both tables are missing (the partner table decides first)' {
            $state.PartnerMode = 'missing-table'
            $state.TiMode = 'missing-table'
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'not-applicable'
            $result.coverage.reason | Should -BeExactly 'no-hash-source'
        }

        It 'is not one of the reasons that the orchestrator uses for a failure' {
            $state.PartnerMode = 'missing-table'
            $result = Invoke-Engine -Context (New-TiContext)
            @('engine-error', 'timeout', 'not-implemented', 'no-restored-refs') | Should -Not -Contain $result.coverage.reason
        }
    }

    Describe 'unavailable(defender-ti-connector)' {

        It 'is the result when partner hashes exist and the indicator table does not' {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $state.TiMode = 'missing-table'
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'defender-ti-connector'
            $result.findings | Should -HaveCount 0
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
        }

        It 'is not a clean result: no finding, and the coverage is not complete' {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $state.TiMode = 'missing-table'
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -Not -BeExactly 'complete'
            (Get-CoverageFactor -Result $result) | Should -Be 0
        }

        It 'probes the table once and stops: the workspace read, the partner read, the match query and its probe, and no more' {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $state.TiMode = 'missing-table'
            $null = Invoke-Engine -Context (New-TiContext)
            @($state.Calls | Where-Object { $_.Method -ceq 'GET' }) | Should -HaveCount 1
            @(Get-QueryText -Containing 'ThreatIntelIndicators') | Should -HaveCount 2
        }
    }

    Describe 'the match' {

        It 'is complete and clean when no hash matches an indicator: coverage in hashes, no finding' {
            Reset-Scenario -PartnerHash @(1..3 | ForEach-Object { New-FakeHash -Number $_ })
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.fraction | Should -Be 1
            $result.coverage.scope.unit | Should -BeExactly 'hashes'
            $result.coverage.scope.total | Should -Be 3
            $result.coverage.scope.inspected | Should -Be 3
            $result.coverage.scope.skipped | Should -Be 0
            $result.coverage.scope.timedOut | Should -Be 0
            $result.coverage.scope.failed | Should -Be 0
            $result.findings | Should -HaveCount 0
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
        }

        It 'turns a match into a threat-intel finding that carries the indicator id, and maps the confidence to the severity' {
            $indicators = @{
                (New-FakeHash -Number 1) = @{ Id = 'indicator--synthetic-0001'; Confidence = 95 }
                (New-FakeHash -Number 2) = @{ Id = 'indicator--synthetic-0002'; Confidence = 80 }
                (New-FakeHash -Number 3) = @{ Id = 'indicator--synthetic-0003'; Confidence = 79 }
                (New-FakeHash -Number 4) = @{ Id = 'indicator--synthetic-0004'; Confidence = 50 }
                (New-FakeHash -Number 5) = @{ Id = 'indicator--synthetic-0005'; Confidence = 49 }
            }
            Reset-Scenario -PartnerHash @(1..6 | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.scope.total | Should -Be 6
            @($result.findings) | Should -HaveCount 5
            (@($result.findings | ForEach-Object { $_.severity }) -join ',') | Should -BeExactly 'high,high,medium,medium,low'
            (@($result.findings | ForEach-Object { $_.evidenceRef }) -join ',') | Should -BeExactly (@(1..5 | ForEach-Object { 'ThreatIntelIndicators:indicator--synthetic-000' + $_ }) -join ',')
            foreach ($finding in @($result.findings)) { $finding.category | Should -BeExactly 'threat-intel' }
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
        }

        It 'carries the confidence of each indicator as its exact fraction of 1 in the finding that the engine returns, never rounded' {
            $cases = @(@(0, 0), @(1, 0.01), @(55, 0.55), @(72.5, 0.725), @(73, 0.73), @(80, 0.8), @(99, 0.99), @(100, 1))
            $indicators = @{}
            for ($index = 0; $index -lt $cases.Count; $index++) {
                $indicators[(New-FakeHash -Number ($index + 1))] = @{ Id = ('indicator--synthetic-{0:D4}' -f ($index + 1)); Confidence = $cases[$index][0] }
            }
            Reset-Scenario -PartnerHash @(1..$cases.Count | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $result = Invoke-Engine -Context (New-TiContext)
            @($result.findings) | Should -HaveCount $cases.Count
            for ($index = 0; $index -lt $cases.Count; $index++) {
                $finding = @($result.findings | Where-Object { $_.evidenceRef -ceq ('ThreatIntelIndicators:indicator--synthetic-{0:D4}' -f ($index + 1)) })
                $finding | Should -HaveCount 1
                $finding[0].confidence | Should -Be $cases[$index][1] -Because "a confidence of $($cases[$index][0]) is the fraction $($cases[$index][1])"
            }
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
        }

        It 'numbers the findings in the order it reports them, highest severity first, then by evidence whatever the order of the answer, and gives the same answer twice' {
            $indicators = @{
                (New-FakeHash -Number 1) = @{ Id = 'indicator--synthetic-0001'; Confidence = 10 }
                (New-FakeHash -Number 2) = @{ Id = 'indicator--synthetic-0003'; Confidence = 90 }
                (New-FakeHash -Number 3) = @{ Id = 'indicator--synthetic-0002'; Confidence = 90 }
            }
            $answers = foreach ($run in 1..2) {
                Reset-Scenario -PartnerHash @(1..3 | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
                $result = Invoke-Engine -Context (New-TiContext)
                (@($result.findings | ForEach-Object { '{0}={1}:{2}' -f $_.id, $_.severity, $_.evidenceRef }) -join ' ')
            }
            @($answers)[0] | Should -BeExactly @($answers)[1]
            @($answers)[0] | Should -BeExactly 'defender-ti-001=high:ThreatIntelIndicators:indicator--synthetic-0002 defender-ti-002=high:ThreatIntelIndicators:indicator--synthetic-0003 defender-ti-003=low:ThreatIntelIndicators:indicator--synthetic-0001'
        }

        It 'reports a match whose confidence the indicator does not give as medium, listed after the high matches and before the low ones' {
            $indicators = @{
                (New-FakeHash -Number 1) = @{ Id = 'indicator--synthetic-0001'; Confidence = $null }
                (New-FakeHash -Number 2) = @{ Id = 'indicator--synthetic-0002'; Confidence = 95 }
                (New-FakeHash -Number 3) = @{ Id = 'indicator--synthetic-0003'; Confidence = 20 }
            }
            Reset-Scenario -PartnerHash @(1..3 | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $result = Invoke-Engine -Context (New-TiContext)
            (@($result.findings | ForEach-Object { $_.severity }) -join ',') | Should -BeExactly 'high,medium,low'
            $result.findings[1].PSObject.Properties.Name | Should -Not -Contain 'confidence'
        }

        It 'lists a medium match that has no confidence after a medium match that has one, whatever their evidence' {
            $indicators = @{
                (New-FakeHash -Number 1) = @{ Id = 'indicator--synthetic-0001'; Confidence = $null }
                (New-FakeHash -Number 2) = @{ Id = 'indicator--synthetic-0002'; Confidence = 60 }
            }
            Reset-Scenario -PartnerHash @(1..2 | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $result = Invoke-Engine -Context (New-TiContext)
            (@($result.findings | ForEach-Object { $_.severity }) -join ',') | Should -BeExactly 'medium,medium'
            (@($result.findings | ForEach-Object { '{0}={1}' -f $_.id, $_.evidenceRef }) -join ' ') | Should -BeExactly 'defender-ti-001=ThreatIntelIndicators:indicator--synthetic-0002 defender-ti-002=ThreatIntelIndicators:indicator--synthetic-0001'
        }

        It 'takes the severity thresholds from the options' {
            $indicators = @{
                (New-FakeHash -Number 1) = @{ Id = 'indicator--synthetic-0001'; Confidence = 95 }
                (New-FakeHash -Number 2) = @{ Id = 'indicator--synthetic-0002'; Confidence = 80 }
                (New-FakeHash -Number 3) = @{ Id = 'indicator--synthetic-0003'; Confidence = 55 }
                (New-FakeHash -Number 4) = @{ Id = 'indicator--synthetic-0004'; Confidence = 40 }
            }
            Reset-Scenario -PartnerHash @(1..4 | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $result = Invoke-Engine -Context (New-TiContext) -Option @{ highConfidence = 90; mediumConfidence = 60 }
            (@($result.findings | ForEach-Object { $_.severity }) -join ',') | Should -BeExactly 'high,medium,low,low'
        }

        It 'reports one finding for an indicator that two hashes match, with the higher of the two confidences' {
            $indicators = @{
                (New-FakeHash -Number 1) = @{ Id = 'indicator--synthetic-0001'; Confidence = 55 }
                (New-FakeHash -Number 2) = @{ Id = 'indicator--synthetic-0001'; Confidence = 85 }
                (New-FakeHash -Number 3) = @{ Id = 'indicator--synthetic-0002'; Confidence = 40 }
            }
            Reset-Scenario -PartnerHash @(1..3 | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $result = Invoke-Engine -Context (New-TiContext)
            @($result.findings) | Should -HaveCount 2
            (@($result.findings | ForEach-Object { '{0}={1}:{2}' -f $_.id, $_.evidenceRef, $_.severity }) -join ' ') | Should -BeExactly 'defender-ti-001=ThreatIntelIndicators:indicator--synthetic-0001:high defender-ti-002=ThreatIntelIndicators:indicator--synthetic-0002:low'
            $result.coverage.scope.inspected | Should -Be 3
        }

        It 'keeps each match whose indicator id cannot be read as a finding of its own' {
            $indicators = @{
                (New-FakeHash -Number 1) = @{ Id = 'bad id one'; Confidence = 90 }
                (New-FakeHash -Number 2) = @{ Id = 'bad id two'; Confidence = 90 }
            }
            Reset-Scenario -PartnerHash @(1..2 | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $result = Invoke-Engine -Context (New-TiContext)
            @($result.findings) | Should -HaveCount 2
            foreach ($finding in @($result.findings)) { $finding.evidenceRef | Should -BeExactly 'ThreatIntelIndicators:unreadable-id' }
            (@($result.findings | ForEach-Object { $_.id }) -join ',') | Should -BeExactly 'defender-ti-001,defender-ti-002'
            (ConvertTo-Json -InputObject $result -Depth 20 -Compress) | Should -Not -Match 'bad id'
        }

        It 'never puts a file hash, a feed text or a query result into the result, only the indicator ids' {
            $indicators = @{ (New-FakeHash -Number 1) = @{ Id = 'indicator--synthetic-0001'; Confidence = 90 } }
            Reset-Scenario -PartnerHash @(1..3 | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $result = Invoke-Engine -Context (New-TiContext)
            $text = ConvertTo-Json -InputObject $result -Depth 20 -Compress
            foreach ($number in 1..3) { $text.Contains((New-FakeHash -Number $number)) | Should -BeFalse -Because 'a result holds counts and ids, not the data it matched' }
            $text | Should -Not -Match 'datatable|ThreatIntelIndicators \|'
        }

        It 'lists at most maxFindings findings, the highest first, and says in an info finding how many it left out; the coverage stays complete' {
            $indicators = @{}
            foreach ($number in 1..5) { $indicators[(New-FakeHash -Number $number)] = @{ Id = 'indicator--synthetic-000' + $number; Confidence = 50 + $number * 10 } }
            Reset-Scenario -PartnerHash @(1..5 | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $result = Invoke-Engine -Context (New-TiContext) -Option @{ maxFindings = 2 }
            @($result.findings) | Should -HaveCount 3
            (@($result.findings | Select-Object -First 2 | ForEach-Object { $_.evidenceRef }) -join ',') | Should -BeExactly 'ThreatIntelIndicators:indicator--synthetic-0005,ThreatIntelIndicators:indicator--synthetic-0004'
            $result.findings[2].id | Should -BeExactly 'defender-ti-cap'
            $result.findings[2].severity | Should -BeExactly 'info'
            $result.findings[2].title | Should -Match '3 further matches'
            $result.coverage.state | Should -BeExactly 'complete'
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
        }

        It 'adds no info finding when the matches fit under maxFindings (the cap is exactly reached)' {
            $indicators = @{}
            foreach ($number in 1..3) { $indicators[(New-FakeHash -Number $number)] = @{ Id = 'indicator--synthetic-000' + $number; Confidence = 90 } }
            Reset-Scenario -PartnerHash @(1..3 | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $result = Invoke-Engine -Context (New-TiContext) -Option @{ maxFindings = 3 }
            @($result.findings) | Should -HaveCount 3
            @($result.findings | Where-Object { $_.id -ceq 'defender-ti-cap' }) | Should -HaveCount 0
        }

        It 'says in the info finding that one match is left out, in the singular, when the matches are one more than maxFindings' {
            $indicators = @{}
            foreach ($number in 1..3) { $indicators[(New-FakeHash -Number $number)] = @{ Id = 'indicator--synthetic-000' + $number; Confidence = 90 } }
            Reset-Scenario -PartnerHash @(1..3 | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $result = Invoke-Engine -Context (New-TiContext) -Option @{ maxFindings = 2 }
            @($result.findings) | Should -HaveCount 3
            $result.findings[2].id | Should -BeExactly 'defender-ti-cap'
            $result.findings[2].title | Should -BeExactly '1 further match is not listed (maxFindings is 2)'
            $result.coverage.state | Should -BeExactly 'complete'
        }

        It 'sends the hashes in batches of 100, once each, in ordinal order whatever the order of the partner table, and is complete when every batch answered' {
            Reset-Scenario -PartnerHash @(250..1 | ForEach-Object { New-FakeHash -Number $_ })
            $result = Invoke-Engine -Context (New-TiContext)
            $queries = @(Get-QueryText -Containing 'datatable')
            $queries | Should -HaveCount 3
            $sent = foreach ($query in $queries) { @([regex]::Matches($query, '"([0-9a-f]{64})"') | ForEach-Object { $_.Groups[1].Value }) }
            @($sent) | Should -HaveCount 250
            @($sent | Select-Object -Unique) | Should -HaveCount 250
            (@($queries | ForEach-Object { ([regex]::Matches($_, '"([0-9a-f]{64})"')).Count }) -join ',') | Should -BeExactly '100,100,50'
            $sorted = @($sent)
            [array]::Sort($sorted, [System.StringComparer]::Ordinal)
            ($sent -join ',') | Should -BeExactly ($sorted -join ',')
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.scope.total | Should -Be 250
            $result.coverage.scope.inspected | Should -Be 250
        }

        It 'reads the partner table in the lookback of the options, in the query and in the timespan, and the indicators over 14 days' {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $null = Invoke-Engine -Context (New-TiContext) -Option @{ lookbackHours = 6 }
            $partner = @($state.Calls | Where-Object { $_.Query -match 'IocHashes' })
            $partner | Should -HaveCount 1
            $partner[0].Query | Should -Match 'TimeGenerated\s*>=\s*ago\(6h\)'
            (ConvertFrom-Json -InputObject $partner[0].Body).timespan | Should -BeExactly 'PT6H'
            $match = @($state.Calls | Where-Object { $_.Query -match 'datatable' })
            $match | Should -HaveCount 1
            (ConvertFrom-Json -InputObject $match[0].Body).timespan | Should -BeExactly 'P14D'
        }

        It 'writes a lookback of <Hours> hours into the timespan of the partner read as the ISO 8601 duration <Span>' -ForEach @(
            @{ Hours = 1; Span = 'PT1H' }
            @{ Hours = 6; Span = 'PT6H' }
            @{ Hours = 23; Span = 'PT23H' }
            @{ Hours = 24; Span = 'P1D' }
            @{ Hours = 36; Span = 'P1DT12H' }
            @{ Hours = 720; Span = 'P30D' }
        ) {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $null = Invoke-Engine -Context (New-TiContext) -Option @{ lookbackHours = $Hours }
            $partner = @($state.Calls | Where-Object { $_.Query -match 'IocHashes' })
            $partner | Should -HaveCount 1
            $partner[0].Query | Should -Match ('TimeGenerated\s*>=\s*ago\(' + $Hours + 'h\)')
            (ConvertFrom-Json -InputObject $partner[0].Body).timespan | Should -BeExactly $Span
        }

        It 'reads the table that the option names, and the default is the documented partner table' {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $null = Invoke-Engine -Context (New-TiContext)
            @($state.Calls | Where-Object { $_.Query -match 'IocHashes' })[0].Query | Should -Match '^LitwareThreatDetection_CL\s*\r?\n'
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $null = Invoke-Engine -Context (New-TiContext) -Option @{ partnerHashTable = 'OtherPartnerThreatDetection_CL' }
            @($state.Calls | Where-Object { $_.Query -match 'IocHashes' })[0].Query | Should -Match '^OtherPartnerThreatDetection_CL\s*\r?\n'
        }

        It 'reads the partner table with exactly this query: the shape was never run against a live table, so a change to it is a decision' {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $null = Invoke-Engine -Context (New-TiContext)
            $partner = @($state.Calls | Where-Object { $_.Query -match 'IocHashes' })
            $partner | Should -HaveCount 1
            $expected = @(
                'LitwareThreatDetection_CL'
                '| where TimeGenerated >= ago(24h)'
                '| where isnotempty(IocHashes)'
                '| mv-expand IocHash = IocHashes to typeof(string)'
                '| where isnotempty(IocHash)'
                '| distinct IocHash'
                '| sort by IocHash asc'
            ) -join "`n"
            $partner[0].Query | Should -BeExactly $expected
        }

        It 'reads the workspace once and queries only the partner table and ThreatIntelIndicators' {
            Reset-Scenario -PartnerHash @(1..150 | ForEach-Object { New-FakeHash -Number $_ })
            $null = Invoke-Engine -Context (New-TiContext)
            @($state.Calls | Where-Object { $_.Method -ceq 'GET' }) | Should -HaveCount 1
            foreach ($call in @($state.Calls | Where-Object { $_.Method -ceq 'POST' })) {
                $call.Query | Should -Match '^(LitwareThreatDetection_CL|ThreatIntelIndicators|let ioc_lookBack)'
                $call.Query.IndexOf($script:LegacyTable, [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
                $call.Resource | Should -BeExactly 'https://api.loganalytics.io'
            }
        }
    }

    Describe 'what is never sent to Azure: a value that is no hash' {

        It 'counts a value that is no SHA-256 hash as skipped, lowers the coverage to partial(invalid-hash) and sends it nowhere' {
            $good1 = New-FakeHash -Number 1
            $good2 = New-FakeHash -Number 2
            $bad = @('not-a-hash', ('0' * 63), 'X"; print 1 //', ('e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855' + "`n"))
            Reset-Scenario -PartnerHash (@($good1) + $bad + @($good2))
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'invalid-hash'
            $result.coverage.scope.total | Should -Be 6
            $result.coverage.scope.inspected | Should -Be 2
            $result.coverage.scope.skipped | Should -Be 4
            $result.coverage.fraction | Should -BeGreaterThan 0.33
            $result.coverage.fraction | Should -BeLessThan 0.34
            foreach ($call in @($state.Calls)) {
                foreach ($value in @('not-a-hash', 'print 1', 'e3b0c442')) { $call.Query.Contains($value) | Should -BeFalse -Because "$value must not reach a query" }
            }
            @(Get-QueryText -Containing 'datatable') | Should -HaveCount 1
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
        }

        It 'is partial with nothing inspected, and sends no match query, when no value is a hash' {
            Reset-Scenario -PartnerHash @('nothing', 'at all')
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'invalid-hash'
            $result.coverage.scope.inspected | Should -Be 0
            $result.coverage.fraction | Should -Be 0
            @(Get-QueryText -Containing 'datatable') | Should -HaveCount 0
        }

        It 'accepts a hash in upper case, sends it in lower case and counts a hash that differs only in letter case once' {
            $upper = 'ABCDEF' + ('0' * 58)
            Reset-Scenario -PartnerHash @($upper, $upper.ToLowerInvariant(), (New-FakeHash -Number 9))
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.scope.total | Should -Be 2
            $result.coverage.state | Should -BeExactly 'complete'
            $query = @(Get-QueryText -Containing 'datatable')[0]
            $query.Contains($upper) | Should -BeFalse
            ([regex]::Matches($query, [regex]::Escape('"' + $upper.ToLowerInvariant() + '"'))).Count | Should -Be 1
        }

        It 'counts a value only once however often the partner table holds it' {
            $one = New-FakeHash -Number 1
            Reset-Scenario -PartnerHash @($one, $one, $one, 'junk', 'junk')
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.scope.total | Should -Be 2
            $result.coverage.scope.inspected | Should -Be 1
            $result.coverage.scope.skipped | Should -Be 1
        }
    }

    Describe 'the coverage is never better than what was read' {

        It 'keeps what the batches found and reports partial(timeout) when the deadline passes between two batches' {
            $indicators = @{ (New-FakeHash -Number 3) = @{ Id = 'indicator--synthetic-0003'; Confidence = 90 }; (New-FakeHash -Number 150) = @{ Id = 'indicator--synthetic-0150'; Confidence = 90 } }
            $context = New-TiContext
            Reset-Scenario -PartnerHash @(1..250 | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators -Context $context
            $state.ExpireAfterQuery = 1
            $result = Invoke-Engine -Context $context
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'timeout'
            $result.coverage.scope.total | Should -Be 250
            $result.coverage.scope.inspected | Should -Be 100
            $result.coverage.scope.timedOut | Should -Be 150
            $result.coverage.scope.failed | Should -Be 0
            $result.coverage.fraction | Should -Be 0.4
            @($result.findings) | Should -HaveCount 1
            $result.findings[0].evidenceRef | Should -BeExactly 'ThreatIntelIndicators:indicator--synthetic-0003'
            @(Get-QueryText -Containing 'datatable') | Should -HaveCount 1
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
        }

        It 'is unavailable(timeout) when the deadline has passed before the first call, and nothing is sent' {
            $context = New-TiContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-5))
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $result = Invoke-Engine -Context $context
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'timeout'
            $state.Calls | Should -HaveCount 0
        }

        It 'is unavailable(timeout) when the deadline passes after the partner read and before the first match query' {
            $context = New-TiContext
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1) -Context $context
            $state.ExpireAfterQuery = 0
            # A closure copies the variables of the scope it is made in, and $state belongs to a scope above this one: take a local name.
            $live = $state
            $partnerThenExpire = @{
                Method  = 'POST'
                Pattern = '/query$'
                Query   = 'ThreatDetection_CL'
                Respond = ({
                        $table = [ordered]@{ name = 'PrimaryResult'; columns = @([ordered]@{ name = 'IocHash'; type = 'string' }); rows = @(, @(('0' * 63) + '1')) }
                        $live.Context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1)
                        @{ ExitCode = 0; Output = @(ConvertTo-Json -InputObject ([ordered]@{ tables = @($table) }) -Depth 10 -Compress) }
                    }.GetNewClosure())
            }
            $state.Handlers = @($script:WorkspaceHandler, $partnerThenExpire, $script:TiHandler)
            $result = Invoke-Engine -Context $context
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'timeout'
            @(Get-QueryText -Containing 'datatable') | Should -HaveCount 0
        }

        It 'keeps the first batch and reports partial(query-failed) when a later batch fails: the failed batch and the rest are counted as failed' {
            $indicators = @{ (New-FakeHash -Number 3) = @{ Id = 'indicator--synthetic-0003'; Confidence = 90 } }
            Reset-Scenario -PartnerHash @(1..250 | ForEach-Object { New-FakeHash -Number $_ }) -Indicator $indicators
            $state.FailOnQuery = 2
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'query-failed'
            $result.coverage.scope.total | Should -Be 250
            $result.coverage.scope.inspected | Should -Be 100
            $result.coverage.scope.failed | Should -Be 150
            $result.coverage.scope.timedOut | Should -Be 0
            @($result.findings) | Should -HaveCount 1
            @(Get-QueryText -Containing 'datatable') | Should -HaveCount 2 -Because 'the module stops at the first failed batch'
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
        }

        It 'is unavailable(engine-error) when the first batch fails, whatever else is wrong: nothing was inspected' {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $state.TiMode = 'server-error'
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'engine-error'
        }

        It 'treats an answer that the service marks as partial as a failed read, never as a complete one' {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $state.TiMode = 'partial'
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'engine-error'
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $state.PartnerMode = 'partial'
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'engine-error'
            @(Get-QueryText -Containing 'datatable') | Should -HaveCount 0
        }

        It 'always accounts for every hash: total is inspected plus skipped plus timed out plus failed' {
            $cases = @(
                @{ Hashes = 0..5 | ForEach-Object { New-FakeHash -Number $_ }; Mode = 'ok'; Fail = 0; Expire = 0 }
                @{ Hashes = (1..250 | ForEach-Object { New-FakeHash -Number $_ }) + @('junk', 'more junk'); Mode = 'ok'; Fail = 2; Expire = 0 }
                @{ Hashes = (1..250 | ForEach-Object { New-FakeHash -Number $_ }) + @('junk'); Mode = 'ok'; Fail = 0; Expire = 1 }
                @{ Hashes = (1..120 | ForEach-Object { New-FakeHash -Number $_ }); Mode = 'ok'; Fail = 0; Expire = 1 }
            )
            foreach ($case in $cases) {
                $context = New-TiContext
                Reset-Scenario -PartnerHash $case.Hashes -Context $context
                $state.FailOnQuery = $case.Fail
                $state.ExpireAfterQuery = $case.Expire
                $result = Invoke-Engine -Context $context
                $scope = $result.coverage.scope
                ($scope.inspected + $scope.skipped + $scope.timedOut + $scope.failed) | Should -Be $scope.total
                if ($result.coverage.state -ceq 'complete') { $scope.inspected | Should -Be $scope.total }
                else { $result.coverage.fraction | Should -BeLessThan 1 }
            }
        }
    }

    Describe 'unavailable(rbac)' {

        It 'is the result when the partner results read is refused (HTTP 403)' {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $state.PartnerMode = 'forbidden'
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'rbac'
        }

        It 'is the result when the indicator read is refused (HTTP 403)' {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $state.TiMode = 'forbidden'
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'rbac'
            $result.findings | Should -HaveCount 0
        }

        It 'is the result when the workspace read is refused (HTTP 403), and no query is sent' {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $forbidden = $script:ForbiddenText
            $state.Handlers = @(@{ Method = 'GET'; Pattern = 'OperationalInsights/workspaces/'; Respond = ({ @{ ExitCode = 1; Output = @($forbidden) } }.GetNewClosure()) })
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'rbac'
            @($state.Calls | Where-Object { $_.Method -ceq 'POST' }) | Should -HaveCount 0
        }
    }

    Describe 'unavailable(engine-error)' {

        It 'is the result when the partner read fails for another reason (HTTP 500)' {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $state.PartnerMode = 'server-error'
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'engine-error'
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
        }

        It 'is the result under the no-Azure guard, where every az call exits 9: the module catches ScanAzRestFailed and does not throw' {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $state.Handlers = $script:ExitNineHandlers
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'engine-error'
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
        }
    }

    Describe 'a failed read is unavailable(rbac) only for HTTP 401 and 403' {

        It 'reads <Why> on the <Site> as unavailable(<Reason>), and nothing was inspected' -ForEach $script:FailedReadSiteCases {
            Reset-Scenario -PartnerHash @(New-FakeHash -Number 1)
            $failure = $Text
            $exitCode = $ExitCode
            $respond = ({ @{ ExitCode = $exitCode; Output = @($failure) } }.GetNewClosure())
            switch -CaseSensitive ($Site) {
                'workspace read' {
                    $state.Handlers = @(@{ Method = 'GET'; Pattern = 'OperationalInsights/workspaces/'; Respond = $respond })
                }
                'partner read' {
                    $state.Handlers = @($script:WorkspaceHandler, @{ Method = 'POST'; Pattern = '/query$'; Query = 'ThreatDetection_CL'; Respond = $respond }, $script:TiHandler)
                }
                'first match batch' {
                    $state.Handlers = @($script:WorkspaceHandler, $script:PartnerHandler, @{ Method = 'POST'; Pattern = '/query$'; Query = 'datatable'; Respond = $respond }, $script:TiHandler)
                }
            }
            $result = Invoke-Engine -Context (New-TiContext)
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly $Reason
            @($result.findings) | Should -HaveCount 0
            Get-ResultProblem -Result $result | Should -BeNullOrEmpty
        }
    }

    Describe 'what the module is allowed to do' {

        It 'makes only reads: no PUT, PATCH or DELETE, and a POST only to the Log Analytics query endpoint (the fake az records a violation for anything else)' {
            Reset-Scenario -PartnerHash @(1..150 | ForEach-Object { New-FakeHash -Number $_ })
            $null = Invoke-Engine -Context (New-TiContext)
            $methods = @($state.Calls | ForEach-Object { $_.Method } | Select-Object -Unique | Sort-Object)
            ($methods -join ',') | Should -BeExactly 'GET,POST'
            foreach ($call in @($state.Calls | Where-Object { $_.Method -ceq 'POST' })) { $call.Url | Should -Match '^https://api\.loganalytics\.io/v1/workspaces/[^/?]+/query$' }
            foreach ($call in @($state.Calls | Where-Object { $_.Method -ceq 'GET' })) { $call.Url | Should -Match '/providers/Microsoft\.OperationalInsights/workspaces/[^/?]+\?api-version=' }
        }

        It 'would be caught if it wrote toward Azure: a request that is not the workspace read or a query is a violation (control)' {
            $before = $state.Violations.Count
            $state.Handlers = @(@{ Method = 'PUT'; Pattern = '.'; Respond = ({ @{ ExitCode = 0; Output = @('{}') } }) })
            $null = Invoke-ScanAzRest -Context (New-TiContext) -Method PUT -Uri 'https://management.azure.com/control?api-version=1'
            $state.Violations.Count | Should -BeGreaterThan $before
            $state.Violations.Clear()
            # The control must not enter the call set of the file.
            $null = $state.Seen.Remove('https://management.azure.com/control PUT')
        }

        It 'does not alter the context it is given' {
            Reset-Scenario -PartnerHash @(1..3 | ForEach-Object { New-FakeHash -Number $_ })
            $context = New-TiContext
            $before = ConvertTo-Json -InputObject $context -Depth 5 -Compress
            $null = Invoke-Engine -Context $context
            (ConvertTo-Json -InputObject $context -Depth 5 -Compress) | Should -BeExactly $before
        }

        It 'returns a valid scan result under -WhatIf too: it only reads, so a what-if has nothing to withhold' {
            Reset-Scenario -PartnerHash @(1..3 | ForEach-Object { New-FakeHash -Number $_ })
            $output = @(& $script:EnginePath -Context (New-TiContext) -Options @{} -WhatIf)
            $output | Should -HaveCount 1
            $output[0].coverage.state | Should -BeExactly 'complete'
            Get-ResultProblem -Result $output[0] | Should -BeNullOrEmpty
        }

        It 'has a source that <Label> keeps clean: no Write-Host, no empty catch, no write, delete, network or token command, only ASCII, no GUID' -ForEach $script:SourceFileCases {
            $path = Join-Path $script:RepoRoot @Segments
            $text = [System.IO.File]::ReadAllText($path)
            [regex]::IsMatch($text, '[^\x00-\x7F]') | Should -BeFalse -Because 'the file is ASCII'
            [regex]::IsMatch($text, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') | Should -BeFalse -Because 'no script under src/scripts/dr-pipeline may hold a GUID literal'
            $text.IndexOf($script:LegacyTable, [System.StringComparison]::OrdinalIgnoreCase) | Should -Be -1
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
            @($errors) | Should -HaveCount 0
            $code = @($tokens | Where-Object { $_.Kind -ne [System.Management.Automation.Language.TokenKind]::Comment } | ForEach-Object { $_.Text }) -join "`n"
            [regex]::IsMatch($code, 'catch\s*(\[[^\]]+\]\s*)?\{\s*\}') | Should -BeFalse
            $commands = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
            @($commands | Where-Object { [regex]::IsMatch($_, $script:ForbiddenCommandPattern, 'IgnoreCase') }) | Should -HaveCount 0
            [regex]::IsMatch($code, '(?i)get-access-token|\bBearer\b|\bAuthorization\b|ConvertFrom-SecureString|\bdelete\b') | Should -BeFalse
        }

        It 'reaches Azure only through ScanQuery and the wrapper: it imports the three modules of the Scan station and no other' {
            $text = [System.IO.File]::ReadAllText($script:EnginePath)
            $imports = @([regex]::Matches($text, "(?m)^\s*Import-Module\s+\(Join-Path\s+\`$libDir\s+'([^']+)'\)") | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
            ($imports -join ',') | Should -BeExactly 'ScanEngine.Common.psm1,ScanQuery.psm1,ScanThreatIntel.psm1'
            @([regex]::Matches($text, 'Import-Module')).Count | Should -Be 3
            $text | Should -Not -Match '-Force'
        }
    }

    Describe 'the call set' {

        It 'made exactly the calls of callset.json (keep this It last): the workspace read and the Log Analytics query, and nothing that writes' {
            $expected = @((Get-Content -LiteralPath $script:CallsetPath -Raw | ConvertFrom-Json).calls | ForEach-Object { '{0} {1}' -f $_.url, $_.method })
            $actual = [string[]]@($state.Seen)
            [array]::Sort($actual, [System.StringComparer]::Ordinal)
            ($actual -join "`n") | Should -BeExactly ($expected -join "`n")
            @($actual | Where-Object { $_ -match ' (PUT|PATCH|DELETE)$' }) | Should -HaveCount 0
        }

        It 'is in the format of the call set file: schemaVersion, module and calls, each call a method in upper case and a url without a query string, sorted by url then method' {
            $callset = Get-Content -LiteralPath $script:CallsetPath -Raw | ConvertFrom-Json
            $callset.schemaVersion | Should -BeExactly '1.0'
            $callset.module | Should -BeExactly 'defender-ti'
            # Not named keys: a hashtable key called keys hides the Keys member of the hashtable.
            $callKeys = @($callset.calls | ForEach-Object { $_.url + ' ' + $_.method })
            $sorted = [string[]]@($callKeys)
            [array]::Sort($sorted, [System.StringComparer]::Ordinal)
            ($callKeys -join "`n") | Should -BeExactly ($sorted -join "`n")
            foreach ($call in @($callset.calls)) {
                $call.method | Should -MatchExactly '^(GET|POST)\z'
                $call.url | Should -Not -Match '\?'
                @($call.PSObject.Properties.Name | Sort-Object) -join ',' | Should -BeExactly 'method,url'
            }
        }
    }
}
