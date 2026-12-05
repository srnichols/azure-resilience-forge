#Requires -Version 7.4

# The continuous-signal contract and what reads it, ContinuousSignals.psm1, and the continuous-signals stage module with its descriptor.
#
# What this file pins:
#   - the two shared schemas, continuous-signal.schema.json and drill-request.schema.json: the samples and the
#     single-defect variants (every variant is built at run time from a valid sample by one edit, so no negative rests in a file and no canary is stored), the rule that
#     a signal can only request a drill that a person approves, and a property test over every combination of origin, required, state and approver;
#   - (later Describes) ConvertTo-DrillRequest, Get-DrillRequestsDue, the reader of the latest signals, the adapter continuous-signals and its descriptor.
#
# Every document here is synthetic (tests/drill-lifecycle/fixtures/signals): ids, counts and times are invented and the folder note origin.json says so (a closed schema cannot carry _origin).
# One process runs every file of tests/unit (CI), so this file records the libraries that were loaded before it, imports its own plainly (never -Force) and removes only what it loaded.

BeforeDiscovery {
    $script:SignalRequired = @('schema', 'signalId', 'kind', 'severity', 'customerId', 'cellId', 'observedUtc', 'counts', 'evidenceRef')
    $script:RequestRequired = @('schema', 'requestId', 'origin', 'signalIds', 'customerId', 'cellId', 'requestedUtc', 'approval')
    $script:ApprovalRequired = @('required', 'state', 'approver', 'decidedUtc')
    $longId = 'a' * 81
    $longName = 'a' * 41
    # Each row is one defect on a valid sample: Doc says which sample, Step is a list of edits (set, setNull, setArray, remove, counts, rename) so that a rule that needs two members to change
    # together (a signal request that does not need approval also has the state not-required) is still one defect.
    $script:SignalDefect = @(
        @{ Case = 'an extra member'; Step = @(@{ Op = 'set'; At = 'note'; To = 'x' }) }
        @{ Case = 'the schema constant of another version'; Step = @(@{ Op = 'set'; At = 'schema'; To = 'forge.signal/2' }) }
        @{ Case = 'an unknown kind'; Step = @(@{ Op = 'set'; At = 'kind'; To = 'monitor' }) }
        @{ Case = 'a kind in another letter case'; Step = @(@{ Op = 'set'; At = 'kind'; To = 'Freshness' }) }
        @{ Case = 'an unknown severity'; Step = @(@{ Op = 'set'; At = 'severity'; To = 'urgent' }) }
        @{ Case = 'a severity in capital letters'; Step = @(@{ Op = 'set'; At = 'severity'; To = 'HIGH' }) }
        @{ Case = 'an observed time with an offset'; Step = @(@{ Op = 'set'; At = 'observedUtc'; To = '2026-10-25T03:00:00+00:00' }) }
        @{ Case = 'an observed time with a fraction of a second'; Step = @(@{ Op = 'set'; At = 'observedUtc'; To = '2026-10-25T03:00:00.5Z' }) }
        @{ Case = 'an observed time with a trailing line feed'; Step = @(@{ Op = 'set'; At = 'observedUtc'; To = "2026-10-25T03:00:00Z`n" }) }
        @{ Case = 'an observed time with a lower-case t and z'; Step = @(@{ Op = 'set'; At = 'observedUtc'; To = '2026-10-25t03:00:00z' }) }
        @{ Case = 'an observed time of month 13'; Step = @(@{ Op = 'set'; At = 'observedUtc'; To = '2026-13-25T03:00:00Z' }) }
        @{ Case = 'an observed time of hour 24'; Step = @(@{ Op = 'set'; At = 'observedUtc'; To = '2026-10-25T24:00:00Z' }) }
        @{ Case = 'a count that is a float'; Step = @(@{ Op = 'set'; At = 'counts.staleItems'; To = [double]2.5 }) }
        @{ Case = 'a negative count'; Step = @(@{ Op = 'set'; At = 'counts.staleItems'; To = [long]-1 }) }
        @{ Case = 'a count above 9007199254740991'; Step = @(@{ Op = 'set'; At = 'counts.staleItems'; To = [long]9007199254740992 }) }
        @{ Case = 'a count that is text'; Step = @(@{ Op = 'set'; At = 'counts.staleItems'; To = '2' }) }
        @{ Case = 'no count at all'; Step = @(@{ Op = 'counts'; To = 0 }) }
        @{ Case = 'seventeen counts'; Step = @(@{ Op = 'counts'; To = 17 }) }
        @{ Case = 'a count name with a dash'; Step = @(@{ Op = 'rename'; At = 'counts.staleItems'; To = 'stale-items' }) }
        @{ Case = 'a count name that starts with a capital letter'; Step = @(@{ Op = 'rename'; At = 'counts.staleItems'; To = 'StaleItems' }) }
        @{ Case = 'a count name of 41 characters'; Step = @(@{ Op = 'rename'; At = 'counts.staleItems'; To = $longName }) }
        @{ Case = 'an evidence pointer that is a URL'; Step = @(@{ Op = 'set'; At = 'evidenceRef'; To = 'https://example.invalid/x' }) }
        @{ Case = 'an evidence pointer with a query'; Step = @(@{ Op = 'set'; At = 'evidenceRef'; To = 'signals/x?y=1' }) }
        @{ Case = 'an evidence pointer with a parent segment'; Step = @(@{ Op = 'set'; At = 'evidenceRef'; To = 'signals/../x' }) }
        @{ Case = 'an evidence pointer of nine segments'; Step = @(@{ Op = 'set'; At = 'evidenceRef'; To = 'a/b/c/d/e/f/g/h/i' }) }
        @{ Case = 'an evidence pointer with a leading slash'; Step = @(@{ Op = 'set'; At = 'evidenceRef'; To = '/signals/x' }) }
        @{ Case = 'an empty evidence pointer'; Step = @(@{ Op = 'set'; At = 'evidenceRef'; To = '' }) }
        @{ Case = 'a signal id that starts with a dash'; Step = @(@{ Op = 'set'; At = 'signalId'; To = '-sig' }) }
        @{ Case = 'a signal id of 81 characters'; Step = @(@{ Op = 'set'; At = 'signalId'; To = $longId }) }
        @{ Case = 'a customer id with a space'; Step = @(@{ Op = 'set'; At = 'customerId'; To = 'cust example' }) }
        @{ Case = 'a cell id with a slash'; Step = @(@{ Op = 'set'; At = 'cellId'; To = 'cell/example' }) }
    )
    $script:RequestDefect = @(
        @{ Case = 'an extra member'; Step = @(@{ Op = 'set'; At = 'note'; To = 'x' }) }
        @{ Case = 'the schema constant of another version'; Step = @(@{ Op = 'set'; At = 'schema'; To = 'forge.drill-request/2' }) }
        @{ Case = 'an unknown origin'; Step = @(@{ Op = 'set'; At = 'origin'; To = 'robot' }) }
        @{ Case = 'an origin in another letter case'; Step = @(@{ Op = 'set'; At = 'origin'; To = 'Signal' }) }
        @{ Case = 'a requested time with an offset'; Step = @(@{ Op = 'set'; At = 'requestedUtc'; To = '2026-10-25T03:05:00+00:00' }) }
        @{ Case = 'a requested time with a trailing line feed'; Step = @(@{ Op = 'set'; At = 'requestedUtc'; To = "2026-10-25T03:05:00Z`n" }) }
        @{ Case = 'a signal request that needs no approval'; Step = @(@{ Op = 'set'; At = 'approval.required'; To = $false }, @{ Op = 'set'; At = 'approval.state'; To = 'not-required' }, @{ Op = 'setNull'; At = 'approval.approver' }, @{ Op = 'setNull'; At = 'approval.decidedUtc' }) }
        @{ Case = 'a signal request with no signal ids'; Step = @(@{ Op = 'setArray'; At = 'signalIds'; To = @() }) }
        @{ Case = 'an approved request without an approver'; Step = @(@{ Op = 'setNull'; At = 'approval.approver' }) }
        @{ Case = 'an approved request without a decision time'; Step = @(@{ Op = 'setNull'; At = 'approval.decidedUtc' }) }
        @{ Case = 'a rejected request without an approver'; Step = @(@{ Op = 'set'; At = 'approval.state'; To = 'rejected' }, @{ Op = 'setNull'; At = 'approval.approver' }) }
        @{ Case = 'a request awaiting approval that has an approver'; Step = @(@{ Op = 'set'; At = 'approval.state'; To = 'awaiting-approval' }, @{ Op = 'setNull'; At = 'approval.decidedUtc' }) }
        @{ Case = 'a request awaiting approval that has a decision time'; Step = @(@{ Op = 'set'; At = 'approval.state'; To = 'awaiting-approval' }, @{ Op = 'setNull'; At = 'approval.approver' }) }
        @{ Case = 'a state that is not one of the four'; Step = @(@{ Op = 'set'; At = 'approval.state'; To = 'pending' }) }
        @{ Case = 'a state in capital letters'; Step = @(@{ Op = 'set'; At = 'approval.state'; To = 'Approved' }) }
        @{ Case = 'duplicate signal ids'; Step = @(@{ Op = 'setArray'; At = 'signalIds'; To = @('sig-1', 'sig-1') }) }
        @{ Case = 'fifty-one signal ids'; Step = @(@{ Op = 'setArray'; At = 'signalIds'; To = @(1..51 | ForEach-Object { 'sig-' + $_ }) }) }
        @{ Case = 'a signal id that is a number'; Step = @(@{ Op = 'setArray'; At = 'signalIds'; To = @('sig 1') }) }
        @{ Case = 'an approver that is an e-mail address'; Step = @(@{ Op = 'set'; At = 'approval.approver'; To = ('some' + 'one' + [string][char]64 + 'example.invalid') }) }
        @{ Case = 'a required flag that is text'; Step = @(@{ Op = 'set'; At = 'approval.required'; To = 'true' }) }
        @{ Case = 'an extra member of the approval'; Step = @(@{ Op = 'set'; At = 'approval.note'; To = 'x' }) }
        @{ Case = 'a request id of 81 characters'; Step = @(@{ Op = 'set'; At = 'requestId'; To = $longId }) }
        @{ Case = 'a request id that starts with a dot'; Step = @(@{ Op = 'set'; At = 'requestId'; To = '.req' }) }
        @{ Case = 'a cell id with a space'; Step = @(@{ Op = 'set'; At = 'cellId'; To = 'cell example' }) }
    )
    $script:ApprovalCombination = foreach ($origin in @('schedule', 'manual', 'signal')) {
        foreach ($required in @($true, $false)) {
            foreach ($state in @('not-required', 'awaiting-approval', 'approved', 'rejected')) {
                foreach ($people in @('absent', 'present')) {
                    $decided = $state -in @('approved', 'rejected')
                    $expected = ($origin -cne 'signal' -or $required) -and (($required -eq $false) -eq ($state -ceq 'not-required')) -and ($decided -eq ($people -ceq 'present'))
                    @{ Origin = $origin; Required = $required; State = $state; People = $people; Expected = $expected }
                }
            }
        }
    }
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:SchemaDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema'
    $script:SignalSchemaPath = Join-Path $script:SchemaDir 'continuous-signal.schema.json'
    $script:RequestSchemaPath = Join-Path $script:SchemaDir 'drill-request.schema.json'
    $script:RequestSchemaText = [System.IO.File]::ReadAllText($script:RequestSchemaPath)
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' 'fixtures' 'signals'

    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name + '|' + $_.Path })
    . (Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' '_common.ps1')

    # One edit on the raw text of a JSON document, read and written as System.Text.Json nodes, so that a text that looks like a date stays a text.
    function Invoke-JsonEdit {
        param([Parameter(Mandatory)][string]$Text, [Parameter(Mandatory)][hashtable[]]$Step)
        $root = [System.Text.Json.Nodes.JsonNode]::Parse($Text)
        foreach ($edit in $Step) {
            $parts = @(([string]$edit['At']) -split '\.')
            $node = $root
            for ($index = 0; $index -lt $parts.Count - 1; $index++) { $node = $node[$parts[$index]] }
            $leaf = $parts[-1]
            switch ($edit['Op']) {
                'set' { $node[$leaf] = [System.Text.Json.Nodes.JsonValue]::Create($edit['To']) }
                'setNull' { $node[$leaf] = $null }
                'remove' { [void]$node.AsObject().Remove($leaf) }
                'setArray' {
                    $array = [System.Text.Json.Nodes.JsonArray]::new()
                    foreach ($item in @($edit['To'])) { $array.Add([System.Text.Json.Nodes.JsonValue]::Create([string]$item)) }
                    $node[$leaf] = $array
                }
                'counts' {
                    $map = [System.Text.Json.Nodes.JsonObject]::new()
                    for ($number = 0; $number -lt [int]$edit['To']; $number++) { $map.Add('item' + $number, [System.Text.Json.Nodes.JsonValue]::Create([long]1)) }
                    $root['counts'] = $map
                }
                'rename' {
                    $value = $node[$leaf].DeepClone()
                    [void]$node.AsObject().Remove($leaf)
                    $node[[string]$edit['To']] = $value
                }
                default { throw "unknown edit $($edit['Op'])" }
            }
        }
        $root.ToJsonString()
    }

    function Test-AgainstSchema {
        param([Parameter(Mandatory)][string]$Json, [Parameter(Mandatory)][string]$Schema)
        (Test-Json -Json $Json -Schema $Schema -ErrorAction SilentlyContinue) -eq $true
    }

    function Get-Refusal {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { $null = & $Script }
        catch {
            $reason = ''
            if ($null -ne $_.Exception.PSObject.Properties['Reason']) { $reason = [string]$_.Exception.Reason }
            return [pscustomobject]@{ Refused = $true; Id = $_.FullyQualifiedErrorId; Reason = $reason; Message = $_.Exception.Message; Exception = $_.Exception }
        }
        [pscustomobject]@{ Refused = $false; Id = ''; Reason = ''; Message = ''; Exception = $null }
    }

    Import-Module (Join-Path $script:LibDir 'DrillLifecycle.Common.psm1')
    Import-Module (Join-Path $script:LibDir 'DrillSchedule.psm1')
    $script:ContinuousSignalsPath = Join-Path $script:LibDir 'ContinuousSignals.psm1'
    $script:Utc = [System.DateTimeKind]::Utc
    $script:Now = [datetime]::new(2026, 10, 26, 4, 0, 0, $script:Utc)
    $script:ManualRequestText = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'valid-request-manual-not-required.json'))
    $script:SignalText = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'valid-signal.json'))

    function Get-InstantText {
        param([Parameter(Mandatory)][datetime]$Value)
        $Value.ToString('yyyy-MM-dd\THH:mm:ss\Z', [System.Globalization.CultureInfo]::InvariantCulture)
    }

    # The text of one request, built from the manual sample with the members that a test changes (a request of origin signal needs signal ids and approval).
    function New-RequestText {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param(
            [string]$Id = 'req-test-0001',
            [string]$Origin = 'manual',
            [string]$Customer = 'contoso-demo',
            [string]$Cell = 'weekly-validation',
            [string]$RequestedUtc = '2026-10-26T03:00:00Z',
            [string]$State = 'not-required',
            [bool]$Required = $false,
            [string]$DecidedUtc,
            [string[]]$SignalId = @()
        )
        $steps = @(
            @{ Op = 'set'; At = 'requestId'; To = $Id }
            @{ Op = 'set'; At = 'origin'; To = $Origin }
            @{ Op = 'set'; At = 'customerId'; To = $Customer }
            @{ Op = 'set'; At = 'cellId'; To = $Cell }
            @{ Op = 'set'; At = 'requestedUtc'; To = $RequestedUtc }
            @{ Op = 'setArray'; At = 'signalIds'; To = $SignalId }
            @{ Op = 'set'; At = 'approval.required'; To = $Required }
            @{ Op = 'set'; At = 'approval.state'; To = $State }
        )
        if ($PSBoundParameters.ContainsKey('DecidedUtc')) {
            $steps += @{ Op = 'set'; At = 'approval.approver'; To = 'approver-example' }
            $steps += @{ Op = 'set'; At = 'approval.decidedUtc'; To = $DecidedUtc }
        }
        Invoke-JsonEdit -Text $script:ManualRequestText -Step $steps
    }

    # A request that a person approved (origin signal, so the request needs approval) decided at DecidedUtc.
    function New-ApprovedText {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([string]$Id = 'req-test-0001', [string]$RequestedUtc = '2026-10-26T03:00:00Z', [string]$DecidedUtc = '2026-10-26T03:30:00Z', [string]$Customer = 'contoso-demo', [string]$Cell = 'weekly-validation')
        New-RequestText -Id $Id -Origin 'signal' -Customer $Customer -Cell $Cell -RequestedUtc $RequestedUtc -State 'approved' -Required $true -DecidedUtc $DecidedUtc -SignalId @('sig-example-1')
    }

    # The schedule entries that Get-DrillRequestsDue resolves a target in, read back as the dispatcher reads them (ConvertFrom-DrillScheduleExport of the text of FORGE_SCHEDULES).
    function New-ScheduleEntry {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([string]$Blackout = '')
        $weekly = '{"scheduleId":"weekly-validation","customerId":"contoso-demo","cellId":"weekly-validation","region":"westus","sourceCellRg":"rg-forge-demo-source","cron":"30 3 * * 1-5","ttlMinutes":120,"budgetUsd":250.5,"blackoutWindows":[' + $Blackout + ']}'
        $monthly = '{"scheduleId":"monthly-recovery","customerId":"fabrikam-demo","cellId":"monthly-recovery","region":"eastus","sourceCellRg":"rg-forge-demo-fabrikam","cron":"0 2 1 * *","ttlMinutes":480,"budgetUsd":null,"blackoutWindows":[]}'
        $export = ConvertFrom-DrillScheduleExport -Json ('{"schedules":[' + $weekly + ',' + $monthly + '],"skipped":[]}')
        $export.Schedule
    }

    function Invoke-Due {
        [CmdletBinding()]
        param([Parameter(Mandatory)][AllowNull()][AllowEmptyString()][string]$Request, [object[]]$Schedule, [datetime]$Now, [int]$StartWindowMinutes, [int]$ExtraStartWindows)
        $arguments = @{ Request = $Request; Schedule = $(if ($PSBoundParameters.ContainsKey('Schedule')) { $Schedule } else { New-ScheduleEntry }); NowUtc = $(if ($PSBoundParameters.ContainsKey('Now')) { $Now } else { $script:Now }) }
        if ($PSBoundParameters.ContainsKey('StartWindowMinutes')) { $arguments['StartWindowMinutes'] = $StartWindowMinutes }
        if ($PSBoundParameters.ContainsKey('ExtraStartWindows')) { $arguments['ExtraStartWindows'] = $ExtraStartWindows }
        Get-DrillRequestsDue @arguments
    }

    # The signal files of the reader and of the stage module: a folder under the TestDrive of the block that calls, and a signal document built from the valid sample with the members that a test changes.
    function Set-SignalFile {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][AllowEmptyString()][string]$Text)
        [System.IO.File]::WriteAllText((Join-Path $Folder $Name), $Text, [System.Text.UTF8Encoding]::new($false))
    }
    function New-SignalText {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([string]$Id = 'sig-1', [string]$Kind = 'freshness', [string]$Customer = 'cust-example', [string]$Cell = 'cell-example', [string]$Observed = '2026-10-25T03:00:00Z', [long]$Stale = 2)
        Invoke-JsonEdit -Text $script:SignalText -Step @(@{ Op = 'set'; At = 'signalId'; To = $Id }, @{ Op = 'set'; At = 'kind'; To = $Kind }, @{ Op = 'set'; At = 'customerId'; To = $Customer }, @{ Op = 'set'; At = 'cellId'; To = $Cell }, @{ Op = 'set'; At = 'observedUtc'; To = $Observed }, @{ Op = 'set'; At = 'counts.staleItems'; To = $Stale })
    }
    function New-SignalFolder {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param()
        $folder = Join-Path $TestDrive ('signals-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $folder)
        $folder
    }
}

