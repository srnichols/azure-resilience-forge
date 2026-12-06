#Requires -Version 7.4
#Requires -Modules Pester

# The drift engine. The fourth of the four files of its tests (DriftEngine.Tests.ps1 says what the four hold; DriftEngine.Controls.Tests.ps1 is not in this repository yet): the second half of the Describe of the Resource Graph door, over the fake of the
# one door that DriftEngineTestSupport.ps1 holds: the poll for the twin, the source taken from the topology document, the preflight, the entrypoint of the stage module (drift-engine.ps1, its committed module
# results and its artifact), the stage module through the orchestrator (the gate) and the descriptor (drift-engine.json and the committed fixtures). DriftEngine.Door.Tests.ps1 holds
# the first half of the Describe, under the same name. The Context of the descriptor reads $script:ScriptPath, which the Context of the entrypoint sets, so the two stay in this file and in this order.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The fakes and the handlers take the arguments of the command that they stand for, and use some of them')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'New-* here build test data and change no state')]
param()

BeforeDiscovery {
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $fixtureDir = Join-Path $repoRoot 'tests' 'twin-fidelity' 'fixtures' 'drift'

    $script:ModuleResultFile = @(Get-ChildItem -LiteralPath (Join-Path $fixtureDir 'module-results') -Filter '*.json' -File | Sort-Object -Property Name | ForEach-Object { @{ Name = $_.Name; Path = $_.FullName } })
    $script:FixtureFile = @(Get-ChildItem -LiteralPath $fixtureDir -Filter '*.json' -File -Recurse | Sort-Object -Property FullName | ForEach-Object { @{ Name = [System.IO.Path]::GetRelativePath($fixtureDir, $_.FullName).Replace('\', '/'); Path = $_.FullName } })
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'DriftEngineTestSupport.ps1')
}

AfterAll {
    Restore-DriftEngineTestEnvironment
}

Describe 'Resource Graph through the one door (faked): the queries, the retry, the options, the groups and the run' {
    Context 'the poll for the twin: the group row first, then the names that the plan builds, on the clock and the sleeper of the test' {
        It 'follows the clock: <Name> waits <Waits> and sends <Queries> queries' -ForEach @(
            @{ Name = 'a twin that converges on the third read'; ConvergeAt = 3; Options = @{}; Waits = '5,5'; Queries = 8; State = 'complete'; Detail = '' }
            @{ Name = 'a twin that converges on the first read'; ConvergeAt = 1; Options = @{}; Waits = ''; Queries = 4; State = 'complete'; Detail = '' }
            @{ Name = 'a twin that never converges in 12 seconds'; ConvergeAt = 0; Options = @{ convergeSeconds = 12 }; Waits = '5,5,2'; Queries = 9; State = 'unavailable'; Detail = 'not-converged' }
            @{ Name = 'a twin that never converges, read once'; ConvergeAt = 0; Options = @{ convergeSeconds = 0 }; Waits = ''; Queries = 3; State = 'unavailable'; Detail = 'not-converged' }
            @{ Name = 'a twin that never converges in 5 seconds'; ConvergeAt = 0; Options = @{ convergeSeconds = 5 }; Waits = '5'; Queries = 5; State = 'unavailable'; Detail = 'not-converged' }
            @{ Name = 'a twin that never converges in 1 second'; ConvergeAt = 0; Options = @{ convergeSeconds = 1 }; Waits = '1'; Queries = 5; State = 'unavailable'; Detail = 'not-converged' }
        ) {
            $script:ConvergeAt = $ConvergeAt
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resources' -and $Group -ceq 'rg-2') {
                    $reads = @($State.Call | Where-Object { $_.Table -ceq 'resources' -and $_.Group -ceq 'rg-2' }).Count
                    if ($script:ConvergeAt -eq 0 -or $reads -lt $script:ConvergeAt) { return [pscustomobject]@{ Rows = @($State.Rows['resources:rg-2'][0]); Truncated = $false } }
                }
            }
            $clock = New-FakeClock
            $run = Invoke-Engine -Context (New-ReadyContext) -Options $Options -Clock $clock
            (@($clock.Sleep) -join ',') | Should -BeExactly $Waits
            $run.Queries | Should -Be $Queries
            $run.State | Should -BeExactly $State
            if ($Detail.Length -gt 0) {
                $run.Reason | Should -BeExactly 'drift-side-unreadable'
                $run.Detail | Should -BeExactly $Detail
                $run.Drift.state | Should -BeExactly 'unknown'
                $run.Drift.sides.twin | Should -BeExactly 'unreadable'
                @($run.Drift.categories[0..3] | ForEach-Object { '{0}/{1}' -f $_.state, $_.reason } | Select-Object -Unique) | Should -Be @('unknown/not-converged')
            }
        }

        It 'matches the names that the plan builds by type and name ignoring case: <Name>' -ForEach @(
            @{ Name = 'a plan in upper case and a twin in lower case'; PlanUpper = $true; RowsUpper = $false }
            @{ Name = 'a plan in lower case and a twin in upper case'; PlanUpper = $false; RowsUpper = $true }
        ) {
            $script:RowsUpper = $RowsUpper
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resources' -and $Group -ceq 'rg-2' -and $script:RowsUpper) {
                    $upper = @($State.Rows['resources:rg-2'] | ForEach-Object {
                            $row = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $_ -Depth 30) -Depth 30
                            $row.name = ([string]$row.name).ToUpperInvariant()
                            $row.type = ([string]$row.type).ToUpperInvariant()
                            $row
                        })
                    return [pscustomobject]@{ Rows = $upper; Truncated = $false }
                }
            }
            $clock = New-FakeClock
            $context = New-DriftContext
            $plan = Get-Fixture -Relative 'plan/twin-builder.plan.json'
            if ($PlanUpper) {
                foreach ($word in @('vnet-1', 'nsg-1', 'rt-1', 'zone-1', 'zone-2', 'id-91', 'vm-91', 'nic-91', 'disk-91')) { $plan = $plan.Replace('"' + $word + '"', '"' + $word.ToUpperInvariant() + '"') }
            }
            Install-Plan -Context $context -Text $plan
            $run = Invoke-Engine -Context $context -Clock $clock
            @($clock.Sleep) | Should -HaveCount 0
            $run.State | Should -BeExactly 'complete'
            $run.Queries | Should -Be 4
        }

        It 'reads the group row of the twin before its resources, on every turn' {
            $script:ConvergeAt = 0
            $fake = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resources' -and $Group -ceq 'rg-2') { return [pscustomobject]@{ Rows = @($State.Rows['resources:rg-2'][0]); Truncated = $false } }
            }
            $null = Invoke-Engine -Context (New-ReadyContext) -Options @{ convergeSeconds = 5 }
            Get-CallLine -State $fake | Should -Be @('resourcecontainers:rg-1', 'resourcecontainers:rg-2', 'resources:rg-2', 'resourcecontainers:rg-2', 'resources:rg-2')
        }

        It 'waits for a twin group that is absent, and gives E2 when it is still absent at the bound: 7 seconds are 5 and 2' {
            $null = Install-GraphFake -MissingGroup @('rg-2')
            $clock = New-FakeClock
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ convergeSeconds = 7 } -Clock $clock
            (@($clock.Sleep) -join ',') | Should -BeExactly '5,2'
            $run.Queries | Should -Be 4
            $run.Reason | Should -BeExactly 'twin-not-provisioned'
            $run.Drift.state | Should -BeExactly 'skipped'
        }

        It 'goes on when the group of the twin appears while the poll waits' {
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resourcecontainers' -and $Group -ceq 'rg-2') {
                    $reads = @($State.Call | Where-Object { $_.Table -ceq 'resourcecontainers' -and $_.Group -ceq 'rg-2' }).Count
                    if ($reads -lt 2) { return [pscustomobject]@{ Rows = @(); Truncated = $false } }
                }
            }
            $clock = New-FakeClock
            $run = Invoke-Engine -Context (New-ReadyContext) -Clock $clock
            (@($clock.Sleep) -join ',') | Should -BeExactly '5'
            $run.Queries | Should -Be 5
            $run.State | Should -BeExactly 'complete'
        }

        It 'ends at the deadline of the context when that comes first: a deadline 8 seconds away waits 5 and 3, and says timeout with no document' {
            $script:ConvergeAt = 0
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resources' -and $Group -ceq 'rg-2') { return [pscustomobject]@{ Rows = @($State.Rows['resources:rg-2'][0]); Truncated = $false } }
            }
            $clock = New-FakeClock
            $context = New-DriftContext -DeadlineUtc $clock.Now.AddSeconds(8)
            Install-Plan -Context $context
            $run = Invoke-Engine -Context $context -Clock $clock
            (@($clock.Sleep) -join ',') | Should -BeExactly '5,3'
            $run.Queries | Should -Be 5
            $run.State | Should -BeExactly 'unavailable'
            $run.Reason | Should -BeExactly 'timeout'
            $run.Drift | Should -BeNullOrEmpty
        }

        It 'ends at the bound of convergeSeconds when that comes first: a deadline 100 seconds away does not matter to 5' {
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resources' -and $Group -ceq 'rg-2') { return [pscustomobject]@{ Rows = @($State.Rows['resources:rg-2'][0]); Truncated = $false } }
            }
            $clock = New-FakeClock
            $context = New-DriftContext -DeadlineUtc $clock.Now.AddSeconds(100)
            Install-Plan -Context $context
            $run = Invoke-Engine -Context $context -Options @{ convergeSeconds = 5 } -Clock $clock
            (@($clock.Sleep) -join ',') | Should -BeExactly '5'
            $run.Detail | Should -BeExactly 'not-converged'
        }

        It 'matches the names that the plan builds ignoring case, by type and by name: a machine named as the plan wants but of another type does not count' {
            $fake = Install-GraphFake
            foreach ($row in $fake.Rows['resources:rg-2']) { $row.name = $row.name.ToUpperInvariant() }
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ convergeSeconds = 0 }
            $run.Detail | Should -BeNullOrEmpty
            $run.Queries | Should -Be 4

            $fake = Install-GraphFake
            @($fake.Rows['resources:rg-2'] | Where-Object { $_.name -ceq 'vm-91' })[0].type = 'microsoft.compute/disks'
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ convergeSeconds = 0 }
            $run.Detail | Should -BeExactly 'not-converged'
        }

        It 'does not wait for a resource that the twin has and the plan does not build: extra resources are not looked at' {
            $fake = Install-GraphFake
            $fake.Rows['resources:rg-2'] = @($fake.Rows['resources:rg-2']) + [pscustomobject]@{ id = 'x'; name = 'extra-1'; type = 'microsoft.network/natgateways'; location = 'westus'; properties = [pscustomobject]@{}; tags = [pscustomobject]@{} }
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ convergeSeconds = 0 }
            $run.Detail | Should -BeNullOrEmpty
            $run.Drift.categories[0].controls.changed | Should -Be 1
        }

        It 'stops the poll when a read of the twin is cut, and says max-items' {
            $script:CutAt = 2
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resources' -and $Group -ceq 'rg-2') {
                    $reads = @($State.Call | Where-Object { $_.Table -ceq 'resources' -and $_.Group -ceq 'rg-2' }).Count
                    if ($reads -lt $script:CutAt) { return [pscustomobject]@{ Rows = @($State.Rows['resources:rg-2'][0]); Truncated = $false } }
                    return [pscustomobject]@{ Rows = @($State.Rows['resources:rg-2']); Truncated = $true }
                }
            }
            $clock = New-FakeClock
            $run = Invoke-Engine -Context (New-ReadyContext) -Clock $clock
            $run.Reason | Should -BeExactly 'max-items'
            (@($clock.Sleep) -join ',') | Should -BeExactly '5'
        }

        It 'ends by itself when the clock never moves: the counter of the poll is the guard' {
            $script:ConvergeAt = 0
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resources' -and $Group -ceq 'rg-2') { return [pscustomobject]@{ Rows = @($State.Rows['resources:rg-2'][0]); Truncated = $false } }
            }
            $stuck = [pscustomobject]@{ Sleep = [System.Collections.Generic.List[double]]::new() }
            $moment = [datetime]::new(2026, 11, 11, 10, 0, 0, [System.DateTimeKind]::Utc)
            $stuck | Add-Member -NotePropertyName UtcNow -NotePropertyValue ({ $moment }.GetNewClosure())
            $stuck | Add-Member -NotePropertyName Sleeper -NotePropertyValue ({ param([double]$Seconds) $stuck.Sleep.Add($Seconds) }.GetNewClosure())
            $run = Invoke-Engine -Context (New-ReadyContext) -Options @{ convergeSeconds = 3 } -Clock $stuck
            $run.Detail | Should -BeExactly 'not-converged'
            @($stuck.Sleep).Count | Should -BeLessOrEqual 10
        }
    }

    Context 'the source taken from the topology document (sourceFrom topology)' {
        BeforeAll {
            function New-TopologyContext {
                $context = New-ReadyContext
                Install-Topology -Context $context -Text (New-TopologyText)
                $context
            }

            function New-ExtraRow {
                param([string]$Type, [string]$Name)
                [pscustomobject]@{ id = "/subscriptions/<subscription-id>/resourceGroups/rg-2/providers/$Type/$Name"; name = $Name; type = $Type.ToLowerInvariant(); location = 'westus'; resourceGroup = 'rg-2'; sku = [pscustomobject]@{ name = 'Premium_LRS' }; tags = [pscustomobject]@{}; properties = [pscustomobject]@{} }
            }
        }

        It 'reads the twin only, in two queries, and scores what the document describes: partial, a lower bound, encryption and tags unknown as source-not-in-topology' {
            $fake = Install-GraphFake
            $run = Invoke-Engine -Context (New-TopologyContext) -Options @{ sourceFrom = 'topology' }
            $run.State | Should -BeExactly 'partial'
            $run.Reason | Should -BeExactly 'drift-side-unreadable'
            $run.Queries | Should -Be 2
            Get-CallLine -State $fake | Should -Be @('resourcecontainers:rg-2', 'resources:rg-2')
            $run.Drift.state | Should -BeExactly 'scored'
            $run.Drift.score.lowerBound | Should -BeTrue
            $run.Drift.score.ratioPercent | Should -Be 0
            $run.Drift.severity | Should -BeExactly 'ok'
            @($run.Drift.categories | ForEach-Object { '{0}|{1}|{2}|{3}|{4}' -f $_.id, $_.state, $_.reason, $_.controls.total, $_.controls.changed }) | Should -Be @(
                'networking|compared||10|0'
                'sku-size|not-applicable|no-controls|0|0'
                'encryption|unknown|source-not-in-topology|0|0'
                'tags|unknown|source-not-in-topology|0|0'
                'rbac|not-applicable|by-design|0|0'
                'policies|not-applicable|by-design|0|0'
            )
            @($run.Drift.allowances).Count | Should -Be 15
            $run.Drift.sides.source | Should -BeExactly 'read'
            (Test-TwinDriftResult -Result $run.Drift).Valid | Should -BeTrue
        }

        It 'leaves rbac and policies unknown as well in the full profile, and reads no role and no policy table' {
            $fake = Install-GraphFake
            $run = Invoke-Engine -Context (New-TopologyContext) -Options @{ sourceFrom = 'topology'; profile = 'full' }
            $run.State | Should -BeExactly 'partial'
            Get-CallLine -State $fake | Should -Be @('resourcecontainers:rg-2', 'resources:rg-2')
            @($run.Drift.categories | ForEach-Object { '{0}|{1}|{2}' -f $_.id, $_.state, $_.reason }) | Should -Be @(
                'networking|compared|'
                'sku-size|not-applicable|no-controls'
                'encryption|unknown|source-not-in-topology'
                'tags|unknown|source-not-in-topology'
                'rbac|unknown|source-not-in-topology'
                'policies|unknown|source-not-in-topology'
            )
        }

        It 'finds a difference in the twin: a changed next hop type is 1 of 10' {
            $fake = Install-GraphFake
            Set-RowValue -Row $fake.Rows['resources:rg-2'] -Name 'rt-1' -Path 'properties.routes[name=route-2].properties.nextHopType' -Json '"VirtualAppliance"'
            $run = Invoke-Engine -Context (New-TopologyContext) -Options @{ sourceFrom = 'topology' }
            $run.Drift.score.ratioPercent | Should -Be 10
            (Get-CategoryRun -Run $run -Id 'networking').changes[0].controlId | Should -BeExactly 'networking/route/route-2'
        }

        It 'does not read the source group: a source group that does not exist is not E1 here' {
            $fake = Install-GraphFake -MissingGroup @('rg-1')
            $run = Invoke-Engine -Context (New-TopologyContext) -Options @{ sourceFrom = 'topology' }
            $run.State | Should -BeExactly 'partial'
            @($fake.Call | Where-Object { $_.Group -ceq 'rg-1' }) | Should -HaveCount 0
        }

        It 'counts a disk that only the twin has as an orphan when the source is read live, and leaves it alone when the source is the document, which does not describe disks' {
            $fake = Install-GraphFake
            $fake.Rows['resources:rg-2'] = @($fake.Rows['resources:rg-2']) + (New-ExtraRow -Type 'Microsoft.Compute/disks' -Name 'disk-92')
            $live = Invoke-Engine -Context (New-ReadyContext)
            (Get-CategoryRun -Run $live -Id 'sku-size').changes[0].controlId | Should -BeExactly 'sku-size/disk/disk-92'
            $fromDocument = Invoke-Engine -Context (New-TopologyContext) -Options @{ sourceFrom = 'topology' }
            (Get-CategoryRun -Run $fromDocument -Id 'sku-size').state | Should -BeExactly 'not-applicable'
        }
    }

    Context 'the preflight: the options, the groups and one query' {
        It 'sends one query, for the source group, and says complete, with no plan and nothing written' {
            $fake = Install-GraphFake
            $context = New-DriftContext
            $run = Invoke-Engine -Context $context -Preflight
            $run.State | Should -BeExactly 'complete'
            $run.Queries | Should -Be 1
            Get-CallLine -State $fake | Should -Be @('resourcecontainers:rg-1')
            $run.Drift | Should -BeNullOrEmpty
            Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse
        }

        It 'queries the twin group when the source is the topology document' {
            $fake = Install-GraphFake
            $run = Invoke-Engine -Context (New-DriftContext) -Options @{ sourceFrom = 'topology' } -Preflight
            $run.State | Should -BeExactly 'complete'
            Get-CallLine -State $fake | Should -Be @('resourcecontainers:rg-2')
        }

        It 'does not call a source group that does not exist a failure: the body scores it as E1' {
            $null = Install-GraphFake -MissingGroup @('rg-1')
            (Invoke-Engine -Context (New-DriftContext) -Preflight).State | Should -BeExactly 'complete'
        }

        It 'says customer-config and sends nothing for a bad option, and for a bad group' {
            $fake = Install-GraphFake
            $run = Invoke-Engine -Context (New-DriftContext) -Options @{ profile = 'x' } -Preflight
            $run.Reason | Should -BeExactly 'customer-config'
            $run.Detail | Should -BeExactly 'profile-option'
            $context = New-DriftContext
            $context.TwinRg = 'bad name'
            (Invoke-Engine -Context $context -Preflight).Detail | Should -BeExactly 'group-name'
            @($fake.Call) | Should -HaveCount 0
        }

        It 'says <Reason> with the detail <Detail> when the query fails with <Status>' -ForEach @(
            @{ Status = 403; Reason = 'role'; Detail = 'http-403' }
            @{ Status = 401; Reason = 'role'; Detail = 'http-401' }
            @{ Status = 500; Reason = 'drift-side-unreadable'; Detail = 'http-500' }
            @{ Status = 404; Reason = 'drift-side-unreadable'; Detail = 'http-404' }
        ) {
            $script:FaultStatus = $Status
            $null = Install-GraphFake -Handler { param($Table, $Group, $Index, $State, $Query) throw (New-ScanFailure -Status $script:FaultStatus) }
            $run = Invoke-Engine -Context (New-DriftContext) -Preflight
            $run.State | Should -BeExactly 'unavailable'
            $run.Reason | Should -BeExactly $Reason
            $run.Detail | Should -BeExactly $Detail
        }

        It 'sends the query again after a 429 and gives up after three: <Name>' -ForEach @(
            @{ Name = 'one 429'; Times = 1; State = 'complete'; Queries = 2; Waits = '1' }
            @{ Name = 'three 429'; Times = 3; State = 'unavailable'; Queries = 3; Waits = '1,2' }
        ) {
            $script:FaultTimes = $Times
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Index -lt $script:FaultTimes) { throw (New-ScanFailure -Status 429) }
            }
            $clock = New-FakeClock
            $run = Invoke-Engine -Context (New-DriftContext) -Clock $clock -Preflight
            $run.State | Should -BeExactly $State
            $run.Queries | Should -Be $Queries
            (@($clock.Sleep) -join ',') | Should -BeExactly $Waits
        }

        It 'says timeout when the deadline has passed' {
            $null = Install-GraphFake
            $clock = New-FakeClock
            $context = New-DriftContext -DeadlineUtc $clock.Now.AddSeconds(-1)
            (Invoke-Engine -Context $context -Clock $clock -Preflight).Reason | Should -BeExactly 'timeout'
        }
    }

    Context 'drift-engine.ps1: the stage module entrypoint' {
        BeforeAll {
            $script:ScriptPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'deploy' 'drift-engine.ps1'
            $script:ArtifactRelative = 'stage-modules/deploy/drift-engine.drift.json'

            function Invoke-Entrypoint {
                param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)
                & $script:ScriptPath -Context $Context -Options $Options -Preflight:$Preflight
            }

            function Get-ArtifactFile {
                param([Parameter(Mandatory)][pscustomobject]$Context)
                Join-Path $Context.ArtifactsDir ($script:ArtifactRelative -replace '/', [System.IO.Path]::DirectorySeparatorChar)
            }

            function Find-CommandCall {
                param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$NamePattern)
                $tree = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
                @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object { $_.GetCommandName() -match $NamePattern } | ForEach-Object { '{0}:{1}' -f $_.GetCommandName(), $_.Extent.StartLineNumber })
            }

            # The members of a module result that a committed fixture keeps: everything but the three times, which differ from run to run.
            function Get-ResultCore {
                param([Parameter(Mandatory)][object]$Result)
                ConvertTo-ScanJson -Depth 20 -InputObject ([pscustomobject][ordered]@{
                        schemaVersion = $Result.schemaVersion; stage = $Result.stage; module = $Result.module; mode = $Result.mode; required = $Result.required
                        coverage = $Result.coverage; findings = $Result.findings; measurements = $Result.measurements
                        evidence = $(if ($null -ne $Result.PSObject.Properties['evidence']) { $Result.evidence } else { 'none' })
                        cost = $(if ($null -ne $Result.PSObject.Properties['cost']) { $Result.cost } else { 'none' })
                    })
            }

            function Get-FixtureCore {
                param([Parameter(Mandatory)][string]$Name)
                Get-ResultCore -Result (ConvertFrom-Json -InputObject (Get-Fixture -Relative "module-results/$Name") -Depth 30)
            }

            # The scenarios that the committed module results come from: the fake door, the options and the file.
            function Invoke-Scenario {
                param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][object]$Context)
                switch ($Name) {
                    'complete-ok.json' { $null = Install-GraphFake; $options = @{} }
                    'complete-warn-finding.json' { $null = Install-GraphFake; $options = @{ profile = 'full'; thresholdBasis = 'weighted' } }
                    'complete-critical-source-absent.json' { $null = Install-GraphFake -MissingGroup @('rg-1'); $options = @{} }
                    'partial-max-items.json' {
                        $null = Install-GraphFake -Handler { param($Table, $Group, $Index, $State, $Query) if ($Table -ceq 'policyresources') { [pscustomobject]@{ Rows = @($State.Rows[('{0}:{1}' -f $Table, $Group)]); Truncated = $true } } }
                        $options = @{ profile = 'full' }
                    }
                    'unavailable-twin-not-provisioned.json' { $null = Install-GraphFake -MissingGroup @('rg-2'); $options = @{ convergeSeconds = 0 } }
                    'unavailable-role.json' {
                        $null = Install-GraphFake -Handler { param($Table, $Group, $Index, $State, $Query) if ($Table -ceq 'resources' -and $Group -ceq 'rg-2') { throw (New-ScanFailure -Status 403 -Code 'AuthorizationFailed') } }
                        $options = @{ convergeSeconds = 0 }
                    }
                }
                Invoke-Entrypoint -Context $Context -Options $options
            }
        }

        It 'follows the entrypoint of a stage module: -Context mandatory, -Options a hashtable, -Preflight a switch, and nothing else' {
            $parameter = (Get-Command $script:ScriptPath).Parameters
            @($parameter['Context'].Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] })[0].Mandatory | Should -BeTrue
            $parameter['Context'].ParameterType | Should -Be ([pscustomobject])
            $parameter['Options'].ParameterType | Should -Be ([hashtable])
            $parameter['Preflight'].SwitchParameter | Should -BeTrue
            @($parameter.Keys | Where-Object { $_ -notin [System.Management.Automation.Cmdlet]::CommonParameters } | Sort-Object) | Should -Be @('Context', 'Options', 'Preflight')
        }

        It 'reaches Azure only through the module: <File> calls no az, REST cmdlet, process, expression, output or file cmdlet, no wrapper of Azure and no hand-built context' -ForEach @(
            @{ File = 'lib/DriftEngine.psm1' }
        ) {
            $path = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' ($File -replace '/', [System.IO.Path]::DirectorySeparatorChar)
            @(Find-CommandCall -Path $path -NamePattern '^(az|az\.cmd|az\.exe|Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Invoke-ScanAzRest|Start-Process|Invoke-Expression|iex|Start-Job|Invoke-Command|Write-Host|Out-File|Set-Content|Add-Content|New-Item|Remove-Item|New-StageContext)$') | Should -HaveCount 0
            Assert-NoForbiddenPatterns -Path $path
            [System.IO.File]::ReadAllText($path) | Should -Not -Match 'Import-Module[^\r\n]*-Force'
            [System.IO.File]::ReadAllText($path) | Should -Not -Match '(?i)\b(PUT|PATCH|DELETE)\b'
        }

        It 'reaches Azure only through the module: the entrypoint calls no az, REST cmdlet, process, expression, wrapper of Azure or output cmdlet, and no hand-built context' {
            @(Find-CommandCall -Path $script:ScriptPath -NamePattern '^(az|az\.cmd|az\.exe|Invoke-RestMethod|irm|Invoke-WebRequest|iwr|curl|wget|Invoke-ScanAzRest|Invoke-ScanAzGraph|Start-Process|Invoke-Expression|iex|Start-Job|Invoke-Command|Write-Host|Out-File|Set-Content|Add-Content|New-StageContext)$') | Should -HaveCount 0
            Assert-NoForbiddenPatterns -Path $script:ScriptPath
            [System.IO.File]::ReadAllText($script:ScriptPath) | Should -Not -Match 'Import-Module[^\r\n]*-Force'
        }

        It 'sends nothing but a Resource Graph query: the module holds no POST, PUT, PATCH or DELETE of its own and calls the door of the scan foundation in one place' {
            $text = [System.IO.File]::ReadAllText($script:ModulePath)
            @([regex]::Matches($text, 'Invoke-ScanAzGraph')).Count | Should -BeLessOrEqual 3
            $text | Should -Not -Match 'Invoke-ScanAzRest|Invoke-RestMethod|Invoke-WebRequest|Start-Process'
            $text | Should -Not -Match "(?i)'(PUT|PATCH|DELETE|POST)'"
        }

        It 'keeps <File> ASCII and free of a GUID literal, as the pipeline scan wants' -ForEach @(
            @{ File = 'lib/DriftEngine.psm1' }, @{ File = 'stage-modules/deploy/drift-engine.ps1' }
        ) {
            $text = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' ($File -replace '/', [System.IO.Path]::DirectorySeparatorChar)))
            [regex]::IsMatch($text, '[^\x00-\x7F]') | Should -BeFalse
            [regex]::IsMatch($text, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') | Should -BeFalse
        }

        It 'runs to the committed module result <Name>, in everything but its times' -ForEach @(
            @{ Name = 'complete-ok.json' }
            @{ Name = 'complete-warn-finding.json' }
            @{ Name = 'complete-critical-source-absent.json' }
            @{ Name = 'partial-max-items.json' }
            @{ Name = 'unavailable-twin-not-provisioned.json' }
            @{ Name = 'unavailable-role.json' }
        ) {
            $result = @(Invoke-Scenario -Name $Name -Context (New-ReadyContext))
            $result | Should -HaveCount 1
            (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
            Get-ResultCore -Result $result[0] | Should -BeExactly (Get-FixtureCore -Name $Name)
        }

        It 'has every committed module result valid for the stage-result contract, and names the module the way the orchestrator expects: <Name>' -ForEach $script:ModuleResultFile {
            (Test-StageModuleResult -Path $Path).Valid | Should -BeTrue
            $result = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($Path)) -Depth 30
            $result.stage | Should -BeExactly 'deploy'
            $result.module.id | Should -BeExactly 'drift-engine'
            $result.module.class | Should -BeExactly 'twin-builder'
            $result.module.maturity | Should -BeExactly 'ga'
            @($result.module.sources) | Should -Be @('azure-resource-graph')
        }

        It 'gives the scope in categories: compared over compared plus unknown, with the unknown ones as failed: <Name> is <Total> categories, <Inspected> inspected, <Failed> failed' -ForEach @(
            @{ Name = 'a run that compared networking only'; Scenario = 'complete-ok.json'; Total = 1; Inspected = 1; Failed = 0; Fraction = 1 }
            @{ Name = 'a run that compared three categories'; Scenario = 'complete-warn-finding.json'; Total = 3; Inspected = 3; Failed = 0; Fraction = 1 }
            @{ Name = 'E1, which compared none'; Scenario = 'complete-critical-source-absent.json'; Total = 0; Inspected = 0; Failed = 0; Fraction = 1 }
            @{ Name = 'a run whose policies were cut'; Scenario = 'partial-max-items.json'; Total = 3; Inspected = 2; Failed = 1; Fraction = 0.6666666666666666 }
        ) {
            $result = Invoke-Scenario -Name $Scenario -Context (New-ReadyContext)
            $result.coverage.scope.unit | Should -BeExactly 'category'
            $result.coverage.scope.total | Should -Be $Total
            $result.coverage.scope.inspected | Should -Be $Inspected
            $result.coverage.scope.failed | Should -Be $Failed
            $result.coverage.scope.skipped | Should -Be 0
            $result.coverage.scope.timedOut | Should -Be 0
            $result.coverage.fraction | Should -Be $Fraction
        }

        It 'gives the one finding twin-drift only when the severity is warn or critical, and no finding for ok: <Name>' -ForEach @(
            @{ Name = 'ok'; Scenario = 'complete-ok.json'; Severity = ''; Title = '' }
            @{ Name = 'warn on the weighted basis'; Scenario = 'complete-warn-finding.json'; Severity = 'medium'; Title = 'Twin drift is warn on the weighted basis at 31.8182%: networking 0/10, rbac 1/2, policies 1/2' }
            @{ Name = 'E1'; Scenario = 'complete-critical-source-absent.json'; Severity = 'critical'; Title = 'Twin drift is critical on the ratio basis at 100%: the source resource group was not found' }
        ) {
            $result = Invoke-Scenario -Name $Scenario -Context (New-ReadyContext)
            if ($Severity.Length -eq 0) { @($result.findings) | Should -HaveCount 0; return }
            @($result.findings) | Should -HaveCount 1
            $finding = $result.findings[0]
            $finding.id | Should -BeExactly 'twin-drift'
            $finding.severity | Should -BeExactly $Severity
            $finding.category | Should -BeExactly 'configuration'
            $finding.title | Should -BeExactly $Title
            @($finding.PSObject.Properties.Name) | Should -Be @('id', 'severity', 'category', 'title', 'remediation', 'confidence')
            $finding.confidence | Should -Be 0.8
        }

        It 'counts the queries that were sent, retries included, in cost.meteredUnits of the unit query, and has no cost when none was sent' {
            $null = Install-GraphFake -Handler {
                param($Table, $Group, $Index, $State, $Query)
                if ($Table -ceq 'resources' -and $Group -ceq 'rg-2' -and @($State.Call | Where-Object { $_.Table -ceq 'resources' -and $_.Group -ceq 'rg-2' }).Count -eq 1) { throw (New-ScanFailure -Status 429) }
            }
            $result = Invoke-Entrypoint -Context (New-ReadyContext)
            $result.cost.meteredUnits | Should -Be 5
            $result.cost.unit | Should -BeExactly 'query'
            $refused = Invoke-Entrypoint -Context (New-ReadyContext) -Options @{ maxItems = 0 }
            $refused.PSObject.Properties['cost'] | Should -BeNullOrEmpty
        }

        It 'writes the artifact where the result says, as UTF-8 with no byte order mark and no carriage return, ending in one line feed, and it holds the document of the run' {
            $null = Install-GraphFake
            $context = New-ReadyContext
            $result = Invoke-Entrypoint -Context $context
            $result.evidence.artifactPath | Should -BeExactly $script:ArtifactRelative
            $result.evidence.PSObject.Properties['queryIds'] | Should -BeNullOrEmpty
            $file = Get-ArtifactFile -Context $context
            Test-Path -LiteralPath $file -PathType Leaf | Should -BeTrue
            $bytes = [System.IO.File]::ReadAllBytes($file)
            (@($bytes[0..2]) -join ',') | Should -Not -Be '239,187,191'
            [System.Array]::IndexOf($bytes, [byte]13) | Should -Be -1
            $bytes[$bytes.Length - 1] | Should -Be 10
            $bytes[$bytes.Length - 2] | Should -Not -Be 10
            $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($bytes)
            (Test-TwinDriftResult -Path $file).Valid | Should -BeTrue
            $text | Should -Match '"readAt": "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"'
            $normalized = $text -replace '"readAt": "[^"]*"', '"readAt": "2026-11-11T10:00:00Z"'
            (Get-DocText -Document (ConvertFrom-Json -InputObject $normalized -Depth 30)) | Should -BeExactly (Get-GoldenDocText -Name 'isolated-twin-ok.json')
        }

        It 'writes one artifact for a run and a second run replaces it' {
            $null = Install-GraphFake
            $context = New-ReadyContext
            $null = Invoke-Entrypoint -Context $context
            $null = Invoke-Entrypoint -Context $context
            @(Get-ChildItem -LiteralPath (Split-Path -Parent (Get-ArtifactFile -Context $context)) -File | Where-Object { $_.Name -clike 'drift-engine*' }) | Should -HaveCount 1
        }

        It 'runs to unavailable(<Reason>) and <Artifact> the artifact: a result that has no document has no artifact and no evidence' -ForEach @(
            @{ Reason = 'customer-config'; Artifact = 'keeps no'; Kept = $false }
            @{ Reason = 'timeout'; Artifact = 'keeps no'; Kept = $false }
            @{ Reason = 'engine-error'; Artifact = 'keeps no'; Kept = $false }
            @{ Reason = 'role'; Artifact = 'keeps'; Kept = $true }
            @{ Reason = 'drift-side-unreadable'; Artifact = 'keeps'; Kept = $true }
            @{ Reason = 'max-items'; Artifact = 'keeps'; Kept = $true }
            @{ Reason = 'twin-not-provisioned'; Artifact = 'keeps'; Kept = $true }
        ) {
            $options = @{}
            $deadline = $null
            $handler = $null
            $missing = @()
            switch ($Reason) {
                'customer-config' { $options = @{ maxItems = 0 } }
                'timeout' { $deadline = [datetime]::UtcNow.AddSeconds(-1) }
                'role' { $options = @{ convergeSeconds = 0 }; $handler = { param($Table, $Group, $Index, $State, $Query) if ($Table -ceq 'resources' -and $Group -ceq 'rg-2') { throw (New-ScanFailure -Status 403) } } }
                'drift-side-unreadable' { $options = @{ convergeSeconds = 0 }; $handler = { param($Table, $Group, $Index, $State, $Query) if ($Table -ceq 'resources' -and $Group -ceq 'rg-2') { throw (New-ScanFailure -Status 500) } } }
                'max-items' { $handler = { param($Table, $Group, $Index, $State, $Query) if ($Table -ceq 'resources' -and $Group -ceq 'rg-2') { [pscustomobject]@{ Rows = @($State.Rows['resources:rg-2']); Truncated = $true } } } }
                'twin-not-provisioned' { $options = @{ convergeSeconds = 0 }; $missing = @('rg-2') }
            }
            $null = Install-GraphFake -Handler $handler -MissingGroup $missing
            $context = New-DriftContext -DeadlineUtc $deadline
            Install-Plan -Context $context
            if ($Reason -ceq 'engine-error') {
                $module = Get-Module -Name DriftEngine
                & $module { $script:SchemaText = '{"type":"string"}' }
                try { $result = Invoke-Entrypoint -Context $context -Options $options }
                finally { & $module { $script:SchemaText = $null } }
            }
            else { $result = Invoke-Entrypoint -Context $context -Options $options }
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.stage | Should -BeExactly 'deploy'
            $result.module.id | Should -BeExactly 'drift-engine'
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly $Reason
            $result.coverage.PSObject.Properties['scope'] | Should -BeNullOrEmpty
            if ($Kept) {
                $result.evidence.artifactPath | Should -BeExactly $script:ArtifactRelative
                Test-Path -LiteralPath (Get-ArtifactFile -Context $context) -PathType Leaf | Should -BeTrue
                (Test-TwinDriftResult -Path (Get-ArtifactFile -Context $context)).Valid | Should -BeTrue
            }
            else {
                $result.PSObject.Properties['evidence'] | Should -BeNullOrEmpty
                Test-Path -LiteralPath (Get-ArtifactFile -Context $context) | Should -BeFalse
            }
        }

        It 'answers -Preflight with the two rows of its prerequisites, both ok, after one query and no write' {
            $fake = Install-GraphFake
            $context = New-DriftContext
            $row = @(Invoke-Entrypoint -Context $context -Preflight)
            @($row | ForEach-Object { $_.id }) | Should -Be @('customer-config', 'role')
            @($row | ForEach-Object { $_.kind }) | Should -Be @('customer-config', 'rbac')
            @($row | ForEach-Object { $_.ok }) | Should -Be @($true, $true)
            foreach ($item in $row) {
                @($item.PSObject.Properties.Name) | Should -Be @('id', 'ok', 'kind', 'message')
                $item.message | Should -Not -BeNullOrEmpty
            }
            $fake.Call | Should -HaveCount 1
            Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse
        }

        It 'answers -Preflight with the failing row <Id> of kind <Kind> for <Case>, with a message and a remediation that name no value' -ForEach @(
            @{ Case = 'a wrong option'; Id = 'customer-config'; Kind = 'customer-config'; Ok = @() }
            @{ Case = 'a bad group'; Id = 'customer-config'; Kind = 'customer-config'; Ok = @() }
            @{ Case = 'a 403 of the group query'; Id = 'role'; Kind = 'rbac'; Ok = @('customer-config') }
            @{ Case = 'a 500 of the group query'; Id = 'drift-side-unreadable'; Kind = 'network'; Ok = @('customer-config') }
            @{ Case = 'a deadline that has passed'; Id = 'timeout'; Kind = 'network'; Ok = @() }
        ) {
            $handler = $null
            $options = @{}
            $context = New-DriftContext
            switch ($Case) {
                'a wrong option' { $options = @{ profile = 'rg-with-a-secret-name' } }
                'a bad group' { $context.TwinRg = 'rg-with-a-secret-name"' }
                'a 403 of the group query' { $handler = { param($Table, $Group, $Index, $State, $Query) throw (New-ScanFailure -Status 403) } }
                'a 500 of the group query' { $handler = { param($Table, $Group, $Index, $State, $Query) throw (New-ScanFailure -Status 500) } }
                'a deadline that has passed' { $context | Add-Member -NotePropertyName 'DeadlineUtc' -NotePropertyValue ([datetime]::UtcNow.AddSeconds(-1)) -Force }
            }
            $null = Install-GraphFake -Handler $handler
            $row = @(Invoke-Entrypoint -Context $context -Options $options -Preflight)
            $row | Should -HaveCount ($Ok.Count + 1)
            $failing = @($row | Where-Object { -not $_.ok })
            $failing | Should -HaveCount 1
            $failing[0].id | Should -BeExactly $Id
            $failing[0].kind | Should -BeExactly $Kind
            @($failing[0].PSObject.Properties.Name) | Should -Be @('id', 'ok', 'kind', 'message', 'remediation')
            ($failing[0].message + $failing[0].remediation) | Should -Not -Match 'rg-with-a-secret-name'
            @($row | Where-Object { $_.ok } | ForEach-Object { $_.id }) | Should -Be $Ok
        }

        It 'writes nothing outside ArtifactsDir' {
            $null = Install-GraphFake
            $work = Join-Path $TestDrive 'work'
            $null = New-Item -ItemType Directory -Path $work -Force
            $out = Join-Path $TestDrive 'out'
            $context = New-DriftContext -ArtifactsDir $out
            Install-Plan -Context $context
            $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName })
            Push-Location -LiteralPath $work
            try { $null = Invoke-Entrypoint -Context $context }
            finally { Pop-Location }
            $added = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -Force | ForEach-Object { $_.FullName } | Where-Object { $_ -notin $before })
            $added | Should -Not -HaveCount 0
            foreach ($path in $added) { $path.StartsWith($out, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeTrue -Because "$path is outside the artifacts folder" }
        }

        It 'runs in a fresh process that loads its own modules: a failing az gives a failing role row and an unavailable(role) result with a valid document' {
            $child = Join-Path $TestDrive 'child.ps1'
            $text = @'
$ErrorActionPreference = 'Stop'
Import-Module '@@LIB@@/StageModule.Common.psm1'
Import-Module '@@LIB@@/StageOrchestrator.psm1'
function global:az { $global:LASTEXITCODE = 1; 'ERROR: 403 Client Error: Forbidden for url: https://management.azure.com/providers/Microsoft.ResourceGraph/resources' }
$subscription = '00000000-0000-0000-0000-000000000000'
$vnet = "/subscriptions/$subscription/resourceGroups/rg-2/providers/Microsoft.Network/virtualNetworks/vnet-twin"
$context = New-StageContext -Stage deploy -RunId drift-child -SubscriptionId $subscription -Region westus -SourceCellRg rg-1 -TwinRg rg-2 -CellType validation-twin -ArtifactsDir '@@OUT@@' -Stage1Result ([pscustomobject]@{ data = [pscustomobject]@{ twin = [pscustomobject]@{ vnetId = $vnet } } })
New-Item -ItemType Directory -Force -Path '@@OUT@@/stage-modules/deploy' | Out-Null
Copy-Item -LiteralPath '@@PLAN@@' -Destination '@@OUT@@/stage-modules/deploy/twin-builder.plan.json'
$row = @(& '@@SCRIPT@@' -Context $context -Options @{} -Preflight)
$result = & '@@SCRIPT@@' -Context $context -Options @{}
[pscustomobject]@{ Failing = @($row | Where-Object { -not $_.ok } | ForEach-Object { $_.id }); State = $result.coverage.state; Reason = $result.coverage.reason; Valid = (Test-StageModuleResult -Result $result).Valid } | ConvertTo-Json -Compress
'@
            $plan = Join-Path $script:DriftDir 'plan' 'twin-builder.plan.json'
            $text = $text.Replace('@@LIB@@', $script:LibDir.Replace('\', '/')).Replace('@@OUT@@', (Join-Path $TestDrive 'child-out').Replace('\', '/')).Replace('@@SCRIPT@@', $script:ScriptPath.Replace('\', '/')).Replace('@@PLAN@@', $plan.Replace('\', '/'))
            [System.IO.File]::WriteAllText($child, $text)
            $pwsh = (Get-Process -Id $PID).Path
            $output = @(& $pwsh -NoProfile -NonInteractive -File $child 2>&1)
            $LASTEXITCODE | Should -Be 0 -Because ($output -join ' ')
            $answer = ConvertFrom-Json -InputObject ([string]$output[-1])
            $answer.Valid | Should -BeTrue
            $answer.State | Should -BeExactly 'unavailable'
            $answer.Reason | Should -BeExactly 'role'
            @($answer.Failing) | Should -Be @('role')
        }
    }

    Context 'the stage module through the orchestrator: the gate of a module in gate mode' {
        BeforeAll {
            $script:ModuleRoot = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'deploy'

            function New-GateRow {
                param([string]$Mode = 'gate', [bool]$Required = $true, [hashtable]$Options = @{})
                [pscustomobject]@{ id = 'drift-engine'; stage = 'deploy'; enabled = $true; mode = $Mode; required = $Required; options = $Options; source = 'manifest'; reason = $null; class = 'twin-builder'; recommended = $false; weight = 1 }
            }
        }

        It 'passes the gate for <Name>, and fails it for <Failed>' -ForEach @(
            @{ Name = 'no drift'; Failed = 'nothing'; Mode = 'gate'; Required = $true; Missing = @(); Options = @{}; Outcome = 'passed'; Reasons = '' }
            @{ Name = 'a warn (a medium finding)'; Failed = 'nothing'; Mode = 'gate'; Required = $true; Missing = @(); Options = @{ profile = 'full'; thresholdBasis = 'weighted' }; Outcome = 'passed'; Reasons = '' }
            @{ Name = 'a critical drift in gate mode'; Failed = 'a critical finding'; Mode = 'gate'; Required = $false; Missing = @('rg-1'); Options = @{}; Outcome = 'failed'; Reasons = 'gate-finding:drift-engine' }
            @{ Name = 'a critical drift in advisory mode'; Failed = 'nothing'; Mode = 'advisory'; Required = $false; Missing = @('rg-1'); Options = @{}; Outcome = 'passed'; Reasons = '' }
            @{ Name = 'a twin that was never built, when the module is not required'; Failed = 'nothing'; Mode = 'gate'; Required = $false; Missing = @('rg-2'); Options = @{ convergeSeconds = 0 }; Outcome = 'passed'; Reasons = '' }
            @{ Name = 'a twin that was never built, when the module is required'; Failed = 'a required module that is unavailable'; Mode = 'gate'; Required = $true; Missing = @('rg-2'); Options = @{ convergeSeconds = 0 }; Outcome = 'failed'; Reasons = 'required-incomplete:drift-engine' }
        ) {
            $null = Install-GraphFake -MissingGroup $Missing
            $context = New-ReadyContext
            $run = Invoke-StageModules -Stage deploy -ModuleRoot $script:ModuleRoot -Profile @((New-GateRow -Mode $Mode -Required $Required -Options $Options)) -Context $context
            @($run.results) | Should -HaveCount 1
            $run.results[0].module.id | Should -BeExactly 'drift-engine'
            $run.results[0].mode | Should -BeExactly $Mode
            $run.results[0].required | Should -Be $Required
            $run.gate.outcome | Should -BeExactly $Outcome
            (@($run.gate.reasons) -join '|') | Should -BeExactly $Reasons
            Test-Path -LiteralPath (Join-Path $context.ArtifactsDir 'stage-modules' 'deploy' 'drift-engine.drift.json') -PathType Leaf | Should -BeTrue
        }

        It 'fails a required gate that could not read a category: a partial result is incomplete' {
            $null = Install-GraphFake
            $context = New-ReadyContext
            Install-Topology -Context $context -Text (New-TopologyText)
            $run = Invoke-StageModules -Stage deploy -ModuleRoot $script:ModuleRoot -Profile @((New-GateRow -Options @{ sourceFrom = 'topology' })) -Context $context
            $run.results[0].coverage.state | Should -BeExactly 'partial'
            $run.gate.outcome | Should -BeExactly 'failed'
            (@($run.gate.reasons) -join '|') | Should -BeExactly 'required-incomplete:drift-engine'
            $notRequired = Invoke-StageModules -Stage deploy -ModuleRoot $script:ModuleRoot -Profile @((New-GateRow -Required $false -Options @{ sourceFrom = 'topology' })) -Context $context
            $notRequired.gate.outcome | Should -BeExactly 'passed'
        }
    }

    Context 'drift-engine.json: the descriptor and the committed fixtures' {
        BeforeAll {
            Import-Module (Join-Path $script:LibDir 'StageProfile.psm1')
            $script:DescriptorText = [System.IO.File]::ReadAllText($script:DescriptorPath)
            $script:DescriptorSchemaText = [System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'))
        }

        It 'validates against the descriptor schema, sits in the folder of its stage and is named by its id' {
            [bool]($script:DescriptorText | Test-Json -Schema $script:DescriptorSchemaText -ErrorAction SilentlyContinue) | Should -BeTrue
            (Split-Path -Leaf (Split-Path -Parent $script:DescriptorPath)) | Should -BeExactly $script:Descriptor.stage
            (Split-Path -Leaf $script:DescriptorPath) | Should -BeExactly ($script:Descriptor.id + '.json')
        }

        It 'holds the members that the design of the engine gives it' {
            $d = $script:Descriptor
            $d.id | Should -BeExactly 'drift-engine'
            $d.stage | Should -BeExactly 'deploy'
            $d.class | Should -BeExactly 'twin-builder'
            $d.maturity | Should -BeExactly 'ga'
            $d.tier | Should -BeExactly 'P2'
            $d.group | Should -BeExactly 'twin-fidelity'
            $d.status | Should -BeExactly 'in-development'
            $d.native | Should -BeTrue
            @($d.appliesTo) | Should -Be @('environment')
            $d.verdictSource | Should -BeExactly 'control-plane'
            $d.weight | Should -Be 1
            @($d.egress) | Should -HaveCount 0
            @($d.retires) | Should -HaveCount 0
            @($d.docs) | Should -Be @('S01', 'S05', 'S06')
            $d.implementation.script | Should -BeExactly 'drift-engine.ps1'
            $d.billing.model | Should -BeExactly 'none'
            $d.billing.unit | Should -BeExactly 'query'
            @($d.prerequisites | ForEach-Object { '{0}:{1}' -f $_.id, $_.kind }) | Should -Be @('customer-config:customer-config', 'role:rbac')
            @($d.reasons) | Should -Be @('drift-side-unreadable', 'twin-not-provisioned', 'max-items')
            @($d.identityRoles | ForEach-Object { '{0}|{1}|{2}' -f $_.kind, $_.name, $_.scope }) | Should -Be @('builtin|Reader|source', 'builtin|Reader|twin-rg')
        }

        It 'has no timeoutMinutes of its own: the orchestrator owns the timeout' {
            @($script:Descriptor.options.defaults.PSObject.Properties.Name) | Should -Not -Contain 'timeoutMinutes'
            @($script:Descriptor.options.schema.properties.PSObject.Properties.Name) | Should -Not -Contain 'timeoutMinutes'
            $script:DescriptorText | Should -Not -Match 'timeoutMinutes'
        }

        It 'is disabled by default in every CELL type, and advisory' {
            foreach ($type in @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')) {
                $entry = $script:Descriptor.defaults.byCellType.$type
                $entry.enabled | Should -BeFalse -Because $type
                $entry.mode | Should -BeExactly 'advisory' -Because $type
                $entry.required | Should -BeFalse -Because $type
            }
        }

        It 'resolves to a disabled row of the stage deploy for the CELL type <CellType>, with the option defaults' -ForEach @(
            @{ CellType = 'validation-twin' }, @{ CellType = 'recovery-twin-ephemeral' }, @{ CellType = 'recovery-twin-persistent' }, @{ CellType = 'forensic' }, @{ CellType = 'analytics' }
        ) {
            $row = @(Resolve-StageProfile -Manifest ([pscustomobject]@{}) -CellType $CellType -Stage deploy | Where-Object { $_.id -ceq 'drift-engine' })
            $row | Should -HaveCount 1
            $row[0].enabled | Should -BeFalse
            $row[0].mode | Should -BeExactly 'advisory'
            $row[0].required | Should -BeFalse
            $row[0].source | Should -BeExactly 'default'
            $row[0].options.profile | Should -BeExactly 'isolated-twin'
            $row[0].options.warnPercent | Should -Be 20
            $row[0].options.criticalPercent | Should -Be 50
            $row[0].options.thresholdBasis | Should -BeExactly 'ratio'
            $row[0].options.convergeSeconds | Should -Be 120
            $row[0].options.maxItems | Should -Be 500
        }

        It 'names no vendor, in the descriptor and in the files of the engine' {
            $text = $script:DescriptorText + [System.IO.File]::ReadAllText($script:ScriptPath) + [System.IO.File]::ReadAllText($script:ModulePath)
            $text | Should -Not -Match '(?i)litware|tailspin|proseware|wingtip'
        }

        It 'declares every reason that the script can return: the prerequisite ids and the reasons of the descriptor, or the canonical registry' {
            $registry = (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'canonical-registry.json'))) -Depth 20).unavailableReasons
            $declared = @($script:Descriptor.prerequisites | ForEach-Object { $_.id }) + @($script:Descriptor.reasons)
            foreach ($reason in @('customer-config', 'role', 'timeout', 'engine-error', 'drift-side-unreadable', 'twin-not-provisioned', 'max-items')) {
                ($reason -in $declared -or $reason -in $registry) | Should -BeTrue -Because "$reason must be declared"
            }
            foreach ($reason in @('drift-side-unreadable', 'twin-not-provisioned', 'max-items')) { $reason | Should -BeIn @($script:Descriptor.reasons) }
        }

        It 'holds exactly the fixtures of the drift engine' {
            $found = @(Get-ChildItem -LiteralPath $script:DriftDir -Filter '*.json' -File -Recurse | Sort-Object -Property FullName | ForEach-Object { [System.IO.Path]::GetRelativePath($script:DriftDir, $_.FullName).Replace('\', '/') })
            $found | Should -Be @(
                'invalid/categories-out-of-order.json'
                'invalid/scored-without-a-score.json'
                'invalid/secret-shaped-member.json'
                'module-results/complete-critical-source-absent.json'
                'module-results/complete-ok.json'
                'module-results/complete-warn-finding.json'
                'module-results/partial-max-items.json'
                'module-results/unavailable-role.json'
                'module-results/unavailable-twin-not-provisioned.json'
                'plan/twin-builder.plan.json'
                'results/full-partial-policies-cut.json'
                'results/full-weighted-warn.json'
                'results/isolated-twin-ok.json'
                'results/source-absent-e1.json'
                'results/twin-absent-e2.json'
                'results/unknown-unreadable.json'
                'rows/source-authorization.json'
                'rows/source-policy.json'
                'rows/source-resources.json'
                'rows/twin-authorization.json'
                'rows/twin-policy.json'
                'rows/twin-resources.json'
            )
        }

        It 'keeps the fixture <Name> redacted: no name, tag, free text, address or secret that the topology redactor would change' -ForEach $script:FixtureFile {
            $text = [System.IO.File]::ReadAllText($Path)
            # The group of a plan carries the tag set of the run, which twin-plan.schema.json requires (sixteen tags of made-up values) and which the redactor empties wherever it finds a tags member: the plan is judged
            # without its tags, and the sixteen values are judged on their own for what a leak looks like.
            if ($Name -ceq 'plan/twin-builder.plan.json') {
                @(Get-FixtureLeak -Text ([System.Text.Json.Nodes.JsonNode]::Parse($text)['tags'].ToJsonString())).Count | Should -Be 0
                $text = Edit-Document -Text $text -Path @('tags') -Json '{}'
            }
            { Assert-RedactedTopologyFixture -Text $text -AllowDocumentationAddress } | Should -Not -Throw
        }

        It 'has the fixture <Name> parse as JSON with no duplicate member and no comment' -ForEach $script:FixtureFile {
            $text = [System.IO.File]::ReadAllText($Path)
            { [System.Text.Json.Nodes.JsonNode]::Parse($text) } | Should -Not -Throw
            [regex]::IsMatch($text, '[^\x00-\x7F]') | Should -BeFalse
        }
    }
}
