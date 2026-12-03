#Requires -Version 7.4
#Requires -Modules Pester

# The defender-posture scan engine.
# What it guards: the engine follows the scan-module-context entrypoint (-Context, -Options, -Preflight, SupportsShouldProcess) and reaches
# Azure only through Invoke-ScanAzGraph and Invoke-ScanLogQuery; its descriptor is valid and ships in-development with
# advisory defaults; -Preflight answers rows of the documented shape, has no side effect and never fails the module for the
# optional alert source; every query is scoped to the twin resource group of the context in its subscription (and the alert
# query to the drill window), and nothing outside the twin is ever returned; unhealthy assessments, non-compliant policy
# states and alerts become findings with the severity, category and pointers that the descriptor names and never carry a raw result;
# coverage counts resources, and a resource with no evaluated assessment is assessments-pending and partial, never complete
# (the safety rule of this module); a source that is not connected, cannot be read or was cut caps coverage at partial with
# one reason token; the deadline is honoured; the result is the same for the same answers; and the engine makes only read
# calls (the recorded call set is compared with tests/core-security/fixtures/defender-posture/callset.json).
# The answers are the reply fixtures under tests/core-security/fixtures/replies/defender-posture, with their placeholders bound to
# the test context. Three kinds of data are built here and in the synthetic fixtures of this module: the resources of the
# twin group (a live read saw only the newest one), assessments of resources that the reply fixtures do not show, and
# SecurityAlert rows (the table did not exist in the workspace of the first reads, so there is no live row).
# az is never reached: a shim az that exits 9 stands first on the PATH, and the tests mock az in the scope of
# ScanEngine.Common, where the wrapper calls it. Every test writes only under $TestDrive.

