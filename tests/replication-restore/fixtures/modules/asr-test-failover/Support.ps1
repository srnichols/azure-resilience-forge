# Test support of the asr-test-failover provider and its cleanup handler. Dot-source it from a test file in BeforeAll, after
# tests/replication-restore/AsrTestSupport.ps1 (it reuses Get-AsrTestId, ConvertTo-AsrAnswer, New-AsrWrapperError, New-AsrFakeClock and Install-AsrFakeClock). It defines
# functions only and nothing runs when it is loaded. It sits under the fixture folder of the module; the tests read only its *.json files as fixtures.
#
#   Get-TfFixture            a JSON fixture of this folder as a hashtable, with the placeholders <guid-1> to <guid-4> given the ids of the tests.
#   New-TfContext            the stage context that the provider and the handler read (a folder of artifacts, a twin, an empty cleanup list).
#   New-TfWorld              a fake Site Recovery service: one or more replicated items, recovery points, jobs, a Resource Graph answer and the four writes.
#   Install-TfWorld          puts a world behind Invoke-ScanAzRest in AsrReplication and in ScanQuery (the client and the Resource Graph reader).
#   Install-TfClock          one fake clock for the module (Get-AsrNow, Start-AsrSleep) and for the provider script (plain mocks of the same two names).
#   Set-TfCleanupBehavior    what the cleanup of the world does: completes, never ends, is ignored.
#   ConvertTo-TfCallPattern  a recorded path as the pathPattern of callset.json.

Set-StrictMode -Version Latest

function Get-TfFixture {
    <#
    .SYNOPSIS
        A JSON fixture of this folder as nested hashtables and lists, the placeholders expanded: <guid-1> is the subscription of the tests, <guid-2> and
        <guid-3> two test failover jobs, <guid-4> the cleanup job.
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

function New-TfContext {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$ArtifactsDir, [Nullable[datetime]]$DeadlineUtc, [string]$RunId = 'dr-20261110-0a1b2c3d', [string]$TwinVnetId = (Get-AsrTestId -Kind 'network'))

    $subscription = Get-AsrTestId -Kind 'subscription'
    [pscustomobject][ordered]@{
        RunId               = $RunId
        SubscriptionId      = $subscription
        Region              = 'eastus'
        SourceCellRg        = 'rg-cell-test'
        TwinRg              = 'rg-twin-test'
        CellType            = 'validation-twin'
        WorkspaceResourceId = ''
        ArtifactsDir        = $ArtifactsDir
        DeadlineUtc         = $(if ($null -eq $DeadlineUtc) { $null } else { $DeadlineUtc })
        Stage               = 'restore'
        Manifest            = $null
        Twin                = [pscustomobject]@{ SubscriptionId = $subscription; ResourceGroup = 'rg-twin-test'; Region = 'eastus'; VnetId = $TwinVnetId }
        Restore             = [pscustomobject]@{ Provider = $null; RecoveryPoint = $null; Timings = [pscustomobject]@{}; RestoredRefs = @(); CleanupRefs = @() }
        Extension           = [pscustomobject]@{ TtlMinutes = 480 }
    }
}

function ConvertTo-TfIso {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Value)

    $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function New-TfWorld {
    <#
    .SYNOPSIS
        A fake Site Recovery service with the documented fixtures behind it. State holds the items (by id, in the order of the list), the recovery points, the jobs
        (a body or a script block that gets the world and the job name), the Resource Graph answers, the number of the job that the next start gives, and the
        behaviours of the writes: OnStart and OnCleanup (script blocks that get the world and the call), OnTags and OnGraph. Calls holds every request (Phase,
        Method, Path, Query, Body, UriParameter) and Snapshots what the context and the lease folder held at the moment of each write.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([pscustomobject]$Clock, [pscustomobject]$Context)

    $itemFixture = Get-TfFixture -Name 'replicated-item'
    $items = [ordered]@{}
    $items[[string]$itemFixture.body.id] = $itemFixture.body
    $state = @{
        Items       = $items
        Points      = @((Get-TfFixture -Name 'recovery-points').body.value)
        Jobs        = @{}
        Graph       = (Get-TfFixture -Name 'graph').answers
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
    }
    $jobs = (Get-TfFixture -Name 'jobs').jobs
    foreach ($name in $jobs.Keys) { $state.Jobs[$name] = $jobs[$name] }
    [pscustomobject]@{ State = $state; Calls = [System.Collections.Generic.List[object]]::new(); Snapshots = [System.Collections.Generic.List[object]]::new(); Phase = 'restore' }
}

function Get-TfNow {
    # The instant of the world: the fake clock when it has one, the real one otherwise.
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][pscustomobject]$World)

    if ($null -ne $World.State.Clock) { return $World.State.Clock.Now }
    [datetime]::UtcNow
}

