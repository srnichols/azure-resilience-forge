#Requires -Version 7.4

# Test support of the unit tests that run over AsrReplication.psm1: a stateful fake of the Site Recovery service behind a mock of Invoke-ScanAzRest, a fake clock, and builders of items and jobs. Dot-source it from a test file in BeforeAll; it defines functions only and nothing runs when it is loaded.
#
#   Get-AsrTestId                  the ids that the tests share, made from placeholders that are not real names.
#   New-AsrTestContext             a stage context with the members that the module reads (RunId, SubscriptionId, SourceCellRg, ArtifactsDir, an optional DeadlineUtc) and TwinRg.
#   New-AsrFakeClock               a clock whose sleep advances it; it throws when a loop never sleeps or never ends (so a mutant cannot hang a run).
#   Install-AsrFakeClock           mocks Get-AsrNow and Start-AsrSleep in the module as that one clock.
#   New-AsrWrapperError            the ErrorRecord that Invoke-ScanAzRest throws for a failed request (ScanAzRestFailed with a status and a service code).
#   New-AsrWorld                   a fake service with one replicated item, its recovery points and its jobs; Install-AsrWorld puts it behind Invoke-ScanAzRest, Add-AsrFakeRoute puts the route of a test in front of its routes and Get-AsrWorldCall lists the calls that it saw.
#   New-AsrItemBody                the body of one replicated item as the service answers it, built from the state of a world.
#   Get-AsrRecoveryPointNameCase   the good and the bad names of a recovery point, for the tests of the start functions.
#   Get-AsrRunTagTargetCase        the good and the bad resource ids of a tags merge, for the tests of Set-AsrRunTags.
#   Get-AsrSourceEscape            the ways out of a source file that a deny-list of command names does not see, as lines of text, for the tests that read the source of the code.
#   Get-AsrSourceEscapeCase        the made-up snippets that the tests of Get-AsrSourceEscape use: functions that nothing calls and that hold a way out (Flagged), and snippets of what the real files do (Clean), as hashtables of Id, Name and Text.
#
# The fake answers through ConvertTo-Json and ConvertFrom-Json, as the real wrapper does, so a time arrives as a [datetime] and a one-item list as a list.
# A call that no route answers throws, so nothing falls through to a real command.

Set-StrictMode -Version Latest

function Get-AsrTestId {
    <#
    .SYNOPSIS
        The ids that the tests share, made from placeholders that are not real names. A kind is one of subscription, vault, fabric, container, item,
        migrationItem, job, recovery-group.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Kind)

    $subscription = '00000000-0000-0000-0000-000000000003'
    $vault = "/subscriptions/$subscription/resourceGroups/rg-vault-test/providers/Microsoft.RecoveryServices/vaults/rsv-test-01"
    $container = "$vault/replicationFabrics/asr-fabric-west/replicationProtectionContainers/asr-container-west"
    switch ($Kind) {
        'subscription' { $subscription }
        'vault' { $vault }
        'container' { $container }
        'item' { "$container/replicationProtectedItems/vm-app-01" }
        'item2' { "$container/replicationProtectedItems/vm-app-02" }
        'migrationItem' { "$container/replicationMigrationItems/vm-mig-01" }
        'job' { '00000000-0000-0000-0000-000000000001' }
        'job2' { '00000000-0000-0000-0000-000000000008' }
        'recovery-group' { "/subscriptions/$subscription/resourceGroups/rg-dr-test" }
        'source-machine' { "/subscriptions/$subscription/resourceGroups/rg-src-test/providers/Microsoft.Compute/virtualMachines/vm-app-01" }
        'network' { "/subscriptions/$subscription/resourceGroups/rg-twin-test/providers/Microsoft.Network/virtualNetworks/vnet-twin-test" }
        'machine' { "/subscriptions/$subscription/resourceGroups/rg-dr-test/providers/Microsoft.Compute/virtualMachines/vm-app-01-test" }
        default { throw "unknown test id kind: $Kind" }
    }
}

function New-AsrTestContext {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$ArtifactsDir = '', [Nullable[datetime]]$DeadlineUtc, [string]$RunId = 'drill-test-1')

    $context = [ordered]@{ RunId = $RunId; SubscriptionId = (Get-AsrTestId -Kind 'subscription'); SourceCellRg = 'rg-src-test'; TwinRg = 'rg-twin-test'; ArtifactsDir = $ArtifactsDir }
    if ($null -ne $DeadlineUtc) { $context['DeadlineUtc'] = $DeadlineUtc }
    [pscustomobject]$context
}

function New-AsrFakeClock {
    <#
    .SYNOPSIS
        A fake clock: Now (UTC), the sleeps it was asked for, and the number of reads. MaxReads and MaxSleeps make it throw, so that a mutant of a wait loop
        that never sleeps or never ends fails a test and cannot hang the run.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([datetime]$Start = [datetime]::new(2026, 11, 7, 12, 0, 0, [System.DateTimeKind]::Utc), [int]$MaxReads = 5000, [int]$MaxSleeps = 2000)

    [pscustomobject]@{ Start = $Start; Now = $Start; Sleeps = [System.Collections.Generic.List[double]]::new(); Reads = 0; MaxReads = $MaxReads; MaxSleeps = $MaxSleeps }
}

