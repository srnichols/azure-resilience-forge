#Requires -Version 7.4
#Requires -Modules Pester

# ScanQuery.psm1 (Invoke-ScanAzGraph and Invoke-ScanLogQuery over the one Azure door of the scan foundation).
# What it guards: Invoke-ScanAzGraph posts one Resource Graph query per page through Invoke-ScanAzRest, follows the skip
# token, never sends an unscoped query, and stops at Context.DeadlineUtc (no call after it, the rows so far kept and
# Truncated set); Invoke-ScanLogQuery reads the workspace customer id once per workspace, posts the KQL to Log Analytics
# with the Log Analytics audience, applies the timespan and returns rows as objects; a missing table is the typed
# TableNotFound error and nothing else is: it needs -TableName, SEM0100 among the inner codes of the failure, and a
# probe query that fails with SEM0100 too; no function logs a token, a query text or an answer. az is never reached: a
# shim az that exits 9 stands first on the PATH, and the tests mock az in the scope of ScanEngine.Common, where the
# wrapper calls it. Every test writes only under $TestDrive.

BeforeDiscovery {
    $script:BadTableNameCases = @(
        @{ Name = 'a statement separator'; Value = 'Events_CL;print' }
        @{ Name = 'a space'; Value = 'Table Name' }
        @{ Name = 'a pipe'; Value = 'Table|take' }
        @{ Name = 'a leading digit'; Value = '1Table' }
        @{ Name = 'a dash'; Value = 'Table-Name' }
        @{ Name = 'a trailing line feed'; Value = "Table`n" }
        @{ Name = 'a leading underscore'; Value = '_Table' }
        @{ Name = 'a Kelvin sign in place of a K'; Value = ('Table' + [string][char]0x212A) }
        @{ Name = 'a soft hyphen'; Value = ('Tab' + [string][char]0xAD + 'le') }
        @{ Name = 'an Arabic-Indic digit'; Value = ('Table' + [string][char]0x0661) }
        @{ Name = '101 characters'; Value = ('T' * 101) }
        @{ Name = 'an empty string'; Value = '' }
    )
    $script:BadTimespanCases = @(
        @{ Name = 'a statement separator'; Value = 'P1D;drop' }
        @{ Name = 'a space'; Value = 'P1D P2D' }
        @{ Name = 'a trailing line feed'; Value = "P1D`n" }
        @{ Name = 'an empty string'; Value = '' }
        @{ Name = 'a quote'; Value = 'P1D"' }
        @{ Name = '101 characters'; Value = ('P' * 101) }
    )
    $script:BadPagingCases = @(
        @{ Name = 'a page size of 0'; Arguments = @{ PageSize = 0 } }
        @{ Name = 'a page size of 1001'; Arguments = @{ PageSize = 1001 } }
        @{ Name = 'zero pages'; Arguments = @{ MaxPages = 0 } }
        @{ Name = '101 pages'; Arguments = @{ MaxPages = 101 } }
    )
    $script:BadSubscriptionCases = @(
        @{ Name = 'text that is not an id'; Value = 'not-a-subscription' }
        @{ Name = 'an id with a trailing line feed'; Value = "00000000-0000-0000-0000-000000000003`n" }
        @{ Name = 'an empty id'; Value = '' }
        @{ Name = 'an id with an Arabic-Indic digit'; Value = ('11111111-1111-1111-1111-11111111111' + [string][char]0x0661) }
        @{ Name = 'two ids'; Value = '00000000-0000-0000-0000-000000000003,22222222-2222-2222-2222-222222222222' }
    )
    $script:BadWorkspaceCases = @(
        @{ Name = 'no WorkspaceResourceId at all'; Value = $null }
        @{ Name = 'an empty WorkspaceResourceId'; Value = '' }
        @{ Name = 'a resource id of another type'; Value = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-test/providers/Microsoft.Storage/storageAccounts/stscratch' }
        @{ Name = 'a resource id with a query string'; Value = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-test/providers/Microsoft.OperationalInsights/workspaces/log-test?x=1' }
        @{ Name = 'a resource id with a trailing line feed'; Value = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-test/providers/Microsoft.OperationalInsights/workspaces/log-test`n" }
        @{ Name = 'a resource id with an ampersand'; Value = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-test/providers/Microsoft.OperationalInsights/workspaces/log&test' }
        @{ Name = 'a resource id with a Kelvin sign'; Value = ('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-test/providers/Microsoft.OperationalInsights/workspaces/log-' + [string][char]0x212A + 'est') }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:CommonPath = Join-Path $script:LibDir 'ScanEngine.Common.psm1'
    $script:QueryPath = Join-Path $script:LibDir 'ScanQuery.psm1'
    $script:SubscriptionId = '00000000-0000-0000-0000-000000000003'
    $script:CustomerId = '22222222-2222-2222-2222-222222222222'

    # No real az: a shim first on the PATH that exits 9, and an empty Azure configuration folder.
    $script:Guard = Enter-NoAzureGuard -Root $TestDrive

    # The wrapper writes its temporary files to the temp folder: point that at $TestDrive so that a leftover is visible.
    $script:SavedTemp = @{ TMP = $env:TMP; TEMP = $env:TEMP; TMPDIR = $env:TMPDIR }
    $script:TempFolder = Join-Path $TestDrive 'tmp'
    $null = New-Item -ItemType Directory -Path $script:TempFolder -Force
    $env:TMP = $script:TempFolder
    $env:TEMP = $script:TempFolder
    $env:TMPDIR = $script:TempFolder

    # No -Force after a Mock exists: a forced import would discard the mock.
    Import-Module $script:CommonPath
    Import-Module $script:QueryPath

    function Get-TestContext {
        param(
            [AllowNull()][object]$DeadlineUtc = $null,
            [string]$WorkspaceName = ('log-' + [guid]::NewGuid().ToString('N')),
            [switch]$WithoutSubscription,
            [AllowNull()][object]$WorkspaceResourceId = '<default>'
        )
        $context = [pscustomobject]@{ RunId = 'run-test'; Region = 'westus3' }
        if (-not $WithoutSubscription) { Add-Member -InputObject $context -NotePropertyName 'SubscriptionId' -NotePropertyValue $script:SubscriptionId }
        if ($WorkspaceResourceId -is [string] -and $WorkspaceResourceId -ceq '<default>') {
            $WorkspaceResourceId = "/subscriptions/$script:SubscriptionId/resourceGroups/rg-test/providers/Microsoft.OperationalInsights/workspaces/$WorkspaceName"
        }
        if ($null -ne $WorkspaceResourceId) { Add-Member -InputObject $context -NotePropertyName 'WorkspaceResourceId' -NotePropertyValue $WorkspaceResourceId }
        if ($null -ne $DeadlineUtc) { Add-Member -InputObject $context -NotePropertyName 'DeadlineUtc' -NotePropertyValue $DeadlineUtc }
        $context
    }

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try {
            $null = & $Script
            $null
        }
        catch {
            $_
        }
    }

    # A refusal is a deliberate one: an ArgumentException that the function raises, or a failed parameter validation. A
    # command that does not exist, or a property that StrictMode cannot read, is not a refusal, so a test that only asks
    # "did it throw" cannot pass before the module is written.
    function Assert-Refusal {
        param([AllowNull()][object]$Failure)
        $Failure | Should -Not -BeNullOrEmpty
        $deliberate = $Failure.Exception -is [System.ArgumentException] -or $Failure.Exception -is [System.Management.Automation.ParameterBindingException]
        $deliberate | Should -BeTrue -Because "the failure should be an ArgumentException or a failed parameter binding, and it was $($Failure.Exception.GetType().FullName)"
    }

    # What the fake az answers: a successful body, or a failure in the text that az rest prints. The handlers of a test
    # hold these values built in advance: a handler body runs inside the mock and cannot call a function of this file.
    function Get-AzReply {
        param([AllowNull()][object]$Body = $null, [int]$ExitCode = 0, [string[]]$Text = @())
        $lines = if ($Text.Count -gt 0) { $Text } elseif ($null -ne $Body) { @(ConvertTo-Json -InputObject $Body -Depth 20 -Compress) } else { @() }
        @{ ExitCode = $ExitCode; Output = $lines }
    }

    function Get-AzFailure {
        param([string]$Phrase = 'Bad Request', [string[]]$Code = @('BadArgumentError'))
        $inner = @($Code | Select-Object -Skip 1 | ForEach-Object { '{"code":"' + $_ + '"}' }) -join ','
        Get-AzReply -ExitCode 1 -Text @(('ERROR: {0}({{"error":{{"code":"{1}","details":[{2}]}}}})' -f $Phrase, $Code[0], $inner))
    }

    function Get-LogAnswer {
        param([string[]]$Column = @('A'), [object[]]$Row = @(), [string]$ErrorCode = '')
        $answer = [ordered]@{ tables = @([ordered]@{ name = 'PrimaryResult'; columns = @($Column | ForEach-Object { [ordered]@{ name = $_; type = 'string' } }); rows = @($Row) }) }
        if ($ErrorCode) { $answer['error'] = [ordered]@{ code = $ErrorCode; message = 'partial' } }
        $answer
    }

    function Get-PageBody {
        param([object[]]$Row = @(), [string]$SkipToken = '', [string]$Truncated = 'false')
        $page = [ordered]@{ count = @($Row).Count; totalRecords = @($Row).Count; resultTruncated = $Truncated; data = @($Row) }
        if ($SkipToken) { $page['$skipToken'] = $SkipToken }
        $page
    }

    function Get-WorkspaceReply {
        param([AllowNull()][string]$CustomerId = $script:CustomerId)
        if ($CustomerId) { Get-AzReply -Body ([pscustomobject]@{ properties = [pscustomobject]@{ customerId = $CustomerId } }) }
        else { Get-AzReply -Body ([pscustomobject]@{ properties = [pscustomobject]@{} }) }
    }

    # A handler of the fake az: a method, a pattern for the url and a fixed reply built in advance.
    function Get-GraphHandler {
        param([Parameter(Mandatory)][hashtable]$Reply)
        @{ Method = 'POST'; Pattern = 'ResourceGraph'; Reply = $Reply }
    }

    function Get-WorkspaceHandler {
        param([Parameter(Mandatory)][hashtable]$Reply)
        @{ Method = 'GET'; Pattern = 'OperationalInsights/workspaces/'; Reply = $Reply }
    }

    function Get-QueryHandler {
        param([Parameter(Mandatory)][hashtable]$Reply)
        @{ Method = 'POST'; Pattern = '/query$'; Reply = $Reply }
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:Guard
    foreach ($name in @('TMP', 'TEMP', 'TMPDIR')) {
        if ($null -eq $script:SavedTemp[$name]) { Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:\$name" -Value $script:SavedTemp[$name] }
    }
}

Describe 'ScanQuery.psm1' {

    BeforeEach {
        # One fake az for the scope of ScanEngine.Common, where Invoke-ScanAzRest calls it. It is as strict as the real
        # one behind the Windows shim (an argument that cmd.exe reads as syntax is a violation), it reads each @file while
        # the file still exists, it answers from $state.Handlers (the first whose method and url pattern match, else a
        # violation), and it allows only the three requests that ScanQuery may make: GET of the workspace, POST of a
        # Resource Graph query, POST of a Log Analytics query. Anything else is a violation, so no test can write toward
        # Azure.
        $state = @{
            Calls      = [System.Collections.Generic.List[object]]::new()
            Violations = [System.Collections.Generic.List[string]]::new()
            Handlers   = @()
        }
        Mock az -ModuleName ScanEngine.Common -MockWith ({
                $arguments = @($args | ForEach-Object { "$_" })
                $call = [pscustomobject]@{ Method = ''; Url = ''; Resource = $null; Body = $null; Arguments = $arguments }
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
                            if (Test-Path -LiteralPath $file -PathType Leaf) { $call.Body = [System.IO.File]::ReadAllText($file) } else { $state.Violations.Add('the body file does not exist') }
                        }
                    }
                }
                $state.Calls.Add($call)
                $isWorkspace = $call.Method -ceq 'GET' -and $call.Url -cmatch '^https://management\.azure\.com/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.OperationalInsights/workspaces/[^/?]+\?api-version=[0-9a-z.-]+$'
                $isGraph = $call.Method -ceq 'POST' -and $call.Url -cmatch '^https://management\.azure\.com/providers/Microsoft\.ResourceGraph/resources\?api-version=[0-9a-z.-]+$'
                $isLog = $call.Method -ceq 'POST' -and $call.Url -cmatch '^https://api\.loganalytics\.io/v1/workspaces/[^/?]+/query$'
                if (-not ($isWorkspace -or $isGraph -or $isLog)) { $state.Violations.Add("a call that ScanQuery must never make: $($call.Method) $($call.Url)") }
                $handler = @($state.Handlers | Where-Object { $_.Method -ceq $call.Method -and $call.Url -match $_.Pattern }) | Select-Object -First 1
                if ($null -eq $handler) {
                    $state.Violations.Add("no handler for $($call.Method) $($call.Url)")
                    $global:LASTEXITCODE = 1
                    return 'ERROR: Not Found'
                }
                $reply = if ($handler.ContainsKey('Reply')) { $handler.Reply } else { & $handler.Respond $call }
                $global:LASTEXITCODE = $reply.ExitCode
                $reply.Output
            }.GetNewClosure())
    }

    AfterEach {
        $state.Violations | Should -HaveCount 0 -Because 'the fake az rejects what the real one would damage and any call ScanQuery must not make'
        $leftover = @(Get-ChildItem -LiteralPath $script:TempFolder -Force)
        foreach ($item in $leftover) { Remove-Item -LiteralPath $item.FullName -Force }
        $leftover | Should -HaveCount 0 -Because 'the wrapper removes its temporary files in a finally block'
    }

    Describe 'the module surface' {

        It 'exports exactly the two documented functions' {
            $exported = @((Get-Module ScanQuery).ExportedFunctions.Keys | Sort-Object)
            ($exported -join ',') | Should -BeExactly 'Invoke-ScanAzGraph,Invoke-ScanLogQuery'
        }

        It 'documents every parameter of both functions (later plans read the signature from the help)' {
            foreach ($name in @('Invoke-ScanAzGraph', 'Invoke-ScanLogQuery')) {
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

        It 'names each api-version, the audience and the missing-table code once, as module constants' {
            InModuleScope ScanQuery {
                $script:ResourceGraphApiVersion | Should -Match '^[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?$'
                $script:WorkspaceApiVersion | Should -Match '^[0-9]{4}-[0-9]{2}-[0-9]{2}(-preview)?$'
                $script:LogAnalyticsResource | Should -BeExactly 'https://api.loganalytics.io'
                $script:MissingTableInnerCode | Should -BeExactly 'SEM0100'
            }
        }

        It 'calls Azure only through Invoke-ScanAzRest: the module text holds no az call, no REST cmdlet and no output cmdlet' {
            $text = Get-Content -LiteralPath $script:QueryPath -Raw
            $code = [regex]::Replace($text, '(?s)<#.*?#>', '')
            $code = [regex]::Replace($code, '(?m)^\s*#.*$', '')
            $code | Should -Not -Match '(?i)(^|[\s;(&|])az\s+(rest|login|account|group|resource|deployment)\b'
            $code | Should -Not -Match '\b(Invoke-RestMethod|Invoke-WebRequest|Start-Process|curl|Write-Host|Write-Output|Write-Verbose|Write-Debug|Write-Information|Write-Warning|Out-Host|Out-File|Set-Content|Add-Content)\b'
            $code | Should -Match 'Invoke-ScanAzRest'
        }

        It 'holds no GUID literal, no non-ASCII character, no empty catch block and no exported variable' {
            $text = Get-Content -LiteralPath $script:QueryPath -Raw
            [regex]::IsMatch($text, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') | Should -BeFalse -Because 'no script under src/scripts/dr-pipeline may hold a GUID literal'
            [regex]::IsMatch($text, '[^\x00-\x7F]') | Should -BeFalse
            [regex]::IsMatch($text, 'catch\s*(\[[^\]]+\]\s*)?\{\s*\}') | Should -BeFalse
            $text | Should -Not -Match 'Export-ModuleMember\s+-(Variable|Alias)'
        }
    }

    Describe 'Invoke-ScanAzGraph' {

        BeforeEach {
            $state.Handlers = @(Get-GraphHandler -Reply (Get-AzReply -Body (Get-PageBody -Row @([pscustomobject]@{ id = 'a' }))))
        }

        It 'reaches the mocked az exactly once (proof that no real az can run in this suite)' {
            $null = Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources | project id'
            Should -Invoke az -ModuleName ScanEngine.Common -Exactly 1 -Scope It
            $state.Calls | Should -HaveCount 1
        }

        It 'posts the query to the Resource Graph endpoint on the named api-version, asking for objects and the page size' {
            $null = Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources | project id'
            $version = InModuleScope ScanQuery { $script:ResourceGraphApiVersion }
            $call = $state.Calls[0]
            $call.Method | Should -BeExactly 'POST'
            $call.Url | Should -BeExactly "https://management.azure.com/providers/Microsoft.ResourceGraph/resources?api-version=$version"
            $call.Resource | Should -BeNullOrEmpty
            $body = $call.Body | ConvertFrom-Json
            $body.query | Should -BeExactly 'resources | project id'
            $body.options.resultFormat | Should -BeExactly 'objectArray'
            $body.options.'$top' | Should -Be 1000
            $body.options.PSObject.Properties['$skipToken'] | Should -BeNullOrEmpty
        }

        It 'scopes the query to the subscription of the context, and to that one only' {
            $null = Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources'
            $body = $state.Calls[0].Body | ConvertFrom-Json
            @($body.subscriptions) | Should -HaveCount 1
            $body.subscriptions[0] | Should -BeExactly $script:SubscriptionId
        }

        It 'scopes the query to -SubscriptionId when it is given, even when the context has another one' {
            $other = '33333333-3333-3333-3333-333333333333'
            $null = Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources' -SubscriptionId $other
            $body = $state.Calls[0].Body | ConvertFrom-Json
            @($body.subscriptions) | Should -HaveCount 1
            $body.subscriptions[0] | Should -BeExactly $other
        }

        It 'never sends an unscoped query: no subscription at all is refused before any call' {
            $failure = Get-Failure { Invoke-ScanAzGraph -Context (Get-TestContext -WithoutSubscription) -Query 'resources' }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
            $state.Calls | Should -HaveCount 0
        }

        It 'refuses <Name> as the subscription, before any call' -ForEach $script:BadSubscriptionCases {
            $failure = Get-Failure { Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources' -SubscriptionId $Value }
            Assert-Refusal $failure
            $state.Calls | Should -HaveCount 0
        }

        It 'refuses a context whose own SubscriptionId is not an id, before any call' {
            $context = Get-TestContext
            $context.SubscriptionId = 'x,y'
            $failure = Get-Failure { Invoke-ScanAzGraph -Context $context -Query 'resources' }
            Assert-Refusal $failure
            $state.Calls | Should -HaveCount 0
        }

        It 'follows the skip token: the second page carries it, the first does not, and the rows join in order' {
            $replies = @(
                (Get-AzReply -Body (Get-PageBody -Row @([pscustomobject]@{ id = 1 }, [pscustomobject]@{ id = 2 }) -SkipToken 'token-one'))
                (Get-AzReply -Body (Get-PageBody -Row @([pscustomobject]@{ id = 3 })))
            )
            $counter = @{ Index = 0 }
            $state.Handlers = @(@{ Method = 'POST'; Pattern = 'ResourceGraph'; Respond = ({ $reply = $replies[$counter.Index]; $counter.Index++; $reply }.GetNewClosure()) })
            $result = Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources'
            $state.Calls | Should -HaveCount 2
            ($state.Calls[0].Body | ConvertFrom-Json).options.PSObject.Properties['$skipToken'] | Should -BeNullOrEmpty
            ($state.Calls[1].Body | ConvertFrom-Json).options.'$skipToken' | Should -BeExactly 'token-one'
            @($result.Rows | ForEach-Object { $_.id }) | Should -Be @(1, 2, 3)
            $result.Truncated | Should -BeFalse
        }

        It 'sends the page size as the top of every page' {
            $null = Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources' -PageSize 50
            ($state.Calls[0].Body | ConvertFrom-Json).options.'$top' | Should -Be 50
        }

        It 'stops after -MaxPages pages and says the rows are truncated' {
            $state.Handlers = @(Get-GraphHandler -Reply (Get-AzReply -Body (Get-PageBody -Row @([pscustomobject]@{ id = 1 }) -SkipToken 'again')))
            $result = Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources' -MaxPages 3
            $state.Calls | Should -HaveCount 3
            @($result.Rows) | Should -HaveCount 3
            $result.Truncated | Should -BeTrue
        }

        It 'says the rows are truncated when the service says so, although no skip token came back' {
            $state.Handlers = @(Get-GraphHandler -Reply (Get-AzReply -Body (Get-PageBody -Row @([pscustomobject]@{ id = 1 }) -Truncated 'true')))
            $result = Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources'
            $result.Truncated | Should -BeTrue
            $state.Calls | Should -HaveCount 1
        }

        It 'returns the rows as objects with their properties' {
            $row = [pscustomobject]@{ id = 'x'; properties = [pscustomobject]@{ status = [pscustomobject]@{ code = 'Healthy' } } }
            $state.Handlers = @(Get-GraphHandler -Reply (Get-AzReply -Body (Get-PageBody -Row @($row))))
            $result = Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'securityresources'
            $result.Rows[0].properties.status.code | Should -BeExactly 'Healthy'
        }

        It 'returns an array for no row and for one row (StrictMode-safe)' {
            $state.Handlers = @(Get-GraphHandler -Reply (Get-AzReply -Body (Get-PageBody -Row @())))
            $none = Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources'
            ($none.Rows -is [array]) | Should -BeTrue
            $none.Rows.Count | Should -Be 0
            $state.Handlers = @(Get-GraphHandler -Reply (Get-AzReply -Body (Get-PageBody -Row @([pscustomobject]@{ id = 1 }))))
            $one = Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources'
            ($one.Rows -is [array]) | Should -BeTrue
            $one.Rows.Count | Should -Be 1
        }

        It 'stops at the deadline between two pages: no further call, the rows so far kept, Truncated set' {
            $context = Get-TestContext -DeadlineUtc ([datetime]::UtcNow.AddMinutes(5))
            $first = Get-AzReply -Body (Get-PageBody -Row @([pscustomobject]@{ id = 1 }, [pscustomobject]@{ id = 2 }) -SkipToken 'more')
            $state.Handlers = @(@{ Method = 'POST'; Pattern = 'ResourceGraph'; Respond = ({ $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-5); $first }.GetNewClosure()) })
            $result = Invoke-ScanAzGraph -Context $context -Query 'resources'
            $state.Calls | Should -HaveCount 1
            @($result.Rows) | Should -HaveCount 2
            $result.Truncated | Should -BeTrue
        }

        It 'makes no call at all when the deadline has already passed, and says so' {
            $result = Invoke-ScanAzGraph -Context (Get-TestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-1))) -Query 'resources'
            $state.Calls | Should -HaveCount 0
            @($result.Rows) | Should -HaveCount 0
            $result.Truncated | Should -BeTrue
        }

        It 'reads a deadline that the wrapper raises in the middle of the paging like the deadline: the rows so far, Truncated' {
            $counter = @{ Calls = 0 }
            $deadlineError = [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            Mock Invoke-ScanAzRest -ModuleName ScanQuery -MockWith ({
                    $counter.Calls++
                    if ($counter.Calls -ge 2) { throw $deadlineError }
                    [pscustomobject]@{ count = 1; totalRecords = 2; resultTruncated = 'false'; data = @([pscustomobject]@{ id = 1 }); '$skipToken' = 'more' }
                }.GetNewClosure())
            $result = Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources'
            $counter.Calls | Should -Be 2
            @($result.Rows) | Should -HaveCount 1
            $result.Truncated | Should -BeTrue
        }

        It 'rethrows a failure of the wrapper unchanged, with its status and codes' {
            $state.Handlers = @(Get-GraphHandler -Reply (Get-AzFailure -Phrase 'Forbidden' -Code @('AuthorizationFailed')))
            $failure = Get-Failure { Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources' }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            $failure.Exception.StatusCode | Should -Be 403
            $failure.Exception.ServiceErrorCode | Should -BeExactly 'AuthorizationFailed'
        }

        It 'keeps the query text out of the command line: quotes, pipes, angle brackets and an ampersand travel in the body file' {
            $query = "resources | where name =~ 'a' and (location == `"x`") | where 1 < 2 and 3 > 2 | extend m = '%PATH% & ^'"
            $null = Invoke-ScanAzGraph -Context (Get-TestContext) -Query $query
            $state.Violations | Should -HaveCount 0
            ($state.Calls[0].Body | ConvertFrom-Json).query | Should -BeExactly $query
            ($state.Calls[0].Arguments -join ' ') | Should -Not -Match 'resources \|'
        }

        It 'refuses <Name> before any call' -ForEach $script:BadPagingCases {
            $failure = Get-Failure { Invoke-ScanAzGraph -Context (Get-TestContext) -Query 'resources' @Arguments }
            Assert-Refusal $failure
            $state.Calls | Should -HaveCount 0
        }

        It 'refuses an empty query before any call' {
            $failure = Get-Failure { Invoke-ScanAzGraph -Context (Get-TestContext) -Query '' }
            Assert-Refusal $failure
            $state.Calls | Should -HaveCount 0
        }

        It 'logs nothing: no verbose, information, warning or error record holds the query, the answer or the token' {
            $state.Handlers = @(Get-GraphHandler -Reply (Get-AzReply -Body (Get-PageBody -Row @([pscustomobject]@{ id = 'ANSWER-MARKER-7' }))))
            $streams = & { $null = Invoke-ScanAzGraph -Context (Get-TestContext) -Query "resources | where name == 'QUERY-VALUE-MARKER-7'" -Verbose -InformationAction Continue -WarningAction Continue } 2>&1 3>&1 4>&1 5>&1 6>&1
            $state.Calls | Should -HaveCount 1 -Because 'the function must have run, or an empty output proves nothing'
            $text = ($streams | Out-String)
            $text | Should -Not -Match 'QUERY-VALUE-MARKER-7'
            $text | Should -Not -Match 'ANSWER-MARKER-7'
            $text | Should -Not -Match '(?i)bearer|token'
        }
    }

    Describe 'Invoke-ScanLogQuery' {

        BeforeEach {
            $state.Handlers = @(
                (Get-WorkspaceHandler -Reply (Get-WorkspaceReply))
                (Get-QueryHandler -Reply (Get-AzReply -Body (Get-LogAnswer -Column @('Name', 'Count') -Row @(, @('a', 1)))))
            )
        }

        It 'reaches the mocked az (proof that no real az can run in this suite)' {
            $null = Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1'
            Should -Invoke az -ModuleName ScanEngine.Common -Exactly 2 -Scope It
        }

        It 'reads the customer id of the workspace once, then posts the query with the Log Analytics audience' {
            $context = Get-TestContext
            $null = Invoke-ScanLogQuery -Context $context -Query 'print 1'
            $version = InModuleScope ScanQuery { $script:WorkspaceApiVersion }
            $state.Calls | Should -HaveCount 2
            $state.Calls[0].Method | Should -BeExactly 'GET'
            $state.Calls[0].Url | Should -BeExactly ('https://management.azure.com' + $context.WorkspaceResourceId + '?api-version=' + $version)
            $state.Calls[1].Method | Should -BeExactly 'POST'
            $state.Calls[1].Url | Should -BeExactly "https://api.loganalytics.io/v1/workspaces/$script:CustomerId/query"
            $state.Calls[1].Resource | Should -BeExactly 'https://api.loganalytics.io'
        }

        It 'posts the query and the timespan in the body, P1D when no timespan is given' {
            $null = Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'SecurityAlert | take 1'
            $body = $state.Calls[1].Body | ConvertFrom-Json
            $body.query | Should -BeExactly 'SecurityAlert | take 1'
            $body.timespan | Should -BeExactly 'P1D'
        }

        It 'applies the timespan that is given: a duration or an interval' {
            $null = Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1' -Timespan 'P14D'
            ($state.Calls[1].Body | ConvertFrom-Json).timespan | Should -BeExactly 'P14D'
            $interval = '2026-10-29T10:00:00.000Z/2026-10-29T11:00:00.000Z'
            $null = Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1' -Timespan $interval
            ($state.Calls[3].Body | ConvertFrom-Json).timespan | Should -BeExactly $interval
        }

        It 'caches the customer id per workspace: two queries read the workspace once, another workspace reads again' {
            $context = Get-TestContext
            $null = Invoke-ScanLogQuery -Context $context -Query 'print 1'
            $null = Invoke-ScanLogQuery -Context $context -Query 'print 2'
            @($state.Calls | Where-Object { $_.Method -ceq 'GET' }) | Should -HaveCount 1
            @($state.Calls | Where-Object { $_.Method -ceq 'POST' }) | Should -HaveCount 2
            $null = Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 3'
            @($state.Calls | Where-Object { $_.Method -ceq 'GET' }) | Should -HaveCount 2
        }

        It 'treats two spellings of the same workspace id (letter case) as one workspace' {
            $context = Get-TestContext
            $upper = Get-TestContext
            $upper.WorkspaceResourceId = $context.WorkspaceResourceId.ToUpperInvariant()
            $null = Invoke-ScanLogQuery -Context $context -Query 'print 1'
            $null = Invoke-ScanLogQuery -Context $upper -Query 'print 1'
            @($state.Calls | Where-Object { $_.Method -ceq 'GET' }) | Should -HaveCount 1
        }

        It 'accepts a real workspace id under a culture in which I and i are different letters (tr-TR), as under any other' {
            $culture = [System.Globalization.CultureInfo]::GetCultureInfo('tr-TR')
            if ('I'.ToLower($culture) -ceq 'i') {
                Set-ItResult -Skipped -Because 'this runtime has no tr-TR casing rules (invariant globalization), so the case that this test is about cannot arise'
                return
            }
            $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
            try {
                [System.Threading.Thread]::CurrentThread.CurrentCulture = $culture
                $context = Get-TestContext
                $context.WorkspaceResourceId | Should -Match 'Microsoft\.OperationalInsights' -Because 'the id has the capital I that tr-TR lower-cases to a dotless letter'
                $result = Invoke-ScanLogQuery -Context $context -Query 'print 1'
                @($result.Rows) | Should -HaveCount 1
                @($state.Calls | Where-Object { $_.Method -ceq 'GET' }) | Should -HaveCount 1
                @($state.Calls | Where-Object { $_.Method -ceq 'POST' }) | Should -HaveCount 1
            }
            finally {
                [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved
            }
        }

        It 'returns the rows of the first table as objects keyed by column name' {
            $state.Handlers[1] = Get-QueryHandler -Reply (Get-AzReply -Body (Get-LogAnswer -Column @('Name', 'Count', 'Flag', 'Missing') -Row @(@('a', 1, $true, $null), @('b', 2, $false, $null))))
            $result = Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1'
            @($result.Rows) | Should -HaveCount 2
            $result.Rows[0].Name | Should -BeExactly 'a'
            $result.Rows[0].Count | Should -Be 1
            $result.Rows[0].Flag | Should -BeTrue
            $result.Rows[0].Missing | Should -BeNullOrEmpty
            $result.Rows[1].Name | Should -BeExactly 'b'
            $result.Partial | Should -BeFalse
        }

        It 'returns an empty array for no row' {
            $state.Handlers[1] = Get-QueryHandler -Reply (Get-AzReply -Body (Get-LogAnswer -Column @('Name') -Row @()))
            $result = Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1'
            ($result.Rows -is [array]) | Should -BeTrue
            $result.Rows.Count | Should -Be 0
        }

        It 'keeps both columns when a query names two columns alike' {
            $state.Handlers[1] = Get-QueryHandler -Reply (Get-AzReply -Body (Get-LogAnswer -Column @('Id', 'Id') -Row @(, @('first', 'second'))))
            $result = Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1'
            @($result.Rows[0].PSObject.Properties) | Should -HaveCount 2
            @($result.Rows[0].PSObject.Properties.Value) | Should -Be @('first', 'second')
        }

        It 'flags a partial answer: a 200 with an error object whose code is PartialError' {
            $state.Handlers[1] = Get-QueryHandler -Reply (Get-AzReply -Body (Get-LogAnswer -Column @('Name') -Row @(, @('a')) -ErrorCode 'PartialError'))
            (Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1').Partial | Should -BeTrue
            $state.Handlers[1] = Get-QueryHandler -Reply (Get-AzReply -Body (Get-LogAnswer -Column @('Name') -Row @(, @('a')) -ErrorCode 'SomethingElse'))
            (Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1').Partial | Should -BeFalse
        }

        It 'refuses an answer that holds no table' {
            $state.Handlers[1] = Get-QueryHandler -Reply (Get-AzReply -Body ([pscustomobject]@{ unexpected = 1 }))
            $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1' }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception | Should -BeOfType ([System.InvalidOperationException])
            $failure.Exception.Message | Should -BeExactly 'The Log Analytics answer holds no table.'
        }

        It 'refuses a table that has no columns member or no rows member' {
            $state.Handlers[1] = Get-QueryHandler -Reply (Get-AzReply -Body ([pscustomobject]@{ tables = @([pscustomobject]@{ name = 'PrimaryResult'; rows = @() }) }))
            $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1' }
            $failure.Exception | Should -BeOfType ([System.InvalidOperationException])
            $failure.Exception.Message | Should -BeExactly 'The Log Analytics table holds no columns or no rows member.'
            $state.Handlers[1] = Get-QueryHandler -Reply (Get-AzReply -Body ([pscustomobject]@{ tables = @([pscustomobject]@{ name = 'PrimaryResult'; columns = @() }) }))
            $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1' }
            $failure.Exception | Should -BeOfType ([System.InvalidOperationException])
            $failure.Exception.Message | Should -BeExactly 'The Log Analytics table holds no columns or no rows member.'
        }

        It 'refuses a workspace answer without a customer id, and posts no query' {
            $state.Handlers[0] = Get-WorkspaceHandler -Reply (Get-WorkspaceReply -CustomerId '')
            $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1' }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception | Should -BeOfType ([System.InvalidOperationException])
            @($state.Calls | Where-Object { $_.Method -ceq 'GET' }) | Should -HaveCount 1
            @($state.Calls | Where-Object { $_.Method -ceq 'POST' }) | Should -HaveCount 0
        }

        It 'does not cache a workspace answer that held no customer id' {
            $context = Get-TestContext
            $state.Handlers[0] = Get-WorkspaceHandler -Reply (Get-WorkspaceReply -CustomerId '')
            $failure = Get-Failure { Invoke-ScanLogQuery -Context $context -Query 'print 1' }
            $failure.Exception | Should -BeOfType ([System.InvalidOperationException])
            $state.Handlers[0] = Get-WorkspaceHandler -Reply (Get-WorkspaceReply)
            $null = Invoke-ScanLogQuery -Context $context -Query 'print 1'
            @($state.Calls | Where-Object { $_.Method -ceq 'GET' }) | Should -HaveCount 2
        }

        It 'refuses <Name> as the workspace of the context, before any call' -ForEach $script:BadWorkspaceCases {
            $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext -WorkspaceResourceId $Value) -Query 'print 1' }
            Assert-Refusal $failure
            $state.Calls | Should -HaveCount 0
        }

        It 'refuses <Name> as the timespan, before any call' -ForEach $script:BadTimespanCases {
            $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1' -Timespan $Value }
            Assert-Refusal $failure
            $state.Calls | Should -HaveCount 0
        }

        It 'refuses an empty query before any call' {
            $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query '' }
            Assert-Refusal $failure
            $state.Calls | Should -HaveCount 0
        }

        It 'makes no call when the deadline has passed, and raises the typed deadline error of the wrapper' {
            $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-1))) -Query 'print 1' }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
            $state.Calls | Should -HaveCount 0
        }

        It 'keeps the query text out of the command line: quotes, pipes, angle brackets and an ampersand travel in the body file' {
            $query = "T | where a == 'x' and b < 2 | extend c = `"%PATH% & ^ (y)`""
            $null = Invoke-ScanLogQuery -Context (Get-TestContext) -Query $query
            $state.Violations | Should -HaveCount 0
            ($state.Calls[1].Body | ConvertFrom-Json).query | Should -BeExactly $query
        }

        It 'logs nothing: no verbose, information, warning or error record holds the query, the answer or the token' {
            $state.Handlers[1] = Get-QueryHandler -Reply (Get-AzReply -Body (Get-LogAnswer -Column @('Name') -Row @(, @('ANSWER-MARKER-7'))))
            $streams = & { $null = Invoke-ScanLogQuery -Context (Get-TestContext) -Query "T | where a == 'QUERY-VALUE-MARKER-7'" -Verbose -InformationAction Continue -WarningAction Continue } 2>&1 3>&1 4>&1 5>&1 6>&1
            $state.Calls | Should -HaveCount 2 -Because 'the function must have run, or an empty output proves nothing'
            $text = ($streams | Out-String)
            $text | Should -Not -Match 'QUERY-VALUE-MARKER-7'
            $text | Should -Not -Match 'ANSWER-MARKER-7'
            $text | Should -Not -Match '(?i)bearer|token'
        }

        Context 'a missing table' {

            BeforeEach {
                # The handler answers the probe (a query that ends with "| take 1") and the query from two slots a test fills.
                $sem = @{ Query = $null; Probe = $null }
                $state.Handlers[1] = @{ Method = 'POST'; Pattern = '/query$'; Respond = ({ param($call)
                            $text = ($call.Body | ConvertFrom-Json).query
                            if ($text -cmatch ' \| take 1\z') { $sem.Probe } else { $sem.Query }
                        }.GetNewClosure())
                }
            }

            It 'raises TableNotFound when -TableName is given, the query fails with SEM0100 and the probe fails with SEM0100 too' {
                $sem.Query = Get-AzFailure -Code @('BadArgumentError', 'SEM0100')
                $sem.Probe = Get-AzFailure -Code @('BadArgumentError', 'SEM0100')
                $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'Missing_CL | where A == 1' -TableName 'Missing_CL' }
                $failure | Should -Not -BeNullOrEmpty
                $failure | Should -BeOfType ([System.Management.Automation.ErrorRecord])
                $failure.FullyQualifiedErrorId | Should -BeExactly 'TableNotFound'
                $failure.CategoryInfo.Category | Should -Be ([System.Management.Automation.ErrorCategory]::ObjectNotFound)
                $failure.TargetObject | Should -BeExactly 'Missing_CL'
                $failure.Exception.Message | Should -BeExactly 'The table is not in the workspace.'
            }

            It 'names the table of the call as the target, whatever the table, in the same fixed message' {
                $sem.Query = Get-AzFailure -Code @('BadArgumentError', 'SEM0100')
                $sem.Probe = Get-AzFailure -Code @('BadArgumentError', 'SEM0100')
                $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'Other_CL | where A == 1' -TableName 'Other_CL' }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'TableNotFound'
                $failure.TargetObject | Should -BeExactly 'Other_CL'
                $failure.Exception.Message | Should -BeExactly 'The table is not in the workspace.'
            }

            It 'asks the probe as one row of the table, with the same endpoint and audience, and nothing else' {
                $sem.Query = Get-AzFailure -Code @('BadArgumentError', 'SEM0100')
                $sem.Probe = Get-AzFailure -Code @('BadArgumentError', 'SEM0100')
                $null = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'Missing_CL | where A == 1' -TableName 'Missing_CL' }
                $state.Calls | Should -HaveCount 3
                $state.Calls[2].Method | Should -BeExactly 'POST'
                $state.Calls[2].Url | Should -BeExactly $state.Calls[1].Url
                $state.Calls[2].Resource | Should -BeExactly 'https://api.loganalytics.io'
                ($state.Calls[2].Body | ConvertFrom-Json).query | Should -BeExactly 'Missing_CL | take 1'
            }

            It 'rethrows the original failure when the probe works: a missing column, not a missing table' {
                $sem.Query = Get-AzFailure -Code @('BadArgumentError', 'SEM0100')
                $sem.Probe = Get-AzReply -Body (Get-LogAnswer -Column @('A') -Row @())
                $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'Missing_CL | where Nope == 1' -TableName 'Missing_CL' }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
                $failure.Exception.InnerErrorCodes | Should -Contain 'SEM0100'
                $state.Calls | Should -HaveCount 3
            }

            It 'rethrows the original failure when -TableName is not given, even with SEM0100, and sends no probe' {
                $sem.Query = Get-AzFailure -Code @('BadArgumentError', 'SEM0100')
                $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'Missing_CL | where A == 1' }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
                $state.Calls | Should -HaveCount 2
            }

            It 'rethrows the original failure when SEM0100 is not among the inner codes, and sends no probe' {
                $sem.Query = Get-AzFailure -Phrase 'Forbidden' -Code @('AuthorizationFailed')
                $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'Missing_CL | where A == 1' -TableName 'Missing_CL' }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
                $failure.Exception.StatusCode | Should -Be 403
                $state.Calls | Should -HaveCount 2
            }

            It 'rethrows the original failure when SEM0100 is the service code and not an inner code' {
                $sem.Query = Get-AzFailure -Code @('SEM0100')
                $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'Missing_CL | where A == 1' -TableName 'Missing_CL' }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
                $failure.Exception.ServiceErrorCode | Should -BeExactly 'SEM0100'
                $state.Calls | Should -HaveCount 2
            }

            It 'rethrows the original failure when the probe fails with another code' {
                $sem.Query = Get-AzFailure -Code @('BadArgumentError', 'SEM0100')
                $sem.Probe = Get-AzFailure -Phrase 'Internal Server Error' -Code @('InternalError')
                $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'Missing_CL | where A == 1' -TableName 'Missing_CL' }
                $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
                $failure.Exception.InnerErrorCodes | Should -Contain 'SEM0100'
                $state.Calls | Should -HaveCount 3
            }

            It 'rethrows a failure that is not a ScanAzRestFailed unchanged, and sends no probe' {
                $boom = [System.InvalidOperationException]::new('not an az failure')
                $customerId = $script:CustomerId
                $counter = @{ Calls = 0 }
                Mock Invoke-ScanAzRest -ModuleName ScanQuery -MockWith ({
                        $counter.Calls++
                        if ($counter.Calls -eq 1) { return [pscustomobject]@{ properties = [pscustomobject]@{ customerId = $customerId } } }
                        throw $boom
                    }.GetNewClosure())
                $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'Missing_CL | where A == 1' -TableName 'Missing_CL' }
                $failure.Exception | Should -Be $boom
                Should -Invoke Invoke-ScanAzRest -ModuleName ScanQuery -Exactly 2 -Scope It
            }

            It 'refuses a table name with <Name>, before any call' -ForEach $script:BadTableNameCases {
                $failure = Get-Failure { Invoke-ScanLogQuery -Context (Get-TestContext) -Query 'print 1' -TableName $Value }
                Assert-Refusal $failure
                $state.Calls | Should -HaveCount 0
            }
        }
    }
}