BeforeDiscovery {
    $script:SeverityCases = @(
        @{ Raw = 'High'; Expected = 'high' }
        @{ Raw = 'Medium'; Expected = 'medium' }
        @{ Raw = 'Low'; Expected = 'low' }
        @{ Raw = 'Informational'; Expected = 'info' }
        @{ Raw = 'HIGH'; Expected = 'high' }
        @{ Raw = ' High '; Expected = 'high' }
        @{ Raw = 'low'; Expected = 'low' }
        @{ Raw = 'Critical'; Expected = 'critical' }
        @{ Raw = 'Unrated'; Expected = 'medium' }
        @{ Raw = ''; Expected = 'medium' }
    )
    $script:HostileGroupCases = @(
        @{ Case = 'a single quote'; Value = "rg'x" }
        @{ Case = 'a closing quote and a pipe'; Value = "x' | take 1 //" }
        @{ Case = 'a line feed'; Value = "rg`nx" }
        @{ Case = 'a trailing line feed'; Value = "rg-posture-test`n" }
        @{ Case = 'a backslash'; Value = 'rg\x' }
        @{ Case = 'a space'; Value = 'rg x' }
        @{ Case = 'a semicolon'; Value = 'rg;x' }
        @{ Case = 'an empty name'; Value = '' }
        @{ Case = 'a name of 91 characters'; Value = ('r' * 91) }
        @{ Case = 'a Kelvin sign inside the name'; Value = ('rg-' + [string][char]0x212A + 'x') }
    )
    $script:HostileSubscriptionCases = @(
        @{ Case = 'text that is not an id'; Value = 'not-a-subscription' }
        @{ Case = 'an empty id'; Value = '' }
        @{ Case = 'an id with a trailing line feed'; Value = "00000000-0000-0000-0000-000000000001`n" }
        @{ Case = 'two ids'; Value = '00000000-0000-0000-0000-000000000001,00000000-0000-0000-0000-000000000002' }
        @{ Case = 'an id without hyphens'; Value = '00000000000000000000000000000001' }
    )
    # A -ForEach list cannot hold a $null literal (a discovery block reads $null as a variable that only a run-phase block
    # assigns), so the nulls of the lists come from here.
    $script:NullValue = $null
    $script:EmptyWindow = [pscustomobject]@{ Start = $null; End = $null }
    $script:WindowWithoutEnd = [pscustomobject]@{ Start = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc); End = $null }
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:CommonPath = Join-Path $script:LibDir 'ScanEngine.Common.psm1'
    $script:QueryPath = Join-Path $script:LibDir 'ScanQuery.psm1'
    $script:EnginePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'scan-engines' 'defender-posture.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'scan-engines' 'defender-posture.json'
    $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'scan-engine-descriptor.schema.json'
    $script:ResultSchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'scan-engine-result.schema.json'
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'core-security' 'fixtures' 'defender-posture'
    $script:ReplyDir = Join-Path $script:RepoRoot 'tests' 'core-security' 'fixtures' 'replies' 'defender-posture'
    $script:CallSetPath = Join-Path $script:FixtureDir 'callset.json'

    # Fake ids of the test context. The subscription of the twin and the workspace differ on purpose.
    $script:SubscriptionId = '00000000-0000-0000-0000-000000000001'
    $script:TwinRg = 'rg-posture-test'
    $script:WorkspaceId = '/subscriptions/00000000-0000-0000-0000-000000000005/resourceGroups/rg-posture-ws/providers/Microsoft.OperationalInsights/workspaces/log-posture-test'
    $script:CustomerId = '00000000-0000-0000-0000-000000000004'
    $script:WindowStart = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc)
    $script:WindowEnd = [datetime]::new(2026, 11, 3, 10, 15, 0, [System.DateTimeKind]::Utc)
    $script:ResultSchemaText = Get-Content -LiteralPath $script:ResultSchemaPath -Raw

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

    function az { }

    # One state for the whole file. The recorder keeps every distinct request of every test (the call set); the other
    # members are reset before each test. The mock is registered once and reads this state.
    $script:State = @{
        Recorder   = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        Calls      = [System.Collections.Generic.List[object]]::new()
        Violations = [System.Collections.Generic.List[string]]::new()
        Routes     = @{}
        Rg         = 'rg-posture-test'
        Window     = $true
    }
    $state = $script:State

    Mock az -ModuleName ScanEngine.Common -MockWith ({
            $arguments = @($args | ForEach-Object { "$_" })
            $call = [pscustomobject]@{ Method = ''; Url = ''; Resource = ''; BodyText = ''; Query = ''; Subscriptions = @(); Timespan = ''; Route = '' }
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
                        if (Test-Path -LiteralPath $file -PathType Leaf) { $call.BodyText = [System.IO.File]::ReadAllText($file) } else { $state.Violations.Add('the body file does not exist') }
                    }
                }
            }
            if ($call.BodyText.Length -gt 0) {
                $parsed = $call.BodyText | ConvertFrom-Json
                if ($null -ne $parsed.PSObject.Properties['query']) { $call.Query = [string]$parsed.query }
                if ($null -ne $parsed.PSObject.Properties['subscriptions']) { $call.Subscriptions = @($parsed.subscriptions) }
                if ($null -ne $parsed.PSObject.Properties['timespan']) { $call.Timespan = [string]$parsed.timespan }
            }
            $route = ''
            if ($call.Method -ceq 'GET' -and $call.Url -cmatch '^https://management\.azure\.com/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.OperationalInsights/workspaces/[^/?]+\?api-version=[0-9a-z.-]+$') { $route = 'workspace' }
            elseif ($call.Method -ceq 'POST' -and $call.Url -cmatch '^https://management\.azure\.com/providers/Microsoft\.ResourceGraph/resources\?api-version=[0-9a-z.-]+$') {
                if ($call.Query -cmatch '^\s*securityresources\b') { $route = 'assessments' }
                elseif ($call.Query -cmatch '^\s*policyresources\b') { $route = 'policy' }
                elseif ($call.Query -cmatch '^\s*resources\b') { $route = 'resources' }
            }
            elseif ($call.Method -ceq 'POST' -and $call.Url -cmatch '^https://api\.loganalytics\.io/v1/workspaces/[^/?]+/query$') {
                if ($call.Query -cmatch '^\s*SecurityAlert\s*\|\s*take 1\s*\z') { $route = 'probe' }
                elseif ($call.Query -cmatch '^\s*SecurityAlert\b') { $route = 'alerts' }
            }
            $call.Route = $route
            $state.Calls.Add($call)
            $null = $state.Recorder.Add(('{0} {1}' -f ($call.Url -replace '\?.*$', ''), $call.Method))
            if ($route.Length -eq 0) {
                $state.Violations.Add("a call that defender-posture must never make: $($call.Method) $($call.Url)")
                $global:LASTEXITCODE = 1
                return 'ERROR: Not Found'
            }
            if (-not $state.Routes.ContainsKey($route)) {
                $state.Violations.Add("no answer is set for the route $route")
                $global:LASTEXITCODE = 1
                return 'ERROR: Not Found'
            }
            $handler = $state.Routes[$route]
            if ($handler.ContainsKey('Replies')) {
                $position = [System.Math]::Min([int]$handler.Position, @($handler.Replies).Count - 1)
                $handler.Position = [int]$handler.Position + 1
                $reply = $handler.Replies[$position]
            }
            elseif ($handler.ContainsKey('Respond')) { $reply = & $handler.Respond $call }
            else { $reply = $handler.Reply }
            $global:LASTEXITCODE = $reply.ExitCode
            $reply.Output
        }.GetNewClosure())

    function Get-AzReply {
        param([AllowNull()][object]$Body = $null, [int]$ExitCode = 0, [string[]]$Text = @())
        $lines = if ($Text.Count -gt 0) { $Text } elseif ($null -eq $Body) { @() } else { @(ConvertTo-Json -InputObject $Body -Depth 30 -Compress) }
        @{ ExitCode = $ExitCode; Output = $lines }
    }

    function Get-AzFailure {
        param([string]$Phrase = 'Bad Request', [string[]]$Code = @('BadArgumentError'))
        $inner = @($Code | Select-Object -Skip 1 | ForEach-Object { '{"code":"' + $_ + '"}' }) -join ','
        Get-AzReply -ExitCode 1 -Text @(('ERROR: {0}({{"error":{{"code":"{1}","details":[{2}]}}}})' -f $Phrase, $Code[0], $inner))
    }

    function Get-MissingTableFailure { Get-AzFailure -Phrase 'Bad Request' -Code @('BadArgumentError', 'SemanticError', 'SEM0100') }

    function Get-GraphReply {
        param([object[]]$Row = @(), [string]$Truncated = 'false', [string]$SkipToken = '')
        $page = [ordered]@{ count = @($Row).Count; totalRecords = @($Row).Count; resultTruncated = $Truncated; data = @($Row) }
        if ($SkipToken) { $page['$skipToken'] = $SkipToken }
        Get-AzReply -Body $page
    }

    function Get-LogReply {
        param([object[]]$Row = @(), [string]$ErrorCode = '')
        $columns = @('TimeGenerated', 'SystemAlertId', 'AlertName', 'AlertType', 'AlertSeverity', 'ResourceId', 'ProductName', 'Status')
        $cells = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Row) {
            $values = foreach ($column in $columns) {
                $property = $item.PSObject.Properties[$column]
                if ($null -ne $property) { $property.Value } else { $null }
            }
            $cells.Add([object[]]@($values))
        }
        $table = [ordered]@{
            name    = 'PrimaryResult'
            columns = @($columns | ForEach-Object { [ordered]@{ name = $_; type = 'string' } })
            rows    = $cells.ToArray()
        }
        $answer = [ordered]@{ tables = @($table) }
        if ($ErrorCode) { $answer['error'] = [ordered]@{ code = $ErrorCode; message = 'partial' } }
        Get-AzReply -Body $answer
    }

    $script:DefaultOptions = [ordered]@{ remediation = 'none'; policySeverity = 'medium'; waitForAssessmentsMinutes = 0; maxFindings = 100; timeoutMinutes = 15 }
    $script:EvidencePath = 'scan-engines/defender-posture/query-results.json'
    $script:LastContext = $null

    # The base replies carry <guid-1> for the subscription and <name-1> for the group: both are bound to the test context.
    function Read-FixtureRow {
        param([Parameter(Mandatory)][string]$Path)
        $text = [System.IO.File]::ReadAllText($Path).Replace('<guid-1>', $script:SubscriptionId).Replace('<name-1>', $script:TwinRg)
        $parsed = ConvertFrom-Json -InputObject $text
        , @($parsed.rows)
    }

    function Copy-FixtureRow {
        param([Parameter(Mandatory)][object]$Row)
        ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Row -Depth 30 -Compress)
    }

    function Get-TwinResourceId {
        param(
            [Parameter(Mandatory)][string]$Name,
            [string]$Type = 'Microsoft.Storage/storageAccounts',
            [string]$Group = $script:TwinRg,
            [string]$Subscription = $script:SubscriptionId
        )
        '/subscriptions/{0}/resourceGroups/{1}/providers/{2}/{3}' -f $Subscription, $Group, $Type, $Name
    }

    # An ASCII-only lower case: ToLowerInvariant would turn a Kelvin sign into a k and hide the look-alike of a test.
    function ConvertTo-AsciiLower {
        param([Parameter(Mandatory)][string]$Text)
        [regex]::Replace($Text, '[A-Z]+', { param($match) $match.Value.ToLowerInvariant() })
    }

    function Get-FailureHandler {
        param([Parameter(Mandatory)][string]$Kind)
        switch ($Kind) {
            'forbidden' { @{ Reply = Get-AzFailure -Phrase 'Forbidden' -Code @('AuthorizationFailed') } }
            'unauthorized' { @{ Reply = Get-AzFailure -Phrase 'Unauthorized' -Code @('InvalidAuthenticationToken') } }
            'server' { @{ Reply = Get-AzFailure -Phrase 'Internal Server Error' -Code @('InternalServerError') } }
            'plain' { @{ Respond = { throw 'az was called' } } }
            'not-json' { @{ Reply = Get-AzReply -Text @('this is not json') } }
            default { throw "Unknown failure kind '$Kind'." }
        }
    }

    # A derived row is a copy of a base row with the members that a test needs changed, so that it keeps the shape of the service answer.
    function Build-AssessmentRow {
        param(
            [Parameter(Mandatory)][string]$ResourceId,
            [string]$Key = 'assessment-1',
            [string]$DisplayName = 'Synthetic assessment',
            [AllowNull()][object]$Severity = 'Medium',
            [AllowNull()][object]$Status = 'Healthy',
            [switch]$WithoutDetails
        )
        $row = Copy-FixtureRow -Row $script:BaseAssessment[0]
        $path = ConvertTo-AsciiLower -Text $ResourceId
        $row.id = '{0}/providers/Microsoft.Security/assessments/{1}' -f $path, $Key
        $row.name = $Key
        $row.properties.displayName = $DisplayName
        $row.properties.metadata.severity = $Severity
        $row.properties.status.code = $Status
        if ($WithoutDetails) { $row.properties.PSObject.Properties.Remove('resourceDetails') } else { $row.properties.resourceDetails.Id = $path }
        $row
    }

    function Build-PolicyRow {
        param(
            [Parameter(Mandatory)][string]$ResourceId,
            [string]$Key = 'state-1',
            [string]$State = 'NonCompliant',
            [string]$Reference = 'synthetic-policy-reference',
            [string]$Definition = 'synthetic-definition',
            [string]$Assignment = 'Synthetic_Assignment',
            [AllowNull()][object]$IsDeleted = $false
        )
        $row = Copy-FixtureRow -Row $script:BasePolicy[0]
        $path = ConvertTo-AsciiLower -Text $ResourceId
        $row.id = '{0}/providers/microsoft.policyinsights/policystates/{1}' -f $path, $Key
        $row.name = $Key
        $row.properties.complianceState = $State
        $row.properties.resourceId = $path
        $row.properties.policyDefinitionReferenceId = $Reference
        $row.properties.policyDefinitionName = $Definition
        $row.properties.policyAssignmentName = $Assignment
        $row.properties.isDeleted = $IsDeleted
        $row
    }

    function Build-AlertRow {
        param(
            [Parameter(Mandatory)][AllowEmptyString()][string]$Key,
            [string]$ResourceId = '',
            [string]$Name = 'Synthetic alert',
            [string]$Type = 'Synthetic.Anomaly.Behavior',
            [string]$Severity = 'Low',
            [string]$Time = '2026-11-03T10:05:00Z'
        )
        [pscustomobject][ordered]@{ TimeGenerated = $Time; SystemAlertId = $Key; AlertName = $Name; AlertType = $Type; AlertSeverity = $Severity; ResourceId = $ResourceId; ProductName = 'Synthetic product'; Status = 'New' }
    }

    $script:BaseResources = Read-FixtureRow -Path (Join-Path $script:FixtureDir 'resources.synthetic.json')
    $script:BaseAssessment = Read-FixtureRow -Path (Join-Path $script:ReplyDir 'assessments.json')
    $script:BasePolicy = Read-FixtureRow -Path (Join-Path $script:ReplyDir 'policy-states.json')
    $script:SyntheticAlerts = Read-FixtureRow -Path (Join-Path $script:FixtureDir 'security-alerts.synthetic.json')
    $script:Rid = @{}
    foreach ($row in $script:BaseResources) { $script:Rid[[string]$row.name] = [string]$row.id }
    $script:Storage2 = $script:Rid['<name-2>']
    $script:Storage3 = $script:Rid['<name-3>']
    $script:Cosmos4 = $script:Rid['<name-4>']
    $script:Registry10 = $script:Rid['<name-10>']
    $script:Identity90 = $script:Rid['<name-90>']

    # Every resource of the group has an evaluated assessment: the five base rows cover three resources, two derived rows cover the others.
    $script:CompleteAssessments = @($script:BaseAssessment) + @(
        Build-AssessmentRow -ResourceId $script:Registry10 -Key 'assessment-registry' -DisplayName 'Container registry images should have vulnerability findings resolved' -Severity 'High' -Status 'Healthy'
        Build-AssessmentRow -ResourceId $script:Identity90 -Key 'assessment-identity' -DisplayName 'Managed identities should be reviewed' -Severity 'Low' -Status 'Healthy'
    )

    function Get-RouteHandler {
        param([Parameter(Mandatory)][AllowNull()][object]$Value)
        if ($Value -is [hashtable]) { return $Value }
        @{ Reply = Get-GraphReply -Row @($Value) }
    }

    # Sets the answers of the world: rows, or a route handler (Reply, Replies or Respond) of the mock, per source.
    function Initialize-World {
        param([hashtable]$Override = @{})
        $world = @{ Resource = $script:BaseResources; Assessment = $script:CompleteAssessments; Policy = $script:BasePolicy; Alert = 'rows'; AlertRow = $script:SyntheticAlerts }
        foreach ($key in $Override.Keys) { $world[$key] = $Override[$key] }
        $alertRows = @($world.AlertRow)
        $routes = @{
            workspace   = @{ Reply = Get-AzReply -Body ([ordered]@{ properties = [ordered]@{ customerId = $script:CustomerId } }) }
            resources   = Get-RouteHandler -Value $world.Resource
            assessments = Get-RouteHandler -Value $world.Assessment
            policy      = Get-RouteHandler -Value $world.Policy
        }
        if ($world.Alert -is [hashtable]) {
            $routes.alerts = $world.Alert
            $routes.probe = $world.Alert
        }
        else {
            switch ($world.Alert) {
                'rows' { $routes.alerts = @{ Reply = Get-LogReply -Row $alertRows }; $routes.probe = @{ Reply = Get-LogReply -Row @($alertRows | Select-Object -First 1) } }
                'empty' { $routes.alerts = @{ Reply = Get-LogReply -Row @() }; $routes.probe = @{ Reply = Get-LogReply -Row @() } }
                'missing' { $routes.alerts = @{ Reply = Get-MissingTableFailure }; $routes.probe = @{ Reply = Get-MissingTableFailure } }
                'forbidden' { $routes.alerts = @{ Reply = Get-AzFailure -Phrase 'Forbidden' -Code @('AuthorizationFailed') }; $routes.probe = $routes.alerts }
                'failed' { $routes.alerts = @{ Reply = Get-AzFailure -Phrase 'Internal Server Error' -Code @('InternalServerError') }; $routes.probe = $routes.alerts }
                'plain' { $routes.alerts = Get-FailureHandler -Kind 'plain'; $routes.probe = $routes.alerts }
                'partial' { $routes.alerts = @{ Reply = Get-LogReply -Row $alertRows -ErrorCode 'PartialError' }; $routes.probe = @{ Reply = Get-LogReply -Row @() } }
                default { throw "Unknown alert world '$($world.Alert)'." }
            }
        }
        $script:State.Routes = $routes
    }

    function Get-TestContext {
        param([hashtable]$Set = @{}, [string[]]$Remove = @())
        $folder = Join-Path $TestDrive ('artifacts-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $folder -Force
        $members = [ordered]@{
            RunId               = 'posture-001'
            SubscriptionId      = $script:SubscriptionId
            Region              = 'westus3'
            SourceCellRg        = 'rg-posture-source'
            TwinRg              = $script:TwinRg
            CellType            = 'validation-twin'
            WorkspaceResourceId = $script:WorkspaceId
            DrillWindow         = [pscustomobject]@{ Start = $script:WindowStart; End = $script:WindowEnd }
            RestoredRefs        = @()
            WorkloadShapes      = @()
            PriorResults        = @()
            ArtifactsDir        = $folder
            DeadlineUtc         = [datetime]::UtcNow.AddMinutes(10)
        }
        foreach ($key in $Set.Keys) { $members[$key] = $Set[$key] }
        foreach ($key in $Remove) { $members.Remove($key) }
        [pscustomobject]$members
    }

    function Get-PostureOption {
        param([hashtable]$Override = @{})
        $options = @{}
        foreach ($key in $script:DefaultOptions.Keys) { $options[$key] = $script:DefaultOptions[$key] }
        foreach ($key in $Override.Keys) { $options[$key] = $Override[$key] }
        $options
    }

    function Assert-ValidResult {
        param([Parameter(Mandatory)][object]$Result)
        $json = ConvertTo-Json -InputObject $Result -Depth 20
        (Test-Json -Json $json -Schema $script:ResultSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue -Because 'every result must be valid under the scan-result contract'
    }

    # One run of the module: it returns exactly one object, and that object is valid under the scan-result contract.
    function Invoke-Posture {
        param([pscustomobject]$Context = $script:Context, [hashtable]$Override = @{})
        $script:LastContext = $Context
        $output = @(& $script:EnginePath -Context $Context -Options (Get-PostureOption -Override $Override))
        $output.Count | Should -Be 1 -Because 'a module returns exactly one result object'
        Assert-ValidResult -Result $output[0]
        $output[0]
    }

    function Invoke-PosturePreflight {
        param([pscustomobject]$Context = $script:Context, [hashtable]$Override = @{})
        $script:LastContext = $Context
        , @(& $script:EnginePath -Context $Context -Options (Get-PostureOption -Override $Override) -Preflight)
    }

    function Select-Finding {
        param([Parameter(Mandatory)][object]$Result, [Parameter(Mandatory)][string]$Category)
        , @($Result.findings | Where-Object { $_.category -ceq $Category -and -not $_.id.StartsWith('note-', [System.StringComparison]::Ordinal) })
    }

    function Select-Note {
        param([Parameter(Mandatory)][object]$Result, [Parameter(Mandatory)][string]$Reason)
        , @($Result.findings | Where-Object { $_.id -ceq "note-$Reason" })
    }

    function Get-CallCount {
        param([Parameter(Mandatory)][string]$Route)
        @($script:State.Calls | Where-Object { $_.Route -ceq $Route }).Count
    }

    function Assert-RunInvariant {
        $script:State.Violations | Should -BeNullOrEmpty -Because 'the engine makes only the read calls of the call set'
        @(Get-ChildItem -LiteralPath $script:TempFolder -Force -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty -Because 'the wrapper removes its temporary files'
        $context = $script:LastContext
        foreach ($call in $script:State.Calls) {
            if ($call.Route -cin @('resources', 'assessments', 'policy')) {
                $call.Method | Should -BeExactly 'POST'
                @($call.Subscriptions).Count | Should -Be 1 -Because 'a Resource Graph query is scoped to exactly one subscription'
                [string]::Equals([string]$call.Subscriptions[0], [string]$context.SubscriptionId, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeTrue
                $call.Query | Should -Match ("resourceGroup =~ '" + [regex]::Escape([string]$context.TwinRg) + "'") -Because 'the query names the twin resource group'
                $call.Query | Should -Not -Match '\b(take|limit|sample|union|join)\b' -Because 'a bound would hide rows from the coverage count'
            }
        }
    }
    function Reset-PostureTest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param()
        $script:State.Calls.Clear()
        $script:State.Violations.Clear()
        $script:State.Routes = @{}
        $script:LastContext = $null
        InModuleScope ScanQuery { $script:WorkspaceIdCache.Clear() }
        $script:Context = Get-TestContext
        Initialize-World
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:Guard
    foreach ($name in @('TMP', 'TEMP', 'TMPDIR')) {
        if ($null -eq $script:SavedTemp[$name]) { Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue } else { Set-Item -LiteralPath "Env:\$name" -Value $script:SavedTemp[$name] }
    }
}

# Pester 5.7.1 keeps one BeforeAll per block (the last one), so the setup of this file is one BeforeAll and its two functions below.
# It does not allow a test setup at the root of a file either: each describe that runs the engine declares the same two lines,
# BeforeEach { Reset-PostureTest } and AfterEach { Assert-RunInvariant }.

Describe 'The entrypoint and what the script may do' {
    BeforeAll {
        $script:EngineText = [System.IO.File]::ReadAllText($script:EnginePath)
        $tokens = $null
        $parseErrors = $null
        $script:EngineAst = [System.Management.Automation.Language.Parser]::ParseFile($script:EnginePath, [ref]$tokens, [ref]$parseErrors)
        $script:EngineParseErrors = @($parseErrors)
        $script:EngineCommands = @($script:EngineAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
    }

    It 'is ASCII text, so that no editor or shell changes it' {
        $script:EngineText | Should -Not -Match '[^\x00-\x7F]'
    }

    It 'parses without an error' {
        $script:EngineParseErrors | Should -BeNullOrEmpty
    }

    It 'has the scan-module-context entrypoint: Context, Options and Preflight, and SupportsShouldProcess' {
        $names = @($script:EngineAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        $names | Should -Be @('Context', 'Options', 'Preflight')
        $byName = @{}
        foreach ($parameter in $script:EngineAst.ParamBlock.Parameters) { $byName[$parameter.Name.VariablePath.UserPath] = $parameter }
        $byName['Context'].StaticType.FullName | Should -Be 'System.Management.Automation.PSObject'
        $byName['Options'].StaticType.FullName | Should -Be 'System.Collections.Hashtable'
        $byName['Preflight'].StaticType.FullName | Should -Be 'System.Management.Automation.SwitchParameter'
        $mandatory = @($byName['Context'].Attributes | Where-Object { $_.TypeName.Name -eq 'Parameter' } | ForEach-Object { $_.NamedArguments } | Where-Object { $_.ArgumentName -eq 'Mandatory' })
        $mandatory.Count | Should -Be 1
        $binding = @($script:EngineAst.ParamBlock.Attributes | Where-Object { $_.TypeName.Name -eq 'CmdletBinding' })
        $binding.Count | Should -Be 1
        @($binding[0].NamedArguments | Where-Object { $_.ArgumentName -eq 'SupportsShouldProcess' }).Count | Should -Be 1
    }

    It 'documents itself: synopsis, description and a parameter help for each parameter' {
        $help = $script:EngineAst.GetHelpContent()
        $help.Synopsis | Should -Not -BeNullOrEmpty
        $help.Description | Should -Not -BeNullOrEmpty
        @($help.Parameters.Keys | Sort-Object) | Should -Be @('CONTEXT', 'OPTIONS', 'PREFLIGHT')
    }

    It 'holds no GUID literal other than the all-zero one (comments included)' {
        $found = @([regex]::Matches($script:EngineText, '[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}') | ForEach-Object { $_.Value } | Where-Object { $_ -notmatch '\A[0-]+\z' })
        $found | Should -BeNullOrEmpty
    }

    It 'reaches Azure only through the two query wrappers of the Scan station' {
        $forbidden = @('az', 'az.cmd', 'az.exe', 'Invoke-RestMethod', 'irm', 'Invoke-WebRequest', 'iwr', 'curl', 'wget', 'Start-Process', 'Invoke-Expression', 'iex', 'Start-Job', 'Start-ThreadJob', 'Invoke-Command', 'Connect-AzAccount', 'Get-AzAccessToken', 'Invoke-AzRestMethod', 'Set-AzContext', 'Invoke-ScanAzRest')
        @($script:EngineCommands | Where-Object { $_ -in $forbidden }) | Should -BeNullOrEmpty
        $script:EngineCommands | Should -Contain 'Invoke-ScanAzGraph'
        $script:EngineCommands | Should -Contain 'Invoke-ScanLogQuery'
    }

    It 'never writes to the host and never swallows an error' {
        $script:EngineCommands | Should -Not -Contain 'Write-Host'
        $emptyCatch = @($script:EngineAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] -and $node.Body.Statements.Count -eq 0 }, $true))
        $emptyCatch.Count | Should -Be 0
    }

    It 'imports the modules without -Force, so that a mock of the wrapper stays in place' {
        $imports = @($script:EngineAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Import-Module' }, $true))
        $imports.Count | Should -BeGreaterOrEqual 2
        foreach ($import in $imports) {
            @($import.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -like 'F*' }).Count | Should -Be 0
        }
    }

    It 'asks for no write: no HTTP verb but the read ones, no policy scan trigger, no api-version of its own' {
        $script:EngineText | Should -Not -MatchExactly '\b(PUT|PATCH|DELETE)\b'
        $script:EngineText | Should -Not -Match 'triggerEvaluation|Start-AzPolicyComplianceScan|Remove-Az|Set-Az|New-Az'
        $script:EngineText | Should -Not -Match 'api-version'
        $script:EngineText | Should -Not -Match '\b20[0-9]{2}-[0-9]{2}-[0-9]{2}\b'
    }

    It 'writes no file but the evidence file, only from Write-PostureEvidence, and deletes, moves and renames nothing' {
        $writes = [System.Collections.Generic.List[object]]::new()
        foreach ($node in $script:EngineAst.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true)) {
            if ($node.Expression.Extent.Text -match 'System\.IO\.(File|Directory|Path)\]?$' -and $node.Member.Extent.Text -cmatch '^(Write|Append|Create|Delete|Move|Copy|Replace|Set)') { $writes.Add($node) }
        }
        foreach ($node in $script:EngineAst.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            $name = $node.GetCommandName()
            if ($name -and $name -match '^(Set-Content|Add-Content|Out-File|New-Item|Remove-Item|Move-Item|Copy-Item|Rename-Item|Clear-Content|Tee-Object|Export-\S+|Start-Transcript)\z') { $writes.Add($node) }
        }
        $writes.Count | Should -BeGreaterThan 0 -Because 'the scan must see the one write that the engine makes'
        foreach ($write in $writes) {
            $function = $write.Parent
            while ($null -ne $function -and $function -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $function = $function.Parent }
            $owner = if ($null -ne $function) { $function.Name } else { '(the script itself)' }
            $owner | Should -BeExactly 'Write-PostureEvidence' -Because "a write outside it: $($write.Extent.Text)"
            $write.Extent.Text | Should -Not -Match 'Delete|Move|Copy|Remove|Rename|Replace'
        }
    }
}

Describe 'The descriptor' {
    BeforeAll {
        $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
        $script:Descriptor = ConvertFrom-Json -InputObject $script:DescriptorText
        $script:DescriptorSchemaText = [System.IO.File]::ReadAllText($script:DescriptorSchemaPath)
        $script:OptionsSchemaText = ConvertTo-Json -InputObject $script:Descriptor.options.schema -Depth 20 -Compress
    }

    It 'validates against the scan-descriptor schema' {
        (Test-Json -Json $script:DescriptorText -Schema $script:DescriptorSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
    }

    It 'is in development or, once validated live, available, and names the script that exists' {
        $script:Descriptor.status | Should -BeIn @('in-development', 'available')
        $script:Descriptor.implementation.script | Should -BeExactly 'defender-posture.ps1'
        Test-Path -LiteralPath (Join-Path (Split-Path -Parent $script:EnginePath) $script:Descriptor.implementation.script) -PathType Leaf | Should -BeTrue
    }

    It 'is the posture module of an environment, of weight 2, whose verdict the control plane keeps' {
        $script:Descriptor.id | Should -BeExactly 'defender-posture'
        $script:Descriptor.class | Should -BeExactly 'posture'
        @($script:Descriptor.appliesTo) | Should -Be @('environment')
        $script:Descriptor.weight | Should -Be 2
        $script:Descriptor.verdictSource | Should -BeExactly 'control-plane'
        $script:Descriptor.group | Should -BeExactly 'core-security'
        $script:Descriptor.priority | Should -BeExactly 'P1'
    }

    It 'is enabled, advisory and not required in every CELL type' {
        $cellTypes = @($script:Descriptor.defaults.byCellType.PSObject.Properties.Name | Sort-Object)
        $cellTypes | Should -Be @('analytics', 'forensic', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'validation-twin')
        foreach ($property in $script:Descriptor.defaults.byCellType.PSObject.Properties) {
            $property.Value.enabled | Should -BeTrue -Because $property.Name
            $property.Value.mode | Should -BeExactly 'advisory' -Because $property.Name
            $property.Value.required | Should -BeFalse -Because $property.Name
        }
    }

    It 'declares the four options and the remediation switch, with defaults that its own schema accepts' {
        $defaults = $script:Descriptor.options.defaults
        @($defaults.PSObject.Properties.Name | Sort-Object) | Should -Be @('maxFindings', 'policySeverity', 'remediation', 'timeoutMinutes', 'waitForAssessmentsMinutes')
        $defaults.remediation | Should -BeExactly 'none'
        $defaults.policySeverity | Should -BeExactly 'medium'
        $defaults.waitForAssessmentsMinutes | Should -Be 0
        $defaults.maxFindings | Should -Be 100
        $defaults.timeoutMinutes | Should -Be 15
        (ConvertTo-Json -InputObject $defaults -Compress | Test-Json -Schema $script:OptionsSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        @($script:Descriptor.options.schema.properties.PSObject.Properties.Name | Sort-Object) | Should -Be @('maxFindings', 'policySeverity', 'remediation', 'timeoutMinutes', 'waitForAssessmentsMinutes')
    }

    It 'accepts <Json> as options' -ForEach @(
        @{ Json = '{"policySeverity":"high","maxFindings":5,"waitForAssessmentsMinutes":2.5,"timeoutMinutes":30}' }
        @{ Json = '{"policySeverity":"info","maxFindings":1000,"waitForAssessmentsMinutes":480}' }
        @{ Json = '{}' }
    ) {
        ($Json | Test-Json -Schema $script:OptionsSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
    }

    It 'refuses <Json> as options' -ForEach @(
        @{ Json = '{"policySeverity":"urgent"}' }
        @{ Json = '{"policySeverity":"High"}' }
        @{ Json = '{"maxFindings":0}' }
        @{ Json = '{"maxFindings":1001}' }
        @{ Json = '{"maxFindings":2.5}' }
        @{ Json = '{"waitForAssessmentsMinutes":-1}' }
        @{ Json = '{"waitForAssessmentsMinutes":481}' }
        @{ Json = '{"timeoutMinutes":0}' }
        @{ Json = '{"remediation":"fix"}' }
        @{ Json = '{"unknownOption":1}' }
    ) {
        ($Json | Test-Json -Schema $script:OptionsSchemaText -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'declares the prerequisites rbac and defender-plan' {
        @($script:Descriptor.prerequisites | ForEach-Object { '{0}:{1}' -f $_.id, $_.kind }) | Should -Be @('rbac:rbac', 'defender-plan:defender-plan')
    }

    It 'asks for the three built-in roles, each at its scope and no other' {
        $roles = @($script:Descriptor.identityRoles | ForEach-Object { '{0}|{1}|{2}' -f $_.kind, $_.name, $_.scope } | Sort-Object)
        $roles | Should -Be @('builtin|Log Analytics Reader|workspace', 'builtin|Reader|twin-resource-group', 'builtin|Security Reader|twin-resource-group')
    }

    It 'costs nothing beyond the plans the baseline enables, contacts no host of its own and retires nothing' {
        $script:Descriptor.billing.model | Should -BeExactly 'none'
        $script:Descriptor.billing.unit | Should -BeExactly 'none'
        @($script:Descriptor.egress).Count | Should -Be 0
        @($script:Descriptor.retires).Count | Should -Be 0
        @($script:Descriptor.docs) | Should -Be @('S01', 'S05', 'S06', 'S07', 'S12', 'S13')
    }
}

Describe 'Preflight' {
    BeforeEach { Reset-PostureTest }
    AfterEach { Assert-RunInvariant }
    It 'returns rows of the documented shape, and all of them pass when the twin group and the alert table are readable' {
        $rows = Invoke-PosturePreflight
        @($rows | ForEach-Object { $_.id }) | Should -Be @('rbac', 'alert-source')
        foreach ($row in $rows) {
            @($row.PSObject.Properties.Name | Where-Object { $_ -cnotin @('id', 'ok', 'kind', 'message', 'remediation') }) | Should -BeNullOrEmpty
            $row.id | Should -MatchExactly '^[a-z0-9][a-z0-9-]{0,63}$'
            $row.ok | Should -BeOfType [bool]
            $row.ok | Should -BeTrue
            $row.kind | Should -Not -BeNullOrEmpty
            $row.message | Should -Not -BeNullOrEmpty
        }
        $rows[0].kind | Should -BeExactly 'rbac'
    }

    It 'has no side effect: nothing is written, and the calls it makes are reads' {
        $null = Invoke-PosturePreflight
        @(Get-ChildItem -LiteralPath $script:Context.ArtifactsDir -Recurse -Force) | Should -BeNullOrEmpty
        @($script:State.Calls | Where-Object { $_.Method -cnotin @('GET', 'POST') }) | Should -BeNullOrEmpty
    }

    It 'probes the twin group of the context in its subscription, and nothing else' {
        $null = Invoke-PosturePreflight -Context (Get-TestContext -Set @{ TwinRg = 'RG-Posture-Test' })
        $probes = @($script:State.Calls | Where-Object { $_.Route -ceq 'resources' })
        $probes.Count | Should -Be 1
        $probes[0].Query | Should -MatchExactly "^\s*resources \| where resourceGroup =~ 'RG-Posture-Test' \| project id\s*\z"
        @($probes[0].Subscriptions) | Should -Be @('00000000-0000-0000-0000-000000000001')
        (Get-CallCount -Route 'assessments') | Should -Be 0
        (Get-CallCount -Route 'policy') | Should -Be 0
        (Get-CallCount -Route 'alerts') | Should -Be 0
    }

    It 'treats a twin group that shows no resource yet as readable: the twin may not be built when the plan is made' {
        Initialize-World @{ Resource = @() }
        $rows = Invoke-PosturePreflight
        $rows[0].id | Should -BeExactly 'rbac'
        $rows[0].ok | Should -BeTrue
    }

    It 'reports kind rbac and names the roles when the read answers <Phrase>' -ForEach @(
        @{ Phrase = 'Forbidden'; Kind = 'forbidden' }
        @{ Phrase = 'Unauthorized'; Kind = 'unauthorized' }
    ) {
        Initialize-World @{ Resource = (Get-FailureHandler -Kind $Kind) }
        $rows = Invoke-PosturePreflight
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'rbac'
        $rows[0].ok | Should -BeFalse
        $rows[0].kind | Should -BeExactly 'rbac'
        $rows[0].message | Should -Match 'Security Reader'
        $rows[0].message | Should -Match '\bReader\b'
        $rows[0].remediation | Should -Not -BeNullOrEmpty
        (Get-CallCount -Route 'workspace') | Should -Be 0
        (Get-CallCount -Route 'probe') | Should -Be 0
    }

    It 'fails with engine-error, and does not throw, when the read fails in another way: <Case>' -ForEach @(
        @{ Case = 'a service error'; Kind = 'server' }
        @{ Case = 'a plain exception of the az stand-in'; Kind = 'plain' }
        @{ Case = 'an answer that is not JSON'; Kind = 'not-json' }
    ) {
        Initialize-World @{ Resource = (Get-FailureHandler -Kind $Kind) }
        $rows = Invoke-PosturePreflight
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'engine-error'
        $rows[0].ok | Should -BeFalse
        $rows[0].kind | Should -Not -BeNullOrEmpty
    }

    It 'fails with engine-error, and does not throw, when the module itself fails and not a read' {
        if (-not ('PostureThrowingTable' -as [type])) { Add-Type -TypeDefinition 'public class PostureThrowingTable : System.Collections.Hashtable { public override bool Contains(object key) { throw new System.InvalidOperationException("the context is broken"); } }' }
        $WarningPreference = 'SilentlyContinue'
        $rows = Invoke-PosturePreflight -Context ([PostureThrowingTable]::new())
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'engine-error'
        $rows[0].ok | Should -BeFalse
        $script:State.Calls.Count | Should -Be 0
    }

    It 'reports timeout, without a call, when the deadline has passed' {
        $context = Get-TestContext -Set @{ DeadlineUtc = [datetime]::UtcNow.AddSeconds(-5) }
        $rows = Invoke-PosturePreflight -Context $context
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'timeout'
        $rows[0].ok | Should -BeFalse
        $script:State.Calls.Count | Should -Be 0
    }

    # Through az the wrapper gives Truncated for a deadline that passed, and the module reads that as a timeout (the test above). The module also
    # reads the deadline error itself, as the wrapper may raise it: here the wrapper is a mock.
    It 'reports timeout, and sends nothing more, when the wrapper raises the deadline error for the probe' {
        Mock Invoke-ScanAzGraph -MockWith { throw [ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.') }
        $rows = Invoke-PosturePreflight
        Should -Invoke Invoke-ScanAzGraph -Times 1 -Exactly -Scope It
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'timeout'
        $rows[0].ok | Should -BeFalse
        $rows[0].kind | Should -BeExactly 'timeout'
        $script:State.Calls.Count | Should -Be 0
    }

    It 'sends no alert probe, and says that the deadline passed, when it passes after the Resource Graph probe' {
        $context = Get-TestContext
        $reply = Get-GraphReply -Row $script:BaseResources
        $expire = { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1); $reply }.GetNewClosure()
        Initialize-World @{ Resource = @{ Respond = $expire } }
        $rows = Invoke-PosturePreflight -Context $context
        @($rows | ForEach-Object { $_.id }) | Should -Be @('rbac', 'alert-source')
        $rows[0].ok | Should -BeTrue
        $rows[1].ok | Should -BeTrue
        $rows[1].message | Should -Match 'deadline'
        $rows[1].message | Should -Not -Match 'alerts-unreadable|alerts-not-connected'
        (Get-CallCount -Route 'probe') | Should -Be 0
    }

    It 'reports the alert source as a note, not as a failure, when it is <Case>' -ForEach @(
        @{ Case = 'not in the workspace'; Alert = 'missing'; Token = 'alerts-not-connected' }
        @{ Case = 'not readable'; Alert = 'forbidden'; Token = 'alerts-unreadable' }
        @{ Case = 'failing with a service error'; Alert = 'failed'; Token = 'alerts-unreadable' }
    ) {
        Initialize-World @{ Alert = $Alert }
        $rows = Invoke-PosturePreflight
        $rows.Count | Should -Be 2
        $rows[1].id | Should -BeExactly 'alert-source'
        $rows[1].ok | Should -BeTrue
        $rows[1].message | Should -Match $Token
        @($rows | Where-Object { -not $_.ok }) | Should -BeNullOrEmpty
    }

    It 'says that the alert source is readable when it is' {
        $rows = Invoke-PosturePreflight
        $rows[1].message | Should -Not -Match 'alerts-not-connected|alerts-unreadable|no-drill-window'
    }

    It 'does not read the alert table when the context has <Case>, and says so' -ForEach @(
        @{ Case = 'no workspace'; Set = @{ WorkspaceResourceId = '' }; Token = 'alerts-not-connected' }
        @{ Case = 'a workspace id that is not one'; Set = @{ WorkspaceResourceId = 'not-a-workspace' }; Token = 'alerts-not-connected' }
        @{ Case = 'a workspace id of another kind of resource'; Set = @{ WorkspaceResourceId = '/subscriptions/00000000-0000-0000-0000-000000000005/resourceGroups/rg-posture-ws/providers/Microsoft.Storage/storageAccounts/stposture' }; Token = 'alerts-not-connected' }
        @{ Case = 'no drill window'; Set = @{ DrillWindow = $script:EmptyWindow }; Token = 'no-drill-window' }
    ) {
        $rows = Invoke-PosturePreflight -Context (Get-TestContext -Set $Set)
        $rows.Count | Should -Be 2
        $rows[1].id | Should -BeExactly 'alert-source'
        $rows[1].ok | Should -BeTrue
        $rows[1].message | Should -Match $Token
        (Get-CallCount -Route 'workspace') | Should -Be 0
        (Get-CallCount -Route 'probe') | Should -Be 0
    }

    It 'reports customer-config, and reaches nothing, for a twin group named with <Case>' -ForEach $script:HostileGroupCases {
        $rows = Invoke-PosturePreflight -Context (Get-TestContext -Set @{ TwinRg = $Value })
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'customer-config'
        $rows[0].ok | Should -BeFalse
        $rows[0].kind | Should -BeExactly 'customer-config'
        $script:State.Calls.Count | Should -Be 0
    }

    It 'reports customer-config, and reaches nothing, for a subscription that is <Case>' -ForEach $script:HostileSubscriptionCases {
        $rows = Invoke-PosturePreflight -Context (Get-TestContext -Set @{ SubscriptionId = $Value })
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'customer-config'
        $rows[0].ok | Should -BeFalse
        $script:State.Calls.Count | Should -Be 0
    }

    It 'reports customer-config, and does not throw, when the context lacks <Member>' -ForEach @(
        @{ Member = 'SubscriptionId' }
        @{ Member = 'TwinRg' }
    ) {
        $rows = Invoke-PosturePreflight -Context (Get-TestContext -Remove @($Member))
        $rows.Count | Should -Be 1
        $rows[0].id | Should -BeExactly 'customer-config'
        $script:State.Calls.Count | Should -Be 0
    }
}

Describe 'Scoping: the twin group of the context, in its subscription, and the drill window' {
    BeforeEach { Reset-PostureTest }
    AfterEach { Assert-RunInvariant }
    It 'reads the resources, the assessments and the policy states of the group, one query each, and the alerts once' {
        $null = Invoke-Posture
        (Get-CallCount -Route 'resources') | Should -Be 1
        (Get-CallCount -Route 'assessments') | Should -Be 1
        (Get-CallCount -Route 'policy') | Should -Be 1
        (Get-CallCount -Route 'alerts') | Should -Be 1
        (Get-CallCount -Route 'workspace') | Should -Be 1
        $queries = @($script:State.Calls | Where-Object { $_.Route -cin @('resources', 'assessments', 'policy') } | ForEach-Object { $_.Query })
        ($queries -match "microsoft\.security/assessments").Count | Should -Be 1
        ($queries -match "microsoft\.policyinsights/policystates").Count | Should -Be 1
    }

    It 'asks for the assessments with the projection that leaves out the large additional data' {
        $null = Invoke-Posture
        $query = ($script:State.Calls | Where-Object { $_.Route -ceq 'assessments' }).Query -replace '\s+', ' '
        $query | Should -Match "project id, name, properties = bag_remove_keys\(properties, dynamic\(\['additionalData', 'resourceAdditionalData'\]\)\)"
    }

    It 'names the group of the context in the query exactly as the context spells it, and still matches rows of another case' {
        $context = Get-TestContext -Set @{ TwinRg = 'RG-Posture-Test' }
        $result = Invoke-Posture -Context $context
        ($script:State.Calls | Where-Object { $_.Route -ceq 'assessments' }).Query | Should -Match "resourceGroup =~ 'RG-Posture-Test'"
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.total | Should -Be 5
    }

    It 'restricts the alert query to the drill window and to the resources of the group' {
        $null = Invoke-Posture
        $call = $script:State.Calls | Where-Object { $_.Route -ceq 'alerts' }
        $call.Query | Should -Match 'datetime\(2026-11-03T10:00:00(\.0+)?Z\)'
        $call.Query | Should -Match 'datetime\(2026-11-03T10:15:00(\.0+)?Z\)'
        $call.Query | Should -Match "ResourceId startswith '/subscriptions/00000000-0000-0000-0000-000000000001/resourcegroups/rg-posture-test/'"
        $call.Query | Should -Match '^\s*SecurityAlert\b'
        $call.Timespan | Should -Match '^2026-11-03T10:00:00(\.0+)?Z/2026-11-03T10:15:00(\.0+)?Z$'
        $call.Url | Should -BeExactly "https://api.loganalytics.io/v1/workspaces/$($script:CustomerId)/query"
    }

    # The alert query holds the window as TimeGenerated between (datetime(<start>) .. datetime(<end>)): a reversed window is a valid query that
    # returns no alert, and the module would read complete without ever seeing one. The instants are written here as literal text, not
    # computed the way the module computes them.
    It 'asks for the alerts from the start of the drill window to its end, and then for the resources of the group: <Case>' -ForEach @(
        @{ Case = 'a window of whole seconds'; Start = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc); End = [datetime]::new(2026, 11, 3, 10, 15, 0, [System.DateTimeKind]::Utc); From = '2026-11-03T10:00:00.0000000Z'; To = '2026-11-03T10:15:00.0000000Z' }
        @{ Case = 'a window with a fraction of a second at each end'; Start = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc).AddTicks(1234567); End = [datetime]::new(2026, 11, 3, 10, 15, 0, [System.DateTimeKind]::Utc).AddTicks(7654321); From = '2026-11-03T10:00:00.1234567Z'; To = '2026-11-03T10:15:00.7654321Z' }
        @{ Case = 'a window of one tick'; Start = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc); End = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc).AddTicks(1); From = '2026-11-03T10:00:00.0000000Z'; To = '2026-11-03T10:00:00.0000001Z' }
        @{ Case = 'a window that crosses midnight and the end of a month'; Start = [datetime]::new(2026, 10, 31, 23, 50, 0, [System.DateTimeKind]::Utc); End = [datetime]::new(2026, 11, 1, 0, 5, 0, [System.DateTimeKind]::Utc); From = '2026-10-31T23:50:00.0000000Z'; To = '2026-11-01T00:05:00.0000000Z' }
    ) {
        $context = Get-TestContext -Set @{ DrillWindow = [pscustomobject]@{ Start = $Start; End = $End } }
        $null = Invoke-Posture -Context $context
        @($script:State.Calls | Where-Object { $_.Route -ceq 'alerts' }).Count | Should -Be 1
        $call = $script:State.Calls | Where-Object { $_.Route -ceq 'alerts' }
        $window = "TimeGenerated between (datetime($From) .. datetime($To))"
        $scope = "ResourceId startswith '/subscriptions/00000000-0000-0000-0000-000000000001/resourcegroups/rg-posture-test/'"
        $call.Query | Should -MatchExactly ('^SecurityAlert \| where ' + [regex]::Escape($window) + ' \| where ' + [regex]::Escape($scope) + ' \| ')
        $call.Timespan | Should -BeExactly "$From/$To"
    }

    It 'sends no alert query for a window that does not end after it starts, and reads one that ends a tick later: <Case>' -ForEach @(
        @{ Case = 'an end before the start'; End = [datetime]::new(2026, 11, 3, 9, 59, 59, [System.DateTimeKind]::Utc); Queries = 0; Reason = 'no-drill-window' }
        @{ Case = 'an end that is the start'; End = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc); Queries = 0; Reason = 'no-drill-window' }
        @{ Case = 'an end one tick after the start'; End = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc).AddTicks(1); Queries = 1; Reason = '' }
    ) {
        $window = [pscustomobject]@{ Start = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc); End = $End }
        $result = Invoke-Posture -Context (Get-TestContext -Set @{ DrillWindow = $window })
        (Get-CallCount -Route 'alerts') | Should -Be $Queries
        (Get-CallCount -Route 'workspace') | Should -Be $Queries
        if ($Reason) {
            $result.coverage.reason | Should -BeExactly $Reason
            (Select-Note -Result $result -Reason $Reason).Count | Should -Be 1
        }
        else { $result.coverage.state | Should -BeExactly 'complete' }
    }

    It 'reads the customer id from the workspace of the context' {
        $null = Invoke-Posture
        $call = $script:State.Calls | Where-Object { $_.Route -ceq 'workspace' }
        $call.Url | Should -Match ([regex]::Escape("https://management.azure.com$($script:WorkspaceId)?api-version="))
    }

    It 'turns a window of <Case> into UTC' -ForEach @(
        @{ Case = 'local times'; Start = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Local); End = [datetime]::new(2026, 11, 3, 10, 15, 0, [System.DateTimeKind]::Local); StartText = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Local).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss'); EndText = [datetime]::new(2026, 11, 3, 10, 15, 0, [System.DateTimeKind]::Local).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ss') }
        @{ Case = 'times of no stated kind, read as UTC'; Start = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Unspecified); End = [datetime]::new(2026, 11, 3, 10, 15, 0, [System.DateTimeKind]::Unspecified); StartText = '2026-11-03T10:00:00'; EndText = '2026-11-03T10:15:00' }
        @{ Case = 'text with an offset'; Start = '2026-11-03T03:00:00-07:00'; End = '2026-11-03T03:15:00-07:00'; StartText = '2026-11-03T10:00:00'; EndText = '2026-11-03T10:15:00' }
    ) {
        $context = Get-TestContext -Set @{ DrillWindow = [pscustomobject]@{ Start = $Start; End = $End } }
        $null = Invoke-Posture -Context $context
        $call = $script:State.Calls | Where-Object { $_.Route -ceq 'alerts' }
        $call.Query | Should -Match ([regex]::Escape("datetime($StartText"))
        $call.Query | Should -Match ([regex]::Escape("datetime($EndText"))
        $call.Timespan | Should -Match ('^' + [regex]::Escape($StartText) + '.*Z/' + [regex]::Escape($EndText) + '.*Z$')
    }

    It 'never reports a row of another group, another subscription or another resource group of a look-alike name' {
        $otherGroup = Get-TwinResourceId -Name 'stelsewhere' -Group 'rg-elsewhere'
        $otherSubscription = Get-TwinResourceId -Name 'stforeign' -Subscription '00000000-0000-0000-0000-000000000002'
        $extraResources = @(
            [pscustomobject]@{ id = $otherGroup; name = 'stelsewhere'; type = 'microsoft.storage/storageaccounts' }
            [pscustomobject]@{ id = $otherSubscription; name = 'stforeign'; type = 'microsoft.storage/storageaccounts' }
        )
        $extraAssessments = @(
            Build-AssessmentRow -ResourceId $otherGroup -Key 'x1' -DisplayName 'Assessment of another group' -Severity 'High' -Status 'Unhealthy'
            Build-AssessmentRow -ResourceId $otherSubscription -Key 'x2' -DisplayName 'Assessment of another subscription' -Severity 'High' -Status 'Unhealthy'
        )
        $extraPolicy = @(
            Build-PolicyRow -ResourceId $otherGroup -Key 'p1'
            Build-PolicyRow -ResourceId $otherSubscription -Key 'p2'
        )
        $extraAlerts = @(
            Build-AlertRow -Key 'alert-elsewhere' -ResourceId $otherGroup -Name 'Alert of another group' -Severity 'High'
            Build-AlertRow -Key 'alert-foreign' -ResourceId $otherSubscription -Name 'Alert of another subscription' -Severity 'High'
        )
        Initialize-World @{
            Resource   = @($script:BaseResources) + $extraResources
            Assessment = @($script:CompleteAssessments) + $extraAssessments
            Policy     = @($script:BasePolicy) + $extraPolicy
            AlertRow   = @($script:SyntheticAlerts) + $extraAlerts
        }
        $result = Invoke-Posture
        $text = ConvertTo-Json -InputObject $result -Depth 20
        $text | Should -Not -Match 'rg-elsewhere|stelsewhere|stforeign|00000000-0000-0000-0000-000000000002|another group|another subscription'
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.total | Should -Be 5
        $result.coverage.scope.inspected | Should -Be 5
        $result.findings.Count | Should -Be 9
    }

    It 'compares a group with the invariant ordinal rule: a Kelvin sign is not a k' {
        $group = 'rg-kx-test'
        $lookalike = 'rg-' + [string][char]0x212A + 'x-test'
        $own = Get-TwinResourceId -Name 'stown' -Group $group
        $other = Get-TwinResourceId -Name 'stother' -Group $lookalike
        Initialize-World @{
            Resource   = @([pscustomobject]@{ id = $own; name = 'stown'; type = 'microsoft.storage/storageaccounts' }, [pscustomobject]@{ id = $other; name = 'stother'; type = 'microsoft.storage/storageaccounts' })
            Assessment = @(
                (Build-AssessmentRow -ResourceId $own -Key 'a1' -DisplayName 'Own assessment' -Severity 'Low' -Status 'Healthy')
                (Build-AssessmentRow -ResourceId $other -Key 'a2' -DisplayName 'Look-alike assessment' -Severity 'High' -Status 'Unhealthy')
            )
            Policy     = @(Build-PolicyRow -ResourceId $other -Key 'p1')
            Alert      = 'rows'
            AlertRow   = @(Build-AlertRow -Key 'alert-lookalike' -ResourceId $other -Name 'Look-alike alert' -Severity 'High')
        }
        $result = Invoke-Posture -Context (Get-TestContext -Set @{ TwinRg = $group })
        $result.coverage.scope.total | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 1
        $result.findings.Count | Should -Be 0
        $result.coverage.state | Should -BeExactly 'complete'
    }

    It 'reports unavailable(customer-config) and makes no call for a twin group named with <Case>' -ForEach $script:HostileGroupCases {
        $result = Invoke-Posture -Context (Get-TestContext -Set @{ TwinRg = $Value })
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $script:State.Calls.Count | Should -Be 0
    }

    It 'reports unavailable(customer-config) and makes no call for a subscription that is <Case>' -ForEach $script:HostileSubscriptionCases {
        $result = Invoke-Posture -Context (Get-TestContext -Set @{ SubscriptionId = $Value })
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $script:State.Calls.Count | Should -Be 0
    }

    It 'reports unavailable(customer-config) when the context lacks <Member> or holds it as <Case>' -ForEach @(
        @{ Member = 'SubscriptionId'; Case = 'a missing member'; Set = @{}; Remove = @('SubscriptionId') }
        @{ Member = 'TwinRg'; Case = 'a missing member'; Set = @{}; Remove = @('TwinRg') }
        @{ Member = 'TwinRg'; Case = 'a number'; Set = @{ TwinRg = 42 }; Remove = @() }
        @{ Member = 'SubscriptionId'; Case = 'a null'; Set = @{ SubscriptionId = $script:NullValue }; Remove = @() }
    ) {
        $result = Invoke-Posture -Context (Get-TestContext -Set $Set -Remove $Remove)
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $script:State.Calls.Count | Should -Be 0
    }

    It 'accepts the all-zero subscription id that the contract suite uses' {
        $context = Get-TestContext -Set @{ SubscriptionId = '00000000-0000-0000-0000-000000000000' }
        $result = Invoke-Posture -Context $context
        (Get-CallCount -Route 'resources') | Should -Be 1
        $result.coverage.reason | Should -Not -BeExactly 'customer-config'
    }
}

