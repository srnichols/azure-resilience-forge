#Requires -Version 7.4

<#
.SYNOPSIS
    A stateful, in-memory Azure Site Recovery service for the replication-restore group failure matrix: the service that the real provider, the real cleanup
    executor, the real handlers and the real leftover guard are run against, with the faults that the failure matrix lists.

.DESCRIPTION
    The module holds the truth of one service: replicated items (and migration items) with their health, RPO, recovery group and region, the job that a start or a cleanup
    request creates, the machine, network interface and disk that the platform creates in the recovery group when a test failover hands over (with the tags that a tags
    merge wrote), the resource groups and networks that a Resource Graph read finds, and the state that the cleanup action clears. Nothing is read from Azure and nothing
    touches the machine: a test registers two Mocks of Invoke-ScanAzRest (the client's module, AsrReplication, and the Resource Graph reader's, ScanQuery) whose body is
    Get-AsrFakeRequestBody, each behind a default Mock that throws, and leaves Invoke-ScanAzGraph real, so the real query text is what the fake answers.

    What it models: a start request (POST testFailover or testMigrate) is checked as the service checks it (a body of the documented shape, a recovery point of the item, a
    network, an item that is not pending) and creates a job and, as the documented sample shows, makes the item pending (state, allowed operations and currentScenario with the
    scenario, the full job id and a start time); a cleanup request (POST testFailoverCleanup or testMigrateCleanup) is refused with a 409 while the job of the pending test
    failover runs and otherwise creates a cleanup job whose end applies the cleanup (the item stops being pending and the machine, its network interface and its disk go),
    does not apply it (the item lists the test failover again), fails, or never comes. A job advances ONLY with the fake clock: its state is a function of the instant that
    the timeline holds, so a read never advances it and a real wait is not seen by it. There is no operation-status read: no function of the client reads one, and a
    request that the item never shows is modelled as an item that never shows the scenario.

    Faults (Add-AsrFakeFault): a status (a 403, a 409 while a job runs, a 429, a 5xx), a transport failure (no status), a deadline, each before the service accepted the request
    (nothing changes) or after it (the effect happened and the answer is lost), a foreign test failover that appears while ours gets no answer, an item that never shows the
    scenario, a tags merge that fails, a cleanup that fails n times (a 409 n times, then the cleanup is accepted), a cleanup that is accepted and ignored and a job that never
    ends are settings and faults of the same few functions.

    Rules the fake keeps for the tests: every call is recorded with EVERY parameter that it bound (Invoke-ScanAzRest has seven; a fake that kept Method and Uri only would
    never see a -Headers that a change of the client adds); the state of the cleanup refs and of the lease files of the context is copied at each write and each job read, so
    the order of the calls (the ref before the start, the proof before the first poll) is read from the call log and not from the text of a script; a call that no route can
    answer is recorded as unanswered and throws (it never returns an empty answer), because a handler turns a throw into failed(handler-error): a test asks
    Get-AsrFakeUnanswered after every case; and a window (Enter-AsrFakeWindow) caps the time that the fake clock may advance during one executor call, so a handler that waits
    without its own bound fails a test and does not wait for ever.

    It reads the documented bodies of the fixtures of the test failover (replicated-item, recovery-points, jobs) and of the optional modules (migration-item, migration-recovery-points,
    migration-jobs, azure-local-item) and holds no copy of them: the fake worlds of the test failover and of the optional modules are untouched and this module is not another one. The module is ASCII,
    holds no real identifier (the subscription is a parameter) and writes nothing.
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:HostPrefix = 'https://management.azure.com'
$script:PathOption = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::CultureInvariant
$script:FixtureRoot = Join-Path $PSScriptRoot 'fixtures' 'modules'
$script:FailoverFolder = 'asr-test-failover'
$script:OptionalFolder = 'optional'
# The parameters of Invoke-ScanAzRest in the order of its parameter block; a test holds this list equal to the real command's, so a parameter that the real door gains is not dropped silently.
$script:DoorParameter = @('Context', 'Uri', 'Method', 'Body', 'UriParameter', 'Headers', 'Resource')
$script:NoJobStart = '1753-01-01T00:00:00Z'

# ---- small helpers ----

function ConvertTo-AsrFakeIso {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][datetime]$Value)

    $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture)
}

function ConvertTo-AsrFakeAnswer {
    # What the real wrapper hands back: the JSON text parsed, so a time arrives as a [datetime], a one-item list as a list and an empty answer as $null.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 30 -Compress)
}

function Copy-AsrFakeTree {
    # A deep copy of a parsed fixture (hashtables and lists), by a round trip through JSON text.
    [CmdletBinding()]
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return $null }
    ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Value -Depth 30 -Compress) -AsHashtable -Depth 30
}

function New-AsrFakeWrapperError {
    # The ErrorRecord that Invoke-ScanAzRest throws for a failed request: a ScanAzRestFailed with the status (or none: a transport failure) and the service code.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param([AllowNull()][object]$Status, [string]$Code = 'ServiceFailure')

    $type = 'ScanAzRestFailed' -as [type]
    if ($null -eq $type) { throw [System.InvalidOperationException]::new('ScanEngine.Common is not loaded, so the fake cannot build the error of a failed request.') }
    $value = $(if ($null -eq $Status) { $null } else { [int]$Status })
    $exception = $type::new(1, $value, $Code, [string[]]@(), 'az rest failed: the fake service answered with a fault.')
    [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
}

function New-AsrFakeDeadlineError {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([System.Management.Automation.ErrorRecord])]
    param()

    $type = 'ScanDeadlineExceeded' -as [type]
    if ($null -eq $type) { throw [System.InvalidOperationException]::new('ScanEngine.Common is not loaded, so the fake cannot build the error of a deadline.') }
    [System.Management.Automation.ErrorRecord]::new($type::new('The module deadline passed before the request was sent.'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::OperationTimeout, $null)
}

function Get-AsrFakeFixture {
    # A documented fixture of the test failover or of the optional modules as nested hashtables and lists. <guid-1> is the subscription; the job placeholders are left, and the fake replaces every job name and id it renders.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][string]$Folder, [Parameter(Mandatory)][ValidatePattern('\A[a-z0-9-]{1,40}\z')][string]$Name, [Parameter(Mandatory)][string]$Subscription)

    $text = [System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot $Folder "$Name.json")).Replace('<guid-1>', $Subscription)
    $parsed = ConvertFrom-Json -InputObject $text -AsHashtable -Depth 30
    if ($parsed['provenance'] -cne 'documented') { throw "The fixture $Folder/$Name is not documented." }
    $parsed
}

# ---- the clock: one timeline that the jobs, the waits of the client and the handlers share ----

function New-AsrFakeTimeline {
    <#
    .SYNOPSIS
        The fake clock: Now (UTC), the sleeps it was asked for, the number of reads and the window of an executor call. MaxReads and MaxSleeps make it throw, so that a loop that
        never sleeps or never ends fails a test and cannot hang the run.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([datetime]$Start = [datetime]::new(2026, 11, 10, 9, 0, 0, [System.DateTimeKind]::Utc), [int]$MaxReads = 20000, [int]$MaxSleeps = 4000)

    [pscustomobject]@{ Start = $Start; Now = $Start; Sleeps = [System.Collections.Generic.List[double]]::new(); Reads = 0; MaxReads = $MaxReads; MaxSleeps = $MaxSleeps; Window = $null; Windows = [System.Collections.Generic.List[object]]::new(); CancelAt = $null }
}

function Get-AsrFakeNowBody {
    # The body of the Mock of Get-AsrNow: a read never advances the clock.
    [CmdletBinding()]
    [OutputType([scriptblock])]
    param([Parameter(Mandatory)][pscustomobject]$Timeline)

    $clock = $Timeline
    ({
            $clock.Reads++
            if ($clock.Reads -gt $clock.MaxReads) { throw 'the fake clock was read too often: a loop that never sleeps' }
            $clock.Now
        }.GetNewClosure())
}