AfterAll {
    $script:ModulesAfter = @(Get-Module -All | ForEach-Object { $_.Name + '|' + $_.Path })
    foreach ($entry in @($script:ModulesAfter | Where-Object { $_ -notin $script:ModulesBefore })) {
        Remove-Module -Name $entry.Split('|')[0] -Force -ErrorAction SilentlyContinue
    }
    foreach ($entry in $script:ModulesBefore) {
        $name = $entry.Split('|')[0]
        $path = $entry.Substring($name.Length + 1)
        if (-not (Get-Module -Name $name) -and $path.Length -gt 0) { Import-Module $path }
    }
}

Describe 'the signal and drill-request schemas' {
    BeforeAll {
        $script:SignalSchema = [System.IO.File]::ReadAllText($script:SignalSchemaPath)
        $script:RequestSchema = [System.IO.File]::ReadAllText($script:RequestSchemaPath)
        $script:SignalSample = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'valid-signal.json'))
        $script:ApprovedSample = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'valid-request-approved.json'))
        $script:AwaitingSample = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'valid-request-awaiting.json'))
        $script:ManualSample = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'valid-request-manual-not-required.json'))
    }

    Context 'the schema files' {
        It 'has both schema files at their paths, each a JSON object' {
            Test-Path -LiteralPath $script:SignalSchemaPath -PathType Leaf | Should -BeTrue
            Test-Path -LiteralPath $script:RequestSchemaPath -PathType Leaf | Should -BeTrue
            { [void][System.Text.Json.Nodes.JsonNode]::Parse($script:SignalSchema) } | Should -Not -Throw
            { [void][System.Text.Json.Nodes.JsonNode]::Parse($script:RequestSchema) } | Should -Not -Throw
        }
        It 'has the $id of the program form for a new schema: the raw.githubusercontent.com form with the repository path of the file' {
            $base = 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/scripts/dr-pipeline/schema/'
            ($script:SignalSchema | ConvertFrom-Json).'$id' | Should -BeExactly ($base + 'continuous-signal.schema.json')
            ($script:RequestSchema | ConvertFrom-Json).'$id' | Should -BeExactly ($base + 'drill-request.schema.json')
        }
        It 'ends every pattern with (?![\n])$, so that a final line feed fails, in both files' {
            $patterns = [System.Collections.Generic.List[string]]::new()
            foreach ($text in @($script:SignalSchema, $script:RequestSchema)) {
                foreach ($match in [regex]::Matches($text, '"pattern":\s*"(?<p>(?:[^"\\]|\\.)*)"')) {
                    $unescaped = ('"' + $match.Groups['p'].Value + '"') | ConvertFrom-Json
                    $patterns.Add([string]$unescaped)
                }
            }
            $patterns.Count | Should -BeGreaterOrEqual 6
            foreach ($pattern in $patterns) { $pattern.EndsWith('(?![\n])$', [System.StringComparison]::Ordinal) | Should -BeTrue -Because "the pattern $pattern does not end with the guard" }
        }
        It 'refuses the empty object in both files: Test-Json answers true for every document when it cannot parse its schema, so each schema has to show that it can refuse' {
            Test-AgainstSchema -Json '{}' -Schema $script:SignalSchema | Should -BeFalse
            Test-AgainstSchema -Json '{}' -Schema $script:RequestSchema | Should -BeFalse
            Test-AgainstSchema -Json '{}' -Schema '{ "type": "object", "required": ["x"] }' | Should -BeFalse
        }
    }

    Context 'the constants and the closed shape' {
        It 'has the schema constants forge.signal/1 and forge.drill-request/1' {
            ($script:SignalSchema | ConvertFrom-Json).properties.schema.const | Should -BeExactly 'forge.signal/1'
            ($script:RequestSchema | ConvertFrom-Json).properties.schema.const | Should -BeExactly 'forge.drill-request/1'
        }
        It 'has exactly the four kinds freshness, drift, compliance and risk, in that order' {
            @(($script:SignalSchema | ConvertFrom-Json).properties.kind.enum) | Should -Be @('freshness', 'drift', 'compliance', 'risk')
        }
        It 'accepts each of the four kinds and refuses a fifth' -ForEach @(
            @{ Kind = 'freshness'; Valid = $true }
            @{ Kind = 'drift'; Valid = $true }
            @{ Kind = 'compliance'; Valid = $true }
            @{ Kind = 'risk'; Valid = $true }
            @{ Kind = 'ewma'; Valid = $false }
        ) {
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:SignalSample -Step @(@{ Op = 'set'; At = 'kind'; To = $Kind })) -Schema $script:SignalSchema | Should -Be $Valid
        }
        It 'has additionalProperties false at every object level that has a fixed shape (the root of each file and the approval), and a bounded map for the counts' {
            $signal = $script:SignalSchema | ConvertFrom-Json
            $request = $script:RequestSchema | ConvertFrom-Json
            $signal.additionalProperties | Should -BeFalse
            $request.additionalProperties | Should -BeFalse
            $request.properties.approval.additionalProperties | Should -BeFalse
            $signal.properties.counts.additionalProperties.type | Should -BeExactly 'integer'
            $signal.properties.counts.maxProperties | Should -Be 16
            $signal.properties.counts.minProperties | Should -Be 1
        }
        It 'lists every member as required: nine for a signal, eight for a request and four for the approval' -ForEach @(@{ SignalList = $script:SignalRequired; RequestList = $script:RequestRequired; ApprovalList = $script:ApprovalRequired }) {
            @(($script:SignalSchema | ConvertFrom-Json).required) | Should -Be $SignalList
            @(($script:RequestSchema | ConvertFrom-Json).required) | Should -Be $RequestList
            @(($script:RequestSchema | ConvertFrom-Json).properties.approval.required) | Should -Be $ApprovalList
        }
    }

    Context 'the valid samples' {
        It 'accepts the signal sample' {
            Test-AgainstSchema -Json $script:SignalSample -Schema $script:SignalSchema | Should -BeTrue
        }
        It 'accepts the approved request sample' {
            Test-AgainstSchema -Json $script:ApprovedSample -Schema $script:RequestSchema | Should -BeTrue
        }
        It 'accepts the same request awaiting approval, with the approver and the decision time null' {
            Test-AgainstSchema -Json $script:AwaitingSample -Schema $script:RequestSchema | Should -BeTrue
        }
        It 'accepts a manual request that needs no approval (required false, state not-required)' {
            Test-AgainstSchema -Json $script:ManualSample -Schema $script:RequestSchema | Should -BeTrue
        }
        It 'accepts a signal with a null evidence pointer and one with sixteen counts, and a request whose signal ids are fifty' {
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:SignalSample -Step @(@{ Op = 'setNull'; At = 'evidenceRef' })) -Schema $script:SignalSchema | Should -BeTrue
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:SignalSample -Step @(@{ Op = 'counts'; To = 16 })) -Schema $script:SignalSchema | Should -BeTrue
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:ApprovedSample -Step @(@{ Op = 'setArray'; At = 'signalIds'; To = @(1..50 | ForEach-Object { 'sig-' + $_ }) })) -Schema $script:RequestSchema | Should -BeTrue
        }
        It 'accepts a signal count of 0 and one of 9007199254740991, and an evidence pointer of eight segments' {
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:SignalSample -Step @(@{ Op = 'set'; At = 'counts.staleItems'; To = [long]0 })) -Schema $script:SignalSchema | Should -BeTrue
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:SignalSample -Step @(@{ Op = 'set'; At = 'counts.staleItems'; To = [long]9007199254740991 })) -Schema $script:SignalSchema | Should -BeTrue
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:SignalSample -Step @(@{ Op = 'set'; At = 'evidenceRef'; To = 'a/b/c/d/e/f/g/h' })) -Schema $script:SignalSchema | Should -BeTrue
        }
    }

    Context 'the single-defect variants, each built from a valid sample at run time' {
        It 'refuses a signal with <Case>' -ForEach $script:SignalDefect {
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:SignalSample -Step $Step) -Schema $script:SignalSchema | Should -BeFalse
        }
        It 'refuses a request with <Case>' -ForEach $script:RequestDefect {
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:ApprovedSample -Step $Step) -Schema $script:RequestSchema | Should -BeFalse
        }
        It 'refuses a signal without its member <Name>' -ForEach @($script:SignalRequired | ForEach-Object { @{ Name = $_ } }) {
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:SignalSample -Step @(@{ Op = 'remove'; At = $Name })) -Schema $script:SignalSchema | Should -BeFalse
        }
        It 'refuses a request without its member <Name>' -ForEach @($script:RequestRequired | ForEach-Object { @{ Name = $_ } }) {
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:ApprovedSample -Step @(@{ Op = 'remove'; At = $Name })) -Schema $script:RequestSchema | Should -BeFalse
        }
        It 'refuses an approval without its member <Name>' -ForEach @($script:ApprovalRequired | ForEach-Object { @{ Name = $_ } }) {
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:ApprovedSample -Step @(@{ Op = 'remove'; At = "approval.$Name" })) -Schema $script:RequestSchema | Should -BeFalse
        }
        It 'refuses a secret-like canary that is built at run time from pieces, as an extra member of a signal and of a request (ids, counts and times only: a closed schema carries no token)' {
            $canary = 'eyJ' + 'hbGciOiJIUzI1NiJ9' + '.' + 'eyJzdWIiOiJ4In0' + '.' + 'c2lnbmF0dXJl'
            $bearer = 'Bearer ' + ('a1B2c3D4' * 4)
            foreach ($value in @($canary, $bearer)) {
                Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:SignalSample -Step @(@{ Op = 'set'; At = 'token'; To = $value })) -Schema $script:SignalSchema | Should -BeFalse
                Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:ApprovedSample -Step @(@{ Op = 'set'; At = 'token'; To = $value })) -Schema $script:RequestSchema | Should -BeFalse
                Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:ApprovedSample -Step @(@{ Op = 'set'; At = 'approval.token'; To = $value })) -Schema $script:RequestSchema | Should -BeFalse
            }
        }
        It 'refuses a signal with a text where a count belongs, so that free text cannot ride in the counts' {
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:SignalSample -Step @(@{ Op = 'set'; At = 'counts.staleItems'; To = 'free text' })) -Schema $script:SignalSchema | Should -BeFalse
        }
        It 'refuses a request document where a signal belongs and a signal document where a request belongs: each file judges its own documents only' {
            Test-AgainstSchema -Json $script:SignalSample -Schema $script:RequestSchema | Should -BeFalse
            Test-AgainstSchema -Json $script:ApprovedSample -Schema $script:SignalSchema | Should -BeFalse
        }
    }

    Context 'a signal can only request a drill that a person approves (origin signal requires approval.required true)' {
        It 'refuses a signal-origin request that does not need approval and accepts the same document as a manual request' {
            $notRequired = @(@{ Op = 'set'; At = 'approval.required'; To = $false }, @{ Op = 'set'; At = 'approval.state'; To = 'not-required' }, @{ Op = 'setNull'; At = 'approval.approver' }, @{ Op = 'setNull'; At = 'approval.decidedUtc' })
            $asSignal = Invoke-JsonEdit -Text $script:ApprovedSample -Step $notRequired
            Test-AgainstSchema -Json $asSignal -Schema $script:RequestSchema | Should -BeFalse
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $asSignal -Step @(@{ Op = 'set'; At = 'origin'; To = 'manual' })) -Schema $script:RequestSchema | Should -BeTrue
        }
        It 'agrees with the rules for origin <Origin>, required <Required>, state <State> and approver and decision <People>: valid <Expected>' -ForEach $script:ApprovalCombination {
            $steps = @(
                @{ Op = 'set'; At = 'origin'; To = $Origin }
                @{ Op = 'setArray'; At = 'signalIds'; To = @(if ($Origin -ceq 'signal') { 'sig-1' }) }
                @{ Op = 'set'; At = 'approval.required'; To = [bool]$Required }
                @{ Op = 'set'; At = 'approval.state'; To = $State }
            )
            if ($People -ceq 'present') {
                $steps += @{ Op = 'set'; At = 'approval.approver'; To = 'approver-example' }
                $steps += @{ Op = 'set'; At = 'approval.decidedUtc'; To = '2026-10-25T04:00:00Z' }
            }
            else {
                $steps += @{ Op = 'setNull'; At = 'approval.approver' }
                $steps += @{ Op = 'setNull'; At = 'approval.decidedUtc' }
            }
            Test-AgainstSchema -Json (Invoke-JsonEdit -Text $script:ApprovedSample -Step $steps) -Schema $script:RequestSchema | Should -Be $Expected
        }
    }

    Context 'the folder note of the fixtures' {
        It 'says in origin.json that the folder is synthetic, lists every file of the folder and no more, and no file of the folder carries an _origin member (a closed schema cannot)' {
            $note = [System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'origin.json')) | ConvertFrom-Json
            $note._origin | Should -Match '^synthetic:'
            $files = @(Get-ChildItem -LiteralPath $script:FixtureDir -File | Where-Object { $_.Name -cne 'origin.json' } | ForEach-Object { $_.Name } | Sort-Object)
            @($note.files | Sort-Object) | Should -Be $files
            foreach ($name in $files) { @(([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $name)) | ConvertFrom-Json).PSObject.Properties.Name) | Should -Not -Contain '_origin' }
        }
        It 'holds no leak class in any file: no GUID, host, URL or address beyond the all-zero GUID that stands alone' {
            foreach ($file in @(Get-ChildItem -LiteralPath $script:FixtureDir -File)) { @(Get-EventFixtureLeak -Path $file.FullName).Count | Should -Be 0 -Because $file.Name }
        }
    }
}