Describe 'Findings from the assessments' {
    BeforeEach { Reset-PostureTest }
    AfterEach { Assert-RunInvariant }
    It 'turns an unhealthy assessment of Defender severity <Raw> into a posture finding of severity <Expected>' -ForEach $script:SeverityCases {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -DisplayName 'Synthetic unhealthy assessment' -Severity $Raw -Status 'Unhealthy')
            Policy     = @()
            Alert      = 'empty'
        }
        $result = Invoke-Posture
        $findings = Select-Finding -Result $result -Category 'posture'
        $findings.Count | Should -Be 1
        $findings[0].severity | Should -BeExactly $Expected
    }

    It 'keeps the shape of the service answer: the one unhealthy row of the base replies gives one low finding with the resource, the title and a pointer' {
        $result = Invoke-Posture
        $findings = Select-Finding -Result $result -Category 'posture'
        $findings.Count | Should -Be 1
        $findings[0].severity | Should -BeExactly 'low'
        $findings[0].title | Should -BeExactly 'Access to storage accounts with firewall and virtual network configurations should be restricted'
        $findings[0].resourceRef | Should -BeExactly $script:Storage2
        $findings[0].id | Should -MatchExactly '^posture-[0-9a-f]{16}$'
        $findings[0].evidenceRef | Should -MatchExactly '^scan-engines/defender-posture/query-results\.json#resource-graph-assessments/[0-9a-f]{16}$'
    }

    It 'reports an assessment whose status is <Status> as <Count> finding(s) and as <Evidence> evidence of the resource' -ForEach @(
        @{ Status = 'Healthy'; Count = 0; Evidence = 'evaluated' }
        @{ Status = 'Unhealthy'; Count = 1; Evidence = 'evaluated' }
        @{ Status = 'UNHEALTHY'; Count = 1; Evidence = 'evaluated' }
        @{ Status = 'healthy'; Count = 0; Evidence = 'evaluated' }
        @{ Status = 'NotApplicable'; Count = 0; Evidence = 'no' }
        @{ Status = 'Weird'; Count = 0; Evidence = 'no' }
        @{ Status = ''; Count = 0; Evidence = 'no' }
        @{ Status = $script:NullValue; Count = 0; Evidence = 'no' }
    ) {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'High' -Status $Status)
            Policy     = @()
            Alert      = 'empty'
        }
        $result = Invoke-Posture
        (Select-Finding -Result $result -Category 'posture').Count | Should -Be $Count
        if ($Evidence -ceq 'evaluated') {
            $result.coverage.scope.inspected | Should -Be 1
            $result.coverage.state | Should -BeExactly 'complete'
        }
        else {
            $result.coverage.scope.inspected | Should -Be 0
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'assessments-pending'
        }
    }

    It 'takes the resource of an assessment from the id of the row when the row has no resource details' {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'High' -Status 'Unhealthy' -WithoutDetails)
            Policy     = @()
            Alert      = 'empty'
        }
        $result = Invoke-Posture
        $findings = Select-Finding -Result $result -Category 'posture'
        $findings.Count | Should -Be 1
        $findings[0].resourceRef | Should -BeExactly $script:Storage2
        $result.coverage.scope.inspected | Should -Be 1
    }

    It 'keeps the id that the answer gives for a resource that the list does not show, and counts it' {
        $unlisted = Get-TwinResourceId -Name 'stunlisted'
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(
                (Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'Low' -Status 'Healthy')
                (Build-AssessmentRow -ResourceId $unlisted -Key 'k2' -DisplayName 'Assessment of an unlisted resource' -Severity 'High' -Status 'Unhealthy')
            )
            Policy     = @()
            Alert      = 'empty'
        }
        $result = Invoke-Posture
        $findings = Select-Finding -Result $result -Category 'posture'
        $findings.Count | Should -Be 1
        $findings[0].resourceRef | Should -BeExactly (ConvertTo-AsciiLower -Text $unlisted)
        $result.coverage.scope.total | Should -Be 2
        $result.coverage.scope.inspected | Should -Be 2
    }

    It 'gives the title of the assessment, cleaned, and a name for an assessment that has none' {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(
                (Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -DisplayName "  Line one`r`n   line two`t`u{200B}end  " -Severity 'Low' -Status 'Unhealthy')
                (Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k2' -DisplayName '' -Severity 'Low' -Status 'Unhealthy')
                (Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k3' -DisplayName ('x' * 500) -Severity 'Low' -Status 'Unhealthy')
            )
            Policy     = @()
            Alert      = 'empty'
        }
        $result = Invoke-Posture
        $titles = @((Select-Finding -Result $result -Category 'posture') | ForEach-Object { $_.title })
        $titles.Count | Should -Be 3
        $titles | Should -Contain 'Line one line two end'
        @($titles | Where-Object { $_.Length -gt 200 }) | Should -BeNullOrEmpty
        @($titles | Where-Object { $_ -match '[\x00-\x1F\u200B]' }) | Should -BeNullOrEmpty
        @($titles | Where-Object { $_ -match 'k2' }).Count | Should -Be 1
    }

    # A text of the service is cut at 160 characters: after the redaction and after the white space is collapsed, and the end of the cut is
    # trimmed. The texts are letters only, so that nothing in them is redacted.
    It 'cuts the title of an assessment at 160 characters: <Case>' -ForEach @(
        @{ Case = 'a text of 159 characters stays whole'; Key = 'k1'; Display = ('a' * 159); Title = ('a' * 159) }
        @{ Case = 'a text of 160 characters stays whole'; Key = 'k1'; Display = ('a' * 160); Title = ('a' * 160) }
        @{ Case = 'a text of 161 characters is cut to 160'; Key = 'k1'; Display = ('a' * 161); Title = ('a' * 160) }
        @{ Case = 'a cut that ends on a space loses the space'; Key = 'k1'; Display = (('a' * 159) + ' b'); Title = ('a' * 159) }
        @{ Case = 'white space is collapsed before the length is taken'; Key = 'k1'; Display = (('a' * 100) + (' ' * 100) + ('b' * 10)); Title = (('a' * 100) + ' ' + ('b' * 10)) }
        @{ Case = 'the title that stands for a missing one is cut as well'; Key = ('n' * 161); Display = ''; Title = ('Defender assessment ' + ('n' * 140)) }
    ) {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Storage2 -Key $Key -DisplayName $Display -Severity 'Low' -Status 'Unhealthy')
            Policy     = @()
            Alert      = 'empty'
        }
        $findings = Select-Finding -Result (Invoke-Posture) -Category 'posture'
        $findings.Count | Should -Be 1
        $findings[0].title | Should -BeExactly $Title
    }

    It 'reports a row that the service repeats once: an assessment, and a policy state' {
        Initialize-World @{
            Assessment = @($script:CompleteAssessments) + @($script:BaseAssessment[2], $script:BaseAssessment[2])
            Policy     = @($script:BasePolicy) + @($script:BasePolicy[0])
        }
        $result = Invoke-Posture
        (Select-Finding -Result $result -Category 'posture').Count | Should -Be 1
        (Select-Finding -Result $result -Category 'policy').Count | Should -Be 3
        $result.coverage.scope.total | Should -Be 5
        $result.coverage.state | Should -BeExactly 'complete'
        @($result.findings | ForEach-Object { $_.id } | Sort-Object -Unique).Count | Should -Be $result.findings.Count
    }

    It 'never carries the raw answer: no description, remediation text, link or markup of the base rows' {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -DisplayName 'Synthetic unhealthy assessment' -Severity 'High' -Status 'Unhealthy')
            Policy     = @()
            Alert      = 'empty'
        }
        $text = ConvertTo-Json -InputObject (Invoke-Posture) -Depth 20
        $text | Should -Not -Match 'Anonymous public read access|remediationDescription|<br>|<a href|https?://|azurePortal|assessmentKey|Learn more|DataExfiltration|UnauthenticatedAccess'
    }
}