function Get-AsrFakeSleepBody {
    # The body of the Mock of Start-AsrSleep: only a sleep advances the clock, and never past the window of an executor call when one is open.
    [CmdletBinding()]
    [OutputType([scriptblock])]
    param([Parameter(Mandatory)][pscustomobject]$Timeline)

    $clock = $Timeline
    ({
            param($Seconds)
            $clock.Sleeps.Add([double]$Seconds)
            if ($clock.Sleeps.Count -gt $clock.MaxSleeps) { throw 'the fake clock slept too often: a loop that never ends' }
            $next = $clock.Now.AddSeconds([double]$Seconds)
            # A caller that cancels in the middle of a wait: the sleep that would reach the instant throws, once, and the clock stays where it was.
            if ($null -ne $clock.CancelAt -and $next -ge $clock.CancelAt) { $clock.CancelAt = $null; throw [System.OperationCanceledException]::new('the fake clock was told to cancel the caller here') }
            if ($null -ne $clock.Window -and $next -gt $clock.Window.End) { throw ('the fake clock was advanced past the cap of one {0} ({1} s): something waited without a bound of its own' -f $clock.Window.Label, $clock.Window.Seconds) }
            $clock.Now = $next
        }.GetNewClosure())
}

function Set-AsrFakeCancel {
    # The first sleep that would carry the clock to -After seconds from now or beyond throws an OperationCanceledException (once): the caller of the provider cancelling while it polls.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Timeline, [Parameter(Mandatory)][ValidateRange(1, 86400)][int]$After)

    $Timeline.CancelAt = $Timeline.Now.AddSeconds($After)
}

function Enter-AsrFakeWindow {
    <#
    .SYNOPSIS
        Opens the window of one executor call: the fake clock may advance at most -Seconds from now until Exit-AsrFakeWindow. The executor's own budget is real time and every handler
        run advances the fake clock by up to its own bound, so a cap on the whole case would fail the second handler run; a cap on each call is the one that a handler without its
        deadline trips.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Timeline, [Parameter(Mandatory)][ValidateRange(1, 86400)][int]$Seconds, [string]$Label = 'executor call')

    $Timeline.Window = [pscustomobject]@{ End = $Timeline.Now.AddSeconds($Seconds); Seconds = $Seconds; Label = $Label; Opened = $Timeline.Now }
}

function Exit-AsrFakeWindow {
    # Closes the window and returns how many seconds of fake time passed inside it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([double])]
    param([Parameter(Mandatory)][pscustomobject]$Timeline)

    $window = $Timeline.Window
    $Timeline.Window = $null
    if ($null -eq $window) { return 0.0 }
    $used = ($Timeline.Now - $window.Opened).TotalSeconds
    $Timeline.Windows.Add([pscustomobject]@{ Label = $window.Label; Seconds = $window.Seconds; Used = $used })
    $used
}

# ---- the service ----

function New-AsrFakeService {
    <#
    .SYNOPSIS
        An empty service: no item, no group, no network, no fault, the default behaviour of every job (a test failover that hands over suspended after 240 seconds and a cleanup that
        completes after 180) and the documented bodies of the fixtures. Add-AsrFakeItem fills it.

    .PARAMETER Timeline
        The clock of the tests (New-AsrFakeTimeline); the state of a job is a function of its Now.

    .PARAMETER Context
        The stage context that the provider is called with: the fake copies its Restore.CleanupRefs and the lease files of its ArtifactsDir at each write and each job read, and refuses a
        request when its DeadlineUtc has passed on the timeline, as the real wrapper does.

    .PARAMETER Subscription
        The subscription of the vault, the groups and the networks (the fixtures hold a placeholder for it).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Timeline,
        [pscustomobject]$Context,
        [Parameter(Mandatory)][ValidatePattern('\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z')][string]$Subscription
    )

    $failover = Get-AsrFakeFixture -Folder $script:FailoverFolder -Name 'replicated-item' -Subscription $Subscription
    $migration = Get-AsrFakeFixture -Folder $script:OptionalFolder -Name 'migration-item' -Subscription $Subscription
    $azureLocal = Get-AsrFakeFixture -Folder $script:OptionalFolder -Name 'azure-local-item' -Subscription $Subscription
    $template = @{
        protected      = @{ Body = $failover.body; Overlay = $failover.states; Points = @((Get-AsrFakeFixture -Folder $script:FailoverFolder -Name 'recovery-points' -Subscription $Subscription).body.value); Jobs = (Get-AsrFakeFixture -Folder $script:FailoverFolder -Name 'jobs' -Subscription $Subscription).jobs }
        migration      = @{ Body = $migration.body; Overlay = $migration.states; Points = @((Get-AsrFakeFixture -Folder $script:OptionalFolder -Name 'migration-recovery-points' -Subscription $Subscription).body.value); Jobs = (Get-AsrFakeFixture -Folder $script:OptionalFolder -Name 'migration-jobs' -Subscription $Subscription).jobs }
        'azure-local'  = @{ Body = $azureLocal.body; Overlay = $failover.states; Points = @((Get-AsrFakeFixture -Folder $script:FailoverFolder -Name 'recovery-points' -Subscription $Subscription).body.value); Jobs = (Get-AsrFakeFixture -Folder $script:FailoverFolder -Name 'jobs' -Subscription $Subscription).jobs }
    }
    $state = @{
        Timeline     = $Timeline
        Context      = $Context
        Subscription = $Subscription
        Template     = $template
        Items        = [ordered]@{}
        Jobs         = [ordered]@{}
        Resources    = [System.Collections.Generic.List[object]]::new()
        Group        = @{}
        Network      = @{}
        Faults       = [System.Collections.Generic.List[object]]::new()
        Calls        = [System.Collections.Generic.List[object]]::new()
        Unanswered   = [System.Collections.Generic.List[string]]::new()
        Phase        = 'restore'
        JobSequence  = 8192
        Behavior     = @{
            TestFailover     = @{ DurationSeconds = 240; Final = 'Suspended'; Machine = $true; ItemAfterFailure = 'pending'; ItemShows = 'scenario'; Answer = 200 }
            Cleanup          = @{ Mode = 'completes'; DurationSeconds = 180; ItemShows = 'cleanup-scenario'; ItemAfterFail = 'original'; Answer = 200 }
            MigrationTest    = @{ DurationSeconds = 240; Final = 'Succeeded'; Machine = $true; ItemAfterFailure = 'pending'; ItemShows = 'scenario'; Answer = 200 }
            MigrationCleanup = @{ Mode = 'completes'; DurationSeconds = 180; ItemShows = 'cleanup-scenario'; ItemAfterFail = 'original'; Answer = 200 }
        }
    }
    [pscustomobject]@{ State = $state }
}

function Get-AsrFakeVaultId {
    # The id of the vault of the documented items (the one vault of the service).
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Service)

    $id = [string]$Service.State.Template.protected.Body.id
    $id.Substring(0, $id.IndexOf('/replicationFabrics/', [System.StringComparison]::Ordinal))
}

function Set-AsrFakePhase {
    # Names the phase that the calls from now on belong to (restore, cleanup, reconcile ...): each call records it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][string]$Phase)

    $Service.State.Phase = $Phase
}

function Set-AsrFakeBehavior {
    <#
    .SYNOPSIS
        Changes what a start or a cleanup does, by merging the members of -Setting into the behaviour of -Name.

    .DESCRIPTION
        TestFailover (and MigrationTest): DurationSeconds, Final (Suspended, Succeeded, Failed, Cancelled, Other, or never: the job never ends), Machine (a machine, a network interface and a
        disk are created at the hand-over), ItemAfterFailure (pending: the item stays pending after a job that failed, or idle), ItemShows (scenario; unseen: the item never shows the
        scenario and no job is created; other-scenario: the item shows another scenario; old-start: the item shows a start time that is older than the clock skew allows) and Answer (200 the
        item, 202 nothing). Cleanup (and MigrationCleanup): Mode (completes: the job ends and the item and the machine are cleared; ignored: the job ends and the item lists the test
        failover again; fails: the job ends Failed; never-ends), DurationSeconds, ItemShows (cleanup-scenario: the item names the cleanup job; none: the item shows no scenario and the
        state MarkedForDeletion at once, as the Learn sample does), ItemAfterFail (original: the item lists the test failover again with the original job; cleanup-job; no-job: it lists the
        cleanup and names no job) and Answer.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Service,
        [Parameter(Mandatory)][ValidateSet('TestFailover', 'Cleanup', 'MigrationTest', 'MigrationCleanup', IgnoreCase = $false)][string]$Name,
        [Parameter(Mandatory)][hashtable]$Setting
    )

    $known = @($Service.State.Behavior[$Name].Keys)
    foreach ($key in $Setting.Keys) {
        if ($known -cnotcontains [string]$key) { throw [System.ArgumentException]::new("The behaviour $Name has no setting $key.", 'Setting') }
        $Service.State.Behavior[$Name][$key] = $Setting[$key]
    }
}

