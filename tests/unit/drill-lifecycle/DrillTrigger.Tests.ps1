#Requires -Version 7.4

# The trigger protocol of DrillSchedule.psm1 over a fake ARM, and the helpers of the runner script.
#
# The fake ARM keeps the last write (a PUT of a group keeps the tags of the body and, in the mode that a twin template has, replaces the tags that were there), answers a GET of a group
# with the tags of what it holds, applies the Tags API operations Merge, Replace and Delete as Learn describes them, serves one Manual runner job and records every call with its method,
# path, api-version, body and context. Its answers are ConvertFrom-Json of text, like the wrapper's, so a tag that ends in Z arrives as a DateTime of kind Utc; one test for each
# reader gives the string form and the local form as well.
#
# Every shape of a job, an execution, a marker group and a tags answer here is documented (Learn: Jobs - Start, Jobs - Create Or Update, Resource Groups - Get, Tags - Update At Scope) or
# synthetic: no job, no execution and no marker group was read, and nothing here is a live validation. The merge rule of the Tags API is documented, not
# measured: the names of the tests that write a tag say so.
#
# One process runs every file of tests/unit (CI): this file records the libraries that were loaded before it, imports its own plainly (never -Force) and removes only what it loaded.

BeforeDiscovery {
    $script:StartAnswer = @(
        @{ Mode = 'named'; Expected = 'exec-1'; Why = 'the answer has a name' }
        @{ Mode = 'id-only'; Expected = 'exec-2'; Why = 'the answer has only an id: the last segment is the name' }
        @{ Mode = 'empty'; Expected = ''; Why = 'a 202 with no body: no name, and the start is still reported' }
    )
    $script:ClaimTimeForm = @(
        @{ Form = 'json'; Why = 'ConvertFrom-Json of the answer: a DateTime of kind Utc' }
        @{ Form = 'text'; Why = 'the string form' }
    )
    $script:UnreadableClaimTime = @(
        @{ Form = 'local'; Why = 'a DateTime of kind Local (the offset it was written with is gone)' }
        @{ Form = 'garbage'; Why = 'text that is not an instant' }
        @{ Form = 'offset'; Why = 'a text with an offset' }
        @{ Form = 'fraction'; Why = 'a text with a fraction of a second' }
        @{ Form = 'missing'; Why = 'a tag that is not there while another claim tag is' }
    )
    $script:ProtectedCase = @(
        @{ Name = 'an extra group'; Extra = @('rg-custom-one'); Expected = @('rg-source', 'rg-custom-one') }
        @{ Name = 'a name that the reject list covers (a prefix)'; Extra = @('rg-forge-hub-prod-eastus'); Expected = @('rg-source') }
        @{ Name = 'the name of the reject list in another letter case'; Extra = @('RG-FORGE-DEV-001'); Expected = @('rg-source') }
        @{ Name = 'a wildcard entry that the list does not hold'; Extra = @('rg-custom-*'); Expected = @('rg-source', 'rg-custom-*') }
        @{ Name = 'a wildcard entry that the list holds'; Extra = @('rg-forge-hub-*'); Expected = @('rg-source') }
        @{ Name = 'the source group again, in another letter case'; Extra = @('RG-SOURCE'); Expected = @('rg-source') }
        @{ Name = 'the same extra group twice'; Extra = @('rg-custom-one', 'rg-custom-one'); Expected = @('rg-source', 'rg-custom-one') }
        @{ Name = 'an empty entry'; Extra = @('', 'rg-custom-one'); Expected = @('rg-source', 'rg-custom-one') }
    )
}

