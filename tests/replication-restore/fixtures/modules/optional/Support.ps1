# Test support of the optional modules azure-local-asr and migrate-test-migration and of the handler asr-test-migration. Dot-source it from a test file in
# BeforeAll, after tests/replication-restore/AsrTestSupport.ps1 and tests/replication-restore/fixtures/modules/asr-test-failover/Support.ps1 (it reuses Get-AsrTestId, ConvertTo-AsrAnswer,
# New-AsrWrapperError, New-AsrFakeClock, New-TfContext, Install-TfClock, Add-TfFault, Get-TfNow, Get-TfSnapshot and ConvertTo-TfIso). It defines functions only and nothing runs when it
# is loaded. It sits under the fixture folder of the modules; the tests read only its *.json files as fixtures.
#
#   Get-OmFixture            a JSON fixture of this folder as a hashtable, with the placeholders <guid-1> to <guid-4> given the ids of the tests.
#   New-OmWorld              a fake Site Recovery service for migration items: the item, its migration recovery points, its jobs, a Resource Graph answer and the writes.
#   Install-OmWorld          puts a world behind Invoke-ScanAzRest in AsrReplication and in ScanQuery, each behind a default Mock that throws.
#   Install-OmTargetShim     a Mock of Get-AsrMigrationItem that adds the two members that the client does not read yet (TargetResourceGroupId, TargetRegion).
#   Install-AzureLocalShim   two Mocks of the client that stand for what the client lacks for the kind azure-local: the kind of an item and the start of its test failover.
#   Set-OmPending, Set-OmCleaned, Set-OmCleanupBehavior, Add-OmItem   the states and behaviours of a world.
#   Get-OmCallSetText        the distinct lines "METHOD pathPattern" of recorded calls or of the rows of callset.json.

Set-StrictMode -Version Latest

function Get-OmFixture {
    <#
    .SYNOPSIS
        A JSON fixture of this folder as nested hashtables and lists, the placeholders expanded: <guid-1> is the subscription of the tests, <guid-2> and <guid-3> two test
        jobs, <guid-4> the cleanup job.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][ValidatePattern('\A[a-z0-9-]{1,40}\z')][string]$Name)

    $path = Join-Path $PSScriptRoot "$Name.json"
    $text = [System.IO.File]::ReadAllText($path)
    $text = $text.Replace('<guid-1>', (Get-AsrTestId -Kind 'subscription')).Replace('<guid-2>', (Get-AsrTestId -Kind 'job')).Replace('<guid-3>', (Get-AsrTestId -Kind 'job2')).Replace('<guid-4>', '00000000-0000-0000-0000-000000000007')
    $parsed = ConvertFrom-Json -InputObject $text -AsHashtable -Depth 30
    if ($parsed['provenance'] -cne 'documented') { throw "The fixture $Name is not documented." }
    $parsed
}

function New-OmWorld {
    <#
    .SYNOPSIS
        A fake Site Recovery service with one migration item of the agentless VMware kind, its recovery points and its jobs. State holds the items (by id, in the order of the list), the
        points, the jobs (a body or a script block that gets the world and the job name), the Resource Graph answers, the number of the job that the next start gives, Target (the
        target resource group and region that Install-OmTargetShim adds to a summary, by lower-cased item id) and the behaviours of the writes: OnStart and OnCleanup (script blocks
        that get the world and the call), OnTags. Calls holds every request (Phase, Method, Path, Query, Body, UriParameter) and Snapshots what the context and the lease folder held at
        the moment of each write.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([pscustomobject]$Clock, [pscustomobject]$Context)

    $itemFixture = Get-OmFixture -Name 'migration-item'
    $items = [ordered]@{}
    $items[[string]$itemFixture.body.id] = $itemFixture.body
    $state = @{
        Items       = $items
        Points      = @((Get-OmFixture -Name 'migration-recovery-points').body.value)
        Jobs        = @{}
        Graph       = (Get-OmFixture -Name 'graph').answers
        GraphGroup  = 'group'
        GraphNet    = 'network'
        JobSequence = @('<guid-2>', '<guid-3>')
        Started     = 0
        Overlay     = $itemFixture.states
        OnStart     = $null
        OnCleanup   = $null
        OnTags      = $null
        Faults      = [System.Collections.Generic.List[object]]::new()
        Clock       = $Clock
        Context     = $Context
        Lists       = 0
        Target      = @{}
    }
    $jobs = (Get-OmFixture -Name 'migration-jobs').jobs
    foreach ($name in $jobs.Keys) { $state.Jobs[$name] = $jobs[$name] }
    [pscustomobject]@{ State = $state; Calls = [System.Collections.Generic.List[object]]::new(); Snapshots = [System.Collections.Generic.List[object]]::new(); Phase = 'restore' }
}