# ---- the groups, the networks, the resources and the items ----

function Add-AsrFakeGroup {
    # A resource group that a Resource Graph read finds: its name and its location, in the subscription of the service unless -Subscription says another.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Location, [string]$Subscription)

    $subscriptionId = $(if ($PSBoundParameters.ContainsKey('Subscription')) { $Subscription } else { $Service.State.Subscription })
    $Service.State.Group[($subscriptionId + '/' + $Name).ToLowerInvariant()] = [pscustomobject]@{ Name = $Name; Location = $Location; Subscription = $subscriptionId }
}

function Add-AsrFakeNetwork {
    # A virtual network that a Resource Graph read finds: its id and its location.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][string]$Id, [Parameter(Mandatory)][string]$Location)

    $Service.State.Network[$Id.ToLowerInvariant()] = [pscustomobject]@{ Id = $Id; Location = $Location }
}

function Get-AsrFakeGroupOfId {
    # The resource group of a resource id: {Subscription, Name}, or $null.
    [CmdletBinding()]
    param([AllowNull()][string]$Id)

    $match = [regex]::Match([string]$Id, '\A/subscriptions/(?<sub>[^/]+)/resourceGroups/(?<group>[^/]+)(?:/|\z)', $script:PathOption)
    if (-not $match.Success) { return $null }
    [pscustomobject]@{ Subscription = $match.Groups['sub'].Value; Name = $match.Groups['group'].Value }
}

function Add-AsrFakeResource {
    <#
    .SYNOPSIS
        A resource that the service holds: its id, its type word, its tags and the item it belongs to. A resource is what a Resource Graph read of its group finds, and what a tags merge
        changes. The hand-over of a test failover adds the machine, its network interface and its disk through this function.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][string]$Id, [hashtable]$Tag = @{}, [string]$ItemId = '')

    $name = $Id.Substring($Id.LastIndexOf('/') + 1)
    $type = [regex]::Match($Id, '/providers/(?<type>[^/]+/[^/]+)/[^/]+\z', $script:PathOption).Groups['type'].Value
    $resource = [pscustomobject]@{ Id = $Id; Name = $name; Type = $type; Tag = ([hashtable](Copy-AsrFakeTree $Tag)); ItemId = $ItemId; CreatedUtc = $Service.State.Timeline.Now }
    $Service.State.Resources.Add($resource)
    $resource
}

function Get-AsrFakeResource {
    # The resources that the service holds now, in the order in which they were added, optionally those of one resource group (a name) or one type word.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [string]$Group, [string]$Type)

    Update-AsrFakeState -Service $Service
    foreach ($resource in @($Service.State.Resources)) {
        if ($PSBoundParameters.ContainsKey('Group') -and -not [string]::Equals((Get-AsrFakeGroupOfId -Id $resource.Id).Name, $Group, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        if ($PSBoundParameters.ContainsKey('Type') -and -not [string]::Equals($resource.Type, $Type, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $resource
    }
}

function Find-AsrFakeItem {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][string]$Id)

    foreach ($key in @($Service.State.Items.Keys)) { if ([string]::Equals($key, $Id, [System.StringComparison]::OrdinalIgnoreCase)) { return $Service.State.Items[$key] } }
    $null
}

function Add-AsrFakeItem {
    <#
    .SYNOPSIS
        A replicated item (an Azure-to-Azure one by default) or a migration item under the vault of the documented items, built from the documented body, and its id.

    .DESCRIPTION
        The recovery group, the recovery region, the source machine, the health, the protection state, the RPO and the name of the test machine of the documented body can be changed;
        the recovery points of an item are the documented three, with ids that start with the id of the item (the client refuses a point whose id does not). The item is idle: it lists
        TestFailover (TestMigrate for a migration item) and names no job.

    .PARAMETER Template
        protected (the documented Azure-to-Azure item), migration (the documented agentless item) or azure-local (the documented item with the placeholder instance type).

    .PARAMETER RecoveryGroupId
        The full id of the recovery resource group, which may lie in another subscription.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Service,
        [Parameter(Mandatory)][ValidatePattern('\A[a-z0-9-]{1,40}\z')][string]$Name,
        [ValidateSet('protected', 'migration', 'azure-local', IgnoreCase = $false)][string]$Template = 'protected',
        [string]$RecoveryGroupId,
        [string]$RecoveryRegion,
        [string]$SourceMachineId,
        [string]$Health,
        [string]$ProtectionState,
        [string]$TestMachineName,
        [Nullable[int]]$RpoSeconds,
        [switch]$NoRpo
    )

    $source = $Service.State.Template[$Template]
    $body = Copy-AsrFakeTree $source.Body
    $oldId = [string]$body.id
    $body.id = $oldId.Substring(0, $oldId.LastIndexOf('/') + 1) + $Name
    $body.name = $Name
    $properties = $body.properties
    if ($properties.ContainsKey('friendlyName')) { $properties.friendlyName = $Name }
    if ($properties.ContainsKey('machineName')) { $properties.machineName = $Name }
    $details = $properties.providerSpecificDetails
    if ($Template -ne 'migration') {
        if ($PSBoundParameters.ContainsKey('RecoveryGroupId')) { $details.recoveryAzureResourceGroupId = $RecoveryGroupId }
        if ($PSBoundParameters.ContainsKey('RecoveryRegion')) { $details.recoveryFabricLocation = $RecoveryRegion }
        if ($PSBoundParameters.ContainsKey('SourceMachineId')) { $details.fabricObjectId = $SourceMachineId }
        if ($PSBoundParameters.ContainsKey('TestMachineName')) { $details.tfoAzureVMName = $TestMachineName }
        elseif ($Name -cne 'vm-app-01') { $details.tfoAzureVMName = $Name + '-test' }
        if ($PSBoundParameters.ContainsKey('Health')) { $properties.replicationHealth = $Health }
        if ($PSBoundParameters.ContainsKey('ProtectionState')) { $properties.protectionState = $ProtectionState }
        if ($NoRpo) { $details.Remove('rpoInSeconds') }
        elseif ($PSBoundParameters.ContainsKey('RpoSeconds')) { $details.rpoInSeconds = [int]$RpoSeconds }
    }
    $kind = $(if ($Template -ceq 'migration') { 'migration' } else { 'protected' })
    $item = @{ Id = [string]$body.id; Name = $Name; Kind = $kind; Template = $Template; Body = $body; PendingJob = $null; PendingStart = $null }
    $Service.State.Items[[string]$body.id] = $item
    [string]$body.id
}

function Get-AsrFakeItemBody {
    # A copy of the body of an item as the service holds it now (after the transitions that are due), or $null when there is no such item.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][string]$ItemId)

    Update-AsrFakeState -Service $Service
    $item = Find-AsrFakeItem -Service $Service -Id $ItemId
    if ($null -eq $item) { return $null }
    Copy-AsrFakeTree $item.Body
}

function Set-AsrFakeItemPending {
    # Puts an item into the state that a start leaves (or that another operator's start leaves): the pending overlay of its fixture and the current scenario with the job and the start time.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of the module.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Service,
        [Parameter(Mandatory)][hashtable]$Item,
        [Parameter(Mandatory)][string]$Scenario,
        [AllowEmptyString()][string]$JobName,
        [Parameter(Mandatory)][datetime]$Start
    )

    $properties = $Item.Body.properties
    $overlay = $Service.State.Template[$Item.Template].Overlay.pending
    $jobId = $(if ($JobName.Length -gt 0) { (Get-AsrFakeVaultId -Service $Service) + '/replicationJobs/' + $JobName } else { $null })
    if ($Item.Kind -ceq 'migration') {
        $properties.testMigrateState = $overlay.testMigrateState
        $properties.testMigrateStateDescription = $overlay.testMigrateStateDescription
        $properties.allowedOperations = @($overlay.allowedOperations)
        $properties.currentJob = @{ jobName = $Scenario; jobId = $jobId; startTime = (ConvertTo-AsrFakeIso -Value $Start) }
        return
    }
    $properties.testFailoverState = $overlay.testFailoverState
    $properties.protectionStateDescription = $overlay.protectionStateDescription
    $properties.allowedOperations = @($overlay.allowedOperations)
    $properties.currentScenario = @{ scenarioName = $Scenario; jobId = $jobId; startTime = (ConvertTo-AsrFakeIso -Value $Start) }
}