Describe 'ConvertTo-DrillRequest: signals in, one request that waits for a person out' {
    BeforeAll {
        Import-Module $script:ContinuousSignalsPath
        function New-SignalObject {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            [CmdletBinding()]
            param([string]$Id = 'sig-example-1', [string]$Customer = 'cust-example', [string]$Cell = 'cell-example', [string]$Kind = 'freshness')
            ConvertFrom-Json -InputObject (Invoke-JsonEdit -Text $script:SignalText -Step @(@{ Op = 'set'; At = 'signalId'; To = $Id }, @{ Op = 'set'; At = 'customerId'; To = $Customer }, @{ Op = 'set'; At = 'cellId'; To = $Cell }, @{ Op = 'set'; At = 'kind'; To = $Kind }))
        }
    }

    Context 'the request that comes out' {
        It 'is a request of origin signal that needs approval and has none yet (required true, awaiting-approval, no approver and no decision), and it validates against the committed schema' {
            $request = ConvertTo-DrillRequest -Signal @(New-SignalObject) -RequestedUtc '2026-10-25T03:05:00Z'
            $request.schema | Should -BeExactly 'forge.drill-request/1'
            $request.origin | Should -BeExactly 'signal'
            ($request.approval.required, $request.approval.state) -join ',' | Should -BeExactly 'True,awaiting-approval'
            $request.approval.approver | Should -BeNullOrEmpty
            $request.approval.decidedUtc | Should -BeNullOrEmpty
            $request.approval.required | Should -BeOfType ([bool])
            ($request.customerId, $request.cellId, $request.requestedUtc) -join ',' | Should -BeExactly 'cust-example,cell-example,2026-10-25T03:05:00Z'
            @($request.signalIds) | Should -Be @('sig-example-1')
            Test-AgainstSchema -Json (ConvertTo-Json -InputObject $request -Depth 5 -Compress) -Schema $script:RequestSchemaText | Should -BeTrue
        }
        It 'has the members of the schema in the order of the schema, and the approval members in theirs' {
            $request = ConvertTo-DrillRequest -Signal @(New-SignalObject) -RequestedUtc '2026-10-25T03:05:00Z'
            @($request.PSObject.Properties.Name) | Should -Be @('schema', 'requestId', 'origin', 'signalIds', 'customerId', 'cellId', 'requestedUtc', 'approval')
            @($request.approval.PSObject.Properties.Name) | Should -Be @('required', 'state', 'approver', 'decidedUtc')
        }
        It 'gives a request id of req- and 16 lower-case hex digits: the first 16 of the SHA-256 of the sorted signal ids joined by commas, a bar, the customer id, a bar and the cell id (two vectors)' {
            (ConvertTo-DrillRequest -Signal @(New-SignalObject -Id 'sig-20261025-0001') -RequestedUtc '2026-10-25T03:05:00Z').requestId | Should -BeExactly 'req-5919a608a98faf24'
            $two = ConvertTo-DrillRequest -Signal @((New-SignalObject -Id 'sig-b' -Customer 'cust-a' -Cell 'cell-a' -Kind 'drift'), (New-SignalObject -Id 'sig-a' -Customer 'cust-a' -Cell 'cell-a' -Kind 'risk')) -RequestedUtc '2026-10-25T03:05:00Z'
            $two.requestId | Should -BeExactly 'req-808c2f5a812990e8'
            $two.requestId | Should -Match '^req-[0-9a-f]{16}$'
            @($two.signalIds) | Should -Be @('sig-a', 'sig-b')
        }
        It 'gives one request for one set of signals, whatever the order and the time of the call: the same id on every call, and another id for another set, customer or cell' {
            $a = New-SignalObject -Id 'sig-a'
            $b = New-SignalObject -Id 'sig-b' -Kind 'drift'
            $first = ConvertTo-DrillRequest -Signal @($a, $b) -RequestedUtc '2026-10-25T03:05:00Z'
            (ConvertTo-DrillRequest -Signal @($b, $a) -RequestedUtc '2026-10-25T03:05:00Z').requestId | Should -BeExactly $first.requestId
            (ConvertTo-DrillRequest -Signal @($a, $b) -RequestedUtc '2030-01-01T00:00:00Z').requestId | Should -BeExactly $first.requestId
            (ConvertTo-DrillRequest -Signal @($a) -RequestedUtc '2026-10-25T03:05:00Z').requestId | Should -Not -BeExactly $first.requestId
            (ConvertTo-DrillRequest -Signal @((New-SignalObject -Id 'sig-a' -Customer 'cust-other'), (New-SignalObject -Id 'sig-b' -Customer 'cust-other')) -RequestedUtc '2026-10-25T03:05:00Z').requestId | Should -Not -BeExactly $first.requestId
            (ConvertTo-DrillRequest -Signal @((New-SignalObject -Id 'sig-a' -Cell 'cell-other'), (New-SignalObject -Id 'sig-b' -Cell 'cell-other')) -RequestedUtc '2026-10-25T03:05:00Z').requestId | Should -Not -BeExactly $first.requestId
        }
        It 'sorts the signal ids ordinally (a capital letter before a small one) and accepts the largest set, 50 signals, as a valid request' {
            $mixed = ConvertTo-DrillRequest -Signal @((New-SignalObject -Id 'sig-b'), (New-SignalObject -Id 'sig-B')) -RequestedUtc '2026-10-25T03:05:00Z'
            @($mixed.signalIds) | Should -Be @('sig-B', 'sig-b')
            $fifty = ConvertTo-DrillRequest -Signal @(1..50 | ForEach-Object { New-SignalObject -Id ('sig-' + $_) }) -RequestedUtc '2026-10-25T03:05:00Z'
            @($fifty.signalIds).Count | Should -Be 50
            Test-AgainstSchema -Json (ConvertTo-Json -InputObject $fifty -Depth 5 -Compress) -Schema $script:RequestSchemaText | Should -BeTrue
        }
        It 'does not change the signals that it is given' {
            $signal = New-SignalObject
            $before = ConvertTo-Json -InputObject $signal -Depth 5 -Compress
            [void](ConvertTo-DrillRequest -Signal @($signal) -RequestedUtc '2026-10-25T03:05:00Z')
            ConvertTo-Json -InputObject $signal -Depth 5 -Compress | Should -BeExactly $before
        }
    }

    Context 'the time of the request' {
        It 'takes the time as the strict text or as a DateTime of kind Utc with whole seconds, and writes the strict text' {
            (ConvertTo-DrillRequest -Signal @(New-SignalObject) -RequestedUtc '2026-10-25T03:05:00Z').requestedUtc | Should -BeExactly '2026-10-25T03:05:00Z'
            (ConvertTo-DrillRequest -Signal @(New-SignalObject) -RequestedUtc ([datetime]::new(2026, 10, 25, 3, 5, 0, [System.DateTimeKind]::Utc))).requestedUtc | Should -BeExactly '2026-10-25T03:05:00Z'
        }
        It 'refuses a time that is <Case>, with the reason requested-utc and without repeating it' -ForEach @(
            @{ Case = 'a DateTime of kind Local'; Value = ([datetime]::new(2026, 10, 25, 3, 5, 0, [System.DateTimeKind]::Local)) }
            @{ Case = 'a DateTime of kind Unspecified'; Value = ([datetime]::new(2026, 10, 25, 3, 5, 0, [System.DateTimeKind]::Unspecified)) }
            @{ Case = 'a DateTime with a fraction of a second'; Value = ([datetime]::new(2026, 10, 25, 3, 5, 0, 500, [System.DateTimeKind]::Utc)) }
            @{ Case = 'text with an offset'; Value = '2026-10-25T03:05:00+00:00' }
            @{ Case = 'text with a fraction'; Value = '2026-10-25T03:05:00.5Z' }
            @{ Case = 'text that is not an instant'; Value = 'canary-yesterday' }
            @{ Case = 'a date that does not exist'; Value = '2026-02-30T03:05:00Z' }
            @{ Case = 'text with a trailing line feed'; Value = "2026-10-25T03:05:00Z`n" }
            @{ Case = 'a number'; Value = 5 }
        ) {
            $refusal = Get-Refusal { ConvertTo-DrillRequest -Signal @(New-SignalObject) -RequestedUtc $Value }
            $refusal.Refused | Should -BeTrue
            $refusal.Reason | Should -BeExactly 'requested-utc'
            $refusal.Message | Should -Not -Match 'canary'
        }
        It 'needs the time: the function reads no clock, so a call without one does not bind' {
            (Get-Command ConvertTo-DrillRequest).Parameters['RequestedUtc'].Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] }).Mandatory | Should -BeTrue
        }
    }

    Context 'what it refuses' {
        It 'refuses signals of two different customer and cell pairs with the reason mixed-target, and never repeats an id' {
            $refusal = Get-Refusal { ConvertTo-DrillRequest -Signal @((New-SignalObject -Id 'sig-a' -Customer 'cust-canary-one'), (New-SignalObject -Id 'sig-b' -Customer 'cust-canary-two')) -RequestedUtc '2026-10-25T03:05:00Z' }
            $refusal.Reason | Should -BeExactly 'mixed-target'
            $refusal.Message | Should -Not -Match 'canary'
            (Get-Refusal { ConvertTo-DrillRequest -Signal @((New-SignalObject -Id 'sig-a' -Cell 'cell-one'), (New-SignalObject -Id 'sig-b' -Cell 'cell-two')) -RequestedUtc '2026-10-25T03:05:00Z' }).Reason | Should -BeExactly 'mixed-target'
        }
        It 'refuses the same signal twice with the reason duplicate-signal (the schema wants unique ids)' {
            (Get-Refusal { ConvertTo-DrillRequest -Signal @((New-SignalObject -Id 'sig-a'), (New-SignalObject -Id 'sig-a' -Kind 'drift')) -RequestedUtc '2026-10-25T03:05:00Z' }).Reason | Should -BeExactly 'duplicate-signal'
        }
        It 'refuses 51 signals with the reason too-many-signals, and no signal at all' {
            (Get-Refusal { ConvertTo-DrillRequest -Signal @(1..51 | ForEach-Object { New-SignalObject -Id ('sig-' + $_) }) -RequestedUtc '2026-10-25T03:05:00Z' }).Reason | Should -BeExactly 'too-many-signals'
            (Get-Refusal { ConvertTo-DrillRequest -Signal @() -RequestedUtc '2026-10-25T03:05:00Z' }).Refused | Should -BeTrue
        }
        It 'refuses a signal that does not pass the signal schema (<Case>) with the reason signal-invalid' -ForEach @(
            @{ Case = 'an extra member'; Step = @(@{ Op = 'set'; At = 'note'; To = 'x' }) }
            @{ Case = 'an unknown kind'; Step = @(@{ Op = 'set'; At = 'kind'; To = 'monitor' }) }
            @{ Case = 'a count that is negative'; Step = @(@{ Op = 'set'; At = 'counts.staleItems'; To = [long]-1 }) }
            @{ Case = 'an observed time with an offset'; Step = @(@{ Op = 'set'; At = 'observedUtc'; To = '2026-10-25T03:00:00+00:00' }) }
        ) {
            $signal = ConvertFrom-Json -InputObject (Invoke-JsonEdit -Text $script:SignalText -Step $Step)
            (Get-Refusal { ConvertTo-DrillRequest -Signal @($signal) -RequestedUtc '2026-10-25T03:05:00Z' }).Reason | Should -BeExactly 'signal-invalid'
        }
        It 'refuses a secret-like canary in a signal, built at run time, and does not repeat it in the message' {
            $canary = 'eyJ' + 'hbGciOiJIUzI1NiJ9' + '.' + 'eyJzdWIiOiJ4In0' + '.' + 'c2lnbmF0dXJl'
            $signal = ConvertFrom-Json -InputObject (Invoke-JsonEdit -Text $script:SignalText -Step @(@{ Op = 'set'; At = 'token'; To = $canary }))
            $refusal = Get-Refusal { ConvertTo-DrillRequest -Signal @($signal) -RequestedUtc '2026-10-25T03:05:00Z' }
            $refusal.Reason | Should -BeExactly 'signal-invalid'
            $refusal.Message.Contains($canary) | Should -BeFalse
        }
        It 'reads a signal as it comes from ConvertFrom-Json: an observed time that arrives as a DateTime of kind Utc is written back as the strict text, and one of kind Local is refused' {
            $fromJson = ConvertFrom-Json -InputObject $script:SignalText
            $fromJson.observedUtc | Should -BeOfType ([datetime])
            { [void](ConvertTo-DrillRequest -Signal @($fromJson) -RequestedUtc '2026-10-25T03:05:00Z') } | Should -Not -Throw
            $local = ConvertFrom-Json -InputObject $script:SignalText
            $local.observedUtc = [datetime]::new(2026, 10, 25, 3, 0, 0, [System.DateTimeKind]::Utc).ToLocalTime()
            (Get-Refusal { ConvertTo-DrillRequest -Signal @($local) -RequestedUtc '2026-10-25T03:05:00Z' }).Reason | Should -BeExactly 'signal-invalid'
        }
    }
}