function Set-OmPending {
    # Puts the item of the world into the state that a test migration leaves: the pending overlay with the job and the start time of the world.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$ItemId, [Parameter(Mandatory)][string]$JobName)

    $properties = $World.State.Items[$ItemId].properties
    $overlay = $World.State.Overlay.pending
    $properties.testMigrateState = $overlay.testMigrateState
    $properties.testMigrateStateDescription = $overlay.testMigrateStateDescription
    $properties.allowedOperations = @($overlay.allowedOperations)
    $vault = $ItemId.Substring(0, $ItemId.IndexOf('/replicationFabrics/', [System.StringComparison]::Ordinal))
    $properties.currentJob = @{ jobName = $overlay.currentJob.jobName; jobId = ($vault + '/replicationJobs/' + $JobName); startTime = (ConvertTo-TfIso -Value (Get-TfNow -World $World)) }
}

function Set-OmCleaned {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$ItemId)

    $properties = $World.State.Items[$ItemId].properties
    $overlay = $World.State.Overlay.cleaned
    $properties.testMigrateState = $overlay.testMigrateState
    $properties.testMigrateStateDescription = $overlay.testMigrateStateDescription
    $properties.allowedOperations = @($overlay.allowedOperations)
    $properties.currentJob = @{ jobName = $overlay.currentJob.jobName }
}