function Set-AsrFakeItemClean {
    # Puts an item into the state that the cleanup leaves: the cleaned overlay of its fixture.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of the module.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][hashtable]$Item)

    $properties = $Item.Body.properties
    $overlay = $Service.State.Template[$Item.Template].Overlay.cleaned
    $Item.PendingJob = $null
    if ($Item.Kind -ceq 'migration') {
        $properties.testMigrateState = $overlay.testMigrateState
        $properties.testMigrateStateDescription = $overlay.testMigrateStateDescription
        $properties.allowedOperations = @($overlay.allowedOperations)
        $properties.currentJob = @{ jobName = $overlay.currentJob.jobName }
        return
    }
    $properties.testFailoverState = $overlay.testFailoverState
    $properties.protectionStateDescription = $overlay.protectionStateDescription
    $properties.allowedOperations = @($overlay.allowedOperations)
    $properties.currentScenario = @{ scenarioName = $overlay.currentScenario.scenarioName; jobId = $null; startTime = $overlay.currentScenario.startTime }
}

# ---- jobs ----

function New-AsrFakeJob {
    # A job of the vault: it starts now, lasts DurationSeconds and then is in its final state (never: it does not end). Effect names what its end does to the service.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of the module.')]
    [CmdletBinding()]
    [OutputType([hashtable])]
    param(
        [Parameter(Mandatory)][pscustomobject]$Service,
        [Parameter(Mandatory)][hashtable]$Item,
        [Parameter(Mandatory)][string]$Scenario,
        [Parameter(Mandatory)][string]$Final,
        [Parameter(Mandatory)][int]$DurationSeconds,
        [Parameter(Mandatory)][string]$Effect,
        [string]$Owner = 'run',
        [string]$PointId = '',
        [string]$MachineName = ''
    )

    $Service.State.JobSequence++
    $name = '00000000-0000-0000-0000-{0:x12}' -f $Service.State.JobSequence
    $start = $Service.State.Timeline.Now
    $job = @{ Name = $name; ItemId = $Item.Id; Scenario = $Scenario; Final = $Final; StartUtc = $start; EndUtc = $start.AddSeconds($DurationSeconds); Effect = $Effect; Owner = $Owner; Applied = $false; PointId = $PointId; MachineName = $MachineName; Template = $Item.Template }
    $Service.State.Jobs[$name] = $job
    $job
}

function Get-AsrFakeJobState {
    # The state of a job at the instant of the timeline: InProgress until its end, then its final state (never: always InProgress).
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][hashtable]$Job)

    if ($Job.Final -ceq 'never' -or $Service.State.Timeline.Now -lt $Job.EndUtc) { return 'InProgress' }
    $Job.Final
}

function Get-AsrFakeJobBody {
    # The body of a job as the service answers it now, rendered from the documented body of the state that the job is in.
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][hashtable]$Job)

    $state = Get-AsrFakeJobState -Service $Service -Job $Job
    $isCleanup = $Job.Scenario -clike '*Cleanup'
    $key = $(if ($state -ceq 'InProgress') { $(if ($isCleanup) { 'cleanupInProgress' } else { 'inProgress' }) }
        elseif ($state -ceq 'Succeeded') { $(if ($isCleanup) { 'cleanupSucceeded' } else { 'succeeded' }) }
        elseif ($state -ceq 'Suspended') { 'suspended' }
        elseif ($state -ceq 'Other') { 'other' }
        else { $(if ($isCleanup) { 'cleanupFailed' } else { 'failed' }) })
    $body = Copy-AsrFakeTree $Service.State.Template[$Job.Template].Jobs[$key]
    $vault = Get-AsrFakeVaultId -Service $Service
    $body.id = $vault + '/replicationJobs/' + $Job.Name
    $body.name = $Job.Name
    $properties = $body.properties
    $properties.scenarioName = $Job.Scenario
    $properties.startTime = ConvertTo-AsrFakeIso -Value $Job.StartUtc
    if ($state -cne 'InProgress') { $properties.state = $state; $properties.stateDescription = $(if ($state -ceq 'Succeeded') { 'Completed' } else { $properties.stateDescription }) }
    if ($state -ceq 'Cancelled') { $properties.stateDescription = 'Cancelled' }
    if ($properties.ContainsKey('endTime') -and $state -cne 'InProgress') { $properties.endTime = ConvertTo-AsrFakeIso -Value $Job.EndUtc }
    elseif ($properties.ContainsKey('endTime')) { $properties.Remove('endTime') }
    if ($properties.ContainsKey('customDetails') -and $properties.customDetails.ContainsKey('protectedItemDetails')) {
        $detail = $properties.customDetails.protectedItemDetails[0]
        $detail.name = $Job.ItemId.Substring($Job.ItemId.LastIndexOf('/') + 1)
        if ($Job.MachineName.Length -gt 0) { $detail.testVmName = $Job.MachineName }
        if ($Job.PointId.Length -gt 0) { $detail.recoveryPointId = $Job.PointId } elseif ($detail.ContainsKey('recoveryPointId')) { $detail.Remove('recoveryPointId'); $detail.Remove('recoveryPointTime') }
    }
    $body
}

function Add-AsrFakeMachine {
    # The machine, the network interface and the disk that the platform creates in the recovery group of an item at the hand-over of a test failover or a test migration.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of the module.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][hashtable]$Item, [Parameter(Mandatory)][string]$Machine, [Parameter(Mandatory)][string]$GroupId)

    $null = Add-AsrFakeResource -Service $Service -Id ('{0}/providers/Microsoft.Compute/virtualMachines/{1}' -f $GroupId, $Machine) -ItemId $Item.Id
    $null = Add-AsrFakeResource -Service $Service -Id ('{0}/providers/Microsoft.Network/networkInterfaces/{1}-nic' -f $GroupId, $Machine) -ItemId $Item.Id
    $null = Add-AsrFakeResource -Service $Service -Id ('{0}/providers/Microsoft.Compute/disks/{1}-osdisk' -f $GroupId, $Machine) -ItemId $Item.Id
}

function Get-AsrFakeTargetGroupId {
    # Where the platform creates the machine of an item: the recovery group of a protected item, and the group in State.Target (or the recovery group) for a migration item.
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][hashtable]$Item)

    $details = $Item.Body.properties.providerSpecificDetails
    if ($details.ContainsKey('recoveryAzureResourceGroupId')) { return [string]$details.recoveryAzureResourceGroupId }
    '/subscriptions/{0}/resourceGroups/rg-dr-test' -f $Service.State.Subscription
}