function Install-AsrFakeClock {
    <#
    .SYNOPSIS
        Mocks Get-AsrNow and Start-AsrSleep in AsrReplication as one clock: the sleep advances it, the read never does.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Clock)

    # A closure does not see the parameter variables of the mocked command: the sleep declares its one parameter.
    $fake = $Clock
    Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({
            $fake.Reads++
            if ($fake.Reads -gt $fake.MaxReads) { throw 'the fake clock was read too often: a loop that never sleeps' }
            $fake.Now
        }.GetNewClosure())
    Mock -CommandName Start-AsrSleep -ModuleName AsrReplication -MockWith ({
            param($Seconds)
            $fake.Sleeps.Add([double]$Seconds)
            if ($fake.Sleeps.Count -gt $fake.MaxSleeps) { throw 'the fake clock slept too often: a loop that never ends' }
            $fake.Now = $fake.Now.AddSeconds([double]$Seconds)
        }.GetNewClosure())
}

function New-AsrWrapperError {
    <#
    .SYNOPSIS
        The ErrorRecord that Invoke-ScanAzRest throws for a failed request: a ScanAzRestFailed with the exit code, the status, the service code and a message
        that carries a marker of a response body, so that a test can see that no body reaches a typed error.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([AllowNull()][object]$Status, [string]$Code = 'ServiceFailure', [string]$Message = 'az rest failed: body-marker-that-must-not-travel')

    $statusValue = $(if ($null -eq $Status) { $null } else { [int]$Status })
    $exception = [ScanAzRestFailed]::new(1, $statusValue, $Code, [string[]]@(), $Message)
    [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function ConvertTo-AsrAnswer {
    # What the real wrapper hands back: the JSON text parsed, so a time is a [datetime] and an empty answer is $null.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 20 -Compress)
}

function New-AsrItemBody {
    <#
    .SYNOPSIS
        The body of one replicated item as the service answers it, built from the state of a world (see New-AsrWorld).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][hashtable]$State, [Parameter(Mandatory)][string]$Id)

    $name = $Id.Substring($Id.LastIndexOf('/') + 1)
    $details = [ordered]@{ instanceType = $State.InstanceType }
    if ($State.ContainsKey('Details')) { foreach ($key in $State.Details.Keys) { $details[$key] = $State.Details[$key] } }
    $scenario = [ordered]@{ scenarioName = $State.ScenarioName; jobId = $State.JobId; startTime = $State.ScenarioStart }
    @{
        id         = $Id
        name       = $name
        type       = 'Microsoft.RecoveryServices/vaults/replicationFabrics/replicationProtectionContainers/replicationProtectedItems'
        properties = [ordered]@{
            friendlyName         = $name
            protectionState      = $State.ProtectionState
            replicationHealth    = $State.Health
            testFailoverState    = $State.TestFailoverState
            allowedOperations    = @($State.Operations)
            activeLocation       = 'Primary'
            currentScenario      = $scenario
            providerSpecificDetails = $details
        }
    }
}

function New-AsrWorld {
    <#
    .SYNOPSIS
        A fake Site Recovery service with one replicated item (an Azure-to-Azure item by default), its recovery points and its jobs.

    .DESCRIPTION
        State is the mutable truth that the routes render: Health, ProtectionState, TestFailoverState, Operations, ScenarioName, JobId, ScenarioStart,
        InstanceType, Details (members of the provider-specific details), Points (a list of recovery point bodies, latest first), Jobs (a hashtable of job
        name to job body, or a script block that returns one), Pages (a list of pages of the item list, each {Items, Next}) and OnItemRead (a script block that
        runs before every read of the item that follows a POST, with the state and the number of reads since the last POST, so a test can make the scenario show
        up after N reads or make a read fail), PostCount (the POSTs seen). The routes: GET the item (and the item list),
        GET the recovery points, GET a job, POST of the four actions (recorded, and answered with the item or with nothing), PATCH of the tags (recorded).
        Add-AsrFakeRoute puts a route of a test in front of these.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()

    $state = @{
        Health            = 'Normal'
        ProtectionState   = 'Protected'
        TestFailoverState = 'None'
        Operations        = @('TestFailover')
        ScenarioName      = 'None'
        JobId             = $null
        ScenarioStart     = '1753-01-01T00:00:00Z'
        InstanceType      = 'A2A'
        Details           = @{
            rpoInSeconds                   = 30
            lastRpoCalculatedTime          = '2026-11-07T11:59:30Z'
            lastHeartbeat                  = '2026-11-07T11:59:55Z'
            recoveryAzureResourceGroupId   = (Get-AsrTestId -Kind 'recovery-group')
            recoveryFabricLocation         = 'eastus'
            selectedRecoveryAzureNetworkId = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-dr-test/providers/Microsoft.Network/virtualNetworks/vnet-dr-test'
            fabricObjectId                 = (Get-AsrTestId -Kind 'source-machine')
            tfoAzureVMName                 = 'vm-app-01-test'
        }
        Points            = @()
        Jobs              = @{}
        Pages             = $null
        OnItemRead        = $null
        ItemReads         = 0
        PostCount         = 0
        ItemId            = (Get-AsrTestId -Kind 'item')
    }
    # A closure does not see the functions of the file that made it: the three that the routes call are captured as values.
    $itemBody = ${function:New-AsrItemBody}
    $wrapperError = ${function:New-AsrWrapperError}
    $testId = ${function:Get-AsrTestId}
    $world = [pscustomobject]@{ State = $state; Calls = [System.Collections.Generic.List[object]]::new(); Route = [System.Collections.Generic.List[object]]::new(); Phase = 'restore' }
    $add = { param([string]$Method, [string]$Pattern, [scriptblock]$Reply) $world.Route.Add([pscustomobject]@{ Method = $Method; Regex = [regex]::new($Pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant); Reply = $Reply; Hits = 0 }) }
    & $add 'GET' '/replicationProtectedItems$' ({
            param($Call)
            if ($null -ne $state.Pages) {
                $token = $null
                if ($null -ne $Call.UriParameter -and $Call.UriParameter.ContainsKey('$skiptoken')) { $token = [string]$Call.UriParameter['$skiptoken'] }
                $index = $(if ($null -eq $token) { 0 } else { [int]$token })
                $page = $state.Pages[$index]
                $answer = @{ value = @($page.Items) }
                if ($null -ne $page.Next) { $answer['nextLink'] = $page.Next }
                return $answer
            }
            @{ value = @((& $itemBody -State $state -Id $state.ItemId)) }
        }.GetNewClosure())
    & $add 'GET' '/replicationProtectedItems/[^/]+$' ({
            $state.ItemReads++
            if ($state.PostCount -gt 0 -and $null -ne $state.OnItemRead) { & $state.OnItemRead $state $state.ItemReads }
            & $itemBody -State $state -Id $state.ItemId
        }.GetNewClosure())
    & $add 'GET' '/replicationMigrationItems/[^/]+$' ({
            $state.ItemReads++
            if ($state.PostCount -gt 0 -and $null -ne $state.OnItemRead) { & $state.OnItemRead $state $state.ItemReads }
            $body = & $itemBody -State $state -Id (& $testId -Kind 'migrationItem')
            $body.properties.Remove('providerSpecificDetails')
            $body
        }.GetNewClosure())
    & $add 'GET' '/recoveryPoints$' ({ @{ value = @($state.Points) } }.GetNewClosure())
    & $add 'GET' '/replicationJobs/[^/]+$' ({
            param($Call)
            $name = $Call.Path.Substring($Call.Path.LastIndexOf('/') + 1)
            if (-not $state.Jobs.ContainsKey($name)) { throw (& $wrapperError -Status 404 -Code 'ResourceNotFound') }
            $job = $state.Jobs[$name]
            if ($job -is [scriptblock]) { & $job $state } else { $job }
        }.GetNewClosure())
    & $add 'POST' '/(?:testFailover|testFailoverCleanup|testMigrate|testMigrateCleanup)$' ({ $state.ItemReads = 0; $state.PostCount++; $null }.GetNewClosure())
    & $add 'PATCH' '/providers/Microsoft\.Resources/tags/default$' ({ @{ properties = @{ tags = @{} } } }.GetNewClosure())
    $world
}