Describe 'Findings from the policy states' {
    BeforeEach { Reset-PostureTest }
    AfterEach { Assert-RunInvariant }
    It 'turns each non-compliant state of the base reply into a policy finding at the default severity, and a compliant one into none' {
        $result = Invoke-Posture
        $findings = Select-Finding -Result $result -Category 'policy'
        $findings.Count | Should -Be 3
        foreach ($finding in $findings) {
            $finding.severity | Should -BeExactly 'medium'
            $finding.resourceRef | Should -BeExactly $script:Registry10
            $finding.title | Should -Match 'azurecontainerregistryvulnerabilityassessment'
            $finding.id | Should -MatchExactly '^policy-[0-9a-f]{16}$'
            $finding.evidenceRef | Should -MatchExactly '^scan-engines/defender-posture/query-results\.json#resource-graph-policy-states/[0-9a-f]{16}$'
        }
        @($findings | ForEach-Object { $_.id } | Sort-Object -Unique).Count | Should -Be 3
    }

    It 'gives the severity of options.policySeverity: <Raw> gives <Expected>' -ForEach @(
        @{ Raw = 'low'; Expected = 'low' }
        @{ Raw = 'high'; Expected = 'high' }
        @{ Raw = 'critical'; Expected = 'critical' }
        @{ Raw = 'info'; Expected = 'info' }
        @{ Raw = 'HIGH'; Expected = 'high' }
        @{ Raw = 'urgent'; Expected = 'medium' }
        @{ Raw = ''; Expected = 'medium' }
        @{ Raw = $script:NullValue; Expected = 'medium' }
        @{ Raw = 5; Expected = 'medium' }
    ) {
        $result = Invoke-Posture -Override @{ policySeverity = $Raw }
        $severities = @((Select-Finding -Result $result -Category 'policy') | ForEach-Object { $_.severity } | Sort-Object -Unique)
        $severities | Should -Be @($Expected)
    }

    It 'names the policy by <Case>' -ForEach @(
        @{ Case = 'its reference'; Reference = 'ref-a'; Definition = 'def-b'; Assignment = 'asg-c'; Expected = 'ref-a' }
        @{ Case = 'its definition when the reference is empty'; Reference = ''; Definition = 'def-b'; Assignment = 'asg-c'; Expected = 'def-b' }
        @{ Case = 'its assignment when the reference and the definition are empty'; Reference = ''; Definition = ''; Assignment = 'asg-c'; Expected = 'asg-c' }
        @{ Case = 'a plain word when nothing names it'; Reference = ''; Definition = ''; Assignment = ''; Expected = 'policy' }
    ) {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -Skip 3 -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Registry10 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'Low' -Status 'Healthy')
            Policy     = @(Build-PolicyRow -ResourceId $script:Registry10 -Key 's1' -Reference $Reference -Definition $Definition -Assignment $Assignment)
            Alert      = 'empty'
        }
        $result = Invoke-Posture
        $findings = Select-Finding -Result $result -Category 'policy'
        $findings.Count | Should -Be 1
        $findings[0].title | Should -Match ([regex]::Escape($Expected))
    }

    It 'cuts the name of a policy at 160 characters, whichever of its three members gives it: <Case>' -ForEach @(
        @{ Case = 'a reference of 160 characters stays whole'; Reference = ('q' * 160); Definition = ''; Assignment = ''; Name = ('q' * 160) }
        @{ Case = 'a reference of 161 characters is cut to 160'; Reference = ('q' * 161); Definition = ''; Assignment = ''; Name = ('q' * 160) }
        @{ Case = 'a reference that ends on a space after the cut loses the space'; Reference = (('q' * 159) + ' r'); Definition = ''; Assignment = ''; Name = ('q' * 159) }
        @{ Case = 'a definition of 160 characters stays whole'; Reference = ''; Definition = ('q' * 160); Assignment = ''; Name = ('q' * 160) }
        @{ Case = 'a definition of 161 characters is cut to 160'; Reference = ''; Definition = ('q' * 161); Assignment = ''; Name = ('q' * 160) }
        @{ Case = 'an assignment of 160 characters stays whole'; Reference = ''; Definition = ''; Assignment = ('q' * 160); Name = ('q' * 160) }
        @{ Case = 'an assignment of 161 characters is cut to 160'; Reference = ''; Definition = ''; Assignment = ('q' * 161); Name = ('q' * 160) }
    ) {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -Skip 3 -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Registry10 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'Low' -Status 'Healthy')
            Policy     = @(Build-PolicyRow -ResourceId $script:Registry10 -Key 's1' -Reference $Reference -Definition $Definition -Assignment $Assignment)
            Alert      = 'empty'
        }
        $findings = Select-Finding -Result (Invoke-Posture) -Category 'policy'
        $findings.Count | Should -Be 1
        $findings[0].title | Should -BeExactly ('Non-compliant with policy ' + $Name)
    }

    It 'reports a state whose compliance is <State> as <Count> finding(s)' -ForEach @(
        @{ State = 'NonCompliant'; Count = 1 }
        @{ State = 'noncompliant'; Count = 1 }
        @{ State = 'Compliant'; Count = 0 }
        @{ State = 'Exempt'; Count = 0 }
        @{ State = 'Unknown'; Count = 0 }
    ) {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -Skip 3 -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Registry10 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'Low' -Status 'Healthy')
            Policy     = @(Build-PolicyRow -ResourceId $script:Registry10 -Key 's1' -State $State)
            Alert      = 'empty'
        }
        (Select-Finding -Result (Invoke-Posture) -Category 'policy').Count | Should -Be $Count
    }

    It 'skips a state of a deleted resource, and only when the answer says so: <Deleted> gives <Count> finding(s)' -ForEach @(
        @{ Deleted = $true; Count = 0 }
        @{ Deleted = $false; Count = 1 }
        @{ Deleted = $script:NullValue; Count = 1 }
        @{ Deleted = 'true'; Count = 1 }
    ) {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -Skip 3 -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Registry10 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'Low' -Status 'Healthy')
            Policy     = @(Build-PolicyRow -ResourceId $script:Registry10 -Key 's1' -IsDeleted $Deleted)
            Alert      = 'empty'
        }
        (Select-Finding -Result (Invoke-Posture) -Category 'policy').Count | Should -Be $Count
    }

    It 'names the resource of a state by the resourceId of the answer, and by the scope of the row id when the answer has none' {
        $viaMember = Build-PolicyRow -ResourceId $script:Cosmos4 -Key 's1'
        $viaMember.properties.resourceId = (ConvertTo-AsciiLower -Text $script:Registry10)
        $viaId = Build-PolicyRow -ResourceId $script:Identity90 -Key 's2'
        $viaId.properties.PSObject.Properties.Remove('resourceId')
        Initialize-World @{ Policy = @($viaMember, $viaId) }
        $findings = Select-Finding -Result (Invoke-Posture) -Category 'policy'
        $findings.Count | Should -Be 2
        @($findings | ForEach-Object { $_.resourceRef } | Sort-Object) | Should -Be @(@($script:Registry10, $script:Identity90) | Sort-Object)
    }

    It 'reads the policy of a state that sits on the group itself, and never parses the timestamp text of the answer' {
        $groupId = '/subscriptions/{0}/resourceGroups/{1}' -f $script:SubscriptionId, $script:TwinRg
        $row = Build-PolicyRow -ResourceId $script:Registry10 -Key 's1'
        $row.id = ('{0}/providers/microsoft.policyinsights/policystates/s1' -f (ConvertTo-AsciiLower -Text $groupId))
        $row.properties.resourceId = (ConvertTo-AsciiLower -Text $groupId)
        Initialize-World @{ Policy = @($row) }
        $result = Invoke-Posture
        $findings = Select-Finding -Result $result -Category 'policy'
        $findings.Count | Should -Be 1
        $findings[0].resourceRef | Should -BeExactly (ConvertTo-AsciiLower -Text $groupId)
        (ConvertTo-Json -InputObject $result -Depth 20) | Should -Not -Match '8:01:5'
    }
}