Describe 'Get-DrillRequestsDue: the request text of the dispatcher, element by element, as the waiting windows and the skips' {
    BeforeAll {
        Import-Module $script:ContinuousSignalsPath
    }

    Context 'the window of a request' {
        It 'turns an approved request into the window of its target: the request id plays the schedule id, the window starts at the decision time, and the run id is the one of Get-DrillRunId' {
            $result = Invoke-Due -Request (New-ApprovedText -Id 'req-test-0001' -RequestedUtc '2026-10-26T02:00:00Z' -DecidedUtc '2026-10-26T03:30:00Z')
            $result.Window.Count | Should -Be 1
            $result.Skipped.Count | Should -Be 0
            $window = $result.Window[0]
            @($window.PSObject.Properties.Name) | Should -Be @('scheduleId', 'customerId', 'cellId', 'windowStartUtc', 'runId', 'ttlMinutes', 'budgetUsd', 'region', 'sourceCellRg', 'origin', 'requestId', 'approval', 'targetScheduleId')
            ($window.scheduleId, $window.customerId, $window.cellId, $window.windowStartUtc) -join ',' | Should -BeExactly 'req-test-0001,contoso-demo,weekly-validation,2026-10-26T03:30:00Z'
            $window.runId | Should -BeExactly (Get-DrillRunId -ScheduleId 'req-test-0001' -WindowStartUtc '2026-10-26T03:30:00Z')
            ($window.ttlMinutes, $window.budgetUsd, $window.region, $window.sourceCellRg, $window.origin) -join ',' | Should -BeExactly '120,250.5,westus,rg-forge-demo-source,signal'
            ($window.requestId, $window.targetScheduleId) -join ',' | Should -BeExactly 'req-test-0001,weekly-validation'
            ($window.approval.required, $window.approval.state, $window.approval.approver, $window.approval.decidedUtc) -join ',' | Should -BeExactly 'True,approved,approver-example,2026-10-26T03:30:00Z'
            $window.ttlMinutes | Should -BeOfType ([int])
        }
        It 'starts the window at the time of the request when there is no decision, and takes the target of the customer and cell that the request names, from the right entry' {
            $result = Invoke-Due -Request (New-RequestText -Id 'req-test-0002' -Customer 'fabrikam-demo' -Cell 'monthly-recovery' -RequestedUtc '2026-10-26T03:10:00Z')
            $window = $result.Window[0]
            ($window.windowStartUtc, $window.origin, $window.region, $window.sourceCellRg, $window.ttlMinutes, $window.targetScheduleId) -join ',' | Should -BeExactly '2026-10-26T03:10:00Z,manual,eastus,rg-forge-demo-fabrikam,480,monthly-recovery'
            $window.budgetUsd | Should -BeNullOrEmpty
            $window.runId | Should -BeExactly (Get-DrillRunId -ScheduleId 'req-test-0002' -WindowStartUtc '2026-10-26T03:10:00Z')
            ($window.approval.required, $window.approval.state) -join ',' | Should -BeExactly 'False,not-required'
        }
        It 'lists the windows in the order of the requests, and a window can be given to Invoke-DrillTrigger (the members that Assert-DrillWindow needs are there)' {
            $text = '[' + (New-RequestText -Id 'req-test-0003' -RequestedUtc '2026-10-26T03:20:00Z') + ',' + (New-RequestText -Id 'req-test-0002' -RequestedUtc '2026-10-26T03:10:00Z') + ']'
            $result = Invoke-Due -Request $text
            @($result.Window | ForEach-Object { $_.requestId }) | Should -Be @('req-test-0003', 'req-test-0002')
            foreach ($window in $result.Window) { foreach ($name in @('scheduleId', 'customerId', 'windowStartUtc', 'runId', 'region', 'sourceCellRg')) { $window.$name | Should -BeOfType ([string]) } }
        }
        It 'accepts one object as well as a list, an empty list and an empty or blank text (no request, no window, no skip)' {
            (Invoke-Due -Request (New-RequestText)).Window.Count | Should -Be 1
            foreach ($text in @('[]', '', '   ', "`n")) {
                $result = Invoke-Due -Request $text
                ($result.Window.Count, $result.Skipped.Count) -join ',' | Should -BeExactly '0,0'
            }
        }
        It 'returns lists that are never null, so that a caller can count them under strict mode' {
            $result = Invoke-Due -Request '[]'
            $result.Window.GetType().IsArray | Should -BeTrue
            $result.Skipped.GetType().IsArray | Should -BeTrue
        }
    }

    Context 'approval: a request that needs approval and has not got it never becomes a window, and the dispatcher writes nothing for it' {
        It 'gives a window only for an approved request and one that needs no approval, and an invalid-drill-request skip for a combination that the schema refuses: origin <Origin>, required <Required>, state <State>, approver and decision <People>' -ForEach $script:ApprovalCombination {
            $arguments = @{ Id = 'req-test-0001'; Origin = $Origin; State = $State; Required = [bool]$Required; SignalId = @(if ($Origin -ceq 'signal') { 'sig-1' }) }
            if ($People -ceq 'present') { $arguments['DecidedUtc'] = '2026-10-26T03:30:00Z' }
            $result = Invoke-Due -Request (New-RequestText @arguments)
            if (-not $Expected) {
                ($result.Window.Count, $result.Skipped.Count, $result.Skipped[0].reason) -join ',' | Should -BeExactly '0,1,invalid-drill-request'
            }
            elseif ($State -in @('approved', 'not-required')) {
                ($result.Window.Count, $result.Skipped.Count) -join ',' | Should -BeExactly '1,0'
            }
            else {
                ($result.Window.Count, $result.Skipped.Count) -join ',' | Should -BeExactly '0,0'
            }
        }
        It 'writes nothing for a request that awaits approval even when it has no target, and nothing for a rejected one' {
            $result = Invoke-Due -Request ('[' + (New-RequestText -Id 'req-test-0004' -Origin 'signal' -Customer 'nobody' -Cell 'nowhere' -State 'awaiting-approval' -Required $true -SignalId @('sig-1')) + ',' + (New-RequestText -Id 'req-test-0005' -Origin 'signal' -State 'rejected' -Required $true -DecidedUtc '2026-10-26T03:30:00Z' -SignalId @('sig-1')) + ']')
            ($result.Window.Count, $result.Skipped.Count) -join ',' | Should -BeExactly '0,0'
        }
    }

    Context 'the age of a request window: not due before its start, listed for two start windows, dropped after them' {
        It 'does not list a window that has not started: a start one second ahead of the tick is not due (no window, no event), a start at the tick is' {
            $ahead = Invoke-Due -Request (New-RequestText -RequestedUtc '2026-10-26T04:00:01Z')
            ($ahead.Window.Count, $ahead.Skipped.Count) -join ',' | Should -BeExactly '0,0'
            (Invoke-Due -Request (New-RequestText -RequestedUtc '2026-10-26T04:00:00Z')).Window.Count | Should -Be 1
        }
        It 'lists a window that began <Why> ago: <Listed>' -ForEach @(
            @{ Seconds = 7200; Listed = $true; Why = 'exactly 120 minutes' }
            @{ Seconds = 7201; Listed = $true; Why = '120 minutes and 1 second (the queue says window-expired for it)' }
            @{ Seconds = 14400; Listed = $true; Why = 'exactly 240 minutes (one more start window)' }
            @{ Seconds = 14401; Listed = $false; Why = '240 minutes and 1 second (dropped without a word)' }
            @{ Seconds = 86400; Listed = $false; Why = 'a day' }
        ) {
            $start = Get-InstantText -Value $script:Now.AddSeconds(-$Seconds)
            $result = Invoke-Due -Request (New-RequestText -RequestedUtc $start)
            $result.Window.Count | Should -Be $(if ($Listed) { 1 } else { 0 })
            $result.Skipped.Count | Should -Be 0
        }
        It 'counts the extra window in start windows of the job and not in a fixed 120 minutes: with a start window of 30 minutes a window 60:00 old is listed and 60:01 old is dropped' {
            (Invoke-Due -Request (New-RequestText -RequestedUtc (Get-InstantText -Value $script:Now.AddSeconds(-3600))) -StartWindowMinutes 30).Window.Count | Should -Be 1
            (Invoke-Due -Request (New-RequestText -RequestedUtc (Get-InstantText -Value $script:Now.AddSeconds(-3601))) -StartWindowMinutes 30).Window.Count | Should -Be 0
        }
        It 'lists a window that began <Seconds> seconds ago with -ExtraStartWindows <Extra>: <Listed> (the dispatcher without a queue passes 0: nothing there says window-expired, so a window past its start window is dropped)' -ForEach @(
            @{ Seconds = 7200; Extra = 0; Listed = $true }
            @{ Seconds = 7201; Extra = 0; Listed = $false }
            @{ Seconds = 7201; Extra = 1; Listed = $true }
            @{ Seconds = 14400; Extra = 1; Listed = $true }
            @{ Seconds = 14401; Extra = 1; Listed = $false }
        ) {
            $start = Get-InstantText -Value $script:Now.AddSeconds(-$Seconds)
            (Invoke-Due -Request (New-RequestText -RequestedUtc $start) -ExtraStartWindows $Extra).Window.Count | Should -Be $(if ($Listed) { 1 } else { 0 })
        }
        It 'refuses -ExtraStartWindows outside 0 to 1, and gives it the value 1 when it is not given' {
            (Get-Refusal { Invoke-Due -Request '[]' -ExtraStartWindows 2 }).Refused | Should -BeTrue
            (Get-Refusal { Invoke-Due -Request '[]' -ExtraStartWindows -1 }).Refused | Should -BeTrue
            $start = Get-InstantText -Value $script:Now.AddSeconds(-14400)
            (Invoke-Due -Request (New-RequestText -RequestedUtc $start)).Window.Count | Should -Be 1
        }
        It 'judges the age from the decision time and not from the request time' {
            (Invoke-Due -Request (New-ApprovedText -RequestedUtc '2026-10-20T00:00:00Z' -DecidedUtc '2026-10-26T03:30:00Z')).Window.Count | Should -Be 1
            (Invoke-Due -Request (New-ApprovedText -RequestedUtc '2026-10-26T03:50:00Z' -DecidedUtc '2026-10-26T03:55:00Z')).Window.Count | Should -Be 1
            (Invoke-Due -Request (New-ApprovedText -RequestedUtc '2026-10-26T03:50:00Z' -DecidedUtc '2026-10-25T20:00:00Z')).Window.Count | Should -Be 0
        }
        It 'floors the time of the tick to the whole second, as Get-OpenWindows does' {
            $start = Get-InstantText -Value $script:Now.AddSeconds(-14400)
            (Invoke-Due -Request (New-RequestText -RequestedUtc $start) -Now $script:Now.AddMilliseconds(999)).Window.Count | Should -Be 1
            (Invoke-Due -Request (New-RequestText -RequestedUtc $start) -Now $script:Now.AddSeconds(1)).Window.Count | Should -Be 0
        }
    }

    Context 'the target, the blackout and the request that is not valid' {
        It 'skips a request whose customer and cell match no schedule with the reason no-schedule-target, and says which request it is (a valid request has an id that a person may read)' {
            foreach ($customer in @(@('nobody', 'weekly-validation'), @('contoso-demo', 'nowhere'), @('fabrikam-demo', 'weekly-validation'))) {
                $result = Invoke-Due -Request (New-RequestText -Id 'req-test-0006' -Customer $customer[0] -Cell $customer[1] -RequestedUtc '2026-10-26T03:10:00Z')
                $result.Window.Count | Should -Be 0
                $result.Skipped.Count | Should -Be 1
                $skip = $result.Skipped[0]
                ($skip.reason, $skip.scheduleId, $skip.windowStartUtc) -join ',' | Should -BeExactly 'no-schedule-target,req-test-0006,2026-10-26T03:10:00Z'
                $skip.runId | Should -BeExactly (Get-DrillRunId -ScheduleId 'req-test-0006' -WindowStartUtc '2026-10-26T03:10:00Z')
            }
        }
        It 'skips a request whose customer and cell match two schedules (a hand-written list that repeats an entry): the target must be one' {
            $entries = @(New-ScheduleEntry) + @(New-ScheduleEntry | Select-Object -First 1)
            $result = Invoke-Due -Request (New-RequestText -RequestedUtc '2026-10-26T03:10:00Z') -Schedule $entries
            ($result.Window.Count, $result.Skipped.Count, $result.Skipped[0].reason) -join ',' | Should -BeExactly '0,1,no-schedule-target'
        }
        It 'skips a request with no schedules at all with no-schedule-target' {
            $result = Invoke-Due -Request (New-RequestText -RequestedUtc '2026-10-26T03:10:00Z') -Schedule @()
            ($result.Window.Count, $result.Skipped[0].reason) -join ',' | Should -BeExactly '0,no-schedule-target'
        }
        It 'holds a request inside a blackout window of its target with the reason blackout (start inclusive, end exclusive), judged at the start of the window' -ForEach @(
            @{ Start = '2026-10-26T02:59:59Z'; Held = $false; Why = 'one second before the blackout' }
            @{ Start = '2026-10-26T03:00:00Z'; Held = $true; Why = 'the first second of the blackout' }
            @{ Start = '2026-10-26T03:30:00Z'; Held = $true; Why = 'the middle of the blackout' }
            @{ Start = '2026-10-26T03:44:59Z'; Held = $true; Why = 'the last second of the blackout' }
            @{ Start = '2026-10-26T03:45:00Z'; Held = $false; Why = 'the end of the blackout (a drill may start at the end)' }
        ) {
            $entries = New-ScheduleEntry -Blackout '{"start":"2026-10-26T03:00:00Z","end":"2026-10-26T03:45:00Z","reason":"freeze"}'
            $result = Invoke-Due -Request (New-RequestText -Id 'req-test-0007' -RequestedUtc $Start) -Schedule $entries
            if ($Held) {
                ($result.Window.Count, $result.Skipped.Count) -join ',' | Should -BeExactly '0,1'
                ($result.Skipped[0].reason, $result.Skipped[0].scheduleId, $result.Skipped[0].windowStartUtc) -join ',' | Should -BeExactly "blackout,req-test-0007,$Start"
            }
            else { ($result.Window.Count, $result.Skipped.Count) -join ',' | Should -BeExactly '1,0' }
        }
        It 'holds a request with the reason blackout when a blackout window of its target cannot be evaluated, as Get-OpenWindows would refuse the schedule: <Case>' -ForEach @(
            @{ Case = 'a start after its end' }
            @{ Case = 'an extra member' }
            @{ Case = 'a start that is not an instant' }
            @{ Case = 'a window that is a text' }
        ) {
            $broken = switch ($Case) {
                'a start after its end' { [pscustomobject]@{ start = '2026-10-26T04:00:00Z'; end = '2026-10-26T03:00:00Z' } }
                'an extra member' { [pscustomobject]@{ start = '2026-10-26T03:00:00Z'; end = '2026-10-26T03:45:00Z'; note = 'x' } }
                'a start that is not an instant' { [pscustomobject]@{ start = 'tomorrow'; end = '2026-10-26T03:45:00Z' } }
                default { 'not a window' }
            }
            $entries = @(New-ScheduleEntry)
            $entries[0].blackoutWindows = @($broken)
            $result = Invoke-Due -Request (New-RequestText -Id 'req-test-0009' -RequestedUtc '2026-10-26T03:10:00Z') -Schedule $entries
            ($result.Window.Count, $result.Skipped.Count) -join ',' | Should -BeExactly '0,1'
            ($result.Skipped[0].reason, $result.Skipped[0].scheduleId, $result.Skipped[0].windowStartUtc) -join ',' | Should -BeExactly 'blackout,req-test-0009,2026-10-26T03:10:00Z'
        }
        It 'applies only the blackout of the matched schedule, not the one of another schedule' {
            $entries = New-ScheduleEntry -Blackout '{"start":"2026-10-26T03:00:00Z","end":"2026-10-26T03:45:00Z"}'
            $result = Invoke-Due -Request (New-RequestText -Customer 'fabrikam-demo' -Cell 'monthly-recovery' -RequestedUtc '2026-10-26T03:30:00Z') -Schedule $entries
            $result.Window.Count | Should -Be 1
        }
        It 'skips an element that is not valid with the reason invalid-drill-request, alone: the valid element beside it is listed, and the skip names no request id, no run id and no time (<Case>)' -ForEach @(
            @{ Case = 'a number'; Element = '5' }
            @{ Case = 'a text'; Element = '"canary-text"' }
            @{ Case = 'null'; Element = 'null' }
            @{ Case = 'a list'; Element = '[1]' }
            @{ Case = 'an empty object'; Element = '{}' }
            @{ Case = 'an object that fails the schema (a request id with a space)'; Element = '{"schema":"forge.drill-request/1","requestId":"canary id","origin":"manual","signalIds":[],"customerId":"contoso-demo","cellId":"weekly-validation","requestedUtc":"2026-10-26T03:00:00Z","approval":{"required":false,"state":"not-required","approver":null,"decidedUtc":null}}' }
        ) {
            $result = Invoke-Due -Request ('[' + $Element + ',' + (New-RequestText -Id 'req-test-0008' -RequestedUtc '2026-10-26T03:10:00Z') + ']')
            $result.Window.Count | Should -Be 1
            $result.Window[0].requestId | Should -BeExactly 'req-test-0008'
            $result.Skipped.Count | Should -Be 1
            $skip = $result.Skipped[0]
            $skip.reason | Should -BeExactly 'invalid-drill-request'
            ($skip.scheduleId, $skip.runId, $skip.windowStartUtc) -join '' | Should -BeExactly ''
            (ConvertTo-Json -InputObject $skip -Compress) | Should -Not -Match 'canary'
        }
        It 'skips a request with an extra member, a trailing line feed in a time and a time that does not exist, and a secret-like canary in an extra member is never echoed' {
            $canary = 'eyJ' + 'hbGciOiJIUzI1NiJ9' + '.' + 'eyJzdWIiOiJ4In0' + '.' + 'c2lnbmF0dXJl'
            $texts = @(
                (Invoke-JsonEdit -Text (New-RequestText) -Step @(@{ Op = 'set'; At = 'token'; To = $canary }))
                (New-RequestText -RequestedUtc "2026-10-26T03:00:00Z`n")
                (New-RequestText -RequestedUtc '2026-02-31T03:00:00Z')
                (New-RequestText -RequestedUtc '2026-10-26T24:00:00Z')
            )
            foreach ($text in $texts) {
                $result = Invoke-Due -Request $text
                ($result.Window.Count, $result.Skipped.Count, $result.Skipped[0].reason) -join ',' | Should -BeExactly '0,1,invalid-drill-request'
                (ConvertTo-Json -InputObject $result -Compress -Depth 5).Contains($canary) | Should -BeFalse
            }
        }
        It 'skips a calendar date that the schema lets through but that does not exist (2026-02-31): the schema checks the shape of a time and the reader the calendar' {
            $text = New-RequestText -RequestedUtc '2026-02-31T03:00:00Z'
            Test-AgainstSchema -Json $text -Schema $script:RequestSchemaText | Should -BeTrue
            (Invoke-Due -Request $text).Skipped[0].reason | Should -BeExactly 'invalid-drill-request'
        }
        It 'skips an object that names a member twice (a parser that reads the first and a validator that reads the last would disagree), in the request and in its approval' {
            $text = (New-RequestText).Replace("`r`n", "`n")
            $twiceTop = $text.Replace('"requestId":"req-test-0001"', '"requestId":"req-test-0001","requestId":"req-test-0009"')
            $twiceTop | Should -Not -BeExactly $text
            $twiceApproval = $text.Replace('"required":false', '"required":false,"required":false')
            $twiceApproval | Should -Not -BeExactly $text
            foreach ($doubled in @($twiceTop, $twiceApproval)) {
                $result = Invoke-Due -Request $doubled
                ($result.Window.Count, $result.Skipped.Count, $result.Skipped[0].reason) -join ',' | Should -BeExactly '0,1,invalid-drill-request'
            }
        }
        It 'does not leave the refusal of a member named twice to the schema validator: with a validator that lets every text through, the reader still skips the request, in the request and in its approval' {
            Mock Test-Json -ModuleName ContinuousSignals -MockWith { $true }
            $text = (New-RequestText).Replace("`r`n", "`n")
            (Invoke-Due -Request $text).Window.Count | Should -Be 1 -Because 'the request is valid, so each doubled text below is refused for its repeated name and for nothing else'
            $twiceTop = $text.Replace('"requestId":"req-test-0001"', '"requestId":"req-test-0001","requestId":"req-test-0009"')
            $twiceTop | Should -Not -BeExactly $text
            $twiceApproval = $text.Replace('"required":false', '"required":false,"required":false')
            $twiceApproval | Should -Not -BeExactly $text
            foreach ($doubled in @($twiceTop, $twiceApproval)) {
                $result = Invoke-Due -Request $doubled
                ($result.Window.Count, $result.Skipped.Count, $result.Skipped[0].reason) -join ',' | Should -BeExactly '0,1,invalid-drill-request'
            }
        }
        It 'skips the second of two elements with one request id, and lists the first' {
            $text = '[' + (New-RequestText -Id 'req-test-0010' -RequestedUtc '2026-10-26T03:10:00Z') + ',' + (New-RequestText -Id 'req-test-0010' -RequestedUtc '2026-10-26T03:20:00Z') + ']'
            $result = Invoke-Due -Request $text
            ($result.Window.Count, $result.Skipped.Count, $result.Skipped[0].reason) -join ',' | Should -BeExactly '1,1,invalid-drill-request'
            $result.Window[0].windowStartUtc | Should -BeExactly '2026-10-26T03:10:00Z'
        }
        It 'skips a request whose id is the id of a schedule: a request id plays the schedule id in the run id, so the two must not share a name' {
            $result = Invoke-Due -Request (New-RequestText -Id 'weekly-validation' -RequestedUtc '2026-10-26T03:30:00Z')
            ($result.Window.Count, $result.Skipped.Count, $result.Skipped[0].reason) -join ',' | Should -BeExactly '0,1,invalid-drill-request'
        }
        It 'counts a skip for every invalid element and lists none of them' {
            $result = Invoke-Due -Request '[5, null, {}, "x"]'
            ($result.Window.Count, $result.Skipped.Count) -join ',' | Should -BeExactly '0,4'
        }
    }

    Context 'the text itself: JSON or not' {
        It 'refuses a text that is not JSON, and a JSON text that is neither a list nor an object, with an ArgumentException that does not repeat the text' -ForEach @(
            @{ Case = 'plain words'; Text = 'canary not json' }
            @{ Case = 'a broken list'; Text = '[ { "a": 1 ' }
            @{ Case = 'a number'; Text = '5' }
            @{ Case = 'a text'; Text = '"canary"' }
            @{ Case = 'null'; Text = 'null' }
            @{ Case = 'true'; Text = 'true' }
            @{ Case = 'trailing commas'; Text = '[1,]' }
        ) {
            $refusal = Get-Refusal { Invoke-Due -Request $Text }
            $refusal.Refused | Should -BeTrue
            $refusal.Exception | Should -BeOfType ([System.ArgumentException])
            $refusal.Message | Should -Not -Match 'canary'
        }
        It 'refuses a list of more than 1000 elements and a text of more than 1 MiB, whole, so that a flood stalls nothing' {
            (Get-Refusal { Invoke-Due -Request ('[' + ((1..1001 | ForEach-Object { '0' }) -join ',') + ']') }).Exception | Should -BeOfType ([System.ArgumentException])
            (Get-Refusal { Invoke-Due -Request ('[' + ((1..1000 | ForEach-Object { '0' }) -join ',') + ']') }).Refused | Should -BeFalse
            (Get-Refusal { Invoke-Due -Request ('"' + ('a' * 1048577) + '"') }).Exception | Should -BeOfType ([System.ArgumentException])
        }
        It 'accepts a text of exactly 1 MiB and refuses one a byte larger (the bound is 1048576 bytes, counted in UTF-8, and it is inclusive)' {
            $exact = '[' + (' ' * (1048576 - 2)) + ']'
            [System.Text.Encoding]::UTF8.GetByteCount($exact) | Should -Be 1048576
            $result = Invoke-Due -Request $exact
            ($result.Window.Count, $result.Skipped.Count) -join ',' | Should -BeExactly '0,0'
            (Get-Refusal { Invoke-Due -Request ('[' + (' ' * (1048576 - 1)) + ']') }).Exception | Should -BeOfType ([System.ArgumentException])
            $multibyte = '["' + ([string][char]0x00E9 * 524288) + '"]'
            $multibyte.Length | Should -BeLessThan 1048576 -Because 'the text has fewer characters than the bound and more bytes of UTF-8'
            (Get-Refusal { Invoke-Due -Request $multibyte }).Message | Should -Match 'larger than 1 MiB' -Because 'the size is counted in bytes of UTF-8 and not in characters'
        }
        It 'refuses a time of kind Local or Unspecified, and a start window outside 1 to 1440' {
            (Get-Refusal { Invoke-Due -Request '[]' -Now ([datetime]::new(2026, 10, 26, 4, 0, 0, [System.DateTimeKind]::Local)) }).Exception | Should -BeOfType ([System.ArgumentException])
            (Get-Refusal { Invoke-Due -Request '[]' -Now ([datetime]::new(2026, 10, 26, 4, 0, 0, [System.DateTimeKind]::Unspecified)) }).Refused | Should -BeTrue
            (Get-Refusal { Invoke-Due -Request '[]' -StartWindowMinutes 0 }).Refused | Should -BeTrue
            (Get-Refusal { Invoke-Due -Request '[]' -StartWindowMinutes 1441 }).Refused | Should -BeTrue
        }
        It 'reads the times from the raw text and never through a DateTime: the window start is exactly the text that the request carries' {
            $result = Invoke-Due -Request (New-RequestText -RequestedUtc '2026-10-26T03:10:00Z')
            $result.Window[0].windowStartUtc | Should -BeOfType ([string])
            $result.Window[0].windowStartUtc | Should -BeExactly '2026-10-26T03:10:00Z'
            $result.Window[0].approval.decidedUtc | Should -BeNullOrEmpty
        }
        It 'does not change the schedule entries that it is given, and keeps no state between calls' {
            $entries = New-ScheduleEntry
            $before = ConvertTo-Json -InputObject $entries -Depth 6 -Compress
            $first = ConvertTo-Json -InputObject (Invoke-Due -Request (New-ApprovedText) -Schedule $entries) -Depth 8 -Compress
            $second = ConvertTo-Json -InputObject (Invoke-Due -Request (New-ApprovedText) -Schedule $entries) -Depth 8 -Compress
            $second | Should -BeExactly $first
            ConvertTo-Json -InputObject $entries -Depth 6 -Compress | Should -BeExactly $before
        }
    }
}