function Add-AsrFakeRoute {
    <#
    .SYNOPSIS
        Puts a route in front of the routes of a world (the first route that matches answers, so a later call wins). The reply gets the call
        {Phase, Method, Uri, Path, ApiVersion, Body, UriParameter} and returns the body, or throws the error of a failed request.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$World, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Pattern, [Parameter(Mandatory)][scriptblock]$Reply)

    $World.Route.Insert(0, [pscustomobject]@{ Method = $Method; Regex = [regex]::new($Pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant); Reply = $Reply; Hits = 0 })
}

function Invoke-AsrWorldRequest {
    # One request as the world answers it: it is recorded first, and a request that no route answers throws. BoundKey holds the names of the parameters that the module passed to
    # Invoke-ScanAzRest (the contract at the door of the wrapper: Context, Method, Uri and a Body or a UriParameter where there is one) and Extra anything that the mock could not bind.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$World, [string]$Method, [string]$Uri, [object]$Body, [object]$UriParameter, [string[]]$BoundKey = @(), [object[]]$Extra = @())

    $relative = $(if ($Uri.StartsWith('https://management.azure.com', [System.StringComparison]::Ordinal)) { $Uri.Substring('https://management.azure.com'.Length) } else { $Uri })
    $queryAt = $relative.IndexOf('?', [System.StringComparison]::Ordinal)
    $path = $(if ($queryAt -ge 0) { $relative.Substring(0, $queryAt) } else { $relative })
    $query = $(if ($queryAt -ge 0) { $relative.Substring($queryAt + 1) } else { '' })
    $version = [regex]::Match($query, '\Aapi-version=(?<v>[0-9]{4}-[0-9]{2}-[0-9]{2})\z')
    $call = [pscustomobject]@{ Phase = $World.Phase; Method = $Method; Uri = $Uri; Path = $path; Query = $query; ApiVersion = $(if ($version.Success) { $version.Groups['v'].Value } else { '' }); Body = $Body; UriParameter = $UriParameter; BoundKey = @($BoundKey); Extra = @($Extra) }
    $World.Calls.Add($call)
    foreach ($route in $World.Route) {
        if (-not [string]::Equals($route.Method, $Method, [System.StringComparison]::Ordinal) -or -not $route.Regex.IsMatch($path)) { continue }
        $route.Hits++
        return (ConvertTo-AsrAnswer -Value (& $route.Reply $call))
    }
    throw "unmocked call: $Method $path"
}

function Install-AsrWorld {
    <#
    .SYNOPSIS
        Puts a world behind Invoke-ScanAzRest in AsrReplication: a default Mock that throws, then the Mock that the world answers through.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$World)

    $dispatch = (Get-Command -Name Invoke-AsrWorldRequest -CommandType Function).ScriptBlock
    $target = $World
    # A closure does not see the parameter variables of the mocked command, so the body declares the ones that it reads; the others arrive in $args.
    Mock -CommandName Invoke-ScanAzRest -ModuleName AsrReplication -MockWith ({
            param($Context, $Uri, $Method, $Body, $UriParameter)
            & $dispatch $target $Method $Uri $Body $UriParameter @($PSBoundParameters.Keys) @($args)
        }.GetNewClosure())
}