Describe 'Findings from the alerts of the drill window' {
    BeforeEach { Reset-PostureTest }
    AfterEach { Assert-RunInvariant }
    It 'reports the newest version of each alert of the group, and none for an alert that names no resource or another group' {
        $result = Invoke-Posture
        $malware = Select-Finding -Result $result -Category 'malware'
        $malware.Count | Should -Be 1
        $malware[0].severity | Should -BeExactly 'high'
        $malware[0].title | Should -BeExactly 'Synthetic malware alert'
        $malware[0].resourceRef | Should -BeExactly $script:Storage2
        $malware[0].id | Should -MatchExactly '^alert-[0-9a-f]{16}$'
        $malware[0].evidenceRef | Should -MatchExactly '^scan-engines/defender-posture/query-results\.json#log-analytics-security-alert/[0-9a-f]{16}$'
        $threat = Select-Finding -Result $result -Category 'threat-intel'
        $threat.Count | Should -Be 1
        $threat[0].severity | Should -BeExactly 'medium'
        $threat[0].resourceRef | Should -BeExactly $script:Storage3
        $anomaly = Select-Finding -Result $result -Category 'anomaly'
        @($anomaly | ForEach-Object { $_.severity } | Sort-Object) | Should -Be @('info', 'low', 'medium')
        (ConvertTo-Json -InputObject $result -Depth 20) | Should -Not -Match 'another group|no resource'
    }

    It 'gives an alert of Defender severity <Raw> the severity <Expected>' -ForEach $script:SeverityCases {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'Low' -Status 'Healthy')
            Policy     = @()
            AlertRow   = @(Build-AlertRow -Key 'alert-1' -ResourceId $script:Storage2 -Severity $Raw)
        }
        $result = Invoke-Posture
        $findings = Select-Finding -Result $result -Category 'anomaly'
        $findings.Count | Should -Be 1
        $findings[0].severity | Should -BeExactly $Expected
    }

    It 'gives an alert of type <Type> the category <Category>' -ForEach @(
        @{ Type = 'Storage.Blob_MalwareHashReputation'; Category = 'malware' }
        @{ Type = 'Synthetic.Malware.Detected'; Category = 'malware' }
        @{ Type = 'MALWARE'; Category = 'malware' }
        @{ Type = 'Synthetic.ThreatIntelligence.Match'; Category = 'threat-intel' }
        @{ Type = 'VM_ThreatIntel_Anomaly'; Category = 'threat-intel' }
        @{ Type = 'Threat_Intelligence'; Category = 'threat-intel' }
        @{ Type = 'MalwareThreatIntel'; Category = 'malware' }
        @{ Type = 'Synthetic.Anomaly.Behavior'; Category = 'anomaly' }
        @{ Type = 'Defender'; Category = 'anomaly' }
        @{ Type = ''; Category = 'anomaly' }
    ) {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'Low' -Status 'Healthy')
            Policy     = @()
            AlertRow   = @(Build-AlertRow -Key 'alert-1' -ResourceId $script:Storage2 -Type $Type -Severity 'High')
        }
        $result = Invoke-Posture
        $findings = Select-Finding -Result $result -Category $Category
        $findings.Count | Should -Be 1
        $findings[0].id | Should -MatchExactly '^alert-'
    }

    It 'cuts the title of an alert at 160 characters, taken from its name or else from its type: <Case>' -ForEach @(
        @{ Case = 'a name of 160 characters stays whole'; Name = ('q' * 160); Type = 'Synthetic.Anomaly.Behavior'; Title = ('q' * 160) }
        @{ Case = 'a name of 161 characters is cut to 160'; Name = ('q' * 161); Type = 'Synthetic.Anomaly.Behavior'; Title = ('q' * 160) }
        @{ Case = 'a name that ends on a space after the cut loses the space'; Name = (('q' * 159) + ' r'); Type = 'Synthetic.Anomaly.Behavior'; Title = ('q' * 159) }
        @{ Case = 'a type of 160 characters stays whole when the alert has no name'; Name = ''; Type = ('t' * 160); Title = ('Security alert ' + ('t' * 160)) }
        @{ Case = 'a type of 161 characters is cut to 160 when the alert has no name'; Name = ''; Type = ('t' * 161); Title = ('Security alert ' + ('t' * 160)) }
        @{ Case = 'a name and a type of no characters give a plain title'; Name = ''; Type = ''; Title = 'Security alert' }
    ) {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'Low' -Status 'Healthy')
            Policy     = @()
            AlertRow   = @(Build-AlertRow -Key 'alert-1' -ResourceId $script:Storage2 -Name $Name -Type $Type -Severity 'Low')
        }
        $findings = Select-Finding -Result (Invoke-Posture) -Category 'anomaly'
        $findings.Count | Should -Be 1
        $findings[0].title | Should -BeExactly $Title
    }

    It 'keeps the newest version of an alert whatever the order of the rows: <Case>' -ForEach @(
        @{ Case = 'old first'; Reverse = $false }
        @{ Case = 'new first'; Reverse = $true }
    ) {
        $rows = @(
            Build-AlertRow -Key 'alert-1' -ResourceId $script:Storage2 -Name 'Old version' -Severity 'Low' -Time '2026-11-03T10:01:00Z'
            Build-AlertRow -Key 'alert-1' -ResourceId $script:Storage2 -Name 'New version' -Severity 'High' -Time '2026-11-03T10:09:00Z'
        )
        if ($Reverse) { [array]::Reverse($rows) }
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'Low' -Status 'Healthy')
            Policy     = @()
            AlertRow   = $rows
        }
        $findings = Select-Finding -Result (Invoke-Posture) -Category 'anomaly'
        $findings.Count | Should -Be 1
        $findings[0].title | Should -BeExactly 'New version'
        $findings[0].severity | Should -BeExactly 'high'
    }

    It 'breaks a tie of two versions of one alert in the same way whatever the order of the rows: <Case>' -ForEach @(
        @{ Case = 'forward'; Reverse = $false }
        @{ Case = 'reversed'; Reverse = $true }
    ) {
        $rows = @(
            Build-AlertRow -Key 'alert-1' -ResourceId $script:Storage2 -Name 'Version A' -Severity 'Low' -Time '2026-11-03T10:05:00Z'
            Build-AlertRow -Key 'alert-1' -ResourceId $script:Storage2 -Name 'Version B' -Severity 'High' -Time '2026-11-03T10:05:00Z'
        )
        if ($Reverse) { [array]::Reverse($rows) }
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'Low' -Status 'Healthy')
            Policy     = @()
            AlertRow   = $rows
        }
        $findings = Select-Finding -Result (Invoke-Posture) -Category 'anomaly'
        $findings.Count | Should -Be 1
        $findings[0].title | Should -BeExactly 'Version B'
    }

    It 'reports two alerts that have no id as two findings, and reads a time that is not a date as the oldest' {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'Low' -Status 'Healthy')
            Policy     = @()
            AlertRow   = @(
                Build-AlertRow -Key '' -ResourceId $script:Storage2 -Name 'Alert one' -Time 'not a date'
                Build-AlertRow -Key '' -ResourceId $script:Storage2 -Name 'Alert two' -Time '2026-11-03T10:05:00Z'
            )
        }
        $findings = Select-Finding -Result (Invoke-Posture) -Category 'anomaly'
        $findings.Count | Should -Be 2
        @($findings | ForEach-Object { $_.id } | Sort-Object -Unique).Count | Should -Be 2
    }

    It 'gives an alert the resource id that the list spells, whatever case the alert uses' {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -DisplayName 'Synthetic assessment' -Severity 'Low' -Status 'Healthy')
            Policy     = @()
            AlertRow   = @(Build-AlertRow -Key 'alert-1' -ResourceId (ConvertTo-AsciiLower -Text $script:Storage2))
        }
        $findings = Select-Finding -Result (Invoke-Posture) -Category 'anomaly'
        $findings[0].resourceRef | Should -BeExactly $script:Storage2
    }
}