function Invoke-AsrFakeJobEnd {
    # What the end of one job does to the service, once.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of the module.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][hashtable]$Job)

    $item = Find-AsrFakeItem -Service $Service -Id $Job.ItemId
    if ($null -eq $item) { return }
    $failed = @('Failed', 'Cancelled', 'Other') -ccontains $Job.Final
    switch ($Job.Effect) {
        'handover' {
            $behavior = $Service.State.Behavior[$(if ($item.Kind -ceq 'migration') { 'MigrationTest' } else { 'TestFailover' })]
            if (-not $failed -and $behavior.Machine -and $Job.MachineName.Length -gt 0) { Add-AsrFakeMachine -Service $Service -Item $item -Machine $Job.MachineName -GroupId (Get-AsrFakeTargetGroupId -Service $Service -Item $item) }
            if ($failed -and $behavior.ItemAfterFailure -ceq 'idle') { Set-AsrFakeItemClean -Service $Service -Item $item }
        }
        'cleanup-apply' {
            if ($Job.Final -ceq 'Succeeded') {
                Set-AsrFakeItemClean -Service $Service -Item $item
                foreach ($resource in @($Service.State.Resources | Where-Object { [string]::Equals($_.ItemId, $item.Id, [System.StringComparison]::OrdinalIgnoreCase) })) { $null = $Service.State.Resources.Remove($resource) }
            }
        }
        'cleanup-removes-resources' {
            foreach ($resource in @($Service.State.Resources | Where-Object { [string]::Equals($_.ItemId, $item.Id, [System.StringComparison]::OrdinalIgnoreCase) })) { $null = $Service.State.Resources.Remove($resource) }
        }
        'cleanup-ignored' {
            $item.PendingJob = $Job.OriginalJob
            Set-AsrFakeItemPending -Service $Service -Item $item -Scenario $(if ($item.Kind -ceq 'migration') { 'TestMigrate' } else { 'TestFailover' }) -JobName ([string]$Job.OriginalJob) -Start $Job.OriginalStart
        }
        'cleanup-failed' {
            $behavior = $Service.State.Behavior[$(if ($item.Kind -ceq 'migration') { 'MigrationCleanup' } else { 'Cleanup' })]
            $scenario = $(if ($item.Kind -ceq 'migration') { 'TestMigrate' } else { 'TestFailover' })
            if ($behavior.ItemAfterFail -ceq 'original') {
                $item.PendingJob = $Job.OriginalJob
                Set-AsrFakeItemPending -Service $Service -Item $item -Scenario $scenario -JobName ([string]$Job.OriginalJob) -Start $Job.OriginalStart
            }
            elseif ($behavior.ItemAfterFail -ceq 'no-job') {
                $item.PendingJob = $null
                Set-AsrFakeItemPending -Service $Service -Item $item -Scenario 'None' -JobName '' -Start ([datetime]::Parse($script:NoJobStart, [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal))
            }
        }
    }
}

function Update-AsrFakeState {
    # Applies, once and in the order of their ends, what every job that has ended at the instant of the timeline does to the service. A read of the clock never advances a job:
    # this runs at each request and at each look at the state, and only the sleeps of the timeline move Now.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of the module.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service)

    $now = $Service.State.Timeline.Now
    $due = @($Service.State.Jobs.Values | Where-Object { -not $_.Applied -and $_.Final -cne 'never' -and $now -ge $_.EndUtc } | Sort-Object -Property EndUtc)
    foreach ($job in $due) {
        $job.Applied = $true
        Invoke-AsrFakeJobEnd -Service $Service -Job $job
    }
}

# ---- faults ----

function Add-AsrFakeFault {
    <#
    .SYNOPSIS
        Makes the requests of a method whose path matches the pattern fail: with a status, with no status ($null: a transport failure) or with a deadline ('deadline').

    .DESCRIPTION
        -Effect says what the service did before the answer was lost: none (it did nothing, the request was never accepted), accept (it did what the request asked, and the answer is
        lost: a 5xx or no answer after the service accepted a start or a cleanup) or foreign (it did not accept this start, and another operator's test failover appeared on the item).
        -Skip lets that many matching requests through first and -Times counts the requests that fail (every one by default).
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Service,
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'PATCH', IgnoreCase = $false)][string]$Method,
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][AllowNull()][object]$Status,
        [ValidateSet('none', 'accept', 'foreign', IgnoreCase = $false)][string]$Effect = 'none',
        [int]$Skip = 0,
        [int]$Times = [int]::MaxValue
    )

    if ($null -ne $Status -and $Status -isnot [int] -and $Status -cne 'deadline') { throw [System.ArgumentException]::new('A fault has an integer status, no status ($null) or the word deadline.', 'Status') }
    $fault = @{ Method = $Method; Pattern = $Pattern; Status = $Status; Effect = $Effect; Skip = $Skip; Remaining = $Times; Hits = 0 }
    $Service.State.Faults.Add($fault)
    $fault
}

# ---- the request ----

function Get-AsrFakeSnapshot {
    # What the context held when a call arrived: the cleanup refs (copies) and the lease files (texts).
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Service)

    $refs = @()
    $leases = @()
    $context = $Service.State.Context
    if ($null -ne $context) {
        $restore = $context.PSObject.Properties['Restore']
        if ($null -ne $restore -and $null -ne $restore.Value -and $null -ne $restore.Value.PSObject.Properties['CleanupRefs']) {
            $refs = @(@($restore.Value.CleanupRefs) | Where-Object { $null -ne $_ } | ForEach-Object { $copy = [ordered]@{}; foreach ($property in $_.PSObject.Properties) { $copy[$property.Name] = $property.Value }; [pscustomobject]$copy })
        }
        $folder = $(if ($null -ne $context.PSObject.Properties['ArtifactsDir']) { [string]$context.ArtifactsDir } else { '' })
        if ($folder.Length -gt 0 -and (Test-Path -LiteralPath $folder -PathType Container)) {
            $leases = @(Get-ChildItem -LiteralPath $folder -Filter 'asr-lease-*.json' -File | Sort-Object -Property Name | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) })
        }
    }
    [pscustomobject]@{ Refs = $refs; Leases = $leases }
}

function Find-AsrFakeFault {
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Path)

    foreach ($fault in @($Service.State.Faults)) {
        if ($fault.Method -cne $Method -or -not [regex]::IsMatch($Path, $fault.Pattern, $script:PathOption)) { continue }
        $fault.Hits++
        if ($fault.Hits -le $fault.Skip) { continue }
        if ($fault.Remaining -le 0) { continue }
        $fault.Remaining--
        return $fault
    }
    $null
}

function Add-AsrFakeForeignTestFailover {
    <#
    .SYNOPSIS
        Another operator's test failover on an item: the item becomes pending with a job that no lease and no ref of the run names, and the machine of the job exists in the recovery
        group with no tags (or with -Tag). Returns the name of the job.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][string]$ItemId, [hashtable]$Tag = @{}, [switch]$NoMachine, [switch]$InProgress)

    $item = Find-AsrFakeItem -Service $Service -Id $ItemId
    if ($null -eq $item) { throw [System.ArgumentException]::new('There is no such item.', 'ItemId') }
    $scenario = $(if ($item.Kind -ceq 'migration') { 'TestMigrate' } else { 'TestFailover' })
    $machine = $(if ($item.Kind -ceq 'migration') { [string]$item.Body.properties.providerSpecificDetails.targetVmName + '-test' } else { [string]$item.Body.properties.providerSpecificDetails.tfoAzureVMName })
    $job = New-AsrFakeJob -Service $Service -Item $item -Scenario $scenario -Final $(if ($InProgress) { 'never' } else { 'Suspended' }) -DurationSeconds 0 -Effect 'none' -Owner 'foreign' -MachineName $machine
    $job.Applied = $true
    $item.PendingJob = $job.Name
    $item.PendingStart = $job.StartUtc
    Set-AsrFakeItemPending -Service $Service -Item $item -Scenario $scenario -JobName $job.Name -Start $job.StartUtc
    if (-not $NoMachine) {
        Add-AsrFakeMachine -Service $Service -Item $item -Machine $machine -GroupId (Get-AsrFakeTargetGroupId -Service $Service -Item $item)
        if ($Tag.Count -gt 0) { foreach ($key in $Tag.Keys) { @($Service.State.Resources)[-3].Tag[$key] = $Tag[$key] } }
    }
    $job.Name
}

function Set-AsrFakeCurrentJob {
    <#
    .SYNOPSIS
        Plants what an item shows as its current scenario: the scenario name and the job name (the word None included: the service writes /replicationJobs/None where no job runs), with the
        pending overlay (the cleanup is the only allowed operation) when -Pending is given and the idle one when it is not.
    #>
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][pscustomobject]$Service,
        [Parameter(Mandatory)][string]$ItemId,
        [Parameter(Mandatory)][string]$Scenario,
        [Parameter(Mandatory)][AllowEmptyString()][string]$JobName,
        [switch]$Pending
    )

    $item = Find-AsrFakeItem -Service $Service -Id $ItemId
    if ($null -eq $item) { throw [System.ArgumentException]::new('There is no such item.', 'ItemId') }
    if ($Pending) { Set-AsrFakeItemPending -Service $Service -Item $item -Scenario $Scenario -JobName $JobName -Start $Service.State.Timeline.Now; return }
    Set-AsrFakeItemClean -Service $Service -Item $item
    $jobId = $(if ($JobName.Length -gt 0) { (Get-AsrFakeVaultId -Service $Service) + '/replicationJobs/' + $JobName } else { $null })
    $shown = @{ scenarioName = $Scenario; jobId = $jobId; startTime = (ConvertTo-AsrFakeIso -Value $Service.State.Timeline.Now) }
    if ($item.Kind -ceq 'migration') { $item.Body.properties.currentJob = @{ jobName = $Scenario; jobId = $jobId; startTime = $shown.startTime } } else { $item.Body.properties.currentScenario = $shown }
}