function Get-AsrWorldCall {
    # The calls of a world that match a method and a path pattern.
    [CmdletBinding()]
    [OutputType([object[]])]
    param([Parameter(Mandatory)][pscustomobject]$World, [string]$Method = '*', [string]$Pattern = '.')

    @($World.Calls | Where-Object { ([string]::Equals($Method, '*', [System.StringComparison]::Ordinal) -or [string]::Equals($_.Method, $Method, [System.StringComparison]::Ordinal)) -and $_.Path -match $Pattern })
}

function Get-AsrRecoveryPointNameCase {
    <#
    .SYNOPSIS
        The names of a recovery point that the tests of Assert-AsrRecoveryPointOfItem use. Bad: a name after <item>/recoveryPoints/ that the module must refuse
        (a dot segment, a slash, an escape, a space, a character that is no part of the token class, a query string, a name of 261 characters). Good: a name that it sends.
        Each case is a hashtable of Label and Name; -ForEach reads it at discovery.
    #>
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param([Parameter(Mandatory)][ValidateSet('Bad', 'Good')][string]$Kind)

    $zeroWidth = [string][char]0x200B
    $softHyphen = [string][char]0x00AD
    if ([string]::Equals($Kind, 'Good', [System.StringComparison]::Ordinal)) {
        return @(
            @{ Label = 'a short name'; Name = 'rp-5' }
            @{ Label = 'a GUID'; Name = '00000000-0000-0000-0000-000000000001' }
            @{ Label = 'dots, underscores, semicolons and hyphens'; Name = 'a.b_c;d-e' }
            @{ Label = 'three dots (a name, not a dot segment)'; Name = '...' }
            @{ Label = 'a name that starts with a dot'; Name = '.rp' }
            @{ Label = 'a name of 260 characters'; Name = ('a' * 260) }
        )
    }
    @(
        @{ Label = 'a dot segment (..)'; Name = '..' }
        @{ Label = 'a dot segment (.)'; Name = '.' }
        @{ Label = 'a climb to another vault by dot segments'; Name = '../../../../../../../../subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-other/providers/Microsoft.RecoveryServices/vaults/rsv-other/replicationFabrics/f/replicationProtectionContainers/c/replicationProtectedItems/i/recoveryPoints/x' }
        @{ Label = 'a name with a slash'; Name = 'rp/5' }
        @{ Label = 'a name with a trailing slash'; Name = 'rp-5/' }
        @{ Label = 'a name with a backslash'; Name = 'rp\5' }
        @{ Label = 'a percent-encoded dot segment (%2e%2e)'; Name = '%2e%2e' }
        @{ Label = 'a percent-encoded slash'; Name = 'rp%2F5' }
        @{ Label = 'a space'; Name = 'rp 5' }
        @{ Label = 'a zero-width space (U+200B)'; Name = ('rp' + $zeroWidth) }
        @{ Label = 'a soft hyphen (U+00AD)'; Name = ('rp' + $softHyphen + '5') }
        @{ Label = 'a query string'; Name = 'rp-5?api-version=2026-07-01' }
        @{ Label = 'a fragment'; Name = 'rp-5#x' }
        @{ Label = 'a letter outside ASCII (U+00E9)'; Name = ('rp-' + [char]0x00E9) }
        @{ Label = 'a tab'; Name = "rp`t5" }
        @{ Label = 'a name of 261 characters'; Name = ('a' * 261) }
    )
}