Describe 'Coverage: resources are counted, and a resource with no evaluated assessment is pending' {
    BeforeEach { Reset-PostureTest }
    AfterEach { Assert-RunInvariant }
    It 'is complete when every resource has an evaluated assessment and every source was read in full' {
        $result = Invoke-Posture
        $result.engine.id | Should -BeExactly 'defender-posture'
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.PSObject.Properties['reason'] | Should -BeNullOrEmpty
        $result.coverage.fraction | Should -Be 1
        $scope = $result.coverage.scope
        $scope.unit | Should -BeExactly 'resources'
        $scope.total | Should -Be 5
        $scope.inspected | Should -Be 5
        $scope.skipped | Should -Be 0
        $scope.timedOut | Should -Be 0
        $scope.failed | Should -Be 0
        @($result.findings | Where-Object { $_.id -clike 'note-*' }) | Should -BeNullOrEmpty
        $result.findings.Count | Should -Be 9
    }

    It 'is partial with assessments-pending, and the findings of the other sources stay, when resources have no evaluated assessment' {
        Initialize-World @{ Assessment = $script:BaseAssessment }
        $result = Invoke-Posture
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'assessments-pending'
        $result.coverage.fraction | Should -Be 0.6
        $result.coverage.scope.total | Should -Be 5
        $result.coverage.scope.inspected | Should -Be 3
        $result.coverage.scope.skipped | Should -Be 2
        $result.coverage.scope.timedOut | Should -Be 0
        $result.coverage.scope.failed | Should -Be 0
        $note = Select-Note -Result $result -Reason 'assessments-pending'
        $note.Count | Should -Be 1
        $note[0].severity | Should -BeExactly 'info'
        $note[0].category | Should -BeExactly 'posture'
        $note[0].title | Should -Match '2'
        (Select-Finding -Result $result -Category 'posture').Count | Should -Be 1
        (Select-Finding -Result $result -Category 'policy').Count | Should -Be 3
        (Select-Finding -Result $result -Category 'malware').Count | Should -Be 1
    }

    It 'never reports complete while a resource has no evaluated assessment: <Case>' -ForEach @(
        @{ Case = 'no assessment at all'; Kind = 'none'; Inspected = 0 }
        @{ Case = 'assessments that do not apply'; Kind = 'not-applicable'; Inspected = 0 }
        @{ Case = 'assessments of another group only'; Kind = 'elsewhere'; Inspected = 0 }
        @{ Case = 'assessments of some of the resources'; Kind = 'some'; Inspected = 3 }
    ) {
        $rows = @(switch ($Kind) {
                'none' { @() }
                'not-applicable' { @($script:Rid.Values | ForEach-Object { Build-AssessmentRow -ResourceId $_ -Key 'k1' -Status 'NotApplicable' }) }
                'elsewhere' { @(Build-AssessmentRow -ResourceId (Get-TwinResourceId -Name 'stelsewhere' -Group 'rg-elsewhere') -Key 'k1') }
                'some' { @($script:BaseAssessment) }
            })
        Initialize-World @{ Assessment = $rows }
        $result = Invoke-Posture
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'assessments-pending'
        $result.coverage.scope.inspected | Should -Be $Inspected
        $result.coverage.scope.skipped | Should -Be (5 - $Inspected)
    }

    It 'counts a resource once, however many assessments it has and however the list repeats it' {
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1) + @([pscustomobject]@{ id = (ConvertTo-AsciiLower -Text $script:Storage2); name = 'dup'; type = 'microsoft.storage/storageaccounts' })
            Assessment = @(1..3 | ForEach-Object { Build-AssessmentRow -ResourceId $script:Storage2 -Key "k$_" -Status 'Healthy' })
            Policy     = @()
            Alert      = 'empty'
        }
        $result = Invoke-Posture
        $result.coverage.scope.total | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 1
        $result.coverage.state | Should -BeExactly 'complete'
    }

    It 'counts a resource once when its assessments spell its id in different cases' {
        $path = ConvertTo-AsciiLower -Text $script:Storage2
        $first = Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k1' -Status 'Healthy'
        $second = Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k2' -Status 'Unhealthy'
        $second.id = $second.id.Replace($path, $path.Replace('/resourcegroups/', '/ResourceGroups/'))
        Initialize-World @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @($first, $second)
            Policy     = @()
            Alert      = 'empty'
        }
        $result = Invoke-Posture
        $result.coverage.scope.total | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 1
        $result.coverage.scope.skipped | Should -Be 0
        (Select-Finding -Result $result -Category 'posture').Count | Should -Be 1
    }

    It 'is unavailable(no-resources-found) when the group shows no resource, and reads nothing more' {
        Initialize-World @{ Resource = @() }
        $result = Invoke-Posture
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'no-resources-found'
        $result.findings.Count | Should -Be 0
        (Get-CallCount -Route 'assessments') | Should -Be 0
        (Get-CallCount -Route 'policy') | Should -Be 0
        (Get-CallCount -Route 'alerts') | Should -Be 0
    }

    It 'is unavailable(rbac) when the read of <Source> answers <Kind>' -ForEach @(
        @{ Source = 'Resource'; Kind = 'forbidden' }
        @{ Source = 'Resource'; Kind = 'unauthorized' }
        @{ Source = 'Assessment'; Kind = 'forbidden' }
        @{ Source = 'Assessment'; Kind = 'unauthorized' }
    ) {
        Initialize-World @{ $Source = (Get-FailureHandler -Kind $Kind) }
        $result = Invoke-Posture
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'rbac'
        $result.findings.Count | Should -Be 0
    }

    It 'is unavailable(engine-error), and does not throw, when the read of <Source> fails otherwise: <Kind>' -ForEach @(
        @{ Source = 'Resource'; Kind = 'server' }
        @{ Source = 'Resource'; Kind = 'plain' }
        @{ Source = 'Resource'; Kind = 'not-json' }
        @{ Source = 'Assessment'; Kind = 'server' }
        @{ Source = 'Assessment'; Kind = 'plain' }
        @{ Source = 'Assessment'; Kind = 'not-json' }
    ) {
        Initialize-World @{ $Source = (Get-FailureHandler -Kind $Kind) }
        $result = Invoke-Posture
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'engine-error'
        $result.findings.Count | Should -Be 0
    }

    It 'is unavailable(engine-error), and does not throw, when the module itself fails and not a read' {
        if (-not ('PostureThrowingTable' -as [type])) { Add-Type -TypeDefinition 'public class PostureThrowingTable : System.Collections.Hashtable { public override bool Contains(object key) { throw new System.InvalidOperationException("the context is broken"); } }' }
        $WarningPreference = 'SilentlyContinue'
        $result = Invoke-Posture -Context ([PostureThrowingTable]::new())
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'engine-error'
        $result.findings.Count | Should -Be 0
        $script:State.Calls.Count | Should -Be 0
    }

    It 'is partial with policy-unreadable, and keeps what the other sources gave, when the policy read fails: <Kind>' -ForEach @(
        @{ Kind = 'forbidden' }
        @{ Kind = 'server' }
        @{ Kind = 'plain' }
        @{ Kind = 'not-json' }
    ) {
        Initialize-World @{ Policy = (Get-FailureHandler -Kind $Kind) }
        $result = Invoke-Posture
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'policy-unreadable'
        $result.coverage.scope.total | Should -Be 5
        $result.coverage.scope.inspected | Should -Be 5
        (Select-Note -Result $result -Reason 'policy-unreadable').Count | Should -Be 1
        (Select-Finding -Result $result -Category 'policy').Count | Should -Be 0
        (Select-Finding -Result $result -Category 'posture').Count | Should -Be 1
        (Select-Finding -Result $result -Category 'malware').Count | Should -Be 1
    }

    It 'is partial with results-truncated when the read of <Source> was cut by the service, and says so in a note' -ForEach @(
        @{ Source = 'Resource' }
        @{ Source = 'Assessment' }
        @{ Source = 'Policy' }
    ) {
        $rows = switch ($Source) { 'Resource' { $script:BaseResources } 'Assessment' { $script:CompleteAssessments } 'Policy' { $script:BasePolicy } }
        Initialize-World @{ $Source = @{ Reply = (Get-GraphReply -Row $rows -Truncated 'true') } }
        $result = Invoke-Posture
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'results-truncated'
        (Select-Note -Result $result -Reason 'results-truncated').Count | Should -Be 1
    }

    It 'follows the skip token of a page and reads the rows of the next one' {
        $first = Get-GraphReply -Row @($script:CompleteAssessments | Select-Object -First 4) -SkipToken 'token-1'
        $second = Get-GraphReply -Row @($script:CompleteAssessments | Select-Object -Skip 4)
        Initialize-World @{ Assessment = @{ Replies = @($first, $second); Position = 0 } }
        $result = Invoke-Posture
        (Get-CallCount -Route 'assessments') | Should -Be 2
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.inspected | Should -Be 5
    }

    It 'is complete when the alert table answers with no alert at all' {
        Initialize-World @{ Alert = 'empty' }
        $result = Invoke-Posture
        $result.coverage.state | Should -BeExactly 'complete'
        $result.findings.Count | Should -Be 4
    }

    It 'caps coverage at partial with <Token> when the alert source is <Case>, and the resources still count' -ForEach @(
        @{ Case = 'not in the workspace'; Override = @{ Alert = 'missing' }; Set = @{}; Remove = @(); Token = 'alerts-not-connected'; LogCalls = $true }
        @{ Case = 'forbidden'; Override = @{ Alert = 'forbidden' }; Set = @{}; Remove = @(); Token = 'alerts-unreadable'; LogCalls = $true }
        @{ Case = 'failing with a service error'; Override = @{ Alert = 'failed' }; Set = @{}; Remove = @(); Token = 'alerts-unreadable'; LogCalls = $true }
        @{ Case = 'failing with a plain exception'; Override = @{ Alert = 'plain' }; Set = @{}; Remove = @(); Token = 'alerts-unreadable'; LogCalls = $true }
        @{ Case = 'not configured: no workspace'; Override = @{}; Set = @{ WorkspaceResourceId = '' }; Remove = @(); Token = 'alerts-not-connected'; LogCalls = $false }
        @{ Case = 'not configured: a workspace id that is not one'; Override = @{}; Set = @{ WorkspaceResourceId = 'not-a-workspace' }; Remove = @(); Token = 'alerts-not-connected'; LogCalls = $false }
        @{ Case = 'not configured: no workspace member'; Override = @{}; Set = @{}; Remove = @('WorkspaceResourceId'); Token = 'alerts-not-connected'; LogCalls = $false }
        @{ Case = 'without a drill window'; Override = @{}; Set = @{ DrillWindow = $script:EmptyWindow }; Remove = @(); Token = 'no-drill-window'; LogCalls = $false }
        @{ Case = 'without a drill window member'; Override = @{}; Set = @{}; Remove = @('DrillWindow'); Token = 'no-drill-window'; LogCalls = $false }
        @{ Case = 'given a window with no end'; Override = @{}; Set = @{ DrillWindow = $script:WindowWithoutEnd }; Remove = @(); Token = 'no-drill-window'; LogCalls = $false }
        @{ Case = 'given a window that ends before it starts'; Override = @{}; Set = @{ DrillWindow = [pscustomobject]@{ Start = [datetime]::new(2026, 11, 3, 10, 15, 0, [System.DateTimeKind]::Utc); End = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc) } }; Remove = @(); Token = 'no-drill-window'; LogCalls = $false }
        @{ Case = 'given a window of no length'; Override = @{}; Set = @{ DrillWindow = [pscustomobject]@{ Start = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc); End = [datetime]::new(2026, 11, 3, 10, 0, 0, [System.DateTimeKind]::Utc) } }; Remove = @(); Token = 'no-drill-window'; LogCalls = $false }
        @{ Case = 'given a window of text that is no date'; Override = @{}; Set = @{ DrillWindow = [pscustomobject]@{ Start = 'soon'; End = 'later' } }; Remove = @(); Token = 'no-drill-window'; LogCalls = $false }
    ) {
        Initialize-World $Override
        $result = Invoke-Posture -Context (Get-TestContext -Set $Set -Remove $Remove)
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly $Token
        $result.coverage.reason | Should -MatchExactly '^[a-z0-9][a-z0-9-]{0,63}$'
        $result.coverage.scope.total | Should -Be 5
        $result.coverage.scope.inspected | Should -Be 5
        $result.coverage.fraction | Should -Be 1
        (Select-Note -Result $result -Reason $Token).Count | Should -Be 1
        (Select-Note -Result $result -Reason $Token)[0].title | Should -Not -BeNullOrEmpty
        (Select-Finding -Result $result -Category 'malware').Count | Should -Be 0
        (Select-Finding -Result $result -Category 'threat-intel').Count | Should -Be 0
        (Select-Finding -Result $result -Category 'anomaly').Count | Should -Be 0
        (Select-Finding -Result $result -Category 'posture').Count | Should -Be 1
        (Select-Finding -Result $result -Category 'policy').Count | Should -Be 3
        if (-not $LogCalls) {
            (Get-CallCount -Route 'workspace') | Should -Be 0
            (Get-CallCount -Route 'alerts') | Should -Be 0
        }
    }

    It 'reports the alerts of a partial answer, and caps coverage at partial with alerts-unreadable' {
        Initialize-World @{ Alert = 'partial' }
        $result = Invoke-Posture
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'alerts-unreadable'
        (Select-Note -Result $result -Reason 'alerts-unreadable').Count | Should -Be 1
        (Select-Finding -Result $result -Category 'malware').Count | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 5
    }

    It 'names one reason, the most important one, and keeps every condition as a note in a fixed order: <Case>' -ForEach @(
        @{ Case = 'pending resources and a missing alert table'; Pending = $true; Policy = ''; Alert = 'missing'; Truncate = ''; Reason = 'assessments-pending'; Notes = @('assessments-pending', 'alerts-not-connected') }
        @{ Case = 'pending resources and a policy that cannot be read'; Pending = $true; Policy = 'server'; Alert = 'rows'; Truncate = ''; Reason = 'assessments-pending'; Notes = @('assessments-pending', 'policy-unreadable') }
        @{ Case = 'a policy that cannot be read and a missing alert table'; Pending = $false; Policy = 'server'; Alert = 'missing'; Truncate = ''; Reason = 'policy-unreadable'; Notes = @('policy-unreadable', 'alerts-not-connected') }
        @{ Case = 'a policy that cannot be read and alerts that cannot be read'; Pending = $false; Policy = 'forbidden'; Alert = 'forbidden'; Truncate = ''; Reason = 'policy-unreadable'; Notes = @('policy-unreadable', 'alerts-unreadable') }
        @{ Case = 'cut assessments and resources without a row'; Pending = $true; Policy = ''; Alert = 'rows'; Truncate = 'Assessment'; Reason = 'results-truncated'; Notes = @('results-truncated') }
        @{ Case = 'cut policy states and a missing alert table'; Pending = $false; Policy = ''; Alert = 'missing'; Truncate = 'Policy'; Reason = 'results-truncated'; Notes = @('results-truncated', 'alerts-not-connected') }
        @{ Case = 'everything wrong at once'; Pending = $true; Policy = 'server'; Alert = 'failed'; Truncate = 'Resource'; Reason = 'results-truncated'; Notes = @('results-truncated', 'assessments-pending', 'policy-unreadable', 'alerts-unreadable') }
    ) {
        $override = @{ Alert = $Alert }
        if ($Pending) { $override.Assessment = $script:BaseAssessment }
        if ($Policy) { $override.Policy = Get-FailureHandler -Kind $Policy }
        switch ($Truncate) {
            'Resource' { $override.Resource = @{ Reply = (Get-GraphReply -Row $script:BaseResources -Truncated 'true') } }
            'Assessment' { $override.Assessment = @{ Reply = (Get-GraphReply -Row $script:BaseAssessment -Truncated 'true') } }
            'Policy' { $override.Policy = @{ Reply = (Get-GraphReply -Row $script:BasePolicy -Truncated 'true') } }
        }
        Initialize-World $override
        $result = Invoke-Posture
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly $Reason
        @($result.findings | Where-Object { $_.id -clike 'note-*' } | ForEach-Object { $_.id }) | Should -Be @($Notes | ForEach-Object { "note-$_" })
        $result.findings[-1].id | Should -BeExactly "note-$($Notes[-1])"
    }

    # The documented order of the conditions that cap coverage at partial (the .DESCRIPTION of the module): the first one that holds is the
    # reason, and every one that holds is a note, in this order. The list is literal, so that a change of the order in the module fails here.
    # Of the 21 pairs, 17 are built below. The other four cannot hold together: alerts-unreadable, no-drill-window and alerts-not-connected
    # are three states of one source (the alert source has one state), and timeout cannot go with alerts-unreadable, because a read that the
    # deadline cut is followed by an alert read that the deadline refuses, and that refusal is a timeout. Four more cases hold four conditions.
    # The ingredients: list-truncated cuts the list of resources by the service, assessments-pending leaves two resources without an assessment,
    # policy-fails refuses the policy read (403), deadline-after-policy lets the deadline pass during the policy read (the alert read that
    # follows is refused), deadline-cuts-policy lets it pass during a policy read that the service cut, alerts-fail and alerts-missing break
    # the alert read, and no-drill-window and no-workspace leave the alert source nothing to read.
    It 'names the first condition of the documented order as the reason and keeps every condition as a note in that order: <Case>' -ForEach @(
        @{ Case = 'timeout and results-truncated'; Conditions = @('timeout', 'results-truncated'); Ingredients = @('list-truncated', 'deadline-after-policy') }
        @{ Case = 'timeout and assessments-pending'; Conditions = @('timeout', 'assessments-pending'); Ingredients = @('assessments-pending', 'deadline-after-policy') }
        @{ Case = 'timeout and policy-unreadable'; Conditions = @('timeout', 'policy-unreadable'); Ingredients = @('policy-fails', 'deadline-after-policy') }
        @{ Case = 'timeout and no-drill-window'; Conditions = @('timeout', 'no-drill-window'); Ingredients = @('deadline-cuts-policy', 'no-drill-window') }
        @{ Case = 'timeout and alerts-not-connected'; Conditions = @('timeout', 'alerts-not-connected'); Ingredients = @('deadline-cuts-policy', 'no-workspace') }
        @{ Case = 'results-truncated and assessments-pending'; Conditions = @('results-truncated', 'assessments-pending'); Ingredients = @('list-truncated', 'assessments-pending') }
        @{ Case = 'results-truncated and policy-unreadable'; Conditions = @('results-truncated', 'policy-unreadable'); Ingredients = @('list-truncated', 'policy-fails') }
        @{ Case = 'results-truncated and alerts-unreadable'; Conditions = @('results-truncated', 'alerts-unreadable'); Ingredients = @('list-truncated', 'alerts-fail') }
        @{ Case = 'results-truncated and no-drill-window'; Conditions = @('results-truncated', 'no-drill-window'); Ingredients = @('list-truncated', 'no-drill-window') }
        @{ Case = 'results-truncated and alerts-not-connected'; Conditions = @('results-truncated', 'alerts-not-connected'); Ingredients = @('list-truncated', 'alerts-missing') }
        @{ Case = 'assessments-pending and policy-unreadable'; Conditions = @('assessments-pending', 'policy-unreadable'); Ingredients = @('assessments-pending', 'policy-fails') }
        @{ Case = 'assessments-pending and alerts-unreadable'; Conditions = @('assessments-pending', 'alerts-unreadable'); Ingredients = @('assessments-pending', 'alerts-fail') }
        @{ Case = 'assessments-pending and no-drill-window'; Conditions = @('assessments-pending', 'no-drill-window'); Ingredients = @('assessments-pending', 'no-drill-window') }
        @{ Case = 'assessments-pending and alerts-not-connected'; Conditions = @('assessments-pending', 'alerts-not-connected'); Ingredients = @('assessments-pending', 'alerts-missing') }
        @{ Case = 'policy-unreadable and alerts-unreadable'; Conditions = @('policy-unreadable', 'alerts-unreadable'); Ingredients = @('policy-fails', 'alerts-fail') }
        @{ Case = 'policy-unreadable and no-drill-window'; Conditions = @('policy-unreadable', 'no-drill-window'); Ingredients = @('policy-fails', 'no-drill-window') }
        @{ Case = 'policy-unreadable and alerts-not-connected'; Conditions = @('policy-unreadable', 'alerts-not-connected'); Ingredients = @('policy-fails', 'alerts-missing') }
        @{ Case = 'four conditions with a timeout'; Conditions = @('policy-unreadable', 'assessments-pending', 'timeout', 'results-truncated'); Ingredients = @('list-truncated', 'assessments-pending', 'policy-fails', 'deadline-after-policy') }
        @{ Case = 'four conditions with alerts-unreadable'; Conditions = @('alerts-unreadable', 'policy-unreadable', 'assessments-pending', 'results-truncated'); Ingredients = @('list-truncated', 'assessments-pending', 'policy-fails', 'alerts-fail') }
        @{ Case = 'four conditions with no-drill-window'; Conditions = @('no-drill-window', 'policy-unreadable', 'assessments-pending', 'results-truncated'); Ingredients = @('list-truncated', 'assessments-pending', 'policy-fails', 'no-drill-window') }
        @{ Case = 'four conditions with alerts-not-connected'; Conditions = @('alerts-not-connected', 'policy-unreadable', 'assessments-pending', 'results-truncated'); Ingredients = @('list-truncated', 'assessments-pending', 'policy-fails', 'alerts-missing') }
    ) {
        $order = @('timeout', 'results-truncated', 'assessments-pending', 'policy-unreadable', 'alerts-unreadable', 'no-drill-window', 'alerts-not-connected')
        $expected = @($order | Where-Object { $_ -cin $Conditions })
        $expected.Count | Should -Be $Conditions.Count -Because 'every condition of the case is one of the documented ones'
        $context = Get-TestContext
        $override = @{}
        $policyReply = $null
        $expire = $false
        foreach ($ingredient in $Ingredients) {
            switch ($ingredient) {
                'list-truncated' { $override.Resource = @{ Reply = (Get-GraphReply -Row $script:BaseResources -Truncated 'true') } }
                'assessments-pending' { $override.Assessment = $script:BaseAssessment }
                'policy-fails' { $policyReply = (Get-FailureHandler -Kind 'forbidden').Reply }
                'deadline-after-policy' { $expire = $true }
                'deadline-cuts-policy' { $expire = $true; $policyReply = (Get-GraphReply -Row $script:BasePolicy -Truncated 'true') }
                'alerts-fail' { $override.Alert = 'failed' }
                'alerts-missing' { $override.Alert = 'missing' }
                'no-drill-window' { $context.DrillWindow = [pscustomobject]@{ Start = $null; End = $null } }
                'no-workspace' { $context.WorkspaceResourceId = '' }
                default { throw "Unknown ingredient '$ingredient'." }
            }
        }
        if ($expire) {
            $reply = if ($null -ne $policyReply) { $policyReply } else { Get-GraphReply -Row $script:BasePolicy }
            $override.Policy = @{ Respond = { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1); $reply }.GetNewClosure() }
        }
        elseif ($null -ne $policyReply) { $override.Policy = @{ Reply = $policyReply } }
        Initialize-World $override
        $result = Invoke-Posture -Context $context
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly $expected[0]
        @($result.findings | Where-Object { $_.id -clike 'note-*' } | ForEach-Object { $_.id }) | Should -Be @($expected | ForEach-Object { "note-$_" })
    }
}