function Get-AsrFakeShownStart {
    # The start time that an accepted start shows on the item, by what the behaviour says: now, or one that is older than the clock skew allows.
    [CmdletBinding()]
    [OutputType([datetime])]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][string]$Show)

    $now = $Service.State.Timeline.Now
    if ($Show -ceq 'old-start') { return $now.AddHours(-1) }
    $now
}

function Invoke-AsrFakeStart {
    # A start request (testFailover or testMigrate) as the service takes it: the body is checked, the item must be idle, a job is created and the item shows it as the behaviour says.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of the module.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][hashtable]$Item, [AllowNull()][object]$Body)

    $migration = $Item.Kind -ceq 'migration'
    $properties = $(if ($null -ne $Body -and $Body -is [System.Collections.IDictionary] -and $Body.Contains('properties')) { $Body['properties'] } else { $null })
    $details = $(if ($properties -is [System.Collections.IDictionary] -and $properties.Contains('providerSpecificDetails')) { $properties['providerSpecificDetails'] } else { $null })
    $refuse = { throw (New-AsrFakeWrapperError -Status 400 -Code 'InvalidRequestBody') }
    if ($details -isnot [System.Collections.IDictionary] -or -not $details.Contains('instanceType') -or -not $details.Contains('recoveryPointId')) { & $refuse }
    $expectedType = $(if ($migration) { 'VMwareCbt' } else { 'A2A' })
    if ($details['instanceType'] -cne $expectedType) { & $refuse }
    $network = $(if ($migration) { $details['networkId'] } else { $properties['networkId'] })
    if ($network -isnot [string] -or $network.Length -eq 0) { & $refuse }
    if (-not $migration -and ($properties['failoverDirection'] -isnot [string] -or $properties['networkType'] -isnot [string])) { & $refuse }
    $point = $details['recoveryPointId']
    $collection = $(if ($migration) { '/migrationRecoveryPoints/' } else { '/recoveryPoints/' })
    if ($null -ne $point -and ($point -isnot [string] -or -not $point.StartsWith($Item.Id + $collection, [System.StringComparison]::OrdinalIgnoreCase))) { & $refuse }
    if ($migration -and $null -eq $point) { & $refuse }
    $idle = @($Item.Body.properties.allowedOperations) -ccontains $(if ($migration) { 'TestMigrate' } else { 'TestFailover' })
    $pending = $null -ne $Item.PendingJob
    if (-not $idle -or $pending) { throw (New-AsrFakeWrapperError -Status 409 -Code 'OperationNotAllowed') }

    $behavior = $Service.State.Behavior[$(if ($migration) { 'MigrationTest' } else { 'TestFailover' })]
    $answer = $(if ($behavior.Answer -eq 200) { $Item.Body } else { $null })
    if ($behavior.ItemShows -ceq 'unseen') { return $answer }
    $name = $(if ($migration) { [string]$Item.Body.properties.providerSpecificDetails.targetVmName } else { [string]$Item.Body.properties.providerSpecificDetails.tfoAzureVMName })
    if ($migration -and $name.Length -gt 0) { $name += '-test' }
    $pointId = $(if ($null -eq $point) { [string]@($Service.State.Template[$Item.Template].Points)[0].name } else { [string]$point })
    if ($null -eq $point) { $pointId = $Item.Id + $collection + $pointId }
    $job = New-AsrFakeJob -Service $Service -Item $Item -Scenario $(if ($migration) { 'TestMigrate' } else { 'TestFailover' }) -Final $behavior.Final -DurationSeconds $behavior.DurationSeconds -Effect 'handover' -PointId $(if ($migration) { '' } else { $pointId }) -MachineName $name
    $Item.PendingJob = $job.Name
    $Item.PendingStart = $job.StartUtc
    $scenario = $(if ($behavior.ItemShows -ceq 'other-scenario') { 'RecoveryPlanTestFailover' } elseif ($migration) { 'TestMigrate' } else { 'TestFailover' })
    Set-AsrFakeItemPending -Service $Service -Item $Item -Scenario $scenario -JobName $job.Name -Start (Get-AsrFakeShownStart -Service $Service -Show $behavior.ItemShows)
    $answer
}

function Invoke-AsrFakeCleanup {
    # A cleanup request (testFailoverCleanup or testMigrateCleanup): refused while the job of the pending test runs or when nothing is pending, and otherwise a cleanup job whose end
    # does what the behaviour says.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of the module.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][hashtable]$Item, [AllowNull()][object]$Body)

    $migration = $Item.Kind -ceq 'migration'
    $properties = $(if ($null -ne $Body -and $Body -is [System.Collections.IDictionary] -and $Body.Contains('properties')) { $Body['properties'] } else { $null })
    $comments = $(if ($properties -is [System.Collections.IDictionary] -and $properties.Contains('comments')) { $properties['comments'] } else { $null })
    if ($comments -isnot [string] -or $comments.Length -eq 0 -or $comments.Length -gt 1024) { throw (New-AsrFakeWrapperError -Status 400 -Code 'InvalidRequestBody') }
    $operation = $(if ($migration) { 'TestMigrateCleanup' } else { 'TestFailoverCleanup' })
    if (@($Item.Body.properties.allowedOperations) -cnotcontains $operation) { throw (New-AsrFakeWrapperError -Status 400 -Code 'OperationNotAllowed') }
    if ($null -ne $Item.PendingJob -and $Service.State.Jobs.Contains($Item.PendingJob)) {
        $running = $Service.State.Jobs[$Item.PendingJob]
        if ((Get-AsrFakeJobState -Service $Service -Job $running) -ceq 'InProgress') { throw (New-AsrFakeWrapperError -Status 409 -Code 'JobInProgress') }
    }
    $behavior = $Service.State.Behavior[$(if ($migration) { 'MigrationCleanup' } else { 'Cleanup' })]
    $final = $(if ($behavior.Mode -ceq 'never-ends') { 'never' } elseif ($behavior.Mode -ceq 'fails') { 'Failed' } else { 'Succeeded' })
    $effect = $(if ($behavior.Mode -ceq 'ignored') { 'cleanup-ignored' } elseif ($behavior.Mode -ceq 'fails') { 'cleanup-failed' } elseif ($behavior.ItemShows -ceq 'none') { 'cleanup-removes-resources' } else { 'cleanup-apply' })
    $original = $Item.PendingJob
    $originalStart = $Item.PendingStart
    $job = New-AsrFakeJob -Service $Service -Item $Item -Scenario $(if ($migration) { 'TestMigrateCleanup' } else { 'TestFailoverCleanup' }) -Final $final -DurationSeconds $behavior.DurationSeconds -Effect $effect
    $job.OriginalJob = $original
    $job.OriginalStart = $originalStart
    $answer = $(if ($behavior.Answer -eq 200) { $Item.Body } else { $null })
    if ($behavior.ItemShows -ceq 'none') {
        Set-AsrFakeItemClean -Service $Service -Item $Item
        return $answer
    }
    $Item.PendingJob = $job.Name
    $properties = $Item.Body.properties
    $jobId = (Get-AsrFakeVaultId -Service $Service) + '/replicationJobs/' + $job.Name
    $shown = @{ scenarioName = $(if ($migration) { 'TestMigrateCleanup' } else { 'TestFailoverCleanup' }); jobId = $jobId; startTime = (ConvertTo-AsrFakeIso -Value $Service.State.Timeline.Now) }
    if ($migration) { $properties.currentJob = @{ jobName = $shown.scenarioName; jobId = $jobId; startTime = $shown.startTime } } else { $properties.currentScenario = $shown }
    $answer
}