function Invoke-OmWorldRequest {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$World, [string]$Method, [string]$Uri, [object]$Body, [object]$UriParameter)

    $relative = $(if ($Uri.StartsWith('https://management.azure.com', [System.StringComparison]::Ordinal)) { $Uri.Substring('https://management.azure.com'.Length) } else { $Uri })
    $queryAt = $relative.IndexOf('?', [System.StringComparison]::Ordinal)
    $path = $(if ($queryAt -ge 0) { $relative.Substring(0, $queryAt) } else { $relative })
    $call = [pscustomobject]@{ Phase = $World.Phase; Method = $Method; Path = $path; Query = $(if ($queryAt -ge 0) { $relative.Substring($queryAt + 1) } else { '' }); Body = $Body; UriParameter = $UriParameter }
    $World.Calls.Add($call)
    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    $state = $World.State
    foreach ($fault in @($state.Faults)) {
        if ($fault.Remaining -le 0 -or $fault.Method -cne $Method -or -not [regex]::IsMatch($path, $fault.Pattern, $options)) { continue }
        $fault.Remaining--
        $World.Snapshots.Add((Get-TfSnapshot -World $World -Call $call))
        throw (New-AsrWrapperError -Status $fault.Status -Code 'ServiceFailure')
    }
    if ($Method -ceq 'GET') {
        if ([regex]::IsMatch($path, '/replicationMigrationItems\z', $options)) { $state.Lists++; return (ConvertTo-AsrAnswer -Value @{ value = @($state.Items.Values) }) }
        $itemMatch = [regex]::Match($path, '\A(?<id>.*/replicationMigrationItems/[^/]+)\z', $options)
        if ($itemMatch.Success) {
            $key = @($state.Items.Keys | Where-Object { [string]::Equals($_, $itemMatch.Groups['id'].Value, [System.StringComparison]::OrdinalIgnoreCase) })
            if ($key.Count -eq 0) { throw (New-AsrWrapperError -Status 404 -Code 'ResourceNotFound') }
            return (ConvertTo-AsrAnswer -Value $state.Items[$key[0]])
        }
        if ([regex]::IsMatch($path, '/migrationRecoveryPoints\z', $options)) {
            # The points of the item that is asked for: the id of a point of an item starts with the id of the item.
            $itemPath = $path.Substring(0, $path.Length - '/migrationRecoveryPoints'.Length)
            $points = @($state.Points | ForEach-Object { $copy = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $_ -Depth 20) -AsHashtable -Depth 20; $copy.id = $itemPath + '/migrationRecoveryPoints/' + $copy.name; $copy })
            return (ConvertTo-AsrAnswer -Value @{ value = $points })
        }
        $jobMatch = [regex]::Match($path, '/replicationJobs/(?<name>[^/]+)\z', $options)
        if ($jobMatch.Success) {
            $World.Snapshots.Add((Get-TfSnapshot -World $World -Call $call))
            $name = $jobMatch.Groups['name'].Value
            $found = @($state.Jobs.Keys | Where-Object { [string]::Equals([string]$_, $name, [System.StringComparison]::OrdinalIgnoreCase) })
            if ($found.Count -eq 0) { throw (New-AsrWrapperError -Status 404 -Code 'ResourceNotFound') }
            $job = $state.Jobs[$found[0]]
            if ($job -is [scriptblock]) { return (ConvertTo-AsrAnswer -Value (& $job $World $name)) }
            return (ConvertTo-AsrAnswer -Value $job)
        }
    }
    if ($Method -ceq 'POST' -and [regex]::IsMatch($path, '/testMigrate\z', $options)) {
        $itemId = $path.Substring(0, $path.LastIndexOf('/'))
        $World.Snapshots.Add((Get-TfSnapshot -World $World -Call $call))
        if ($null -ne $state.OnStart) { return (ConvertTo-AsrAnswer -Value (& $state.OnStart $World $call $itemId)) }
        $name = $state.JobSequence[[math]::Min($state.Started, $state.JobSequence.Count - 1)]
        $name = $name.Replace('<guid-2>', (Get-AsrTestId -Kind 'job')).Replace('<guid-3>', (Get-AsrTestId -Kind 'job2'))
        $state.Started++
        Set-OmPending -World $World -ItemId $itemId -JobName $name
        return (ConvertTo-AsrAnswer -Value $state.Items[$itemId])
    }
    if ($Method -ceq 'POST' -and [regex]::IsMatch($path, '/testMigrateCleanup\z', $options)) {
        $itemId = $path.Substring(0, $path.LastIndexOf('/'))
        $World.Snapshots.Add((Get-TfSnapshot -World $World -Call $call))
        if ($null -ne $state.OnCleanup) { return (ConvertTo-AsrAnswer -Value (& $state.OnCleanup $World $call $itemId)) }
        throw 'the world has no cleanup behaviour: call Set-OmCleanupBehavior'
    }
    if ($Method -ceq 'PATCH' -and [regex]::IsMatch($path, '/providers/Microsoft\.Resources/tags/default\z', $options)) {
        $World.Snapshots.Add((Get-TfSnapshot -World $World -Call $call))
        if ($null -ne $state.OnTags) { return (ConvertTo-AsrAnswer -Value (& $state.OnTags $World $call)) }
        return (ConvertTo-AsrAnswer -Value @{ properties = @{ tags = @{} } })
    }
    if ($Method -ceq 'POST' -and [regex]::IsMatch($path, '/providers/Microsoft\.ResourceGraph/resources\z', $options)) {
        $query = [string]$Body['query']
        if ($query -match 'microsoft\.network/virtualnetworks') { $name = $state.GraphNet } else { $name = $state.GraphGroup }
        if ($null -eq $name) { throw (New-AsrWrapperError -Status 403 -Code 'AuthorizationFailed') }
        return (ConvertTo-AsrAnswer -Value $state.Graph[$name])
    }
    throw "unmocked call: $Method $path"
}

function Install-OmWorld {
    <#
    .SYNOPSIS
        Puts a world behind Invoke-ScanAzRest in AsrReplication (the client) and in ScanQuery (the Resource Graph reader), each behind a default Mock that throws.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$World)

    $dispatch = (Get-Command -Name Invoke-OmWorldRequest -CommandType Function).ScriptBlock
    $target = $World
    foreach ($module in @('AsrReplication', 'ScanQuery')) {
        Mock -CommandName Invoke-ScanAzRest -ModuleName $module -MockWith { throw 'Invoke-ScanAzRest was called with no world behind it' }
        Mock -CommandName Invoke-ScanAzRest -ModuleName $module -MockWith ({
                param($Context, $Uri, $Method, $Body, $UriParameter)
                $null = $Context
                & $dispatch $target $Method $Uri $Body $UriParameter
            }.GetNewClosure())
    }
}