Describe 'Waiting for assessments (options.waitForAssessmentsMinutes)' {
    BeforeEach {
        Reset-PostureTest
        Mock Start-Sleep -MockWith { }
    }
    AfterEach { Assert-RunInvariant }

    It 'does not wait, and reads the assessments once, by default' {
        Initialize-World @{ Assessment = $script:BaseAssessment }
        $result = Invoke-Posture
        Should -Invoke Start-Sleep -Times 0 -Exactly -Scope It
        (Get-CallCount -Route 'assessments') | Should -Be 1
        $result.coverage.reason | Should -BeExactly 'assessments-pending'
    }

    It 'polls once a minute until the minutes are used, and ends partial when the resources are still pending' {
        Initialize-World @{ Assessment = $script:BaseAssessment }
        $result = Invoke-Posture -Override @{ waitForAssessmentsMinutes = 3 }
        Should -Invoke Start-Sleep -Times 3 -Exactly -Scope It -ParameterFilter { $Seconds -eq 60 }
        (Get-CallCount -Route 'assessments') | Should -Be 4
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'assessments-pending'
        $result.coverage.scope.inspected | Should -Be 3
    }

    It 'stops polling as soon as every resource has an evaluated assessment' {
        $pending = Get-GraphReply -Row $script:BaseAssessment
        $done = Get-GraphReply -Row $script:CompleteAssessments
        Initialize-World @{ Assessment = @{ Replies = @($pending, $done); Position = 0 } }
        $result = Invoke-Posture -Override @{ waitForAssessmentsMinutes = 5 }
        Should -Invoke Start-Sleep -Times 1 -Exactly -Scope It
        (Get-CallCount -Route 'assessments') | Should -Be 2
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.inspected | Should -Be 5
    }

    It 'does not wait when nothing is pending' {
        $null = Invoke-Posture -Override @{ waitForAssessmentsMinutes = 5 }
        Should -Invoke Start-Sleep -Times 0 -Exactly -Scope It
        (Get-CallCount -Route 'assessments') | Should -Be 1
    }

    It 'waits for the minutes of a fraction as far as whole polls go: 1.5 minutes is one poll' {
        Initialize-World @{ Assessment = $script:BaseAssessment }
        $null = Invoke-Posture -Override @{ waitForAssessmentsMinutes = 1.5 }
        Should -Invoke Start-Sleep -Times 1 -Exactly -Scope It
        (Get-CallCount -Route 'assessments') | Should -Be 2
    }

    It 'never sleeps past the deadline: a deadline nearer than one poll means no wait' {
        Initialize-World @{ Assessment = $script:BaseAssessment }
        $context = Get-TestContext -Set @{ DeadlineUtc = [datetime]::UtcNow.AddSeconds(30) }
        $result = Invoke-Posture -Context $context -Override @{ waitForAssessmentsMinutes = 5 }
        Should -Invoke Start-Sleep -Times 0 -Exactly -Scope It
        (Get-CallCount -Route 'assessments') | Should -Be 1
        $result.coverage.reason | Should -BeExactly 'assessments-pending'
    }

    It 'sleeps while the deadline is further away than one poll' {
        Initialize-World @{ Assessment = $script:BaseAssessment }
        $context = Get-TestContext -Set @{ DeadlineUtc = [datetime]::UtcNow.AddMinutes(10) }
        $null = Invoke-Posture -Context $context -Override @{ waitForAssessmentsMinutes = 2 }
        Should -Invoke Start-Sleep -Times 2 -Exactly -Scope It
    }

    It 'does not wait for a value that is <Case>' -ForEach @(
        @{ Case = 'zero'; Value = 0 }
        @{ Case = 'negative'; Value = -3 }
        @{ Case = 'text'; Value = 'abc' }
        @{ Case = 'numeric text'; Value = '3' }
        @{ Case = 'null'; Value = $script:NullValue }
        @{ Case = 'a boolean'; Value = $true }
        @{ Case = 'not a number'; Value = [double]::NaN }
    ) {
        Initialize-World @{ Assessment = $script:BaseAssessment }
        $null = Invoke-Posture -Override @{ waitForAssessmentsMinutes = $Value }
        Should -Invoke Start-Sleep -Times 0 -Exactly -Scope It
        (Get-CallCount -Route 'assessments') | Should -Be 1
    }

    It 'keeps what it had when a poll fails, and stops polling' {
        $pending = Get-GraphReply -Row $script:BaseAssessment
        $failure = (Get-FailureHandler -Kind 'server').Reply
        Initialize-World @{ Assessment = @{ Replies = @($pending, $failure); Position = 0 } }
        $result = Invoke-Posture -Override @{ waitForAssessmentsMinutes = 3 }
        Should -Invoke Start-Sleep -Times 1 -Exactly -Scope It
        (Get-CallCount -Route 'assessments') | Should -Be 2
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.scope.inspected | Should -Be 3
        (Select-Finding -Result $result -Category 'posture').Count | Should -Be 1
    }

    It 'keeps what it had when a poll is cut by the service, and stops polling' {
        $pending = Get-GraphReply -Row $script:BaseAssessment
        $cut = Get-GraphReply -Row $script:CompleteAssessments -Truncated 'true'
        Initialize-World @{ Assessment = @{ Replies = @($pending, $cut); Position = 0 } }
        $result = Invoke-Posture -Override @{ waitForAssessmentsMinutes = 3 }
        Should -Invoke Start-Sleep -Times 1 -Exactly -Scope It
        (Get-CallCount -Route 'assessments') | Should -Be 2
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'assessments-pending'
        $result.coverage.scope.inspected | Should -Be 3
    }
}

Describe 'The deadline' {
    BeforeEach { Reset-PostureTest }
    AfterEach { Assert-RunInvariant }
    It 'is unavailable(timeout), without any call, when the deadline has already passed' {
        $context = Get-TestContext -Set @{ DeadlineUtc = [datetime]::UtcNow.AddSeconds(-5) }
        $result = Invoke-Posture -Context $context
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'timeout'
        $result.findings.Count | Should -Be 0
        $script:State.Calls.Count | Should -Be 0
    }

    It 'is partial with timeout, and counts the resources it could not inspect as timed out, when the deadline passes after the list' {
        $context = Get-TestContext
        $reply = Get-GraphReply -Row $script:BaseResources
        $expire = { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1); $reply }.GetNewClosure()
        Initialize-World @{ Resource = @{ Respond = $expire } }
        $result = Invoke-Posture -Context $context
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'timeout'
        $result.coverage.scope.total | Should -Be 5
        $result.coverage.scope.inspected | Should -Be 0
        $result.coverage.scope.skipped | Should -Be 0
        $result.coverage.scope.timedOut | Should -Be 5
        $result.coverage.fraction | Should -Be 0
        @($result.findings | ForEach-Object { $_.id }) | Should -Be @('note-timeout')
        (Get-CallCount -Route 'assessments') | Should -Be 0
    }

    It 'is partial with timeout when the deadline passes after the policy states: the alert source is not read' {
        $context = Get-TestContext
        $reply = Get-GraphReply -Row $script:BasePolicy
        $expire = { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1); $reply }.GetNewClosure()
        Initialize-World @{ Policy = @{ Respond = $expire } }
        $result = Invoke-Posture -Context $context
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'timeout'
        $result.coverage.scope.inspected | Should -Be 5
        (Select-Finding -Result $result -Category 'policy').Count | Should -Be 3
        (Select-Finding -Result $result -Category 'malware').Count | Should -Be 0
        (Select-Note -Result $result -Reason 'timeout').Count | Should -Be 1
        (Get-CallCount -Route 'alerts') | Should -Be 0
    }

    It 'is partial with timeout when the deadline cuts the Resource Graph reads and no alert source is there to say so' {
        $context = Get-TestContext -Set @{ WorkspaceResourceId = '' }
        $reply = Get-GraphReply -Row $script:BaseResources
        $expire = { $context.DeadlineUtc = [datetime]::UtcNow.AddSeconds(-1); $reply }.GetNewClosure()
        Initialize-World @{ Resource = @{ Respond = $expire } }
        $result = Invoke-Posture -Context $context
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'timeout'
        $result.coverage.scope.timedOut | Should -Be 5
        (Select-Note -Result $result -Reason 'timeout').Count | Should -Be 1
        (Select-Note -Result $result -Reason 'alerts-not-connected').Count | Should -Be 1
    }

    # The module also reads the deadline error of the wrapper for the list of resources and for the assessments as unavailable(timeout), although
    # through az the wrapper gives Truncated and the module reads that as a cut (the tests above). The wrapper is a mock that raises the error for
    # one query and calls the real wrapper for the others.
    It 'is unavailable(timeout), and reads nothing more, when the wrapper raises the deadline error for the read of <Source>' -ForEach @(
        @{ Source = 'the resources'; Pattern = '^\s*resources\b'; Invoked = 1; AzCalls = 0 }
        @{ Source = 'the assessments'; Pattern = '^\s*securityresources\b'; Invoked = 2; AzCalls = 1 }
    ) {
        $wrapper = & (Get-Module ScanQuery) { Get-Command Invoke-ScanAzGraph }
        Mock Invoke-ScanAzGraph -MockWith {
            if ($Query -cmatch $Pattern) { throw [ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.') }
            & $wrapper @PesterBoundParameters
        }
        $result = Invoke-Posture
        Should -Invoke Invoke-ScanAzGraph -Times $Invoked -Exactly -Scope It
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'timeout'
        $result.findings.Count | Should -Be 0
        $script:State.Calls.Count | Should -Be $AzCalls
        (Get-CallCount -Route 'policy') | Should -Be 0
        (Get-CallCount -Route 'alerts') | Should -Be 0
    }

    # Invoke-ScanAzGraph turns the deadline error of Invoke-ScanAzRest into Truncated, so through az a policy read never ends in a timeout error.
    # The module reads such an error all the same (a timeout must not be taken for an unreadable policy), and here the wrapper is a mock that raises
    # it for the policy query and calls the real wrapper for the others; Should -Invoke proves that the module called the mock.
    It 'reads a policy read that ends in a timeout as a timeout and not as an unreadable policy: <Case>' -ForEach @(
        @{ Case = 'the Resource Graph wrapper raises the deadline error'; Failure = 'deadline'; Reason = 'timeout'; Absent = 'policy-unreadable' }
        @{ Case = 'the read is refused with HTTP 403'; Failure = 'forbidden'; Reason = 'policy-unreadable'; Absent = 'timeout' }
        @{ Case = 'the read is refused with HTTP 401'; Failure = 'unauthorized'; Reason = 'policy-unreadable'; Absent = 'timeout' }
        @{ Case = 'the read fails with a server error'; Failure = 'server'; Reason = 'policy-unreadable'; Absent = 'timeout' }
    ) {
        if ($Failure -ceq 'deadline') {
            $wrapper = & (Get-Module ScanQuery) { Get-Command Invoke-ScanAzGraph }
            Mock Invoke-ScanAzGraph -MockWith {
                if ($Query -cmatch '^\s*policyresources\b') { throw [ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.') }
                & $wrapper @PesterBoundParameters
            }
        }
        else { Initialize-World @{ Policy = (Get-FailureHandler -Kind $Failure) } }
        $result = Invoke-Posture
        if ($Failure -ceq 'deadline') { Should -Invoke Invoke-ScanAzGraph -Times 3 -Exactly -Scope It }
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly $Reason
        (Select-Note -Result $result -Reason $Reason).Count | Should -Be 1
        (Select-Note -Result $result -Reason $Absent).Count | Should -Be 0
        @($result.findings | Where-Object { $_.id -clike 'note-*' }).Count | Should -Be 1
        (Select-Finding -Result $result -Category 'policy').Count | Should -Be 0
        (Select-Finding -Result $result -Category 'posture').Count | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 5
    }

    It 'works without a deadline in the context' {
        $result = Invoke-Posture -Context (Get-TestContext -Remove @('DeadlineUtc'))
        $result.coverage.state | Should -BeExactly 'complete'
    }
}

Describe 'The findings cap (options.maxFindings)' {
    BeforeEach { Reset-PostureTest }
    AfterEach { Assert-RunInvariant }
    BeforeAll {
        $script:ManyAssessments = @(1..105 | ForEach-Object { Build-AssessmentRow -ResourceId $script:Storage2 -Key ('k{0:D3}' -f $_) -DisplayName ('Synthetic unhealthy assessment {0:D3}' -f $_) -Severity 'Low' -Status 'Unhealthy' })
    }

    It 'keeps the most severe findings, adds one summary finding of the highest severity that it left out, and gives the cap its due' {
        $result = Invoke-Posture -Override @{ maxFindings = 2 }
        $kept = @($result.findings | Where-Object { $_.id -cne 'omitted-findings' -and $_.id -cnotlike 'note-*' })
        @($kept | ForEach-Object { $_.severity } | Sort-Object) | Should -Be @('high', 'medium')
        $summary = @($result.findings | Where-Object { $_.id -ceq 'omitted-findings' })
        $summary.Count | Should -Be 1
        $summary[0].severity | Should -BeExactly 'medium'
        $summary[0].category | Should -BeExactly 'posture'
        $summary[0].title | Should -Match '\b7\b'
        $result.findings.Count | Should -Be 3
    }

    It 'leaves out one finding of severity info with a cap of 8 findings of 9' {
        $result = Invoke-Posture -Override @{ maxFindings = 8 }
        $summary = @($result.findings | Where-Object { $_.id -ceq 'omitted-findings' })
        $summary.Count | Should -Be 1
        $summary[0].severity | Should -BeExactly 'info'
        $summary[0].title | Should -Match '\b1\b'
        $result.findings.Count | Should -Be 9
    }

    It 'adds no summary when the cap is exactly the number of findings, or the default' {
        foreach ($cap in @(9, 10, 100)) {
            $result = Invoke-Posture -Override @{ maxFindings = $cap }
            @($result.findings | Where-Object { $_.id -ceq 'omitted-findings' }).Count | Should -Be 0
            $result.findings.Count | Should -Be 9
        }
    }

    It 'keeps the notes whatever the cap, and does not count them' {
        Initialize-World @{ Assessment = $script:BaseAssessment; Alert = 'missing' }
        $result = Invoke-Posture -Override @{ maxFindings = 1 }
        @($result.findings | Where-Object { $_.id -clike 'note-*' } | ForEach-Object { $_.id }) | Should -Be @('note-assessments-pending', 'note-alerts-not-connected')
        @($result.findings | Where-Object { $_.id -ceq 'omitted-findings' }).Count | Should -Be 1
        @($result.findings | Where-Object { $_.id -cne 'omitted-findings' -and $_.id -cnotlike 'note-*' }).Count | Should -Be 1
    }

    It 'reads a cap that is <Case> as the default of 100' -ForEach @(
        @{ Case = 'zero'; Value = 0 }
        @{ Case = 'negative'; Value = -5 }
        @{ Case = 'text'; Value = 'abc' }
        @{ Case = 'a fraction'; Value = 2.5 }
        @{ Case = 'null'; Value = $script:NullValue }
        @{ Case = 'above the largest the schema allows'; Value = 100000 }
        @{ Case = 'a boolean'; Value = $true }
    ) {
        Initialize-World @{ Resource = @($script:BaseResources | Select-Object -First 1); Assessment = $script:ManyAssessments; Policy = @(); Alert = 'empty' }
        $result = Invoke-Posture -Override @{ maxFindings = $Value }
        @($result.findings | Where-Object { $_.id -cne 'omitted-findings' }).Count | Should -Be 100
        $summary = @($result.findings | Where-Object { $_.id -ceq 'omitted-findings' })
        $summary.Count | Should -Be 1
        $summary[0].title | Should -Match '\b5\b'
    }

    It 'keeps every finding with the largest cap the schema allows' {
        Initialize-World @{ Resource = @($script:BaseResources | Select-Object -First 1); Assessment = $script:ManyAssessments; Policy = @(); Alert = 'empty' }
        $result = Invoke-Posture -Override @{ maxFindings = 1000 }
        $result.findings.Count | Should -Be 105
    }

    # The module does not refuse a cap outside 1 to 1000 (the profile resolver and the option schema do): it reads it as the default of 100, and
    # the summary finding names the cap that was used.
    It 'uses the cap <Used> for options.maxFindings <Value>: 1 and 1000 are the edges of the range, and the values just outside it read as the default' -ForEach @(
        @{ Value = 1; Used = 1; Kept = 1; Summary = '104 more findings were left out because options.maxFindings is 1;' }
        @{ Value = 1000; Used = 1000; Kept = 105; Summary = '' }
        @{ Value = 0; Used = 100; Kept = 100; Summary = '5 more findings were left out because options.maxFindings is 100;' }
        @{ Value = 1001; Used = 100; Kept = 100; Summary = '5 more findings were left out because options.maxFindings is 100;' }
    ) {
        Initialize-World @{ Resource = @($script:BaseResources | Select-Object -First 1); Assessment = $script:ManyAssessments; Policy = @(); Alert = 'empty' }
        $result = Invoke-Posture -Override @{ maxFindings = $Value }
        @($result.findings | Where-Object { $_.id -cne 'omitted-findings' }).Count | Should -Be $Kept
        $summary = @($result.findings | Where-Object { $_.id -ceq 'omitted-findings' })
        if ($Summary) {
            $summary.Count | Should -Be 1
            $summary[0].title | Should -BeLike "$Summary*"
        }
        else { $summary.Count | Should -Be 0 }
    }

    It 'puts the findings that it keeps in the order of the result, not in the order of severity' {
        $names = @('xa', 'xb', 'xc')
        $severities = @('Low', 'Medium', 'High')
        $resources = @($names | ForEach-Object { [pscustomobject]@{ id = (Get-TwinResourceId -Name $_); name = $_; type = 'microsoft.storage/storageaccounts' } })
        $assessments = @(0..2 | ForEach-Object { Build-AssessmentRow -ResourceId (Get-TwinResourceId -Name $names[$_]) -Key "k-$($names[$_])" -DisplayName 'Synthetic unhealthy assessment' -Severity $severities[$_] -Status 'Unhealthy' })
        Initialize-World @{ Resource = $resources; Assessment = $assessments; Policy = @(); Alert = 'empty' }
        $result = Invoke-Posture -Override @{ maxFindings = 2 }
        @($result.findings | Where-Object { $_.id -clike 'posture-*' } | ForEach-Object { ($_.resourceRef -split '/')[-1] }) | Should -Be @('xb', 'xc')
    }
}

Describe 'Determinism: identical answers give an identical result' {
    BeforeEach { Reset-PostureTest }
    AfterEach { Assert-RunInvariant }
    BeforeAll {
        function Get-ComparableJson {
            param([Parameter(Mandatory)][object]$Result)
            ConvertTo-Json -InputObject ($Result | Select-Object -Property * -ExcludeProperty startedAt, completedAt, durationMs) -Depth 20
        }
    }

    It 'gives the same result twice, apart from the three time members' {
        $first = Get-ComparableJson -Result (Invoke-Posture)
        $second = Get-ComparableJson -Result (Invoke-Posture)
        $second | Should -BeExactly $first
    }

    It 'gives the same result when every source answers its rows in the reverse order' {
        $first = Get-ComparableJson -Result (Invoke-Posture)
        $reverse = { param([object[]]$Rows) $copy = @($Rows); [array]::Reverse($copy); , $copy }
        Initialize-World @{
            Resource   = (& $reverse $script:BaseResources)
            Assessment = (& $reverse $script:CompleteAssessments)
            Policy     = (& $reverse $script:BasePolicy)
            AlertRow   = (& $reverse $script:SyntheticAlerts)
        }
        $second = Get-ComparableJson -Result (Invoke-Posture)
        $second | Should -BeExactly $first
    }

    It 'orders the findings by resource, then title, then id, in a fixed ordinal order that ignores case and the culture: <Culture>' -ForEach @(
        @{ Culture = 'en-US' }
        @{ Culture = 'lt-LT' }
        @{ Culture = 'tr-TR' }
    ) {
        $names = @('xj', 'xy', 'a_x', 'a-y', 'B1', 'a1', 'Ix')
        $resources = @($names | ForEach-Object { [pscustomobject]@{ id = (Get-TwinResourceId -Name $_); name = $_; type = 'microsoft.storage/storageaccounts' } })
        $assessments = @($names | ForEach-Object { Build-AssessmentRow -ResourceId (Get-TwinResourceId -Name $_) -Key "k-$_" -DisplayName 'Synthetic unhealthy assessment' -Severity 'Low' -Status 'Unhealthy' })
        $assessments += Build-AssessmentRow -ResourceId (Get-TwinResourceId -Name 'a1') -Key 'k-second' -DisplayName 'a title' -Severity 'Low' -Status 'Unhealthy'
        $assessments += Build-AssessmentRow -ResourceId (Get-TwinResourceId -Name 'a1') -Key 'k-third' -DisplayName 'B title' -Severity 'Low' -Status 'Unhealthy'
        Initialize-World @{ Resource = $resources; Assessment = $assessments; Policy = @(); Alert = 'empty' }
        $saved = [System.Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::InvariantCulture
            $baseline = Invoke-Posture
            [System.Threading.Thread]::CurrentThread.CurrentCulture = [System.Globalization.CultureInfo]::GetCultureInfo($Culture)
            $result = Invoke-Posture
        }
        finally {
            [System.Threading.Thread]::CurrentThread.CurrentCulture = $saved
        }
        # The notes are left out: under tr-TR the query wrapper refuses every workspace id (its case-insensitive pattern is read with the
        # culture), and the module then adds a note. Only the order and the ids of the findings about resources are under test.
        $order = @($result.findings | Where-Object { $_.id -cnotlike 'note-*' } | ForEach-Object { '{0}|{1}' -f ($_.resourceRef -split '/')[-1], $_.title })
        @($result.findings | Where-Object { $_.id -cnotlike 'note-*' } | ForEach-Object { $_.id }) | Should -Be @($baseline.findings | Where-Object { $_.id -cnotlike 'note-*' } | ForEach-Object { $_.id })
        $order | Should -Be @(
            'a-y|Synthetic unhealthy assessment'
            'a1|a title'
            'a1|B title'
            'a1|Synthetic unhealthy assessment'
            'a_x|Synthetic unhealthy assessment'
            'B1|Synthetic unhealthy assessment'
            'Ix|Synthetic unhealthy assessment'
            'xj|Synthetic unhealthy assessment'
            'xy|Synthetic unhealthy assessment'
        )
    }

    It 'orders two findings of one resource and one title by their ids' {
        $rows = @('k-1', 'k-2', 'k-3', 'k-4') | ForEach-Object { Build-AssessmentRow -ResourceId $script:Storage2 -Key $_ -DisplayName 'Same title' -Severity 'Low' -Status 'Unhealthy' }
        Initialize-World @{ Resource = @($script:BaseResources | Select-Object -First 1); Assessment = $rows; Policy = @(); Alert = 'empty' }
        $ids = [string[]]@((Invoke-Posture).findings | ForEach-Object { $_.id })
        $sorted = [string[]]@($ids)
        [array]::Sort($sorted, [System.StringComparer]::Ordinal)
        $ids | Should -Be $sorted
    }

    It 'gives a finding the same id whatever the case in which the service spells the id of the row' {
        $lower = Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k-case' -DisplayName 'Synthetic unhealthy assessment' -Severity 'Low' -Status 'Unhealthy'
        $upper = Copy-FixtureRow -Row $lower
        $upper.id = $lower.id.ToUpperInvariant()
        $ids = foreach ($row in @($lower, $upper)) {
            Initialize-World @{ Resource = @($script:BaseResources | Select-Object -First 1); Assessment = @($row); Policy = @(); Alert = 'empty' }
            , @((Invoke-Posture).findings | Where-Object { $_.id -clike 'posture-*' } | ForEach-Object { $_.id })
        }
        $ids[0].Count | Should -Be 1
        $ids[1] | Should -Be $ids[0]
    }

    It 'gives the same finding ids for the same rows, so that two runs of a drill can be compared' {
        $first = @((Invoke-Posture).findings | ForEach-Object { $_.id })
        $second = @((Invoke-Posture).findings | ForEach-Object { $_.id })
        $second | Should -Be $first
        @($first | Sort-Object -Unique).Count | Should -Be $first.Count
    }
}

Describe 'Evidence: the query results that the findings point to' {
    BeforeEach { Reset-PostureTest }
    AfterEach { Assert-RunInvariant }
    BeforeAll {
        function Get-EvidenceFile {
            param([Parameter(Mandatory)][object]$Context)
            Join-Path $Context.ArtifactsDir 'scan-engines' 'defender-posture' 'query-results.json'
        }
        function Get-TestFile {
            @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File -Force | ForEach-Object { $_.FullName })
        }
    }

    It 'writes one file under ArtifactsDir, and nothing anywhere else' {
        $before = Get-TestFile
        $null = Invoke-Posture
        $new = @(Get-TestFile | Where-Object { $_ -notin $before })
        $new.Count | Should -Be 1
        $new[0] | Should -Be (Get-EvidenceFile -Context $script:Context)
    }

    It 'points at the file and at the queries that it holds, in the result' {
        $result = Invoke-Posture
        $result.evidence.artifactPath | Should -BeExactly $script:EvidencePath
        @($result.evidence.queryIds) | Should -Be @('resource-graph-resources', 'resource-graph-assessments', 'resource-graph-policy-states', 'log-analytics-security-alert')
    }

    It 'holds the rows that were read in the group, each with a reference that a finding can name' {
        $null = Invoke-Posture
        $stored = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-EvidenceFile -Context $script:Context)))
        $stored.schemaVersion | Should -BeExactly '1.0'
        $stored.engine | Should -BeExactly 'defender-posture'
        @($stored.queries.PSObject.Properties.Name) | Should -Be @('resource-graph-resources', 'resource-graph-assessments', 'resource-graph-policy-states', 'log-analytics-security-alert')
        @($stored.queries.'resource-graph-resources'.rows).Count | Should -Be 5
        @($stored.queries.'resource-graph-assessments'.rows).Count | Should -Be 7
        @($stored.queries.'resource-graph-policy-states'.rows).Count | Should -Be 5
        @($stored.queries.'log-analytics-security-alert'.rows).Count | Should -Be 5
        foreach ($name in $stored.queries.PSObject.Properties.Name) {
            foreach ($row in $stored.queries.$name.rows) { $row.ref | Should -MatchExactly '^[0-9a-f]{16}$' }
        }
    }

    It 'has, for every finding that names evidence, a row of that query with that reference' {
        $result = Invoke-Posture
        $stored = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-EvidenceFile -Context $script:Context)))
        $named = @($result.findings | Where-Object { $null -ne $_.PSObject.Properties['evidenceRef'] })
        $named.Count | Should -Be 9
        foreach ($finding in $named) {
            $pointer = $finding.evidenceRef -split '#'
            $pointer[0] | Should -BeExactly $script:EvidencePath
            $query, $reference = $pointer[1] -split '/'
            @($stored.queries.$query.rows | Where-Object { $_.ref -ceq $reference }).Count | Should -Be 1
        }
    }

    It 'holds no raw answer, no link, no markup and no time' {
        $null = Invoke-Posture
        $text = [System.IO.File]::ReadAllText((Get-EvidenceFile -Context $script:Context))
        $text | Should -Not -Match 'Anonymous public read access|remediationDescription|<br>|<a href|https?://|azurePortal|assessmentKey|Learn more|DataExfiltration'
        $text | Should -Not -Match '8:01:5|2026-11-03T10:|2026-01-05|2026-01-12'
    }

    # The stored rows hold the cleaned text of the service, cut at 160 characters like a title. The titles show the name of an assessment, the name of
    # a policy and the name and the type of an alert; these are the fields of the stored rows that no title shows.
    It 'cuts the <Field> of a stored row of <Query> at 160 characters, and leaves a text of 160 whole' -ForEach @(
        @{ Query = 'resource-graph-resources'; Field = 'type' }
        @{ Query = 'resource-graph-assessments'; Field = 'severity' }
        @{ Query = 'resource-graph-assessments'; Field = 'status' }
        @{ Query = 'resource-graph-policy-states'; Field = 'assignment' }
        @{ Query = 'resource-graph-policy-states'; Field = 'state' }
        @{ Query = 'log-analytics-security-alert'; Field = 'status' }
        @{ Query = 'log-analytics-security-alert'; Field = 'product' }
    ) {
        $variants = @(@{ Key = 'whole'; Text = ('q' * 160) }, @{ Key = 'long'; Text = ('z' * 161) })
        $world = @{
            Resource   = @($script:BaseResources | Select-Object -First 1)
            Assessment = @(Build-AssessmentRow -ResourceId $script:Storage2 -Key 'k0' -DisplayName 'Synthetic assessment' -Severity 'Low' -Status 'Healthy')
            Policy     = @()
            Alert      = 'empty'
        }
        switch ("$Query/$Field") {
            'resource-graph-resources/type' { $world.Resource = @($variants | ForEach-Object { [pscustomobject]@{ id = (Get-TwinResourceId -Name "st$($_.Key)"); name = "st$($_.Key)"; type = $_.Text } }) }
            'resource-graph-assessments/severity' { $world.Assessment = @($variants | ForEach-Object { Build-AssessmentRow -ResourceId $script:Storage2 -Key "k-$($_.Key)" -Severity $_.Text -Status 'Healthy' }) }
            'resource-graph-assessments/status' { $world.Assessment = @($variants | ForEach-Object { Build-AssessmentRow -ResourceId $script:Storage2 -Key "k-$($_.Key)" -Status $_.Text }) }
            'resource-graph-policy-states/assignment' { $world.Policy = @($variants | ForEach-Object { Build-PolicyRow -ResourceId $script:Storage2 -Key "s-$($_.Key)" -Assignment $_.Text }) }
            'resource-graph-policy-states/state' { $world.Policy = @($variants | ForEach-Object { Build-PolicyRow -ResourceId $script:Storage2 -Key "s-$($_.Key)" -State $_.Text }) }
            'log-analytics-security-alert/status' {
                $world.Alert = 'rows'
                $world.AlertRow = @($variants | ForEach-Object { $row = Build-AlertRow -Key "a-$($_.Key)" -ResourceId $script:Storage2; $row.Status = $_.Text; $row })
            }
            'log-analytics-security-alert/product' {
                $world.Alert = 'rows'
                $world.AlertRow = @($variants | ForEach-Object { $row = Build-AlertRow -Key "a-$($_.Key)" -ResourceId $script:Storage2; $row.ProductName = $_.Text; $row })
            }
            default { throw "Unknown field $Query/$Field." }
        }
        Initialize-World $world
        $null = Invoke-Posture
        $stored = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Get-EvidenceFile -Context $script:Context)))
        $values = @($stored.queries.$Query.rows | ForEach-Object { $_.$Field })
        @($values | Where-Object { $_ -ceq ('q' * 160) }).Count | Should -Be 1
        @($values | Where-Object { $_ -ceq ('z' * 160) }).Count | Should -Be 1
        @($values | Where-Object { $_.Length -gt 160 }) | Should -BeNullOrEmpty
    }

    It 'is the same file for the same answers' {
        $null = Invoke-Posture
        $first = (Get-FileHash -LiteralPath (Get-EvidenceFile -Context $script:Context) -Algorithm SHA256).Hash
        $null = Invoke-Posture
        $second = (Get-FileHash -LiteralPath (Get-EvidenceFile -Context $script:Context) -Algorithm SHA256).Hash
        $second | Should -BeExactly $first
    }

    It 'writes nothing, and names no evidence, under -WhatIf' {
        $before = Get-TestFile
        $script:LastContext = $script:Context
        $output = @(& $script:EnginePath -Context $script:Context -Options (Get-PostureOption) -WhatIf)
        $output.Count | Should -Be 1
        Assert-ValidResult -Result $output[0]
        @(Get-TestFile | Where-Object { $_ -notin $before }) | Should -BeNullOrEmpty
        $output[0].evidence.PSObject.Properties['artifactPath'] | Should -BeNullOrEmpty
        @($output[0].evidence.queryIds).Count | Should -Be 4
        @($output[0].findings | Where-Object { $null -ne $_.PSObject.Properties['evidenceRef'] }) | Should -BeNullOrEmpty
        $output[0].coverage.state | Should -BeExactly 'complete'
    }

    It 'writes nothing, and names no evidence, when the context has no ArtifactsDir' {
        $before = Get-TestFile
        $result = Invoke-Posture -Context (Get-TestContext -Remove @('ArtifactsDir'))
        @(Get-TestFile | Where-Object { $_ -notin $before }) | Should -BeNullOrEmpty
        $result.evidence.PSObject.Properties['artifactPath'] | Should -BeNullOrEmpty
        @($result.evidence.queryIds).Count | Should -Be 4
        @($result.findings | Where-Object { $null -ne $_.PSObject.Properties['evidenceRef'] }) | Should -BeNullOrEmpty
        $result.coverage.state | Should -BeExactly 'complete'
    }

    It 'returns the result, with a note and no pointer, when the file cannot be written' {
        $blocked = Join-Path $TestDrive 'blocked-artifacts'
        $null = New-Item -ItemType File -Path $blocked -Force
        $result = Invoke-Posture -Context (Get-TestContext -Set @{ ArtifactsDir = $blocked })
        $result.coverage.state | Should -BeExactly 'complete'
        (Select-Note -Result $result -Reason 'evidence-not-written').Count | Should -Be 1
        $result.evidence.PSObject.Properties['artifactPath'] | Should -BeNullOrEmpty
        @($result.findings | Where-Object { $null -ne $_.PSObject.Properties['evidenceRef'] }) | Should -BeNullOrEmpty
    }
}