function Get-AsrRunTagTargetCase {
    <#
    .SYNOPSIS
        The resource ids that the tests of Set-AsrRunTags use. Bad: an id that the tags merge must refuse, each differing from a good id in one thing (a type, a child
        resource, a second provider, another subscription, the source CELL group, a letter that only looks like one). Good: an id that it accepts. Each case is a hashtable of
        Label and Id; -ForEach reads it at discovery. The context of New-AsrTestContext is the one of the test subscription, source CELL group rg-src-test and twin group rg-twin-test.
    #>
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param([Parameter(Mandatory)][ValidateSet('Bad', 'Good')][string]$Kind)

    $subscription = Get-AsrTestId -Kind 'subscription'
    $group = "/subscriptions/$subscription/resourceGroups/rg-dr-test"
    $machine = Get-AsrTestId -Kind 'machine'
    if ([string]::Equals($Kind, 'Good', [System.StringComparison]::Ordinal)) {
        return @(
            @{ Label = 'a machine'; Id = $machine }
            @{ Label = 'a network interface'; Id = "$group/providers/Microsoft.Network/networkInterfaces/nic-1" }
            @{ Label = 'a disk'; Id = "$group/providers/Microsoft.Compute/disks/disk_1" }
            @{ Label = 'a machine with the type words in upper case'; Id = "$group/providers/MICROSOFT.COMPUTE/VIRTUALMACHINES/vm-app-01-test" }
            @{ Label = 'a machine in the twin group (the twin group is no part of the rule)'; Id = "/subscriptions/$subscription/resourceGroups/rg-twin-test/providers/Microsoft.Compute/virtualMachines/vm-twin-01" }
            @{ Label = 'a disk in a group with the letters of the source CELL group in a longer name'; Id = "/subscriptions/$subscription/resourceGroups/rg-src-test-2/providers/Microsoft.Compute/disks/disk-2" }
        )
    }
    @(
        @{ Label = 'a replicated item'; Id = (Get-AsrTestId -Kind 'item') }
        @{ Label = 'a replication container'; Id = (Get-AsrTestId -Kind 'container') }
        @{ Label = 'a vault'; Id = (Get-AsrTestId -Kind 'vault') }
        @{ Label = 'a replication job'; Id = ((Get-AsrTestId -Kind 'vault') + '/replicationJobs/' + (Get-AsrTestId -Kind 'job')) }
        @{ Label = 'a virtual network'; Id = (Get-AsrTestId -Kind 'network') }
        @{ Label = 'a subnet (a child of a virtual network)'; Id = ((Get-AsrTestId -Kind 'network') + '/subnets/default') }
        @{ Label = 'a storage account'; Id = "$group/providers/Microsoft.Storage/storageAccounts/stdrtest01" }
        @{ Label = 'a Key Vault'; Id = "$group/providers/Microsoft.KeyVault/vaults/kv-dr-test" }
        @{ Label = 'a snapshot (another type of the namespace of a machine)'; Id = "$group/providers/Microsoft.Compute/snapshots/snap-1" }
        @{ Label = 'a machine scale set (its type word starts like a machine)'; Id = "$group/providers/Microsoft.Compute/virtualMachineScaleSets/vmss-1" }
        @{ Label = 'a type word of a machine in another namespace'; Id = "$group/providers/Microsoft.Network/virtualMachines/vm-app-01-test" }
        @{ Label = 'a type word of a network interface in the namespace of a machine'; Id = "$group/providers/Microsoft.Compute/networkInterfaces/nic-1" }
        @{ Label = 'an extension of a machine (a child resource)'; Id = ($machine + '/extensions/ext-1') }
        @{ Label = 'a machine with a second provider segment (a disk)'; Id = ($machine + '/providers/Microsoft.Compute/disks/disk-1') }
        @{ Label = 'the tags path of a machine'; Id = ($machine + '/providers/Microsoft.Resources/tags/default') }
        @{ Label = 'a machine of another subscription'; Id = '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-dr-test/providers/Microsoft.Compute/virtualMachines/vm-app-01-test' }
        @{ Label = 'a machine in the source CELL group'; Id = (Get-AsrTestId -Kind 'source-machine') }
        @{ Label = 'a machine in the source CELL group in upper case'; Id = "/subscriptions/$subscription/resourceGroups/RG-SRC-TEST/providers/Microsoft.Compute/virtualMachines/vm-app-01" }
        @{ Label = 'a type word with a Kelvin sign (networkInterfaces)'; Id = ("$group/providers/Microsoft.Network/networ" + [char]0x212A + 'Interfaces/nic-1') }
        @{ Label = 'a type word with a zero-width space (virtualMachines)'; Id = ("$group/providers/Microsoft.Compute/virtualMachines" + [char]0x200B + '/vm-app-01-test') }
        @{ Label = 'a machine named with a dot segment'; Id = "$group/providers/Microsoft.Compute/virtualMachines/.." }
        @{ Label = 'a machine named with a space'; Id = "$group/providers/Microsoft.Compute/virtualMachines/vm 1" }
    )
}

function Test-AsrScriptBlockOnly {
    <#
    .SYNOPSIS
        Whether every assignment to a variable inside a scope is a script block (with -Table: a hashtable whose values are script blocks), and there is at least one. A variable that
        names a command is allowed only then.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Scope, [Parameter(Mandatory)][string]$Name, [switch]$Table)

    $assignments = @($Scope.FindAll({ param($node) $node -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true) | Where-Object { $_.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and [string]::Equals($_.Left.VariablePath.UserPath, $Name, [System.StringComparison]::OrdinalIgnoreCase) })
    if ($assignments.Count -eq 0) { return $false }
    foreach ($assignment in $assignments) {
        $expression = $(if ($assignment.Right -is [System.Management.Automation.Language.CommandExpressionAst]) { $assignment.Right.Expression } else { $null })
        if (-not $Table) {
            if ($expression -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst]) { return $false }
            continue
        }
        if ($expression -is [System.Management.Automation.Language.ConvertExpressionAst]) { $expression = $expression.Child }
        if ($expression -isnot [System.Management.Automation.Language.HashtableAst]) { return $false }
        foreach ($pair in $expression.KeyValuePairs) {
            $value = $pair.Item2
            $inner = $(if ($value -is [System.Management.Automation.Language.PipelineAst] -and @($value.PipelineElements).Count -eq 1 -and $value.PipelineElements[0] -is [System.Management.Automation.Language.CommandExpressionAst]) { $value.PipelineElements[0].Expression } else { $null })
            if ($inner -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst]) { return $false }
        }
    }
    $true
}