function Install-OmTargetShim {
    <#
    .SYNOPSIS
        A Mock of Get-AsrMigrationItem for the script of the provider: it calls the real reader and adds to each summary the two members that the reader does not read yet,
        TargetResourceGroupId (the group in which the test machine is created) and TargetRegion. The values come from State.Target of the world, by lower-cased item id (a default for an
        item that has none). A summary that already has a member keeps it, so the shim does nothing once the client reads them.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$World)

    $real = Get-Command -Module AsrReplication -Name Get-AsrMigrationItem
    $target = $World.State.Target
    $default = @{ Group = ('/subscriptions/' + (Get-AsrTestId -Kind 'subscription') + '/resourceGroups/rg-mig-target'); Region = 'eastus' }
    Mock -CommandName Get-AsrMigrationItem -MockWith { throw 'Get-AsrMigrationItem was called with no shim for this case' }
    Mock -CommandName Get-AsrMigrationItem -MockWith ({
            param($Context, $VaultId, $ItemId)
            $arguments = @{ Context = $Context; VaultId = $VaultId }
            if (-not [string]::IsNullOrEmpty($ItemId)) { $arguments['ItemId'] = $ItemId }
            foreach ($summary in @(& $real @arguments)) {
                $row = $(if ($target.ContainsKey(([string]$summary.Id).ToLowerInvariant())) { $target[([string]$summary.Id).ToLowerInvariant()] } else { $default })
                if ($null -eq $summary.PSObject.Properties['TargetResourceGroupId']) { $summary | Add-Member -NotePropertyName TargetResourceGroupId -NotePropertyValue $row.Group }
                if ($null -eq $summary.PSObject.Properties['TargetRegion']) { $summary | Add-Member -NotePropertyName TargetRegion -NotePropertyValue $row.Region }
                $summary
            }
        }.GetNewClosure())
}

function Install-AzureLocalShim {
    <#
    .SYNOPSIS
        The two Mocks that stand for what the client lacks for the kind azure-local, so that the success path of the provider can run against the fake service: ConvertTo-AsrItemSummary reads an
        item of the placeholder type as the Azure-to-Azure shape and calls its kind azure-local, and Start-AsrTestFailover, which takes the kind a2a only, sends the Azure-to-Azure start for an
        item of that kind. Each Mock sits behind a default Mock that throws. The kinds that the shims saw are appended to $Seen.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Seen)

    $realSummary = Get-Command -Module AsrReplication -Name ConvertTo-AsrItemSummary
    $realStart = Get-Command -Module AsrReplication -Name Start-AsrTestFailover
    $recorded = $Seen
    Mock -CommandName ConvertTo-AsrItemSummary -MockWith { throw 'ConvertTo-AsrItemSummary was called with no shim for this case' }
    Mock -CommandName ConvertTo-AsrItemSummary -MockWith ({
            param($Item)
            $copy = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Item -Depth 30) -Depth 30
            $details = $copy.properties.providerSpecificDetails
            $placeholder = $details.instanceType -ceq 'AzureLocalPlaceholder'
            if ($placeholder) { $details.instanceType = 'A2A' }
            $summary = & $realSummary -Item $copy
            if ($placeholder) { $summary.Kind = 'azure-local' }
            $summary
        }.GetNewClosure())
    Mock -CommandName Start-AsrTestFailover -MockWith { throw 'Start-AsrTestFailover was called with no shim for this case' }
    Mock -CommandName Start-AsrTestFailover -MockWith ({
            param($Context, $ItemId, $NetworkId, $RecoveryPointId, $Kind)
            $recorded.Add([string]$Kind)
            $sent = $(if ($Kind -ceq 'azure-local') { 'a2a' } else { $Kind })
            & $realStart -Context $Context -ItemId $ItemId -NetworkId $NetworkId -RecoveryPointId $RecoveryPointId -Kind $sent
        }.GetNewClosure())
}