function Invoke-AsrFakeTagMerge {
    # PATCH of the tags API of a resource: the Merge operation adds the given tags to the resource and keeps the others.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of the module.')]
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][string]$ResourceId, [AllowNull()][object]$Body)

    $resource = @($Service.State.Resources | Where-Object { [string]::Equals($_.Id, $ResourceId, [System.StringComparison]::OrdinalIgnoreCase) }) | Select-Object -First 1
    if ($null -eq $resource) { throw (New-AsrFakeWrapperError -Status 404 -Code 'ResourceNotFound') }
    $tags = $(if ($Body -is [System.Collections.IDictionary] -and $Body.Contains('properties') -and $Body['properties'] -is [System.Collections.IDictionary] -and $Body['properties'].Contains('tags')) { $Body['properties']['tags'] } else { $null })
    if ($Body -isnot [System.Collections.IDictionary] -or $Body['operation'] -cne 'Merge' -or $tags -isnot [System.Collections.IDictionary]) { throw (New-AsrFakeWrapperError -Status 400 -Code 'InvalidRequestBody') }
    foreach ($key in $tags.Keys) {
        if ($tags[$key] -isnot [string]) { throw (New-AsrFakeWrapperError -Status 400 -Code 'InvalidRequestBody') }
        $resource.Tag[[string]$key] = [string]$tags[$key]
    }
    @{ properties = @{ tags = $resource.Tag } }
}

function Invoke-AsrFakeGraph {
    # A Resource Graph read. The three query texts that the group sends are answered from the state of the service (a resource group by name, a virtual network by id, the resources of a
    # group with their tags); any other query text is unanswered.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [AllowNull()][object]$Body)

    $query = $(if ($Body -is [System.Collections.IDictionary] -and $Body.Contains('query')) { [string]$Body['query'] } else { '' })
    $subscriptions = @($(if ($Body -is [System.Collections.IDictionary] -and $Body.Contains('subscriptions')) { $Body['subscriptions'] }))
    if ($subscriptions.Count -ne 1) { throw [System.InvalidOperationException]::new('A Resource Graph read of the group names exactly one subscription.') }
    $subscription = [string]$subscriptions[0]
    $row = [System.Collections.Generic.List[object]]::new()
    $groupQuery = [regex]::Match($query, "\Aresourcecontainers \| where type =~ 'microsoft\.resources/subscriptions/resourcegroups' \| where name =~ '(?<name>[^']+)' \| project name, location\z", $script:PathOption)
    $networkQuery = [regex]::Match($query, "\Aresources \| where type =~ 'microsoft\.network/virtualnetworks' \| where id =~ '(?<id>[^']+)' \| project id, location\z", $script:PathOption)
    $resourcesQuery = [regex]::Match($query, "\Aresources \| where resourceGroup =~ '(?<name>[^']+)' \| project id, name, type, tags\z", $script:PathOption)
    if ($groupQuery.Success) {
        foreach ($group in @($Service.State.Group.Values)) { if ([string]::Equals($group.Name, $groupQuery.Groups['name'].Value, [System.StringComparison]::OrdinalIgnoreCase) -and [string]::Equals($group.Subscription, $subscription, [System.StringComparison]::OrdinalIgnoreCase)) { $row.Add(@{ name = $group.Name; location = $group.Location }) } }
    }
    elseif ($networkQuery.Success) {
        foreach ($network in @($Service.State.Network.Values)) { if ([string]::Equals($network.Id, $networkQuery.Groups['id'].Value, [System.StringComparison]::OrdinalIgnoreCase)) { $row.Add(@{ id = $network.Id; location = $network.Location }) } }
    }
    elseif ($resourcesQuery.Success) {
        foreach ($resource in @(Get-AsrFakeResource -Service $Service -Group $resourcesQuery.Groups['name'].Value)) {
            $group = Get-AsrFakeGroupOfId -Id $resource.Id
            if (-not [string]::Equals($group.Subscription, $subscription, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            $row.Add(@{ id = $resource.Id; name = $resource.Name; type = $resource.Type.ToLowerInvariant(); tags = $(if ($resource.Tag.Count -eq 0) { $null } else { $resource.Tag }) })
        }
    }
    else { throw [System.InvalidOperationException]::new('The fake service has no answer for this Resource Graph query text.') }
    @{ totalRecords = $row.Count; count = $row.Count; resultTruncated = 'false'; data = $row.ToArray() }
}

function Invoke-AsrFakeRoute {
    # The route of one request: the answer of the service (a hashtable or $null for an empty body), or a throw for a call that no route answers.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Path, [AllowNull()][object]$Body)

    $state = $Service.State
    $vault = Get-AsrFakeVaultId -Service $Service
    $itemPattern = '/replicationFabrics/[^/]+/replicationProtectionContainers/[^/]+/(?:replicationProtectedItems|replicationMigrationItems)/[^/]+'
    if ($Method -ceq 'GET') {
        if ($Path -ieq ($vault + '/replicationProtectedItems')) { return @{ value = @($state.Items.Values | Where-Object { $_.Kind -ceq 'protected' } | ForEach-Object { $_.Body }) } }
        if ($Path -ieq ($vault + '/replicationMigrationItems')) { return @{ value = @($state.Items.Values | Where-Object { $_.Kind -ceq 'migration' } | ForEach-Object { $_.Body }) } }
        if ([regex]::IsMatch($Path, '\A' + [regex]::Escape($vault) + $itemPattern + '\z', $script:PathOption)) {
            $item = Find-AsrFakeItem -Service $Service -Id $Path
            if ($null -eq $item) { throw (New-AsrFakeWrapperError -Status 404 -Code 'ResourceNotFound') }
            return $item.Body
        }
        $points = [regex]::Match($Path, '\A(?<item>' + [regex]::Escape($vault) + $itemPattern + ')/(?<kind>recoveryPoints|migrationRecoveryPoints)\z', $script:PathOption)
        if ($points.Success) {
            $item = Find-AsrFakeItem -Service $Service -Id $points.Groups['item'].Value
            if ($null -eq $item) { throw (New-AsrFakeWrapperError -Status 404 -Code 'ResourceNotFound') }
            $collection = $points.Groups['kind'].Value
            return @{ value = @($state.Template[$item.Template].Points | ForEach-Object { $copy = Copy-AsrFakeTree $_; $copy.id = $item.Id + '/' + $collection + '/' + $copy.name; $copy }) }
        }
        $job = [regex]::Match($Path, '\A' + [regex]::Escape($vault) + '/replicationJobs/(?<name>[^/]+)\z', $script:PathOption)
        if ($job.Success) {
            $found = @($state.Jobs.Keys | Where-Object { [string]::Equals($_, $job.Groups['name'].Value, [System.StringComparison]::OrdinalIgnoreCase) })
            if ($found.Count -eq 0) { throw (New-AsrFakeWrapperError -Status 404 -Code 'ResourceNotFound') }
            return (Get-AsrFakeJobBody -Service $Service -Job $state.Jobs[$found[0]])
        }
    }
    if ($Method -ceq 'POST') {
        $action = [regex]::Match($Path, '\A(?<item>' + [regex]::Escape($vault) + $itemPattern + ')/(?<action>testFailover|testFailoverCleanup|testMigrate|testMigrateCleanup)\z', $script:PathOption)
        if ($action.Success) {
            $item = Find-AsrFakeItem -Service $Service -Id $action.Groups['item'].Value
            if ($null -eq $item) { throw (New-AsrFakeWrapperError -Status 404 -Code 'ResourceNotFound') }
            $word = $action.Groups['action'].Value
            $isMigrationAction = $word -ilike 'testMigrate*'
            if ($isMigrationAction -ne ($item.Kind -ceq 'migration')) { throw (New-AsrFakeWrapperError -Status 404 -Code 'ResourceNotFound') }
            if ($word -ilike '*Cleanup') { return (Invoke-AsrFakeCleanup -Service $Service -Item $item -Body $Body) }
            return (Invoke-AsrFakeStart -Service $Service -Item $item -Body $Body)
        }
        if ($Path -ieq '/providers/Microsoft.ResourceGraph/resources') { return (Invoke-AsrFakeGraph -Service $Service -Body $Body) }
    }
    if ($Method -ceq 'PATCH') {
        $tags = [regex]::Match($Path, '\A(?<id>/subscriptions/.+)/providers/Microsoft\.Resources/tags/default\z', $script:PathOption)
        if ($tags.Success) { return (Invoke-AsrFakeTagMerge -Service $Service -ResourceId $tags.Groups['id'].Value -Body $Body) }
    }
    throw [System.InvalidOperationException]::new("The fake service has no answer for $Method $Path.")
}

function Invoke-AsrFakeRequest {
    <#
    .SYNOPSIS
        One request to the door (Invoke-ScanAzRest) as the service answers it: the transitions that are due are applied, the call is recorded with every parameter that it bound,
        a fault that matches is raised (before or after the effect), and the route answers or throws.

    .DESCRIPTION
        Returns what the real wrapper returns: the body parsed from JSON text, or $null for an empty answer. A call that no route can answer is added to the unanswered list and throws
        an InvalidOperationException. A request after the deadline of the context (on the timeline) is refused with the deadline error, as the real wrapper refuses it.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [Parameter(Mandatory)][hashtable]$Bound, [object[]]$Extra = @())

    $state = $Service.State
    Update-AsrFakeState -Service $Service
    $method = $(if ($Bound.ContainsKey('Method')) { [string]$Bound['Method'] } else { 'GET' })
    $uri = [string]$Bound['Uri']
    $relative = $(if ($uri.StartsWith($script:HostPrefix, [System.StringComparison]::Ordinal)) { $uri.Substring($script:HostPrefix.Length) } else { $uri })
    $queryAt = $relative.IndexOf('?', [System.StringComparison]::Ordinal)
    $path = $(if ($queryAt -ge 0) { $relative.Substring(0, $queryAt) } else { $relative })
    $isJobRead = $method -ceq 'GET' -and $path -match '/replicationJobs/[^/]+\z'
    $snapshot = $(if ($method -cne 'GET' -or $isJobRead) { Get-AsrFakeSnapshot -Service $Service } else { $null })
    # A list is held in a variable and then in the record: a $(if ...) would unroll a list of one ref into the ref.
    $refCopy = @()
    $leaseCopy = @()
    if ($null -ne $snapshot) { $refCopy = @($snapshot.Refs); $leaseCopy = @($snapshot.Leases) }
    $call = [pscustomobject][ordered]@{
        Index = $state.Calls.Count; Phase = $state.Phase; At = $state.Timeline.Now; Method = $method; Uri = $uri; Path = $path; Query = $(if ($queryAt -ge 0) { $relative.Substring($queryAt + 1) } else { '' })
        Body = $(if ($Bound.ContainsKey('Body')) { $Bound['Body'] } else { $null }); UriParameter = $(if ($Bound.ContainsKey('UriParameter')) { $Bound['UriParameter'] } else { $null })
        Headers = $(if ($Bound.ContainsKey('Headers')) { $Bound['Headers'] } else { $null }); Resource = $(if ($Bound.ContainsKey('Resource')) { $Bound['Resource'] } else { $null })
        BoundKey = [string[]]@($Bound.Keys | Sort-Object); Extra = @($Extra); Refs = $refCopy; Leases = $leaseCopy; Fault = $null; Outcome = 'answered'
    }
    $state.Calls.Add($call)

    $context = $(if ($Bound.ContainsKey('Context')) { $Bound['Context'] } else { $null })
    $deadline = $(if ($null -ne $context -and $null -ne $context.PSObject.Properties['DeadlineUtc']) { $context.DeadlineUtc } else { $null })
    if ($null -ne $deadline -and $state.Timeline.Now -ge ([datetime]$deadline).ToUniversalTime()) { $call.Outcome = 'deadline'; throw (New-AsrFakeDeadlineError) }

    $fault = Find-AsrFakeFault -Service $Service -Method $method -Path $path
    $raise = {
        param($Fault)
        if ($Fault.Status -ceq 'deadline') { throw (New-AsrFakeDeadlineError) }
        throw (New-AsrFakeWrapperError -Status $Fault.Status)
    }
    if ($null -ne $fault) {
        $call.Fault = $fault
        $call.Outcome = 'fault'
        if ($fault.Effect -ceq 'none') { & $raise $fault }
        if ($fault.Effect -ceq 'foreign') {
            $item = Find-AsrFakeItem -Service $Service -Id $path.Substring(0, $path.LastIndexOf('/'))
            if ($null -ne $item) { $null = Add-AsrFakeForeignTestFailover -Service $Service -ItemId $item.Id }
            & $raise $fault
        }
    }
    try { $answer = Invoke-AsrFakeRoute -Service $Service -Method $method -Path $path -Body $(if ($Bound.ContainsKey('Body')) { $Bound['Body'] } else { $null }) }
    catch {
        if ($_.Exception -is [System.InvalidOperationException] -and $_.Exception.Message -like 'The fake service has no answer*') { $state.Unanswered.Add("$method $path"); $call.Outcome = 'unanswered' }
        elseif ($call.Outcome -ceq 'answered') { $call.Outcome = 'refused' }
        throw
    }
    if ($null -ne $fault) { & $raise $fault }
    ConvertTo-AsrFakeAnswer -Value $answer
}

function Get-AsrFakeRequestBody {
    <#
    .SYNOPSIS
        The body of the Mock of Invoke-ScanAzRest that stands for the door: it declares every parameter of the real command, so the bound ones are all recorded, and passes them with
        the ones that it could not bind to the service.
    #>
    [CmdletBinding()]
    [OutputType([scriptblock])]
    param([Parameter(Mandatory)][pscustomobject]$Service)

    $target = $Service
    $dispatch = ${function:Invoke-AsrFakeRequest}
    ({
            param($Context, $Uri, $Method, $Body, $UriParameter, $Headers, $Resource)
            # Every parameter that the call bound is handed over by name, so the record of the call is the whole set and not Method and Uri alone.
            $bound = @{}
            foreach ($key in $PSBoundParameters.Keys) { $bound[$key] = $PSBoundParameters[$key] }
            & $dispatch $target $bound @($args)
        }.GetNewClosure())
}

function Get-AsrFakeDoorParameter {
    # The parameters of the door that the body of the Mock declares, in order; a test holds them equal to the parameters of the real command.
    [CmdletBinding()]
    [OutputType([string[]])]
    param()

    [string[]]$script:DoorParameter
}

# ---- reading the state ----

function Get-AsrFakeCall {
    # The calls of the service in the order they arrived, optionally those of one method, a path pattern (a regular expression) or a phase.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [string]$Method, [string]$PathPattern, [string]$Phase)

    foreach ($call in @($Service.State.Calls)) {
        if ($PSBoundParameters.ContainsKey('Method') -and $call.Method -cne $Method) { continue }
        if ($PSBoundParameters.ContainsKey('PathPattern') -and -not [regex]::IsMatch($call.Path, $PathPattern, $script:PathOption)) { continue }
        if ($PSBoundParameters.ContainsKey('Phase') -and $call.Phase -cne $Phase) { continue }
        $call
    }
}

function Get-AsrFakeUnanswered {
    # The calls that no route could answer ("METHOD path"): a test asks for it after every case, because a handler turns the throw into failed(handler-error) and hides it.
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)][pscustomobject]$Service)

    [string[]]@($Service.State.Unanswered)
}