function Get-AsrSourceEscape {
    <#
    .SYNOPSIS
        The ways out of a source file that a deny-list of command names does not see, as lines of text, in EVERY function of the file, called or not.

    .DESCRIPTION
        An allow-list: a .NET type of the network, of processes or of reflection (System.Net, System.Diagnostics.Process, HttpClient, WebClient, WebRequest, Socket, Activator, Type by a
        text); GetType with an argument; New-Object, Invoke-Expression, iex, Start-Process, Start-Job, Start-ThreadJob, Invoke-Command, Invoke-Item, the CIM and WMI methods, a remote session, a
        command that fetches from the network by name, az and its shims; Add-Type unless it is the one definition of a constant C# source that names none of those types; a call operator or
        a dot-source whose command is not a constant name (a variable that is only ever a script block, an element of a table of script blocks, or one of the dot-sources that the caller
        lists); and two string constants added to each other (a word of a write action built from its parts). The names of the commands that reach Azure are checked by the callers.

    .PARAMETER Tree
        The syntax tree of the file.

    .PARAMETER AllowedDotSource
        The exact text of the dot-sources that the file may make.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][System.Management.Automation.Language.Ast]$Tree, [string[]]$AllowedDotSource = @())

    $found = [System.Collections.Generic.List[string]]::new()
    $typePattern = '(?i)(?:^|\.)Net\b|Diagnostics\.Process|(?:^|\.)Reflection\b|InteropServices|Win32|HttpClient|WebClient|WebRequest|Socket|Activator'
    $sourcePattern = '(?i)System\.Net|Diagnostics\.Process|Reflection|InteropServices|Win32|HttpClient|WebClient|WebRequest|Socket|Activator|DllImport|Process\.Start|Invoke-Expression'
    $forbidden = @(
        'New-Object', 'Invoke-Expression', 'iex', 'Start-Process', 'Start-Job', 'Start-ThreadJob', 'Invoke-Command', 'icm', 'Invoke-Item', 'ii', 'Invoke-WmiMethod', 'Invoke-CimMethod', 'New-PSSession', 'Enter-PSSession'
        'Invoke-RestMethod', 'irm', 'Invoke-WebRequest', 'iwr', 'curl', 'wget', 'az', 'az.cmd', 'az.exe', 'Start-BitsTransfer', 'Connect-AzAccount', 'Invoke-AzRestMethod', 'Invoke-ScanAzGraph', 'Invoke-ScanLogQuery'
    )
    $plusOfConstants = {
        param($node)
        $isText = { param($part) $part -is [System.Management.Automation.Language.StringConstantExpressionAst] }
        $node -is [System.Management.Automation.Language.BinaryExpressionAst] -and $node.Operator -eq [System.Management.Automation.Language.TokenKind]::Plus -and (& $isText $node.Right) -and (
            (& $isText $node.Left) -or ($node.Left -is [System.Management.Automation.Language.BinaryExpressionAst] -and $node.Left.Operator -eq [System.Management.Automation.Language.TokenKind]::Plus -and (& $isText $node.Left.Right)))
    }
    foreach ($node in @($Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.TypeExpressionAst] -or $n -is [System.Management.Automation.Language.TypeConstraintAst] }, $true))) {
        if ([regex]::IsMatch($node.TypeName.FullName, $typePattern)) { $found.Add(('line {0}: the type [{1}]' -f $node.Extent.StartLineNumber, $node.TypeName.FullName)) }
    }
    # A type that a text names: [type]'...' and '...' -as [type]. It is allowed only for a constant text that names none of the types above (the guard of the one Add-Type).
    $isTypeWord = { param($part) ($part -is [System.Management.Automation.Language.TypeExpressionAst] -or $part -is [System.Management.Automation.Language.TypeConstraintAst]) -and [regex]::IsMatch($part.TypeName.FullName, '(?i)\A(?:System\.)?Type\z') }
    foreach ($node in @($Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.ConvertExpressionAst] -or $n -is [System.Management.Automation.Language.BinaryExpressionAst] }, $true))) {
        $named = $null
        if ($node -is [System.Management.Automation.Language.ConvertExpressionAst] -and (& $isTypeWord $node.Type)) { $named = $node.Child }
        elseif ($node -is [System.Management.Automation.Language.BinaryExpressionAst] -and ($node.Operator -eq [System.Management.Automation.Language.TokenKind]::As -or $node.Operator -eq [System.Management.Automation.Language.TokenKind]::Is) -and (& $isTypeWord $node.Right)) { $named = $node.Left }
        else { continue }
        if ($named -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or [regex]::IsMatch($named.Value, $sourcePattern)) { $found.Add(('line {0}: a type that a text names' -f $node.Extent.StartLineNumber)) }
    }
    foreach ($node in @($Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true))) {
        if ([string]::Equals($node.Member.Extent.Text, 'GetType', [System.StringComparison]::Ordinal) -and $null -ne $node.Arguments -and $node.Arguments.Count -gt 0) { $found.Add(('line {0}: GetType with an argument' -f $node.Extent.StartLineNumber)) }
    }
    foreach ($node in @($Tree.FindAll($plusOfConstants, $true))) { $found.Add(('line {0}: two string constants added to each other' -f $node.Extent.StartLineNumber)) }
    $addType = 0
    foreach ($command in @($Tree.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))) {
        $name = $command.GetCommandName()
        $line = $command.Extent.StartLineNumber
        if ($null -ne $name) {
            foreach ($word in $forbidden) { if ([string]::Equals($name, $word, [System.StringComparison]::OrdinalIgnoreCase)) { $found.Add(('line {0}: the command {1}' -f $line, $name)) } }
            if ([string]::Equals($name, 'Add-Type', [System.StringComparison]::OrdinalIgnoreCase)) {
                $addType++
                $definition = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $_.StringConstantType -ne [System.Management.Automation.Language.StringConstantType]::BareWord })
                if ($addType -gt 1 -or $definition.Count -ne 1 -or [regex]::IsMatch($definition[0].Value, $sourcePattern)) { $found.Add(('line {0}: Add-Type that is not the one definition of a constant source' -f $line)) }
            }
            continue
        }
        $target = $command.CommandElements[0]
        $scope = $Tree
        $global = $false
        for ($parent = $command.Parent; $null -ne $parent; $parent = $parent.Parent) {
            if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) { $scope = $parent; break }
        }
        $allowed = $false
        if ($target -is [System.Management.Automation.Language.VariableExpressionAst]) {
            $path = $target.VariablePath.UserPath
            $global = $path.StartsWith('script:', [System.StringComparison]::OrdinalIgnoreCase) -or $path.StartsWith('global:', [System.StringComparison]::OrdinalIgnoreCase)
            $allowed = Test-AsrScriptBlockOnly -Scope $(if ($global) { $Tree } else { $scope }) -Name $path
        }
        elseif ($target -is [System.Management.Automation.Language.IndexExpressionAst] -and $target.Target -is [System.Management.Automation.Language.VariableExpressionAst]) {
            $path = $target.Target.VariablePath.UserPath
            $global = $path.StartsWith('script:', [System.StringComparison]::OrdinalIgnoreCase) -or $path.StartsWith('global:', [System.StringComparison]::OrdinalIgnoreCase)
            $allowed = Test-AsrScriptBlockOnly -Scope $(if ($global) { $Tree } else { $scope }) -Name $path -Table
        }
        elseif ($command.InvocationOperator -eq [System.Management.Automation.Language.TokenKind]::Dot) {
            foreach ($text in $AllowedDotSource) { if ([string]::Equals($target.Extent.Text, $text, [System.StringComparison]::Ordinal)) { $allowed = $true } }
        }
        if (-not $allowed) { $found.Add(('line {0}: a command that is not named by a constant: {1}' -f $line, ($command.Extent.Text -replace '\s+', ' '))) }
    }
    $found.ToArray()
}