BeforeAll {
    Set-StrictMode -Version Latest
    $script:Root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:LibRoot = Join-Path $script:Root 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:LibName = @('DrillSchedule', 'DrillLifecycle.Common', 'ScanEngine.Common', 'ScanJson', 'ForgeRunTag', 'ManifestExtension', 'DrPipeline.Common')
    $script:Loaded = @(Get-Module -All | Where-Object { $_.Name -in $script:LibName } | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Path = $_.Path } })
    foreach ($name in @('DrillLifecycle.Common', 'ScanEngine.Common', 'ForgeRunTag', 'DrillSchedule')) { Import-Module (Join-Path $script:LibRoot ($name + '.psm1')) }
    $script:Utc = [System.DateTimeKind]::Utc
    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:Workspace = "/subscriptions/$($script:Sub)/resourceGroups/rg-x/providers/Microsoft.OperationalInsights/workspaces/log-forge-test"
    $script:JobId = "/subscriptions/$($script:Sub)/resourceGroups/rg-forge-lc/providers/Microsoft.App/jobs/ca-forge-lc-runner-dev-westus"
    $script:ApiGroups = Get-DrillApiVersion -Name resourceGroups
    $script:ApiTags = Get-DrillApiVersion -Name tags
    $script:ApiJobs = Get-DrillApiVersion -Name jobs
    $script:Claim = [datetime]::new(2026, 10, 25, 2, 0, 7, $script:Utc)

    function Get-At {
        param([int]$Year, [int]$Month, [int]$Day, [int]$Hour = 0, [int]$Minute = 0, [int]$Second = 0)
        [datetime]::new($Year, $Month, $Day, $Hour, $Minute, $Second, $script:Utc)
    }
    function Get-Failure {
        param([scriptblock]$Script)
        try { & $Script; $null } catch { $_ }
    }
    function New-AzFailure {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([int]$Status, [string]$Code = 'Failure')
        $exception = [ScanAzRestFailed]::new(1, $Status, $Code, [string[]]@(), "az rest failed: status $Status.")
        [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
    }
    function New-Context {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([datetime]$Deadline = [datetime]::UtcNow.AddHours(1))
        New-DrillCallContext -DeadlineUtc $Deadline -SubscriptionId $script:Sub -WorkspaceResourceId $script:Workspace
    }
    function New-Window {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([string]$Start = '2026-10-25T02:00:00Z', [string]$ScheduleId = 'weekly-validation', [int]$Ttl = 480, [string]$SourceCellRg = 'rg-source')
        [pscustomobject][ordered]@{
            scheduleId = $ScheduleId; customerId = 'contoso-demo'; cellId = $ScheduleId; windowStartUtc = $Start; runId = (Get-DrillRunId -ScheduleId $ScheduleId -WindowStartUtc $Start)
            ttlMinutes = $Ttl; budgetUsd = 250.5; region = 'westus'; sourceCellRg = $SourceCellRg; origin = 'schedule'
        }
    }
    function New-RunnerJob {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([object[]]$Env = @(@{ name = 'FORGE_HEARTBEAT_MINUTES'; value = '10' }, @{ name = 'FORGE_MAX_RUN_MINUTES'; value = '300' }, @{ name = 'FORGE_RUN_ID'; value = 'stale' }),
            [string]$Trigger = 'Manual', [string]$ContainerName = 'runner')
        $container = [ordered]@{ name = $ContainerName; image = 'registry.example/forge-drill-runner@sha256:placeholder'; command = @('pwsh'); args = @('-File', 'entrypoint.ps1'); env = $Env; resources = @{ cpu = 0.5; memory = '1Gi' } }
        [ordered]@{ name = 'ca-forge-lc-runner-dev-westus'; properties = [ordered]@{ configuration = [ordered]@{ triggerType = $Trigger; replicaTimeout = 14400; replicaRetryLimit = 1 }; template = [ordered]@{ containers = @($container) } } }
    }
    function New-FakeArm {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([switch]$ReplaceOnPut)
        $arm = [pscustomobject]@{
            Group = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
            Call = [System.Collections.Generic.List[object]]::new()
            Job = (New-RunnerJob)
            StartAnswer = 'named'
            FailOn = [System.Collections.Generic.Dictionary[string, int]]::new([System.StringComparer]::Ordinal)
            BeforePut = $null
            AfterPut = $null
            Form = 'json'
            ReplaceOnPut = [bool]$ReplaceOnPut
        }
        Add-Member -InputObject $arm -MemberType ScriptMethod -Name TemplatePut -Value {
            param([string]$Name, [System.Collections.IDictionary]$Tag)
            $replaced = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($key in $Tag.Keys) { $replaced[[string]$key] = [string]$Tag[$key] }
            $this.Group[$Name].tags = $replaced
        }
        Add-Member -InputObject $arm -MemberType ScriptMethod -Name Answer -Value {
            param([string]$Name)
            $stored = $this.Group[$Name]
            $tagTable = [ordered]@{}
            foreach ($key in $stored.tags.Keys) { $tagTable[$key] = $stored.tags[$key] }
            if ($this.Form -ceq 'json') { return (ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject ([ordered]@{ id = "/subscriptions/x/resourceGroups/$Name"; name = $Name; location = $stored.location; tags = $tagTable }) -Compress -Depth 6)) }
            $shown = [ordered]@{}
            foreach ($key in $tagTable.Keys) {
                $value = $tagTable[$key]
                if ($this.Form -ceq 'local' -and $value -cmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$') { $value = ([datetime]::Parse($value, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal)).ToLocalTime() }
                if ($this.Form -ceq 'offset' -and $key -ceq 'forge-claimed-utc') { $value = '2026-10-25T02:00:07+00:00' }
                if ($this.Form -ceq 'fraction' -and $key -ceq 'forge-claimed-utc') { $value = '2026-10-25T02:00:07.5Z' }
                if ($this.Form -ceq 'garbage' -and $key -ceq 'forge-claimed-utc') { $value = 'yesterday' }
                if ($this.Form -ceq 'missing' -and $key -ceq 'forge-claimed-utc') { continue }
                $shown[$key] = $value
            }
            [pscustomobject]@{ name = $Name; location = $stored.location; tags = [pscustomobject]$shown }
        }
        Add-Member -InputObject $arm -MemberType ScriptMethod -Name Handle -Value {
            param($Method, $Uri, $Body, $Context)
            if ([string]::IsNullOrEmpty($Method)) { $Method = 'GET' }
            $match = [regex]::Match($Uri, '^(?<path>[^?]+)\?api-version=(?<version>[0-9A-Za-z.-]+)$')
            if (-not $match.Success) { throw "the fake ARM was called with an unexpected uri: $Uri" }
            $path = $match.Groups['path'].Value
            $bodyText = if ($null -ne $Body) { ConvertTo-Json -InputObject $Body -Depth 12 -Compress } else { $null }
            $this.Call.Add([pscustomobject]@{ Method = $Method; Path = $path; ApiVersion = $match.Groups['version'].Value; Body = $Body; BodyText = $bodyText; Context = $Context; Operation = $(if ($null -ne $Body -and $Body -is [System.Collections.IDictionary] -and $Body.Contains('operation')) { $Body['operation'] } else { $null }) })
            foreach ($pattern in $this.FailOn.Keys) {
                if (("$Method $path") -like $pattern) {
                    $exception = [ScanAzRestFailed]::new(1, $this.FailOn[$pattern], 'Failure', [string[]]@(), "az rest failed: status $($this.FailOn[$pattern]).")
                    return [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
                }
            }
            $notFound = {
                $exception = [ScanAzRestFailed]::new(1, 404, 'ResourceGroupNotFound', [string[]]@(), 'az rest failed: status 404.')
                [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            $group = [regex]::Match($path, '^/subscriptions/[^/]+/resourcegroups/(?<name>[^/]+)$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            $tags = [regex]::Match($path, '^/subscriptions/[^/]+/resourceGroups/(?<name>[^/]+)/providers/Microsoft\.Resources/tags/default$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
            if ($group.Success -and $Method -ceq 'GET') {
                if (-not $this.Group.ContainsKey($group.Groups['name'].Value)) { return (& $notFound) }
                return $this.Answer($group.Groups['name'].Value)
            }
            if ($group.Success -and $Method -ceq 'PUT') {
                $name = $group.Groups['name'].Value
                if ($null -ne $this.BeforePut) { & $this.BeforePut $name }
                $incoming = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                foreach ($key in $Body['tags'].Keys) { $incoming[[string]$key] = [string]$Body['tags'][$key] }
                if ($this.Group.ContainsKey($name) -and -not $this.ReplaceOnPut) { foreach ($key in $this.Group[$name].tags.Keys) { if (-not $incoming.ContainsKey($key)) { $incoming[$key] = $this.Group[$name].tags[$key] } } }
                $this.Group[$name] = [pscustomobject]@{ location = [string]$Body['location']; tags = $incoming }
                if ($null -ne $this.AfterPut) { & $this.AfterPut $name }
                return $this.Answer($name)
            }
            if ($tags.Success -and $Method -ceq 'PATCH') {
                $name = $tags.Groups['name'].Value
                if (-not $this.Group.ContainsKey($name)) { return (& $notFound) }
                $stored = $this.Group[$name].tags
                $given = $Body['properties']['tags']
                switch ($Body['operation']) {
                    'Merge' { foreach ($key in $given.Keys) { $stored[[string]$key] = [string]$given[$key] } }
                    'Replace' { $stored.Clear(); foreach ($key in $given.Keys) { $stored[[string]$key] = [string]$given[$key] } }
                    'Delete' { foreach ($key in $given.Keys) { [void]$stored.Remove([string]$key) } }
                    default { throw 'the fake ARM was given an operation that Learn does not list' }
                }
                return [pscustomobject]@{ id = $path; name = 'default'; type = 'Microsoft.Resources/tags'; properties = [pscustomobject]@{ tags = [pscustomobject]$stored } }
            }
            if ($path -like '*/providers/Microsoft.App/jobs/*/start' -and $Method -ceq 'POST') {
                switch ($this.StartAnswer) {
                    'named' { return (ConvertFrom-Json -InputObject '{"id":"/subscriptions/x/resourceGroups/rg/providers/Microsoft.App/jobs/j/executions/exec-1","name":"exec-1"}') }
                    'id-only' { return (ConvertFrom-Json -InputObject '{"id":"/subscriptions/x/resourceGroups/rg/providers/Microsoft.App/jobs/j/executions/exec-2"}') }
                    default { return $null }
                }
            }
            if ($path -like '*/providers/Microsoft.App/jobs/*' -and $Method -ceq 'GET') { return (ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $this.Job -Depth 12 -Compress)) }
            throw "the fake ARM has no answer for $Method $path"
        }
        # The mock reads the current fake from a global variable: the script of a job runs in a script scope of its own, where $script:Arm of this file is not found.
        Set-Variable -Name DrillS2FakeArm -Scope Global -Value $arm
        $arm
    }
    function Add-ArmGroup {
        # A marker group that already exists, with the tags of a claim that the real helper makes (Get-ForgeRunTag with the role and a past -Now) and the coordination tags.
        param($Arm, [Parameter(Mandatory)]$Window, [string]$ExecutionName = 'exec-a', [string]$State = 'running', [datetime]$Claim = $script:Claim, [int]$TtlMinutes = 510, [switch]$NoCoordination, [string]$DrillId)
        $name = Get-DrillTwinGroupName -RunId $Window.runId
        $tags = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $helper = Get-ForgeRunTag -RunId $(if ($DrillId) { $DrillId } else { $Window.runId }) -TtlMinutes $TtlMinutes -Now $Claim -Role 'drill-marker'
        foreach ($key in $helper.Keys) { $tags[$key] = [string]$helper[$key] }
        if (-not $NoCoordination) {
            $tags['forge-claimed-by'] = $ExecutionName
            $tags['forge-claimed-utc'] = $Claim.ToString('yyyy-MM-dd\THH:mm:ss\Z', [cultureinfo]::InvariantCulture)
            $tags['forge-heartbeat-utc'] = $Claim.ToString('yyyy-MM-dd\THH:mm:ss\Z', [cultureinfo]::InvariantCulture)
            $tags['forge-window-start'] = $Window.windowStartUtc
            $tags['forge-customer-id'] = $Window.customerId
            $tags['forge-run-state'] = $State
        }
        $Arm.Group[$name] = [pscustomobject]@{ location = 'westus'; tags = $tags }
        $name
    }
    function Get-ArmTag {
        param($Arm, [string]$Name)
        $copy = @{}
        foreach ($key in $Arm.Group[$Name].tags.Keys) { $copy[$key] = $Arm.Group[$Name].tags[$key] }
        $copy
    }
    function Get-CallBody {
        param($Call)
        $Call.Body
    }
    function Get-Writes {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        [CmdletBinding()]
        param($Arm)
        @($Arm.Call | Where-Object { $_.Method -cne 'GET' })
    }
}

AfterAll {
    foreach ($name in @('DrillSchedule', 'ManifestExtension', 'DrPipeline.Common', 'ForgeRunTag', 'ScanEngine.Common', 'ScanJson', 'DrillLifecycle.Common')) {
        if ($name -notin @($script:Loaded | ForEach-Object { $_.Name })) { Remove-Module -Name $name -Force -ErrorAction SilentlyContinue }
    }
    foreach ($was in $script:Loaded) { if (-not (Get-Module -Name $was.Name)) { Import-Module $was.Path } }
}

Describe 'the trigger protocol over a fake ARM' {
    AfterAll {
        Remove-Variable -Name DrillS2FakeArm -Scope Global -ErrorAction SilentlyContinue
    }
    BeforeEach {
        $script:Arm = New-FakeArm
        Mock Invoke-ScanAzRest -ModuleName DrillSchedule -MockWith {
            # An unbound parameter is read from the scope chain, so a -ForEach key of the test must never be named Method or Body (one named Body sent a script block to ConvertTo-Json and the run never ended): the types are checked as well.
            $method = Get-Variable -Name Method -ValueOnly -ErrorAction SilentlyContinue
            if ($method -isnot [string]) { $method = $null }
            $body = Get-Variable -Name Body -ValueOnly -ErrorAction SilentlyContinue
            if ($body -isnot [System.Collections.IDictionary]) { $body = $null }
            $answer = (Get-Variable -Name DrillS2FakeArm -Scope Global -ValueOnly).Handle($method, $Uri, $body, $Context)
            if ($answer -is [System.Management.Automation.ErrorRecord]) { throw $answer }
            $answer
        }
    }

    Describe 'Test-WindowStarted' {
        It 'is false when ARM answers 404 and true when the marker group exists, reading the group of the run with the api-version of the table' {
            $window = New-Window
            Test-WindowStarted -Context (New-Context) -SubscriptionId $script:Sub -RunId $window.runId | Should -BeFalse
            [void](Add-ArmGroup -Arm $script:Arm -Window $window)
            Test-WindowStarted -Context (New-Context) -SubscriptionId $script:Sub -RunId $window.runId | Should -BeTrue
            $script:Arm.Call.Count | Should -Be 2
            $script:Arm.Call[0].Method | Should -BeExactly 'GET'
            $script:Arm.Call[0].Path | Should -BeExactly "/subscriptions/$($script:Sub)/resourcegroups/rg-forge-dt-$($window.runId)"
            $script:Arm.Call[0].ApiVersion | Should -BeExactly $script:ApiGroups
        }
        It 'throws when the read fails with anything but 404, so that unknown is never read as not started' -ForEach @(@{ Status = 403 }, @{ Status = 429 }, @{ Status = 500 }) {
            $script:Arm.FailOn['GET *'] = $Status
            $failure = Get-Failure { Test-WindowStarted -Context (New-Context) -SubscriptionId $script:Sub -RunId (New-Window).runId }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        }
        It 'refuses a run id that is not a drill run id before any call' {
            (Get-Failure { Test-WindowStarted -Context (New-Context) -SubscriptionId $script:Sub -RunId 'DR-20261025-62A956FD' }) | Should -Not -BeNullOrEmpty
            $script:Arm.Call.Count | Should -Be 0
        }
    }

    Describe 'Start-DrillRunnerExecution' {
        It 'posts the start with the four overrides and nothing else: no image, no command and no args (the dispatcher is highly trusted)' {
            $window = New-Window
            $result = Start-DrillRunnerExecution -Context (New-Context) -RunnerJobId $script:JobId -Window $window
            $result.Started | Should -BeTrue
            $result.ExecutionName | Should -BeExactly 'exec-1'
            $post = @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' })
            $post.Count | Should -Be 1
            $post[0].Path | Should -BeExactly "$($script:JobId)/start"
            $post[0].ApiVersion | Should -BeExactly $script:ApiJobs
            $body = Get-CallBody $post[0]
            ($body.Keys -join ',') | Should -BeExactly 'template'
            ($body.template.Keys -join ',') | Should -BeExactly 'containers'
            @($body.template.containers).Count | Should -Be 1
            ($body.template.containers[0].Keys -join ',') | Should -BeExactly 'name,env'
            $post[0].BodyText | Should -Not -Match '"image"|"command"|"args"|"secretRef"|"secrets"'
            $body.template.containers[0].name | Should -BeExactly 'runner'
            $values = @{}
            foreach ($item in $body.template.containers[0].env) { $values[$item.name] = $item.value }
            $values['FORGE_RUN_ID'] | Should -BeExactly $window.runId
            $values['FORGE_SCHEDULE_ID'] | Should -BeExactly 'weekly-validation'
            $values['FORGE_WINDOW_START_UTC'] | Should -BeExactly '2026-10-25T02:00:00Z'
            $target = ConvertFrom-Json -InputObject $values['FORGE_TARGET_JSON']
            ($target.PSObject.Properties.Name -join ',') | Should -BeExactly 'customerId,cellId,region,sourceCellRg,ttlMinutes,budgetUsd'
            $target.region | Should -BeExactly 'westus'
            $target.sourceCellRg | Should -BeExactly 'rg-source'
            $target.ttlMinutes | Should -Be 480
        }
        It 'keeps the other variables of the job (the whole env is replaced by an override) and replaces a stale value of an override name, once' {
            [void](Start-DrillRunnerExecution -Context (New-Context) -RunnerJobId $script:JobId -Window (New-Window))
            $post = @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' })
            $names = @((Get-CallBody $post[0]).template.containers[0].env | ForEach-Object { $_.name })
            $names | Should -Be @('FORGE_HEARTBEAT_MINUTES', 'FORGE_MAX_RUN_MINUTES', 'FORGE_RUN_ID', 'FORGE_SCHEDULE_ID', 'FORGE_WINDOW_START_UTC', 'FORGE_TARGET_JSON')
            $stale = @((Get-CallBody $post[0]).template.containers[0].env | Where-Object { $_.name -ceq 'FORGE_RUN_ID' })
            $stale.Count | Should -Be 1
            $stale[0].value | Should -Not -BeExactly 'stale'
        }
        It 'puts no address and no member of the manifest into the target (a canary built at run time)' {
            $canary = ('no.one', 'example.invalid') -join '@'
            $window = New-Window
            Add-Member -InputObject $window -NotePropertyName 'notifyOnFailure' -NotePropertyValue @($canary)
            [void](Start-DrillRunnerExecution -Context (New-Context) -RunnerJobId $script:JobId -Window $window)
            $post = @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' })
            $post[0].BodyText | Should -Not -Match ([regex]::Escape($canary))
            $post[0].BodyText | Should -Not -Match 'notifyOnFailure'
        }
        It 'reads the execution name from the answer: <Why>' -ForEach $script:StartAnswer {
            $script:Arm.StartAnswer = $Mode
            $result = Start-DrillRunnerExecution -Context (New-Context) -RunnerJobId $script:JobId -Window (New-Window)
            $result.Started | Should -BeTrue
            $result.ExecutionName | Should -BeExactly $Expected
        }
        It 'refuses a job that is not Manual, a job that holds a secret reference and a job with no named container, and posts nothing' -ForEach @(
            @{ Name = 'a Schedule job'; Case = 'schedule' }, @{ Name = 'a job with a secretRef variable'; Case = 'secret' }, @{ Name = 'a job with an unnamed container'; Case = 'unnamed' }
        ) {
            $script:Arm.Job = switch ($Case) {
                'schedule' { New-RunnerJob -Trigger 'Schedule' }
                'secret' { New-RunnerJob -Env @(@{ name = 'A'; secretRef = 'x' }) }
                default { New-RunnerJob -ContainerName '' }
            }
            $failure = Get-Failure { Start-DrillRunnerExecution -Context (New-Context) -RunnerJobId $script:JobId -Window (New-Window) }
            $failure | Should -Not -BeNullOrEmpty
            $failure.FullyQualifiedErrorId | Should -BeExactly 'DrillScheduleInvalid'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
        }
        It 'refuses a runner job id that is not the resource id of a Container Apps job before any call' -ForEach @(
            @{ Id = '/subscriptions/x/resourceGroups/rg/providers/Microsoft.App/jobs/j' }
            @{ Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.App/containerApps/a" }
            @{ Id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.App/jobs/j/start" }
            @{ Id = '' }
        ) {
            $failure = Get-Failure { Start-DrillRunnerExecution -Context (New-Context) -RunnerJobId $Id -Window (New-Window) }
            $failure | Should -Not -BeNullOrEmpty
            $script:Arm.Call.Count | Should -Be 0
        }
        It 'never retries a start that fails: one POST, and the failure reaches the caller' {
            $script:Arm.FailOn['POST *'] = 500
            $failure = Get-Failure { Start-DrillRunnerExecution -Context (New-Context) -RunnerJobId $script:JobId -Window (New-Window) }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 1
        }
        It 'starts nothing under -WhatIf' {
            $result = Start-DrillRunnerExecution -Context (New-Context) -RunnerJobId $script:JobId -Window (New-Window) -WhatIf
            $result.Started | Should -BeFalse
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
        }
        It 'refuses a window whose run id is not the run id of its schedule id and window start' {
            $window = New-Window
            $window.runId = (New-Window -ScheduleId 'other').runId
            $failure = Get-Failure { Start-DrillRunnerExecution -Context (New-Context) -RunnerJobId $script:JobId -Window $window }
            $failure.Exception.Reason | Should -BeExactly 'run-id-mismatch'
            $script:Arm.Call.Count | Should -Be 0
        }
    }

    Describe 'Invoke-DrillTrigger' {
        It 'starts the runner for a window whose marker group does not exist' {
            $window = New-Window
            $result = Invoke-DrillTrigger -Context (New-Context) -Window $window -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 2 5)
            ($result.PSObject.Properties.Name -join ',') | Should -BeExactly 'decision,reason,runId,executionName'
            $result.decision | Should -BeExactly 'started'
            ($null -eq $result.reason) | Should -BeTrue
            $result.runId | Should -BeExactly $window.runId
            $result.executionName | Should -BeExactly 'exec-1'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 1
        }
        It 'starts nothing for a window that has a marker group (a duplicate trigger), and starts one runner for two triggers in a row' {
            $window = New-Window
            [void](Add-ArmGroup -Arm $script:Arm -Window $window)
            $result = Invoke-DrillTrigger -Context (New-Context) -Window $window -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 2 5)
            $result.decision | Should -BeExactly 'skipped'
            $result.reason | Should -BeExactly 'duplicate-trigger'
            $result.executionName | Should -BeExactly ''
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
        }
        It 'admits a window 120 minutes after its start and not one at 121 minutes (window-expired), and 121 minutes make no Azure call' {
            $window = New-Window
            (Invoke-DrillTrigger -Context (New-Context) -Window $window -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 4 0 0)).decision | Should -BeExactly 'started'
            $script:Arm = New-FakeArm
            $late = Invoke-DrillTrigger -Context (New-Context) -Window $window -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 4 0 1)
            $late.decision | Should -BeExactly 'skipped'
            $late.reason | Should -BeExactly 'window-expired'
            $script:Arm.Call.Count | Should -Be 0
        }
        It 'uses -StartWindowMinutes: 30 minutes refuses a window that began 31 minutes ago and admits one that began 30 minutes ago' {
            $window = New-Window
            (Invoke-DrillTrigger -Context (New-Context) -Window $window -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 2 30) -StartWindowMinutes 30).decision | Should -BeExactly 'started'
            (Invoke-DrillTrigger -Context (New-Context) -Window $window -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 2 31) -StartWindowMinutes 30).reason | Should -BeExactly 'window-expired'
        }
        It 'refuses a window that has not started yet' {
            $failure = Get-Failure { Invoke-DrillTrigger -Context (New-Context) -Window (New-Window) -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 1 59 59) }
            $failure.Exception.Reason | Should -BeExactly 'window-in-future'
            $script:Arm.Call.Count | Should -Be 0
        }
        It 'reports claim-failed and starts nothing when the marker read fails (<Status>)' -ForEach @(@{ Status = 403 }, @{ Status = 500 }) {
            $script:Arm.FailOn['GET *resourcegroups*'] = $Status
            $result = Invoke-DrillTrigger -Context (New-Context) -Window (New-Window) -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 2 5)
            $result.decision | Should -BeExactly 'skipped'
            $result.reason | Should -BeExactly 'claim-failed'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
        }
        It 'reports claim-failed when the start fails, after one attempt' {
            $script:Arm.FailOn['POST *'] = 500
            $result = Invoke-DrillTrigger -Context (New-Context) -Window (New-Window) -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 2 5)
            $result.decision | Should -BeExactly 'skipped'
            $result.reason | Should -BeExactly 'claim-failed'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 1
        }
        It 'starts nothing for a window that an admission check holds, with the reason of the check, and every check sees the window' {
            $script:Seen = [System.Collections.Generic.List[string]]::new()
            $admit = { param($w) $script:Seen.Add('admit:' + $w.runId); [pscustomobject]@{ id = 'a'; decision = 'admit'; reason = 'ok' } }
            $block = { param($w) $script:Seen.Add('block:' + $w.runId); [pscustomobject]@{ id = 'b'; decision = 'block'; reason = 'customer-limit' } }
            $window = New-Window
            $held = Invoke-DrillTrigger -Context (New-Context) -Window $window -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 2 5) -AdmissionCheck @($admit, $block)
            $held.decision | Should -BeExactly 'held'
            $held.reason | Should -BeExactly 'customer-limit'
            $held.runId | Should -BeExactly $window.runId
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
            $script:Seen | Should -Be @("admit:$($window.runId)", "block:$($window.runId)")
        }
        It 'holds the window for a check that says anything but admit, throws, or returns nothing, and starts it when every check admits' -ForEach @(
            @{ Name = 'a decision of another word'; Check = { [pscustomobject]@{ id = 'c'; decision = 'maybe'; reason = 'x' } }; Decision = 'held'; Reason = 'x' }
            @{ Name = 'a decision in capital letters'; Check = { [pscustomobject]@{ id = 'c'; decision = 'Admit'; reason = 'x' } }; Decision = 'held'; Reason = 'x' }
            @{ Name = 'a check that throws'; Check = { throw 'boom' }; Decision = 'held'; Reason = 'admission-blocked' }
            @{ Name = 'a check that returns nothing'; Check = { }; Decision = 'held'; Reason = 'admission-blocked' }
            @{ Name = 'a block with a reason that is not a token'; Check = { [pscustomobject]@{ id = 'c'; decision = 'block'; reason = 'Not A Token!' } }; Decision = 'held'; Reason = 'admission-blocked' }
            @{ Name = 'an admit'; Check = { [pscustomobject]@{ id = 'c'; decision = 'admit'; reason = 'ok' } }; Decision = 'started'; Reason = '' }
        ) {
            $result = Invoke-DrillTrigger -Context (New-Context) -Window (New-Window) -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 2 5) -AdmissionCheck @($Check)
            $result.decision | Should -BeExactly $Decision
            if ($Reason -ne '') { $result.reason | Should -BeExactly $Reason }
        }
        It 'checks the marker group before the admission checks: a duplicate is a duplicate, never held' {
            $window = New-Window
            [void](Add-ArmGroup -Arm $script:Arm -Window $window)
            $result = Invoke-DrillTrigger -Context (New-Context) -Window $window -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 2 5) -AdmissionCheck @({ [pscustomobject]@{ id = 'b'; decision = 'block'; reason = 'customer-limit' } })
            $result.reason | Should -BeExactly 'duplicate-trigger'
        }
        It 'starts nothing under -WhatIf and answers skipped with the reason what-if' {
            $result = Invoke-DrillTrigger -Context (New-Context) -Window (New-Window) -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 2 5) -WhatIf
            $result.decision | Should -BeExactly 'skipped'
            $result.reason | Should -BeExactly 'what-if'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
        }
        It 'refuses a now that is not UTC and a window with a forged run id' {
            $local = [datetime]::SpecifyKind((Get-At 2026 10 25 2 5), [System.DateTimeKind]::Local)
            (Get-Failure { Invoke-DrillTrigger -Context (New-Context) -Window (New-Window) -RunnerJobId $script:JobId -NowUtc $local }).Exception | Should -BeOfType ([System.ArgumentException])
            $window = New-Window
            $window.runId = 'dr-20261025-00000000'
            (Get-Failure { Invoke-DrillTrigger -Context (New-Context) -Window $window -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 2 5) }).Exception.Reason | Should -BeExactly 'run-id-mismatch'
        }
        It 'passes the call context of New-DrillCallContext to every Azure call' {
            $context = New-Context
            [void](Invoke-DrillTrigger -Context $context -Window (New-Window) -RunnerJobId $script:JobId -NowUtc (Get-At 2026 10 25 2 5))
            $script:Arm.Call.Count | Should -Be 3
            foreach ($call in $script:Arm.Call) { [object]::ReferenceEquals($call.Context, $context) | Should -BeTrue }
        }
    }

    Describe 'New-DrillRunContext' {
        It 'builds the dispatcher record: no claimedUtc and no executionName, and the twin group of the run id' {
            $window = New-Window
            $context = New-DrillRunContext -Origin dispatcher -Window $window -SubscriptionId $script:Sub
            ($context.Keys -join ',') | Should -BeExactly 'runId,scheduleId,origin,windowStartUtc,sourceCellRg,twinSubscriptionId,twinResourceGroup,protectedScopes'
            $context['runId'] | Should -BeExactly $window.runId
            $context['twinResourceGroup'] | Should -BeExactly "rg-forge-dt-$($window.runId)"
            $context['origin'] | Should -BeExactly 'dispatcher'
            $context['twinSubscriptionId'] | Should -BeExactly $script:Sub
            $lines = [System.Collections.Generic.List[string]]::new()
            Write-LifecycleEvent -Type 'drill.started' -Field $context -Sink { param($line) $lines.Add($line) }.GetNewClosure()
            $lines.Count | Should -Be 1
            $lines[0] | Should -Match '^\{"schema":"forge.lifecycle/1","type":"drill.started","severity":"info"'
        }
        It 'builds the runner record with claimedUtc and executionName, and the schema accepts it' {
            $window = New-Window
            $context = New-DrillRunContext -Origin runner -Window $window -SubscriptionId $script:Sub -ClaimedUtc '2026-10-25T02:00:07Z' -ExecutionName 'exec-a'
            ($context.Keys -join ',') | Should -BeExactly 'runId,scheduleId,origin,windowStartUtc,sourceCellRg,twinSubscriptionId,twinResourceGroup,protectedScopes,claimedUtc,executionName'
            $lines = [System.Collections.Generic.List[string]]::new()
            Write-LifecycleEvent -Type 'drill.started' -Field $context -Sink { param($line) $lines.Add($line) }.GetNewClosure()
            ($lines[0] | ConvertFrom-Json).executionName | Should -BeExactly 'exec-a'
        }
        It 'refuses an origin that is not dispatcher or runner' {
            (Get-Failure { New-DrillRunContext -Origin 'Runner' -Window (New-Window) -SubscriptionId $script:Sub }) | Should -Not -BeNullOrEmpty
        }
        It 'lists the source group and the additional protected groups beyond the reject list: <Name>' -ForEach $script:ProtectedCase {
            $context = New-DrillRunContext -Origin dispatcher -Window (New-Window) -SubscriptionId $script:Sub -ProtectedResourceGroup $Extra
            $context['protectedScopes'] | Should -Be $Expected
        }
        It 'keeps the list a list when it holds only the source group' {
            $context = New-DrillRunContext -Origin dispatcher -Window (New-Window) -SubscriptionId $script:Sub
            ($context['protectedScopes'] -is [array]) | Should -BeTrue
            $context['protectedScopes'].Count | Should -Be 1
        }
        It 'accepts the source group and 11 more (12 names) and refuses 12 more (13 names), and a name that cannot be a group' {
            $eleven = @(1..11 | ForEach-Object { 'rg-extra-{0:00}' -f $_ })
            (New-DrillRunContext -Origin dispatcher -Window (New-Window) -SubscriptionId $script:Sub -ProtectedResourceGroup $eleven)['protectedScopes'].Count | Should -Be 12
            $failure = Get-Failure { New-DrillRunContext -Origin dispatcher -Window (New-Window) -SubscriptionId $script:Sub -ProtectedResourceGroup @(1..12 | ForEach-Object { 'rg-extra-{0:00}' -f $_ }) }
            $failure.Exception.Reason | Should -BeExactly 'protected-scope'
            (Get-Failure { New-DrillRunContext -Origin dispatcher -Window (New-Window) -SubscriptionId $script:Sub -ProtectedResourceGroup @('bad name') }) | Should -Not -BeNullOrEmpty
        }
    }

    Describe 'Enter-DrillRun' {
        It 'creates the marker group with the map of Get-ForgeRunTag (role drill-marker, the claim time as -Now) and the coordination tags in a second map' {
            $window = New-Window
            $result = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $result.Outcome | Should -BeExactly 'claimed'
            $result.MarkerGroup | Should -BeExactly "rg-forge-dt-$($window.runId)"
            $put = @($script:Arm.Call | Where-Object { $_.Method -ceq 'PUT' })
            $put.Count | Should -Be 1
            $put[0].Path | Should -BeExactly "/subscriptions/$($script:Sub)/resourcegroups/$($result.MarkerGroup)"
            $put[0].ApiVersion | Should -BeExactly $script:ApiGroups
            $body = Get-CallBody $put[0]
            $body.location | Should -BeExactly 'westus'
            $helper = Get-ForgeRunTag -RunId $window.runId -TtlMinutes 510 -Now $script:Claim -Role 'drill-marker'
            foreach ($key in $helper.Keys) { $body.tags.$key | Should -BeExactly $helper[$key] -Because "the helper's key $key is passed on unchanged" }
            $names = @($body.tags.Keys)
            $names.Count | Should -Be ($helper.Keys.Count + 6)
            $body.tags.'forge-claimed-by' | Should -BeExactly 'exec-a'
            $body.tags.'forge-claimed-utc' | Should -BeExactly '2026-10-25T02:00:07Z'
            $body.tags.'forge-heartbeat-utc' | Should -BeExactly '2026-10-25T02:00:07Z'
            $body.tags.'forge-window-start' | Should -BeExactly '2026-10-25T02:00:00Z'
            $body.tags.'forge-customer-id' | Should -BeExactly 'contoso-demo'
            $body.tags.'forge-run-state' | Should -BeExactly 'running'
            $result.ClaimedUtc | Should -BeExactly '2026-10-25T02:00:07Z'
            $result.ExpiresUtc | Should -BeExactly $helper['forge-expires-utc']
            $result.ExpiresUtc | Should -BeExactly '2026-10-25T10:30:07Z' -Because 'the claim time plus 480 minutes plus 30'
        }
        It 'calls Get-ForgeRunTag with -Role drill-marker, the claim time as -Now and the time to live plus 30 minutes, once' {
            Mock Get-ForgeRunTag -ModuleName DrillSchedule -MockWith { & (Get-Module ForgeRunTag).ExportedCommands['Get-ForgeRunTag'] -RunId $RunId -TtlMinutes $TtlMinutes -Now $Now -Role $Role }
            [void](Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window (New-Window -Ttl 90) -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0)
            Should -Invoke Get-ForgeRunTag -ModuleName DrillSchedule -Exactly 1 -ParameterFilter { $Role -ceq 'drill-marker' -and $Now -eq $script:Claim -and $TtlMinutes -eq 120 }
        }
        It 'passes on a map that a stand-in helper returns with another role, or with none, and writes no role of its own' -ForEach @(@{ Role = 'stand-in' }, @{ Role = '' }) {
            Mock Get-ForgeRunTag -ModuleName DrillSchedule -MockWith {
                $helper = (Get-Module ForgeRunTag).ExportedCommands['Get-ForgeRunTag']
                if ($script:StandInRole -ne '') { & $helper -RunId $RunId -TtlMinutes $TtlMinutes -Now $Now -Role $script:StandInRole } else { & $helper -RunId $RunId -TtlMinutes $TtlMinutes -Now $Now }
            }
            $script:StandInRole = $Role
            $window = New-Window
            [void](Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0)
            $body = Get-CallBody @($script:Arm.Call | Where-Object { $_.Method -ceq 'PUT' })[0]
            $names = @($body.tags.Keys)
            if ($Role -ne '') { $body.tags.'forge-role' | Should -BeExactly $Role } else { $names | Should -Not -Contain 'forge-role' }
        }
        It 'counts the expiry from the claim time and not from the window start: a window 120 minutes late with a time to live of 30 expires 60 minutes after the claim, in the future' {
            $window = New-Window -Ttl 30
            $claim = Get-At 2026 10 25 4 0 0
            $result = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $window -ExecutionName 'exec-a' -NowUtc $claim -SettleSeconds 0
            $result.Outcome | Should -BeExactly 'claimed'
            $result.ExpiresUtc | Should -BeExactly '2026-10-25T05:00:00Z'
            $fromWindowStart = '2026-10-25T03:00:00Z'
            $result.ExpiresUtc | Should -Not -BeExactly $fromWindowStart -Because 'an expiry from the window start would already be past or too near'
            ([datetime]::Parse($result.ExpiresUtc, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal -bor [System.Globalization.DateTimeStyles]::AssumeUniversal)) | Should -BeGreaterThan $claim
            (Get-ArmTag -Arm $script:Arm -Name $result.MarkerGroup)['forge-expires-utc'] | Should -BeExactly '2026-10-25T05:00:00Z'
        }
        It 'refuses the claim when the twin group would be the source group, before any call' {
            $window = New-Window
            $source = New-Window -SourceCellRg "rg-forge-dt-$($window.runId)"
            $failure = Get-Failure { Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $source -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0 }
            $failure | Should -Not -BeNullOrEmpty
            $script:Arm.Call.Count | Should -Be 0
        }
        It 'gives exactly one winner when a rival writes after this claim: the group holds the last write, the re-read finds a claim that is not ours, duplicate-trigger' {
            $window = New-Window
            $script:Arm.AfterPut = { param($name) $script:Arm.Group[$name].tags['forge-claimed-by'] = 'exec-b' }
            $result = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $result.Outcome | Should -BeExactly 'duplicate-trigger'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'GET' }).Count | Should -Be 2 -Because 'one read before the write and one read again after it'
        }
        It 'gives exactly one winner when this claim overwrites a rival that wrote between the read and the write, and the rival then finds our claim' {
            $window = New-Window
            $script:Arm.BeforePut = {
                param($name)
                $rival = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
                $rival['forge-claimed-by'] = 'exec-b'
                $script:Arm.Group[$name] = [pscustomobject]@{ location = 'westus'; tags = $rival }
            }
            $first = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $script:Arm.BeforePut = $null
            $second = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $window -ExecutionName 'exec-b' -NowUtc $script:Claim -SettleSeconds 0
            $first.Outcome | Should -BeExactly 'claimed'
            $second.Outcome | Should -BeExactly 'duplicate-trigger'
            @(@($first.Outcome, $second.Outcome) | Where-Object { $_ -ceq 'claimed' }).Count | Should -Be 1
        }
        It 'returns duplicate-trigger without a write when another execution holds the window, or the group has no claim tag' -ForEach @(@{ Case = 'another execution' }, @{ Case = 'no claim tag' }) {
            $window = New-Window
            if ($Case -ceq 'another execution') { [void](Add-ArmGroup -Arm $script:Arm -Window $window -ExecutionName 'exec-b') } else { [void](Add-ArmGroup -Arm $script:Arm -Window $window -NoCoordination) }
            $result = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $result.Outcome | Should -BeExactly 'duplicate-trigger'
            @(Get-Writes -Arm $script:Arm).Count | Should -Be 0
        }
        It 'resumes when the same execution name finds its own claim (a platform retry): no write, the claim time read back (<Why>)' -ForEach $script:ClaimTimeForm {
            $window = New-Window
            $name = Add-ArmGroup -Arm $script:Arm -Window $window -ExecutionName 'exec-a'
            $script:Arm.Form = $Form
            $result = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $window -ExecutionName 'exec-a' -NowUtc (Get-At 2026 10 25 5 0 0) -SettleSeconds 0
            $result.Outcome | Should -BeExactly 'resumed'
            $result.ClaimedUtc | Should -BeExactly '2026-10-25T02:00:07Z' -Because 'the claim time of the group, not the time of the retry'
            $result.ExpiresUtc | Should -BeExactly (Get-ArmTag -Arm $script:Arm -Name $name)['forge-expires-utc']
            @(Get-Writes -Arm $script:Arm).Count | Should -Be 0
        }
        It 'refuses to resume when the claim time cannot be read as an instant: <Why>' -ForEach $script:UnreadableClaimTime {
            $window = New-Window
            [void](Add-ArmGroup -Arm $script:Arm -Window $window -ExecutionName 'exec-a')
            $script:Arm.Form = $Form
            $result = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $result.Outcome | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'claim-failed'
            @(Get-Writes -Arm $script:Arm).Count | Should -Be 0
        }
        It 'does not resume a run that has ended: forge-run-state completed or failed is a duplicate-trigger' -ForEach @(@{ State = 'completed' }, @{ State = 'failed' }, @{ State = 'unknown' }) {
            $window = New-Window
            [void](Add-ArmGroup -Arm $script:Arm -Window $window -ExecutionName 'exec-a' -State $State)
            (Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0).Outcome | Should -BeExactly 'duplicate-trigger'
        }
        It 'returns unavailable and starts nothing when the first read, the write or the read again fails' -ForEach @(
            @{ Pattern = 'GET *'; Name = 'the first read' }, @{ Pattern = 'PUT *'; Name = 'the write' }
        ) {
            $script:Arm.FailOn[$Pattern] = 500
            $result = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window (New-Window) -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $result.Outcome | Should -BeExactly 'unavailable'
            $result.Reason | Should -BeExactly 'claim-failed'
        }
        It 'returns unavailable when the read after the write fails' {
            $script:Arm.AfterPut = { $script:Arm.FailOn['GET *'] = 503 }
            (Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window (New-Window) -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0).Outcome | Should -BeExactly 'unavailable'
        }
        It 'writes nothing under -WhatIf' {
            $result = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window (New-Window) -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0 -WhatIf
            $result.Outcome | Should -BeExactly 'what-if'
            @(Get-Writes -Arm $script:Arm).Count | Should -Be 0
        }
        It 'refuses a claim time that is not UTC, an execution name that is not a name and a settle time past 300 seconds' {
            $local = [datetime]::SpecifyKind($script:Claim, [System.DateTimeKind]::Local)
            (Get-Failure { Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window (New-Window) -ExecutionName 'exec-a' -NowUtc $local -SettleSeconds 0 }).Exception | Should -BeOfType ([System.ArgumentException])
            (Get-Failure { Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window (New-Window) -ExecutionName 'exec a' -NowUtc $script:Claim -SettleSeconds 0 }) | Should -Not -BeNullOrEmpty
            (Get-Failure { Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window (New-Window) -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 301 }) | Should -Not -BeNullOrEmpty
            $script:Arm.Call.Count | Should -Be 0
        }
        It 'puts only values that are strings into the tags, and never the key of a hand-built run tag set beyond the helper' {
            [void](Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window (New-Window) -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0)
            $body = Get-CallBody @($script:Arm.Call | Where-Object { $_.Method -ceq 'PUT' })[0]
            foreach ($key in $body.tags.Keys) { $body.tags[$key] | Should -BeOfType ([string]) }
        }
    }

    Describe 'Send-DrillHeartbeat' {
        BeforeEach {
            $script:Window = New-Window -Ttl 30
            $script:Lines = [System.Collections.Generic.List[string]]::new()
            $script:Sink = { param($line) $script:Lines.Add($line) }
            $script:Name = $null
            $script:ClaimResult = $null
        }
        It 'renews the expiry to now + 30 minutes through the helper (role drill-marker, the claim time as -Now, rounded up) and merges key for key (the Merge rule is documented, not measured)' {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $now = Get-At 2026 10 25 2 40 30
            $result = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc $now -MaxRunMinutes 300 -EventSink $script:Sink
            $result.Outcome | Should -BeExactly 'renewed'
            $result.HeartbeatUtc | Should -BeExactly '2026-10-25T02:40:30Z'
            $minutes = [int][System.Math]::Ceiling(($now.AddMinutes(30) - $script:Claim).TotalMinutes)
            $helper = Get-ForgeRunTag -RunId $script:Window.runId -TtlMinutes $minutes -Now $script:Claim -Role 'drill-marker'
            $result.ExpiresUtc | Should -BeExactly $helper['forge-expires-utc']
            $patch = @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' })
            $patch.Count | Should -Be 1
            $patch[0].Operation | Should -BeExactly 'Merge'
            $patch[0].Path | Should -BeExactly "/subscriptions/$($script:Sub)/resourceGroups/$($script:ClaimResult.MarkerGroup)/providers/Microsoft.Resources/tags/default"
            $patch[0].ApiVersion | Should -BeExactly $script:ApiTags
            $tags = (Get-CallBody $patch[0]).properties.tags
            foreach ($key in $helper.Keys) { $tags.$key | Should -BeExactly $helper[$key] }
            $tags.'forge-heartbeat-utc' | Should -BeExactly '2026-10-25T02:40:30Z'
            @($tags.Keys).Count | Should -Be ($helper.Keys.Count + 1) -Because 'the run map and the heartbeat time, and no coordination tag that did not change'
            $script:ClaimResult.ExpiresUtc | Should -BeExactly $helper['forge-expires-utc'] -Because 'the claim object holds the last renewal'
            (Get-ArmTag -Arm $script:Arm -Name $script:ClaimResult.MarkerGroup)['forge-claimed-by'] | Should -BeExactly 'exec-a'
        }
        It 'calls Get-ForgeRunTag with -Role drill-marker and the claim time as -Now at the renewal' {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            Mock Get-ForgeRunTag -ModuleName DrillSchedule -MockWith { & (Get-Module ForgeRunTag).ExportedCommands['Get-ForgeRunTag'] -RunId $RunId -TtlMinutes $TtlMinutes -Now $Now -Role $Role }
            [void](Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink)
            Should -Invoke Get-ForgeRunTag -ModuleName DrillSchedule -Exactly 1 -ParameterFilter { $Role -ceq 'drill-marker' -and $Now -eq $script:Claim }
        }
        It 'never shortens an expiry that is already later, and rounds the time to live up to a whole minute' {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $script:ClaimResult.ExpiresUtc | Should -BeExactly '2026-10-25T03:00:07Z' -Because 'the claim plus 30 plus 30 minutes'
            $early = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 10 0) -EventSink $script:Sink
            $early.ExpiresUtc | Should -BeExactly '2026-10-25T03:00:07Z' -Because 'now + 30 minutes is earlier than the expiry that is there'
            $late = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink
            $late.ExpiresUtc | Should -BeExactly '2026-10-25T03:10:07Z' -Because '03:10:00 is 69.88 minutes after the claim, so 70 minutes'
        }
        It 'never renews past the claim time plus MaxRunMinutes, and keeps an expiry that is already past that bound' {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $capped = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 3 50 0) -MaxRunMinutes 100 -EventSink $script:Sink
            $capped.ExpiresUtc | Should -BeExactly '2026-10-25T03:40:07Z' -Because 'claim + 100 minutes, not now + 30 minutes (04:20)'
            $later = Get-ForgeRunTag -RunId $script:Window.runId -TtlMinutes 420 -Now $script:Claim -Role 'drill-marker'
            foreach ($key in $later.Keys) { $script:Arm.Group[$script:ClaimResult.MarkerGroup].tags[$key] = [string]$later[$key] }
            $script:ClaimResult.ExpiresUtc = [string]$later['forge-expires-utc']
            $kept = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 3 50 0) -MaxRunMinutes 100 -EventSink $script:Sink
            $kept.ExpiresUtc | Should -BeExactly '2026-10-25T09:00:07Z'
        }
        It 'writes the expiry at the bound exactly when now + 30 minutes is the bound itself' {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $at = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 3 10 7) -MaxRunMinutes 100 -EventSink $script:Sink
            $at.ExpiresUtc | Should -BeExactly '2026-10-25T03:40:07Z'
        }
        It 'emits a drill.heartbeat event with the run id, the claim time, the heartbeat time and the new expiry' {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $result = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink
            $script:Lines.Count | Should -Be 1
            $script:Lines[0] | Should -Match '^\{"schema":"forge\.lifecycle/1","type":"drill\.heartbeat","severity":"info","runId":"dr-[0-9]{8}-[0-9a-f]{8}","claimedUtc":"2026-10-25T02:00:07Z","heartbeatUtc":"2026-10-25T02:40:00Z","expiresUtc":"[0-9TZ:-]+"\}$'
            $beat = ConvertFrom-Json -InputObject $script:Lines[0]
            $beat.type | Should -BeExactly 'drill.heartbeat'
            $beat.runId | Should -BeExactly $script:Window.runId
            $script:Lines[0] | Should -Match ('"expiresUtc":"' + [regex]::Escape($result.ExpiresUtc) + '"')
        }
        It 'sends no heartbeat while the state is not running (completed, failed, anything else), and writes nothing' -ForEach @(@{ State = 'completed' }, @{ State = 'failed' }, @{ State = 'paused' }) {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $script:Arm.Group[$script:ClaimResult.MarkerGroup].tags['forge-run-state'] = $State
            $result = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink
            $result.Outcome | Should -BeExactly 'not-running'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be 0
            $script:Lines.Count | Should -Be 0
        }
        It 'refuses when forge-claimed-by is another execution, and writes nothing' {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $script:Arm.Group[$script:ClaimResult.MarkerGroup].tags['forge-claimed-by'] = 'exec-b'
            $result = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink
            $result.Outcome | Should -BeExactly 'refused'
            $result.Reason | Should -BeExactly 'claimed-by-another'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be 0
        }
        It 'refuses when the marker group is gone' {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            [void]$script:Arm.Group.Remove($script:ClaimResult.MarkerGroup)
            $result = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink
            $result.Reason | Should -BeExactly 'marker-missing'
        }
        It 're-merges the whole claim once when a template PUT replaced the tags (forge-claimed-by absent), and the next heartbeat proceeds with a plain renewal' {
            $script:Arm = New-FakeArm -ReplaceOnPut
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $script:Arm.TemplatePut($script:ClaimResult.MarkerGroup, @{ 'forge-cell-type' = 'validation-twin' })
            $first = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink
            $first.Outcome | Should -BeExactly 'renewed'
            $patch = @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' })
            $patch.Count | Should -Be 1
            $tags = (Get-CallBody $patch[0]).properties.tags
            $helper = Get-ForgeRunTag -RunId $script:Window.runId -TtlMinutes 70 -Now $script:Claim -Role 'drill-marker'
            foreach ($key in $helper.Keys) { $tags.$key | Should -BeExactly $helper[$key] }
            $tags.'forge-claimed-by' | Should -BeExactly 'exec-a'
            $tags.'forge-claimed-utc' | Should -BeExactly '2026-10-25T02:00:07Z'
            $tags.'forge-heartbeat-utc' | Should -BeExactly '2026-10-25T02:40:00Z'
            $tags.'forge-window-start' | Should -BeExactly '2026-10-25T02:00:00Z'
            $tags.'forge-customer-id' | Should -BeExactly 'contoso-demo'
            $tags.'forge-run-state' | Should -BeExactly 'running'
            (Get-ArmTag -Arm $script:Arm -Name $script:ClaimResult.MarkerGroup)['forge-claimed-by'] | Should -BeExactly 'exec-a'
            (Get-ArmTag -Arm $script:Arm -Name $script:ClaimResult.MarkerGroup)['forge-cell-type'] | Should -BeExactly 'validation-twin' -Because 'a Merge never removes a tag that it does not name'
            $second = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 50 0) -EventSink $script:Sink
            $second.Outcome | Should -BeExactly 'renewed'
            $patch = @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' })
            $patch.Count | Should -Be 2
            @((Get-CallBody $patch[1]).properties.tags.Keys) | Should -Not -Contain 'forge-claimed-by'
        }
        It 'refuses an absent claim tag when the group carries another run''s drillId, and re-merges when it carries this run''s' -ForEach @(@{ Case = 'another' }, @{ Case = 'this' }) {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $other = (New-Window -ScheduleId 'other-schedule' -Ttl 30)
            $helper = Get-ForgeRunTag -RunId $(if ($Case -ceq 'another') { $other.runId } else { $script:Window.runId }) -TtlMinutes 60 -Now $script:Claim
            $script:Arm.TemplatePut($script:ClaimResult.MarkerGroup, $helper)
            $result = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink
            if ($Case -ceq 'another') {
                $result.Outcome | Should -BeExactly 'refused'
                $result.Reason | Should -BeExactly 'another-run'
                @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be 0
            }
            else {
                $result.Outcome | Should -BeExactly 'renewed'
                @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be 1
            }
        }
        It 'reads the claim time back as an instant: <Why>' -ForEach $script:ClaimTimeForm {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $script:Arm.Form = $Form
            (Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink).Outcome | Should -BeExactly 'renewed'
        }
        It 'refuses the heartbeat when the claim time cannot be read as an instant: <Why>' -ForEach $script:UnreadableClaimTime {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $script:Arm.Form = $Form
            $result = Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink
            if ($Form -ceq 'missing') {
                $result.Outcome | Should -BeExactly 'renewed' -Because 'a claim time that is not there is the claim time of the claim object, and the renewal writes the whole map again'
            }
            else {
                $result.Outcome | Should -BeExactly 'refused'
                $result.Reason | Should -BeExactly 'claim-time-unreadable'
                @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be 0
            }
        }
        It 'returns unavailable when the read or the write fails, and writes nothing under -WhatIf' {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $script:Arm.FailOn['PATCH *'] = 500
            (Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink).Outcome | Should -BeExactly 'unavailable'
            $script:Arm.FailOn.Clear()
            $before = @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' }).Count
            (Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink -WhatIf).Outcome | Should -BeExactly 'what-if'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be $before
            $script:Arm.FailOn['GET *'] = 500
            (Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink).Outcome | Should -BeExactly 'unavailable'
        }
        It 'refuses a now that is not UTC and a bound below 60 minutes' {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $local = [datetime]::SpecifyKind((Get-At 2026 10 25 2 40 0), [System.DateTimeKind]::Local)
            (Get-Failure { Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc $local }).Exception | Should -BeOfType ([System.ArgumentException])
            (Get-Failure { Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -MaxRunMinutes 59 }) | Should -Not -BeNullOrEmpty
        }
        It 'refuses to run before any call when the twin group would be the source group' {
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $script:ClaimResult.SourceCellRg = $script:ClaimResult.MarkerGroup
            $script:Arm.Call.Clear()
            (Get-Failure { Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink $script:Sink }) | Should -Not -BeNullOrEmpty
            $script:Arm.Call.Count | Should -Be 0
        }
    }

    Describe 'Exit-DrillRun' {
        BeforeEach {
            $script:Window = New-Window -Ttl 30
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-a' -NowUtc $script:Claim -SettleSeconds 0
            $script:Arm.Call.Clear()
        }
        It 'sets forge-run-state to <State> and re-merges the run tags through the Tags API with the operation Merge (documented, not measured)' -ForEach @(@{ State = 'completed' }, @{ State = 'failed' }) {
            $result = Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State $State -NowUtc (Get-At 2026 10 25 2 30 0)
            $result.Outcome | Should -BeExactly 'merged'
            $result.State | Should -BeExactly $State
            $patch = @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' })
            $patch.Count | Should -Be 1
            $patch[0].Operation | Should -BeExactly 'Merge'
            $tags = (Get-CallBody $patch[0]).properties.tags
            $helper = Get-ForgeRunTag -RunId $script:Window.runId -TtlMinutes 60 -Now $script:Claim -Role 'drill-marker'
            foreach ($key in $helper.Keys) { $tags.$key | Should -BeExactly $helper[$key] }
            $tags.'forge-run-state' | Should -BeExactly $State
            (Get-ArmTag -Arm $script:Arm -Name $script:ClaimResult.MarkerGroup)['forge-run-state'] | Should -BeExactly $State
            @(Get-Writes -Arm $script:Arm | Where-Object { $_.Method -ceq 'PUT' }).Count | Should -Be 0
        }
        It 'uses the expiry of the last renewal, not the first' {
            [void](Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink { })
            $script:Arm.Call.Clear()
            [void](Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State completed -NowUtc (Get-At 2026 10 25 2 45 0))
            (Get-ArmTag -Arm $script:Arm -Name $script:ClaimResult.MarkerGroup)['forge-expires-utc'] | Should -BeExactly '2026-10-25T03:10:07Z'
        }
        It 'restores the tags after a template PUT replaced them, and keeps a tag that it does not name (a fake ARM that replaces tags on PUT)' {
            $script:Arm = New-FakeArm -ReplaceOnPut
            $script:ClaimResult = Enter-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Window $script:Window -ExecutionName 'exec-b' -NowUtc $script:Claim -SettleSeconds 0
            $script:Arm.TemplatePut($script:ClaimResult.MarkerGroup, @{ 'forge-cell-type' = 'validation-twin' })
            (Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State completed -NowUtc (Get-At 2026 10 25 2 30 0)).Outcome | Should -BeExactly 'merged'
            $tags = Get-ArmTag -Arm $script:Arm -Name $script:ClaimResult.MarkerGroup
            $helper = Get-ForgeRunTag -RunId $script:Window.runId -TtlMinutes 60 -Now $script:Claim -Role 'drill-marker'
            foreach ($key in $helper.Keys) { $tags[$key] | Should -BeExactly $helper[$key] }
            $tags['forge-claimed-by'] | Should -BeExactly 'exec-b'
            $tags['forge-run-state'] | Should -BeExactly 'completed'
            $tags['forge-claimed-utc'] | Should -BeExactly '2026-10-25T02:00:07Z'
            $tags['forge-cell-type'] | Should -BeExactly 'validation-twin'
        }
        It 'is idempotent: a second call leaves the group as the first left it' {
            [void](Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State completed -NowUtc (Get-At 2026 10 25 2 30 0))
            $first = Get-ArmTag -Arm $script:Arm -Name $script:ClaimResult.MarkerGroup
            [void](Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State completed -NowUtc (Get-At 2026 10 25 2 31 0))
            $second = Get-ArmTag -Arm $script:Arm -Name $script:ClaimResult.MarkerGroup
            foreach ($key in $first.Keys) { $second[$key] | Should -BeExactly $first[$key] }
            $second.Count | Should -Be $first.Count
        }
        It 'leaves tags that the driver merged after Stage 1 unchanged (the same values)' {
            $driver = Get-ForgeRunTag -RunId $script:Window.runId -TtlMinutes 60 -Now $script:Claim
            $before = Get-ArmTag -Arm $script:Arm -Name $script:ClaimResult.MarkerGroup
            foreach ($key in $driver.Keys) { $script:Arm.Group[$script:ClaimResult.MarkerGroup].tags[$key] = [string]$driver[$key] }
            [void](Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State completed -NowUtc (Get-At 2026 10 25 2 30 0))
            $after = Get-ArmTag -Arm $script:Arm -Name $script:ClaimResult.MarkerGroup
            foreach ($key in $driver.Keys) { $after[$key] | Should -BeExactly $before[$key] }
        }
        It 'refuses when forge-claimed-by is another execution, when the group carries another run''s drillId and no claim, and when the group is gone' {
            $script:Arm.Group[$script:ClaimResult.MarkerGroup].tags['forge-claimed-by'] = 'exec-z'
            (Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State completed -NowUtc (Get-At 2026 10 25 2 30 0)).Reason | Should -BeExactly 'claimed-by-another'
            $other = Get-ForgeRunTag -RunId (New-Window -ScheduleId 'other-schedule').runId -TtlMinutes 60 -Now $script:Claim
            $script:Arm.TemplatePut($script:ClaimResult.MarkerGroup, $other)
            (Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State completed -NowUtc (Get-At 2026 10 25 2 30 0)).Reason | Should -BeExactly 'another-run'
            [void]$script:Arm.Group.Remove($script:ClaimResult.MarkerGroup)
            (Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State completed -NowUtc (Get-At 2026 10 25 2 30 0)).Reason | Should -BeExactly 'marker-missing'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be 0
        }
        It 'calls with the cleanup context of Get-ScanCleanupContext (a fresh deadline), so that it runs after the deadline of the job' {
            $expired = New-Context -Deadline ([datetime]::UtcNow.AddMinutes(-5))
            [void](Exit-DrillRun -Context $expired -SubscriptionId $script:Sub -Claim $script:ClaimResult -State completed -NowUtc (Get-At 2026 10 25 2 30 0))
            $script:Arm.Call.Count | Should -Be 2
            foreach ($call in $script:Arm.Call) {
                $call.Context.DeadlineUtc | Should -BeGreaterThan ([datetime]::UtcNow.AddMinutes(5))
                $call.Context.WorkspaceResourceId | Should -BeExactly $script:Workspace
            }
            $expired.DeadlineUtc | Should -BeLessThan ([datetime]::UtcNow) -Because 'the context of the caller is not changed'
        }
        It 'sends no heartbeat after it: the state is no longer running' {
            [void](Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State failed -NowUtc (Get-At 2026 10 25 2 30 0))
            (Send-DrillHeartbeat -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -NowUtc (Get-At 2026 10 25 2 40 0) -EventSink { }).Outcome | Should -BeExactly 'not-running'
        }
        It 'writes nothing under -WhatIf, returns unavailable when the write fails, and refuses a state that is not completed or failed' {
            (Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State completed -NowUtc (Get-At 2026 10 25 2 30 0) -WhatIf).Outcome | Should -BeExactly 'what-if'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be 0
            $script:Arm.FailOn['PATCH *'] = 500
            (Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State completed -NowUtc (Get-At 2026 10 25 2 30 0)).Outcome | Should -BeExactly 'unavailable'
            (Get-Failure { Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State 'Completed' }) | Should -Not -BeNullOrEmpty
            (Get-Failure { Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State 'running' }) | Should -Not -BeNullOrEmpty
        }
        It 'refuses to run before any call when the twin group would be the source group' {
            $script:ClaimResult.SourceCellRg = $script:ClaimResult.MarkerGroup
            $script:Arm.Call.Clear()
            (Get-Failure { Exit-DrillRun -Context (New-Context) -SubscriptionId $script:Sub -Claim $script:ClaimResult -State completed -NowUtc (Get-At 2026 10 25 2 30 0) }) | Should -Not -BeNullOrEmpty
            $script:Arm.Call.Count | Should -Be 0
        }
    }

    Describe 'the helpers of the two job scripts' {
        BeforeAll {
            $script:Temp = Join-Path ([System.IO.Path]::GetTempPath()) ('drill-s2-helpers-' + [guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $script:Temp -Force
            $script:Wide = Join-Path $script:Temp 'wide.ps1'
            $script:Narrow = Join-Path $script:Temp 'narrow.ps1'
            [System.IO.File]::WriteAllText($script:Wide, "[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]`r`nparam([string]`$SubscriptionId, [string]`$Region, [string]`$SourceCellRg, [string]`$TwinRg, [string]`$RunId, [int]`$TtlMinutes, [string]`$StageProfilePath, [string]`$RestoreMode, [string]`$ArtifactsDir, [string]`$WorkspaceResourceId)`r`n")
            [System.IO.File]::WriteAllText($script:Narrow, "[CmdletBinding()]`r`nparam([string]`$SubscriptionId, [string]`$Region, [string]`$SourceCellRg, [string]`$TwinRg, [string]`$RunId, [int]`$TtlMinutes)`r`n")
            # A copy below a folder: the names with a path separator then name a script that exists, so only the rule of the plain file name refuses them.
            $null = New-Item -ItemType Directory -Path (Join-Path $script:Temp 'sub') -Force
            Copy-Item -LiteralPath $script:Wide -Destination (Join-Path $script:Temp 'sub' 'wide.ps1')
            function New-FakeProcess {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
                [CmdletBinding()]
                param([int]$RunningFor, [int]$ExitCode = 0)
                $process = [pscustomobject]@{ Wait = [System.Collections.Generic.List[int]]::new(); Remaining = $RunningFor; ExitCode = $ExitCode }
                Add-Member -InputObject $process -MemberType ScriptMethod -Name WaitForExit -Value {
                    param([int]$Milliseconds)
                    $this.Wait.Add($Milliseconds)
                    if ($this.Remaining -gt 0) { $this.Remaining--; return $false }
                    $true
                }
                $process
            }
            function Get-ChildArgument {
                [CmdletBinding()]
                param([string]$DrillName = 'wide.ps1', [string]$StageProfile, [string]$Mode, [string]$Artifacts, [string]$WorkspaceId)
                New-DrillChildArgument -ScriptRoot $script:Temp -DrillScript $DrillName -SubscriptionId $script:Sub -Region 'westus' -SourceCellRg 'rg-source' -TwinRg 'rg-forge-dt-dr-20261025-62a956fd' -RunId 'dr-20261025-62a956fd' -TtlMinutes 90 `
                    -StageProfilePath $StageProfile -RestoreMode $Mode -ArtifactsDir $Artifacts -WorkspaceResourceId $WorkspaceId
            }
        }
        AfterAll {
            Remove-Item -LiteralPath $script:Temp -Recurse -Force -ErrorAction SilentlyContinue
        }

        Context 'Get-DrillSetting' {
            BeforeEach { Remove-Item -Path 'Env:FORGE_TEST_SETTING_14C2' -ErrorAction SilentlyContinue }
            AfterEach { Remove-Item -Path 'Env:FORGE_TEST_SETTING_14C2' -ErrorAction SilentlyContinue }
            It 'returns the parameter when it was given (even an empty text), else the trimmed variable, else the default' {
                $env:FORGE_TEST_SETTING_14C2 = '  from-env  '
                Get-DrillSetting -Given $true -Value 'param' -Variable 'FORGE_TEST_SETTING_14C2' -Default 'd' | Should -BeExactly 'param'
                Get-DrillSetting -Given $true -Value '' -Variable 'FORGE_TEST_SETTING_14C2' -Default 'd' | Should -BeExactly ''
                Get-DrillSetting -Given $false -Value 'param' -Variable 'FORGE_TEST_SETTING_14C2' -Default 'd' | Should -BeExactly 'from-env'
                $env:FORGE_TEST_SETTING_14C2 = '   '
                Get-DrillSetting -Given $false -Value $null -Variable 'FORGE_TEST_SETTING_14C2' -Default 'd' | Should -BeExactly 'd'
                Remove-Item -Path 'Env:FORGE_TEST_SETTING_14C2'
                Get-DrillSetting -Given $false -Value $null -Variable 'FORGE_TEST_SETTING_14C2' -Default 7 | Should -Be 7
                ($null -eq (Get-DrillSetting -Given $false -Value $null -Variable 'FORGE_TEST_SETTING_14C2' -Default $null)) | Should -BeTrue
            }
        }

        Context 'Get-DrillJobIdPart' {
            It 'splits the resource id of a Container Apps job into its subscription, group and name' {
                $part = Get-DrillJobIdPart -RunnerJobId $script:JobId
                $part.SubscriptionId | Should -BeExactly $script:Sub
                $part.Group | Should -BeExactly 'rg-forge-lc'
                $part.Job | Should -BeExactly 'ca-forge-lc-runner-dev-westus'
            }
            It 'refuses <Case> with the reason job-id' -ForEach @(
                @{ Case = 'an empty text'; Id = '' }
                @{ Case = 'a subscription that is not a GUID'; Id = '/subscriptions/x/resourceGroups/rg/providers/Microsoft.App/jobs/j' }
                @{ Case = 'a container app'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.App/containerApps/a' }
                @{ Case = 'a path below the job'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.App/jobs/j/start' }
                @{ Case = 'a trailing slash'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.App/jobs/j/' }
            ) {
                (Get-Failure { Get-DrillJobIdPart -RunnerJobId $Id }).Exception.Reason | Should -BeExactly 'job-id'
            }
        }

        Context 'ConvertFrom-DrillTarget and New-DrillRunWindow' {
            It 'reads the launch fields, with a budget that is absent as null' {
                $target = ConvertFrom-DrillTarget -Json '{"customerId":"contoso-demo","cellId":"weekly-validation","region":"westus","sourceCellRg":"rg-source","ttlMinutes":480}'
                ($target.PSObject.Properties.Name -join ',') | Should -BeExactly 'customerId,cellId,region,sourceCellRg,ttlMinutes,budgetUsd'
                $target.ttlMinutes | Should -Be 480
                ($null -eq $target.budgetUsd) | Should -BeTrue
                (ConvertFrom-DrillTarget -Json '{"customerId":"c","cellId":"c","region":"westus","sourceCellRg":"rg-s","ttlMinutes":30,"budgetUsd":0.5}').budgetUsd | Should -Be 0.5
            }
            It 'refuses <Case> with the reason target-invalid' -ForEach @(
                @{ Case = 'an empty text'; Json = '' }
                @{ Case = 'text that is not JSON'; Json = 'x' }
                @{ Case = 'a list'; Json = '[1]' }
                @{ Case = 'a member that is not a launch field (an address)'; Json = '{"customerId":"c","cellId":"c","region":"westus","sourceCellRg":"rg-s","ttlMinutes":30,"notifyOnFailure":["a"]}' }
                @{ Case = 'a region in capital letters'; Json = '{"customerId":"c","cellId":"c","region":"WestUS","sourceCellRg":"rg-s","ttlMinutes":30}' }
                @{ Case = 'a customer id with a space'; Json = '{"customerId":"c d","cellId":"c","region":"westus","sourceCellRg":"rg-s","ttlMinutes":30}' }
                @{ Case = 'a missing source group'; Json = '{"customerId":"c","cellId":"c","region":"westus","ttlMinutes":30}' }
                @{ Case = 'a time to live of 29'; Json = '{"customerId":"c","cellId":"c","region":"westus","sourceCellRg":"rg-s","ttlMinutes":29}' }
                @{ Case = 'a time to live of 1441'; Json = '{"customerId":"c","cellId":"c","region":"westus","sourceCellRg":"rg-s","ttlMinutes":1441}' }
                @{ Case = 'a time to live with a fraction'; Json = '{"customerId":"c","cellId":"c","region":"westus","sourceCellRg":"rg-s","ttlMinutes":30.5}' }
                @{ Case = 'a budget of 0'; Json = '{"customerId":"c","cellId":"c","region":"westus","sourceCellRg":"rg-s","ttlMinutes":30,"budgetUsd":0}' }
                @{ Case = 'a budget that is text'; Json = '{"customerId":"c","cellId":"c","region":"westus","sourceCellRg":"rg-s","ttlMinutes":30,"budgetUsd":"5"}' }
            ) {
                (Get-Failure { ConvertFrom-DrillTarget -Json $Json }).Exception.Reason | Should -BeExactly 'target-invalid'
            }
            It 'builds the window of a runner, and refuses a run id that is not the run id of the schedule id and the window start' {
                $reference = New-Window
                $json = '{"customerId":"contoso-demo","cellId":"weekly-validation","region":"westus","sourceCellRg":"rg-source","ttlMinutes":480,"budgetUsd":250.5}'
                $window = New-DrillRunWindow -RunId $reference.runId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-25T02:00:00Z' -TargetJson $json
                ($window.PSObject.Properties.Name -join ',') | Should -BeExactly 'scheduleId,customerId,cellId,windowStartUtc,runId,ttlMinutes,budgetUsd,region,sourceCellRg,origin'
                $window.origin | Should -BeExactly 'schedule'
                $window.budgetUsd | Should -Be 250.5
                (Get-Failure { New-DrillRunWindow -RunId 'dr-20261025-00000000' -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-25T02:00:00Z' -TargetJson $json }).Exception.Reason | Should -BeExactly 'run-id-mismatch'
                (Get-Failure { New-DrillRunWindow -RunId $reference.runId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-25T02:00:00Z' -TargetJson '{}' }).Exception.Reason | Should -BeExactly 'target-invalid'
            }
        }

        Context 'New-DrillChildArgument' {
            It 'builds the argument list of the driver call and ends it with -Confirm:$false' {
                $list = Get-ChildArgument -Artifacts 'artifacts-here' -WorkspaceId $script:Workspace -StageProfile 'profile.json' -Mode 'provider'
                $list[0..3] | Should -Be @('-NoProfile', '-NonInteractive', '-File', (Join-Path $script:Temp 'wide.ps1'))
                $list[4..15] | Should -Be @('-SubscriptionId', $script:Sub, '-Region', 'westus', '-SourceCellRg', 'rg-source', '-TwinRg', 'rg-forge-dt-dr-20261025-62a956fd', '-RunId', 'dr-20261025-62a956fd', '-TtlMinutes', '90')
                $list[16..($list.Count - 2)] | Should -Be @('-StageProfilePath', 'profile.json', '-RestoreMode', 'provider', '-ArtifactsDir', 'artifacts-here', '-WorkspaceResourceId', $script:Workspace)
                $list[-1] | Should -BeExactly '-Confirm:$false'
            }
            It 'adds only the optional parameters that have a value, and ends with -Confirm:$false then too' {
                $list = Get-ChildArgument
                $list.Count | Should -Be 17
                $list[-1] | Should -BeExactly '-Confirm:$false'
                ($list -join ' ') | Should -Not -Match '-StageProfilePath|-RestoreMode|-ArtifactsDir|-WorkspaceResourceId'
            }
            It 'never passes a parameter that the drill script does not declare (syntax tree), and still ends with -Confirm:$false' {
                $list = Get-ChildArgument -DrillName 'narrow.ps1' -Artifacts 'a' -WorkspaceId $script:Workspace -StageProfile 'p' -Mode 'provider'
                ($list -join ' ') | Should -Not -Match '-StageProfilePath|-RestoreMode|-ArtifactsDir|-WorkspaceResourceId'
                $list[-1] | Should -BeExactly '-Confirm:$false'
            }
            It 'refuses a drill script that is <Case>, with the reason arguments' -ForEach @(
                @{ Case = 'a path with a backslash'; Drill = 'sub\wide.ps1' }
                @{ Case = 'a path with a slash'; Drill = 'sub/wide.ps1' }
                @{ Case = 'a dot segment'; Drill = '..\wide.ps1' }
                @{ Case = 'a name with two dots'; Drill = 'wide..ps1' }
                @{ Case = 'a drive'; Drill = 'C:\wide.ps1' }
                @{ Case = 'an absolute path'; Drill = '/tmp/wide.ps1' }
                @{ Case = 'a name that is not a script'; Drill = 'wide.txt' }
                @{ Case = 'a name with a space'; Drill = 'wide .ps1' }
                @{ Case = 'a script that is not there'; Drill = 'missing.ps1' }
            ) {
                (Get-Failure { Get-ChildArgument -DrillName $Drill }).Exception.Reason | Should -BeExactly 'arguments'
            }
            It 'refuses an empty drill script name' {
                (Get-Failure { Get-ChildArgument -DrillName '' }) | Should -Not -BeNullOrEmpty
            }
        }

        Context 'Get-DrillVerdict' {
            It 'reads the verdict <Json> as <Overall> with the score <Score>' -ForEach @(
                @{ Json = '{"overallResult":"pass","overall":90}'; Overall = 'pass'; Score = '90' }
                @{ Json = '{"overallResult":"partial","overall":55.5}'; Overall = 'partial'; Score = '55.5' }
                @{ Json = '{"overallResult":"fail","overall":10}'; Overall = 'fail'; Score = '10' }
                @{ Json = '{"overallResult":"error"}'; Overall = 'error'; Score = 'none' }
                @{ Json = '{"OverallResult":"PASS"}'; Overall = 'pass'; Score = 'none' }
                @{ Json = '{"overallResult":"great","overall":90}'; Overall = 'error'; Score = '90' }
                @{ Json = '{"overallResult":true}'; Overall = 'error'; Score = 'none' }
                @{ Json = '{"overallResult":"fail","pass":true}'; Overall = 'fail'; Score = 'none' }
                @{ Json = '{"pass":true}'; Overall = 'pass'; Score = 'none' }
                @{ Json = '{"pass":false,"overall":12}'; Overall = 'fail'; Score = '12' }
                @{ Json = '{"pass":"yes"}'; Overall = 'error'; Score = 'none' }
                @{ Json = '{"overall":"90"}'; Overall = 'error'; Score = 'none' }
                @{ Json = '{}'; Overall = 'error'; Score = 'none' }
                @{ Json = '[]'; Overall = 'error'; Score = 'none' }
                @{ Json = 'not json'; Overall = 'error'; Score = 'none' }
                @{ Json = ''; Overall = 'error'; Score = 'none' }
            ) {
                $verdict = Get-DrillVerdict -Json $Json
                $verdict.Overall | Should -BeExactly $Overall
                if ($Score -ceq 'none') { ($null -eq $verdict.Score) | Should -BeTrue } else { $verdict.Score | Should -Be ([double]$Score) }
            }
            It 'reads no file as error (the text is null)' {
                (Get-DrillVerdict -Json $null).Overall | Should -BeExactly 'error'
            }
        }

        Context 'Wait-DrillProcess' {
            It 'beats after every slice in which the process was still running and stops the moment it has exited, with no beat after the exit' {
                $process = New-FakeProcess -RunningFor 3 -ExitCode 7
                $script:Beat = [System.Collections.Generic.List[int]]::new()
                $result = Wait-DrillProcess -Process $process -SliceSeconds 1.2 -Beat { $script:Beat.Add($args.Count) }
                $result.Beats | Should -Be 3
                $result.Failures | Should -Be 0
                $result.ExitCode | Should -Be 7
                $process.Wait.Count | Should -Be 4
                @($process.Wait | Select-Object -Unique) | Should -Be @(1200)
                $script:Beat.Count | Should -Be 3
                @($script:Beat | Select-Object -Unique) | Should -Be @(0) -Because 'the beat is called with no argument'
            }
            It 'sends no beat for a process that has already exited' {
                $script:Beat = [System.Collections.Generic.List[int]]::new()
                (Wait-DrillProcess -Process (New-FakeProcess -RunningFor 0) -SliceSeconds 600 -Beat { $script:Beat.Add(1) }).Beats | Should -Be 0
                $script:Beat.Count | Should -Be 0
            }
            It 'counts a beat that throws and goes on: a heartbeat that cannot be sent never kills the drill' {
                $result = Wait-DrillProcess -Process (New-FakeProcess -RunningFor 2) -SliceSeconds 1 -Beat { throw 'boom' }
                $result.Beats | Should -Be 2
                $result.Failures | Should -Be 2
            }
            It 'refuses a slice shorter than a millisecond' {
                (Get-Failure { Wait-DrillProcess -Process (New-FakeProcess -RunningFor 0) -SliceSeconds 0.0001 -Beat { } }) | Should -Not -BeNullOrEmpty
            }
        }
    }

    Describe 'Invoke-DrillScheduler.ps1, run in this process over the fake ARM' {
        BeforeAll {
            $script:DispatcherPath = Join-Path $script:Root 'src' 'scripts' 'dr-pipeline' 'Invoke-DrillScheduler.ps1'
            $script:FixtureRoot = Join-Path $script:Root 'tests' 'drill-lifecycle' 'fixtures' 'schedule'
            $script:DispatchTemp = Join-Path ([System.IO.Path]::GetTempPath()) ('drill-s2-dispatch-' + [guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $script:DispatchTemp -Force
            function Get-ScheduleManifest {
                [CmdletBinding()]
                param([string]$Name)
                ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot ($Name + '.json'))))
            }
            function Invoke-Dispatcher {
                # Runs the script in this process: an exit code is read from $LASTEXITCODE, the events come through -EventSink and the environment is set from -EnvironmentValue for the run only.
                [CmdletBinding()]
                param([hashtable]$Argument = @{}, [string]$SchedulesText = $script:ScheduleText, [hashtable]$EnvironmentValue = @{}, [string[]]$Without = @())
                $lines = [System.Collections.Generic.List[string]]::new()
                $arguments = @{ RunnerJobId = $script:JobId; NowUtc = $script:Tick; AdmissionCheck = @(); EventSink = { param($line) $lines.Add($line) }.GetNewClosure() }
                foreach ($key in $Argument.Keys) { $arguments[$key] = $Argument[$key] }
                foreach ($key in $Without) { $arguments.Remove($key) }
                $values = @{ FORGE_SCHEDULES = $SchedulesText }
                foreach ($key in $EnvironmentValue.Keys) { $values[$key] = $EnvironmentValue[$key] }
                $saved = @{}
                foreach ($key in $values.Keys) { $saved[$key] = [System.Environment]::GetEnvironmentVariable($key); [System.Environment]::SetEnvironmentVariable($key, $values[$key]) }
                try {
                    Set-Variable -Name LASTEXITCODE -Scope Global -Value -1
                    & $script:DispatcherPath @arguments
                    $exit = $LASTEXITCODE
                }
                finally { foreach ($key in $saved.Keys) { if ($null -eq $saved[$key]) { [System.Environment]::SetEnvironmentVariable($key, [NullString]::Value) } else { [System.Environment]::SetEnvironmentVariable($key, $saved[$key]) } } }
                [pscustomobject]@{ Exit = $exit; Line = @($lines); Event = @($lines | ForEach-Object { ConvertFrom-Json -InputObject $_ }) }
            }
            $script:ScheduleText = Export-DrillSchedules -Manifest @((Get-ScheduleManifest 'valid-cron'), (Get-ScheduleManifest 'valid-frequency')) -AsJson
            $script:Tick = Get-At 2026 10 26 3 35 0
            $script:WeeklyWindow = [pscustomobject]@{ scheduleId = 'weekly-validation'; windowStartUtc = '2026-10-26T03:30:00Z'; runId = (Get-DrillRunId -ScheduleId 'weekly-validation' -WindowStartUtc '2026-10-26T03:30:00Z') }
        }
        AfterAll {
            Remove-Item -LiteralPath $script:DispatchTemp -Recurse -Force -ErrorAction SilentlyContinue
        }

        It 'starts the runner for the open window, writes drill.started and then schedule.tick, and writes nothing but the start: no tag and no group' {
            $run = Invoke-Dispatcher
            $run.Exit | Should -Be 0
            @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.started', 'schedule.tick')
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 1
            @(Get-Writes -Arm $script:Arm).Count | Should -Be 1 -Because 'the dispatcher never claims a window and writes no tag and no group'
            $started = $run.Event[0]
            $started.origin | Should -BeExactly 'dispatcher'
            $started.runId | Should -BeExactly $script:WeeklyWindow.runId
            $started.scheduleId | Should -BeExactly 'weekly-validation'
            $started.sourceCellRg | Should -BeExactly 'rg-forge-demo-source'
            $started.twinSubscriptionId | Should -BeExactly $script:Sub
            $started.twinResourceGroup | Should -BeExactly "rg-forge-dt-$($script:WeeklyWindow.runId)"
            @($started.protectedScopes) | Should -Be @('rg-forge-demo-source')
            @($started.PSObject.Properties.Name) | Should -Not -Contain 'claimedUtc'
            $run.Line[0] | Should -Match '"windowStartUtc":"2026-10-26T03:30:00Z"'
        }
        It 'writes the schedule.tick with the counts and the time of the tick, and the interval that the job runs at' {
            $run = Invoke-Dispatcher
            $tick = $run.Event[-1]
            $tick.type | Should -BeExactly 'schedule.tick'
            $tick.severity | Should -BeExactly 'info'
            ($tick.schedules, $tick.windows, $tick.started, $tick.skipped, $tick.held, $tick.tickMinutes) -join ',' | Should -BeExactly '2,1,1,0,0,15' -Because ($run.Line -join ' | ')
            $run.Line[-1] | Should -Match '"nowUtc":"2026-10-26T03:35:00Z"'
            (Invoke-Dispatcher -Argument @{ TickMinutes = 5 }).Event[-1].tickMinutes | Should -Be 5
        }
        It 'writes drill.skipped duplicate-trigger (information) for a window whose marker group is there, starts nothing, and counts it' {
            [void](Add-ArmGroup -Arm $script:Arm -Window ([pscustomobject]@{ runId = $script:WeeklyWindow.runId; windowStartUtc = '2026-10-26T03:30:00Z'; customerId = 'contoso-demo' }))
            $run = Invoke-Dispatcher
            $run.Exit | Should -Be 0
            @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.skipped', 'schedule.tick')
            $run.Event[0].reason | Should -BeExactly 'duplicate-trigger'
            $run.Event[0].severity | Should -BeExactly 'info'
            $run.Event[0].runId | Should -BeExactly $script:WeeklyWindow.runId
            $run.Event[0].scheduleId | Should -BeExactly 'weekly-validation'
            $run.Event[1].skipped | Should -Be 1
            $run.Event[1].started | Should -Be 0
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
        }
        It 'writes admission.held (warning) with the reason of the check for a window that an admission check holds, and starts nothing' {
            $run = Invoke-Dispatcher -Argument @{ AdmissionCheck = @({ [pscustomobject]@{ id = 'b'; decision = 'block'; reason = 'customer-limit' } }) }
            @($run.Event | ForEach-Object { $_.type }) | Should -Be @('admission.held', 'schedule.tick')
            $run.Event[0].reason | Should -BeExactly 'customer-limit'
            $run.Event[0].severity | Should -BeExactly 'warning'
            $run.Event[1].held | Should -Be 1
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
        }
        It 'starts nothing under -WhatIf: drill.skipped what-if and no drill.started' {
            $run = Invoke-Dispatcher -Argument @{ WhatIf = $true }
            $run.Exit | Should -Be 0
            @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.skipped', 'schedule.tick')
            $run.Event[0].reason | Should -BeExactly 'what-if'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
        }
        It 'writes drill.skipped claim-failed (warning) when the marker read fails, exits 0, and starts nothing' {
            $script:Arm.FailOn['GET *resourcegroups*'] = 500
            $run = Invoke-Dispatcher
            $run.Exit | Should -Be 0
            $run.Event[0].reason | Should -BeExactly 'claim-failed'
            $run.Event[0].severity | Should -BeExactly 'warning'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
            $run.Event[-1].type | Should -BeExactly 'schedule.tick'
        }
        It 'writes drill.skipped for a schedule that was skipped (the reason, the schedule id and the key), on every tick, and goes on with the others' {
            $manifest = Get-ScheduleManifest 'valid-cron'
            Add-Member -InputObject $manifest.spec.schedule -NotePropertyName 'extraKey' -NotePropertyValue 1
            $text = Export-DrillSchedules -Manifest @($manifest, (Get-ScheduleManifest 'valid-frequency')) -AsJson
            $run = Invoke-Dispatcher -SchedulesText $text
            $run.Exit | Should -Be 0
            @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.skipped', 'schedule.tick')
            $run.Event[0].reason | Should -BeExactly 'unsupported-schedule-key'
            $run.Event[0].scheduleId | Should -BeExactly 'weekly-validation'
            $run.Event[0].key | Should -BeExactly 'extraKey'
            $run.Event[0].severity | Should -BeExactly 'warning'
            ($run.Event[1].schedules, $run.Event[1].windows, $run.Event[1].skipped) -join ',' | Should -BeExactly '1,0,1'
        }
        It 'writes the schedule.tick even when there is no schedule, and makes no Azure call' {
            foreach ($text in @('', '{}', '{"schedules":[]}')) {
                $script:Arm.Call.Clear()
                $run = Invoke-Dispatcher -SchedulesText $text
                $run.Exit | Should -Be 0
                @($run.Event | ForEach-Object { $_.type }) | Should -Be @('schedule.tick')
                ($run.Event[0].schedules, $run.Event[0].windows) -join ',' | Should -BeExactly '0,0'
                $script:Arm.Call.Count | Should -Be 0
            }
        }
        It 'reads the runner job id, the start window and the schedules from the environment, and the schedules from -SchedulesPath' {
            $run = Invoke-Dispatcher -Without @('RunnerJobId') -EnvironmentValue @{ FORGE_RUNNER_JOB_ID = $script:JobId; FORGE_START_WINDOW_MINUTES = '30' }
            $run.Event[0].type | Should -BeExactly 'drill.started'
            $late = Invoke-Dispatcher -Without @('RunnerJobId') -Argument @{ NowUtc = (Get-At 2026 10 26 4 5 0) } -EnvironmentValue @{ FORGE_RUNNER_JOB_ID = $script:JobId; FORGE_START_WINDOW_MINUTES = '30' }
            @($late.Event | ForEach-Object { $_.type }) | Should -Be @('schedule.tick') -Because 'the window began 35 minutes ago and the start window is 30'
            $path = Join-Path $script:DispatchTemp 'schedules.json'
            [System.IO.File]::WriteAllText($path, $script:ScheduleText)
            (Invoke-Dispatcher -SchedulesText '' -Argument @{ SchedulesPath = $path }).Event[0].type | Should -BeExactly 'drill.started'
            (Invoke-Dispatcher -Argument @{ StartWindowMinutes = 120 } -EnvironmentValue @{ FORGE_START_WINDOW_MINUTES = 'x' }).Exit | Should -Be 0 -Because 'a parameter wins over the variable'
        }
        It 'treats a local time as the instant it is, and the window of -StartWindowMinutes as both ends included' {
            (Invoke-Dispatcher -Argument @{ NowUtc = $script:Tick.ToLocalTime() }).Event[0].type | Should -BeExactly 'drill.started'
            (Invoke-Dispatcher -Argument @{ NowUtc = (Get-At 2026 10 26 4 0 0); StartWindowMinutes = 30 }).Event[0].type | Should -BeExactly 'drill.started'
            @((Invoke-Dispatcher -Argument @{ NowUtc = (Get-At 2026 10 26 4 0 1); StartWindowMinutes = 30 }).Event | ForEach-Object { $_.type }) | Should -Be @('schedule.tick')
        }
        It 'passes the workspace and the protected groups of the environment on: the call context and the protected scopes of drill.started' {
            $run = Invoke-Dispatcher -EnvironmentValue @{ FORGE_WORKSPACE_RESOURCE_ID = $script:Workspace; FORGE_PROTECTED_RGS = 'rg-custom-one, rg-custom-two' }
            @($run.Event[0].protectedScopes) | Should -Be @('rg-forge-demo-source', 'rg-custom-one', 'rg-custom-two')
            foreach ($call in $script:Arm.Call) { $call.Context.WorkspaceResourceId | Should -BeExactly $script:Workspace; $call.Context.SubscriptionId | Should -BeExactly $script:Sub }
        }
        It 'sets the deadline of the Azure calls 30 minutes after the start of the job' {
            [void](Invoke-Dispatcher)
            $deadline = $script:Arm.Call[0].Context.DeadlineUtc
            $deadline | Should -BeGreaterThan ([datetime]::UtcNow.AddMinutes(25))
            $deadline | Should -BeLessThan ([datetime]::UtcNow.AddMinutes(31))
        }
        It 'exits 1 with no event for <Case>: the schedule.tick is the heartbeat of a run that worked' -ForEach @(
            @{ Case = 'a missing runner job id'; Without = @('RunnerJobId'); Setting = @{}; Extra = @{} }
            @{ Case = 'a runner job id that is not a job'; Without = @(); Setting = @{}; Extra = @{ RunnerJobId = '/subscriptions/x' } }
            @{ Case = 'a time that has no kind'; Without = @(); Setting = @{}; Extra = @{ NowUtc = [datetime]::new(2026, 10, 26, 3, 35, 0, [System.DateTimeKind]::Unspecified) } }
            @{ Case = 'a start window of 0'; Without = @(); Setting = @{ FORGE_START_WINDOW_MINUTES = '0' }; Extra = @{} }
            @{ Case = 'a start window that is text'; Without = @(); Setting = @{ FORGE_START_WINDOW_MINUTES = 'abc' }; Extra = @{} }
            @{ Case = 'a start window of 1441'; Without = @(); Setting = @{ FORGE_START_WINDOW_MINUTES = '1441' }; Extra = @{} }
            @{ Case = 'a workspace id that is not a workspace'; Without = @(); Setting = @{ FORGE_WORKSPACE_RESOURCE_ID = 'x' }; Extra = @{} }
            @{ Case = 'a schedules text that is not JSON'; Without = @(); Setting = @{ FORGE_SCHEDULES = 'not json' }; Extra = @{} }
            @{ Case = 'a schedules file that is not there'; Without = @(); Setting = @{}; Extra = @{ SchedulesPath = 'nowhere-14c2.json' } }
        ) {
            $run = Invoke-Dispatcher -Without $Without -Argument $Extra -EnvironmentValue $Setting
            $run.Exit | Should -Be 1
            $run.Line.Count | Should -Be 0
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
        }
        It 'never runs the drill driver: no command, no string and no variable of the script names it' {
            $tokens = $null
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:DispatcherPath, [ref]$tokens, [ref]$errors)
            @($errors).Count | Should -Be 0
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -match 'DrDrill|ScheduledDrill' }, $true)).Count | Should -Be 0
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -match 'DrDrill|ScheduledDrill|Enter-DrillRun|Exit-DrillRun|Send-DrillHeartbeat' }, $true)).Count | Should -Be 0
        }
        It 'runs as a script of its own (pwsh -File): the events on the standard output, exit 0, and exit 1 with one line on the error stream when it fails' {
            $pwsh = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
            $standardError = Join-Path $script:DispatchTemp 'dispatcher-stderr.txt'
            $saved = @{ FORGE_SCHEDULES = $env:FORGE_SCHEDULES; FORGE_RUNNER_JOB_ID = $env:FORGE_RUNNER_JOB_ID }
            try {
                $env:FORGE_SCHEDULES = ''
                $env:FORGE_RUNNER_JOB_ID = $script:JobId
                $output = @(& $pwsh -NoProfile -NonInteractive -File $script:DispatcherPath -NowUtc '2026-10-26T03:35:00Z' 2>$standardError)
                $exit = $LASTEXITCODE
                $env:FORGE_RUNNER_JOB_ID = ''
                $failed = @(& $pwsh -NoProfile -NonInteractive -File $script:DispatcherPath 2>$standardError)
                $failedExit = $LASTEXITCODE
            }
            finally { $env:FORGE_SCHEDULES = $saved.FORGE_SCHEDULES; $env:FORGE_RUNNER_JOB_ID = $saved.FORGE_RUNNER_JOB_ID }
            $exit | Should -Be 0
            $output.Count | Should -Be 1
            $output[0] | Should -Match '^\{"schema":"forge\.lifecycle/1","type":"schedule\.tick","severity":"info","held":0,"nowUtc":"2026-10-26T03:35:00Z","schedules":0,"skipped":0,"started":0,"tickMinutes":15,"windows":0\}$'
            $failedExit | Should -Be 1
            $failed.Count | Should -Be 0
            @(Get-Content -LiteralPath $standardError).Count | Should -Be 1
            (Get-Content -LiteralPath $standardError -Raw) | Should -Match '^Invoke-DrillScheduler failed: The runner job id is missing'
        }
    }

    Describe 'Invoke-ScheduledDrill.ps1, run in this process over the fake ARM and a stand-in drill script' {
        BeforeAll {
            $script:RunnerPath = Join-Path $script:Root 'src' 'scripts' 'dr-pipeline' 'Invoke-ScheduledDrill.ps1'
            $script:RunTemp = Join-Path ([System.IO.Path]::GetTempPath()) ('drill-s2-runner-' + [guid]::NewGuid().ToString('N'))
            $script:Ready = Join-Path $script:RunTemp 'ready'
            $script:NotReady = Join-Path $script:RunTemp 'notready'
            $script:Out = Join-Path $script:RunTemp 'out'
            foreach ($folder in @($script:Ready, $script:NotReady, $script:Out)) { $null = New-Item -ItemType Directory -Path $folder -Force }
            # The stand-in records what it was called with, sleeps, writes the result that the test names and exits with the code that the test names; it never touches Azure.
            $standIn = @'
#Requires -Version 7.4
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$Region,
    [Parameter(Mandatory)][string]$SourceCellRg,
    [Parameter(Mandatory)][string]$TwinRg,
    [string]$RunId,
    [int]$TtlMinutes = 480,
    [string]$StageProfilePath,
    [string]$RestoreMode,
    [string]$ArtifactsDir,
    [string]$WorkspaceResourceId
)
$values = [ordered]@{}
foreach ($key in $PSBoundParameters.Keys) { $values[$key] = "$($PSBoundParameters[$key])" }
$record = [ordered]@{ names = @($PSBoundParameters.Keys); values = $values; confirmPreference = "$ConfirmPreference" }
[System.IO.File]::WriteAllText((Join-Path $env:STANDIN_OUT 'args.json'), (ConvertTo-Json -InputObject $record -Depth 4))
if ($env:STANDIN_SLEEP) { Start-Sleep -Seconds ([double]$env:STANDIN_SLEEP) }
if ($env:STANDIN_RESULT) { [System.IO.File]::WriteAllText((Join-Path $env:STANDIN_OUT 'stage-6-result.json'), $env:STANDIN_RESULT) }
exit ([int]$env:STANDIN_EXIT)
'@
            $narrow = $standIn.Replace("    [string]`$StageProfilePath,`r`n    [string]`$RestoreMode,`r`n    [string]`$ArtifactsDir,`r`n    [string]`$WorkspaceResourceId`r`n", '').Replace("    [string]`$StageProfilePath,`n    [string]`$RestoreMode,`n    [string]`$ArtifactsDir,`n    [string]`$WorkspaceResourceId`n", '').Replace("[int]`$TtlMinutes = 480,", '[int]$TtlMinutes = 480')
            foreach ($folder in @($script:Ready, $script:NotReady)) {
                [System.IO.File]::WriteAllText((Join-Path $folder 'stand-in.ps1'), $standIn)
                [System.IO.File]::WriteAllText((Join-Path $folder 'narrow.ps1'), $narrow)
                [System.IO.File]::WriteAllText((Join-Path $folder 'Invoke-DrDrill.ps1'), $standIn)
                foreach ($stage in @('stage-2-restore.ps1', 'stage-3-integrity.ps1', 'stage-4-security-scan.ps1', 'stage-5-functional.ps1')) {
                    $takesCellType = ($folder -ceq $script:Ready) -or ($stage -cne 'stage-3-integrity.ps1')
                    [System.IO.File]::WriteAllText((Join-Path $folder $stage), $(if ($takesCellType) { 'param([string]$CellType)' } else { 'param([string]$Other)' }))
                }
            }
            $script:Marker = Get-DrillTwinGroupName -RunId (New-Window).runId
            # A copy below a folder: the names with a path separator then name a script that exists, so only the rule of the plain file name refuses them.
            $null = New-Item -ItemType Directory -Path (Join-Path $script:Ready 'sub') -Force
            [System.IO.File]::WriteAllText((Join-Path $script:Ready 'sub' 'stand-in.ps1'), $standIn)
            function Get-StandInRecord {
                [CmdletBinding()]
                param()
                ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:Out 'args.json')))
            }
            function Invoke-Runner {
                # Runs the script in this process with the stand-in as the drill script; the variables of the stand-in and -EnvironmentValue are set for the run only.
                [CmdletBinding()]
                param([hashtable]$Argument = @{}, [string[]]$Without = @(), [hashtable]$EnvironmentValue = @{}, [string]$Execution = 'exec-a', [string]$Result = '', [string]$Sleep = '', [string]$ChildExit = '0')
                $lines = [System.Collections.Generic.List[string]]::new()
                $window = New-Window
                $target = ConvertTo-Json -Compress -InputObject ([ordered]@{ customerId = 'contoso-demo'; cellId = 'weekly-validation'; region = 'westus'; sourceCellRg = 'rg-source'; ttlMinutes = 480 })
                $arguments = @{
                    SubscriptionId = $script:Sub; ExecutionName = $Execution; RunId = $window.runId; ScheduleId = $window.scheduleId; WindowStartUtc = $window.windowStartUtc; TargetJson = $target
                    HeartbeatMinutes = 10; MaxRunMinutes = 300; SettleSeconds = 0; ArtifactsDir = $script:Out; DrillScript = 'stand-in.ps1'; DrillScriptRoot = $script:Ready; PostDrillHook = @()
                    EventSink = { param($line) $lines.Add($line) }.GetNewClosure()
                }
                foreach ($key in $Argument.Keys) { $arguments[$key] = $Argument[$key] }
                foreach ($key in $Without) { $arguments.Remove($key) }
                $values = @{ STANDIN_OUT = $script:Out; STANDIN_RESULT = $Result; STANDIN_SLEEP = $Sleep; STANDIN_EXIT = $ChildExit }
                foreach ($key in $EnvironmentValue.Keys) { $values[$key] = $EnvironmentValue[$key] }
                $saved = @{}
                foreach ($key in $values.Keys) { $saved[$key] = [System.Environment]::GetEnvironmentVariable($key); [System.Environment]::SetEnvironmentVariable($key, $values[$key]) }
                try {
                    Set-Variable -Name LASTEXITCODE -Scope Global -Value -1
                    & $script:RunnerPath @arguments
                    $exit = $LASTEXITCODE
                }
                finally { foreach ($key in $saved.Keys) { if ($null -eq $saved[$key]) { [System.Environment]::SetEnvironmentVariable($key, [NullString]::Value) } else { [System.Environment]::SetEnvironmentVariable($key, $saved[$key]) } } }
                [pscustomobject]@{ Exit = $exit; Line = @($lines); Event = @($lines | ForEach-Object { ConvertFrom-Json -InputObject $_ }); Window = $window }
            }
        }
        AfterAll {
            Remove-Item -LiteralPath $script:RunTemp -Recurse -Force -ErrorAction SilentlyContinue
        }
        BeforeEach {
            Get-ChildItem -LiteralPath $script:Out -Force | Remove-Item -Recurse -Force
        }

        It 'claims the window, runs the drill script as a child with the arguments of the driver, ends the claim as completed and writes drill.completed (exit 0)' {
            $run = Invoke-Runner -Result '{"overallResult":"pass","overall":87.5}'
            $run.Exit | Should -Be 0
            @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.started', 'drill.completed')
            $started = $run.Event[0]
            $started.origin | Should -BeExactly 'runner'
            $started.runId | Should -BeExactly $run.Window.runId
            $started.executionName | Should -BeExactly 'exec-a'
            $started.twinResourceGroup | Should -BeExactly $script:Marker
            @($started.protectedScopes) | Should -Be @('rg-source')
            $run.Line[0] | Should -Match '"claimedUtc":"[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"'
            $done = $run.Event[1]
            ($done.overall, $done.score, $done.state, $done.exitCode, $done.severity) -join ',' | Should -BeExactly 'pass,87.5,completed,0,info'
            $done.scheduleId | Should -BeExactly 'weekly-validation'
            $done.durationSeconds | Should -BeGreaterOrEqual 0
            $received = Get-StandInRecord
            (@($received.names) | Sort-Object) -join ',' | Should -BeExactly 'ArtifactsDir,Confirm,Region,RunId,SourceCellRg,SubscriptionId,TtlMinutes,TwinRg'
            ($received.values.SubscriptionId, $received.values.Region, $received.values.SourceCellRg, $received.values.TwinRg, $received.values.RunId, $received.values.TtlMinutes) -join ',' | Should -BeExactly "$($script:Sub),westus,rg-source,$($script:Marker),$($run.Window.runId),480"
            $received.values.ArtifactsDir | Should -BeExactly $script:Out
            $received.confirmPreference | Should -BeExactly 'None' -Because 'the driver has ConfirmImpact High and the call ends with -Confirm:$false'
            $tags = Get-ArmTag -Arm $script:Arm -Name $script:Marker
            $tags['forge-run-state'] | Should -BeExactly 'completed'
            $tags['forge-claimed-by'] | Should -BeExactly 'exec-a'
            $tags['forge-customer-id'] | Should -BeExactly 'contoso-demo'
            $run.Line[0] | Should -Match ('"claimedUtc":"' + [regex]::Escape($tags['forge-claimed-utc']) + '"')
        }
        It 'passes the stage profile, the restore mode and the workspace to a drill script that declares them, and never to one that does not' {
            $given = @{ StageProfilePath = 'profile.json'; RestoreMode = 'provider'; WorkspaceResourceId = $script:Workspace }
            [void](Invoke-Runner -Argument $given -Result '{"overallResult":"pass"}')
            $wide = Get-StandInRecord
            ($wide.values.StageProfilePath, $wide.values.RestoreMode, $wide.values.WorkspaceResourceId) -join ',' | Should -BeExactly "profile.json,provider,$($script:Workspace)"
            Remove-Item -LiteralPath (Join-Path $script:Out 'args.json')
            $script:Arm = New-FakeArm
            [void](Invoke-Runner -Argument ($given + @{ DrillScript = 'narrow.ps1' }) -Result '{"overallResult":"pass"}')
            (@((Get-StandInRecord).names) | Sort-Object) -join ',' | Should -BeExactly 'Confirm,Region,RunId,SourceCellRg,SubscriptionId,TtlMinutes,TwinRg'
        }
        It 'reads the verdict <Result> as <Overall>, ends the claim as <State> and writes the severity <Severity>' -ForEach @(
            @{ Result = '{"overallResult":"pass","overall":90}'; Overall = 'pass'; Score = '90'; State = 'completed'; Severity = 'info' }
            @{ Result = '{"overallResult":"partial","overall":55}'; Overall = 'partial'; Score = '55'; State = 'completed'; Severity = 'warning' }
            @{ Result = '{"overallResult":"fail","overall":10}'; Overall = 'fail'; Score = '10'; State = 'completed'; Severity = 'high' }
            @{ Result = '{"overallResult":"error"}'; Overall = 'error'; Score = 'none'; State = 'failed'; Severity = 'high' }
            @{ Result = '{"pass":true}'; Overall = 'pass'; Score = 'none'; State = 'completed'; Severity = 'info' }
            @{ Result = '{"pass":true,"overallResult":"fail"}'; Overall = 'fail'; Score = 'none'; State = 'completed'; Severity = 'high' }
            @{ Result = '{"overallResult":"great"}'; Overall = 'error'; Score = 'none'; State = 'failed'; Severity = 'high' }
            @{ Result = ''; Overall = 'error'; Score = 'none'; State = 'failed'; Severity = 'high' }
        ) {
            $run = Invoke-Runner -Result $Result
            $run.Exit | Should -Be 0 -Because 'the exit code is 0 once drill.completed is written, whatever the verdict'
            $done = $run.Event[-1]
            $done.type | Should -BeExactly 'drill.completed'
            $done.overall | Should -BeExactly $Overall
            if ($Score -ceq 'none') { ($null -eq $done.score) | Should -BeTrue } else { $done.score | Should -Be ([double]$Score) }
            $done.state | Should -BeExactly $State
            $done.severity | Should -BeExactly $Severity
            (Get-ArmTag -Arm $script:Arm -Name $script:Marker)['forge-run-state'] | Should -BeExactly $State
        }
        It 'deletes a stale stage-6-result.json before the drill runs, so that a drill that writes none is an error and never the verdict of an earlier run' {
            [System.IO.File]::WriteAllText((Join-Path $script:Out 'stage-6-result.json'), '{"overallResult":"pass","overall":99}')
            $run = Invoke-Runner
            $run.Event[-1].overall | Should -BeExactly 'error'
            (Get-ArmTag -Arm $script:Arm -Name $script:Marker)['forge-run-state'] | Should -BeExactly 'failed'
        }
        It 'records the exit code of the child and still reports the verdict of the file' {
            $run = Invoke-Runner -Result '{"overallResult":"pass"}' -ChildExit '3'
            $run.Exit | Should -Be 0
            $run.Event[-1].exitCode | Should -Be 3
            $run.Event[-1].overall | Should -BeExactly 'pass'
        }
        It 'renews the claim while the child runs (one drill.heartbeat per slice, between drill.started and drill.completed) and sends none after it' {
            $run = Invoke-Runner -Result '{"overallResult":"pass"}' -Sleep '4' -Argument @{ HeartbeatMinutes = 0.02 }
            $type = @($run.Event | ForEach-Object { $_.type })
            $type[0] | Should -BeExactly 'drill.started'
            $type[-1] | Should -BeExactly 'drill.completed'
            $beats = @($type | Where-Object { $_ -ceq 'drill.heartbeat' }).Count
            $beats | Should -BeGreaterOrEqual 2
            $beats | Should -Be ($type.Count - 2) -Because 'nothing but heartbeats lies between the start and the end'
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'PATCH' }).Count | Should -Be ($beats + 1) -Because 'one merge for each heartbeat and one for the end of the claim'
            $run.Event[1].runId | Should -BeExactly $run.Window.runId
        }
        It 'writes drill.skipped duplicate-trigger (information), exits 0 and runs nothing when another execution holds the window' {
            [void](Add-ArmGroup -Arm $script:Arm -Window (New-Window) -ExecutionName 'exec-z')
            $run = Invoke-Runner
            $run.Exit | Should -Be 0
            @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.skipped')
            ($run.Event[0].reason, $run.Event[0].severity) -join ',' | Should -BeExactly 'duplicate-trigger,info'
            Test-Path -LiteralPath (Join-Path $script:Out 'args.json') | Should -BeFalse
            @(Get-Writes -Arm $script:Arm).Count | Should -Be 0
        }
        It 'writes drill.skipped claim-failed (warning), exits 1 so that the platform retries, and runs nothing when the claim cannot be made' {
            $script:Arm.FailOn['PUT *'] = 500
            $run = Invoke-Runner
            $run.Exit | Should -Be 1
            ($run.Event[0].type, $run.Event[0].reason, $run.Event[0].severity) -join ',' | Should -BeExactly 'drill.skipped,claim-failed,warning'
            Test-Path -LiteralPath (Join-Path $script:Out 'args.json') | Should -BeFalse
        }
        It 'resumes a claim that the same execution made (a platform retry): no new group, the drill runs again, the claim is ended' {
            [void](Add-ArmGroup -Arm $script:Arm -Window (New-Window) -ExecutionName 'exec-a')
            $run = Invoke-Runner -Result '{"overallResult":"pass"}'
            $run.Exit | Should -Be 0
            @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.started', 'drill.completed')
            @($script:Arm.Call | Where-Object { $_.Method -ceq 'PUT' }).Count | Should -Be 0
            (Get-ArmTag -Arm $script:Arm -Name $script:Marker)['forge-run-state'] | Should -BeExactly 'completed'
        }
        It 'writes nothing under -WhatIf: drill.skipped what-if, no group, no child' {
            $run = Invoke-Runner -Argument @{ WhatIf = $true }
            $run.Exit | Should -Be 0
            ($run.Event[0].type, $run.Event[0].reason) -join ',' | Should -BeExactly 'drill.skipped,what-if'
            @(Get-Writes -Arm $script:Arm).Count | Should -Be 0
            Test-Path -LiteralPath (Join-Path $script:Out 'args.json') | Should -BeFalse
        }
        It 'asks Test-DrillDriverReady before it claims: <Case>' -ForEach @(
            @{ Case = 'the default driver in a folder whose Stage 3 lacks CellType, with a profile: skipped'; Drill = 'Invoke-DrDrill.ps1'; Folder = 'NotReady'; StageProfile = 'p.json'; Mode = ''; Runs = $false }
            @{ Case = 'the default driver in a ready folder with no profile and no restore mode: skipped (not orchestrated)'; Drill = 'Invoke-DrDrill.ps1'; Folder = 'Ready'; StageProfile = ''; Mode = ''; Runs = $false }
            @{ Case = 'the default driver in a ready folder with a profile: runs'; Drill = 'Invoke-DrDrill.ps1'; Folder = 'Ready'; StageProfile = 'p.json'; Mode = ''; Runs = $true }
            @{ Case = 'the default driver in a ready folder with restore mode provider: runs'; Drill = 'Invoke-DrDrill.ps1'; Folder = 'Ready'; StageProfile = ''; Mode = 'provider'; Runs = $true }
            @{ Case = 'a stand-in in a folder whose Stage 3 lacks CellType: runs (a custom drill script is not checked)'; Drill = 'stand-in.ps1'; Folder = 'NotReady'; StageProfile = ''; Mode = ''; Runs = $true }
        ) {
            $folderPath = if ($Folder -ceq 'Ready') { $script:Ready } else { $script:NotReady }
            $run = Invoke-Runner -Argument @{ DrillScript = $Drill; DrillScriptRoot = $folderPath; StageProfilePath = $StageProfile; RestoreMode = $Mode } -Result '{"overallResult":"pass"}'
            $run.Exit | Should -Be 0
            if ($Runs) {
                @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.started', 'drill.completed')
            }
            else {
                @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.skipped')
                ($run.Event[0].reason, $run.Event[0].severity) -join ',' | Should -BeExactly 'stage-not-orchestrated,warning'
                $script:Arm.Call.Count | Should -Be 0 -Because 'no claim, no marker group and no Azure call'
                Test-Path -LiteralPath (Join-Path $script:Out 'args.json') | Should -BeFalse
            }
        }
        It 'refuses a drill script <Drill> before any Azure call and runs nothing (exit 1, no event)' -ForEach @(
            @{ Drill = '..\stand-in.ps1' }
            @{ Drill = 'sub\stand-in.ps1' }
            @{ Drill = 'sub/stand-in.ps1' }
            @{ Drill = 'C:\stand-in.ps1' }
            @{ Drill = '/tmp/stand-in.ps1' }
            @{ Drill = 'stand-in.txt' }
            @{ Drill = 'missing.ps1' }
            @{ Drill = '' }
        ) {
            $run = Invoke-Runner -Argument @{ DrillScript = $Drill }
            $run.Exit | Should -Be 1
            $run.Line.Count | Should -Be 0
            $script:Arm.Call.Count | Should -Be 0
            Test-Path -LiteralPath (Join-Path $script:Out 'args.json') | Should -BeFalse
        }
        It 'ends the claim as failed and exits 1 when the runner itself fails after the claim (the artifacts folder cannot be made)' {
            $blocker = Join-Path $script:RunTemp 'a-file'
            [System.IO.File]::WriteAllText($blocker, 'x')
            $run = Invoke-Runner -Argument @{ ArtifactsDir = (Join-Path $blocker 'sub') }
            $run.Exit | Should -Be 1
            @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.started')
            (Get-ArmTag -Arm $script:Arm -Name $script:Marker)['forge-run-state'] | Should -BeExactly 'failed'
            Test-Path -LiteralPath (Join-Path $script:Out 'args.json') | Should -BeFalse
        }
        It 'calls the post-drill hooks once, after the claim has ended, with the result; a hook that throws changes neither the verdict nor the exit code' {
            $seen = [pscustomobject]@{ Info = $null; State = $null; Calls = 0 }
            $good = { param($info) $seen.Calls++; $seen.Info = $info; $seen.State = (Get-Variable -Name DrillS2FakeArm -Scope Global -ValueOnly).Group[$info.MarkerGroup].tags['forge-run-state'] }.GetNewClosure()
            $bad = { param($info) throw "a hook failed for $($info.RunId)" }
            $run = Invoke-Runner -Result '{"overallResult":"partial","overall":55}' -Argument @{ PostDrillHook = @($good, $bad) }
            $run.Exit | Should -Be 0
            $run.Event[-1].overall | Should -BeExactly 'partial'
            $seen.Calls | Should -Be 1
            $seen.State | Should -BeExactly 'completed' -Because 'the hooks run after Exit-DrillRun'
            ($seen.Info.RunId, $seen.Info.Overall, $seen.Info.Score, $seen.Info.MarkerGroup) -join ',' | Should -BeExactly "$($run.Window.runId),partial,55,$($script:Marker)"
            $seen.Info.ArtifactsDir | Should -BeExactly $script:Out
            @($seen.Info.PSObject.Properties.Name) | Should -Be @('RunId', 'Overall', 'Score', 'DurationSeconds', 'ArtifactsDir', 'MarkerGroup')
        }
        It 'reads every setting of the job from its environment when no parameter is given, and passes them on' {
            $setting = @{
                FORGE_DRILL_SCRIPT = 'stand-in.ps1'; FORGE_SUBSCRIPTION_ID = $script:Sub; CONTAINER_APP_JOB_EXECUTION_NAME = 'exec-env'; FORGE_HEARTBEAT_MINUTES = '10'; FORGE_MAX_RUN_MINUTES = '300'
                FORGE_WORKSPACE_RESOURCE_ID = $script:Workspace; FORGE_STAGE_PROFILE_PATH = 'env-profile.json'; FORGE_RESTORE_MODE = 'provider'; FORGE_PROTECTED_RGS = 'rg-custom-one'
                FORGE_RUN_ID = (New-Window).runId; FORGE_SCHEDULE_ID = 'weekly-validation'; FORGE_WINDOW_START_UTC = '2026-10-25T02:00:00Z'
                FORGE_TARGET_JSON = '{"customerId":"contoso-demo","cellId":"weekly-validation","region":"westus","sourceCellRg":"rg-source","ttlMinutes":480}'
            }
            $run = Invoke-Runner -Without @('SubscriptionId', 'ExecutionName', 'RunId', 'ScheduleId', 'WindowStartUtc', 'TargetJson', 'HeartbeatMinutes', 'MaxRunMinutes', 'DrillScript') -EnvironmentValue $setting -Result '{"overallResult":"pass"}'
            $run.Exit | Should -Be 0
            @($run.Event | ForEach-Object { $_.type }) | Should -Be @('drill.started', 'drill.completed')
            @($run.Event[0].protectedScopes) | Should -Be @('rg-source', 'rg-custom-one')
            $run.Event[0].executionName | Should -BeExactly 'exec-env'
            $received = Get-StandInRecord
            ($received.values.StageProfilePath, $received.values.RestoreMode, $received.values.WorkspaceResourceId) -join ',' | Should -BeExactly "env-profile.json,provider,$($script:Workspace)"
            (Get-ArmTag -Arm $script:Arm -Name $script:Marker)['forge-claimed-by'] | Should -BeExactly 'exec-env'
            foreach ($call in $script:Arm.Call) { $call.Context.WorkspaceResourceId | Should -BeExactly $script:Workspace }
        }
        It 'exits 1 before any Azure call for <Case>' -ForEach @(
            @{ Case = 'a missing run id'; Without = @('RunId'); Setting = @{}; Extra = @{} }
            @{ Case = 'a missing schedule id'; Without = @('ScheduleId'); Setting = @{}; Extra = @{} }
            @{ Case = 'a missing window start'; Without = @('WindowStartUtc'); Setting = @{}; Extra = @{} }
            @{ Case = 'a missing target'; Without = @('TargetJson'); Setting = @{}; Extra = @{} }
            @{ Case = 'a missing subscription'; Without = @('SubscriptionId'); Setting = @{}; Extra = @{} }
            @{ Case = 'a missing execution name'; Without = @('ExecutionName'); Setting = @{}; Extra = @{} }
            @{ Case = 'a run id that is not the run id of the schedule id and the window start'; Without = @(); Setting = @{}; Extra = @{ RunId = 'dr-20261025-00000000' } }
            @{ Case = 'a target that carries an address'; Without = @(); Setting = @{}; Extra = @{ TargetJson = '{"customerId":"c","cellId":"c","region":"westus","sourceCellRg":"rg-s","ttlMinutes":30,"notifyOnFailure":["a"]}' } }
            @{ Case = 'an execution name that is not a name'; Without = @(); Setting = @{}; Extra = @{ ExecutionName = 'exec a' } }
            @{ Case = 'a subscription that is not a GUID'; Without = @(); Setting = @{}; Extra = @{ SubscriptionId = 'x' } }
            @{ Case = 'a heartbeat that is text'; Without = @('HeartbeatMinutes'); Setting = @{ FORGE_HEARTBEAT_MINUTES = 'abc' }; Extra = @{} }
            @{ Case = 'a heartbeat of 0.001 minutes'; Without = @('HeartbeatMinutes'); Setting = @{ FORGE_HEARTBEAT_MINUTES = '0.001' }; Extra = @{} }
            @{ Case = 'a longest run of 59 minutes'; Without = @('MaxRunMinutes'); Setting = @{ FORGE_MAX_RUN_MINUTES = '59' }; Extra = @{} }
            @{ Case = 'a longest run that is text'; Without = @('MaxRunMinutes'); Setting = @{ FORGE_MAX_RUN_MINUTES = '5h' }; Extra = @{} }
            @{ Case = 'a workspace id that is not a workspace'; Without = @(); Setting = @{ FORGE_WORKSPACE_RESOURCE_ID = 'x' }; Extra = @{} }
        ) {
            $run = Invoke-Runner -Without $Without -EnvironmentValue $Setting -Argument $Extra
            $run.Exit | Should -Be 1
            $run.Line.Count | Should -Be 0
            $script:Arm.Call.Count | Should -Be 0
            Test-Path -LiteralPath (Join-Path $script:Out 'args.json') | Should -BeFalse
        }
        It 'never writes a tag or a group itself: it names no Azure command of its own and no tag, only the functions of the module' {
            $tokens = $null
            $errors = $null
            $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:RunnerPath, [ref]$tokens, [ref]$errors)
            @($errors).Count | Should -Be 0
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @('Invoke-ScanAzRest', 'az', 'Invoke-Expression', 'iex', 'Start-Process', 'Invoke-DrDrill.ps1') }, $true)).Count | Should -Be 0
            @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.Value -match '^forge-(claimed|heartbeat|window|customer|run|expires|ttl|role)' }, $true)).Count | Should -Be 0
        }
    }
}