function Set-OmCleanupBehavior {
    <#
    .SYNOPSIS
        What a cleanup request does in a world. completes: the cleanup job runs for -Reads reads and then ends Succeeded, and the item stops being pending when the job ends. never-ends: the
        job never ends. ignored: the job ends Succeeded and the item stays pending. fails: the job ends Failed. The item names the cleanup job as its current job from the request on.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$World,
        [Parameter(Mandatory)][ValidateSet('completes', 'never-ends', 'ignored', 'fails')][string]$Mode,
        [int]$Reads = 2
    )

    $jobName = '00000000-0000-0000-0000-000000000007'
    $jobs = (Get-OmFixture -Name 'migration-jobs').jobs
    $counter = @{ Reads = 0 }
    $mode = $Mode
    $limit = $Reads
    $setCleaned = ${function:Set-OmCleaned}
    $iso = ${function:ConvertTo-TfIso}
    $World.State.OnCleanup = ({
            param($World, $Call, $ItemId)
            $null = $Call
            $item = $World.State.Items[$ItemId]
            $vault = ([string]$item.id).Substring(0, ([string]$item.id).IndexOf('/replicationFabrics/', [System.StringComparison]::Ordinal))
            $now = $(if ($null -ne $World.State.Clock) { $World.State.Clock.Now } else { [datetime]::UtcNow })
            $item.properties.currentJob = @{ jobName = 'TestMigrateCleanup'; jobId = ($vault + '/replicationJobs/' + $jobName); startTime = (& $iso -Value $now) }
            $counter.Reads = 0
            $item
        }.GetNewClosure())
    $World.State.Jobs[$jobName] = ({
            param($World, $Name)
            $null = $Name
            $counter.Reads++
            $itemId = @($World.State.Items.Keys)[0]
            if ($mode -ceq 'never-ends' -or $counter.Reads -le $limit) { return $jobs.cleanupInProgress }
            if ($mode -ceq 'fails') { return $jobs.cleanupFailed }
            if ($mode -ceq 'completes') { & $setCleaned $World $itemId }
            $jobs.cleanupSucceeded
        }.GetNewClosure())
}

function Add-OmItem {
    <#
    .SYNOPSIS
        Adds a copy of the first migration item of the world under another name (the id, the name and the machine name change; the details are the same), and returns its id.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][ValidatePattern('\A[a-z0-9-]{1,40}\z')][string]$Name)

    $first = @($World.State.Items.Values)[0]
    $copy = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $first -Depth 30) -AsHashtable -Depth 30
    $id = ([string]$first.id).Substring(0, ([string]$first.id).LastIndexOf('/') + 1) + $Name
    $copy.id = $id
    $copy.name = $Name
    $copy.properties.machineName = $Name
    $World.State.Items[$id] = $copy
    $id
}

function ConvertTo-OmCallPattern {
    <#
    .SYNOPSIS
        A recorded path as the pathPattern of callset.json: the subscription, group, vault, fabric, container, item and job of the path become the placeholders that the file uses, the machine
        of a tags merge is {item}, and the Resource Graph path stays as it is.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)

    $options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
    if ($Path.StartsWith('/providers/Microsoft.ResourceGraph/', [System.StringComparison]::OrdinalIgnoreCase)) { return $Path }
    $text = [regex]::Replace($Path, '\A/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.RecoveryServices/vaults/[^/]+', '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.RecoveryServices/vaults/{vault}', $options)
    $text = [regex]::Replace($text, '/replicationFabrics/[^/]+', '/replicationFabrics/{fabric}', $options)
    $text = [regex]::Replace($text, '/replicationProtectionContainers/[^/]+', '/replicationProtectionContainers/{container}', $options)
    $text = [regex]::Replace($text, '/replicationProtectedItems/[^/]+', '/replicationProtectedItems/{item}', $options)
    $text = [regex]::Replace($text, '/replicationMigrationItems/[^/]+', '/replicationMigrationItems/{item}', $options)
    $text = [regex]::Replace($text, '/replicationJobs/[^/]+', '/replicationJobs/{job}', $options)
    $text = [regex]::Replace($text, '\A/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Compute/virtualMachines/[^/]+', '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.Compute/virtualMachines/{item}', $options)
    $text
}

function Get-OmCallSetText {
    <#
    .SYNOPSIS
        The distinct lines "METHOD pathPattern" of recorded calls (-Call) or of the rows of callset.json (-Row), in ordinal order, so that two call sets compare as lists.
    #>
    [CmdletBinding()]
    param([AllowNull()][object[]]$Call, [AllowNull()][object[]]$Row)

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @($Call)) { if ($null -ne $entry) { $lines.Add($entry.Method + ' ' + (ConvertTo-OmCallPattern -Path $entry.Path)) } }
    foreach ($entry in @($Row)) { if ($null -ne $entry) { $lines.Add($entry.method + ' ' + $entry.pathPattern) } }
    [string[]]$distinct = @($lines | Select-Object -Unique)
    [System.Array]::Sort($distinct, [System.StringComparer]::Ordinal)
    $distinct
}