function Get-AsrFakeJob {
    # The jobs of the service as they are now, in the order they were created: {Name, ItemId, Scenario, State, StartUtc, EndUtc, Owner}.
    [CmdletBinding()]
    param([Parameter(Mandatory)][pscustomobject]$Service, [string]$Scenario)

    Update-AsrFakeState -Service $Service
    foreach ($job in @($Service.State.Jobs.Values)) {
        if ($PSBoundParameters.ContainsKey('Scenario') -and $job.Scenario -cne $Scenario) { continue }
        [pscustomobject]@{ Name = $job.Name; ItemId = $job.ItemId; Scenario = $job.Scenario; State = (Get-AsrFakeJobState -Service $Service -Job $job); StartUtc = $job.StartUtc; EndUtc = $job.EndUtc; Owner = $job.Owner }
    }
}

Export-ModuleMember -Function New-AsrFakeTimeline, Get-AsrFakeNowBody, Get-AsrFakeSleepBody, Set-AsrFakeCancel, Enter-AsrFakeWindow, Exit-AsrFakeWindow, New-AsrFakeService, Get-AsrFakeVaultId, Set-AsrFakePhase, Set-AsrFakeBehavior, Add-AsrFakeGroup, Add-AsrFakeNetwork, Add-AsrFakeResource, Get-AsrFakeResource, Add-AsrFakeItem, Get-AsrFakeItemBody, Set-AsrFakeCurrentJob, Add-AsrFakeFault, Add-AsrFakeForeignTestFailover, Invoke-AsrFakeRequest, Get-AsrFakeRequestBody, Get-AsrFakeDoorParameter, Get-AsrFakeCall, Get-AsrFakeUnanswered, Get-AsrFakeJob