Describe 'The result and its cost' {
    BeforeEach { Reset-PostureTest }
    AfterEach { Assert-RunInvariant }
    It 'is advisory and not required until the orchestrator stamps it, and names its version' {
        $result = Invoke-Posture
        $result.schemaVersion | Should -BeExactly '1.0'
        $result.mode | Should -BeExactly 'advisory'
        $result.required | Should -BeFalse
        $result.engine.id | Should -BeExactly 'defender-posture'
        $result.engine.version | Should -MatchExactly '^[0-9]+\.[0-9]+\.[0-9]+$'
    }

    It 'costs nothing: zero dollars, zero metered units, the unit none' {
        $result = Invoke-Posture
        $result.cost.estimatedUsd | Should -Be 0
        $result.cost.meteredUnits | Should -Be 0
        $result.cost.unit | Should -BeExactly 'none'
    }

    It 'does not set a score of its own, so that the control plane derives it from the findings' {
        $result = Invoke-Posture
        $result.PSObject.Properties['scores'] | Should -BeNullOrEmpty
    }
}

Describe 'The fixtures of this module and the base replies that the engine reads' {
    It 'marks <Name> as synthetic and says what it is built from' -ForEach @(
        @{ Name = 'resources.synthetic.json' }
        @{ Name = 'security-alerts.synthetic.json' }
    ) {
        $json = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name)))
        $json.synthetic | Should -BeTrue
        $json.source | Should -Not -BeNullOrEmpty
        @($json.rows).Count | Should -BeGreaterThan 0
    }

    It 'keeps the shapes of the service answers that the engine reads: PascalCase resource details, a lower-case path, text timestamps' {
        $row = $script:BaseAssessment[0]
        $names = @($row.properties.resourceDetails.PSObject.Properties.Name)
        @($names | Where-Object { $_ -ceq 'Id' }).Count | Should -Be 1
        @($names | Where-Object { $_ -ceq 'id' }).Count | Should -Be 0
        $row.properties.resourceDetails.Id | Should -MatchExactly '^/subscriptions/[^/]+/resourcegroups/[^/]+/providers/microsoft\.'
        $row.properties.status.code | Should -BeIn @('Healthy', 'Unhealthy')
        $policy = $script:BasePolicy[0]
        $policy.properties.complianceState | Should -Be 'NonCompliant'
        $policy.properties.timestamp | Should -Match '^[0-9]{1,2}/[0-9]{1,2}/[0-9]{4} '
        $script:Storage2 | Should -MatchExactly '/resourceGroups/'
    }

    It 'has no SecurityAlert row in the base replies: the answer for the table is TableNotFound' {
        $recorded = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:ReplyDir 'security-alerts.error.json')))
        $recorded.type | Should -BeExactly 'TableNotFound'
    }
}

Describe 'The call set: reads only, and the same as callset.json' {
    # This describe runs last: every test above has added its requests to the recorder of the mock. A run of a part of the file does not fill the recorder.
    It 'holds only the three reads of the engine: GET of the workspace, POST to Resource Graph and POST to the Log Analytics query endpoint' {
        $script:State.Recorder.Count | Should -BeGreaterThan 0
        foreach ($entry in $script:State.Recorder) {
            $entry | Should -MatchExactly '^(https://management\.azure\.com/subscriptions/[^/?]+/resourceGroups/[^/?]+/providers/Microsoft\.OperationalInsights/workspaces/[^/?]+ GET|https://management\.azure\.com/providers/Microsoft\.ResourceGraph/resources POST|https://api\.loganalytics\.io/v1/workspaces/[^/?]+/query POST)$'
        }
    }

    It 'is the one that tests/core-security/fixtures/defender-posture/callset.json records, sorted by url and then method' {
        $pairs = [System.Collections.Generic.List[object]]::new()
        foreach ($entry in $script:State.Recorder) {
            $split = $entry.LastIndexOf(' ')
            $pairs.Add([pscustomobject]@{ method = $entry.Substring($split + 1); url = $entry.Substring(0, $split) })
        }
        $pairs.Sort([System.Comparison[object]] {
                param($left, $right)
                $byUrl = [string]::CompareOrdinal($left.url, $right.url)
                if ($byUrl -ne 0) { $byUrl } else { [string]::CompareOrdinal($left.method, $right.method) }
            })
        $recorded = @($pairs | ForEach-Object { '{0} {1}' -f $_.url, $_.method })

        $file = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:CallSetPath))
        $file.schemaVersion | Should -BeExactly '1.0'
        $file.module | Should -BeExactly 'defender-posture'
        @($file.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'module', 'calls')
        foreach ($call in $file.calls) { @($call.PSObject.Properties.Name) | Should -Be @('method', 'url') }
        $listed = @($file.calls | ForEach-Object { '{0} {1}' -f $_.url, $_.method })
        $listed | Should -Be $recorded
    }
}
