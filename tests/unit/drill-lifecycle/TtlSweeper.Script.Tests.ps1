#Requires -Version 7.4

# The TtlSweeper tests, part 4: the report schema, the job script (Invoke-TtlSweep.ps1), the child-script runner on real processes and the read-only adapter and descriptor of the ttl-sweeper module
# (a split of the TtlSweeper tests by Describe; the first part is TtlSweeper.Tests.ps1). The job script runs in this process with the planning step mocked, so that what is tested is the plumbing
# (parameters, environment variables, modes, exit codes); the plan itself is tested in the other parts. Every answer of Azure is a mocked wrapper: documented (Learn) or synthetic, never measured.

BeforeDiscovery {
    $script:BadMode = @('Apply', 'APPLY', 'delete', 'apply ', ' apply', 'dry-run', 'true', '1' | ForEach-Object { @{ Value = $_ } })
    $script:BadMinutes = @('0', '1441', 'abc', '-5', '5.5', ' 5', '+5', '1e2', '300 ' | ForEach-Object { @{ Value = $_ } })
    $script:GoodMinutes = @('1', '60', '300', '1440' | ForEach-Object { @{ Value = $_ } })
    $script:BadReport = @(
        @{ Case = 'an extra member at the top'; Mutate = { param($Document) $Document['extra'] = 'x' } }
        @{ Case = 'no counts'; Mutate = { param($Document) $Document.Remove('counts') } }
        @{ Case = 'a negative count'; Mutate = { param($Document) $Document['counts']['deleted'] = -1 } }
        @{ Case = 'a count that is text'; Mutate = { param($Document) $Document['counts']['failed'] = 'two' } }
        @{ Case = 'a mode in capitals'; Mutate = { param($Document) $Document['mode'] = 'Report' } }
        @{ Case = 'a start without the Z'; Mutate = { param($Document) $Document['startedUtc'] = '2026-10-25T12:00:00' } }
        @{ Case = 'a start with a final line feed'; Mutate = { param($Document) $Document['startedUtc'] = "2026-10-25T12:00:00Z`n" } }
        @{ Case = 'an item with a member of its own (a tag value)'; Mutate = { param($Document) $Document['items'][0]['tagValue'] = 'x' } }
        @{ Case = 'an item with no reason'; Mutate = { param($Document) $Document['items'][0].Remove('reason') } }
        @{ Case = 'an action that is not on the list'; Mutate = { param($Document) $Document['items'][0]['action'] = 'deleting' } }
        @{ Case = 'a kind that is not on the list'; Mutate = { param($Document) $Document['items'][0]['kind'] = 'storage' } }
        @{ Case = 'a reason with a space'; Mutate = { param($Document) $Document['items'][0]['reason'] = 'not proven' } }
        @{ Case = 'a reason in capitals'; Mutate = { param($Document) $Document['items'][0]['reason'] = 'Conflict' } }
        @{ Case = 'a reason with a final line feed'; Mutate = { param($Document) $Document['items'][0]['reason'] = "conflict`n" } }
        @{ Case = 'a run id in capitals'; Mutate = { param($Document) $Document['items'][0]['runId'] = 'DR-20261025-62A956FD' } }
        @{ Case = 'a run id with a final line feed'; Mutate = { param($Document) $Document['items'][0]['runId'] = "dr-20261025-62a956fd`n" } }
        @{ Case = 'an expiry with a fraction'; Mutate = { param($Document) $Document['items'][0]['expiresUtc'] = '2026-10-25T11:00:00.5Z' } }
        @{ Case = 'a group name with a slash'; Mutate = { param($Document) $Document['items'][0]['resourceGroup'] = 'rg/other' } }
        @{ Case = 'a forgeRole that is not a token'; Mutate = { param($Document) $Document['items'][0]['forgeRole'] = 'Lab One' } }
    )
    # Every member that the schema requires, left out in turn.
    foreach ($member in @('mode', 'startedUtc', 'items')) { $script:BadReport += @{ Case = ('no ' + $member + ' at the top'); Mutate = [scriptblock]::Create('param($Document) $Document.Remove(''' + $member + ''')') } }
    foreach ($member in @('candidates', 'deleted', 'skipped', 'failed', 'leftover')) { $script:BadReport += @{ Case = ('no ' + $member + ' count'); Mutate = [scriptblock]::Create('param($Document) $Document[''counts''].Remove(''' + $member + ''')') } }
    foreach ($member in @('kind', 'type', 'name', 'resourceGroup', 'runId', 'expiresUtc', 'action')) { $script:BadReport += @{ Case = ('an item with no ' + $member); Mutate = [scriptblock]::Create('param($Document) $Document[''items''][0].Remove(''' + $member + ''')') } }
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $script:RepoRoot 'tests' 'drill-lifecycle' 'fixtures' 'sweeper' 'TestKit.ps1')
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    Import-Module (Join-Path $lib 'DrillLifecycle.Common.psm1')
    Import-Module (Join-Path $lib 'ForgeRunTag.psm1')
    Import-Module (Join-Path $lib 'StageModule.Common.psm1')
    Import-Module (Join-Path $lib 'StageOrchestrator.psm1')
    Import-Module (Join-Path $lib 'TtlSweeper.psm1') -Force
    $script:ScriptPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'Invoke-TtlSweep.ps1'
    $script:AdapterPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' 'ttl-sweeper.ps1'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'score' 'ttl-sweeper.json'
    $script:DescriptorSchemaPath = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    $script:ReportSchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'sweep-report.schema.json'
    $script:ReportSchemaText = [System.IO.File]::ReadAllText($script:ReportSchemaPath)
    $script:RunA = 'dr-20261025-62a956fd'
    $script:GroupA = 'rg-forge-dt-dr-20261025-62a956fd'
    $script:Sub = '00000000-0000-0000-0000-000000000000'
    $script:Workspace = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-forge-ops/providers/Microsoft.OperationalInsights/workspaces/law-forge'
    $script:EnvironmentName = @('FORGE_SWEEPER_MODE', 'FORGE_SWEEP_RESOURCE_GROUPS', 'FORGE_PROTECTED_RGS', 'FORGE_MAX_RUN_MINUTES', 'FORGE_WORKSPACE_RESOURCE_ID', 'FORGE_SUBSCRIPTION_ID')

    function New-ReportItem {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it builds an object in memory.')]
        param([string]$Kind = 'resource', [string]$Type = 'microsoft.storage/storageaccounts', [string]$Name = 'stlab', [string]$Group = 'rg-shared-lab', [string]$Run = 'dr-20261025-62a956fd', [string]$Expires = '2026-10-25T11:00:00Z', [string]$Role = '', [string]$Action = 'would-delete', [string]$Reason = '')
        & (Get-Module TtlSweeper) {
            param($Spec)
            New-SweepItem -Kind $Spec.Kind -Type $Spec.Type -Name $Spec.Name -ResourceId '/x' -ResourceGroup $Spec.Group -RunId $Spec.Run -ExpiresUtc $Spec.Expires -ForgeRole $Spec.Role -Selected $true -Action $Spec.Action -Reason $Spec.Reason
        } @{ Kind = $Kind; Type = $Type; Name = $Name; Group = $Group; Run = $Run; Expires = $Expires; Role = $Role; Action = $Action; Reason = $Reason }
    }
    function Get-ReportJson {
        param([object[]]$Item, [string]$Mode = 'apply')
        ConvertTo-Json -InputObject (ConvertTo-SweepReport -Mode $Mode -StartedUtc (New-SweeperClock) -Item $Item) -Depth 6
    }
    function Get-FullReportJson {
        $items = @(
            (New-ReportItem -Kind 'resource-group' -Type 'microsoft.resources/subscriptions/resourcegroups' -Name $script:GroupA -Group $script:GroupA -Action 'deleted')
            (New-ReportItem -Action 'would-delete' -Role 'lab')
            (New-ReportItem -Action 'skipped' -Reason 'unexpired' -Run '' -Expires '')
            (New-ReportItem -Action 'failed' -Reason 'engine-error')
            (New-ReportItem -Action 'leftover' -Reason 'child-conflict')
            (New-ReportItem -Action 'covered-by-group' -Name 'stinside' -Group $script:GroupA)
            (New-ReportItem -Action 'parent-deleted' -Name 'zone1/link1')
            (New-ReportItem -Kind 'role-assignment' -Type 'Microsoft.Authorization/roleAssignments' -Name '00000000-0000-0000-0000-000000000004' -Action 'deleted')
            (New-ReportItem -Kind 'twin-stack' -Type 'Microsoft.Resources/deploymentStacks' -Name 'twin-stack-1' -Group '' -Action 'would-delete')
        )
        Get-ReportJson -Item $items
    }
    # A variable that was not set is removed, not set to an empty text: a plain $null reaches SetEnvironmentVariable as an empty string and leaves the variable defined, on Windows as on Linux.
    function Restore-SweepVariable {
        param([Parameter(Mandatory)][string]$Name, [AllowNull()][object]$Value)
        if ($null -eq $Value) { [System.Environment]::SetEnvironmentVariable($Name, [NullString]::Value) }
        else { [System.Environment]::SetEnvironmentVariable($Name, [string]$Value) }
    }
    function Invoke-SweepScript {
        # The job script in this process: environment variables set for the call and restored after it, standard output captured, exit code read.
        param([hashtable]$Environment = @{}, [hashtable]$Argument = @{})
        $saved = @{}
        foreach ($name in $script:EnvironmentName) { $saved[$name] = [System.Environment]::GetEnvironmentVariable($name); [System.Environment]::SetEnvironmentVariable($name, [NullString]::Value) }
        foreach ($name in $Environment.Keys) { [System.Environment]::SetEnvironmentVariable([string]$name, [string]$Environment[$name]) }
        $writer = [System.IO.StringWriter]::new()
        $errors = [System.IO.StringWriter]::new()
        $oldOut = [System.Console]::Out
        $oldError = [System.Console]::Error
        [System.Console]::SetOut($writer)
        [System.Console]::SetError($errors)
        $global:LASTEXITCODE = $null
        try { $output = @(& $script:ScriptPath @Argument); $code = $global:LASTEXITCODE }
        finally {
            [System.Console]::SetOut($oldOut)
            [System.Console]::SetError($oldError)
            foreach ($name in $script:EnvironmentName) { Restore-SweepVariable -Name $name -Value $saved[$name] }
        }
        [pscustomobject]@{ ExitCode = $code; Output = $output; Console = $writer.ToString(); ErrorText = $errors.ToString() }
    }
    function Initialize-ScriptMock {
        # The mocks run while the job script is on the call stack, where $script: is not the scope of this file, and a closure would hide the parameters of the mocked command: the state is one
        # object in a data slot of the process, which the mocks and the tests both reach.
        $state = @{
            PlanSeen   = @{}
            PlanItem   = [System.Collections.Generic.List[object]]::new()
            ChildCalls = [System.Collections.Generic.List[object]]::new()
            AzureCalls = [System.Collections.Generic.List[string]]::new()
        }
        [System.AppDomain]::CurrentDomain.SetData('TtlSweeperScriptTests', $state)
        $script:PlanSeen = $state.PlanSeen
        $script:PlanItem = $state.PlanItem
        $script:ChildCalls = $state.ChildCalls
        $script:AzureCalls = $state.AzureCalls
        Mock Get-SweepPlan -ModuleName TtlSweeper {
            $held = [System.AppDomain]::CurrentDomain.GetData('TtlSweeperScriptTests')
            $held.PlanSeen.Clear()
            $held.PlanSeen['SubscriptionId'] = $SubscriptionId
            $held.PlanSeen['MaxRunMinutes'] = $MaxRunMinutes
            $held.PlanSeen['ProtectedGroup'] = @($ProtectedGroup)
            $held.PlanSeen['RunId'] = $RunId
            $held.PlanSeen['ResourceGroup'] = $ResourceGroup
            $held.PlanSeen['DeadlineUtc'] = $Context.DeadlineUtc
            $held.PlanSeen['WorkspaceResourceId'] = $Context.WorkspaceResourceId
            [pscustomobject]@{ Item = $held.PlanItem.ToArray(); Truncated = $false; Run = @{} }
        }
        Mock Confirm-SweepTarget -ModuleName TtlSweeper { $true }
        Mock Get-GroupChildGuard -ModuleName TtlSweeper { [pscustomobject]@{ Allowed = $true; Reason = ''; Detail = ''; ChildCount = 0 } }
        Mock Invoke-SweepChildScript -ModuleName TtlSweeper {
            $held = [System.AppDomain]::CurrentDomain.GetData('TtlSweeperScriptTests')
            $held.ChildCalls.Add([pscustomobject]@{ Path = $Path; Argument = @($Argument) })
            [pscustomobject]@{ ExitCode = 0; Output = ''; TimedOut = $false }
        }
        Mock Invoke-ScanAzRest -ModuleName TtlSweeper { [System.AppDomain]::CurrentDomain.GetData('TtlSweeperScriptTests').AzureCalls.Add('arm'); throw 'no Azure call is expected' }
        Mock Invoke-ScanAzGraph -ModuleName TtlSweeper { [System.AppDomain]::CurrentDomain.GetData('TtlSweeperScriptTests').AzureCalls.Add('graph'); throw 'no Azure call is expected' }
    }
    function Set-PlanItem {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it changes a fake in memory.')]
        param([object[]]$Item)
        $script:PlanItem.Clear()
        foreach ($entry in $Item) { $script:PlanItem.Add($entry) }
    }
    function Set-PlanGroup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it changes a fake in memory.')]
        param([int]$Count = 1, [string]$Action = 'would-delete')
        Set-PlanItem -Item @(1..$Count | ForEach-Object {
                $item = New-ReportItem -Kind 'resource-group' -Type 'microsoft.resources/subscriptions/resourcegroups' -Name ('rg-forge-dt-dr-20261025-62a956f' + $_) -Group ('rg-forge-dt-dr-20261025-62a956f' + $_) -Action $Action
                $item.Tier = 1
                $item.RunId = $script:RunA
                $item
            })
    }
}

AfterAll {
    [System.AppDomain]::CurrentDomain.SetData('TtlSweeperScriptTests', $null)
    # Removes only the repository modules that this file loaded. A module that an earlier file loaded stays, read-only while the others go: Remove-Module also removes the modules that the removed one imported.
    $loadedModules = @(Get-Module -All | Where-Object { $_.Path -and $_.Path.StartsWith($script:RepoRoot, [System.StringComparison]::OrdinalIgnoreCase) })
    $addedNames = @($loadedModules | Where-Object { $_.Name -notin $script:ModulesBefore } | ForEach-Object { $_.Name } | Sort-Object -Unique)
    $shielded = @($loadedModules | Where-Object { $_.Name -in $script:ModulesBefore -and $_.AccessMode -eq [System.Management.Automation.ModuleAccessMode]::ReadWrite })
    foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadOnly }
    try { if ($addedNames.Count -gt 0) { Remove-Module -Name $addedNames -ErrorAction SilentlyContinue } }
    finally { foreach ($module in $shielded) { $module.AccessMode = [System.Management.Automation.ModuleAccessMode]::ReadWrite } }
}

Describe 'sweep-report.schema.json: the report is closed, short tokens only' {
    It 'names itself with the raw URL of its own path' {
        $schema = ConvertFrom-Json -InputObject $script:ReportSchemaText
        $relative = [System.IO.Path]::GetRelativePath($script:RepoRoot, $script:ReportSchemaPath).Replace('\', '/')
        $schema.'$id' | Should -BeExactly ('https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/' + $relative)
    }

    It 'accepts a report that holds every action, every kind, a forgeRole and the empty report' {
        (Test-Json -Json (Get-FullReportJson) -Schema $script:ReportSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        (Test-Json -Json (Get-ReportJson -Item @() -Mode 'report') -Schema $script:ReportSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
    }

    It 'refuses a document that is not closed or not a short token: <Case>' -ForEach $script:BadReport {
        $document = ConvertFrom-Json -InputObject (Get-FullReportJson) -AsHashTable -Depth 8
        & $Mutate $document
        $text = ConvertTo-Json -InputObject $document -Depth 8
        (Test-Json -Json $text -Schema $script:ReportSchemaText -ErrorAction SilentlyContinue) | Should -BeFalse
    }

    It 'lists the seven actions that the module uses, and no other' {
        $schema = ConvertFrom-Json -InputObject $script:ReportSchemaText
        $inModule = & (Get-Module TtlSweeper) { $script:ActionName }
        @($schema.'$defs'.item.properties.action.enum) | Should -Be @($inModule)
        $inModule.Count | Should -Be 7
    }

    It 'carries no subscription id, no tag value and no line break: a report of the full world has the keys of the schema and nothing else' {
        $json = Get-FullReportJson
        $json | Should -Not -Match '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-0{11}0\b' -Because 'the all-zero subscription of the fixtures never reaches a report; a role assignment shows its own name'
        $document = ConvertFrom-Json -InputObject $json -AsHashTable -Depth 8
        @($document.Keys | Sort-Object) | Should -Be @('counts', 'items', 'mode', 'startedUtc')
        foreach ($item in $document['items']) { @($item.Keys | Where-Object { $_ -notin @('kind', 'type', 'name', 'resourceGroup', 'runId', 'expiresUtc', 'action', 'reason', 'forgeRole') }) | Should -BeNullOrEmpty }
    }
}

Describe 'Invoke-TtlSweep.ps1: parameters, environment and exit codes' {
    BeforeEach { Initialize-ScriptMock }

    It 'reports by default: exit 0, the report on the output, the mode in the completed event, and no child script and no delete' {
        $run = Invoke-SweepScript -Argument @{ WorkspaceResourceId = $script:Workspace }
        $run.ExitCode | Should -Be 0 -Because $run.ErrorText
        $report = ConvertFrom-Json -InputObject ([string]$run.Output[0])
        $report.mode | Should -BeExactly 'report'
        (Test-Json -Json ([string]$run.Output[0]) -Schema $script:ReportSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
        $completed = @($run.Console -split "`r?`n" | Where-Object { $_ -like '*"type":"sweep.completed"*' })
        $completed.Count | Should -Be 1
        (ConvertFrom-Json -InputObject $completed[0]).mode | Should -BeExactly 'report'
        $script:ChildCalls.Count | Should -Be 0
    }

    It 'takes the subscription from -SubscriptionId first, then FORGE_SUBSCRIPTION_ID, then the workspace resource id' {
        $other = '00000000-0000-0000-0000-000000000003'
        $third = '00000000-0000-0000-0000-000000000005'
        $null = Invoke-SweepScript -Argument @{ WorkspaceResourceId = $script:Workspace }
        $script:PlanSeen['SubscriptionId'] | Should -BeExactly $script:Sub
        $null = Invoke-SweepScript -Environment @{ FORGE_SUBSCRIPTION_ID = $other; FORGE_WORKSPACE_RESOURCE_ID = $script:Workspace }
        $script:PlanSeen['SubscriptionId'] | Should -BeExactly $other
        $script:PlanSeen['WorkspaceResourceId'] | Should -BeExactly $script:Workspace
        $null = Invoke-SweepScript -Environment @{ FORGE_SUBSCRIPTION_ID = $other } -Argument @{ SubscriptionId = $third }
        $script:PlanSeen['SubscriptionId'] | Should -BeExactly $third
    }

    It 'refuses a run that has no subscription at all, and one whose subscription is not a GUID, with exit 2 and no Azure call' -ForEach @(@{ Argument = @{}; Case = 'none' }, @{ Argument = @{ SubscriptionId = 'not-a-guid' }; Case = 'not a GUID' }) {
        $run = Invoke-SweepScript -Argument $Argument
        $run.ExitCode | Should -Be 2
        $script:PlanSeen.Count | Should -Be 0
        $run.ErrorText | Should -Match 'Invoke-TtlSweep.ps1 stopped: '
    }

    It 'applies when FORGE_SWEEPER_MODE is apply and when -Apply is given, and the child scripts are the neighbours of the job script' {
        Set-PlanGroup
        $run = Invoke-SweepScript -Environment @{ FORGE_SWEEPER_MODE = 'apply' } -Argument @{ SubscriptionId = $script:Sub }
        $run.ExitCode | Should -Be 0
        (ConvertFrom-Json -InputObject ([string]$run.Output[0])).mode | Should -BeExactly 'apply'
        $script:ChildCalls.Count | Should -Be 2
        foreach ($call in $script:ChildCalls) { [System.IO.Path]::GetDirectoryName($call.Path) | Should -BeExactly ([System.IO.Path]::GetDirectoryName($script:ScriptPath)) }
        [System.IO.Path]::GetFileName($script:ChildCalls[0].Path) | Should -BeExactly 'Invoke-TtlCleanup.ps1'
        [System.IO.Path]::GetFileName($script:ChildCalls[1].Path) | Should -BeExactly 'Assert-NoOrphans.ps1'
        $script:ChildCalls.Clear()
        Set-PlanGroup
        $withSwitch = Invoke-SweepScript -Environment @{ FORGE_SWEEPER_MODE = 'report' } -Argument @{ SubscriptionId = $script:Sub; Apply = $true }
        (ConvertFrom-Json -InputObject ([string]$withSwitch.Output[0])).mode | Should -BeExactly 'apply'
        $script:ChildCalls.Count | Should -Be 2
    }

    It 'refuses FORGE_SWEEPER_MODE=<Value> with exit 2, before any call, and never echoes the value' -ForEach $script:BadMode {
        $run = Invoke-SweepScript -Environment @{ FORGE_SWEEPER_MODE = $Value } -Argument @{ SubscriptionId = $script:Sub }
        $run.ExitCode | Should -Be 2
        $script:PlanSeen.Count | Should -Be 0
        $script:ChildCalls.Count | Should -Be 0
        $run.ErrorText.Trim() | Should -BeExactly 'Invoke-TtlSweep.ps1 stopped: invalid-mode'
        $run.Output.Count | Should -Be 0
    }

    It 'refuses FORGE_MAX_RUN_MINUTES=<Value> with exit 2, before any call' -ForEach $script:BadMinutes {
        $run = Invoke-SweepScript -Environment @{ FORGE_MAX_RUN_MINUTES = $Value } -Argument @{ SubscriptionId = $script:Sub }
        $run.ExitCode | Should -Be 2
        $script:PlanSeen.Count | Should -Be 0
    }

    It 'takes FORGE_MAX_RUN_MINUTES=<Value> as the stale bound and the deadline of the job, and defaults to 300' -ForEach $script:GoodMinutes {
        $before = [datetime]::UtcNow
        $run = Invoke-SweepScript -Environment @{ FORGE_MAX_RUN_MINUTES = $Value } -Argument @{ SubscriptionId = $script:Sub }
        $run.ExitCode | Should -Be 0
        $script:PlanSeen['MaxRunMinutes'] | Should -Be ([int]$Value)
        ($script:PlanSeen['DeadlineUtc'] - $before).TotalMinutes | Should -BeGreaterThan ([int]$Value - 2)
        ($script:PlanSeen['DeadlineUtc'] - $before).TotalMinutes | Should -BeLessThan ([int]$Value + 2)
    }

    It 'uses 300 minutes when FORGE_MAX_RUN_MINUTES is not set' {
        $null = Invoke-SweepScript -Argument @{ SubscriptionId = $script:Sub }
        $script:PlanSeen['MaxRunMinutes'] | Should -Be 300
    }

    It 'gives the environment back as it found it: a variable that was not set is not set afterwards, not even to an empty text, and one that was set has its value again' {
        $kept = 'FORGE_PROTECTED_RGS'
        $before = @{}
        foreach ($name in $script:EnvironmentName) { $before[$name] = [System.Environment]::GetEnvironmentVariable($name); [System.Environment]::SetEnvironmentVariable($name, [NullString]::Value) }
        try {
            [System.Environment]::SetEnvironmentVariable($kept, 'rg-set-before-the-call')
            $run = Invoke-SweepScript -Environment @{ FORGE_SWEEPER_MODE = 'report'; FORGE_MAX_RUN_MINUTES = '60' } -Argument @{ SubscriptionId = $script:Sub }
            $run.ExitCode | Should -Be 0 -Because $run.ErrorText
            $defined = [System.Environment]::GetEnvironmentVariables()
            foreach ($name in $script:EnvironmentName) {
                if ($name -ceq $kept) {
                    $defined.Contains($name) | Should -BeTrue -Because "$name was set before the call"
                    [System.Environment]::GetEnvironmentVariable($name) | Should -BeExactly 'rg-set-before-the-call'
                }
                else { $defined.Contains($name) | Should -BeFalse -Because "$name was not set before the call, so it is not set after it: an empty text is not that" }
            }
        }
        finally { foreach ($name in $script:EnvironmentName) { Restore-SweepVariable -Name $name -Value $before[$name] } }
    }

    It 'reads the group filter and the protected names from the environment (trimmed, empty entries dropped), and -ResourceGroup wins over the environment' {
        $null = Invoke-SweepScript -Environment @{ FORGE_SWEEP_RESOURCE_GROUPS = ' rg-a , ,rg-b'; FORGE_PROTECTED_RGS = 'rg-x, rg-y ,' } -Argument @{ SubscriptionId = $script:Sub }
        $script:PlanSeen['ResourceGroup'] | Should -Be @('rg-a', 'rg-b')
        $script:PlanSeen['ProtectedGroup'] | Should -Be @('rg-x', 'rg-y')
        $null = Invoke-SweepScript -Environment @{ FORGE_SWEEP_RESOURCE_GROUPS = 'rg-a' } -Argument @{ SubscriptionId = $script:Sub; ResourceGroup = @('rg-c') }
        $script:PlanSeen['ResourceGroup'] | Should -Be @('rg-c')
        $null = Invoke-SweepScript -Argument @{ SubscriptionId = $script:Sub }
        $script:PlanSeen['ResourceGroup'] | Should -BeNullOrEmpty
        @($script:PlanSeen['ProtectedGroup']).Count | Should -Be 0
    }

    It 'passes -RunId on, and refuses -MaxDeletions outside 1 to 1000' {
        $null = Invoke-SweepScript -Argument @{ SubscriptionId = $script:Sub; RunId = $script:RunA }
        $script:PlanSeen['RunId'] | Should -BeExactly $script:RunA
        { Invoke-SweepScript -Argument @{ SubscriptionId = $script:Sub; MaxDeletions = 0 } } | Should -Throw
        { Invoke-SweepScript -Argument @{ SubscriptionId = $script:Sub; MaxDeletions = 1001 } } | Should -Throw
    }

    It 'exits 2 and emits sweep.refused when the plan has more deletions than -MaxDeletions, before any child script' {
        Set-PlanGroup -Count 3
        $run = Invoke-SweepScript -Argument @{ SubscriptionId = $script:Sub; Apply = $true; MaxDeletions = 2 }
        $run.ExitCode | Should -Be 2
        $script:ChildCalls.Count | Should -Be 0
        @($run.Console -split "`r?`n" | Where-Object { $_ -like '*"type":"sweep.refused"*' }).Count | Should -Be 1
        $ok = Invoke-SweepScript -Argument @{ SubscriptionId = $script:Sub; Apply = $true; MaxDeletions = 3 }
        $ok.ExitCode | Should -Be 0
    }

    It 'exits 1 and emits sweep.leftover when an item is a leftover in apply mode, and exits 0 for the same plan in report mode' {
        Set-PlanItem -Item @(New-ReportItem -Action 'leftover' -Reason 'no-handler')
        $apply = Invoke-SweepScript -Argument @{ SubscriptionId = $script:Sub; Apply = $true }
        $apply.ExitCode | Should -Be 1
        @($apply.Console -split "`r?`n" | Where-Object { $_ -like '*"type":"sweep.leftover"*' }).Count | Should -Be 1
        (Invoke-SweepScript -Argument @{ SubscriptionId = $script:Sub }).ExitCode | Should -Be 0
    }

    It 'passes -WhatIf in apply mode as -DryRun to the child script and deletes nothing' {
        Set-PlanGroup
        $run = Invoke-SweepScript -Argument @{ SubscriptionId = $script:Sub; Apply = $true; WhatIf = $true }
        $run.ExitCode | Should -Be 0
        $script:ChildCalls.Count | Should -Be 1
        @($script:ChildCalls[0].Argument) | Should -Contain '-DryRun'
        (ConvertFrom-Json -InputObject ([string]$run.Output[0])).counts.deleted | Should -Be 0
    }

    It 'writes the report to -ReportPath as UTF-8 without a byte order mark, the same text as the output, and uses -ArtifactsDir for the child scripts' {
        Set-PlanGroup
        $path = Join-Path $TestDrive 'report.json'
        $folder = Join-Path $TestDrive 'work'
        $run = Invoke-SweepScript -Argument @{ SubscriptionId = $script:Sub; Apply = $true; ReportPath = $path; ArtifactsDir = $folder }
        $bytes = [System.IO.File]::ReadAllBytes($path)
        ($bytes.Length -gt 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
        [System.Text.Encoding]::UTF8.GetString($bytes) | Should -BeExactly ([string]$run.Output[0])
        $arguments = @($script:ChildCalls[0].Argument)
        $arguments[[array]::IndexOf($arguments, '-ArtifactDir') + 1] | Should -BeExactly $folder
    }

    It 'turns a refusal of the input into exit 2 and any other failure into exit 1, with the id of the error and no message' {
        Mock Get-SweepPlan -ModuleName TtlSweeper { throw [System.InvalidOperationException]::new('the secret detail of a failure') }
        $failed = Invoke-SweepScript -Argument @{ SubscriptionId = $script:Sub }
        $failed.ExitCode | Should -Be 1
        $failed.ErrorText | Should -Not -Match 'secret detail'
        Mock Get-SweepPlan -ModuleName TtlSweeper { throw [System.ArgumentException]::new('the plan refused its input') }
        (Invoke-SweepScript -Argument @{ SubscriptionId = $script:Sub }).ExitCode | Should -Be 2
        $script:AzureCalls.Count | Should -Be 0
    }
}

Describe 'Invoke-SweepChildScript: the real process path' {
    BeforeEach {
        Mock Invoke-ScanAzRest -ModuleName TtlSweeper { throw 'no Azure call is expected' }
        $script:Folder = Join-Path $TestDrive ('child-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:Folder
    }

    It 'runs a child script with -Confirm:$false although the script confirms at High impact, and hands over its arguments, exit code and text' {
        $fake = New-SweeperChildScript -Folder $script:Folder -Name 'ok' -ExitCode 0 -Text 'a line of output'
        $argument = @('-TwinRg', 'rg-forge-dt-dr-20261025-62a956fd', '-SubscriptionId', $script:Sub, '-ArtifactDir', (Join-Path $script:Folder 'a folder'), '-Confirm:$false')
        $result = InModuleScope TtlSweeper -Parameters @{ Path = $fake.Path; Argument = $argument } { Invoke-SweepChildScript -Path $Path -Argument $Argument -TimeoutSeconds 120 }
        $result.TimedOut | Should -BeFalse
        $result.ExitCode | Should -Be 0
        $result.Output | Should -Match 'a line of output'
        $logged = [System.IO.File]::ReadAllText($fake.Log)
        $logged | Should -Match 'TwinRg'
        $logged | Should -Match 'SubscriptionId'
        $logged | Should -Match 'ArtifactDir'
        $logged | Should -Match 'dry=False'
    }

    It 'is refused by the confirmation of the child without -Confirm:$false (the negative control), so the argument is what lets the delete through' {
        $fake = New-SweeperChildScript -Folder $script:Folder -Name 'refused' -ExitCode 0
        $result = InModuleScope TtlSweeper -Parameters @{ Path = $fake.Path } { Invoke-SweepChildScript -Path $Path -Argument @('-TwinRg', 'rg-x') -TimeoutSeconds 120 }
        $result.ExitCode | Should -Not -Be 0
        Test-Path -LiteralPath $fake.Log | Should -BeFalse
    }

    It 'passes -DryRun through and returns the exit code of a failing child with its text' {
        $fake = New-SweeperChildScript -Folder $script:Folder -Name 'fails' -ExitCode 3 -Text 'ERROR: 403 Forbidden'
        $result = InModuleScope TtlSweeper -Parameters @{ Path = $fake.Path } { Invoke-SweepChildScript -Path $Path -Argument @('-TwinRg', 'rg-x', '-Confirm:$false', '-DryRun') -TimeoutSeconds 120 }
        $result.ExitCode | Should -Be 3
        $result.Output | Should -Match '403'
        [System.IO.File]::ReadAllText($fake.Log) | Should -Match 'dry=True'
    }

    It 'stops a child script that outlasts its timeout and says so' {
        $path = Join-Path $script:Folder 'sleeper.ps1'
        [System.IO.File]::WriteAllText($path, "Start-Sleep -Seconds 120`nexit 0`n")
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $result = InModuleScope TtlSweeper -Parameters @{ Path = $path } { Invoke-SweepChildScript -Path $Path -Argument @() -TimeoutSeconds 5 }
        $watch.Stop()
        $result.TimedOut | Should -BeTrue
        $result.ExitCode | Should -Be -1
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 100
    }
}

Describe 'the ttl-sweeper adapter: a read-only tag-coverage check, never a deletion' {
    BeforeAll {
        function Set-Children {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test: it changes a fake in memory.')]
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'It sets the children of one group.')]
            param([int]$Tagged, [int]$Untagged)
            $tag = Get-ForgeRunTag -RunId $script:RunA -TtlMinutes 60 -Now (New-SweeperClock)
            $children = @()
            if ($Tagged -gt 0) { $children += @(1..$Tagged | ForEach-Object { New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name ('sttagged{0}' -f $_) -Group $script:GroupA -Tag $tag }) }
            if ($Untagged -gt 0) { $children += @(1..$Untagged | ForEach-Object { New-SweeperRowObject -Type 'Microsoft.Network/virtualNetworks' -Name ('vnetuntagged{0}' -f $_) -Group $script:GroupA -Tag $null }) }
            $script:World.Pages[$script:ListPath] = @((ConvertTo-SweeperObject -Value ([pscustomobject]@{ value = $children })))
        }
    }

    BeforeEach {
        $script:World = New-SweeperWorld
        Mock Invoke-ScanAzRest -ModuleName StageOrchestrator { throw 'the network list is not read in a test' }
        # The adapter script is on the call stack while the mock runs, where $script: is not the scope of this file: the fake world travels on the context.
        Mock Invoke-ScanAzRest -ModuleName TtlSweeper { Resolve-SweeperArmCall -World $Context.SweeperWorld -Uri $Uri }
        $script:Context = New-StageContext -Stage score -RunId $script:RunA -SubscriptionId $script:Sub -Region 'westus' -SourceCellRg 'rg-contoso-source' -TwinRg $script:GroupA -CellType validation-twin -ArtifactsDir (Join-Path $TestDrive 'artifacts')
        Add-Member -InputObject $script:Context -NotePropertyName SweeperWorld -NotePropertyValue $script:World
        $script:ListPath = ('/subscriptions/{0}/resourceGroups/{1}/resources' -f $script:Sub, $script:GroupA).ToLowerInvariant()
    }

    It 'returns nothing for -Preflight and sends no call' {
        $rows = @(& $script:AdapterPath -Context $script:Context -Options @{} -Preflight)
        $rows.Count | Should -Be 0
        $script:World.Calls.Count | Should -Be 0
    }

    It 'is complete when every resource carries the run tags (and for a group with no resource), and the result passes Test-StageModuleResult' -ForEach @(@{ Tagged = 3; Untagged = 0 }, @{ Tagged = 0; Untagged = 0 }) {
        Set-Children -Tagged $Tagged -Untagged $Untagged
        $result = @(& $script:AdapterPath -Context $script:Context -Options @{})
        $result.Count | Should -Be 1
        $check = Test-StageModuleResult -Result $result[0]
        $check.Valid | Should -BeTrue
        @($check.Warnings).Count | Should -Be 0
        $result[0].stage | Should -BeExactly 'score'
        $result[0].module.id | Should -BeExactly 'ttl-sweeper'
        $result[0].module.class | Should -BeExactly 'lifecycle-job'
        $result[0].module.maturity | Should -BeExactly 'ga'
        $result[0].coverage.state | Should -BeExactly 'complete'
        $result[0].coverage.scope.total | Should -Be $Tagged
        @($result[0].findings).Count | Should -Be 0
    }

    It 'is partial with tag-missing, the counts and one medium finding of the configuration category when a resource lacks the tags, and names no resource' {
        Set-Children -Tagged 2 -Untagged 1
        $result = @(& $script:AdapterPath -Context $script:Context -Options @{})
        $result.Count | Should -Be 1
        (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
        $result[0].coverage.state | Should -BeExactly 'partial'
        $result[0].coverage.reason | Should -BeExactly 'tag-missing'
        $result[0].coverage.scope.total | Should -Be 3
        $result[0].coverage.scope.failed | Should -Be 1
        $result[0].coverage.fraction | Should -BeGreaterThan 0.66
        $result[0].coverage.fraction | Should -BeLessThan 0.67
        @($result[0].findings).Count | Should -Be 1
        $result[0].findings[0].category | Should -BeExactly 'configuration'
        $result[0].findings[0].severity | Should -BeExactly 'medium'
        $result[0].findings[0].title | Should -Match '1 of 3 resources'
        $json = ConvertTo-Json -InputObject $result[0] -Depth 8
        $json | Should -Not -Match 'vnetuntagged|sttagged|rg-forge-dt|00000000-0000-0000-0000'
    }

    It 'counts a resource whose tags name another run as lacking the tags of this one' {
        $other = Get-ForgeRunTag -RunId 'dr-20261025-cff21b4e' -TtlMinutes 60 -Now (New-SweeperClock)
        $script:World.Pages[$script:ListPath] = @((ConvertTo-SweeperObject -Value ([pscustomobject]@{ value = @((New-SweeperRowObject -Type 'Microsoft.Storage/storageAccounts' -Name 'stother' -Group $script:GroupA -Tag $other)) })))
        $result = @(& $script:AdapterPath -Context $script:Context -Options @{})
        $result[0].coverage.state | Should -BeExactly 'partial'
        $result[0].coverage.scope.failed | Should -Be 1
    }

    It 'is unavailable (<Reason>) when the read answers <Status>, and the result passes Test-StageModuleResult with no warning' -ForEach @(
        @{ Status = 401; Reason = 'role' }, @{ Status = 403; Reason = 'role' }, @{ Status = 500; Reason = 'engine-error' }, @{ Status = 404; Reason = 'engine-error' }
    ) {
        $script:World.Pages[$script:ListPath] = $Status
        $result = @(& $script:AdapterPath -Context $script:Context -Options @{})
        $result.Count | Should -Be 1
        $check = Test-StageModuleResult -Result $result[0]
        $check.Valid | Should -BeTrue
        @($check.Warnings).Count | Should -Be 0
        $result[0].coverage.state | Should -BeExactly 'unavailable'
        $result[0].coverage.reason | Should -BeExactly $Reason
        @($result[0].findings).Count | Should -Be 0
    }

    It 'is unavailable (timeout) when the deadline of the context passes during the read' {
        Mock Invoke-ScanAzRest -ModuleName TtlSweeper { throw [ScanDeadlineExceeded]::new('The deadline passed.') }
        $result = @(& $script:AdapterPath -Context $script:Context -Options @{})
        $result[0].coverage.reason | Should -BeExactly 'timeout'
        (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
    }

    It 'sends GET calls only' {
        Set-Children -Tagged 1 -Untagged 1
        $null = & $script:AdapterPath -Context $script:Context -Options @{}
        $script:World.Methods.Count | Should -BeGreaterThan 0
        @($script:World.Methods | Where-Object { $_ -cne 'GET' }).Count | Should -Be 0
    }

    It 'holds no delete, no write and no option: it reads no member of $Options' {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:AdapterPath, [ref]$null, [ref]$null)
        $uses = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -ceq 'Options' }, $true)
        @($uses).Count | Should -Be 1 -Because 'the only mention of $Options is its declaration in the param block'
        $text = [System.IO.File]::ReadAllText($script:AdapterPath)
        $text | Should -Not -Match '(?i)-Method\s+(DELETE|PUT|POST|PATCH)|Remove-|\.Delete\('
    }
}

Describe 'the ttl-sweeper descriptor' {
    BeforeAll {
        $script:Descriptor = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:DescriptorPath)) -Depth 20
    }

    It 'passes the stage-module descriptor schema, sits in the folder of its stage and is named after its id' {
        $text = [System.IO.File]::ReadAllText($script:DescriptorPath)
        (Test-Json -Json $text -Schema ([System.IO.File]::ReadAllText($script:DescriptorSchemaPath)) -ErrorAction SilentlyContinue) | Should -BeTrue
        [System.IO.Path]::GetFileNameWithoutExtension($script:DescriptorPath) | Should -BeExactly $script:Descriptor.id
        [System.IO.Path]::GetFileName([System.IO.Path]::GetDirectoryName($script:DescriptorPath)) | Should -BeExactly $script:Descriptor.stage
    }

    It 'has the stage, id, class, maturity and group that the Stage modules table lists' {
        '{0}|{1}|{2}|{3}|{4}' -f $script:Descriptor.stage, $script:Descriptor.id, $script:Descriptor.class, $script:Descriptor.maturity, $script:Descriptor.group | Should -BeExactly 'score|ttl-sweeper|lifecycle-job|ga|drill-lifecycle'
    }

    It 'follows the one skeleton of the four lifecycle descriptors: weight 0, off and advisory in all five CELL types, no egress, the script that exists' {
        $script:Descriptor.tier | Should -BeExactly 'P1'
        $script:Descriptor.status | Should -BeExactly 'in-development'
        $script:Descriptor.native | Should -BeTrue
        $script:Descriptor.weight | Should -Be 0
        @($script:Descriptor.appliesTo) | Should -Be @('environment')
        $script:Descriptor.verdictSource | Should -BeExactly 'control-plane'
        @($script:Descriptor.egress).Count | Should -Be 0
        @($script:Descriptor.retires).Count | Should -Be 0
        @($script:Descriptor.docs) | Should -Be @('S01', 'S04', 'S05', 'S06', 'S12')
        $cells = @($script:Descriptor.defaults.byCellType.PSObject.Properties)
        $cells.Count | Should -Be 5
        foreach ($cell in $cells) { $cell.Value | ConvertTo-Json -Compress | Should -BeExactly '{"enabled":false,"mode":"advisory","required":false}' }
        $script:Descriptor.billing.model | Should -BeExactly 'episodic'
        $script:Descriptor.implementation.script | Should -BeExactly 'ttl-sweeper.ps1'
        Test-Path -LiteralPath (Join-Path (Split-Path -Parent $script:AdapterPath) $script:Descriptor.implementation.script) | Should -BeTrue
    }

    It 'lists the two standing roles of the module and names the two apply-only roles in its description only' {
        @($script:Descriptor.identityRoles | ForEach-Object { '{0}|{1}|{2}' -f $_.kind, $_.name, $_.scope }) | Should -Be @('builtin|Reader|subscription', 'builtin|Log Analytics Reader|workspace')
        $script:Descriptor.prerequisites[0].description | Should -Match 'Forge Drill Sweeper'
        $script:Descriptor.prerequisites[0].description | Should -Match 'Role Based Access Control Administrator'
        $script:Descriptor.prerequisites[0].description | Should -Match 'enableSweeperApply'
        @($script:Descriptor.identityRoles | Where-Object { $_.name -match 'Sweeper|Administrator' }).Count | Should -Be 0
    }

    It 'declares the reasons that the adapter returns: role as the prerequisite, tag-missing, engine-error and timeout as reasons, and no option' {
        @($script:Descriptor.prerequisites | ForEach-Object { '{0}|{1}' -f $_.id, $_.kind }) | Should -Be @('role|rbac')
        @($script:Descriptor.reasons) | Should -Be @('tag-missing', 'engine-error', 'timeout')
        @($script:Descriptor.options.schema.properties.PSObject.Properties).Count | Should -Be 0
        $script:Descriptor.options.schema.additionalProperties | Should -BeFalse
    }
}
