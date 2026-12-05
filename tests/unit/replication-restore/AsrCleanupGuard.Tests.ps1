#Requires -Version 7.4
#Requires -Modules Pester

# src/scripts/dr-pipeline/lib/AsrCleanupGuard.psm1, the leftover guard of the Site Recovery providers: the test failovers that wait for their cleanup, the proof
# that one of them belongs to a run, the hand-over of the owned and expired ones to the shared cleanup executor, the check that nothing of a run is left, and a pure cost guard.
# What it guards: nothing here touches Azure (every call goes through a mocked Invoke-ScanAzRest, behind the real client and the real Resource Graph wrapper, and the offline guard
# puts a shim az first on the PATH as well); an attribution is proven by a lease or by the run tags of the test machine and never presumed; a foreign test failover is never handed to
# the executor; the guard removes nothing itself (its only write path is the call to Invoke-RestoreCleanup, which is replaced by a recording stub with the real signature, because the
# handler that it would reach has tests of its own and the real pair runs in the failure matrix); every call of the executor carries the explicit budget of the group; the cost guard is pure
# arithmetic. Every test writes only under $TestDrive.

BeforeDiscovery {
    # The tables of cases of -ForEach that the test support builds (functions only) are needed at discovery as well as in BeforeAll.
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    # The It blocks discard results with `$null = ...`, which tests/unit/meta reads as a variable that only run-phase blocks assign. This discard in discovery tells the rule that $null is no such variable.
    $null = $null
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModuleNamesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' '_common.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'fixtures' 'rbac' 'RbacTestSupport.ps1')
    $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
    $script:Lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:GuardPath = Join-Path $script:Lib 'AsrCleanupGuard.psm1'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'replication-restore' 'fixtures' 'guard'
    # The modules that the guard imports are loaded here first, plainly and once each, so that the guard reuses the instances and a Mock -ModuleName reaches the one that the code calls.
    foreach ($name in @('ForgeRunTag', 'ScanQuery', 'RestoreProvider', 'AsrReplication')) { Import-Module (Join-Path $script:Lib ($name + '.psm1')) -ErrorAction Stop }
    Import-Module $script:GuardPath -ErrorAction Stop

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    function Get-GuardToken {
        # The placeholders that the fixtures hold, with the ids of this group's tests (a fixture may hold no GUID; the test code may).
        $subscription = Get-AsrTestId -Kind 'subscription'
        [ordered]@{
            '{vault}'         = Get-AsrTestId -Kind 'vault'
            '{container}'     = Get-AsrTestId -Kind 'container'
            '{group}'         = Get-AsrTestId -Kind 'recovery-group'
            '{otherGroup}'    = "/subscriptions/$subscription/resourceGroups/rg-dr-other"
            '{sourceMachine}' = Get-AsrTestId -Kind 'source-machine'
            '{jobA}'          = '00000000-0000-0000-0000-00000000000a'
            '{jobB}'          = '00000000-0000-0000-0000-00000000000b'
            '{jobC}'          = '00000000-0000-0000-0000-00000000000c'
            '{jobD}'          = '00000000-0000-0000-0000-00000000000d'
            '{jobE}'          = '00000000-0000-0000-0000-00000000000e'
            '{jobF}'          = '00000000-0000-0000-0000-00000000000f'
            '{jobG}'          = '00000000-0000-0000-0000-000000000009'
            '{jobOld}'        = '00000000-0000-0000-0000-000000000004'
        }
    }

    function Read-GuardFixture {
        # A fixture of tests/replication-restore/fixtures/guard with its tokens expanded, as the object that ConvertFrom-Json makes of it.
        param([Parameter(Mandatory)][string]$Name)
        $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot $Name))
        $token = Get-GuardToken
        foreach ($key in $token.Keys) { $text = $text.Replace($key, $token[$key]) }
        ConvertFrom-Json -InputObject $text
    }

    function Get-GuardItemId {
        param([Parameter(Mandatory)][string]$Name)
        (Get-AsrTestId -Kind 'container') + '/replicationProtectedItems/' + $Name
    }

    function Get-GuardRunTag {
        # The whole tag set of a run, from the one writer (Get-ForgeRunTag), counted from a fixed instant so that the expiry is known.
        param([Parameter(Mandatory)][string]$RunId, [int]$TtlMinutes = 480, [datetime]$Now = [datetime]::new(2026, 11, 10, 8, 0, 0, [System.DateTimeKind]::Utc))
        Get-ForgeRunTag -RunId $RunId -TtlMinutes $TtlMinutes -Now $Now
    }

    function ConvertTo-GuardRow {
        # A row of resource-graph.json as the hashtable that the fake answers with: the plain tags and, for a runTag, the whole tag set of that run.
        param([Parameter(Mandatory)][object]$Row)
        $tag = $null
        if ($null -ne $Row.tags -or $null -ne $Row.PSObject.Properties['runTag']) {
            $tag = @{}
            if ($null -ne $Row.tags) { foreach ($property in $Row.tags.PSObject.Properties) { $tag[$property.Name] = $property.Value } }
            if ($null -ne $Row.PSObject.Properties['runTag']) { foreach ($pair in (Get-GuardRunTag -RunId $Row.runTag.runId -TtlMinutes $Row.runTag.ttlMinutes).GetEnumerator()) { $tag[$pair.Key] = $pair.Value } }
        }
        @{ id = $Row.id; name = $Row.name; type = $Row.type; tags = $tag }
    }

    function New-GuardWorld {
        # A fake Site Recovery service that lists the named items of vault-items.json (or the bodies of -Body), and a fake Resource Graph that answers for the groups of resource-graph.json (the
        # cases named in -Group and -OtherGroup, and the rows of -GroupRow). Both sit behind a mock of Invoke-ScanAzRest, in the client and in the Resource Graph wrapper, and write into one
        # list of calls.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([string[]]$Item = @(), [string[]]$Group = @(), [string[]]$OtherGroup = @(), [object[]]$Body = $null, [hashtable[]]$GroupRow = @())
        $items = $(if ($null -ne $Body) { @($Body) } else { @((Read-GuardFixture 'vault-items.json').value | Where-Object { $Item.Count -eq 0 -or $_.name -in $Item }) })
        $graph = Read-GuardFixture 'resource-graph.json'
        $world = New-AsrWorld
        $world.State.Pages = @(@{ Items = $items; Next = $null })
        $state = @{ Group = @{}; PageSize = 0; Truncated = $false; Error = $null }
        $state.Group['rg-dr-test'] = @(@(@($graph.group | Where-Object { $_.case -in $Group }) | ForEach-Object { ConvertTo-GuardRow -Row $_ }) + @($GroupRow))
        $state.Group['rg-dr-other'] = @(@($graph.otherGroup | Where-Object { $_.case -in $OtherGroup }) | ForEach-Object { ConvertTo-GuardRow -Row $_ })
        $reply = {
            param($Call)
            if ($null -ne $state.Error) { throw $state.Error }
            $match = [regex]::Match([string]$Call.Body['query'], "resourceGroup =~ '(?<name>[^']*)'")
            if (-not $match.Success) { throw 'an unexpected Resource Graph query' }
            $name = $match.Groups['name'].Value.ToLowerInvariant()
            $rows = @(if ($state.Group.ContainsKey($name)) { $state.Group[$name] })
            if ($state.PageSize -gt 0) {
                $start = 0
                if ($Call.Body['options'].Contains('$skipToken')) { $start = [int]$Call.Body['options']['$skipToken'] }
                $page = @($rows | Select-Object -Skip $start -First $state.PageSize)
                $answer = @{ count = $page.Count; data = $page; resultTruncated = 'false' }
                if ($start + $state.PageSize -lt $rows.Count) { $answer['$skipToken'] = [string]($start + $state.PageSize) }
                return $answer
            }
            @{ count = $rows.Count; totalRecords = $rows.Count; data = $rows; resultTruncated = $(if ($state.Truncated) { 'true' } else { 'false' }) }
        }.GetNewClosure()
        Add-AsrFakeRoute -World $world -Method 'POST' -Pattern '/providers/Microsoft\.ResourceGraph/resources$' -Reply $reply
        Add-Member -InputObject $world -NotePropertyName 'Graph' -NotePropertyValue $state
        Install-AsrWorld -World $world
        $dispatch = (Get-Command -Name Invoke-AsrWorldRequest -CommandType Function).ScriptBlock
        $target = $world
        Mock -CommandName Invoke-ScanAzRest -ModuleName ScanQuery -MockWith ({
                param($Context, $Uri, $Method, $Body, $UriParameter)
                & $dispatch $target $Method $Uri $Body $UriParameter @($PSBoundParameters.Keys) @($args)
            }.GetNewClosure())
        $world
    }

    function New-GuardManyBody {
        # Count copies of the item vm-pending-b, each with a job and a machine of its own (named vm-<Prefix>-<n>), and the rows of the machines with the run tags of -RunId (an expiry
        # TtlMinutes after 08:00 UTC).
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([Parameter(Mandatory)][int]$Count, [string]$RunId = 'lab-m', [int]$TtlMinutes = 120, [string]$Prefix = 'many', [int]$First = 1)
        $template = @((Read-GuardFixture 'vault-items.json').value | Where-Object { $_.name -ceq 'vm-pending-b' })[0]
        $json = ConvertTo-Json -InputObject $template -Depth 20
        $body = [System.Collections.Generic.List[object]]::new()
        $row = [System.Collections.Generic.List[hashtable]]::new()
        foreach ($number in $First..($First + $Count - 1)) {
            $name = 'vm-' + $Prefix + '-' + $number
            $copy = ConvertFrom-Json -InputObject $json
            $copy.id = (Get-AsrTestId -Kind 'container') + '/replicationProtectedItems/' + $name
            $copy.name = $name
            $copy.properties.currentScenario.jobId = (Get-AsrTestId -Kind 'vault') + '/replicationJobs/00000000-0000-0000-0001-' + ('{0:x12}' -f ($number + 4096 * [int][char]$Prefix[0]))
            $copy.properties.providerSpecificDetails.tfoAzureVMName = $name + '-test'
            $body.Add($copy)
            $row.Add(@{ id = (Get-AsrTestId -Kind 'recovery-group') + '/providers/Microsoft.Compute/virtualMachines/' + $name + '-test'; name = ($name + '-test'); type = 'microsoft.compute/virtualmachines'; tags = (Get-GuardRunTag -RunId $RunId -TtlMinutes $TtlMinutes) })
        }
        [pscustomobject]@{ Body = $body.ToArray(); Row = $row.ToArray() }
    }

    function Install-GuardExecutor {
        # A recording stand-in for Invoke-RestoreCleanup, made by Pester from the real command, so with its real signature: it notes each call (the refs, the context, the budget, whether -WhatIf
        # arrived and with which value, the names that were bound) and answers through -Behavior, or says that every ref was removed (or would be, under -WhatIf). Returns the list of the calls.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([scriptblock]$Behavior = $null)
        $record = [System.Collections.Generic.List[object]]::new()
        $behave = $Behavior
        Mock -CommandName Invoke-RestoreCleanup -ModuleName AsrCleanupGuard -MockWith ({
                param($CleanupRefs, $Context, $BudgetSeconds)
                $whatIf = $null
                $rest = @($args)
                for ($index = 0; $index -lt $rest.Count; $index++) {
                    if ([string]::Equals([string]$rest[$index], '-WhatIf:', [System.StringComparison]::Ordinal) -and $index + 1 -lt $rest.Count) {
                        $value = $rest[$index + 1]
                        $whatIf = $(if ($value -is [bool]) { $value } else { [bool]::Parse([string]$value) })
                    }
                    elseif ([string]::Equals([string]$rest[$index], '-WhatIf', [System.StringComparison]::Ordinal)) { $whatIf = $true }
                }
                $call = [pscustomobject]@{ Ref = @($CleanupRefs); Context = $Context; Budget = $BudgetSeconds; WhatIf = $whatIf; Bound = @($PSBoundParameters.Keys | Sort-Object); Extra = $rest }
                $record.Add($call)
                if ($null -ne $behave) { return (& $behave $call) }
                $entry = @(foreach ($ref in $CleanupRefs) { [pscustomobject]@{ kind = $ref.kind; resourceId = $ref.resourceId; reason = 'stub' } })
                if ($whatIf) { [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = $entry } }
                else { [pscustomobject]@{ removed = $entry; failed = @(); skipped = @(); wouldRemove = @() } }
            }.GetNewClosure())
        , $record
    }

    function Write-GuardLease {
        # A lease of leases.json written by the real writer, under the run id of the case (or -RunId) and into -ArtifactsDir.
        param([Parameter(Mandatory)][string]$Case, [Parameter(Mandatory)][string]$ArtifactsDir, [string]$RunId, [string]$JobName, [switch]$Unnamed)
        $row = @((Read-GuardFixture 'leases.json').leases | Where-Object { $_.case -ceq $Case })
        if ($row.Count -ne 1) { throw "no lease case $Case" }
        $context = New-AsrTestContext -ArtifactsDir $ArtifactsDir -RunId $(if ($PSBoundParameters.ContainsKey('RunId')) { $RunId } else { $row[0].runId })
        # ConvertFrom-Json has turned the two times into dates of the kind Utc already; a text would be read with the invariant culture.
        $toUtc = {
            param($Value)
            if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
            [datetime]::ParseExact([string]$Value, 'yyyy-MM-dd\THH:mm:ss\Z', [cultureinfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal))
        }
        $arguments = @{
            Context           = $context
            ItemId            = (Get-GuardItemId -Name $row[0].item)
            StartRequestedUtc = (& $toUtc $row[0].startRequestedUtc)
            ExpiresUtc        = (& $toUtc $row[0].expiresUtc)
        }
        if ($PSBoundParameters.ContainsKey('JobName')) { $arguments['JobName'] = $JobName }
        elseif (-not $Unnamed -and $null -ne $row[0].jobName) { $arguments['JobName'] = $row[0].jobName }
        $null = Write-AsrLease @arguments
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'Test-AsrCostGuard.' {

    Context 'the verdict' {
        It 'allows a hold that is inside every limit, with no reason and the upper bound' {
            $result = Test-AsrCostGuard -HoldMinutes 60 -VmCount 2 -Limits @{ MaxHoldMinutes = 480; MaxItems = 6; BudgetUsd = 10 } -UsdPerHour 0.5
            $result.Allowed | Should -BeTrue
            $result.Reason | Should -BeNullOrEmpty
            $result.UpperBoundUsd | Should -Be 1
        }

        It 'returns exactly the members Allowed, Reason and UpperBoundUsd, in that order, of the types bool, string or null, and double or null' {
            $allowed = Test-AsrCostGuard -HoldMinutes 60 -VmCount 1 -Limits @{ BudgetUsd = 10 } -UsdPerHour 1
            $refused = Test-AsrCostGuard -HoldMinutes 60 -VmCount 1 -Limits @{ BudgetUsd = 0.5 } -UsdPerHour 1
            foreach ($result in @($allowed, $refused)) { @($result.PSObject.Properties.Name) | Should -Be @('Allowed', 'Reason', 'UpperBoundUsd') }
            $allowed.Allowed | Should -BeOfType ([bool])
            $allowed.UpperBoundUsd | Should -BeOfType ([double])
            $refused.Allowed | Should -BeOfType ([bool])
            $refused.Reason | Should -BeOfType ([string])
            $refused.UpperBoundUsd | Should -BeOfType ([double])
            (Test-AsrCostGuard -HoldMinutes 60 -VmCount 1 -Limits @{}).UpperBoundUsd | Should -BeNullOrEmpty
        }

        It 'refuses with item-limit when VmCount is one more than MaxItems, and allows it at MaxItems' {
            $over = Test-AsrCostGuard -HoldMinutes 10 -VmCount 7 -Limits @{ MaxItems = 6 }
            $over.Allowed | Should -BeFalse
            $over.Reason | Should -BeExactly 'item-limit'
            $at = Test-AsrCostGuard -HoldMinutes 10 -VmCount 6 -Limits @{ MaxItems = 6 }
            $at.Allowed | Should -BeTrue
            $at.Reason | Should -BeNullOrEmpty
            (Test-AsrCostGuard -HoldMinutes 10 -VmCount 5 -Limits @{ MaxItems = 6 }).Allowed | Should -BeTrue
        }

        It 'refuses with hold-limit when HoldMinutes is more than MaxHoldMinutes, by a minute and by a fraction, and allows it at the limit' {
            (Test-AsrCostGuard -HoldMinutes 481 -VmCount 1 -Limits @{ MaxHoldMinutes = 480 }).Reason | Should -BeExactly 'hold-limit'
            (Test-AsrCostGuard -HoldMinutes 480.5 -VmCount 1 -Limits @{ MaxHoldMinutes = 480 }).Reason | Should -BeExactly 'hold-limit'
            (Test-AsrCostGuard -HoldMinutes 480 -VmCount 1 -Limits @{ MaxHoldMinutes = 480 }).Allowed | Should -BeTrue
            (Test-AsrCostGuard -HoldMinutes 479 -VmCount 1 -Limits @{ MaxHoldMinutes = 480 }).Allowed | Should -BeTrue
        }

        It 'refuses with budget when the upper bound is more than BudgetUsd, and allows it at the budget' {
            $over = Test-AsrCostGuard -HoldMinutes 60 -VmCount 1 -Limits @{ BudgetUsd = 0.99 } -UsdPerHour 1
            $over.Allowed | Should -BeFalse
            $over.Reason | Should -BeExactly 'budget'
            $over.UpperBoundUsd | Should -Be 1
            (Test-AsrCostGuard -HoldMinutes 60 -VmCount 1 -Limits @{ BudgetUsd = 1 } -UsdPerHour 1).Allowed | Should -BeTrue
            (Test-AsrCostGuard -HoldMinutes 60 -VmCount 1 -Limits @{ BudgetUsd = 1.01 } -UsdPerHour 1).Allowed | Should -BeTrue
        }

        It 'is not pushed over the budget by a binary fraction: 90 minutes of 2 machines at 0.1 USD an hour is exactly 0.3' {
            $result = Test-AsrCostGuard -HoldMinutes 90 -VmCount 2 -Limits @{ BudgetUsd = 0.3 } -UsdPerHour 0.1
            $result.Allowed | Should -BeTrue
            $result.UpperBoundUsd | Should -Be 0.3
            (Test-AsrCostGuard -HoldMinutes 90 -VmCount 2 -Limits @{ BudgetUsd = 0.29 } -UsdPerHour 0.1).Reason | Should -BeExactly 'budget'
        }

        It 'is not pushed over the budget by a binary fraction where doubles are: <Hold> minutes of <Count> machines at <Rate> USD an hour is exactly <Budget>' -ForEach @(
            @{ Hold = 18; Count = 1; Rate = 0.1; Budget = 0.03 }
            @{ Hold = 12; Count = 1; Rate = 0.1; Budget = 0.02 }
            @{ Hold = 36; Count = 1; Rate = 0.1; Budget = 0.06 }
            @{ Hold = 18; Count = 2; Rate = 0.1; Budget = 0.06 }
            @{ Hold = 6; Count = 1; Rate = 0.1; Budget = 0.01 }
        ) {
            $result = Test-AsrCostGuard -HoldMinutes $Hold -VmCount $Count -Limits @{ BudgetUsd = $Budget } -UsdPerHour $Rate
            $result.Allowed | Should -BeTrue
            $result.Reason | Should -BeNullOrEmpty
            $result.UpperBoundUsd | Should -Be $Budget
        }

        It 'tests the limits in the order item-limit, hold-limit, budget: <Label>' -ForEach @(
            @{ Label = 'all three exceeded'; Hold = 500; Count = 7; Rate = 100; Expect = 'item-limit' }
            @{ Label = 'the item limit and the hold limit'; Hold = 500; Count = 7; Rate = 0.0001; Expect = 'item-limit' }
            @{ Label = 'the item limit and the budget'; Hold = 60; Count = 7; Rate = 100; Expect = 'item-limit' }
            @{ Label = 'the hold limit and the budget'; Hold = 500; Count = 1; Rate = 100; Expect = 'hold-limit' }
            @{ Label = 'the budget alone'; Hold = 60; Count = 1; Rate = 100; Expect = 'budget' }
        ) {
            $result = Test-AsrCostGuard -HoldMinutes $Hold -VmCount $Count -Limits @{ MaxHoldMinutes = 480; MaxItems = 6; BudgetUsd = 5 } -UsdPerHour $Rate
            $result.Allowed | Should -BeFalse
            $result.Reason | Should -BeExactly $Expect
        }

        It 'still gives the upper bound when the answer is a refusal, and nothing but the upper bound depends on the limits' {
            $result = Test-AsrCostGuard -HoldMinutes 600 -VmCount 8 -Limits @{ MaxHoldMinutes = 480; MaxItems = 6 } -UsdPerHour 0.25
            $result.Reason | Should -BeExactly 'item-limit'
            $result.UpperBoundUsd | Should -Be 20
            (Test-AsrCostGuard -HoldMinutes 600 -VmCount 8 -Limits @{} -UsdPerHour 0.25).UpperBoundUsd | Should -Be 20
        }

        It 'does not test a limit that is absent: <Label>' -ForEach @(
            @{ Label = 'no limits at all'; Limits = @{}; Count = 1000000; Hold = 1000000; Rate = 1000; Expect = $true }
            @{ Label = 'no MaxItems'; Limits = @{ MaxHoldMinutes = 480; BudgetUsd = 1000000000 }; Count = 1000000; Hold = 480; Rate = 1; Expect = $true }
            @{ Label = 'no MaxHoldMinutes'; Limits = @{ MaxItems = 6; BudgetUsd = 1000000000 }; Count = 6; Hold = 1000000; Rate = 1; Expect = $true }
            @{ Label = 'no BudgetUsd'; Limits = @{ MaxItems = 6; MaxHoldMinutes = 480 }; Count = 6; Hold = 480; Rate = 1000000; Expect = $true }
        ) {
            $result = Test-AsrCostGuard -HoldMinutes $Hold -VmCount $Count -Limits $Limits -UsdPerHour $Rate
            $result.Allowed | Should -Be $Expect
            $result.Reason | Should -BeNullOrEmpty
        }

        It 'treats a limit whose value is null as absent: <Name>' -ForEach @(
            @{ Name = 'MaxItems' }, @{ Name = 'MaxHoldMinutes' }, @{ Name = 'BudgetUsd' }
        ) {
            $limits = @{ MaxItems = 1; MaxHoldMinutes = 1; BudgetUsd = 0.0001 }
            $limits[$Name] = $null
            $result = Test-AsrCostGuard -HoldMinutes 600 -VmCount 9 -Limits $limits -UsdPerHour 5
            $result.Reason | Should -Not -Be (@{ MaxItems = 'item-limit'; MaxHoldMinutes = 'hold-limit'; BudgetUsd = 'budget' })[$Name]
        }

        It 'tests the budget only when both BudgetUsd and UsdPerHour are given: <Label>' -ForEach @(
            @{ Label = 'BudgetUsd and no price'; Limits = @{ BudgetUsd = 0.01 }; Extra = @{}; Allowed = $true; Upper = $null }
            @{ Label = 'a price and no BudgetUsd'; Limits = @{}; Extra = @{ UsdPerHour = 1000 }; Allowed = $true; Upper = 1000 }
            @{ Label = 'a price that is null'; Limits = @{ BudgetUsd = 0.01 }; Extra = @{ UsdPerHour = $null }; Allowed = $true; Upper = $null }
            @{ Label = 'both, inside'; Limits = @{ BudgetUsd = 1000 }; Extra = @{ UsdPerHour = 1000 }; Allowed = $true; Upper = 1000 }
            @{ Label = 'both, over'; Limits = @{ BudgetUsd = 999.99 }; Extra = @{ UsdPerHour = 1000 }; Allowed = $false; Upper = 1000 }
        ) {
            $arguments = $Extra
            $result = Test-AsrCostGuard -HoldMinutes 60 -VmCount 1 -Limits $Limits @arguments
            $result.Allowed | Should -Be $Allowed
            if ($null -eq $Upper) { $result.UpperBoundUsd | Should -BeNullOrEmpty } else { $result.UpperBoundUsd | Should -Be $Upper }
        }

        It 'works out (HoldMinutes / 60) x VmCount x UsdPerHour: <Hold> minutes, <Count> machines, <Rate> USD an hour is <Expect>' -ForEach @(
            @{ Hold = 60; Count = 1; Rate = 1; Expect = 1 }
            @{ Hold = 480; Count = 6; Rate = 0.0416; Expect = 1.9968 }
            @{ Hold = 90; Count = 2; Rate = 0.1; Expect = 0.3 }
            @{ Hold = 1; Count = 1; Rate = 60; Expect = 1 }
            @{ Hold = 100; Count = 3; Rate = 0.1; Expect = 0.5 }
            @{ Hold = 0; Count = 3; Rate = 5; Expect = 0 }
            @{ Hold = 30; Count = 0; Rate = 5; Expect = 0 }
            @{ Hold = 30; Count = 4; Rate = 0; Expect = 0 }
            @{ Hold = 7.5; Count = 2; Rate = 4; Expect = 1 }
        ) {
            $result = Test-AsrCostGuard -HoldMinutes $Hold -VmCount $Count -Limits @{} -UsdPerHour $Rate
            $result.UpperBoundUsd | Should -BeOfType ([double])
            $result.UpperBoundUsd | Should -Be $Expect
        }

        It 'reads a price of zero as a price: the upper bound is 0 and not null, and a budget of 0 is not exceeded by it' {
            $result = Test-AsrCostGuard -HoldMinutes 120 -VmCount 3 -Limits @{ BudgetUsd = 0 } -UsdPerHour 0
            $result.UpperBoundUsd | Should -Not -BeNullOrEmpty
            $result.UpperBoundUsd | Should -Be 0
            $result.Allowed | Should -BeTrue
            (Test-AsrCostGuard -HoldMinutes 120 -VmCount 3 -Limits @{ BudgetUsd = 0 } -UsdPerHour 0.01).Reason | Should -BeExactly 'budget'
        }

        It 'accepts every kind of number: <Type>' -ForEach @(
            @{ Type = 'int'; Hold = [int]60; Count = [int]2; Rate = [int]3 }
            @{ Type = 'long (what ConvertFrom-Json gives)'; Hold = [long]60; Count = [long]2; Rate = [long]3 }
            @{ Type = 'double'; Hold = [double]60; Count = [double]2; Rate = [double]3 }
            @{ Type = 'decimal'; Hold = [decimal]60; Count = [decimal]2; Rate = [decimal]3 }
            @{ Type = 'byte'; Hold = [byte]60; Count = [byte]2; Rate = [byte]3 }
            @{ Type = 'uint64'; Hold = [uint64]60; Count = [uint64]2; Rate = [uint64]3 }
        ) {
            $result = Test-AsrCostGuard -HoldMinutes $Hold -VmCount $Count -Limits @{ MaxItems = [long]6; MaxHoldMinutes = [double]480; BudgetUsd = [decimal]6 } -UsdPerHour $Rate
            $result.Allowed | Should -BeTrue
            $result.UpperBoundUsd | Should -Be 6
        }

        It 'reads the names of Limits without regard to letter case, as a hashtable does, and refuses a name that is given twice' {
            (Test-AsrCostGuard -HoldMinutes 10 -VmCount 7 -Limits @{ maxitems = 6 }).Reason | Should -BeExactly 'item-limit'
            (Test-AsrCostGuard -HoldMinutes 10 -VmCount 1 -Limits ([ordered]@{ MAXHOLDMINUTES = 5 })).Reason | Should -BeExactly 'hold-limit'
            $twice = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
            $twice['MaxItems'] = 6
            $twice['maxitems'] = 1
            $failure = Get-Failure { Test-AsrCostGuard -HoldMinutes 10 -VmCount 1 -Limits $twice }
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
            $failure.Exception.ParamName | Should -BeExactly 'Limits'
        }

        It 'accepts any dictionary for Limits: an ordered one and a generic one' {
            (Test-AsrCostGuard -HoldMinutes 10 -VmCount 7 -Limits ([ordered]@{ MaxItems = 6 })).Reason | Should -BeExactly 'item-limit'
            $generic = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
            $generic['MaxItems'] = 6
            (Test-AsrCostGuard -HoldMinutes 10 -VmCount 7 -Limits $generic).Reason | Should -BeExactly 'item-limit'
        }
    }

    Context 'the refusal of an input that is not a usable number' {
        It 'raises an ArgumentException that names HoldMinutes for <Label> and never shows the value' -ForEach @(
            @{ Label = 'a negative number'; Value = -1 }
            @{ Label = 'a tiny negative number'; Value = -0.0001 }
            @{ Label = 'a text'; Value = 'abc' }
            @{ Label = 'a text that looks like a number'; Value = '60' }
            @{ Label = 'a boolean'; Value = $true }
            @{ Label = 'null'; Value = $null }
            @{ Label = 'not a number'; Value = [double]::NaN }
            @{ Label = 'infinity'; Value = [double]::PositiveInfinity }
            @{ Label = 'negative infinity'; Value = [double]::NegativeInfinity }
            @{ Label = 'a list'; Value = @(1) }
            @{ Label = 'a date'; Value = [datetime]::new(2026, 11, 10, 0, 0, 0, [System.DateTimeKind]::Utc) }
            @{ Label = 'a number that does not fit a decimal'; Value = [double]1e300 }
            @{ Label = 'a character'; Value = [char]'5' }
        ) {
            $failure = Get-Failure { Test-AsrCostGuard -HoldMinutes $Value -VmCount 1 -Limits @{} }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
            $failure.Exception.ParamName | Should -BeExactly 'HoldMinutes'
            $failure.Exception.Message | Should -Not -Match 'abc'
        }

        It 'raises an ArgumentException that names VmCount for <Label>' -ForEach @(
            @{ Label = 'a negative number'; Value = -1 }
            @{ Label = 'a fraction'; Value = 1.5 }
            @{ Label = 'a tiny fraction'; Value = 0.0001 }
            @{ Label = 'a text'; Value = 'two' }
            @{ Label = 'a text that looks like a number'; Value = '2' }
            @{ Label = 'a boolean'; Value = $false }
            @{ Label = 'null'; Value = $null }
            @{ Label = 'not a number'; Value = [double]::NaN }
            @{ Label = 'infinity'; Value = [double]::PositiveInfinity }
            @{ Label = 'a list'; Value = @(1, 2) }
        ) {
            $failure = Get-Failure { Test-AsrCostGuard -HoldMinutes 10 -VmCount $Value -Limits @{} }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
            $failure.Exception.ParamName | Should -BeExactly 'VmCount'
        }

        It 'raises an ArgumentException that names UsdPerHour for <Label>' -ForEach @(
            @{ Label = 'a negative number'; Value = -0.01 }
            @{ Label = 'a text'; Value = 'cheap' }
            @{ Label = 'a text that looks like a number'; Value = '0.5' }
            @{ Label = 'a boolean'; Value = $true }
            @{ Label = 'not a number'; Value = [double]::NaN }
            @{ Label = 'infinity'; Value = [double]::PositiveInfinity }
            @{ Label = 'a list'; Value = @(1) }
        ) {
            $failure = Get-Failure { Test-AsrCostGuard -HoldMinutes 10 -VmCount 1 -Limits @{} -UsdPerHour $Value }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
            $failure.Exception.ParamName | Should -BeExactly 'UsdPerHour'
        }

        It 'raises an ArgumentException that names Limits for <Label>' -ForEach @(
            @{ Label = 'null'; Limits = $null }
            @{ Label = 'a text'; Limits = 'MaxItems=6' }
            @{ Label = 'a list'; Limits = @(6) }
            @{ Label = 'an object that is no dictionary'; Limits = [pscustomobject]@{ MaxItems = 6 } }
            @{ Label = 'a name that is not a limit'; Limits = @{ Budget = 5 } }
            @{ Label = 'a name that is a limit with a letter added'; Limits = @{ MaxItemsX = 5 } }
            @{ Label = 'a limit that is a text'; Limits = @{ MaxItems = 'six' } }
            @{ Label = 'a limit that is a text that looks like a number'; Limits = @{ MaxItems = '6' } }
            @{ Label = 'MaxItems that is negative'; Limits = @{ MaxItems = -1 } }
            @{ Label = 'MaxItems that is a fraction'; Limits = @{ MaxItems = 5.5 } }
            @{ Label = 'MaxHoldMinutes that is negative'; Limits = @{ MaxHoldMinutes = -1 } }
            @{ Label = 'MaxHoldMinutes that is not a number'; Limits = @{ MaxHoldMinutes = [double]::NaN } }
            @{ Label = 'BudgetUsd that is negative'; Limits = @{ BudgetUsd = -0.01 } }
            @{ Label = 'BudgetUsd that is infinite'; Limits = @{ BudgetUsd = [double]::PositiveInfinity } }
            @{ Label = 'BudgetUsd that is a boolean'; Limits = @{ BudgetUsd = $true } }
        ) {
            $failure = Get-Failure { Test-AsrCostGuard -HoldMinutes 10 -VmCount 1 -Limits $Limits -UsdPerHour 1 }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
            $failure.Exception.ParamName | Should -BeExactly 'Limits'
        }

        It 'refuses a cost that is too large to work out, with an ArgumentException, and not a decimal overflow' {
            $failure = Get-Failure { Test-AsrCostGuard -HoldMinutes ([decimal]::MaxValue) -VmCount ([decimal]1000000) -Limits @{} -UsdPerHour ([decimal]1000000) }
            $failure | Should -Not -BeNullOrEmpty
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
        }

        It 'refuses a bad input before it answers, also when an earlier limit would have refused first: a hold that is a text is no hold-limit' {
            $failure = Get-Failure { Test-AsrCostGuard -HoldMinutes 'long' -VmCount 99 -Limits @{ MaxItems = 1 } }
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
        }
    }
}

# ---- end of the cost guard: the commits that follow add the Describes below this line ----

Describe 'Get-AsrTestFailoverLeftover.' {
    BeforeAll {
        function Get-MachineId {
            param([Parameter(Mandatory)][string]$Name, [string]$Group = (Get-AsrTestId -Kind 'recovery-group'))
            $Group + '/providers/Microsoft.Compute/virtualMachines/' + $Name
        }
        function Invoke-Leftover {
            # The leftovers as an array that stays an array when it is empty or holds one item (the comma); a caller reads it with a variable or in parentheses and never wraps it in @().
            param([string]$RunId)
            $arguments = @{ Context = $script:Context; VaultId = $script:Vault }
            if ($PSBoundParameters.ContainsKey('RunId')) { $arguments['RunId'] = $RunId }
            , @(Get-AsrTestFailoverLeftover @arguments)
        }
    }

    BeforeEach {
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:Dir
        $script:Context = New-AsrTestContext -ArtifactsDir $script:Dir
        $script:Vault = Get-AsrTestId -Kind 'vault'
        $script:GroupId = Get-AsrTestId -Kind 'recovery-group'
    }

    Context 'which items are leftovers' {
        It 'finds none in a vault whose items wait for nothing, and sends one read of the list and no query' {
            $world = New-GuardWorld -Item 'vm-idle', 'vm-listed-no-job', 'vm-job-no-op'
            (Invoke-Leftover).Count | Should -Be 0
            $world.Calls.Count | Should -Be 1
            $world.Calls[0].Method | Should -BeExactly 'GET'
            $world.Calls[0].Path | Should -BeLike '*/replicationProtectedItems'
        }

        It 'returns only the items that list the cleanup operation and name a job, in the order of the list' {
            $null = New-GuardWorld
            $found = Invoke-Leftover
            @($found | ForEach-Object { $_.ItemId.Substring($_.ItemId.LastIndexOf('/') + 1) }) | Should -Be @('vm-pending-a', 'vm-pending-b', 'vm-pending-c', 'vm-pending-no-machine', 'vm-pending-other-group', 'vm-pending-hyperv')
        }

        It 'gives the id of the item and the name of the pending job as the item shows it' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            $found = Invoke-Leftover
            $found.Count | Should -Be 1
            $found[0].ItemId | Should -BeExactly (Get-GuardItemId -Name 'vm-pending-a')
            $found[0].JobName | Should -BeExactly (Get-GuardToken)['{jobA}']
        }

        It 'does not list an item that lists the operation and names no job, or names a job and lists no operation' {
            $null = New-GuardWorld -Item 'vm-listed-no-job', 'vm-job-no-op', 'vm-pending-a'
            (Invoke-Leftover).Count | Should -Be 1
        }

        It 'lists a pending item of a hybrid kind too, as a leftover that nothing proves' {
            $null = New-GuardWorld -Item 'vm-pending-hyperv'
            $found = Invoke-Leftover
            $found.Count | Should -Be 1
            $found[0].Attribution | Should -BeExactly 'foreign'
        }

        It 'is foreign when the id of the item is not under the vault, whatever a lease and the tags of the machine say: nothing outside the vault is attributed' {
            $world = New-GuardWorld -Item 'vm-pending-a' -Group 'machine-a', 'nic-a'
            $item = $world.State.Pages[0].Items[0]
            $item.id = $item.id.Replace('/vaults/rsv-test-01/', '/vaults/rsv-other-02/')
            $item.id | Should -Not -BeLike ($script:Vault + '/*')
            $lease = New-AsrTestContext -ArtifactsDir $script:Dir -RunId 'lab-a'
            $null = Write-AsrLease -Context $lease -ItemId $item.id -JobName (Get-GuardToken)['{jobA}'] -StartRequestedUtc ([datetime]::new(2026, 11, 10, 8, 0, 0, [System.DateTimeKind]::Utc)) -ExpiresUtc ([datetime]::new(2026, 11, 10, 16, 0, 0, [System.DateTimeKind]::Utc))
            $found = Invoke-Leftover
            $found.Count | Should -Be 1
            $found[0].Attribution | Should -BeExactly 'foreign'
            $found[0].RunId | Should -BeNullOrEmpty
            $found[0].CleanupRef | Should -BeNullOrEmpty
        }

        It 'follows the list to its last page' {
            $world = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-b'
            $first = $world.State.Pages[0].Items
            $world.State.Pages = @(
                @{ Items = @($first[0]); Next = ('https://management.azure.com' + $script:Vault + '/replicationProtectedItems?api-version=2026-07-01&$skiptoken=1') }
                @{ Items = @($first[1]); Next = $null }
            )
            (Invoke-Leftover).Count | Should -Be 2
        }

        It 'raises an ArgumentException for a vault id that is not a vault id, before any call' {
            $world = New-GuardWorld -Item 'vm-pending-a'
            { Get-AsrTestFailoverLeftover -Context $script:Context -VaultId '/subscriptions/x/resourceGroups/y' } | Should -Throw -ExceptionType ([System.ArgumentException])
            $world.Calls.Count | Should -Be 0
        }

        It 'lets the error of a failed list read through unchanged' {
            $world = New-GuardWorld -Item 'vm-pending-a'
            Add-AsrFakeRoute -World $world -Method 'GET' -Pattern '/replicationProtectedItems$' -Reply { throw (New-AsrWrapperError -Status 403 -Code 'AuthorizationFailed') }
            { Invoke-Leftover } | Should -Throw -ErrorId 'Asr.Forbidden'
        }

        It 'raises the ArgumentException of the client when the context has no artifacts folder, and never runs without the leases' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            $bare = New-AsrTestContext
            $bare.ArtifactsDir = ''
            { Get-AsrTestFailoverLeftover -Context $bare -VaultId $script:Vault } | Should -Throw -ExceptionType ([System.ArgumentException])
        }
    }

    Context 'attribution by a lease (Basis lease)' {
        It 'is owned by the run whose lease names the item and the pending job, with the end of the hold of the lease' {
            $null = New-GuardWorld -Item 'vm-pending-a' -Group 'machine-a', 'nic-a', 'disk-a'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $found = Invoke-Leftover
            $found.Count | Should -Be 1
            $found[0].Attribution | Should -BeExactly 'owned'
            $found[0].Basis | Should -BeExactly 'lease'
            $found[0].RunId | Should -BeExactly 'lab-a'
            $found[0].JobName | Should -BeExactly (Get-GuardToken)['{jobA}']
            $found[0].ExpiresUtc | Should -BeOfType ([datetime])
            $found[0].ExpiresUtc | Should -Be ([datetime]::new(2026, 11, 10, 16, 0, 0, [System.DateTimeKind]::Utc))
            $found[0].ExpiresUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        }

        It 'compares the job name without regard to letter case, as Azure does' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            $upper = (Get-GuardToken)['{jobA}'].ToUpperInvariant()
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir -JobName $upper
            (Invoke-Leftover)[0].Basis | Should -BeExactly 'lease'
        }

        It 'compares the item id without regard to letter case, as Azure does' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            $context = New-AsrTestContext -ArtifactsDir $script:Dir -RunId 'lab-a'
            $item = (Get-GuardItemId -Name 'vm-pending-a').ToUpperInvariant()
            $null = Write-AsrLease -Context $context -ItemId $item -StartRequestedUtc ([datetime]::new(2026, 11, 10, 8, 0, 0, [System.DateTimeKind]::Utc)) -ExpiresUtc ([datetime]::new(2026, 11, 10, 16, 0, 0, [System.DateTimeKind]::Utc)) -JobName (Get-GuardToken)['{jobA}']
            @(Get-AsrLease -Context $script:Context).Count | Should -Be 1
            (Invoke-Leftover)[0].Basis | Should -BeExactly 'lease'
        }

        It 'attributes nothing by a lease that names no job: the item is foreign' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            Write-GuardLease -Case 'a-unnamed' -ArtifactsDir $script:Dir
            $found = Invoke-Leftover
            $found[0].Attribution | Should -BeExactly 'foreign'
            $found[0].RunId | Should -BeNullOrEmpty
        }

        It 'attributes nothing by a lease that names another job than the pending one: the item is foreign' {
            $null = New-GuardWorld -Item 'vm-pending-b'
            Write-GuardLease -Case 'b-older-job' -ArtifactsDir $script:Dir
            (Invoke-Leftover)[0].Attribution | Should -BeExactly 'foreign'
        }

        It 'attributes nothing by a lease of another item' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            Write-GuardLease -Case 'c-named' -ArtifactsDir $script:Dir -JobName (Get-GuardToken)['{jobA}']
            (Invoke-Leftover)[0].Attribution | Should -BeExactly 'foreign'
        }

        It 'is owned by the run of the current job when a lease of an older job of the same item is there too' {
            $null = New-GuardWorld -Item 'vm-pending-b'
            Write-GuardLease -Case 'b-older-job' -ArtifactsDir $script:Dir -RunId 'lab-old'
            Write-GuardLease -Case 'b-named' -ArtifactsDir $script:Dir
            $found = Invoke-Leftover
            $found[0].Attribution | Should -BeExactly 'owned'
            $found[0].RunId | Should -BeExactly 'lab-b'
        }

        It 'is foreign when two runs have a lease that names the item and the same pending job: nothing is guessed between them' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir -RunId 'lab-z'
            $found = Invoke-Leftover
            $found[0].Attribution | Should -BeExactly 'foreign'
            $found[0].CleanupRef | Should -BeNullOrEmpty
        }

        It 'skips a lease file that is not a sound lease, and the item stays foreign' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $file = @(Get-ChildItem -LiteralPath $script:Dir -File -Filter 'asr-lease-*.json')[0].FullName
            [System.IO.File]::WriteAllText($file, '{ "schemaVersion": 1, "runId": "lab-a" }')
            (Invoke-Leftover)[0].Attribution | Should -BeExactly 'foreign'
        }

        It 'reads only the artifacts folder of the context: a lease of another folder attributes nothing' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            $other = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            Write-GuardLease -Case 'a-named' -ArtifactsDir $other
            (Invoke-Leftover)[0].Attribution | Should -BeExactly 'foreign'
        }
    }

    Context 'attribution by the run tags of the test machine (Basis tags)' {
        It 'is owned by the run that the tags of the machine prove, with the expiry of the tag set' {
            $null = New-GuardWorld -Item 'vm-pending-b' -Group 'machine-b', 'storage-b'
            $found = Invoke-Leftover
            $found.Count | Should -Be 1
            $found[0].Attribution | Should -BeExactly 'owned'
            $found[0].Basis | Should -BeExactly 'tags'
            $found[0].RunId | Should -BeExactly 'lab-b'
            $found[0].ExpiresUtc | Should -Be ([datetime]::new(2026, 11, 10, 10, 0, 0, [System.DateTimeKind]::Utc))
            $found[0].ExpiresUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
            $found[0].JobName | Should -BeExactly (Get-GuardToken)['{jobB}']
        }

        It 'reads the expiry that Get-ForgeRunTag wrote, whatever the run id and the hold: <RunId>, <Minutes> minutes' -ForEach @(
            @{ RunId = 'lab-b'; Minutes = 1 }
            @{ RunId = 'dr-20261110-0a1b2c3d'; Minutes = 90 }
            @{ RunId = 'x'; Minutes = 20160 }
            @{ RunId = ('a' * 40); Minutes = 480 }
        ) {
            $world = New-GuardWorld -Item 'vm-pending-b'
            $tag = Get-GuardRunTag -RunId $RunId -TtlMinutes $Minutes
            $world.Graph.Group['rg-dr-test'] = @(@{ id = (Get-MachineId -Name 'vm-pending-b-test'); name = 'vm-pending-b-test'; type = 'microsoft.compute/virtualmachines'; tags = $tag })
            $found = Invoke-Leftover
            $found[0].RunId | Should -BeExactly $RunId
            $found[0].ExpiresUtc | Should -Be ([datetime]::new(2026, 11, 10, 8, 0, 0, [System.DateTimeKind]::Utc).AddMinutes($Minutes))
        }

        It 'lists the resources of the group that carry the tags of the run, in ordinal order: the machine, its interface, its disk' {
            $null = New-GuardWorld -Item 'vm-pending-a' -Group 'machine-a', 'nic-a', 'disk-a', 'machine-b', 'unrelated-vm', 'no-tags', 'storage-b'
            $found = Invoke-Leftover
            $found[0].RunId | Should -BeExactly 'lab-a'
            $found[0].ResourceIds | Should -Be @(
                (Get-AsrTestId -Kind 'recovery-group') + '/providers/Microsoft.Compute/disks/vm-pending-a-test-osdisk'
                (Get-AsrTestId -Kind 'recovery-group') + '/providers/Microsoft.Compute/virtualMachines/vm-pending-a-test'
                (Get-AsrTestId -Kind 'recovery-group') + '/providers/Microsoft.Network/networkInterfaces/vm-pending-a-test-nic'
            )
            $found[0].ResourceIds -is [string[]] | Should -BeTrue
        }

        It 'finds the machine whatever the letter case of its id and name in the answer' {
            $world = New-GuardWorld -Item 'vm-pending-b'
            $world.Graph.Group['rg-dr-test'] = @(@{ id = (Get-MachineId -Name 'VM-PENDING-B-TEST').ToLowerInvariant(); name = 'VM-PENDING-B-TEST'; type = 'microsoft.compute/virtualmachines'; tags = (Get-GuardRunTag -RunId 'lab-b' -TtlMinutes 120) })
            (Invoke-Leftover)[0].Basis | Should -BeExactly 'tags'
        }

        It 'is foreign when the group holds no machine of that name: <Label>' -ForEach @(
            @{ Label = 'the group has no row at all'; Row = @() }
            @{ Label = 'the machine is another machine'; Row = @(@{ id = 'MACHINE:vm-unrelated'; name = 'vm-unrelated'; type = 'microsoft.compute/virtualmachines'; tags = 'RUN:lab-b' }) }
            @{ Label = 'the resource of that name is an interface and not a machine'; Row = @(@{ id = 'NIC:vm-pending-b-test'; name = 'vm-pending-b-test'; type = 'microsoft.network/networkinterfaces'; tags = 'RUN:lab-b' }) }
            @{ Label = 'the machine has no tags'; Row = @(@{ id = 'MACHINE:vm-pending-b-test'; name = 'vm-pending-b-test'; type = 'microsoft.compute/virtualmachines'; tags = $null }) }
            @{ Label = 'the machine has other tags only'; Row = @(@{ id = 'MACHINE:vm-pending-b-test'; name = 'vm-pending-b-test'; type = 'microsoft.compute/virtualmachines'; tags = @{ Owner = 'someone' } }) }
            @{ Label = 'the machine of the name is in another group'; Row = @(@{ id = 'OTHER:vm-pending-b-test'; name = 'vm-pending-b-test'; type = 'microsoft.compute/virtualmachines'; tags = 'RUN:lab-b' }) }
        ) {
            $world = New-GuardWorld -Item 'vm-pending-b'
            $rows = foreach ($entry in $Row) {
                $id = $entry.id
                if ($id.StartsWith('MACHINE:', [System.StringComparison]::Ordinal)) { $id = Get-MachineId -Name $id.Substring(8) }
                elseif ($id.StartsWith('NIC:', [System.StringComparison]::Ordinal)) { $id = $script:GroupId + '/providers/Microsoft.Network/networkInterfaces/' + $id.Substring(4) }
                elseif ($id.StartsWith('OTHER:', [System.StringComparison]::Ordinal)) { $id = Get-MachineId -Name $id.Substring(6) -Group '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-dr-elsewhere' }
                $tag = $entry.tags
                if ($tag -is [string] -and $tag.StartsWith('RUN:', [System.StringComparison]::Ordinal)) { $tag = Get-GuardRunTag -RunId $tag.Substring(4) -TtlMinutes 120 }
                @{ id = $id; name = $entry.name; type = $entry.type; tags = $tag }
            }
            $world.Graph.Group['rg-dr-test'] = @($rows)
            $found = Invoke-Leftover
            $found.Count | Should -Be 1
            $found[0].Attribution | Should -BeExactly 'foreign'
            $found[0].CleanupRef | Should -BeNullOrEmpty
        }

        It 'is foreign when the tags of the machine do not prove a run: <Label>' -ForEach @(
            @{ Label = 'no expiry tag'; Change = { param($t) $t.Remove('forge-expires-utc') } }
            @{ Label = 'an expiry that is no date'; Change = { param($t) $t['forge-expires-utc'] = 'tomorrow' } }
            @{ Label = 'an expiry with a space for the T'; Change = { param($t) $t['forge-expires-utc'] = '2026-11-10 10:00:00' } }
            @{ Label = 'an expiry with an offset'; Change = { param($t) $t['forge-expires-utc'] = '2026-11-10T10:00:00+01:00' } }
            @{ Label = 'an expiry with a fraction of a second'; Change = { param($t) $t['forge-expires-utc'] = '2026-11-10T10:00:00.5Z' } }
            @{ Label = 'an expiry that does not exist'; Change = { param($t) $t['forge-expires-utc'] = '2026-02-30T10:00:00Z' } }
            @{ Label = 'a hold of 0 minutes'; Change = { param($t) $t['forge-ttl-minutes'] = '0' } }
            @{ Label = 'a hold of 20161 minutes'; Change = { param($t) $t['forge-ttl-minutes'] = '20161' } }
            @{ Label = 'no hold tag'; Change = { param($t) $t.Remove('forge-ttl-minutes') } }
            @{ Label = 'two run ids in the two tags'; Change = { param($t) $t['forge-drill-id'] = 'lab-x' } }
            @{ Label = 'no drillId'; Change = { param($t) $t.Remove('drillId') } }
            @{ Label = 'a run id with a zero-width space in both tags'; Change = { param($t) $t['drillId'] = 'lab-b' + [char]0x200B; $t['forge-drill-id'] = 'lab-b' + [char]0x200B } }
            @{ Label = 'a run id in capitals in both tags'; Change = { param($t) $t['drillId'] = 'LAB-B'; $t['forge-drill-id'] = 'LAB-B' } }
            @{ Label = 'a run id of 41 characters'; Change = { param($t) $t['drillId'] = 'a' * 41; $t['forge-drill-id'] = 'a' * 41 } }
        ) {
            $world = New-GuardWorld -Item 'vm-pending-b'
            $tag = Get-GuardRunTag -RunId 'lab-b' -TtlMinutes 120
            & $Change $tag
            $world.Graph.Group['rg-dr-test'] = @(@{ id = (Get-MachineId -Name 'vm-pending-b-test'); name = 'vm-pending-b-test'; type = 'microsoft.compute/virtualmachines'; tags = $tag })
            $found = Invoke-Leftover
            $found[0].Attribution | Should -BeExactly 'foreign'
            $found[0].RunId | Should -BeNullOrEmpty
            $found[0].CleanupRef | Should -BeNullOrEmpty
        }

        It 'is owned with no known expiry when the tag set is sound and another tag holds a second value of the shape of an expiry' {
            $world = New-GuardWorld -Item 'vm-pending-b'
            $tag = Get-GuardRunTag -RunId 'lab-b' -TtlMinutes 120
            $tag['Created'] = '2026-11-01T00:00:00Z'
            $world.Graph.Group['rg-dr-test'] = @(@{ id = (Get-MachineId -Name 'vm-pending-b-test'); name = 'vm-pending-b-test'; type = 'microsoft.compute/virtualmachines'; tags = $tag })
            $found = Invoke-Leftover
            $found[0].Attribution | Should -BeExactly 'owned'
            $found[0].RunId | Should -BeExactly 'lab-b'
            $found[0].ExpiresUtc | Should -BeNullOrEmpty
        }

        It 'is owned when another tag repeats the expiry text, because the expiry is still the one distinct value' {
            $world = New-GuardWorld -Item 'vm-pending-b'
            $tag = Get-GuardRunTag -RunId 'lab-b' -TtlMinutes 120
            $tag['Copy'] = $tag['forge-expires-utc']
            $world.Graph.Group['rg-dr-test'] = @(@{ id = (Get-MachineId -Name 'vm-pending-b-test'); name = 'vm-pending-b-test'; type = 'microsoft.compute/virtualmachines'; tags = $tag })
            (Invoke-Leftover)[0].ExpiresUtc | Should -Be ([datetime]::new(2026, 11, 10, 10, 0, 0, [System.DateTimeKind]::Utc))
        }

        It 'reads the names of the tags without regard to letter case, as Azure and Test-ForgeRunTag do' {
            $world = New-GuardWorld -Item 'vm-pending-b'
            $tag = Get-GuardRunTag -RunId 'lab-b' -TtlMinutes 120
            $upper = @{}
            foreach ($pair in $tag.GetEnumerator()) { $upper[$pair.Key.ToUpperInvariant()] = $pair.Value }
            $world.Graph.Group['rg-dr-test'] = @(@{ id = (Get-MachineId -Name 'vm-pending-b-test'); name = 'vm-pending-b-test'; type = 'microsoft.compute/virtualmachines'; tags = $upper })
            $found = Invoke-Leftover
            $found[0].RunId | Should -BeExactly 'lab-b'
            $found[0].ExpiresUtc | Should -Be ([datetime]::new(2026, 11, 10, 10, 0, 0, [System.DateTimeKind]::Utc))
        }

        It 'is foreign when the item gives no test machine name: the group is read and nothing is found' {
            $world = New-GuardWorld -Item 'vm-pending-no-machine' -Group 'machine-a', 'nic-a'
            $found = Invoke-Leftover
            $found[0].Attribution | Should -BeExactly 'foreign'
            @($world.Calls | Where-Object { $_.Method -ceq 'POST' }).Count | Should -BeLessOrEqual 1
        }

        It 'reads no group for an item whose recovery group the item does not give' {
            $world = New-GuardWorld -Item 'vm-pending-hyperv'
            $null = Invoke-Leftover
            @($world.Calls | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
        }

        It 'finds the machine on the second page of the answer' {
            $world = New-GuardWorld -Item 'vm-pending-b' -Group 'unrelated-vm', 'no-tags', 'storage-b', 'machine-b'
            $world.Graph.PageSize = 2
            $found = Invoke-Leftover
            $found[0].Basis | Should -BeExactly 'tags'
            @($world.Calls | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 2
        }

        It 'is foreign, and does not raise, when the answer is cut short and the machine is not among the rows it holds' {
            $world = New-GuardWorld -Item 'vm-pending-b' -Group 'unrelated-vm'
            $world.Graph.Truncated = $true
            (Invoke-Leftover)[0].Attribution | Should -BeExactly 'foreign'
        }

        It 'lets the error of a failed Resource Graph read through unchanged, so that a leftover is never read as foreign for want of a read' {
            $world = New-GuardWorld -Item 'vm-pending-b'
            $world.Graph.Error = New-AsrWrapperError -Status 403 -Code 'AuthorizationFailed'
            { Invoke-Leftover } | Should -Throw -ErrorId 'ScanAzRestFailed'
        }

        It 'reads each recovery group once for any number of items: two groups, two queries' {
            $world = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-b', 'vm-pending-c', 'vm-pending-other-group' -Group 'machine-a', 'machine-b' -OtherGroup 'machine-other'
            $found = Invoke-Leftover
            $found.Count | Should -Be 4
            $reads = @($world.Calls | Where-Object { $_.Method -ceq 'POST' })
            $reads.Count | Should -Be 2
            $reads | ForEach-Object { $_.Path | Should -BeExactly '/providers/Microsoft.ResourceGraph/resources' }
        }

        It 'sends a query that holds only the name of the group, scoped to the subscription of the group' {
            $world = New-GuardWorld -Item 'vm-pending-b' -Group 'machine-b'
            $null = Invoke-Leftover
            $reads = @($world.Calls | Where-Object { $_.Method -ceq 'POST' })
            $reads.Count | Should -Be 1
            $reads[0].Body['query'] | Should -BeExactly "resources | where resourceGroup =~ 'rg-dr-test' | project id, name, type, tags"
            @($reads[0].Body['subscriptions']) | Should -Be @(Get-AsrTestId -Kind 'subscription')
        }

        It 'ignores a row of the answer that is not a resource with an id, and still finds the machine' -ForEach @(
            @{ Label = 'a number'; Junk = 7 }
            @{ Label = 'a text'; Junk = 'not a row' }
            @{ Label = 'a row with no id'; Junk = @{ name = 'vm-pending-b-test'; tags = @{ Owner = 'x' } } }
            @{ Label = 'a row whose id is a number'; Junk = @{ id = 5; name = 'vm-pending-b-test'; tags = @{} } }
            @{ Label = 'a row whose id is empty'; Junk = @{ id = ''; name = 'vm-pending-b-test'; tags = @{} } }
            @{ Label = 'a row whose tags are a text'; Junk = @{ id = 'x'; name = 'x'; tags = 'owner' } }
            @{ Label = 'a row whose tags are a list'; Junk = @{ id = 'x'; name = 'x'; tags = @('a', 'b') } }
        ) {
            $world = New-GuardWorld -Item 'vm-pending-b'
            $good = @{ id = (Get-MachineId -Name 'vm-pending-b-test'); name = 'vm-pending-b-test'; type = 'microsoft.compute/virtualmachines'; tags = (Get-GuardRunTag -RunId 'lab-b' -TtlMinutes 120) }
            $world.Graph.Group['rg-dr-test'] = @($Junk, $good)
            (Invoke-Leftover)[0].RunId | Should -BeExactly 'lab-b'
        }

        It 'sends no query and reads no machine for a recovery group that is not exactly a subscription and a group name: <Label>' -ForEach @(
            @{ Label = 'a name with a quote'; Group = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg'x" }
            @{ Label = 'a name that closes the quote and adds a clause'; Group = "/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg' | take 1 //" }
            @{ Label = 'a name with a pipe'; Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg|take' }
            @{ Label = 'a name with a semicolon'; Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg;x' }
            @{ Label = 'a name with a space'; Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg x' }
            @{ Label = 'a name with a double quote'; Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg"x' }
            @{ Label = 'a name with a backslash'; Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg\x' }
            @{ Label = 'a name with parentheses'; Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg(1)' }
            @{ Label = 'a name with a letter that is not ASCII'; Group = ('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-' + [char]0x00E9) }
            @{ Label = 'a name with a zero-width space'; Group = ('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-dr' + [char]0x200B + '-test') }
            @{ Label = 'a name of 91 characters'; Group = ('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/' + ('a' * 91)) }
            @{ Label = 'a name of two dots'; Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/..' }
            @{ Label = 'a name of one dot'; Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/.' }
            @{ Label = 'no name'; Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/' }
            @{ Label = 'a trailing slash'; Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-dr-test/' }
            @{ Label = 'a resource below the group'; Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-dr-test/providers/Microsoft.Compute/virtualMachines/x' }
            @{ Label = 'a subscription that is no GUID'; Group = '/subscriptions/not-a-guid/resourceGroups/rg-dr-test' }
            @{ Label = 'a subscription with a letter that is not hexadecimal'; Group = '/subscriptions/0000000g-0000-0000-0000-000000000003/resourceGroups/rg-dr-test' }
            @{ Label = 'a word of the path with a zero-width space'; Group = ('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups' + [char]0x200B + '/rg-dr-test') }
            @{ Label = 'the long s for the s of subscriptions'; Group = ('/' + [char]0x017F + 'ubscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-dr-test') }
            @{ Label = 'another word for resourceGroups'; Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resources/rg-dr-test' }
            @{ Label = 'no leading slash'; Group = 'subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-dr-test' }
            @{ Label = 'an empty text'; Group = '' }
        ) {
            $world = New-GuardWorld -Item 'vm-pending-b' -Group 'machine-b'
            $world.State.Pages[0].Items[0].properties.providerSpecificDetails.recoveryAzureResourceGroupId = $Group
            $found = Invoke-Leftover
            $found.Count | Should -Be 1
            $found[0].Attribution | Should -BeExactly 'foreign'
            @($world.Calls | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
        }

        It 'sends the query for a group written in any letter case of the path words, and for a name of dots, underscores and hyphens' -ForEach @(
            @{ Group = '/SUBSCRIPTIONS/00000000-0000-0000-0000-000000000003/RESOURCEGROUPS/rg-dr-test'; Name = 'rg-dr-test' }
            @{ Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourcegroups/rg-dr-test'; Name = 'rg-dr-test' }
            @{ Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg_dr.test-1'; Name = 'rg_dr.test-1' }
            @{ Group = ('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/' + ('a' * 90)); Name = ('a' * 90) }
            @{ Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/.a'; Name = '.a' }
        ) {
            $world = New-GuardWorld -Item 'vm-pending-b'
            $world.State.Pages[0].Items[0].properties.providerSpecificDetails.recoveryAzureResourceGroupId = $Group
            $null = Invoke-Leftover
            $reads = @($world.Calls | Where-Object { $_.Method -ceq 'POST' })
            $reads.Count | Should -Be 1
            $reads[0].Body['query'] | Should -BeExactly ("resources | where resourceGroup =~ '$Name' | project id, name, type, tags")
        }

        It 'is foreign when the test machine name cannot be a name: <Label>' -ForEach @(
            @{ Label = 'a zero-width space in it'; Name = ('vm-pending-b-test' + [char]0x200B) }
            @{ Label = 'a slash in it'; Name = 'vm/pending' }
            @{ Label = 'a space in it'; Name = 'vm pending' }
            @{ Label = 'a hyphen first'; Name = '-vm' }
            @{ Label = '65 characters'; Name = ('a' * 65) }
            @{ Label = 'no characters'; Name = '' }
        ) {
            $world = New-GuardWorld -Item 'vm-pending-b' -Group 'machine-b'
            $world.State.Pages[0].Items[0].properties.providerSpecificDetails.tfoAzureVMName = $Name
            $found = Invoke-Leftover
            $found[0].Attribution | Should -BeExactly 'foreign'
        }
    }

    Context 'two kinds of evidence' {
        It 'keeps Basis lease when the machine carries the tags of the same run, and takes the end of the hold from the lease' {
            $null = New-GuardWorld -Item 'vm-pending-a' -Group 'machine-a', 'nic-a', 'disk-a'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $found = Invoke-Leftover
            $found[0].Basis | Should -BeExactly 'lease'
            $found[0].RunId | Should -BeExactly 'lab-a'
            $found[0].ResourceIds.Count | Should -Be 3
        }

        It 'is foreign when the lease names one run and the machine carries the tags of another: neither is trusted' {
            $world = New-GuardWorld -Item 'vm-pending-a'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $world.Graph.Group['rg-dr-test'] = @(@{ id = (Get-MachineId -Name 'vm-pending-a-test'); name = 'vm-pending-a-test'; type = 'microsoft.compute/virtualmachines'; tags = (Get-GuardRunTag -RunId 'lab-z' -TtlMinutes 60) })
            $found = Invoke-Leftover
            $found[0].Attribution | Should -BeExactly 'foreign'
            $found[0].CleanupRef | Should -BeNullOrEmpty
            $found[0].ResourceIds.Count | Should -Be 0
        }

        It 'is owned by the tags when a lease that names no job is there and the machine carries the tags of a run' {
            $world = New-GuardWorld -Item 'vm-pending-b'
            Write-GuardLease -Case 'b-named' -ArtifactsDir $script:Dir -Unnamed
            $world.Graph.Group['rg-dr-test'] = @(@{ id = (Get-MachineId -Name 'vm-pending-b-test'); name = 'vm-pending-b-test'; type = 'microsoft.compute/virtualmachines'; tags = (Get-GuardRunTag -RunId 'lab-b' -TtlMinutes 120) })
            $found = Invoke-Leftover
            $found[0].Basis | Should -BeExactly 'tags'
        }

        It 'is owned by a lease even when the item gives no test machine name, and reads the group for its resources' {
            $null = New-GuardWorld -Item 'vm-pending-no-machine' -Group 'machine-a'
            Write-GuardLease -Case 'no-machine-named' -ArtifactsDir $script:Dir
            $found = Invoke-Leftover
            $found[0].Attribution | Should -BeExactly 'owned'
            $found[0].RunId | Should -BeExactly 'lab-d'
            $found[0].ResourceIds.Count | Should -Be 0
        }

        It 'is owned by a lease for an item of a hybrid kind, which has no recovery group to read: no query is sent' {
            $world = New-GuardWorld -Item 'vm-pending-hyperv'
            Write-GuardLease -Case 'hyperv-named' -ArtifactsDir $script:Dir
            $found = Invoke-Leftover
            $found[0].Attribution | Should -BeExactly 'owned'
            $found[0].Basis | Should -BeExactly 'lease'
            @($world.Calls | Where-Object { $_.Method -ceq 'POST' }).Count | Should -Be 0
        }

        It 'attributes each item by its own evidence: one by a lease, one by tags, one foreign' {
            $null = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-b', 'vm-pending-c' -Group 'machine-a', 'machine-b', 'machine-c-untagged', 'nic-named-like-machine-c'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $found = Invoke-Leftover
            @($found | ForEach-Object { $_.Attribution + '/' + [string]$_.Basis + '/' + [string]$_.RunId }) | Should -Be @('owned/lease/lab-a', 'owned/tags/lab-b', 'foreign//')
        }
    }

    Context 'the cleanup ref' {
        It 'has the one shape of the executor, in this order: kind, resourceId, createdByRunId and jobId' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $ref = (Invoke-Leftover)[0].CleanupRef
            @($ref.PSObject.Properties.Name) | Should -Be @('kind', 'resourceId', 'createdByRunId', 'jobId')
            $ref.kind | Should -BeExactly 'asr-test-failover'
            $ref.resourceId | Should -BeExactly (Get-GuardItemId -Name 'vm-pending-a')
            $ref.createdByRunId | Should -BeExactly 'lab-a'
            $ref.jobId | Should -BeExactly (Get-GuardToken)['{jobA}']
        }

        It 'carries the run that was attributed and not the run id of the context of the caller' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $script:Context.RunId | Should -BeExactly 'drill-test-1'
            (Invoke-Leftover)[0].CleanupRef.createdByRunId | Should -BeExactly 'lab-a'
        }

        It 'carries the name of the pending job as the item spells it, whatever the spelling of the lease' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            $upper = (Get-GuardToken)['{jobA}'].ToUpperInvariant()
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir -JobName $upper
            $found = Invoke-Leftover
            $found[0].CleanupRef.jobId | Should -BeExactly (Get-GuardToken)['{jobA}']
            $found[0].JobName | Should -BeExactly (Get-GuardToken)['{jobA}']
        }

        It 'does not change the context of the caller: its run id, its list of refs and its members stay as they were' {
            $null = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-b' -Group 'machine-b'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $sentinel = [pscustomobject]@{ kind = 'role-assignment'; resourceId = 'x'; createdByRunId = 'drill-test-1' }
            $list = [System.Collections.Generic.List[object]]::new()
            $list.Add($sentinel)
            $restored = @([pscustomobject]@{ kind = 'vm' })
            $script:Context | Add-Member -NotePropertyName 'Restore' -NotePropertyValue ([pscustomobject]@{ CleanupRefs = $list; RestoredRefs = $restored })
            $before = @($script:Context.PSObject.Properties.Name)
            $found = Invoke-Leftover
            $found.Count | Should -Be 2
            $found | ForEach-Object { $_.CleanupRef | Should -Not -BeNullOrEmpty }
            $script:Context.RunId | Should -BeExactly 'drill-test-1'
            @($script:Context.PSObject.Properties.Name) | Should -Be $before
            [object]::ReferenceEquals($script:Context.Restore.CleanupRefs, $list) | Should -BeTrue
            $list.Count | Should -Be 1
            [object]::ReferenceEquals($list[0], $sentinel) | Should -BeTrue
            [object]::ReferenceEquals($script:Context.Restore.RestoredRefs[0], $restored[0]) | Should -BeTrue
        }

        It 'adds no Restore member to a context that has none' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $null = Invoke-Leftover
            $script:Context.PSObject.Properties['Restore'] | Should -BeNullOrEmpty
        }

        It 'works with a Restore member that is a dictionary, and leaves that dictionary as it was' {
            $null = New-GuardWorld -Item 'vm-pending-a'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $dictionary = @{ CleanupRefs = [System.Collections.Generic.List[object]]::new(); Timings = @{ a = 1 } }
            $script:Context | Add-Member -NotePropertyName 'Restore' -NotePropertyValue $dictionary
            $found = Invoke-Leftover
            $found[0].CleanupRef.kind | Should -BeExactly 'asr-test-failover'
            $dictionary.CleanupRefs.Count | Should -Be 0
            $dictionary.Keys.Count | Should -Be 2
        }

        It 'gives every owned leftover a ref of its own, built on a list of its own' {
            $null = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-b' -Group 'machine-b'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $found = Invoke-Leftover
            $found[0].CleanupRef | Should -Not -BeNullOrEmpty
            [object]::ReferenceEquals($found[0].CleanupRef, $found[1].CleanupRef) | Should -BeFalse
            @($found | ForEach-Object { $_.CleanupRef.createdByRunId }) | Should -Be @('lab-a', 'lab-b')
        }

        It 'gives a foreign leftover no ref and an owned one a ref that the real Add-RestoreCleanupRef would build' {
            $null = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-c'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $found = Invoke-Leftover
            $found[1].CleanupRef | Should -BeNullOrEmpty
            $copy = [pscustomobject]@{ RunId = 'lab-a'; Restore = [pscustomobject]@{ CleanupRefs = [System.Collections.Generic.List[object]]::new() } }
            $expected = Add-RestoreCleanupRef -Context $copy -Kind 'asr-test-failover' -ResourceId (Get-GuardItemId -Name 'vm-pending-a') -Proof @{ jobId = (Get-GuardToken)['{jobA}'] }
            ($found[0].CleanupRef | ConvertTo-Json -Compress) | Should -BeExactly ($expected | ConvertTo-Json -Compress)
        }
    }

    Context '-RunId' {
        BeforeEach {
            $null = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-b', 'vm-pending-c' -Group 'machine-a', 'machine-b', 'machine-c-untagged'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
        }

        It 'returns only the leftovers that are owned by that run: <RunId>' -ForEach @(
            @{ RunId = 'lab-a'; Expect = @('vm-pending-a') }
            @{ RunId = 'lab-b'; Expect = @('vm-pending-b') }
        ) {
            $found = Invoke-Leftover -RunId $RunId
            @($found | ForEach-Object { $_.ItemId.Substring($_.ItemId.LastIndexOf('/') + 1) }) | Should -Be $Expect
            $found | ForEach-Object { $_.RunId | Should -BeExactly $RunId }
        }

        It 'returns nothing for a run that owns nothing, and never a foreign leftover' {
            (Invoke-Leftover -RunId 'lab-c').Count | Should -Be 0
            (Invoke-Leftover -RunId 'lab-zzz').Count | Should -Be 0
            (Invoke-Leftover).Count | Should -Be 3
        }

        It 'compares the run id ordinally: a run that differs by one character owns nothing of the first' {
            (Invoke-Leftover -RunId 'lab-aa').Count | Should -Be 0
            (Invoke-Leftover -RunId 'lab-').Count | Should -Be 0
            (Invoke-Leftover -RunId 'ab-a').Count | Should -Be 0
        }

        It 'raises an ArgumentException before any call for a value that is not a run id: <Label>' -ForEach @(
            @{ Label = 'an empty text'; RunId = '' }
            @{ Label = 'capitals'; RunId = 'Lab-A' }
            @{ Label = 'a space'; RunId = 'lab a' }
            @{ Label = 'a trailing space'; RunId = 'lab-a ' }
            @{ Label = 'a trailing line feed'; RunId = "lab-a`n" }
            @{ Label = 'a zero-width space'; RunId = ('lab-a' + [char]0x200B) }
            @{ Label = '41 characters'; RunId = ('a' * 41) }
            @{ Label = 'a hyphen first'; RunId = '-lab' }
            @{ Label = 'a slash'; RunId = 'lab/a' }
            @{ Label = 'a quote'; RunId = "lab'a" }
            @{ Label = 'a digit that is not ASCII'; RunId = ('lab-' + [char]0x0663) }
        ) {
            $world = New-GuardWorld -Item 'vm-pending-a'
            $failure = Get-Failure { Get-AsrTestFailoverLeftover -Context $script:Context -VaultId $script:Vault -RunId $RunId }
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
            $failure.Exception.ParamName | Should -BeExactly 'RunId'
            $world.Calls.Count | Should -Be 0
        }

        It 'accepts a run id of the case form and of the orchestrated form, and of 40 characters' -ForEach @(
            @{ RunId = 'lab-a' }, @{ RunId = 'dr-20261110-0a1b2c3d' }, @{ RunId = ('a' * 40) }, @{ RunId = '0' }
        ) {
            { Invoke-Leftover -RunId $RunId } | Should -Not -Throw
        }
    }

    Context 'the result' {
        It 'has exactly the members ItemId, Attribution, Basis, RunId, JobName, ExpiresUtc, ResourceIds and CleanupRef, in that order, for an owned and for a foreign leftover' {
            $null = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-c' -Group 'machine-a'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $found = Invoke-Leftover
            $found.Count | Should -Be 2
            foreach ($entry in $found) { @($entry.PSObject.Properties.Name) | Should -Be @('ItemId', 'Attribution', 'Basis', 'RunId', 'JobName', 'ExpiresUtc', 'ResourceIds', 'CleanupRef') }
        }

        It 'gives a foreign leftover no basis, no run, no expiry, no resource and no ref, and the pending job' {
            $null = New-GuardWorld -Item 'vm-pending-c' -Group 'machine-c-untagged', 'nic-named-like-machine-c'
            $found = Invoke-Leftover
            $found[0].Attribution | Should -BeExactly 'foreign'
            $found[0].Basis | Should -BeNullOrEmpty
            $found[0].RunId | Should -BeNullOrEmpty
            $found[0].ExpiresUtc | Should -BeNullOrEmpty
            $found[0].ResourceIds -is [string[]] | Should -BeTrue
            $found[0].ResourceIds.Count | Should -Be 0
            $found[0].CleanupRef | Should -BeNullOrEmpty
            $found[0].JobName | Should -BeExactly (Get-GuardToken)['{jobC}']
            $found[0].ItemId | Should -BeExactly (Get-GuardItemId -Name 'vm-pending-c')
        }

        It 'keeps ResourceIds a list for none, one and two ids' -ForEach @(
            @{ Cases = @(); Count = 0 }
            @{ Cases = @('machine-b'); Count = 1 }
            @{ Cases = @('machine-b', 'storage-b'); Count = 2 }
        ) {
            $null = New-GuardWorld -Item 'vm-pending-b' -Group $Cases
            Write-GuardLease -Case 'b-named' -ArtifactsDir $script:Dir
            $found = Invoke-Leftover
            $found[0].ResourceIds -is [string[]] | Should -BeTrue
            $found[0].ResourceIds.Count | Should -Be $Count
        }

        It 'gives the same answer twice: the guard keeps nothing between calls' {
            $null = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-b' -Group 'machine-a', 'machine-b'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $first = Invoke-Leftover
            $second = Invoke-Leftover
            ($first | ForEach-Object { $_.ItemId + $_.RunId + $_.Basis }) | Should -Be ($second | ForEach-Object { $_.ItemId + $_.RunId + $_.Basis })
        }
    }

    Context 'what it reads and writes' {
        It 'sends GET reads of the list and POST reads of Resource Graph and nothing else, and writes no file' {
            $world = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-b', 'vm-pending-other-group' -Group 'machine-a', 'machine-b' -OtherGroup 'machine-other'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $filesBefore = @(Get-ChildItem -LiteralPath $script:Dir -Recurse -File | ForEach-Object { $_.FullName + '|' + $_.Length + '|' + $_.LastWriteTimeUtc.Ticks })
            $null = Invoke-Leftover
            $filesAfter = @(Get-ChildItem -LiteralPath $script:Dir -Recurse -File | ForEach-Object { $_.FullName + '|' + $_.Length + '|' + $_.LastWriteTimeUtc.Ticks })
            $filesAfter | Should -Be $filesBefore
            foreach ($call in $world.Calls) {
                $line = $call.Method + ' ' + $call.Path
                $isList = [string]::Equals($call.Method, 'GET', [System.StringComparison]::Ordinal) -and $call.Path.EndsWith('/replicationProtectedItems', [System.StringComparison]::Ordinal)
                $isGraph = [string]::Equals($call.Method, 'POST', [System.StringComparison]::Ordinal) -and [string]::Equals($call.Path, '/providers/Microsoft.ResourceGraph/resources', [System.StringComparison]::Ordinal)
                ($isList -or $isGraph) | Should -BeTrue -Because $line
            }
        }

        It 'logs an ordinal and a short hash and never a name: nothing of an item, a machine, a group, a job, a run or a subscription reaches the verbose stream' {
            $null = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-b', 'vm-pending-c' -Group 'machine-a', 'machine-b'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
            $records = @(& { Get-AsrTestFailoverLeftover -Context $script:Context -VaultId $script:Vault -Verbose } 4>&1 | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] })
            $records.Count | Should -BeGreaterThan 0
            $text = ($records | ForEach-Object { $_.Message }) -join "`n"
            $text | Should -Match 'Leftover 1: item [0-9a-f]{8} is owned by lease'
            $text | Should -Match 'Leftover 3: item [0-9a-f]{8} is foreign'
            foreach ($secret in @('vm-pending', 'rg-dr', 'rsv-test', 'lab-', 'asr-fabric', 'asr-container', 'vm-app', '00000000-0000')) { $text | Should -Not -BeLike "*$secret*" }
        }
    }
}

Describe 'the tags and the ids that the guard reads.' {
    BeforeAll {
        $script:GuardModule = Get-Module -Name AsrCleanupGuard
        $script:ClientModule = Get-Module -Name AsrReplication
    }

    Context 'ConvertTo-GuardTagMap' {
        It 'writes a date of the kind Utc and whole seconds back as the text of the expiry that Get-ForgeRunTag writes' {
            $map = & $script:GuardModule { param($Tag) ConvertTo-GuardTagMap -Tag $Tag } ([pscustomobject]@{ when = [datetime]::new(2026, 11, 10, 16, 0, 0, [System.DateTimeKind]::Utc) })
            $map['when'] | Should -BeExactly '2026-11-10T16:00:00Z'
            $tag = Get-GuardRunTag -RunId 'lab-a' -TtlMinutes 480
            $parsed = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $tag)
            $parsed.'forge-expires-utc' | Should -BeOfType ([datetime])
            ((& $script:GuardModule { param($Tag) ConvertTo-GuardTagMap -Tag $Tag } $parsed))['forge-expires-utc'] | Should -BeExactly $tag['forge-expires-utc']
        }

        It 'does not write a date as the shape of an expiry when it has a fraction of a second or is not UTC: <Label>' -ForEach @(
            @{ Label = 'a fraction of a second'; Value = [datetime]::new(2026, 11, 10, 16, 0, 0, 500, [System.DateTimeKind]::Utc) }
            @{ Label = 'the kind Local'; Value = [datetime]::new(2026, 11, 10, 16, 0, 0, [System.DateTimeKind]::Local) }
            @{ Label = 'the kind Unspecified'; Value = [datetime]::new(2026, 11, 10, 16, 0, 0, [System.DateTimeKind]::Unspecified) }
        ) {
            $map = & $script:GuardModule { param($Tag) ConvertTo-GuardTagMap -Tag $Tag } ([pscustomobject]@{ when = $Value })
            $map['when'] | Should -Not -Match '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z'
        }

        It 'gives a value that is neither a text nor a date an empty text: <Label>' -ForEach @(
            @{ Label = 'a number'; Value = 5 }
            @{ Label = 'a boolean'; Value = $true }
            @{ Label = 'a fraction'; Value = 1.5 }
            @{ Label = 'a list'; Value = @('a', 'b') }
            @{ Label = 'an object'; Value = ([pscustomobject]@{ a = 1 }) }
            @{ Label = 'null'; Value = $null }
        ) {
            $map = & $script:GuardModule { param($Tag) ConvertTo-GuardTagMap -Tag $Tag } ([pscustomobject]@{ when = $Value })
            $map['when'] | Should -BeExactly ''
        }

        It 'gives an empty map for no tags: <Label>' -ForEach @(
            @{ Label = 'null'; Tag = $null }
            @{ Label = 'a text'; Tag = 'owner=x' }
            @{ Label = 'an object with no member'; Tag = ([pscustomobject]@{}) }
            @{ Label = 'an empty dictionary'; Tag = @{} }
        ) {
            $map = & $script:GuardModule { param($Tag) ConvertTo-GuardTagMap -Tag $Tag } $Tag
            $map.Count | Should -Be 0
        }

        It 'reads a dictionary and an object alike, and keeps two names that differ only by letter case as two' {
            $dictionary = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::Ordinal)
            $dictionary['Owner'] = 'a'
            $dictionary['owner'] = 'b'
            $map = & $script:GuardModule { param($Tag) ConvertTo-GuardTagMap -Tag $Tag } $dictionary
            $map.Count | Should -Be 2
            $map['Owner'] | Should -BeExactly 'a'
            $map['owner'] | Should -BeExactly 'b'
            $fromObject = & $script:GuardModule { param($Tag) ConvertTo-GuardTagMap -Tag $Tag } ([pscustomobject]@{ Owner = 'a' })
            $fromObject['Owner'] | Should -BeExactly 'a'
        }
    }

    Context 'Get-GuardTagRun' {
        It 'proves the run of a set that Get-ForgeRunTag wrote, with the end of its hold' {
            $tag = Get-GuardRunTag -RunId 'lab-a' -TtlMinutes 480
            $map = & $script:GuardModule { param($Tag) ConvertTo-GuardTagMap -Tag $Tag } $tag
            $run = & $script:GuardModule { param($Tag) Get-GuardTagRun -Tag $Tag } $map
            $run.RunId | Should -BeExactly 'lab-a'
            $run.ExpiresUtc | Should -Be ([datetime]::new(2026, 11, 10, 16, 0, 0, [System.DateTimeKind]::Utc))
        }

        It 'proves no run for a set that holds two names that differ only by letter case, and none for an empty set' {
            $dictionary = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
            foreach ($pair in (Get-GuardRunTag -RunId 'lab-a' -TtlMinutes 480).GetEnumerator()) { $dictionary[$pair.Key] = $pair.Value }
            $dictionary['DRILLID'] = 'lab-a'
            (& $script:GuardModule { param($Tag) Get-GuardTagRun -Tag $Tag } $dictionary) | Should -BeNullOrEmpty
            $empty = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
            (& $script:GuardModule { param($Tag) Get-GuardTagRun -Tag $Tag } $empty) | Should -BeNullOrEmpty
        }

        It 'proves the run that the set names, even when that run id has the shape of the hold or of any other value: it is the whole set that is proved' {
            $tag = Get-GuardRunTag -RunId 'lab-a' -TtlMinutes 480
            $tag['drillId'] = '480'
            $tag['forge-drill-id'] = '480'
            $map = & $script:GuardModule { param($Tag) ConvertTo-GuardTagMap -Tag $Tag } $tag
            (& $script:GuardModule { param($Tag) Get-GuardTagRun -Tag $Tag } $map).RunId | Should -BeExactly '480'
            $tag['forge-drill-id'] = 'lab-a'
            $map = & $script:GuardModule { param($Tag) ConvertTo-GuardTagMap -Tag $Tag } $tag
            (& $script:GuardModule { param($Tag) Get-GuardTagRun -Tag $Tag } $map) | Should -BeNullOrEmpty
        }

        It 'gives no end of the hold for no value of the shape of an expiry, one for one, none again for two different ones' {
            $tag = Get-GuardRunTag -RunId 'lab-a' -TtlMinutes 480
            $map = & $script:GuardModule { param($Tag) ConvertTo-GuardTagMap -Tag $Tag } $tag
            $map['Other'] = '2026-12-01T00:00:00Z'
            (& $script:GuardModule { param($Tag) Get-GuardTagRun -Tag $Tag } $map).ExpiresUtc | Should -BeNullOrEmpty
            $map.Remove('Other')
            $map['Other'] = $map['forge-expires-utc']
            (& $script:GuardModule { param($Tag) Get-GuardTagRun -Tag $Tag } $map).ExpiresUtc | Should -Be ([datetime]::new(2026, 11, 10, 16, 0, 0, [System.DateTimeKind]::Utc))
        }
    }

    Context 'the shapes of the ids' {
        It 'has a log token of eight lower-case hexadecimal characters, the same for a text in any letter case and another for another text' {
            $token = & $script:GuardModule { Get-GuardLogToken -Text 'Item-One' }
            $token | Should -Match '\A[0-9a-f]{8}\z'
            (& $script:GuardModule { Get-GuardLogToken -Text 'item-one' }) | Should -BeExactly $token
            (& $script:GuardModule { Get-GuardLogToken -Text 'item-two' }) | Should -Not -BeExactly $token
            (& $script:GuardModule { Get-GuardLogToken -Text '' }) | Should -Match '\A[0-9a-f]{8}\z'
        }

        It 'accepts and refuses the same run ids as Get-ForgeRunTag and as the client: <Label>' -ForEach @(
            @{ Label = 'one character'; Text = 'a' }
            @{ Label = 'a case id'; Text = 'lab-a' }
            @{ Label = 'an orchestrated id'; Text = 'dr-20261110-0a1b2c3d' }
            @{ Label = '40 characters'; Text = ('a' * 40) }
            @{ Label = '41 characters'; Text = ('a' * 41) }
            @{ Label = 'a digit first'; Text = '0' }
            @{ Label = 'capitals'; Text = 'A' }
            @{ Label = 'a space'; Text = 'a b' }
            @{ Label = 'a trailing line feed'; Text = "a`n" }
            @{ Label = 'a trailing carriage return'; Text = "a`r" }
            @{ Label = 'a hyphen first'; Text = '-a' }
            @{ Label = 'a hyphen last'; Text = 'a-' }
            @{ Label = 'an underscore'; Text = 'a_b' }
            @{ Label = 'a dot'; Text = 'a.b' }
            @{ Label = 'a zero-width space'; Text = ('ab' + [char]0x200B) }
            @{ Label = 'an Arabic-Indic digit'; Text = ('a' + [char]0x0663) }
            @{ Label = 'a full-width letter'; Text = [string][char]0xFF41 }
            @{ Label = 'the Kelvin sign'; Text = ('lab-' + [char]0x212A) }
            @{ Label = 'an empty text'; Text = '' }
        ) {
            $mine = & $script:GuardModule { param($Value) Test-GuardRunId -Value $Value } $Text
            $client = [regex]::IsMatch($Text, (& $script:ClientModule { $script:RunIdPattern }), [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
            $writer = $true
            try { $null = Get-ForgeRunTag -RunId $Text -TtlMinutes 1 } catch { $writer = $false }
            $mine | Should -Be $client -Because 'the client takes the same run ids'
            $mine | Should -Be $writer -Because 'Get-ForgeRunTag takes the same run ids'
        }

        It 'refuses a value that is not a text as a run id: <Label>' -ForEach @(
            @{ Label = 'null'; Value = $null }
            @{ Label = 'a number'; Value = 5 }
            @{ Label = 'a list of one run id'; Value = @('lab-a') }
            @{ Label = 'a character'; Value = [char]'a' }
        ) {
            (& $script:GuardModule { param($Value) Test-GuardRunId -Value $Value } $Value) | Should -BeFalse
        }
    }
}

Describe 'Invoke-AsrOrphanReconcile.' {
    BeforeAll {
        function Invoke-Reconcile {
            param([object]$Now = [datetime]::new(2026, 11, 10, 12, 0, 0, [System.DateTimeKind]::Utc), [switch]$Preview)
            $arguments = @{ Context = $script:Context; VaultId = $script:Vault }
            if ($null -ne $Now) { $arguments['Now'] = $Now }
            if ($Preview) { $arguments['WhatIf'] = $true }
            Invoke-AsrOrphanReconcile @arguments
        }
        function Get-ItemName {
            param([Parameter(Mandatory)][object[]]$Entry)
            @($Entry | ForEach-Object { $_.resourceId.Substring($_.resourceId.LastIndexOf('/') + 1) })
        }
        # The expiry of the tags of lab-b in resource-graph.json is 08:00 UTC plus 120 minutes; the lease of lab-a ends at 16:00 UTC.
        $script:ExpiryB = [datetime]::new(2026, 11, 10, 10, 0, 0, [System.DateTimeKind]::Utc)
    }

    BeforeEach {
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:Dir
        $script:Context = New-AsrTestContext -ArtifactsDir $script:Dir
        $script:Vault = Get-AsrTestId -Kind 'vault'
        $script:GroupId = Get-AsrTestId -Kind 'recovery-group'
        $script:World = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-b', 'vm-pending-c' -Group 'machine-a', 'nic-a', 'disk-a', 'machine-b', 'storage-b', 'machine-c-untagged', 'nic-named-like-machine-c'
        Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
        $script:Calls = Install-GuardExecutor
    }

    Context 'which leftovers are handed over' {
        It 'hands over the owned leftover whose hold has ended, holds back the one that is inside its hold and names the foreign one' {
            $result = Invoke-Reconcile
            $script:Calls.Count | Should -Be 1
            $script:Calls[0].Ref.Count | Should -Be 1
            $script:Calls[0].Ref[0].resourceId | Should -BeExactly (Get-GuardItemId -Name 'vm-pending-b')
            Get-ItemName -Entry $result.removed | Should -Be @('vm-pending-b')
            Get-ItemName -Entry $result.held | Should -Be @('vm-pending-a')
            Get-ItemName -Entry $result.foreign | Should -Be @('vm-pending-c')
            $result.held[0].reason | Should -BeExactly 'hold'
            $result.foreign[0].reason | Should -BeExactly 'foreign'
            $result.held[0].kind | Should -BeExactly 'asr-test-failover'
            $result.foreign[0].kind | Should -BeExactly 'asr-test-failover'
        }

        It 'treats the end of the hold as passed at the instant of the expiry and not before it: <Seconds> seconds from the expiry' -ForEach @(
            @{ Seconds = -3600; Handed = $false }
            @{ Seconds = -60; Handed = $false }
            @{ Seconds = -1; Handed = $false }
            @{ Seconds = 0; Handed = $true }
            @{ Seconds = 1; Handed = $true }
            @{ Seconds = 60; Handed = $true }
        ) {
            $result = Invoke-Reconcile -Now $script:ExpiryB.AddSeconds($Seconds)
            ($script:Calls.Count -eq 1) | Should -Be $Handed
            $(if ($Handed) { Get-ItemName -Entry $result.removed } else { Get-ItemName -Entry $result.held }) | Should -Contain 'vm-pending-b'
        }

        It 'holds an owned leftover whose end of the hold is not known: it is never handed over for want of a date' {
            $tag = Get-GuardRunTag -RunId 'lab-b' -TtlMinutes 120
            $tag['Created'] = '2026-11-01T00:00:00Z'
            $script:World.Graph.Group['rg-dr-test'] = @(@{ id = ($script:GroupId + '/providers/Microsoft.Compute/virtualMachines/vm-pending-b-test'); name = 'vm-pending-b-test'; type = 'microsoft.compute/virtualmachines'; tags = $tag })
            $result = Invoke-Reconcile -Now ([datetime]::new(2030, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc))
            Get-ItemName -Entry $result.held | Should -Be @('vm-pending-b')
        }

        It 'reads the clock of the client when no -Now is given, and prefers -Now when it is given' {
            Mock -CommandName Get-AsrNow -ModuleName AsrCleanupGuard -MockWith { [datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc) }
            $result = Invoke-Reconcile -Now $null
            $script:Calls.Count | Should -Be 0
            Get-ItemName -Entry $result.held | Should -Contain 'vm-pending-b'
            Mock -CommandName Get-AsrNow -ModuleName AsrCleanupGuard -MockWith { [datetime]::new(2026, 11, 10, 11, 0, 0, [System.DateTimeKind]::Utc) }
            $result = Invoke-Reconcile -Now $null
            $script:Calls.Count | Should -Be 1
            $result = Invoke-Reconcile -Now ([datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc))
            $script:Calls.Count | Should -Be 1
        }

        It 'reads a -Now of the kind Local as the instant that it is, and refuses one of the kind Unspecified before any call' {
            $local = $script:ExpiryB.ToLocalTime()
            $local.Kind | Should -Be ([System.DateTimeKind]::Local)
            $null = Invoke-Reconcile -Now $local
            $script:Calls.Count | Should -Be 1
            $script:World.Calls.Clear()
            $failure = Get-Failure { Invoke-Reconcile -Now ([datetime]::new(2026, 11, 10, 12, 0, 0, [System.DateTimeKind]::Unspecified)) }
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
            $failure.Exception.ParamName | Should -BeExactly 'Now'
            $script:World.Calls.Count | Should -Be 0
        }

        It 'never hands a foreign leftover to the executor, and makes no call at all when nothing is owned and expired' {
            $null = New-GuardWorld -Item 'vm-pending-c' -Group 'machine-c-untagged'
            $result = Invoke-Reconcile -Now ([datetime]::new(2040, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc))
            $script:Calls.Count | Should -Be 0
            Should -Invoke -CommandName Invoke-RestoreCleanup -ModuleName AsrCleanupGuard -Times 0 -Exactly
            Get-ItemName -Entry $result.foreign | Should -Be @('vm-pending-c')
            $result.removed.Count | Should -Be 0
            $result.held.Count | Should -Be 0
        }

        It 'makes no call and returns four empty lists plus two for a vault with nothing pending' {
            $null = New-GuardWorld -Item 'vm-idle'
            $result = Invoke-Reconcile
            $script:Calls.Count | Should -Be 0
            foreach ($name in @('removed', 'failed', 'skipped', 'wouldRemove', 'held', 'foreign')) { $result.$name.Count | Should -Be 0 }
        }

        It 'refuses a vault id that is not a vault id before any call' {
            { Invoke-AsrOrphanReconcile -Context $script:Context -VaultId '/subscriptions/x' -Now $script:ExpiryB } | Should -Throw -ExceptionType ([System.ArgumentException])
            $script:Calls.Count | Should -Be 0
        }
    }

    Context 'the call to the executor' {
        It 'makes one call for each run, in the ordinal order of the run ids, each with the refs of that run only and a context that carries that run id' {
            $y = New-GuardManyBody -Count 2 -RunId 'lab-y' -Prefix 'y'
            $x = New-GuardManyBody -Count 3 -RunId 'lab-x' -Prefix 'x'
            $null = New-GuardWorld -Body @($y.Body + $x.Body) -GroupRow @($y.Row + $x.Row)
            $result = Invoke-Reconcile
            $script:Calls.Count | Should -Be 2
            @($script:Calls | ForEach-Object { $_.Context.RunId }) | Should -Be @('lab-x', 'lab-y')
            @($script:Calls | ForEach-Object { $_.Ref.Count }) | Should -Be @(3, 2)
            foreach ($call in $script:Calls) { foreach ($ref in $call.Ref) { $ref.createdByRunId | Should -BeExactly $call.Context.RunId } }
            $result.removed.Count | Should -Be 5
        }

        It 'passes the refs in the order of the list of the vault' {
            $many = New-GuardManyBody -Count 4 -RunId 'lab-m'
            $null = New-GuardWorld -Body $many.Body -GroupRow $many.Row
            $null = Invoke-Reconcile
            @($script:Calls[0].Ref | ForEach-Object { $_.resourceId.Substring($_.resourceId.LastIndexOf('/') + 1) }) | Should -Be @('vm-many-1', 'vm-many-2', 'vm-many-3', 'vm-many-4')
        }

        It 'passes the explicit budget of the group, from Get-AsrCleanupBudgetSeconds, for <Count> refs' -ForEach @(
            @{ Count = 1 }, @{ Count = 2 }, @{ Count = 3 }, @{ Count = 6 }, @{ Count = 7 }, @{ Count = 8 }
        ) {
            $many = New-GuardManyBody -Count $Count -RunId 'lab-m'
            $null = New-GuardWorld -Body $many.Body -GroupRow $many.Row
            $null = Invoke-Reconcile
            $script:Calls.Count | Should -Be 1
            $script:Calls[0].Ref.Count | Should -Be $Count
            $wait = Get-AsrModuleConstant -Name 'AsrCleanupWaitSeconds'
            $margin = Get-AsrModuleConstant -Name 'AsrCleanupMarginSeconds'
            $expected = [math]::Min($Count * ($wait + $margin) + $margin, 3600)
            $script:Calls[0].Budget | Should -Be $expected
            $script:Calls[0].Budget | Should -Be (Get-AsrCleanupBudgetSeconds -RefCount $Count)
            $script:Calls[0].Budget | Should -BeLessOrEqual 3600
        }

        It 'gives each run the budget of its own number of refs: one ref and two refs' {
            $y = New-GuardManyBody -Count 2 -RunId 'lab-y' -Prefix 'y'
            $x = New-GuardManyBody -Count 1 -RunId 'lab-x' -Prefix 'x'
            $null = New-GuardWorld -Body @($y.Body + $x.Body) -GroupRow @($y.Row + $x.Row)
            $null = Invoke-Reconcile
            $script:Calls[0].Budget | Should -Be (Get-AsrCleanupBudgetSeconds -RefCount 1)
            $script:Calls[1].Budget | Should -Be (Get-AsrCleanupBudgetSeconds -RefCount 2)
            $script:Calls[0].Budget | Should -Not -Be $script:Calls[1].Budget
        }

        It 'binds the refs, the context and the budget and nothing else of the executor, and passes -WhatIf explicitly' {
            $null = Invoke-Reconcile
            $script:Calls[0].Bound | Should -Be @('BudgetSeconds', 'CleanupRefs', 'Context')
            $script:Calls[0].WhatIf | Should -BeFalse
            $script:Calls[0].WhatIf | Should -Not -BeNullOrEmpty -Because 'an absent -WhatIf and -WhatIf:$false are different calls to a mock'
        }

        It 'passes a context of its own for the run: not the object of the caller, with the run id of the refs and a list of refs of its own' {
            $sentinel = [pscustomobject]@{ kind = 'role-assignment'; resourceId = 'x'; createdByRunId = 'drill-test-1' }
            $list = [System.Collections.Generic.List[object]]::new()
            $list.Add($sentinel)
            $script:Context | Add-Member -NotePropertyName 'Restore' -NotePropertyValue ([pscustomobject]@{ CleanupRefs = $list; RestoredRefs = @() })
            $null = Invoke-Reconcile
            $passed = $script:Calls[0].Context
            [object]::ReferenceEquals($passed, $script:Context) | Should -BeFalse
            $passed.RunId | Should -BeExactly 'lab-b'
            $script:Context.RunId | Should -BeExactly 'drill-test-1'
            [object]::ReferenceEquals($passed.Restore.CleanupRefs, $list) | Should -BeFalse
            $list.Count | Should -Be 1
            $passed.SourceCellRg | Should -BeExactly $script:Context.SourceCellRg
            $passed.SubscriptionId | Should -BeExactly $script:Context.SubscriptionId
        }

        It 'passes the refs that Get-AsrTestFailoverLeftover built, in the one shape: kind, resourceId, createdByRunId, jobId' {
            $null = Invoke-Reconcile
            $ref = $script:Calls[0].Ref[0]
            @($ref.PSObject.Properties.Name) | Should -Be @('kind', 'resourceId', 'createdByRunId', 'jobId')
            $ref.kind | Should -BeExactly 'asr-test-failover'
            $ref.jobId | Should -BeExactly (Get-GuardToken)['{jobB}']
            $found = @(Get-AsrTestFailoverLeftover -Context $script:Context -VaultId $script:Vault -RunId 'lab-b')
            ($ref | ConvertTo-Json -Compress) | Should -BeExactly ($found[0].CleanupRef | ConvertTo-Json -Compress)
        }
    }

    Context '-WhatIf' {
        It 'passes -WhatIf to the executor, which then lists what it would remove and removes nothing' {
            $result = Invoke-Reconcile -Preview
            $script:Calls.Count | Should -Be 1
            $script:Calls[0].WhatIf | Should -BeTrue
            $result.removed.Count | Should -Be 0
            Get-ItemName -Entry $result.wouldRemove | Should -Be @('vm-pending-b')
        }

        It 'does not pass -WhatIf when it is not asked for, and the executor then removes' {
            $result = Invoke-Reconcile
            $script:Calls[0].WhatIf | Should -BeFalse
            Get-ItemName -Entry $result.removed | Should -Be @('vm-pending-b')
            $result.wouldRemove.Count | Should -Be 0
        }

        It 'follows -WhatIf:$false and -WhatIf:$true given explicitly' {
            $null = Invoke-AsrOrphanReconcile -Context $script:Context -VaultId $script:Vault -Now $script:ExpiryB -WhatIf:$false
            $script:Calls[0].WhatIf | Should -BeFalse
            $null = Invoke-AsrOrphanReconcile -Context $script:Context -VaultId $script:Vault -Now $script:ExpiryB -WhatIf:$true
            $script:Calls[1].WhatIf | Should -BeTrue
        }

        It 'follows a WhatIf preference that is global, because that one reaches a function of a module' {
            $saved = $global:WhatIfPreference
            try {
                $global:WhatIfPreference = $true
                $null = Invoke-AsrOrphanReconcile -Context $script:Context -VaultId $script:Vault -Now $script:ExpiryB
            }
            finally { $global:WhatIfPreference = $saved }
            $script:Calls[0].WhatIf | Should -BeTrue
        }

        It 'writes nothing under -WhatIf: no file in the artifacts folder, and no call to the service but the reads' {
            $before = @(Get-ChildItem -LiteralPath $script:Dir -Recurse -File | ForEach-Object { $_.FullName + '|' + $_.Length })
            $null = Invoke-Reconcile -Preview
            @(Get-ChildItem -LiteralPath $script:Dir -Recurse -File | ForEach-Object { $_.FullName + '|' + $_.Length }) | Should -Be $before
            foreach ($call in $script:World.Calls) { ($call.Method -ceq 'GET' -or ($call.Method -ceq 'POST' -and $call.Path -ceq '/providers/Microsoft.ResourceGraph/resources')) | Should -BeTrue }
        }
    }

    Context 'what the executor answers' {
        It 'keeps the answers of every call, and lets a failed ref stop nothing: a failure in the first ref of a call does not keep the second from being handed over' {
            $many = New-GuardManyBody -Count 2 -RunId 'lab-m'
            $null = New-GuardWorld -Body $many.Body -GroupRow $many.Row
            $script:Calls = Install-GuardExecutor -Behavior {
                param($call)
                [pscustomobject]@{
                    removed     = @([pscustomobject]@{ kind = $call.Ref[1].kind; resourceId = $call.Ref[1].resourceId; reason = 'removed' })
                    failed      = @([pscustomobject]@{ kind = $call.Ref[0].kind; resourceId = $call.Ref[0].resourceId; reason = 'handler-error' })
                    skipped     = @()
                    wouldRemove = @()
                }
            }
            $result = Invoke-Reconcile
            Get-ItemName -Entry $result.failed | Should -Be @('vm-many-1')
            Get-ItemName -Entry $result.removed | Should -Be @('vm-many-2')
            $result.failed[0].reason | Should -BeExactly 'handler-error'
        }

        It 'goes on with the next run when every ref of a call failed' {
            $y = New-GuardManyBody -Count 2 -RunId 'lab-y' -Prefix 'y'
            $x = New-GuardManyBody -Count 1 -RunId 'lab-x' -Prefix 'x'
            $null = New-GuardWorld -Body @($y.Body + $x.Body) -GroupRow @($y.Row + $x.Row)
            $script:Calls = Install-GuardExecutor -Behavior {
                param($call)
                if ($call.Context.RunId -ceq 'lab-x') { return [pscustomobject]@{ removed = @(); failed = @($call.Ref | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'cleanup-timeout' } }); skipped = @(); wouldRemove = @() } }
                [pscustomobject]@{ removed = @($call.Ref | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'removed' } }); failed = @(); skipped = @(); wouldRemove = @() }
            }
            $result = Invoke-Reconcile
            $script:Calls.Count | Should -Be 2
            $result.failed.Count | Should -Be 1
            $result.removed.Count | Should -Be 2
        }

        It 'merges the four lists of every call in the order of the calls, as arrays that stay arrays for none, one and two entries' {
            $y = New-GuardManyBody -Count 2 -RunId 'lab-y' -Prefix 'y'
            $x = New-GuardManyBody -Count 1 -RunId 'lab-x' -Prefix 'x'
            $null = New-GuardWorld -Body @($y.Body + $x.Body) -GroupRow @($y.Row + $x.Row)
            $result = Invoke-Reconcile
            Get-ItemName -Entry $result.removed | Should -Be @('vm-x-1', 'vm-y-1', 'vm-y-2')
            foreach ($name in @('removed', 'failed', 'skipped', 'wouldRemove', 'held', 'foreign')) { $result.PSObject.Properties[$name].Value -is [array] | Should -BeTrue -Because "$name is a list" }
        }

        It 'has exactly the members removed, failed, skipped, wouldRemove, held and foreign, in that order, and entries of kind, resourceId and reason' {
            $result = Invoke-Reconcile
            @($result.PSObject.Properties.Name) | Should -Be @('removed', 'failed', 'skipped', 'wouldRemove', 'held', 'foreign')
            foreach ($entry in @($result.removed) + @($result.held) + @($result.foreign)) { @($entry.PSObject.Properties.Name) | Should -Be @('kind', 'resourceId', 'reason') }
        }

        It 'reads an answer that lacks a list, or is nothing, as empty lists and not as an error: <Label>' -ForEach @(
            @{ Label = 'only removed'; Answer = { [pscustomobject]@{ removed = @([pscustomobject]@{ kind = 'k'; resourceId = 'r'; reason = 'x' }) } } }
            @{ Label = 'nothing'; Answer = { $null } }
            @{ Label = 'an empty object'; Answer = { [pscustomobject]@{} } }
            @{ Label = 'lists that are null'; Answer = { [pscustomobject]@{ removed = $null; failed = $null; skipped = $null; wouldRemove = $null } } }
            @{ Label = 'a dictionary'; Answer = { @{ removed = @(); failed = @() } } }
        ) {
            $script:Calls = Install-GuardExecutor -Behavior $Answer
            $result = Invoke-Reconcile
            @($result.PSObject.Properties.Name) | Should -Be @('removed', 'failed', 'skipped', 'wouldRemove', 'held', 'foreign')
        }

        It 'lets an exception of the executor through, as it is raised before any ref is looked at' {
            $script:Calls = Install-GuardExecutor -Behavior { throw [System.ArgumentException]::new('The context has no SourceCellRg.', 'Context') }
            { Invoke-Reconcile } | Should -Throw -ExceptionType ([System.ArgumentException])
        }
    }

    Context 'a leftover that was not cleaned is found again' {
        It 'hands the ref over again at the next run when the executor says failed, because the item is still pending and still owned' {
            $script:Calls = Install-GuardExecutor -Behavior {
                param($call)
                [pscustomobject]@{ removed = @(); failed = @($call.Ref | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'handler-error' } }); skipped = @(); wouldRemove = @() }
            }
            $first = Invoke-Reconcile
            $second = Invoke-Reconcile
            $script:Calls.Count | Should -Be 2
            $first.failed.Count | Should -Be 1
            $second.failed.Count | Should -Be 1
            ($script:Calls[0].Ref[0] | ConvertTo-Json -Compress) | Should -BeExactly ($script:Calls[1].Ref[0] | ConvertTo-Json -Compress)
            $found = @(Get-AsrTestFailoverLeftover -Context $script:Context -VaultId $script:Vault -RunId 'lab-b')
            $found.Count | Should -Be 1
            $found[0].Attribution | Should -BeExactly 'owned'
        }

        It 'is a no-op when the first run cleaned everything: nothing is pending, so nothing is handed over and every list is empty' {
            $items = $script:World.State.Pages[0].Items
            $script:Calls = Install-GuardExecutor -Behavior {
                param($call)
                foreach ($ref in $call.Ref) { foreach ($item in $items) { if ($item.id -ceq $ref.resourceId) { $item.properties.allowedOperations = @('TestFailover') } } }
                [pscustomobject]@{ removed = @($call.Ref | ForEach-Object { [pscustomobject]@{ kind = $_.kind; resourceId = $_.resourceId; reason = 'removed' } }); failed = @(); skipped = @(); wouldRemove = @() }
            }.GetNewClosure()
            $first = Invoke-Reconcile
            $first.removed.Count | Should -Be 1
            $second = Invoke-Reconcile
            $script:Calls.Count | Should -Be 1
            foreach ($name in @('removed', 'failed', 'skipped', 'wouldRemove')) { $second.$name.Count | Should -Be 0 }
            Get-ItemName -Entry $second.held | Should -Be @('vm-pending-a')
            Get-ItemName -Entry $second.foreign | Should -Be @('vm-pending-c')
        }
    }

    Context 'what it never does' {
        It 'calls neither cleanup starter of the client, and sends nothing to the service but the reads' {
            Mock -CommandName Start-AsrTestFailoverCleanup -ModuleName AsrCleanupGuard -MockWith { throw 'the guard must not start a cleanup' }
            Mock -CommandName Start-AsrTestMigrateCleanup -ModuleName AsrCleanupGuard -MockWith { throw 'the guard must not start a cleanup' }
            Mock -CommandName Start-AsrTestFailoverCleanup -ModuleName AsrReplication -MockWith { throw 'the guard must not start a cleanup' }
            Mock -CommandName Start-AsrTestMigrateCleanup -ModuleName AsrReplication -MockWith { throw 'the guard must not start a cleanup' }
            $null = Invoke-Reconcile
            foreach ($module in @('AsrCleanupGuard', 'AsrReplication')) {
                Should -Invoke -CommandName Start-AsrTestFailoverCleanup -ModuleName $module -Times 0 -Exactly
                Should -Invoke -CommandName Start-AsrTestMigrateCleanup -ModuleName $module -Times 0 -Exactly
            }
            foreach ($call in $script:World.Calls) { ($call.Method -ceq 'GET' -or ($call.Method -ceq 'POST' -and $call.Path -ceq '/providers/Microsoft.ResourceGraph/resources')) | Should -BeTrue -Because "$($call.Method) $($call.Path)" }
        }

        It 'logs an ordinal and a short hash and never a name' {
            $records = @(& { Invoke-AsrOrphanReconcile -Context $script:Context -VaultId $script:Vault -Now $script:ExpiryB -Verbose } 4>&1 | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] })
            $records.Count | Should -BeGreaterThan 0
            $text = ($records | ForEach-Object { $_.Message }) -join "`n"
            $text | Should -Match 'Run 1 \([0-9a-f]{8}\)'
            foreach ($secret in @('vm-pending', 'rg-dr', 'rsv-test', 'lab-', 'asr-fabric', 'asr-container', '00000000-0000', 'drill-test')) { $text | Should -Not -BeLike "*$secret*" }
        }
    }
}

Describe 'Assert-AsrNoLeftover.' {
    BeforeAll {
        $script:GuardModule = Get-Module -Name AsrCleanupGuard
        function Invoke-Assert {
            param([string]$RunId = 'lab-a')
            Assert-AsrNoLeftover -Context $script:Context -VaultId $script:Vault -RunId $RunId
        }
        function Get-LeakedRow {
            # A resource of the recovery group with the given tags: what a resource of a run that was not removed looks like to the Resource Graph.
            param([AllowNull()][hashtable]$Tag, [string]$Name = 'leaked-vm')
            @{ id = ($script:GroupId + '/providers/Microsoft.Compute/virtualMachines/' + $Name); name = $Name; type = 'microsoft.compute/virtualmachines'; tags = $Tag }
        }
        function Get-PostCount {
            param([Parameter(Mandatory)][object]$World)
            @($World.Calls | Where-Object { $_.Method -ceq 'POST' }).Count
        }
    }

    BeforeEach {
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:Dir
        $script:Context = New-AsrTestContext -ArtifactsDir $script:Dir
        $script:Vault = Get-AsrTestId -Kind 'vault'
        $script:GroupId = Get-AsrTestId -Kind 'recovery-group'
        $script:World = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-b', 'vm-pending-c' -Group 'machine-a', 'nic-a', 'disk-a', 'machine-b', 'storage-b', 'machine-c-untagged', 'nic-named-like-machine-c'
        Write-GuardLease -Case 'a-named' -ArtifactsDir $script:Dir
    }

    Context 'a run with nothing left' {
        It 'returns nothing and raises nothing for a run that has no lease, no leftover and no resource' {
            { Invoke-Assert -RunId 'lab-z' } | Should -Not -Throw
            $result = Invoke-Assert -RunId 'lab-z'
            $null -eq $result | Should -BeTrue
        }

        It 'is satisfied when the item of the lease is no longer in the vault, and sends no query at all: only the leftover check runs' {
            $world = New-GuardWorld -Item 'vm-idle'
            { Invoke-Assert -RunId 'lab-a' } | Should -Not -Throw
            Get-PostCount -World $world | Should -Be 0
            $world.Calls.Count | Should -Be 1
        }

        It 'is satisfied when the recovery group of the leased item holds no resource that carries the run id, after one query' {
            $world = New-GuardWorld -Item 'vm-idle' -Group 'unrelated-vm', 'no-tags', 'machine-c-untagged'
            Write-GuardLease -Case 'idle-b' -ArtifactsDir $script:Dir
            { Invoke-Assert -RunId 'lab-b' } | Should -Not -Throw
            Get-PostCount -World $world | Should -Be 1
        }

        It 'is satisfied after the cleanup: the item no longer waits and the resources of the run are gone' {
            Write-GuardLease -Case 'b-named' -ArtifactsDir $script:Dir
            $before = Get-Failure { Invoke-Assert -RunId 'lab-b' }
            $before.FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound'
            foreach ($item in $script:World.State.Pages[0].Items) { if ($item.name -ceq 'vm-pending-b') { $item.properties.allowedOperations = @('TestFailover') } }
            $script:World.Graph.Group['rg-dr-test'] = @($script:World.Graph.Group['rg-dr-test'] | Where-Object { $_.name -cnotin @('vm-pending-b-test', 'stdrcachelabb') })
            { Invoke-Assert -RunId 'lab-b' } | Should -Not -Throw
        }
    }

    Context 'the leftovers and the resources of the run' {
        It 'raises Asr.LeftoverFound for an owned leftover and for each resource of the run that remains in its group, as ordinals: <RunId>' -ForEach @(
            @{ RunId = 'lab-a'; Expect = @('leftover-1', 'resource-1', 'resource-2', 'resource-3') }
            @{ RunId = 'lab-b'; Expect = @('leftover-1', 'resource-1', 'resource-2') }
        ) {
            $failure = Get-Failure { Invoke-Assert -RunId $RunId }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound'
            @($failure.Exception.Items) | Should -Be $Expect
        }

        It 'raises for an owned leftover whose resources are all gone, with the ordinal of the leftover alone' {
            $null = New-GuardWorld -Item 'vm-pending-b'
            Write-GuardLease -Case 'b-named' -ArtifactsDir $script:Dir
            $failure = Get-Failure { Invoke-Assert -RunId 'lab-b' }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound'
            @($failure.Exception.Items) | Should -Be @('leftover-1')
        }

        It 'raises for the resources of a run whose item completed and was cleaned, with no ordinal of a leftover: the lease leads to the group' {
            $null = New-GuardWorld -Item 'vm-idle' -Group 'machine-b', 'storage-b', 'unrelated-vm'
            Write-GuardLease -Case 'idle-b' -ArtifactsDir $script:Dir
            $failure = Get-Failure { Invoke-Assert -RunId 'lab-b' }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound'
            @($failure.Exception.Items) | Should -Be @('resource-1', 'resource-2')
        }

        It 'gives ordinals and never a name: every item is leftover-n or resource-n and nothing of the error names an id' {
            $failure = Get-Failure { Invoke-Assert -RunId 'lab-a' }
            @($failure.Exception.Items).Count | Should -BeGreaterThan 0
            foreach ($entry in @($failure.Exception.Items)) { $entry | Should -MatchExactly '\A(?:leftover|resource)-[1-9][0-9]*\z' }
            $text = $failure.Exception.Message + ' ' + $failure.FullyQualifiedErrorId + ' ' + $failure.ToString()
            foreach ($secret in @('vm-pending', 'rg-dr', 'rsv-test', 'lab-', 'stdrcache', '00000000-0000', 'drill-test')) { $text | Should -Not -BeLike "*$secret*" }
        }

        It 'counts only what carries the run id: the resources of another run in the same group, and the network interface of a machine of another name, are not the run''s' {
            $failure = Get-Failure { Invoke-Assert -RunId 'lab-a' }
            @($failure.Exception.Items).Count | Should -Be 4
            @($failure.Exception.Items | Where-Object { $_.StartsWith('resource-', [System.StringComparison]::Ordinal) }).Count | Should -Be 3
        }

        It 'counts the leftovers of the run in the order of the list of the vault, and a resource once when two leftovers of the run share a group, after one query' {
            Write-GuardLease -Case 'c-named' -ArtifactsDir $script:Dir -RunId 'lab-a'
            $failure = Get-Failure { Invoke-Assert -RunId 'lab-a' }
            @($failure.Exception.Items) | Should -Be @('leftover-1', 'leftover-2', 'resource-1', 'resource-2', 'resource-3')
            Get-PostCount -World $script:World | Should -Be 1
        }

        It 'reads both groups when the leftovers of the run are in two recovery groups, one query for each' {
            $world = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-other-group' -Group 'machine-a', 'nic-a', 'disk-a' -OtherGroup 'machine-other'
            Write-GuardLease -Case 'other-group-named' -ArtifactsDir $script:Dir
            $failure = Get-Failure { Invoke-Assert -RunId 'lab-a' }
            @($failure.Exception.Items) | Should -Be @('leftover-1', 'leftover-2', 'resource-1', 'resource-2', 'resource-3', 'resource-4')
            Get-PostCount -World $world | Should -Be 2
        }

        It 'leads from the lease of the run to the group of an item that waits for nothing any more' {
            $world = New-GuardWorld -Item 'vm-idle', 'vm-pending-other-group' -OtherGroup 'machine-other'
            foreach ($item in $world.State.Pages[0].Items) { if ($item.name -ceq 'vm-pending-other-group') { $item.properties.allowedOperations = @('TestFailover') } }
            Write-GuardLease -Case 'other-group-named' -ArtifactsDir $script:Dir
            $failure = Get-Failure { Invoke-Assert -RunId 'lab-a' }
            @($failure.Exception.Items) | Should -Be @('resource-1')
            Get-PostCount -World $world | Should -Be 1
        }

        It 'reads no group that only another run leases: a resource of the run in a group that nothing of the run leads to is not looked for (the limit of the group rule)' {
            $world = New-GuardWorld -Item 'vm-idle', 'vm-pending-other-group' -OtherGroup 'machine-other'
            foreach ($item in $world.State.Pages[0].Items) { if ($item.name -ceq 'vm-pending-other-group') { $item.properties.allowedOperations = @('TestFailover') } }
            Write-GuardLease -Case 'other-group-named' -ArtifactsDir $script:Dir -RunId 'lab-q'
            { Invoke-Assert -RunId 'lab-a' } | Should -Not -Throw
            Get-PostCount -World $world | Should -Be 0
        }
    }

    Context 'a foreign leftover' {
        It 'is information only: a run that owns nothing is satisfied while the test failover of another operator waits in the vault' {
            $null = New-GuardWorld -Item 'vm-pending-c' -Group 'machine-c-untagged'
            { Invoke-Assert -RunId 'lab-c' } | Should -Not -Throw
        }

        It 'adds no ordinal to the error of a run that has its own leftover' {
            $failure = Get-Failure { Invoke-Assert -RunId 'lab-a' }
            @($failure.Exception.Items | Where-Object { $_.StartsWith('leftover-', [System.StringComparison]::Ordinal) }).Count | Should -Be 1
        }

        It 'does not count a resource of the run that lies in the group of a foreign leftover only: the groups are those of the leased and of the attributed items (the limit of the group rule)' {
            $null = New-GuardWorld -Item 'vm-pending-c' -Group 'machine-c-untagged', 'nic-named-like-machine-c'
            { Invoke-Assert -RunId 'lab-c' } | Should -Not -Throw
        }

        It 'says in a verbose line how many foreign leftovers it did not count, with a short hash for the run and no name' {
            $records = @(& { Assert-AsrNoLeftover -Context $script:Context -VaultId $script:Vault -RunId 'lab-z' -Verbose } 4>&1 | Where-Object { $_ -is [System.Management.Automation.VerboseRecord] })
            $text = ($records | ForEach-Object { $_.Message }) -join "`n"
            $text | Should -Match 'Run \([0-9a-f]{8}\)'
            $text | Should -Match '1 foreign leftover'
            foreach ($secret in @('vm-pending', 'rg-dr', 'rsv-test', 'lab-', 'asr-fabric', 'asr-container', '00000000-0000', 'drill-test')) { $text | Should -Not -BeLike "*$secret*" }
        }
    }

    Context 'which resources of the group count as the run''s' {
        BeforeEach {
            Write-GuardLease -Case 'idle-b' -ArtifactsDir $script:Dir -RunId 'lab-z'
        }

        It 'counts a resource that carries the run id in an id tag, also when the set of the run is not whole: <Label>' -ForEach @(
            @{ Label = 'the forge-drill-id tag alone'; Tag = @{ 'forge-drill-id' = 'lab-z' } }
            @{ Label = 'the drillId tag alone'; Tag = @{ drillId = 'lab-z' } }
            @{ Label = 'a tag name in capitals'; Tag = @{ 'FORGE-DRILL-ID' = 'lab-z' } }
            @{ Label = 'the id tag among other tags'; Tag = @{ Owner = 'someone'; drillid = 'lab-z'; Environment = 'dr' } }
        ) {
            $null = New-GuardWorld -Item 'vm-idle' -GroupRow @(Get-LeakedRow -Tag $Tag)
            $failure = Get-Failure { Invoke-Assert -RunId 'lab-z' }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound'
            @($failure.Exception.Items) | Should -Be @('resource-1')
        }

        It 'counts a resource that carries the whole set of the run, as the cleanup would prove it' {
            $null = New-GuardWorld -Item 'vm-idle' -GroupRow @(Get-LeakedRow -Tag (Get-GuardRunTag -RunId 'lab-z' -TtlMinutes 60))
            $failure = Get-Failure { Invoke-Assert -RunId 'lab-z' }
            @($failure.Exception.Items) | Should -Be @('resource-1')
        }

        It 'does not count a resource that only seems to name the run: <Label>' -ForEach @(
            @{ Label = 'the run id as the value of another tag'; Tag = @{ Owner = 'lab-z' } }
            @{ Label = 'an id tag with the run id in capitals'; Tag = @{ 'forge-drill-id' = 'LAB-Z' } }
            @{ Label = 'an id tag with a trailing space'; Tag = @{ 'forge-drill-id' = 'lab-z ' } }
            @{ Label = 'an id tag of a run whose id starts the same'; Tag = @{ 'forge-drill-id' = 'lab-zz' } }
            @{ Label = 'an id tag of another run'; Tag = @{ drillId = 'lab-a' } }
            @{ Label = 'an id tag with no value'; Tag = @{ 'forge-drill-id' = $null } }
            @{ Label = 'an id tag whose value is not a text'; Tag = @{ 'forge-drill-id' = 7 } }
            @{ Label = 'no tags at all'; Tag = $null }
        ) {
            $null = New-GuardWorld -Item 'vm-idle' -GroupRow @(Get-LeakedRow -Tag $Tag)
            { Invoke-Assert -RunId 'lab-z' } | Should -Not -Throw
        }

        It 'does not take the hold tags of a run for its id tags when the run id is a number: <RunId>' -ForEach @(
            @{ RunId = '1' }, @{ RunId = '2' }, @{ RunId = '20160' }
        ) {
            Write-GuardLease -Case 'idle-b' -ArtifactsDir $script:Dir -RunId $RunId
            $hold = Get-ForgeRunTag -RunId 'lab-z' -TtlMinutes ([int]$RunId)
            $onlyHold = @{}
            foreach ($pair in $hold.GetEnumerator()) { if (-not [string]::Equals([string]$pair.Value, 'lab-z', [System.StringComparison]::Ordinal)) { $onlyHold[$pair.Key] = $pair.Value } }
            $onlyHold.Count | Should -BeGreaterThan 0
            $null = New-GuardWorld -Item 'vm-idle' -GroupRow @(Get-LeakedRow -Tag $onlyHold)
            { Invoke-Assert -RunId $RunId } | Should -Not -Throw
            $null = New-GuardWorld -Item 'vm-idle' -GroupRow @(Get-LeakedRow -Tag (Get-ForgeRunTag -RunId $RunId -TtlMinutes 30))
            $failure = Get-Failure { Invoke-Assert -RunId $RunId }
            @($failure.Exception.Items) | Should -Be @('resource-1')
        }

        It 'asks the writer of the run tags for the names of the id tags, so that no tag name is typed in the module: <RunId>' -ForEach @(
            @{ RunId = 'lab-z' }, @{ RunId = '1' }, @{ RunId = '2' }, @{ RunId = '20160' }, @{ RunId = '0' }
        ) {
            # The function hands its list back whole (the comma), so the call is not wrapped in @(...).
            [string[]]$name = & $script:GuardModule { param($Run) Get-GuardRunIdTagName -RunId $Run } $RunId
            $name.Count | Should -BeGreaterThan 0
            $written = Get-ForgeRunTag -RunId $RunId -TtlMinutes 45
            foreach ($entry in $name) { [string]::Equals([string]$written[$entry], $RunId, [System.StringComparison]::Ordinal) | Should -BeTrue }
            [string[]]$reference = & $script:GuardModule { param($Run) Get-GuardRunIdTagName -RunId $Run } 'lab-z'
            @($name | Sort-Object) | Should -Be @($reference | Sort-Object)
        }
    }

    Context 'what it reads and refuses' {
        It 'raises an ArgumentException that names RunId before any call for a value that is not a run id: <Label>' -ForEach @(
            @{ Label = 'an empty text'; RunId = '' }
            @{ Label = 'capitals'; RunId = 'Lab-A' }
            @{ Label = 'a space'; RunId = 'lab a' }
            @{ Label = 'a trailing space'; RunId = 'lab-a ' }
            @{ Label = 'a trailing line feed'; RunId = "lab-a`n" }
            @{ Label = 'a zero-width space'; RunId = ('lab-a' + [char]0x200B) }
            @{ Label = '41 characters'; RunId = ('a' * 41) }
            @{ Label = 'a hyphen first'; RunId = '-lab' }
            @{ Label = 'a slash'; RunId = 'lab/a' }
            @{ Label = 'a quote'; RunId = "lab'a" }
            @{ Label = 'a digit that is not ASCII'; RunId = ('lab-' + [char]0x0663) }
        ) {
            $world = New-GuardWorld -Item 'vm-pending-a'
            $failure = Get-Failure { Assert-AsrNoLeftover -Context $script:Context -VaultId $script:Vault -RunId $RunId }
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
            $failure.Exception.ParamName | Should -BeExactly 'RunId'
            $world.Calls.Count | Should -Be 0
        }

        It 'refuses a vault id that is not a vault id before any query' {
            $world = New-GuardWorld -Item 'vm-pending-a'
            { Assert-AsrNoLeftover -Context $script:Context -VaultId '/subscriptions/x' -RunId 'lab-a' } | Should -Throw -ExceptionType ([System.ArgumentException])
            Get-PostCount -World $world | Should -Be 0
        }

        It 'lets the error of a failed Resource Graph read through unchanged, so that a failed read is never taken for a clean group' {
            $world = New-GuardWorld -Item 'vm-idle'
            Write-GuardLease -Case 'idle-b' -ArtifactsDir $script:Dir
            $world.Graph.Error = New-AsrWrapperError -Status 403 -Code 'AuthorizationFailed'
            { Invoke-Assert -RunId 'lab-b' } | Should -Throw -ErrorId 'ScanAzRestFailed'
        }

        It 'says Asr.NoResponse when a read was cut short and nothing was found: nothing can then be said to be gone' {
            $world = New-GuardWorld -Item 'vm-idle' -Group 'unrelated-vm'
            $world.Graph.Truncated = $true
            Write-GuardLease -Case 'idle-b' -ArtifactsDir $script:Dir
            $failure = Get-Failure { Invoke-Assert -RunId 'lab-b' }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.NoResponse'
        }

        It 'says Asr.LeftoverFound, and not Asr.NoResponse, when a read was cut short but something was found' {
            $world = New-GuardWorld -Item 'vm-idle' -Group 'machine-b'
            $world.Graph.Truncated = $true
            Write-GuardLease -Case 'idle-b' -ArtifactsDir $script:Dir
            $failure = Get-Failure { Invoke-Assert -RunId 'lab-b' }
            $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.LeftoverFound'
        }

        It 'reads the second page of a group that the service cut into pages' {
            $world = New-GuardWorld -Item 'vm-idle' -Group 'unrelated-vm', 'no-tags', 'machine-c-untagged', 'machine-b'
            $world.Graph.PageSize = 2
            Write-GuardLease -Case 'idle-b' -ArtifactsDir $script:Dir
            $failure = Get-Failure { Invoke-Assert -RunId 'lab-b' }
            @($failure.Exception.Items) | Should -Be @('resource-1')
        }

        It 'sends reads only, the list of the vault and the Resource Graph query, and writes no file' {
            $before = @(Get-ChildItem -LiteralPath $script:Dir -Recurse -File | ForEach-Object { $_.FullName + '|' + $_.Length })
            $null = Get-Failure { Invoke-Assert -RunId 'lab-a' }
            @(Get-ChildItem -LiteralPath $script:Dir -Recurse -File | ForEach-Object { $_.FullName + '|' + $_.Length }) | Should -Be $before
            foreach ($call in $script:World.Calls) { ($call.Method -ceq 'GET' -or ($call.Method -ceq 'POST' -and $call.Path -ceq '/providers/Microsoft.ResourceGraph/resources')) | Should -BeTrue -Because "$($call.Method) $($call.Path)" }
        }

        It 'does not change the context of the caller' {
            $names = @($script:Context.PSObject.Properties.Name)
            $runId = $script:Context.RunId
            $null = Get-Failure { Invoke-Assert -RunId 'lab-a' }
            @($script:Context.PSObject.Properties.Name) | Should -Be $names
            $script:Context.RunId | Should -BeExactly $runId
        }
    }
}

Describe 'the call set of the guard.' {
    BeforeAll {
        $script:CallSetPath = Join-Path $script:FixtureRoot 'callset.json'
        $script:CallSet = [System.IO.File]::ReadAllText($script:CallSetPath) | ConvertFrom-Json
        $script:GraphPattern = '/providers/Microsoft.ResourceGraph/resources'

        function ConvertTo-GuardCallPattern {
            # The path of a recorded call with every name replaced by the placeholder of its segment.
            param([Parameter(Mandatory)][string]$Path)
            $pattern = [regex]::Replace($Path, '\A/subscriptions/[0-9A-Fa-f-]{36}', '/subscriptions/{subscriptionId}')
            $pattern = [regex]::Replace($pattern, '/resourceGroups/[^/]+', '/resourceGroups/{resourceGroup}')
            [regex]::Replace($pattern, '/vaults/[^/]+', '/vaults/{vault}')
        }

        function Get-SortedGuardCallRow {
            # Distinct {method, pathPattern} rows ordered by pathPattern and then method, both ordinal, as the file orders them.
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)
            $keyed = @($Row | ForEach-Object { [pscustomobject]@{ Key = ($_.pathPattern + [string][char]0 + $_.method); Row = $_ } })
            $keys = [string[]]@($keyed | ForEach-Object { $_.Key } | Select-Object -Unique)
            [System.Array]::Sort($keys, [System.StringComparer]::Ordinal)
            foreach ($key in $keys) { ($keyed | Where-Object { [string]::Equals($_.Key, $key, [System.StringComparison]::Ordinal) } | Select-Object -First 1).Row }
        }

        function Get-RecordedGuardCallRow {
            param([Parameter(Mandatory)][object]$World)
            $rows = @($World.Calls | ForEach-Object { [pscustomobject]@{ method = $_.Method; pathPattern = (ConvertTo-GuardCallPattern -Path $_.Path) } })
            @(Get-SortedGuardCallRow -Row $rows)
        }

        function Find-GuardUnapprovedCall {
            # The rows that are anything but a GET or the one POST that is a read, the Resource Graph query.
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)
            foreach ($row in $Row) {
                $isRead = [string]::Equals([string]$row.method, 'GET', [System.StringComparison]::Ordinal)
                $isGraph = [string]::Equals([string]$row.method, 'POST', [System.StringComparison]::Ordinal) -and [string]::Equals([string]$row.pathPattern, $script:GraphPattern, [System.StringComparison]::Ordinal)
                if (-not ($isRead -or $isGraph)) { $row }
            }
        }

        function Invoke-GuardFlow {
            # Runs the reading functions of the guard against a fresh world (the executor is the recording stand-in) and returns the world, whose Calls hold what the guard sent.
            param([Parameter(Mandatory)][ValidateSet('leftover', 'reconcile', 'assert', 'all')][string]$Function)
            $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $dir
            $context = New-AsrTestContext -ArtifactsDir $dir
            $vault = Get-AsrTestId -Kind 'vault'
            $world = New-GuardWorld -Item 'vm-pending-a', 'vm-pending-b', 'vm-pending-other-group' -Group 'machine-a', 'nic-a', 'machine-b' -OtherGroup 'machine-other'
            Write-GuardLease -Case 'a-named' -ArtifactsDir $dir
            $null = Install-GuardExecutor
            if ($Function -in @('leftover', 'all')) { $null = @(Get-AsrTestFailoverLeftover -Context $context -VaultId $vault) }
            if ($Function -in @('reconcile', 'all')) { $null = Invoke-AsrOrphanReconcile -Context $context -VaultId $vault -Now ([datetime]::new(2026, 11, 10, 20, 0, 0, [System.DateTimeKind]::Utc)) }
            if ($Function -in @('assert', 'all')) { $null = Get-Failure { Assert-AsrNoLeftover -Context $context -VaultId $vault -RunId 'lab-a' } }
            $world
        }
    }

    It 'is the call set file: schema version 1, a restore list that holds the reads and an empty cleanup list, each row a method and a path pattern' {
        @($script:CallSet.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'restore', 'cleanup')
        $script:CallSet.schemaVersion | Should -Be 1
        @($script:CallSet.restore).Count | Should -BeGreaterThan 0
        @($script:CallSet.cleanup).Count | Should -Be 0
        foreach ($row in @($script:CallSet.restore)) { @($row.PSObject.Properties.Name) | Should -Be @('method', 'pathPattern') }
    }

    It 'has rows that are distinct and ordered by path pattern and then method, with no api-version or query, and only the placeholders of the group' {
        $rows = @($script:CallSet.restore)
        $sorted = @(Get-SortedGuardCallRow -Row $rows)
        $sorted.Count | Should -Be $rows.Count -Because 'the rows are distinct'
        @($rows | ForEach-Object { $_.method + ' ' + $_.pathPattern }) | Should -Be @($sorted | ForEach-Object { $_.method + ' ' + $_.pathPattern }) -Because 'the rows are in order'
        foreach ($row in $rows) {
            $row.pathPattern | Should -Not -Match '[?&=]|api-version'
            ($row.pathPattern -replace '\{(?:subscriptionId|resourceGroup|vault|fabric|container|item|job)\}', '') | Should -Not -Match '[{}]'
        }
    }

    It 'names GET and the one Resource Graph query and nothing else: the guard writes no request of its own' {
        foreach ($row in @($script:CallSet.restore)) { $row.method | Should -BeIn @('GET', 'POST') }
        @(Find-GuardUnapprovedCall -Row @($script:CallSet.restore)).Count | Should -Be 0
        @($script:CallSet.restore | Where-Object { [string]::Equals($_.method, 'POST', [System.StringComparison]::Ordinal) }).Count | Should -Be 1
    }

    It 'is what the guard sends: every call recorded through the mock, normalised, equals the restore list' {
        $world = Invoke-GuardFlow -Function all
        $recorded = @(Get-RecordedGuardCallRow -World $world)
        @($recorded | ForEach-Object { $_.method + ' ' + $_.pathPattern }) | Should -Be @($script:CallSet.restore | ForEach-Object { $_.method + ' ' + $_.pathPattern })
        @(Find-GuardUnapprovedCall -Row $recorded).Count | Should -Be 0
    }

    It 'is what each of the three reading functions sends on its own: <Function>' -ForEach @(
        @{ Function = 'leftover' }, @{ Function = 'reconcile' }, @{ Function = 'assert' }
    ) {
        $world = Invoke-GuardFlow -Function $Function
        @(Get-RecordedGuardCallRow -World $world | ForEach-Object { $_.method + ' ' + $_.pathPattern }) | Should -Be @($script:CallSet.restore | ForEach-Object { $_.method + ' ' + $_.pathPattern })
    }

    It 'sends nothing but the list of the vault and the query of a group when the vault lists nothing and holds no lease: one call' {
        $dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $dir
        $world = New-GuardWorld -Item 'vm-idle'
        $null = @(Get-AsrTestFailoverLeftover -Context (New-AsrTestContext -ArtifactsDir $dir) -VaultId (Get-AsrTestId -Kind 'vault'))
        @(Get-RecordedGuardCallRow -World $world | ForEach-Object { $_.method + ' ' + $_.pathPattern }) | Should -Be @($script:CallSet.restore | Where-Object { [string]::Equals($_.method, 'GET', [System.StringComparison]::Ordinal) } | ForEach-Object { $_.method + ' ' + $_.pathPattern })
    }

    It 'sends only requests whose query is the api-version, to the host of Azure Resource Manager' {
        $world = Invoke-GuardFlow -Function all
        $world.Calls.Count | Should -BeGreaterThan 2
        foreach ($call in $world.Calls) {
            $call.Query | Should -Match '\Aapi-version=[0-9]{4}-[0-9]{2}-[0-9]{2}(?:-preview)?\z'
            $call.Uri | Should -BeLike 'https://management.azure.com/*'
        }
    }

    It 'finds a call that the call set must not hold: <Label>' -ForEach @(
        @{ Label = 'a PUT'; Method = 'PUT'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.Compute/virtualMachines/{item}' }
        @{ Label = 'a DELETE'; Method = 'DELETE'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.Compute/virtualMachines/{item}' }
        @{ Label = 'a PATCH of the tags'; Method = 'PATCH'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.Resources/tags/default' }
        @{ Label = 'a POST of the cleanup of a test failover'; Method = 'POST'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.RecoveryServices/vaults/{vault}/replicationFabrics/{fabric}/replicationProtectionContainers/{container}/replicationProtectedItems/{item}/testFailoverCleanup' }
        @{ Label = 'a POST of a path that only starts like the Resource Graph query'; Method = 'POST'; Path = '/providers/Microsoft.ResourceGraph/resourcesHistory' }
        @{ Label = 'a POST of the Resource Graph path with a subscription in front'; Method = 'POST'; Path = '/subscriptions/{subscriptionId}/providers/Microsoft.ResourceGraph/resources' }
    ) {
        @(Find-GuardUnapprovedCall -Row @([pscustomobject]@{ method = $Method; pathPattern = $Path })).Count | Should -Be 1
    }

    It 'passes the two calls that the call set holds' {
        @(Find-GuardUnapprovedCall -Row @($script:CallSet.restore)).Count | Should -Be 0
    }

    It 'fails the comparison when a call is added or changed: a control over the recorded rows' {
        $world = Invoke-GuardFlow -Function all
        $world.Calls.Add([pscustomobject]@{ Method = 'DELETE'; Path = (Get-AsrTestId -Kind 'item'); Uri = ''; Query = ''; Body = $null; UriParameter = $null; Phase = 'restore'; ApiVersion = ''; BoundKey = @(); Extra = @() })
        $recorded = @(Get-RecordedGuardCallRow -World $world)
        (@($recorded | ForEach-Object { $_.method + ' ' + $_.pathPattern }) -join "`n") | Should -Not -BeExactly (@($script:CallSet.restore | ForEach-Object { $_.method + ' ' + $_.pathPattern }) -join "`n")
        @(Find-GuardUnapprovedCall -Row $recorded).Count | Should -Be 1
    }
}

Describe 'the source of the module.' {
    BeforeAll {
        $script:ModuleText = [System.IO.File]::ReadAllText($script:GuardPath)
        $script:ModuleAst = [System.Management.Automation.Language.Parser]::ParseInput($script:ModuleText, [ref]$null, [ref]$null)
        # The functions of the client that the guard may call: the readers, the clock, the budget and the typed error. A start action, the tags merge, the lease writer and the sleep are not here.
        $script:ClientReader = @('Get-AsrReplicatedItem', 'ConvertTo-AsrItemSummary', 'Test-AsrPendingJob', 'Get-AsrLease', 'Get-AsrCleanupBudgetSeconds', 'Get-AsrNow', 'New-AsrError')
        $script:LogCommand = @('Write-Verbose', 'Write-Warning', 'Write-Information', 'Write-Debug', 'Write-Output', 'Write-Error')
        # The names that identify something of a customer or of a run; a log line shows them only behind the short hash of Get-GuardLogToken.
        $script:LeakyName = @('VaultId', 'RunId', 'JobName', 'ItemId', 'Id', 'Name', 'TestMachineName', 'RecoveryResourceGroupId', 'CurrentJobName', 'ResourceId', 'ResourceIds', 'machineName', 'machineId', 'itemId', 'runId', 'jobName')

        function Get-GuardClientCallProblem {
            # The calls of a function of the client that is no reader: a name with the noun Asr... that is neither one of the readers nor a function of the file itself.
            param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Tree)
            $own = @($Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
            foreach ($command in @($Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))) {
                $name = $command.GetCommandName()
                if ($null -eq $name) { continue }
                $dash = $name.IndexOf('-', [System.StringComparison]::Ordinal)
                if ($dash -le 0 -or -not $name.Substring($dash).StartsWith('-Asr', [System.StringComparison]::Ordinal)) { continue }
                if ([System.Array]::IndexOf([string[]]$script:ClientReader, $name) -ge 0 -or [System.Array]::IndexOf([string[]]$own, $name) -ge 0) { continue }
                'line {0}: calls {1}, which is not a reader of the client' -f $command.Extent.StartLineNumber, $name
            }
        }

        function Get-GuardExecutorCallProblem {
            # The one call of the cleanup executor: its parameters are exactly the refs, the context, the budget and -WhatIf, and the budget is a direct call of Get-AsrCleanupBudgetSeconds with no number in it.
            param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Tree)
            $call = @($Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($node.GetCommandName(), 'Invoke-RestoreCleanup', [System.StringComparison]::OrdinalIgnoreCase) }, $true))
            if ($call.Count -ne 1) { 'the executor is called {0} times and not once' -f $call.Count; return }
            $element = @($call[0].CommandElements)
            $bound = @($element | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { $_.ParameterName } | Sort-Object)
            if (($bound -join ',') -cne 'BudgetSeconds,CleanupRefs,Context,WhatIf') { 'the executor is called with the parameters {0}' -f ($bound -join ',') }
            $budget = $null
            for ($at = 0; $at -lt $element.Count; $at++) {
                if ($element[$at] -isnot [System.Management.Automation.Language.CommandParameterAst] -or -not [string]::Equals($element[$at].ParameterName, 'BudgetSeconds', [System.StringComparison]::Ordinal)) { continue }
                $budget = $(if ($null -ne $element[$at].Argument) { $element[$at].Argument } elseif ($at + 1 -lt $element.Count) { $element[$at + 1] } else { $null })
            }
            if ($null -eq $budget) { return }
            $number = @($budget.FindAll({ param($node) $node -is [System.Management.Automation.Language.ConstantExpressionAst] -and $node.Value -is [System.ValueType] -and $node.Value -isnot [bool] }, $true))
            if ($number.Count -gt 0) { 'the budget holds a number' }
            $direct = $budget -is [System.Management.Automation.Language.ParenExpressionAst] -and @($budget.Pipeline.PipelineElements).Count -eq 1 -and $budget.Pipeline.PipelineElements[0] -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($budget.Pipeline.PipelineElements[0].GetCommandName(), 'Get-AsrCleanupBudgetSeconds', [System.StringComparison]::Ordinal)
            if (-not $direct) { 'the budget is not a direct call of Get-AsrCleanupBudgetSeconds' }
        }

        function Get-GuardLogProblem {
            # What a log line (and the target of a ShouldProcess question, which the console prints) may not hold: a name or an id of a vault, an item, a machine, a group, a job or a run, unless it stands inside Get-GuardLogToken.
            param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Tree)
            $isLine = {
                param($node)
                ($node -is [System.Management.Automation.Language.CommandAst] -and [System.Array]::IndexOf([string[]]$script:LogCommand, [string]$node.GetCommandName()) -ge 0) -or
                ($node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and [string]::Equals($node.Member.Extent.Text, 'ShouldProcess', [System.StringComparison]::Ordinal))
            }
            foreach ($line in @($Tree.FindAll($isLine, $true))) {
                $reference = @($line.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -or $node -is [System.Management.Automation.Language.MemberExpressionAst] }, $true))
                foreach ($node in $reference) {
                    $name = $(if ($node -is [System.Management.Automation.Language.VariableExpressionAst]) { $node.VariablePath.UserPath } else { $node.Member.Extent.Text })
                    if ([System.Array]::IndexOf([string[]]$script:LeakyName, $name) -lt 0) { continue }
                    $guarded = $false
                    for ($parent = $node.Parent; $null -ne $parent -and -not [object]::ReferenceEquals($parent, $line); $parent = $parent.Parent) {
                        if ($parent -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($parent.GetCommandName(), 'Get-GuardLogToken', [System.StringComparison]::Ordinal)) { $guarded = $true }
                    }
                    if (-not $guarded) { 'line {0}: a log line holds {1}' -f $node.Extent.StartLineNumber, $name }
                }
            }
        }

        function Get-GuardWordProblem {
            # The words that the guard does not hold in any string: a path of Site Recovery or of its actions, a write method, a tag name and the host of Azure.
            param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Tree)
            $pattern = 'replicationFabrics|replicationProtectionContainers|replicationProtectedItems|replicationJobs|recoveryPoints|testFailover|testMigrate|plannedFailover|unplannedFailover|failoverCommit|reProtect|switchProtection|Microsoft\.RecoveryServices|management\.azure\.com|\b(?:DELETE|PUT|PATCH)\b|drillId|forge[-_]'
            foreach ($node in @($Tree.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $candidate -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))) {
                $text = $(if ($node -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $node.Value } else { $node.Extent.Text })
                if ([regex]::IsMatch($text, $pattern, [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)) { 'line {0}: a string holds a word that the guard does not hold' -f $node.Extent.StartLineNumber }
            }
        }

        function Get-GuardImportProblem {
            # An import that replaces a module that another module holds (-Force) or that puts one into the session of the caller (-Global): the imports of the guard are plain.
            param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Tree)
            foreach ($command in @($Tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($node.GetCommandName(), 'Import-Module', [System.StringComparison]::OrdinalIgnoreCase) }, $true))) {
                foreach ($parameter in @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] })) {
                    if ($parameter.ParameterName -in @('Force', 'Global', 'Scope', 'PassThru', 'Prefix', 'NoClobber')) { 'line {0}: Import-Module with -{1}' -f $command.Extent.StartLineNumber, $parameter.ParameterName }
                }
            }
        }

        function Get-GuardClockProblem {
            param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Tree)
            foreach ($node in @($Tree.FindAll({ param($candidate) ($candidate -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($candidate.GetCommandName(), 'Get-Date', [System.StringComparison]::OrdinalIgnoreCase)) -or ($candidate -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($candidate.GetCommandName(), 'Start-Sleep', [System.StringComparison]::OrdinalIgnoreCase)) -or ($candidate -is [System.Management.Automation.Language.MemberExpressionAst] -and $candidate.Member.Extent.Text -in @('UtcNow', 'Now', 'Today')) }, $true))) {
                'line {0}: the guard reads the clock or sleeps itself: {1}' -f $node.Extent.StartLineNumber, $node.Extent.Text
            }
        }

        function Get-GuardPreferenceProblem {
            # An assignment to a preference variable other than the stop preference of the module, which would change what the functions of other modules do or hide their errors.
            param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Tree)
            foreach ($node in @($Tree.FindAll({ param($candidate) $candidate -is [System.Management.Automation.Language.AssignmentStatementAst] -and $candidate.Left -is [System.Management.Automation.Language.VariableExpressionAst] }, $true))) {
                $name = $node.Left.VariablePath.UserPath
                if ($name.EndsWith('Preference', [System.StringComparison]::OrdinalIgnoreCase) -and -not [string]::Equals($name, 'ErrorActionPreference', [System.StringComparison]::OrdinalIgnoreCase)) { 'line {0}: assigns {1}' -f $node.Extent.StartLineNumber, $name }
            }
        }
    }

    It 'parses, is ASCII and holds no GUID literal' {
        $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($script:GuardPath, [ref]$null, [ref]$errors)
        @($errors).Count | Should -Be 0
        @([System.IO.File]::ReadAllBytes($script:GuardPath) | Where-Object { $_ -gt 127 }).Count | Should -Be 0
        [regex]::Matches($script:ModuleText, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}').Count | Should -Be 0
    }

    It 'exports the four functions of the guard and nothing else' {
        @((Get-Module -Name AsrCleanupGuard).ExportedFunctions.Keys | Sort-Object) | Should -Be @('Assert-AsrNoLeftover', 'Get-AsrTestFailoverLeftover', 'Invoke-AsrOrphanReconcile', 'Test-AsrCostGuard')
        @((Get-Module -Name AsrCleanupGuard).ExportedVariables.Keys).Count | Should -Be 0
    }

    It 'passes the pattern scan: no Write-Host, no empty catch, no token written to a log' {
        { Assert-NoForbiddenPatterns -Path $script:GuardPath } | Should -Not -Throw
    }

    It 'compares no text with the culture of the machine' {
        @(Get-CultureCompareViolation -Path $script:GuardPath).Count | Should -Be 0
    }

    It 'sees every kind of culture compare that is planted in a copy' {
        foreach ($case in @(Get-CultureCompareProofCase)) {
            $copy = Join-Path $TestDrive ('planted-' + [guid]::NewGuid().ToString('N') + '.psm1')
            [System.IO.File]::WriteAllText($copy, "`$planted = 'x'`n" + $case.Tail + "`n")
            $found = @(Get-CultureCompareViolation -Path $copy)
            $found.Count | Should -BeGreaterThan 0 -Because $case.Label
            ($found -join ' ') | Should -BeLike ('*' + $case.Expect + '*')
        }
    }

    It 'names no function with the verb Remove, Disable, Enable, Failover, Commit or Reprotect, and no verb that stops or restarts anything' {
        $functions = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
        $functions.Count | Should -BeGreaterThan 15
        foreach ($function in $functions) { $function.Name.Split('-')[0] | Should -Not -BeIn @('Remove', 'Disable', 'Enable', 'Failover', 'Commit', 'Reprotect', 'Restart', 'Stop', 'Suspend', 'Resume', 'Clear', 'Reset', 'Revoke') }
    }

    It 'calls no function of the Site Recovery client but its readers, the clock, the budget and the typed error' {
        @(Get-GuardClientCallProblem -Tree $script:ModuleAst) | Should -Be @()
        @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @('Start-AsrTestFailoverCleanup', 'Start-AsrTestMigrateCleanup', 'Start-AsrTestFailover', 'Start-AsrTestMigrate', 'Set-AsrRunTags', 'Write-AsrLease') }, $true)).Count | Should -Be 0
    }

    It 'finds a call of the client that is no reader, planted in a copy: <Label>' -ForEach @(
        @{ Label = 'the cleanup of a test failover'; Text = 'function Get-X { Start-AsrTestFailoverCleanup -Context $c -ItemId $i -RunId $r }' }
        @{ Label = 'the cleanup of a test migration'; Text = 'function Get-X { Start-AsrTestMigrateCleanup -Context $c -ItemId $i -RunId $r }' }
        @{ Label = 'the start of a test failover'; Text = 'function Get-X { Start-AsrTestFailover -Context $c -ItemId $i }' }
        @{ Label = 'the tags merge'; Text = 'function Get-X { Set-AsrRunTags -Context $c -ResourceId $i }' }
        @{ Label = 'the lease writer'; Text = 'function Get-X { Write-AsrLease -Context $c -ItemId $i }' }
        @{ Label = 'the wait for a job'; Text = 'function Get-X { Wait-AsrJob -Context $c -JobId $j }' }
        @{ Label = 'the sleep of the client'; Text = 'function Get-X { Start-AsrSleep -Seconds 1 }' }
    ) {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        @(Get-GuardClientCallProblem -Tree $tree).Count | Should -Be 1
    }

    It 'finds no problem in a call of a reader of the client, or of a function of the file itself' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput('function Test-AsrOwn { 1 } function Get-X { Get-AsrReplicatedItem -Context $c -VaultId $v; Test-AsrOwn; New-AsrError -ErrorId ''Asr.X'' }', [ref]$null, [ref]$null)
        @(Get-GuardClientCallProblem -Tree $tree).Count | Should -Be 0
    }

    It 'reaches Azure through one call of Invoke-ScanAzGraph, in Get-GuardGroupRow, and through nothing else' {
        $calls = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($node.GetCommandName(), 'Invoke-ScanAzGraph', [System.StringComparison]::OrdinalIgnoreCase) }, $true))
        $calls.Count | Should -Be 1
        $owner = $null
        for ($parent = $calls[0].Parent; $null -ne $parent; $parent = $parent.Parent) { if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $owner = $parent.Name; break } }
        $owner | Should -BeExactly 'Get-GuardGroupRow'
        $names = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        foreach ($forbidden in @('Invoke-ScanAzRest', 'Invoke-ScanLogQuery', 'Invoke-RestMethod', 'Invoke-WebRequest', 'Start-Process', 'Invoke-Expression', 'Connect-AzAccount', 'Get-AzAccessToken', 'curl', 'wget', 'az', 'az.cmd', 'az.exe')) {
            @($names | Where-Object { [string]::Equals($_, $forbidden, [System.StringComparison]::OrdinalIgnoreCase) }).Count | Should -Be 0 -Because $forbidden
        }
        $script:ModuleText | Should -Not -Match 'AzCli'
    }

    It 'has no way out that a deny-list of command names does not know: the allow-list of the group finds only the one call of the Resource Graph wrapper' {
        $found = @(Get-AsrSourceEscape -Tree $script:ModuleAst)
        @($found | Where-Object { $_ -notmatch '\Aline [0-9]+: the command Invoke-ScanAzGraph\z' }) | Should -Be @()
        $found.Count | Should -Be 1
    }

    It 'holds no word of Site Recovery, no write method, no tag name and no host of Azure in any string' {
        @(Get-GuardWordProblem -Tree $script:ModuleAst) | Should -Be @()
    }

    It 'finds a word that the guard must not hold, planted in a copy: <Label>' -ForEach @(
        @{ Label = 'a path of Site Recovery'; Text = '$p = ''/replicationFabrics/x''' }
        @{ Label = 'a path of an action'; Text = '$p = $item + ''/testFailoverCleanup''' }
        @{ Label = 'the provider of Site Recovery'; Text = '$p = ''/providers/Microsoft.RecoveryServices/vaults''' }
        @{ Label = 'the DELETE method'; Text = '$m = ''DELETE''' }
        @{ Label = 'the PUT method'; Text = '$m = ''PUT''' }
        @{ Label = 'the PATCH method'; Text = '$m = ''PATCH''' }
        @{ Label = 'the id tag'; Text = '$n = ''forge-drill-id''' }
        @{ Label = 'the old id tag'; Text = '$n = ''drillId''' }
        @{ Label = 'a tag name in an expandable string'; Text = '$n = "tag $x forge_expires_utc"' }
        @{ Label = 'the host of Azure'; Text = '$u = ''https://management.azure.com/x''' }
    ) {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        @(Get-GuardWordProblem -Tree $tree).Count | Should -BeGreaterThan 0
    }

    It 'finds no word in the strings that the guard really holds: a path of the machine, a kind, a query' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput('$a = ''/providers/Microsoft.Compute/virtualMachines/''; $k = ''asr-test-failover''; $q = "resources | where resourceGroup =~ ''{0}'' | project id, name, type, tags"; $w = ''input and output''', [ref]$null, [ref]$null)
        @(Get-GuardWordProblem -Tree $tree).Count | Should -Be 0
    }

    It 'calls the cleanup executor once, with the refs, the context, the budget of the group and -WhatIf, and no number in the budget' {
        @(Get-GuardExecutorCallProblem -Tree $script:ModuleAst) | Should -Be @()
    }

    It 'finds a call of the executor that is not as the guard calls it, planted in a copy: <Label>' -ForEach @(
        @{ Label = 'a literal budget'; Text = 'function Get-X { Invoke-RestoreCleanup -CleanupRefs $r -Context $c -BudgetSeconds 600 -WhatIf:$w }' }
        @{ Label = 'a literal budget in parentheses'; Text = 'function Get-X { Invoke-RestoreCleanup -CleanupRefs $r -Context $c -BudgetSeconds ([int]600) -WhatIf:$w }' }
        @{ Label = 'a budget from a variable'; Text = 'function Get-X { Invoke-RestoreCleanup -CleanupRefs $r -Context $c -BudgetSeconds $b -WhatIf:$w }' }
        @{ Label = 'a budget from the call with a number in it'; Text = 'function Get-X { Invoke-RestoreCleanup -CleanupRefs $r -Context $c -BudgetSeconds (Get-AsrCleanupBudgetSeconds -RefCount 3) -WhatIf:$w }' }
        @{ Label = 'a budget that is a sum'; Text = 'function Get-X { Invoke-RestoreCleanup -CleanupRefs $r -Context $c -BudgetSeconds ((Get-AsrCleanupBudgetSeconds -RefCount $n) + 1) -WhatIf:$w }' }
        @{ Label = 'no budget'; Text = 'function Get-X { Invoke-RestoreCleanup -CleanupRefs $r -Context $c -WhatIf:$w }' }
        @{ Label = 'no -WhatIf'; Text = 'function Get-X { Invoke-RestoreCleanup -CleanupRefs $r -Context $c -BudgetSeconds (Get-AsrCleanupBudgetSeconds -RefCount $n) }' }
        @{ Label = 'a handler folder'; Text = 'function Get-X { Invoke-RestoreCleanup -CleanupRefs $r -Context $c -BudgetSeconds (Get-AsrCleanupBudgetSeconds -RefCount $n) -WhatIf:$w -HandlerRoot $h }' }
        @{ Label = 'a second call'; Text = 'function Get-X { Invoke-RestoreCleanup -CleanupRefs $r -Context $c -BudgetSeconds (Get-AsrCleanupBudgetSeconds -RefCount $n) -WhatIf:$w; Invoke-RestoreCleanup -CleanupRefs $r -Context $c -BudgetSeconds (Get-AsrCleanupBudgetSeconds -RefCount $n) -WhatIf:$w }' }
        @{ Label = 'no call'; Text = 'function Get-X { 1 }' }
    ) {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        @(Get-GuardExecutorCallProblem -Tree $tree).Count | Should -BeGreaterThan 0
    }

    It 'finds no problem in the call of the executor that the guard makes, rebuilt in a copy' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput('function Get-X { Invoke-RestoreCleanup -CleanupRefs $refs -Context (New-GuardRunContext -Context $c -RunId $r) -BudgetSeconds (Get-AsrCleanupBudgetSeconds -RefCount $refs.Count) -WhatIf:(-not $go) }', [ref]$null, [ref]$null)
        @(Get-GuardExecutorCallProblem -Tree $tree) | Should -Be @()
    }

    It 'logs no name and no id: a log line holds an ordinal, a count and a short hash only' {
        @(Get-GuardLogProblem -Tree $script:ModuleAst) | Should -Be @()
        $lines = @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($node.GetCommandName(), 'Write-Verbose', [System.StringComparison]::Ordinal) }, $true))
        $lines.Count | Should -BeGreaterThan 2
    }

    It 'finds a name in a log line, planted in a copy: <Label>' -ForEach @(
        @{ Label = 'an id in an expandable string'; Text = 'Write-Verbose "item $ItemId"' }
        @{ Label = 'a member of an object'; Text = 'Write-Verbose (''{0}'' -f $found.ItemId)' }
        @{ Label = 'the name of a machine in a warning'; Text = 'Write-Warning (''machine {0}'' -f $machineName)' }
        @{ Label = 'a vault id in the target of a question'; Text = '$null = $PSCmdlet.ShouldProcess($VaultId, ''x'')' }
        @{ Label = 'a run id in information'; Text = 'Write-Information (''run {0}'' -f $RunId)' }
        @{ Label = 'a name beside a hash'; Text = 'Write-Verbose (''{0} {1}'' -f (Get-GuardLogToken -Text $a), $Name)' }
    ) {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$null, [ref]$null)
        @(Get-GuardLogProblem -Tree $tree).Count | Should -BeGreaterThan 0
    }

    It 'finds no name in a log line that holds a count, an ordinal and a hash, rebuilt in a copy' {
        $tree = [System.Management.Automation.Language.Parser]::ParseInput('Write-Verbose (''Run {0} ({1}): {2} leftover(s)'' -f $ordinal, (Get-GuardLogToken -Text $RunId), $refs.Count); $null = $PSCmdlet.ShouldProcess((''{0} of {1}'' -f $refs.Count, $runHash), ''x'')', [ref]$null, [ref]$null)
        @(Get-GuardLogProblem -Tree $tree) | Should -Be @()
    }

    It 'imports the modules that it uses plainly: no -Force, no -Global, no prefix' {
        @(Get-GuardImportProblem -Tree $script:ModuleAst) | Should -Be @()
        @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($node.GetCommandName(), 'Import-Module', [System.StringComparison]::OrdinalIgnoreCase) }, $true)).Count | Should -Be 4
        foreach ($text in @('Import-Module x -Force', 'Import-Module x -Global', 'Import-Module x -Prefix p', 'Import-Module x -PassThru')) {
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
            @(Get-GuardImportProblem -Tree $tree).Count | Should -Be 1 -Because $text
        }
    }

    It 'reads no clock and sleeps nowhere: the instant of Invoke-AsrOrphanReconcile is -Now or the clock of the client' {
        @(Get-GuardClockProblem -Tree $script:ModuleAst) | Should -Be @()
        foreach ($text in @('$x = Get-Date', '$x = [datetime]::UtcNow', '$x = [datetime]::Now', 'Start-Sleep -Seconds 1', '$x = [datetime]::Today')) {
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
            @(Get-GuardClockProblem -Tree $tree).Count | Should -Be 1 -Because $text
        }
    }

    It 'sets no preference of the session: only the stop preference of the module, and the strict mode, at the top' {
        @(Get-GuardPreferenceProblem -Tree $script:ModuleAst) | Should -Be @()
        foreach ($text in @('$WhatIfPreference = $false', '$ConfirmPreference = ''None''', '$VerbosePreference = ''Continue''', '$global:WhatIfPreference = $true')) {
            $tree = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
            @(Get-GuardPreferenceProblem -Tree $tree).Count | Should -Be 1 -Because $text
        }
        $script:ModuleText | Should -Match '(?m)^Set-StrictMode -Version Latest\r?$'
        $script:ModuleText | Should -Match '(?m)^\$ErrorActionPreference = ''Stop''\r?$'
    }

    It 'holds no empty catch block and no Write-Host' {
        @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CatchClauseAst] -and $node.Body.Statements.Count -eq 0 }, $true)).Count | Should -Be 0
        @($script:ModuleAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and [string]::Equals($node.GetCommandName(), 'Write-Host', [System.StringComparison]::OrdinalIgnoreCase) }, $true)).Count | Should -Be 0
    }
}

# ---- end of the call set and the source scans: the commits that follow add the Describes below this line ----