function Get-TfSnapshot {
    # What the context and the folder of the leases held when a write arrived: the cleanup refs (as copies) and the leases (as texts).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][pscustomobject]$Call)

    $refs = @()
    $leases = @()
    $context = $World.State.Context
    if ($null -ne $context) {
        $refs = @(@($context.Restore.CleanupRefs) | ForEach-Object { $copy = [ordered]@{}; foreach ($p in $_.PSObject.Properties) { $copy[$p.Name] = $p.Value }; [pscustomobject]$copy })
        $folder = [string]$context.ArtifactsDir
        if ($folder.Length -gt 0 -and (Test-Path -LiteralPath $folder -PathType Container)) {
            $leases = @(Get-ChildItem -LiteralPath $folder -Filter 'asr-lease-*.json' -File | Sort-Object -Property Name | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) })
        }
    }
    [pscustomobject]@{ Index = $World.Calls.Count - 1; Method = $Call.Method; Path = $Call.Path; Refs = $refs; Leases = $leases }
}

function Set-TfPending {
    # Puts the item of the world into the state that a test failover leaves: the pending overlay with the job and the start time of the world.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$ItemId, [Parameter(Mandatory)][string]$JobName)

    $properties = $World.State.Items[$ItemId].properties
    $overlay = $World.State.Overlay.pending
    $properties.testFailoverState = $overlay.testFailoverState
    $properties.protectionStateDescription = $overlay.protectionStateDescription
    $properties.allowedOperations = @($overlay.allowedOperations)
    $vault = $ItemId.Substring(0, $ItemId.IndexOf('/replicationFabrics/', [System.StringComparison]::Ordinal))
    $properties.currentScenario = @{ scenarioName = $overlay.currentScenario.scenarioName; jobId = ($vault + '/replicationJobs/' + $JobName); startTime = (ConvertTo-TfIso -Value (Get-TfNow -World $World)) }
}

function Set-TfCleaned {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$ItemId)

    $properties = $World.State.Items[$ItemId].properties
    $overlay = $World.State.Overlay.cleaned
    $properties.testFailoverState = $overlay.testFailoverState
    $properties.protectionStateDescription = $overlay.protectionStateDescription
    $properties.allowedOperations = @($overlay.allowedOperations)
    $properties.currentScenario = @{ scenarioName = $overlay.currentScenario.scenarioName; jobId = $null; startTime = $overlay.currentScenario.startTime }
}