function Get-AsrSourceEscapeCase {
    <#
    .SYNOPSIS
        The made-up snippets that the tests of Get-AsrSourceEscape use: Flagged are functions that nothing calls and that hold a way out (a raw .NET HTTP client, a call
        that a variable or an expression names, a process, reflection, an Add-Type that is not a constant definition, a write verb built from two constants); Clean are snippets of what
        the real files do. Each case is a hashtable of Id, Name and Text.
    #>
    [CmdletBinding()]
    [OutputType([hashtable[]])]
    param([Parameter(Mandatory)][ValidateSet('Flagged', 'Clean')][string]$Kind)

    if ([string]::Equals($Kind, 'Clean', [System.StringComparison]::Ordinal)) {
        return @(
            @{ Id = 'C1'; Name = 'a script block that a variable holds, called with the call operator'; Text = 'function Get-X { $accepts = { param($t) $t }; & $accepts ''a'' }' }
            @{ Id = 'C2'; Name = 'a table of script blocks, one of which is called'; Text = '$runners = [ordered]@{ a = { Get-A }; b = { Get-B } }; & $runners[$topic]' }
            @{ Id = 'C3'; Name = 'a script block of the script scope that a function calls'; Text = '$script:Literal = { param($t) $t }; function Get-X { & $script:Literal ''a'' }' }
            @{ Id = 'C4'; Name = 'the one dot-source that the file may make'; Text = '. (Join-Path $PSScriptRoot ''_common.ps1'')' }
            @{ Id = 'C5'; Name = 'a call that names a command by a constant'; Text = 'function Get-X { Invoke-ScanAzRest -Method GET -Uri ''https://x'' }' }
            @{ Id = 'C6'; Name = 'GetType() with no argument'; Text = 'function Get-X { $e.GetType().Name }' }
            @{ Id = 'C7'; Name = 'types of the .NET base library'; Text = 'function Get-X { [System.Uri]::TryCreate($u, [System.UriKind]::Absolute, [ref]$r) }' }
            @{ Id = 'C8'; Name = 'the one Add-Type of a constant source that holds a typed error'; Text = 'if (-not (''E'' -as [type])) { Add-Type -TypeDefinition @''' + "`n" + 'public class E : System.InvalidOperationException { public E(string m) : base(m) {} }' + "`n" + '''@ }' }
            @{ Id = 'C9'; Name = 'a constant and a variable added to each other'; Text = 'function Get-X { ''/'' + $a + ''/'' }' }
        )
    }
    @(
        @{ Id = 'net-type'; Name = 'a raw .NET HTTP client'; Text = 'function Invoke-ZSneaky { [System.Net.Http.HttpClient]::new().DeleteAsync(''https://management.azure.com/x'').Result }' }
        @{ Id = 'net-type'; Name = 'a web client by its short name'; Text = 'function Invoke-ZSneaky { [Net.WebClient]::new().DownloadString(''https://x'') }' }
        @{ Id = 'net-type'; Name = 'a web request that is created by hand'; Text = 'function Invoke-ZSneaky { [System.Net.WebRequest]::Create(''https://x'').GetResponse() }' }
        @{ Id = 'net-type'; Name = 'a socket'; Text = 'function Invoke-ZSneaky { [System.Net.Sockets.TcpClient]::new(''x'', 443) }' }
        @{ Id = 'net-type'; Name = 'a client that New-Object makes'; Text = 'function Invoke-ZSneaky { New-Object System.Net.WebClient }' }
        @{ Id = 'indirect-call'; Name = 'a helper that a variable names'; Text = 'function Invoke-ZSneaky { $helper = ''Invoke-ScanAzRest''; & $helper -Method DELETE -Uri ''https://x'' }' }
        @{ Id = 'indirect-call'; Name = 'a helper that a variable of a foreach names'; Text = 'function Invoke-ZSneaky { foreach ($name in @(''Invoke-ScanAzRest'')) { & $name -Method DELETE } }' }
        @{ Id = 'indirect-call'; Name = 'a command that a parameter names'; Text = 'function Invoke-ZSneaky { param([string]$Name) & $Name -Method DELETE }' }
        @{ Id = 'indirect-call'; Name = 'a command that a variable names, called with the dot operator'; Text = 'function Invoke-ZSneaky { $path = ''x.ps1''; . $path }' }
        @{ Id = 'indirect-call'; Name = 'a dot-source that the file may not make'; Text = '. (Join-Path $PSScriptRoot ''other.ps1'')' }
        @{ Id = 'indirect-call'; Name = 'a command that an expression names'; Text = 'function Invoke-ZSneaky { & (Get-Command ''Invoke-ScanAzRest'') -Method DELETE }' }
        @{ Id = 'indirect-call'; Name = 'a command that a member of an object names'; Text = 'function Invoke-ZSneaky { & $check.Run }' }
        @{ Id = 'indirect-call'; Name = 'a command that a string with a variable names'; Text = 'function Invoke-ZSneaky { $verb = ''Rest''; & "Invoke-ScanAz$verb" -Method DELETE }' }
        @{ Id = 'indirect-call'; Name = 'a variable that holds a script block and, elsewhere, a name'; Text = 'function Invoke-ZSneaky { $x = { 1 }; $x = ''Invoke-ScanAzRest''; & $x -Method DELETE }' }
        @{ Id = 'indirect-call'; Name = 'a table that holds a name and not only script blocks'; Text = '$runners = [ordered]@{ a = { Get-A }; b = ''Invoke-ScanAzRest'' }; & $runners[$topic]' }
        @{ Id = 'indirect-call'; Name = 'a script-scope variable that holds a name'; Text = '$script:Run = ''Invoke-ScanAzRest''; function Invoke-ZSneaky { & $script:Run -Method DELETE }' }
        @{ Id = 'process-or-reflection'; Name = 'a process started through .NET'; Text = 'function Invoke-ZSneaky { [System.Diagnostics.Process]::Start(''az'', ''rest --method delete --url https://x'') }' }
        @{ Id = 'process-or-reflection'; Name = 'a process by its short name'; Text = 'function Invoke-ZSneaky { [Diagnostics.Process]::Start(''az'') }' }
        @{ Id = 'process-or-reflection'; Name = 'an object made by the Activator'; Text = 'function Invoke-ZSneaky { [System.Activator]::CreateInstance([type]''X'') }' }
        @{ Id = 'process-or-reflection'; Name = 'a type that a string names'; Text = 'function Invoke-ZSneaky { [System.Type]::GetType(''System.Net.Http.HttpClient'') }' }
        @{ Id = 'process-or-reflection'; Name = 'GetType with an argument'; Text = 'function Invoke-ZSneaky { $x.GetType(''System.Net.Http.HttpClient'') }' }
        @{ Id = 'process-or-reflection'; Name = 'a type that is made from a text'; Text = 'function Invoke-ZSneaky { [type]''System.Net.Http.HttpClient'' }' }
        @{ Id = 'process-or-reflection'; Name = 'a type that a variable names'; Text = 'function Invoke-ZSneaky { $name -as [type] }' }
        @{ Id = 'process-or-reflection'; Name = 'a type that is made from a text with -as'; Text = 'function Invoke-ZSneaky { ''System.Net.Http.HttpClient'' -as [type] }' }
        @{ Id = 'process-or-reflection'; Name = 'an assembly that is loaded by reflection'; Text = 'function Invoke-ZSneaky { [System.Reflection.Assembly]::LoadFrom(''x.dll'') }' }
        @{ Id = 'code-or-program'; Name = 'Add-Type with a network source'; Text = 'function Invoke-ZSneaky { Add-Type -TypeDefinition ''public class X { System.Net.WebClient c; }'' }' }
        @{ Id = 'code-or-program'; Name = 'a second Add-Type'; Text = 'Add-Type -TypeDefinition ''public class A {}''; Add-Type -TypeDefinition ''public class B {}''' }
        @{ Id = 'code-or-program'; Name = 'Add-Type with a source that a variable holds'; Text = 'function Invoke-ZSneaky { Add-Type -TypeDefinition $source }' }
        @{ Id = 'code-or-program'; Name = 'Invoke-Expression'; Text = 'function Invoke-ZSneaky { Invoke-Expression $text }' }
        @{ Id = 'code-or-program'; Name = 'iex'; Text = 'function Invoke-ZSneaky { iex $text }' }
        @{ Id = 'code-or-program'; Name = 'a process started by Start-Process'; Text = 'function Invoke-ZSneaky { Start-Process az -ArgumentList ''rest'' }' }
        @{ Id = 'code-or-program'; Name = 'az itself'; Text = 'function Invoke-ZSneaky { az rest --method delete --url https://x }' }
        @{ Id = 'built-from-parts'; Name = 'a write verb built from two constants'; Text = 'function Invoke-ZSneaky { $verb = ''DEL'' + ''ETE'' }' }
        @{ Id = 'built-from-parts'; Name = 'a write action built from two constants in a path'; Text = 'function Invoke-ZSneaky { $path = $item + ''/'' + ''test'' + ''Failover'' }' }
    )
}