Describe 'Get-LatestSignal and Get-SignalKindName: the signals that a folder holds, and the kinds that the schema knows' {
    BeforeAll {
        Import-Module $script:ContinuousSignalsPath
    }

    Context 'Get-SignalKindName' {
        It 'gives the four kinds of the committed schema, in its order' {
            @(Get-SignalKindName) | Should -Be @('freshness', 'drift', 'compliance', 'risk')
            $schema = [System.IO.File]::ReadAllText($script:SignalSchemaPath) | ConvertFrom-Json
            @(Get-SignalKindName) | Should -Be @($schema.properties.kind.enum)
        }
    }

    Context 'Get-LatestSignal: one file or a folder of signal documents' {
        It 'reads one file and returns its signal with the members of the schema, the counts as whole numbers and the observed time as the strict text' {
            $folder = New-SignalFolder
            Set-SignalFile -Folder $folder -Name 'one.json' -Text (New-SignalText)
            $result = Get-LatestSignal -Path (Join-Path $folder 'one.json')
            ($result.Total, $result.Valid, $result.Invalid) -join ',' | Should -BeExactly '1,1,0'
            $signal = $result.Signal[0]
            @($signal.PSObject.Properties.Name) | Should -Be @('schema', 'signalId', 'kind', 'severity', 'customerId', 'cellId', 'observedUtc', 'counts', 'evidenceRef')
            ($signal.signalId, $signal.kind, $signal.observedUtc, $signal.counts['staleItems'], $signal.evidenceRef) -join ',' | Should -BeExactly 'sig-1,freshness,2026-10-25T03:00:00Z,2,signals/freshness/sig-20261025-0001'
            $signal.observedUtc | Should -BeOfType ([string])
            $signal.counts['staleItems'] | Should -BeOfType ([long])
        }
        It 'keeps the latest signal of each customer, cell and kind: the greatest observed time wins, and a tie is broken by the greater signal id (ordinal)' {
            $folder = New-SignalFolder
            Set-SignalFile -Folder $folder -Name 'a.json' -Text (New-SignalText -Id 'sig-old' -Observed '2026-10-25T01:00:00Z')
            Set-SignalFile -Folder $folder -Name 'b.json' -Text (New-SignalText -Id 'sig-new' -Observed '2026-10-25T02:00:00Z')
            Set-SignalFile -Folder $folder -Name 'c.json' -Text (New-SignalText -Id 'sig-mid' -Observed '2026-10-25T01:30:00Z')
            Set-SignalFile -Folder $folder -Name 'd.json' -Text (New-SignalText -Id 'sig-tie-a' -Kind 'drift' -Observed '2026-10-25T05:00:00Z')
            Set-SignalFile -Folder $folder -Name 'e.json' -Text (New-SignalText -Id 'sig-tie-b' -Kind 'drift' -Observed '2026-10-25T05:00:00Z')
            Set-SignalFile -Folder $folder -Name 'f.json' -Text (New-SignalText -Id 'sig-tie-B' -Kind 'drift' -Observed '2026-10-25T05:00:00Z')
            $result = Get-LatestSignal -Path $folder
            ($result.Total, $result.Valid, $result.Invalid) -join ',' | Should -BeExactly '6,6,0'
            $result.Signal.Count | Should -Be 2
            (@($result.Signal | Where-Object { $_.kind -ceq 'freshness' })[0]).signalId | Should -BeExactly 'sig-new'
            (@($result.Signal | Where-Object { $_.kind -ceq 'drift' })[0]).signalId | Should -BeExactly 'sig-tie-b' -Because 'b (98) is greater than B (66) in an ordinal compare'
        }
        It 'does not choose by the order of the files: the same signals in another file order give the same latest signal' {
            $one = New-SignalFolder
            $two = New-SignalFolder
            Set-SignalFile -Folder $one -Name 'a.json' -Text (New-SignalText -Id 'sig-new' -Observed '2026-10-25T02:00:00Z')
            Set-SignalFile -Folder $one -Name 'b.json' -Text (New-SignalText -Id 'sig-old' -Observed '2026-10-25T01:00:00Z')
            Set-SignalFile -Folder $two -Name 'a.json' -Text (New-SignalText -Id 'sig-old' -Observed '2026-10-25T01:00:00Z')
            Set-SignalFile -Folder $two -Name 'b.json' -Text (New-SignalText -Id 'sig-new' -Observed '2026-10-25T02:00:00Z')
            (Get-LatestSignal -Path $one).Signal[0].signalId | Should -BeExactly 'sig-new'
            (Get-LatestSignal -Path $two).Signal[0].signalId | Should -BeExactly 'sig-new'
        }
        It 'keeps customers, cells and kinds apart, and lists the latest signals in the order of customer, cell and kind (ordinal)' {
            $folder = New-SignalFolder
            Set-SignalFile -Folder $folder -Name '1.json' -Text (New-SignalText -Id 's1' -Customer 'cust-b' -Kind 'risk')
            Set-SignalFile -Folder $folder -Name '2.json' -Text (New-SignalText -Id 's2' -Customer 'cust-a' -Cell 'cell-z' -Kind 'drift')
            Set-SignalFile -Folder $folder -Name '3.json' -Text (New-SignalText -Id 's3' -Customer 'cust-a' -Cell 'cell-a' -Kind 'freshness')
            Set-SignalFile -Folder $folder -Name '4.json' -Text (New-SignalText -Id 's4' -Customer 'cust-a' -Cell 'cell-a' -Kind 'compliance')
            $result = Get-LatestSignal -Path $folder
            @($result.Signal | ForEach-Object { $_.signalId }) | Should -Be @('s4', 's3', 's2', 's1')
        }
        It 'counts a document that is not valid and never names it: <Case>' -ForEach @(
            @{ Case = 'not JSON'; Text = 'canary not json' }
            @{ Case = 'a JSON list'; Text = '[1]' }
            @{ Case = 'an extra member'; Text = '{"schema":"forge.signal/1","signalId":"s","kind":"risk","severity":"info","customerId":"c","cellId":"c","observedUtc":"2026-10-25T03:00:00Z","counts":{"a":1},"evidenceRef":null,"canary":1}' }
            @{ Case = 'an observed time that does not exist'; Text = '{"schema":"forge.signal/1","signalId":"s","kind":"risk","severity":"info","customerId":"c","cellId":"c","observedUtc":"2026-02-31T03:00:00Z","counts":{"a":1},"evidenceRef":null}' }
            @{ Case = 'a member named twice'; Text = '{"schema":"forge.signal/1","signalId":"s","signalId":"t","kind":"risk","severity":"info","customerId":"c","cellId":"c","observedUtc":"2026-10-25T03:00:00Z","counts":{"a":1},"evidenceRef":null}' }
            @{ Case = 'a count written as 2.0 (the schema lets it through, the reader wants an integer)'; Text = '{"schema":"forge.signal/1","signalId":"s","kind":"risk","severity":"info","customerId":"c","cellId":"c","observedUtc":"2026-10-25T03:00:00Z","counts":{"a":2.0},"evidenceRef":null}' }
            @{ Case = 'the empty text'; Text = '' }
        ) {
            $folder = New-SignalFolder
            Set-SignalFile -Folder $folder -Name 'good.json' -Text (New-SignalText -Id 'sig-good')
            Set-SignalFile -Folder $folder -Name 'canary-bad.json' -Text $Text
            $result = Get-LatestSignal -Path $folder
            ($result.Total, $result.Valid, $result.Invalid) -join ',' | Should -BeExactly '2,1,1'
            $result.Signal.Count | Should -Be 1
            (ConvertTo-Json -InputObject $result -Depth 6 -Compress) | Should -Not -Match 'canary'
        }
        It 'does not leave the refusal of a member named twice to the schema validator: with a validator that lets every text through, the reader still counts the document as not valid, at the top and in the counts' {
            Mock Test-Json -ModuleName ContinuousSignals -MockWith { $true }
            $folder = New-SignalFolder
            Set-SignalFile -Folder $folder -Name 'good.json' -Text (New-SignalText -Id 'sig-good')
            Set-SignalFile -Folder $folder -Name 'top-twice.json' -Text '{"schema":"forge.signal/1","signalId":"s","signalId":"t","kind":"risk","severity":"info","customerId":"c","cellId":"c","observedUtc":"2026-10-25T03:00:00Z","counts":{"a":1},"evidenceRef":null}'
            Set-SignalFile -Folder $folder -Name 'counts-twice.json' -Text '{"schema":"forge.signal/1","signalId":"s","kind":"risk","severity":"info","customerId":"c","cellId":"c","observedUtc":"2026-10-25T03:00:00Z","counts":{"a":1,"a":2},"evidenceRef":null}'
            $result = Get-LatestSignal -Path $folder
            ($result.Total, $result.Valid, $result.Invalid) -join ',' | Should -BeExactly '3,1,2' -Because 'the good signal is read, and each of the two documents that name a member twice is refused for that and for nothing else'
            $result.Signal[0].signalId | Should -BeExactly 'sig-good'
        }
        It 'counts a document that is larger than 64 KiB, one that is not UTF-8 and one that is a secret-like canary in a member as not valid' {
            $folder = New-SignalFolder
            Set-SignalFile -Folder $folder -Name 'big.json' -Text ((New-SignalText) + (' ' * 70000))
            [System.IO.File]::WriteAllBytes((Join-Path $folder 'bytes.json'), [byte[]](0x7B, 0xFF, 0xFE, 0x7D))
            $canary = 'eyJ' + 'hbGciOiJIUzI1NiJ9' + '.' + 'eyJzdWIiOiJ4In0' + '.' + 'c2lnbmF0dXJl'
            Set-SignalFile -Folder $folder -Name 'secret.json' -Text (Invoke-JsonEdit -Text $script:SignalText -Step @(@{ Op = 'set'; At = 'token'; To = $canary }))
            $result = Get-LatestSignal -Path $folder
            ($result.Total, $result.Valid, $result.Invalid, $result.Signal.Count) -join ',' | Should -BeExactly '3,0,3,0'
            (ConvertTo-Json -InputObject $result -Depth 6 -Compress).Contains($canary) | Should -BeFalse
        }
        It 'reads a document of exactly 64 KiB and counts one that is a byte larger as not valid (the bound is 65536 bytes and it is inclusive)' {
            $folder = New-SignalFolder
            $exact = New-SignalText -Id 'sig-exact'
            $over = New-SignalText -Id 'sig-over'
            Set-SignalFile -Folder $folder -Name 'exact.json' -Text ($exact + (' ' * (65536 - [System.Text.Encoding]::UTF8.GetByteCount($exact))))
            Set-SignalFile -Folder $folder -Name 'over.json' -Text ($over + (' ' * (65537 - [System.Text.Encoding]::UTF8.GetByteCount($over))))
            (Get-Item -LiteralPath (Join-Path $folder 'exact.json')).Length | Should -Be 65536
            (Get-Item -LiteralPath (Join-Path $folder 'over.json')).Length | Should -Be 65537
            $result = Get-LatestSignal -Path $folder
            ($result.Total, $result.Valid, $result.Invalid) -join ',' | Should -BeExactly '2,1,1'
            $result.Signal[0].signalId | Should -BeExactly 'sig-exact'
        }
        It 'reads a document that starts with a UTF-8 byte order mark, as a Windows editor writes it, and returns the same signal as the document without the mark' {
            $folder = New-SignalFolder
            $mark = [byte[]](0xEF, 0xBB, 0xBF)
            $body = [System.Text.UTF8Encoding]::new($false).GetBytes((New-SignalText -Id 'sig-bom'))
            [System.IO.File]::WriteAllBytes((Join-Path $folder 'bom.json'), $mark + $body)
            $result = Get-LatestSignal -Path $folder
            ($result.Total, $result.Valid, $result.Invalid) -join ',' | Should -BeExactly '1,1,0'
            $result.Signal[0].signalId | Should -BeExactly 'sig-bom'
        }
        It 'reads only the files that end in .json of a folder, and does not enter a subfolder' {
            $folder = New-SignalFolder
            Set-SignalFile -Folder $folder -Name 'one.json' -Text (New-SignalText)
            Set-SignalFile -Folder $folder -Name 'note.txt' -Text 'not a signal'
            [void](New-Item -ItemType Directory -Path (Join-Path $folder 'nested'))
            Set-SignalFile -Folder (Join-Path $folder 'nested') -Name 'two.json' -Text (New-SignalText -Id 'sig-nested')
            $result = Get-LatestSignal -Path $folder
            ($result.Total, $result.Valid) -join ',' | Should -BeExactly '1,1'
        }
        It 'reads a file of any name when the path is a file, and an empty folder gives no document and no signal' {
            $folder = New-SignalFolder
            Set-SignalFile -Folder $folder -Name 'signal.data' -Text (New-SignalText)
            (Get-LatestSignal -Path (Join-Path $folder 'signal.data')).Valid | Should -Be 1
            $empty = New-SignalFolder
            $none = Get-LatestSignal -Path $empty
            ($none.Total, $none.Valid, $none.Invalid, $none.Signal.Count) -join ',' | Should -BeExactly '0,0,0,0'
        }
        It 'throws a ContinuousSignalError with the reason source-missing for a path that is not there and for an empty path' {
            (Get-Refusal { Get-LatestSignal -Path (Join-Path $TestDrive 'nowhere-at-all') }).Reason | Should -BeExactly 'source-missing'
            (Get-Refusal { Get-LatestSignal -Path '   ' }).Reason | Should -BeExactly 'source-missing'
        }
        It 'refuses a folder of more than 10000 documents with the reason source-too-large before it reads any' {
            $folder = New-SignalFolder
            1..10001 | ForEach-Object { [System.IO.File]::WriteAllText((Join-Path $folder ("s$_.json")), '{}') }
            (Get-Refusal { Get-LatestSignal -Path $folder }).Reason | Should -BeExactly 'source-too-large'
        }
        It 'reads a folder of exactly as many documents as the bound allows and refuses one document more: the comparison is inclusive (the bound is lowered inside the module for this test and put back; the real bound of 10000 is read first)' {
            $original = InModuleScope ContinuousSignals { $script:MaxSignalFiles }
            $original | Should -Be 10000
            try {
                InModuleScope ContinuousSignals { $script:MaxSignalFiles = 2 }
                $folder = New-SignalFolder
                Set-SignalFile -Folder $folder -Name 'a.json' -Text (New-SignalText -Id 'sig-a')
                Set-SignalFile -Folder $folder -Name 'b.json' -Text (New-SignalText -Id 'sig-b' -Kind 'drift')
                (Get-LatestSignal -Path $folder).Total | Should -Be 2
                Set-SignalFile -Folder $folder -Name 'c.json' -Text (New-SignalText -Id 'sig-c' -Kind 'risk')
                (Get-Refusal { Get-LatestSignal -Path $folder }).Reason | Should -BeExactly 'source-too-large'
            }
            finally { InModuleScope ContinuousSignals -Parameters @{ Original = $original } { $script:MaxSignalFiles = $Original } }
            (InModuleScope ContinuousSignals { $script:MaxSignalFiles }) | Should -Be 10000
        }
        It 'writes nothing: the folder is the same after the call' {
            $folder = New-SignalFolder
            Set-SignalFile -Folder $folder -Name 'one.json' -Text (New-SignalText)
            $before = @(Get-ChildItem -LiteralPath $folder -Recurse | ForEach-Object { $_.FullName + '|' + $_.Length + '|' + $_.LastWriteTimeUtc.Ticks })
            [void](Get-LatestSignal -Path $folder)
            @(Get-ChildItem -LiteralPath $folder -Recurse | ForEach-Object { $_.FullName + '|' + $_.Length + '|' + $_.LastWriteTimeUtc.Ticks }) | Should -Be $before
        }
    }
}