function Invoke-TfWorldRequest {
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
        if ([regex]::IsMatch($path, '/replicationProtectedItems\z', $options)) { $state.Lists++; return (ConvertTo-AsrAnswer -Value @{ value = @($state.Items.Values) }) }
        $itemMatch = [regex]::Match($path, '\A(?<id>.*/replicationProtectedItems/[^/]+)\z', $options)
        if ($itemMatch.Success) {
            $key = @($state.Items.Keys | Where-Object { [string]::Equals($_, $itemMatch.Groups['id'].Value, [System.StringComparison]::OrdinalIgnoreCase) })
            if ($key.Count -eq 0) { throw (New-AsrWrapperError -Status 404 -Code 'ResourceNotFound') }
            return (ConvertTo-AsrAnswer -Value $state.Items[$key[0]])
        }
        if ([regex]::IsMatch($path, '/recoveryPoints\z', $options)) {
            # The points of the item that is asked for: the id of a point of an item starts with the id of the item.
            $itemPath = $path.Substring(0, $path.Length - '/recoveryPoints'.Length)
            $points = @($state.Points | ForEach-Object { $copy = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $_ -Depth 20) -AsHashtable -Depth 20; $copy.id = $itemPath + '/recoveryPoints/' + $copy.name; $copy })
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
    if ($Method -ceq 'POST' -and [regex]::IsMatch($path, '/(?<action>testFailover)\z', $options)) {
        $itemId = $path.Substring(0, $path.LastIndexOf('/'))
        $World.Snapshots.Add((Get-TfSnapshot -World $World -Call $call))
        if ($null -ne $state.OnStart) { return (ConvertTo-AsrAnswer -Value (& $state.OnStart $World $call $itemId)) }
        $name = $state.JobSequence[[math]::Min($state.Started, $state.JobSequence.Count - 1)]
        $name = $name.Replace('<guid-2>', (Get-AsrTestId -Kind 'job')).Replace('<guid-3>', (Get-AsrTestId -Kind 'job2'))
        $state.Started++
        Set-TfPending -World $World -ItemId $itemId -JobName $name
        return (ConvertTo-AsrAnswer -Value $state.Items[$itemId])
    }
    if ($Method -ceq 'POST' -and [regex]::IsMatch($path, '/testFailoverCleanup\z', $options)) {
        $itemId = $path.Substring(0, $path.LastIndexOf('/'))
        $World.Snapshots.Add((Get-TfSnapshot -World $World -Call $call))
        if ($null -ne $state.OnCleanup) { return (ConvertTo-AsrAnswer -Value (& $state.OnCleanup $World $call $itemId)) }
        throw 'the world has no cleanup behaviour: call Set-TfCleanupBehavior'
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

function Install-TfWorld {
    <#
    .SYNOPSIS
        Puts a world behind Invoke-ScanAzRest in AsrReplication (the client) and in ScanQuery (the Resource Graph reader), each behind a default Mock that throws.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$World)

    $dispatch = (Get-Command -Name Invoke-TfWorldRequest -CommandType Function).ScriptBlock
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

function Install-TfClock {
    <#
    .SYNOPSIS
        One fake clock for everything: the module (Get-AsrNow and Start-AsrSleep inside AsrReplication, which the waits of the client use) and the script of the
        provider (plain mocks of the same two names, which the script calls as exported commands). The handler reaches the clock through the module and needs only
        the first. A sleep advances the clock; a read never does.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Clock)

    Install-AsrFakeClock -Clock $Clock
    $fake = $Clock
    Mock -CommandName Get-AsrNow -MockWith ({ $fake.Reads++; if ($fake.Reads -gt $fake.MaxReads) { throw 'the fake clock was read too often' }; $fake.Now }.GetNewClosure())
    Mock -CommandName Start-AsrSleep -MockWith ({ param($Seconds) $fake.Sleeps.Add([double]$Seconds); if ($fake.Sleeps.Count -gt $fake.MaxSleeps) { throw 'the fake clock slept too often' }; $fake.Now = $fake.Now.AddSeconds([double]$Seconds) }.GetNewClosure())
}

function Set-TfCleanupBehavior {
    <#
    .SYNOPSIS
        What a cleanup request does in a world. completes: the cleanup job runs for -Reads reads and then ends Succeeded, and the item stops being pending when the
        job ends. never-ends: the job never ends. ignored: the job ends Succeeded and the item stays pending. fails: the job ends Failed.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$World,
        [Parameter(Mandatory)][ValidateSet('completes', 'never-ends', 'ignored', 'fails')][string]$Mode,
        [int]$Reads = 2
    )

    $jobName = '00000000-0000-0000-0000-000000000007'
    $jobs = (Get-TfFixture -Name 'jobs').jobs
    $counter = @{ Reads = 0 }
    $mode = $Mode
    $limit = $Reads
    $setCleaned = ${function:Set-TfCleaned}
    $setScenario = {
        param($Item, $World, $JobName)
        $vault = ([string]$Item.id).Substring(0, ([string]$Item.id).IndexOf('/replicationFabrics/', [System.StringComparison]::Ordinal))
        $now = $(if ($null -ne $World.State.Clock) { $World.State.Clock.Now } else { [datetime]::UtcNow })
        $Item.properties.currentScenario = @{ scenarioName = 'TestFailoverCleanup'; jobId = ($vault + '/replicationJobs/' + $JobName); startTime = $now.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture) }
    }
    $World.State.OnCleanup = ({
            param($World, $Call, $ItemId)
            $null = $Call
            & $setScenario $World.State.Items[$ItemId] $World $jobName
            $counter.Reads = 0
            $World.State.Items[$ItemId]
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

function Add-TfFault {
    <#
    .SYNOPSIS
        Makes the next -Times requests of a method whose path matches the pattern fail as the wrapper reports a failed request: with the status, or with no status
        ($null: a transport failure, the typed error Asr.NoResponse).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([void])]
    param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Pattern, [AllowNull()][object]$Status, [int]$Times = 1000)

    $World.State.Faults.Add(@{ Method = $Method; Pattern = $Pattern; Status = $Status; Remaining = $Times })
}

function Add-TfItem {
    <#
    .SYNOPSIS
        Adds a copy of the first item of the world under another name (the id, the name and the friendly name change; the details are the same), and returns its id.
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
    $copy.properties.friendlyName = $Name
    $World.State.Items[$id] = $copy
    $id
}

function ConvertTo-TfCallPattern {
    <#
    .SYNOPSIS
        A recorded path as the pathPattern of callset.json: the subscription, group, vault, fabric, container, item and job of the path become the placeholders that the
        file uses, the machine of a tags merge is {item}, and the Resource Graph path stays as it is.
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
    $text = [regex]::Replace($text, '/replicationJobs/[^/]+', '/replicationJobs/{job}', $options)
    $text = [regex]::Replace($text, '\A/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\.Compute/virtualMachines/[^/]+', '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.Compute/virtualMachines/{item}', $options)
    $text
}

function Get-TfCallSetText {
    <#
    .SYNOPSIS
        The distinct lines "METHOD pathPattern" of recorded calls (-Call) or of the rows of callset.json (-Row), in ordinal order, so that two call sets compare as lists.
    #>
    [CmdletBinding()]
    param([AllowNull()][object[]]$Call, [AllowNull()][object[]]$Row)

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @($Call)) { if ($null -ne $entry) { $lines.Add($entry.Method + ' ' + (ConvertTo-TfCallPattern -Path $entry.Path)) } }
    foreach ($entry in @($Row)) { if ($null -ne $entry) { $lines.Add($entry.method + ' ' + $entry.pathPattern) } }
    [string[]]$distinct = @($lines | Select-Object -Unique)
    [System.Array]::Sort($distinct, [System.StringComparer]::Ordinal)
    $distinct
}