Describe 'ContinuousSignals.psm1 only validates, converts and reads signals: it builds no monitor, writes nothing, reads no clock and calls no Azure API' {
    BeforeAll {
        Import-Module $script:ContinuousSignalsPath
        $tokens = $null
        $errors = $null
        $script:SignalTree = [System.Management.Automation.Language.Parser]::ParseFile($script:ContinuousSignalsPath, [ref]$tokens, [ref]$errors)
        $script:SignalParseErrors = @($errors)
    }
    It 'parses, defines the functions that it exports and exports exactly the four names of this module for it, none of which is a monitor, an EWMA, a freshness or a drift check' {
        $script:SignalParseErrors.Count | Should -Be 0
        @($script:SignalTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)).Count | Should -BeGreaterOrEqual 4
        $exported = @((Get-Module -Name ContinuousSignals).ExportedCommands.Keys | Sort-Object)
        $exported | Should -Be @('ConvertTo-DrillRequest', 'Get-DrillRequestsDue', 'Get-LatestSignal', 'Get-SignalKindName')
        foreach ($name in $exported) { $name | Should -Not -Match 'Monitor|Ewma|Freshness|Drift|Detect' }
    }
    It 'names no command that writes, deletes or copies a file or a store, none that calls the web or Azure, and reads no clock, no random value, no new GUID and no environment variable' {
        @($script:SignalTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)).Count | Should -BeGreaterThan 20 -Because 'a scan of an empty file would find nothing'
        $forbidden = @('Set-Content', 'Add-Content', 'Out-File', 'New-Item', 'Remove-Item', 'Copy-Item', 'Move-Item', 'Rename-Item', 'Set-Item', 'Export-Csv', 'Export-Clixml', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Invoke-Expression', 'Start-Process', 'az', 'Write-Host', 'Invoke-ScanAzRest', 'Invoke-ScanAzGraph', 'Invoke-ScanLogQuery', 'Get-Date', 'Get-Random', 'New-Guid')
        $found = @($script:SignalTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in $forbidden }, $true))
        $found.Count | Should -Be 0 -Because (($found | ForEach-Object { $_.GetCommandName() }) -join ', ')
        $bad = [System.Collections.Generic.List[string]]::new()
        foreach ($member in @($script:SignalTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -or $node -is [System.Management.Automation.Language.MemberExpressionAst] }, $true))) {
            $target = $member.Expression.Extent.Text
            $name = $member.Member.Extent.Text
            if ($target -match '^\[(System\.)?IO\.(File|Directory|StreamWriter)\]$' -and $name -match '^(Write|Append|Create|Delete|Copy|Move|Open)') { $bad.Add("$target::$name") }
            if ($target -match '^\[(System\.)?DateTime(Offset)?\]$' -and $name -in @('Now', 'UtcNow', 'Today')) { $bad.Add("$target::$name") }
            if ($target -match '^\[(System\.)?Guid\]$' -and $name -ceq 'NewGuid') { $bad.Add("$target::$name") }
            if ($target -match '^\[(System\.)?Environment\]$' -and $name -match 'Environment|TickCount') { $bad.Add("$target::$name") }
            if ($target -match '^\[(System\.)?Random\]$') { $bad.Add("$target::$name") }
        }
        foreach ($variable in @($script:SignalTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.IsDriveQualified -and $node.VariablePath.DriveName -ceq 'env' }, $true))) { $bad.Add($variable.Extent.Text) }
        $bad.Count | Should -Be 0 -Because ($bad -join ', ')
    }
    It 'has no monitor, no detector and no Sentinel table: no function of the module is named for one and no string of it names the table of the telemetry' {
        $names = @($script:SignalTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        $names.Count | Should -BeGreaterOrEqual 4 -Because 'a scan of an empty file would find nothing'
        foreach ($name in $names) { $name | Should -Not -Match 'Monitor|Ewma|Freshness|Drift|Detect|Sentinel' }
        $strings = @($script:SignalTree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
        @($strings | Where-Object { $_ -match 'ContainerAppConsoleLogs|Sentinel|workspace' }).Count | Should -Be 0
    }
}

Describe 'the continuous-signals stage module and its descriptor (the stage-result contract, the stage-descriptor contract)' {
    BeforeAll {
        $script:AdapterPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'continuous-signals.ps1'
        $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'protect' 'continuous-signals.json'
        $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
        Import-Module (Join-Path $script:LibDir 'StageModule.Common.psm1')
        $script:Descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:DescriptorPath))
        # Runs the adapter in this process and returns every object that it wrote.
        function Invoke-SignalAdapter {
            [CmdletBinding()]
            param([hashtable]$Options = @{}, [switch]$Preflight)
            , @(& $script:AdapterPath -Context ([pscustomobject]@{ RunId = 'dr-20261025-62a956fd' }) -Options $Options -Preflight:$Preflight)
        }
    }

    Context 'the descriptor' {
        It 'passes the descriptor schema of the stage-module framework, lies in the folder of its stage and is named after its id' {
            $json = [System.IO.File]::ReadAllText($script:DescriptorPath)
            ($json | Test-Json -Schema ([System.IO.File]::ReadAllText($script:DescriptorSchemaPath)) -ErrorAction SilentlyContinue) | Should -BeTrue
            (Split-Path -Leaf (Split-Path -Parent $script:DescriptorPath)) | Should -BeExactly $script:Descriptor.stage
            [System.IO.Path]::GetFileNameWithoutExtension($script:DescriptorPath) | Should -BeExactly $script:Descriptor.id
        }
        It 'holds the values of the descriptor: protect, lifecycle-job, in-development, weight 0, one customer-config prerequisite, S04 S05 S06, billing none with a unit' {
            $d = $script:Descriptor
            ($d.id, $d.tier, $d.group, $d.status, $d.stage, $d.class, $d.maturity, $d.verdictSource) -join ',' | Should -BeExactly 'continuous-signals,P1,drill-lifecycle,in-development,protect,lifecycle-job,ga,control-plane'
            $d.native | Should -BeTrue
            $d.weight | Should -Be 0
            @($d.appliesTo) | Should -Be @('environment')
            @($d.docs) | Should -Be @('S04', 'S05', 'S06')
            @($d.prerequisites).Count | Should -Be 1
            ($d.prerequisites[0].id, $d.prerequisites[0].kind) -join ',' | Should -BeExactly 'customer-config,customer-config'
            @($d.egress).Count | Should -Be 0
            @($d.retires).Count | Should -Be 0
            $d.billing.model | Should -BeExactly 'none'
            $d.billing.unit | Should -Not -BeNullOrEmpty
            $d.implementation.script | Should -BeExactly 'continuous-signals.ps1'
        }
        It 'is off, advisory and not required for <CellType>' -ForEach @(
            @{ CellType = 'validation-twin' }, @{ CellType = 'recovery-twin-ephemeral' }, @{ CellType = 'recovery-twin-persistent' }, @{ CellType = 'forensic' }, @{ CellType = 'analytics' }
        ) {
            $row = $script:Descriptor.defaults.byCellType.$CellType
            ($row.enabled, $row.mode, $row.required) -join ',' | Should -BeExactly 'False,advisory,False'
        }
        It 'names the roles of its identity: the built-in Reader at the subscription and the built-in Log Analytics Reader at the workspace, and no action' {
            $role = @($script:Descriptor.identityRoles)
            $role.Count | Should -Be 2
            ($role[0].kind, $role[0].name, $role[0].scope) -join ',' | Should -BeExactly 'builtin,Reader,subscription'
            ($role[1].kind, $role[1].name, $role[1].scope) -join ',' | Should -BeExactly 'builtin,Log Analytics Reader,workspace'
            foreach ($item in $role) { @($item.PSObject.Properties.Name) | Should -Not -Contain 'actions' }
        }
        It 'has one option, signalsPath (a string, no default): the schema is closed, and the adapter reads $Options only as $Options[''signalsPath'']' {
            $script:Descriptor.options.schema.additionalProperties | Should -BeFalse
            @($script:Descriptor.options.schema.properties.PSObject.Properties.Name) | Should -Be @('signalsPath')
            $script:Descriptor.options.schema.properties.signalsPath.type | Should -BeExactly 'string'
            @($script:Descriptor.options.defaults.PSObject.Properties).Count | Should -Be 0
            $tokens = $null
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:AdapterPath, [ref]$tokens, [ref]$errors)
            @($errors).Count | Should -Be 0
            $uses = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -ceq 'Options' -and $node.Parent -isnot [System.Management.Automation.Language.ParameterAst] }, $true))
            $uses.Count | Should -Be 1
            $uses[0].Parent | Should -BeOfType ([System.Management.Automation.Language.IndexExpressionAst])
            $uses[0].Parent.Index.Extent.Text | Should -BeExactly "'signalsPath'"
        }
    }

    Context 'the adapter' {
        It 'is unavailable with the reason customer-config, as one valid result, when <Case>' -ForEach @(
            @{ Case = 'the option is not given'; Source = 'absent' }
            @{ Case = 'the option is empty'; Source = 'empty' }
            @{ Case = 'the option is white space'; Source = 'blank' }
            @{ Case = 'the option is not a text'; Source = 'number' }
            @{ Case = 'the path is not there'; Source = 'missing' }
            @{ Case = 'the folder holds no document'; Source = 'empty-folder' }
            @{ Case = 'the folder holds only documents that are not valid'; Source = 'bad-folder' }
        ) {
            $options = switch ($Source) {
                'absent' { @{} }
                'empty' { @{ signalsPath = '' } }
                'blank' { @{ signalsPath = '   ' } }
                'number' { @{ signalsPath = 5 } }
                'missing' { @{ signalsPath = (Join-Path $TestDrive 'nowhere-at-all') } }
                'empty-folder' { @{ signalsPath = (New-SignalFolder) } }
                default {
                    $folder = New-SignalFolder
                    Set-SignalFile -Folder $folder -Name 'bad.json' -Text 'canary not json'
                    @{ signalsPath = $folder }
                }
            }
            $output = Invoke-SignalAdapter -Options $options
            $output.Count | Should -Be 1
            $result = $output[0]
            ($result.stage, $result.module.id, $result.module.class, $result.module.maturity, $result.coverage.state, $result.coverage.reason) -join ',' | Should -BeExactly 'protect,continuous-signals,lifecycle-job,ga,unavailable,customer-config'
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            (ConvertTo-Json -InputObject $result -Depth 8) | Should -Not -Match 'canary'
        }
        It 'is complete when every document is valid: the scope counts the documents, and the pointers count the latest signal of each customer, cell and kind by kind (an older signal of the same key counts once)' {
            $folder = New-SignalFolder
            Set-SignalFile -Folder $folder -Name 'a.json' -Text (New-SignalText -Id 'sig-a1' -Customer 'cust-canary-a' -Cell 'cell-canary-a' -Kind 'freshness' -Observed '2026-10-25T01:00:00Z')
            Set-SignalFile -Folder $folder -Name 'b.json' -Text (New-SignalText -Id 'sig-a2' -Customer 'cust-canary-a' -Cell 'cell-canary-a' -Kind 'freshness' -Observed '2026-10-25T02:00:00Z')
            Set-SignalFile -Folder $folder -Name 'c.json' -Text (New-SignalText -Id 'sig-a3' -Customer 'cust-canary-a' -Cell 'cell-canary-a' -Kind 'drift')
            Set-SignalFile -Folder $folder -Name 'd.json' -Text (New-SignalText -Id 'sig-b1' -Customer 'cust-canary-b' -Cell 'cell-canary-b' -Kind 'freshness')
            $output = Invoke-SignalAdapter -Options @{ signalsPath = $folder }
            $output.Count | Should -Be 1
            $result = $output[0]
            $result.coverage.state | Should -BeExactly 'complete'
            ($result.coverage.scope.unit, $result.coverage.scope.total, $result.coverage.scope.inspected, $result.coverage.scope.skipped, $result.coverage.scope.timedOut, $result.coverage.scope.failed) -join ',' | Should -BeExactly 'signals,4,4,0,0,0'
            $result.coverage.fraction | Should -Be 1
            @($result.evidence.queryIds) | Should -Be @('signal-kind:freshness:2', 'signal-kind:drift:1', 'signal-kind:compliance:0', 'signal-kind:risk:0')
            @($result.findings).Count | Should -Be 0
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            (ConvertTo-Json -InputObject $result -Depth 8) | Should -Not -Match 'canary|sig-a|sig-b'
        }
        It 'is partial with the reason customer-config when some documents are not valid: they are counted as skipped and never named' {
            $folder = New-SignalFolder
            Set-SignalFile -Folder $folder -Name 'a.json' -Text (New-SignalText -Id 'sig-a1' -Kind 'risk')
            Set-SignalFile -Folder $folder -Name 'b.json' -Text (New-SignalText -Id 'sig-a2' -Kind 'compliance')
            Set-SignalFile -Folder $folder -Name 'canary-bad.json' -Text '{"canary":true}'
            $output = Invoke-SignalAdapter -Options @{ signalsPath = $folder }
            $result = $output[0]
            ($result.coverage.state, $result.coverage.reason) -join ',' | Should -BeExactly 'partial,customer-config'
            ($result.coverage.scope.unit, $result.coverage.scope.total, $result.coverage.scope.inspected, $result.coverage.scope.skipped) -join ',' | Should -BeExactly 'signals,3,2,1'
            [math]::Round($result.coverage.fraction, 4) | Should -Be 0.6667
            @($result.evidence.queryIds) | Should -Be @('signal-kind:freshness:0', 'signal-kind:drift:0', 'signal-kind:compliance:1', 'signal-kind:risk:1')
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            (ConvertTo-Json -InputObject $result -Depth 8) | Should -Not -Match 'canary'
        }
        It 'reads one file when the option names one' {
            $folder = New-SignalFolder
            Set-SignalFile -Folder $folder -Name 'one.data' -Text (New-SignalText -Kind 'drift')
            $result = (Invoke-SignalAdapter -Options @{ signalsPath = (Join-Path $folder 'one.data') })[0]
            $result.coverage.state | Should -BeExactly 'complete'
            @($result.evidence.queryIds)[1] | Should -BeExactly 'signal-kind:drift:1'
        }
        It 'returns nothing for -Preflight: it has no prerequisite that it can check without the option' {
            (Invoke-SignalAdapter -Preflight -Options @{ signalsPath = (New-SignalFolder) }).Count | Should -Be 0
        }
        It 'only reads: it names no command that writes a file, a tag or a group, calls Azure or the web or starts a process, reads no environment variable, and lists the four kinds from the module' {
            $tokens = $null
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:AdapterPath, [ref]$tokens, [ref]$errors)
            @($errors).Count | Should -Be 0
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)).Count | Should -BeGreaterThan 5 -Because 'a scan of an empty file would find nothing'
            $writers = @('Set-Content', 'Add-Content', 'Out-File', 'New-Item', 'Remove-Item', 'Set-Item', 'Copy-Item', 'Move-Item', 'Invoke-ScanAzRest', 'Invoke-ScanAzGraph', 'Invoke-RestMethod', 'Invoke-WebRequest', 'az', 'Start-Process', 'Invoke-Expression', 'Write-Host')
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in $writers }, $true)).Count | Should -Be 0
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.IsDriveQualified -and $node.VariablePath.DriveName -ceq 'env' }, $true)).Count | Should -Be 0
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $node.Member.Extent.Text -ceq 'GetEnvironmentVariable' }, $true)).Count | Should -Be 0
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -cin @('freshness', 'drift', 'compliance', 'risk') }, $true)).Count | Should -Be 0 -Because 'the kinds come from Get-SignalKindName'
        }
    }
}
