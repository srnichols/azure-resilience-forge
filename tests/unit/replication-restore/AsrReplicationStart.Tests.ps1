#Requires -Version 7.4
#Requires -Modules Pester

# the writes of src/scripts/dr-pipeline/lib/AsrReplication.psm1: the four start actions (test failover, its cleanup, test migration, its
# cleanup), the pending-job proof of the cleanup handlers, the replication RPO measurement, the run tags, the run lease, and the call set of the module.
# The reads, the summaries, the job wait, the budget and the scans of the source are tested by a file that is not in this repository yet.
# What it guards: a start request is one POST to one of the four action paths with the documented body, and the job that it returns is the one that the item
# shows afterwards (never one that was there before, never one of another scenario, never one that started before the request less the clock skew), for
# at most 300 seconds on the injected clock; a request with no answer or a refusal raises its own typed error and adopts nothing, and no read follows it;
# a cleanup of an item that lists no cleanup operation sends nothing; the pending-job proof reads true only for the job that started the test failover;
# the RPO is the largest one reported and never a guess; the tags are merged and never replaced; the lease is written whole under its documented name and
# never loses a job name; every call that the module can make is in the call set, and no write but the four actions and the tags merge exists.
# Every test writes only under $TestDrive; every call goes through the mocked Invoke-ScanAzRest; the sleeps go to a fake clock.

BeforeDiscovery {
    # The tables of cases of -ForEach are built at discovery: the test support (functions only) is needed there as well as in BeforeAll.
    . (Join-Path $PSScriptRoot '..' '..' 'replication-restore' 'AsrTestSupport.ps1')
    # The It blocks discard results with `$null = ...`, which tests/unit/meta reads as a variable that only run-phase blocks assign, and the tables of cases hold $null as a value. This discard
    # in discovery tells the rule that $null is no such variable; every other name is still checked.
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
    Import-Module (Join-Path $script:Lib 'StageModule.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $script:Lib 'AsrReplication.psm1') -ErrorAction Stop

    function Get-Failure {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { [void](& $Script) }
        catch { return $_ }
        $null
    }

    function Show-ScenarioAfterPost {
        # The service shows a scenario on the item from the AfterReads-th read that follows a POST; the start is OffsetSeconds after the request.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The closure that the function builds reads them.')]
        param(
            [Parameter(Mandatory)][pscustomobject]$World,
            [Parameter(Mandatory)][AllowEmptyString()][string]$Scenario,
            [Parameter(Mandatory)][datetime]$Request,
            [int]$AfterReads = 1,
            [double]$OffsetSeconds = 1,
            [string]$JobName = (Get-AsrTestId -Kind 'job')
        )
        $jobId = (Get-AsrTestId -Kind 'vault') + '/replicationJobs/' + $JobName
        $startText = $Request.AddSeconds($OffsetSeconds).ToString('yyyy-MM-dd\THH:mm:ss.fff\Z', [cultureinfo]::InvariantCulture)
        $World.State.OnItemRead = { param($State, $Reads) if ($Reads -ge $AfterReads) { $State.ScenarioName = $Scenario; $State.JobId = $jobId; $State.ScenarioStart = $startText } }.GetNewClosure()
    }

    function Install-MigrationItem {
        # A migration item behind the world: it shows its cleanup operation as allowed and a currentJob that a POST of a test migration makes visible.
        param([Parameter(Mandatory)][pscustomobject]$World)
        $migration = @{ Operations = @('TestMigrateCleanup'); Scenario = 'None'; JobId = $null; Start = '1753-01-01T00:00:00Z'; Reads = 0; Posted = 0; OnRead = $null }
        $item = Get-AsrTestId -Kind 'migrationItem'
        Add-AsrFakeRoute -World $World -Method GET -Pattern '/replicationMigrationItems/[^/]+$' -Reply ({
                $migration.Reads++
                if ($migration.Posted -gt 0 -and $null -ne $migration.OnRead) { & $migration.OnRead $migration $migration.Reads }
                @{ id = $item; name = 'vm-mig-01'; properties = @{ allowedOperations = @($migration.Operations); currentJob = @{ jobName = $migration.Scenario; jobId = $migration.JobId; startTime = $migration.Start } } }
            }.GetNewClosure())
        Add-AsrFakeRoute -World $World -Method POST -Pattern '/(?:testMigrate|testMigrateCleanup)$' -Reply ({ $migration.Posted++; $migration.Reads = 0; $null }.GetNewClosure())
        $migration
    }

    function Show-MigrationJobAfterPost {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The closure that the function builds reads them.')]
        param([Parameter(Mandatory)][hashtable]$Migration, [Parameter(Mandatory)][string]$Scenario, [Parameter(Mandatory)][datetime]$Request, [double]$OffsetSeconds = 1, [string]$JobName = (Get-AsrTestId -Kind 'job'))
        $jobId = (Get-AsrTestId -Kind 'vault') + '/replicationJobs/' + $JobName
        $startText = $Request.AddSeconds($OffsetSeconds).ToString('yyyy-MM-dd\THH:mm:ss.fff\Z', [cultureinfo]::InvariantCulture)
        $Migration.OnRead = { param($State) $State.Scenario = $Scenario; $State.JobId = $jobId; $State.Start = $startText }.GetNewClosure()
    }

    function New-ItemSummary {
        # The summary of the item of a world, as ConvertTo-AsrItemSummary reads it from the JSON that the service sends.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
        param([Parameter(Mandatory)][hashtable]$State, [string]$Id = (Get-AsrTestId -Kind 'item'))
        ConvertTo-AsrItemSummary -Item (ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject (New-AsrItemBody -State $State -Id $Id) -Depth 20))
    }

    function ConvertTo-BodyObject {
        param([Parameter(Mandatory)][AllowNull()][object]$Body)
        ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Body -Depth 20)
    }
}

AfterAll {
    Exit-NoAzureGuard -Saved $script:NoAzure
    Remove-ModuleLoadedSince -Before $script:ModuleNamesBefore -RepoRoot $script:RepoRoot
}

Describe 'Start-AsrTestFailover' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Clock = New-AsrFakeClock
        Install-AsrFakeClock -Clock $script:Clock
        $script:Context = New-AsrTestContext
        $script:Item = Get-AsrTestId -Kind 'item'
        $script:Network = Get-AsrTestId -Kind 'network'
        $script:JobName = Get-AsrTestId -Kind 'job'
        $script:Point = $script:Item + '/recoveryPoints/rp-5'
        $script:Start = { param($Point) Start-AsrTestFailover -Context $script:Context -ItemId $script:Item -NetworkId $script:Network -RecoveryPointId $Point -Kind a2a }
    }

    It 'sends one POST to the testFailover path of the item with the documented body, and returns the job name that the item then shows' {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailover' -Request $script:Clock.Start
        $name = & $script:Start $script:Point
        $name | Should -BeExactly $script:JobName
        $posts = @(Get-AsrWorldCall -World $script:World -Method POST)
        $posts.Count | Should -Be 1
        $posts[0].Path | Should -BeExactly ($script:Item + '/testFailover')
        $posts[0].Query | Should -BeExactly 'api-version=2026-07-01'
        $posts[0].Uri | Should -BeExactly ('https://management.azure.com' + $script:Item + '/testFailover?api-version=2026-07-01')
        $body = ConvertTo-BodyObject -Body $posts[0].Body
        @($body.PSObject.Properties.Name) | Should -Be @('properties')
        @($body.properties.PSObject.Properties.Name) | Should -Be @('failoverDirection', 'networkType', 'networkId', 'providerSpecificDetails')
        $body.properties.failoverDirection | Should -BeExactly 'PrimaryToRecovery'
        $body.properties.networkType | Should -BeExactly 'VmNetworkAsInput'
        $body.properties.networkId | Should -BeExactly $script:Network
        @($body.properties.providerSpecificDetails.PSObject.Properties.Name) | Should -Be @('instanceType', 'recoveryPointId')
        $body.properties.providerSpecificDetails.instanceType | Should -BeExactly 'A2A'
        $body.properties.providerSpecificDetails.recoveryPointId | Should -BeExactly $script:Point
    }

    It 'sends a null recovery point as null, which is the latest point, and keeps the member in the body' {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailover' -Request $script:Clock.Start
        $null = & $script:Start $null
        $body = ConvertTo-BodyObject -Body (Get-AsrWorldCall -World $script:World -Method POST)[0].Body
        $body.properties.providerSpecificDetails.PSObject.Properties['recoveryPointId'] | Should -Not -BeNullOrEmpty
        $body.properties.providerSpecificDetails.recoveryPointId | Should -BeNullOrEmpty
    }

    # the body of Test Failover is properties { failoverDirection, networkType, networkId, providerSpecificDetails { instanceType A2A,
    # recoveryPointId, cloudServiceCreationOption } }. There is no recoveryPointId and no cloudServiceCreationOption at the level of properties; for the latest point "null should be passed";
    # whether the id of a point is its full resource id or its name is not stated for A2A (the sister operations pass the full id), so the full id is sent; the values of networkType and
    # failoverDirection are not listed for A2A (VmNetworkAsInput and PrimaryToRecovery come from the samples of other kinds), and cloudServiceCreationOption is optional and not sent.
    # All of that is unverified: no live call has answered it.
    It 'sends the body of the Learn page for an A2A test failover: <Label>' -ForEach @(
        @{ Label = 'JSON null for the latest recovery point'; Latest = $true }, @{ Label = 'the full id of a given recovery point'; Latest = $false }
    ) {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailover' -Request $script:Clock.Start
        $null = & $script:Start $(if ($Latest) { $null } else { $script:Point })
        $body = (Get-AsrWorldCall -World $script:World -Method POST)[0].Body
        $point = $(if ($Latest) { 'null' } else { '"' + $script:Point + '"' })
        (ConvertTo-Json -InputObject $body -Depth 20 -Compress) | Should -BeExactly ('{"properties":{"failoverDirection":"PrimaryToRecovery","networkType":"VmNetworkAsInput","networkId":"' + $script:Network + '","providerSpecificDetails":{"instanceType":"A2A","recoveryPointId":' + $point + '}}}')
        $parsed = ConvertTo-BodyObject -Body $body
        $parsed.properties.PSObject.Properties['recoveryPointId'] | Should -BeNullOrEmpty
        $parsed.properties.PSObject.Properties['cloudServiceCreationOption'] | Should -BeNullOrEmpty
        $parsed.properties.providerSpecificDetails.PSObject.Properties['cloudServiceCreationOption'] | Should -BeNullOrEmpty
    }

    It 'accepts the answer of the service to the request whether it is the item (200) or nothing (202)' -ForEach @(
        @{ Label = '200 with the item'; Answer = { @{ id = (Get-AsrTestId -Kind 'item'); properties = @{ allowedOperations = @('TestFailoverCleanup') } } } }
        @{ Label = '202 with no body'; Answer = { $null } }
    ) {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailover' -Request $script:Clock.Start
        $state = $script:World.State
        $answer = $Answer
        Add-AsrFakeRoute -World $script:World -Method POST -Pattern '/testFailover$' -Reply ({ $state.ItemReads = 0; $state.PostCount++; & $answer }.GetNewClosure())
        (& $script:Start $script:Point) | Should -BeExactly $script:JobName
    }

    It 'posts first and reads only the item after it: no read before the request, and no operation URL' {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailover' -Request $script:Clock.Start -AfterReads 2
        $null = & $script:Start $script:Point
        $methods = @($script:World.Calls | ForEach-Object { $_.Method })
        $methods | Should -Be @('POST', 'GET', 'GET')
        @($script:World.Calls | Select-Object -Skip 1 | ForEach-Object { $_.Path } | Sort-Object -Unique) | Should -Be @($script:Item)
        @($script:World.Calls | Where-Object { $_.Uri -notlike 'https://management.azure.com/subscriptions/*' }).Count | Should -Be 0
    }

    It 'confirms at once when the first read shows the job: no sleep' {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailover' -Request $script:Clock.Start
        $null = & $script:Start $script:Point
        $script:Clock.Sleeps.Count | Should -Be 0
        @(Get-AsrWorldCall -World $script:World -Method GET).Count | Should -Be 1
    }

    It 'reads again every 5 seconds until the item shows the job, and returns it' {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailover' -Request $script:Clock.Start -AfterReads 4
        (& $script:Start $script:Point) | Should -BeExactly $script:JobName
        $script:Clock.Sleeps | Should -Be @(5, 5, 5)
        @(Get-AsrWorldCall -World $script:World -Method GET).Count | Should -Be 4
    }

    It 'raises Asr.JobUnconfirmed when the item never shows a job, after 300 seconds and not before, and adopts nothing' {
        $failure = Get-Failure { & $script:Start $script:Point }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobUnconfirmed'
        $failure.Exception.SecondsWaited | Should -Be 300
        $script:Clock.Sleeps.Count | Should -Be 60
        @($script:Clock.Sleeps | Where-Object { $_ -ne 5 }).Count | Should -Be 0
        ($script:Clock.Now - $script:Clock.Start).TotalSeconds | Should -Be 300
        @(Get-AsrWorldCall -World $script:World -Method POST).Count | Should -Be 1
        @(Get-AsrWorldCall -World $script:World -Method GET).Count | Should -Be 61
    }

    It 'confirms a job that shows on the last read of the 300 seconds' {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailover' -Request $script:Clock.Start -AfterReads 61
        (& $script:Start $script:Point) | Should -BeExactly $script:JobName
        ($script:Clock.Now - $script:Clock.Start).TotalSeconds | Should -Be 300
    }

    It 'does not wait for a job that shows one read later than the 300 seconds' {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailover' -Request $script:Clock.Start -AfterReads 62
        { & $script:Start $script:Point } | Should -Throw -ErrorId 'Asr.JobUnconfirmed'
    }

    It 'ends at the deadline of the context when it is earlier than the 300 seconds, with the last sleep cut to what is left' {
        $script:Context = New-AsrTestContext -DeadlineUtc $script:Clock.Start.AddSeconds(42)
        $failure = Get-Failure { & $script:Start $script:Point }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobUnconfirmed'
        $failure.Exception.SecondsWaited | Should -Be 42
        $script:Clock.Sleeps[-1] | Should -Be 2
        ($script:Clock.Sleeps | Measure-Object -Sum).Sum | Should -Be 42
        $script:Clock.Now | Should -Be $script:Clock.Start.AddSeconds(42)
    }

    It 'keeps the 300 seconds when the deadline of the context is later' {
        $script:Context = New-AsrTestContext -DeadlineUtc $script:Clock.Start.AddHours(3)
        $failure = Get-Failure { & $script:Start $script:Point }
        $failure.Exception.SecondsWaited | Should -Be 300
    }

    It 'reads once and does not sleep when the deadline of the context has passed already' {
        $script:Context = New-AsrTestContext -DeadlineUtc $script:Clock.Start.AddSeconds(-1)
        { & $script:Start $script:Point } | Should -Throw -ErrorId 'Asr.JobUnconfirmed'
        $script:Clock.Sleeps.Count | Should -Be 0
        @(Get-AsrWorldCall -World $script:World -Method GET).Count | Should -Be 1
    }

    It 'never adopts the scenario <Scenario>: it is not the test failover' -ForEach @(
        @{ Scenario = 'TestFailoverCleanup' }, @{ Scenario = 'None' }, @{ Scenario = 'PlannedFailover' }, @{ Scenario = 'TestMigrate' }, @{ Scenario = '' }, @{ Scenario = 'TestFailover2' }
    ) {
        Show-ScenarioAfterPost -World $script:World -Scenario $Scenario -Request $script:Clock.Start
        { & $script:Start $script:Point } | Should -Throw -ErrorId 'Asr.JobUnconfirmed'
    }

    It 'compares the scenario name without regard to letter case' {
        Show-ScenarioAfterPost -World $script:World -Scenario 'testfailover' -Request $script:Clock.Start
        (& $script:Start $script:Point) | Should -BeExactly $script:JobName
    }

    It 'adopts a scenario that started <Offset> seconds after the request: <Outcome>' -ForEach @(
        @{ Offset = 1; Outcome = 'a job' }, @{ Offset = 0; Outcome = 'a job' }, @{ Offset = -60; Outcome = 'a job' }, @{ Offset = -119; Outcome = 'a job' }, @{ Offset = -120; Outcome = 'a job' }
        @{ Offset = -120.5; Outcome = 'nothing' }, @{ Offset = -121; Outcome = 'nothing' }, @{ Offset = -600; Outcome = 'nothing' }, @{ Offset = -86400; Outcome = 'nothing' }
    ) {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailover' -Request $script:Clock.Start -OffsetSeconds $Offset
        if ($Outcome -eq 'a job') { (& $script:Start $script:Point) | Should -BeExactly $script:JobName }
        else { { & $script:Start $script:Point } | Should -Throw -ErrorId 'Asr.JobUnconfirmed' }
    }

    It 'never adopts the job of an earlier test failover that the item still shows (the 1753 default start and a start of hours ago)' -ForEach @(
        @{ Start = '1753-01-01T00:00:00Z' }, @{ Start = '2026-11-07T08:00:00Z' }
    ) {
        $script:World.State.ScenarioName = 'TestFailover'
        $script:World.State.JobId = (Get-AsrTestId -Kind 'vault') + '/replicationJobs/old-job-1'
        $script:World.State.ScenarioStart = $Start
        { & $script:Start $script:Point } | Should -Throw -ErrorId 'Asr.JobUnconfirmed'
    }

    It 'never adopts a scenario that has no job, a start that is not a time, or no start' -ForEach @(
        @{ JobId = $null; Start = '2026-11-07T12:00:01Z' }, @{ JobId = ''; Start = '2026-11-07T12:00:01Z' }, @{ JobId = 'bad name/'; Start = '2026-11-07T12:00:01Z' }
        @{ JobId = 'job-x'; Start = 'not-a-time' }, @{ JobId = 'job-x'; Start = '2026-11-07T12:00:01' }, @{ JobId = 'job-x'; Start = $null }
    ) {
        $script:World.State.ScenarioName = 'TestFailover'
        $script:World.State.JobId = $JobId
        $script:World.State.ScenarioStart = $Start
        { & $script:Start $script:Point } | Should -Throw -ErrorId 'Asr.JobUnconfirmed'
    }

    It 'takes the job name from the last segment of a full job id and from a bare name' -ForEach @(
        @{ JobId = '/subscriptions/x/resourceGroups/g/providers/Microsoft.RecoveryServices/vaults/v/replicationJobs/job-9'; Expected = 'job-9' }, @{ JobId = 'job-8'; Expected = 'job-8' }
    ) {
        $script:World.State.OnItemRead = { param($State) $State.ScenarioName = 'TestFailover'; $State.JobId = $JobId; $State.ScenarioStart = $script:Clock.Start.AddSeconds(1).ToString('o') }
        (& $script:Start $script:Point) | Should -BeExactly $Expected
    }

    It 'goes on when a confirming read gets no answer, and returns the job once it shows' {
        $script:World.State.OnItemRead = {
            param($State, $Reads)
            if ($Reads -le 2) { throw (New-AsrWrapperError -Status 503 -Code 'ServiceUnavailable') }
            $State.ScenarioName = 'TestFailover'; $State.JobId = 'job-after-outage'; $State.ScenarioStart = $script:Clock.Start.AddSeconds(1).ToString('o')
        }
        (& $script:Start $script:Point) | Should -BeExactly 'job-after-outage'
        $script:Clock.Sleeps | Should -Be @(5, 5)
    }

    It 'goes on after a confirming read with no status, and ends at the bound with Asr.JobUnconfirmed when no read ever answers' {
        $script:World.State.OnItemRead = { throw (New-AsrWrapperError -Status $null) }
        $failure = Get-Failure { & $script:Start $script:Point }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobUnconfirmed'
        ($script:Clock.Now - $script:Clock.Start).TotalSeconds | Should -Be 300
    }

    It 'passes the error of a confirming read on at once when it is not a missing answer: <Status> is <ErrorId>' -ForEach @(
        @{ Status = 403; ErrorId = 'Asr.Forbidden' }, @{ Status = 404; ErrorId = 'Asr.NotFound' }, @{ Status = 409; ErrorId = 'Asr.Conflict' }, @{ Status = 400; ErrorId = 'Asr.Refused' }
    ) {
        $script:World.State.OnItemRead = { throw (New-AsrWrapperError -Status $Status -Code 'x') }
        { & $script:Start $script:Point } | Should -Throw -ErrorId $ErrorId
        $script:Clock.Sleeps.Count | Should -Be 0
    }

    It 'raises <ErrorId> for the status <Status> of the POST, with the status and the service code, and reads nothing after it' -ForEach @(
        @{ Status = 400; ErrorId = 'Asr.Refused' }, @{ Status = 401; ErrorId = 'Asr.Forbidden' }, @{ Status = 403; ErrorId = 'Asr.Forbidden' }, @{ Status = 404; ErrorId = 'Asr.NotFound' }
        @{ Status = 409; ErrorId = 'Asr.Conflict' }, @{ Status = 412; ErrorId = 'Asr.Refused' }, @{ Status = 429; ErrorId = 'Asr.Refused' }, @{ Status = 500; ErrorId = 'Asr.NoResponse' }
        @{ Status = 502; ErrorId = 'Asr.NoResponse' }, @{ Status = 503; ErrorId = 'Asr.NoResponse' }, @{ Status = 504; ErrorId = 'Asr.NoResponse' }
    ) {
        Add-AsrFakeRoute -World $script:World -Method POST -Pattern '/testFailover$' -Reply { throw (New-AsrWrapperError -Status $Status -Code 'ServiceCode9') }
        $failure = Get-Failure { & $script:Start $script:Point }
        $failure.FullyQualifiedErrorId | Should -BeExactly $ErrorId
        $failure.Exception.StatusCode | Should -Be $Status
        $failure.Exception.ServiceErrorCode | Should -BeExactly 'ServiceCode9'
        @($script:World.Calls | ForEach-Object { $_.Method }) | Should -Be @('POST')
        $script:Clock.Sleeps.Count | Should -Be 0
    }

    It 'raises Asr.NoResponse for a lost response and for the deadline, and reads nothing after it' -ForEach @(
        @{ Label = 'no status'; Record = { New-AsrWrapperError -Status $null } }
        @{ Label = 'the deadline'; Record = { [System.Management.Automation.ErrorRecord]::new([ScanDeadlineExceeded]::new('deadline'), 'ScanDeadlineExceeded', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null) } }
    ) {
        $record = & $Record
        Add-AsrFakeRoute -World $script:World -Method POST -Pattern '/testFailover$' -Reply { throw $record }.GetNewClosure()
        $failure = Get-Failure { & $script:Start $script:Point }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.NoResponse'
        $failure.Exception.StatusCode | Should -BeNullOrEmpty
        @($script:World.Calls | ForEach-Object { $_.Method }) | Should -Be @('POST')
    }

    It 'adopts no pending job after a refusal or a lost response, although the item shows one that is fresh' -ForEach @(
        @{ Status = 503 }, @{ Status = 409 }, @{ Status = $null }
    ) {
        $script:World.State.ScenarioName = 'TestFailover'
        $script:World.State.JobId = (Get-AsrTestId -Kind 'vault') + '/replicationJobs/fresh-job-1'
        $script:World.State.ScenarioStart = $script:Clock.Start.AddSeconds(1).ToString('o')
        Add-AsrFakeRoute -World $script:World -Method POST -Pattern '/testFailover$' -Reply { throw (New-AsrWrapperError -Status $Status) }
        $failure = Get-Failure { & $script:Start $script:Point }
        $failure.FullyQualifiedErrorId | Should -Not -BeExactly 'Asr.JobUnconfirmed'
        $failure.Exception.JobName | Should -BeNullOrEmpty
        @($script:World.Calls | Where-Object { [string]::Equals($_.Method, 'GET', [System.StringComparison]::Ordinal) }).Count | Should -Be 0
    }

    It 'never lets the message or the text of a refused POST reach the error' {
        Add-AsrFakeRoute -World $script:World -Method POST -Pattern '/testFailover$' -Reply { throw (New-AsrWrapperError -Status 400 -Code 'BadRequest' -Message 'ERROR: {"message":"body-marker-that-must-not-travel vm-secret"}') }
        $failure = Get-Failure { & $script:Start $script:Point }
        ($failure.Exception.Message + $failure.FullyQualifiedErrorId + $failure.Exception.ServiceErrorCode) | Should -Not -Match 'body-marker|vm-secret'
    }

    It 'refuses a network id <Label> before any call' -ForEach @(
        @{ Label = 'of spaces'; Network = '   ' }, @{ Label = 'with a line feed'; Network = "/subscriptions/x`n" }, @{ Label = 'with a control character'; Network = "/subscriptions/x$([char]7)" }
    ) {
        { Start-AsrTestFailover -Context $script:Context -ItemId $script:Item -NetworkId $Network -RecoveryPointId $null -Kind a2a } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses an empty network id before any call' {
        { Start-AsrTestFailover -Context $script:Context -ItemId $script:Item -NetworkId '' -RecoveryPointId $null -Kind a2a } | Should -Throw
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses the kind <Kind> with Asr.KindUnsupported before any call: only a2a has a documented input' -ForEach @(
        @{ Kind = 'hyperv' }, @{ Kind = 'vmware-modernized' }, @{ Kind = 'vmware-classic' }, @{ Kind = 'azure-local' }, @{ Kind = 'other' }, @{ Kind = 'vmware-cbt' }, @{ Kind = 'a2a ' }, @{ Kind = 'unknown' }
    ) {
        { Start-AsrTestFailover -Context $script:Context -ItemId $script:Item -NetworkId $script:Network -RecoveryPointId $null -Kind $Kind } | Should -Throw -ErrorId 'Asr.KindUnsupported'
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses the recovery point <Label> before any call: it is null or a point of this item' -ForEach @(
        @{ Label = 'that is an empty text (never the latest point)'; Point = '' }
        @{ Label = 'of another item'; Point = ((Get-AsrTestId -Kind 'item2') + '/recoveryPoints/rp-5') }
        @{ Label = 'that is a bare name'; Point = 'rp-5' }
        @{ Label = 'that is not text'; Point = 5 }
        @{ Label = 'of the item with no name'; Point = ((Get-AsrTestId -Kind 'item') + '/recoveryPoints/') }
        @{ Label = 'with a line feed'; Point = ((Get-AsrTestId -Kind 'item') + "/recoveryPoints/rp-5`n") }
        @{ Label = 'that is the item itself'; Point = (Get-AsrTestId -Kind 'item') }
        @{ Label = 'of the collection of a migration item (migrationRecoveryPoints)'; Point = ((Get-AsrTestId -Kind 'item') + '/migrationRecoveryPoints/rp-5') }
    ) {
        { & $script:Start $Point } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'accepts a recovery point of the item in any letter case of the id' {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailover' -Request $script:Clock.Start
        $point = $script:Item.ToUpperInvariant() + '/RECOVERYPOINTS/rp-5'
        (& $script:Start $point) | Should -BeExactly $script:JobName
    }

    # the name after <item>/recoveryPoints/ is one path segment of the module's own token class, never a dot segment, a slash, an escape, a space or a
    # character outside the class; a prefix check alone let a climb to another vault by dot segments through into the body of a test failover.
    It 'refuses a recovery point whose name is <Label> before any call' -ForEach (Get-AsrRecoveryPointNameCase -Kind Bad) {
        { & $script:Start ($script:Item + '/recoveryPoints/' + $Name) } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'sends a recovery point whose name is <Label>' -ForEach (Get-AsrRecoveryPointNameCase -Kind Good) {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailover' -Request $script:Clock.Start
        $point = $script:Item + '/recoveryPoints/' + $Name
        (& $script:Start $point) | Should -BeExactly $script:JobName
        $posts = @(Get-AsrWorldCall -World $script:World -Method POST)
        $posts.Count | Should -Be 1
        [string]::Equals([string](ConvertTo-BodyObject -Body $posts[0].Body).properties.providerSpecificDetails.recoveryPointId, $point, [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    # a recovery point id is at most 1024 characters; the names of the fabric and the container are 260 characters so that the id of the item
    # leaves room for a name of the point and for the bound to be reached.
    It 'sends a recovery point id of 1024 characters and refuses one of 1025 before any call (length <Length>)' -ForEach @(@{ Length = 1024; Sent = $true }, @{ Length = 1025; Sent = $false }) {
        $long = 'f' * 260
        $itemName = 'v' * ($Length - 924)
        $item = (Get-AsrTestId -Kind 'vault') + '/replicationFabrics/' + $long + '/replicationProtectionContainers/' + $long + '/replicationProtectedItems/' + $itemName
        $point = $item + '/recoveryPoints/' + ('p' * 172)
        $point.Length | Should -Be $Length
        $failure = Get-Failure { Start-AsrTestFailover -Context $script:Context -ItemId $item -NetworkId $script:Network -RecoveryPointId $point -Kind a2a }
        if ($Sent) {
            $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobUnconfirmed'
            @(Get-AsrWorldCall -World $script:World -Method POST).Count | Should -Be 1
        }
        else {
            $failure.Exception | Should -BeOfType ([System.ArgumentException])
            $script:World.Calls.Count | Should -Be 0
        }
    }

    # the prefix of the point is compared without regard to culture; a zero-width space or a soft hyphen inside the collection word is no match.
    It 'refuses a recovery point whose collection word holds U+<Code> before any call' -ForEach @(@{ Code = '200B'; Mark = [string][char]0x200B }, @{ Code = '00AD'; Mark = [string][char]0x00AD }) {
        { & $script:Start ($script:Item + '/recovery' + $Mark + 'Points/rp-5') } | Should -Throw -ExceptionType ([System.ArgumentException])
        { & $script:Start ($script:Item + $Mark + '/recoveryPoints/rp-5') } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses an item id <Label> before any call' -ForEach @(
        @{ Label = 'of a migration item'; Id = (Get-AsrTestId -Kind 'migrationItem') }, @{ Label = 'of a vault'; Id = (Get-AsrTestId -Kind 'vault') }
        @{ Label = 'with a trailing slash'; Id = ((Get-AsrTestId -Kind 'item') + '/') }, @{ Label = 'with a query'; Id = ((Get-AsrTestId -Kind 'item') + '?x=1') }
        @{ Label = 'with a dot segment'; Id = ((Get-AsrTestId -Kind 'container') + '/replicationProtectedItems/..') }
    ) {
        { Start-AsrTestFailover -Context $script:Context -ItemId $Id -NetworkId $script:Network -RecoveryPointId $null -Kind a2a } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'sends nothing and returns nothing under -WhatIf' {
        $result = @(Start-AsrTestFailover -Context $script:Context -ItemId $script:Item -NetworkId $script:Network -RecoveryPointId $null -Kind a2a -WhatIf)
        $result.Count | Should -Be 0
        $script:World.Calls.Count | Should -Be 0
    }
}

Describe 'Start-AsrTestFailoverCleanup' {
    BeforeEach {
        $script:World = New-AsrWorld
        $script:World.State.Operations = @('TestFailoverCleanup')
        $script:World.State.TestFailoverState = 'WaitingForCompletion'
        Install-AsrWorld -World $script:World
        $script:Clock = New-AsrFakeClock
        Install-AsrFakeClock -Clock $script:Clock
        $script:Context = New-AsrTestContext
        $script:Item = Get-AsrTestId -Kind 'item'
        $script:JobName = 'cleanup-job-1'
        $script:RunId = 'dr-20261107-0a1b2c3d'
        $script:Cleanup = { Start-AsrTestFailoverCleanup -Context $script:Context -ItemId $script:Item -RunId $script:RunId }
    }

    It 'reads the item, posts the cleanup with the comment of the run, confirms the cleanup job and returns its name' {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailoverCleanup' -Request $script:Clock.Start -JobName $script:JobName
        (& $script:Cleanup) | Should -BeExactly $script:JobName
        @($script:World.Calls | ForEach-Object { $_.Method }) | Should -Be @('GET', 'POST', 'GET')
        $post = $script:World.Calls[1]
        $post.Path | Should -BeExactly ($script:Item + '/testFailoverCleanup')
        $post.Query | Should -BeExactly 'api-version=2026-07-01'
        $body = ConvertTo-BodyObject -Body $post.Body
        @($body.PSObject.Properties.Name) | Should -Be @('properties')
        @($body.properties.PSObject.Properties.Name) | Should -Be @('comments')
        $body.properties.comments | Should -BeExactly 'forge drill dr-20261107-0a1b2c3d'
    }

    # the body of Test Failover Cleanup is properties.comments, optional, a string of at most 1024 characters; the answers are 200 (the item)
    # and 202. What the service answers to a cleanup of an item with no pending test failover is not documented, which is why the module reads the item first and sends nothing when it
    # does not list TestFailoverCleanup (the test below this one).
    It 'sends the body of the Learn page for the cleanup of a test failover: properties.comments only, one text far below 1024 characters, also for the longest run id' {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailoverCleanup' -Request $script:Clock.Start -JobName $script:JobName
        $longest = 'a' * 40
        $null = Start-AsrTestFailoverCleanup -Context $script:Context -ItemId $script:Item -RunId $longest
        $post = @(Get-AsrWorldCall -World $script:World -Method POST)[0]
        (ConvertTo-Json -InputObject $post.Body -Depth 20 -Compress) | Should -BeExactly ('{"properties":{"comments":"forge drill ' + $longest + '"}}')
        (ConvertTo-BodyObject -Body $post.Body).properties.comments.Length | Should -BeLessOrEqual 1024
    }

    It 'accepts the answer of the service to the cleanup whether it is the item (200) or nothing (202)' -ForEach @(
        @{ Label = '200 with the item'; Answer = { @{ id = (Get-AsrTestId -Kind 'item'); properties = @{ allowedOperations = @('TestFailover'); testFailoverState = 'MarkedForDeletion' } } } }
        @{ Label = '202 with no body'; Answer = { $null } }
    ) {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailoverCleanup' -Request $script:Clock.Start -JobName $script:JobName
        $state = $script:World.State
        $answer = $Answer
        Add-AsrFakeRoute -World $script:World -Method POST -Pattern '/testFailoverCleanup$' -Reply ({ $state.ItemReads = 0; $state.PostCount++; & $answer }.GetNewClosure())
        (& $script:Cleanup) | Should -BeExactly $script:JobName
    }

    It 'returns already-clean and sends nothing when the item lists no cleanup operation: <Label>' -ForEach @(
        @{ Label = 'none at all'; Operations = @() }, @{ Label = 'only the test failover'; Operations = @('TestFailover') }
        @{ Label = 'only the cleanup of a test migration'; Operations = @('TestMigrateCleanup') }, @{ Label = 'a failover and a commit'; Operations = @('Failover', 'Commit') }
    ) {
        $script:World.State.Operations = $Operations
        (& $script:Cleanup) | Should -BeExactly 'already-clean'
        @($script:World.Calls | ForEach-Object { $_.Method }) | Should -Be @('GET')
        $script:Clock.Sleeps.Count | Should -Be 0
    }

    It 'reads the cleanup operation in any letter case' {
        $script:World.State.Operations = @('testfailovercleanup')
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailoverCleanup' -Request $script:Clock.Start -JobName $script:JobName
        (& $script:Cleanup) | Should -BeExactly $script:JobName
    }

    # an operation is the cleanup when it is the same characters: a zero-width space or a soft hyphen in the word is another operation.
    It 'is already clean, and sends nothing, when the operation holds U+<Code>' -ForEach @(@{ Code = '200B'; Mark = [string][char]0x200B }, @{ Code = '00AD'; Mark = [string][char]0x00AD }) {
        $script:World.State.Operations = @(('TestFailover' + $Mark + 'Cleanup'), ('TestFailoverCleanup' + $Mark))
        (& $script:Cleanup) | Should -BeExactly 'already-clean'
        @($script:World.Calls | ForEach-Object { $_.Method }) | Should -Be @('GET')
    }

    # a job is the one that was started when its scenario is the same characters as the one that was asked for.
    It 'does not adopt a job whose scenario name holds U+<Code>' -ForEach @(@{ Code = '200B'; Mark = [string][char]0x200B }, @{ Code = '00AD'; Mark = [string][char]0x00AD }) {
        Show-ScenarioAfterPost -World $script:World -Scenario ('TestFailoverCleanup' + $Mark) -Request $script:Clock.Start -JobName $script:JobName
        { & $script:Cleanup } | Should -Throw -ErrorId 'Asr.JobUnconfirmed'
        Show-ScenarioAfterPost -World $script:World -Scenario ('Test' + $Mark + 'FailoverCleanup') -Request $script:Clock.Start -JobName $script:JobName
        { & $script:Cleanup } | Should -Throw -ErrorId 'Asr.JobUnconfirmed'
    }

    It 'is already clean for an item whose allowed operations are missing or are not a list: <Label>' -ForEach @(
        @{ Label = 'no properties'; Item = @{ id = 'x' } }, @{ Label = 'no list'; Item = @{ id = 'x'; properties = @{} } }
        @{ Label = 'a text'; Item = @{ id = 'x'; properties = @{ allowedOperations = 'TestFailoverCleanup' } } }, @{ Label = 'a number'; Item = @{ id = 'x'; properties = @{ allowedOperations = 5 } } }
    ) {
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationProtectedItems/[^/]+$' -Reply { $Item }
        (& $script:Cleanup) | Should -BeExactly 'already-clean'
        @(Get-AsrWorldCall -World $script:World -Method POST).Count | Should -Be 0
    }

    It 'never adopts the scenario <Scenario>: it is not the cleanup' -ForEach @(
        @{ Scenario = 'TestFailover' }, @{ Scenario = 'None' }, @{ Scenario = 'TestMigrateCleanup' }, @{ Scenario = 'PlannedFailover' }
    ) {
        Show-ScenarioAfterPost -World $script:World -Scenario $Scenario -Request $script:Clock.Start -JobName $script:JobName
        { & $script:Cleanup } | Should -Throw -ErrorId 'Asr.JobUnconfirmed'
    }

    It 'adopts a cleanup scenario that started <Offset> seconds after the request: <Outcome>' -ForEach @(
        @{ Offset = 1; Outcome = 'a job' }, @{ Offset = -120; Outcome = 'a job' }, @{ Offset = -120.5; Outcome = 'nothing' }, @{ Offset = -3600; Outcome = 'nothing' }
    ) {
        Show-ScenarioAfterPost -World $script:World -Scenario 'TestFailoverCleanup' -Request $script:Clock.Start -JobName $script:JobName -OffsetSeconds $Offset
        if ($Outcome -eq 'a job') { (& $script:Cleanup) | Should -BeExactly $script:JobName }
        else { { & $script:Cleanup } | Should -Throw -ErrorId 'Asr.JobUnconfirmed' }
    }

    It 'never adopts the job of an earlier cleanup that the item still shows' {
        $script:World.State.ScenarioName = 'TestFailoverCleanup'
        $script:World.State.JobId = (Get-AsrTestId -Kind 'vault') + '/replicationJobs/old-cleanup'
        $script:World.State.ScenarioStart = '2026-11-06T09:00:00Z'
        { & $script:Cleanup } | Should -Throw -ErrorId 'Asr.JobUnconfirmed'
    }

    # the cleanup sample shows the item with the scenario None and a job named None right after the request (and TestFailoverCleanup only for a recovery plan). If the
    # service behaves so, the confirmation, which looks for the scenario TestFailoverCleanup (unverified), finds no job: the function raises Asr.JobUnconfirmed and adopts nothing. That is the
    # risk that no live call has resolved.
    It 'adopts nothing when the item shows the scenario None and a job named None after the request, as the cleanup sample does: Asr.JobUnconfirmed' {
        $script:World.State.OnItemRead = { param($State) $State.ScenarioName = 'None'; $State.JobId = (Get-AsrTestId -Kind 'vault') + '/replicationJobs/None'; $State.ScenarioStart = '1753-01-01T01:01:01Z'; $State.TestFailoverState = 'MarkedForDeletion' }
        $failure = Get-Failure { & $script:Cleanup }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobUnconfirmed'
        $failure.Exception.JobName | Should -BeNullOrEmpty
        @(Get-AsrWorldCall -World $script:World -Method POST).Count | Should -Be 1
    }

    It 'raises <ErrorId> for the status <Status> of the POST and reads nothing after it' -ForEach @(
        @{ Status = 400; ErrorId = 'Asr.Refused' }, @{ Status = 403; ErrorId = 'Asr.Forbidden' }, @{ Status = 404; ErrorId = 'Asr.NotFound' }
        @{ Status = 409; ErrorId = 'Asr.Conflict' }, @{ Status = 503; ErrorId = 'Asr.NoResponse' }, @{ Status = $null; ErrorId = 'Asr.NoResponse' }
    ) {
        Add-AsrFakeRoute -World $script:World -Method POST -Pattern '/testFailoverCleanup$' -Reply { throw (New-AsrWrapperError -Status $Status -Code 'ServiceCode9') }
        $failure = Get-Failure { & $script:Cleanup }
        $failure.FullyQualifiedErrorId | Should -BeExactly $ErrorId
        @($script:World.Calls | ForEach-Object { $_.Method }) | Should -Be @('GET', 'POST')
    }

    It 'raises <ErrorId> when the read of the item before the request fails with <Status>, and posts nothing' -ForEach @(
        @{ Status = 403; ErrorId = 'Asr.Forbidden' }, @{ Status = 404; ErrorId = 'Asr.NotFound' }, @{ Status = 500; ErrorId = 'Asr.NoResponse' }
    ) {
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationProtectedItems/[^/]+$' -Reply { throw (New-AsrWrapperError -Status $Status) }
        { & $script:Cleanup } | Should -Throw -ErrorId $ErrorId
        @(Get-AsrWorldCall -World $script:World -Method POST).Count | Should -Be 0
    }

    It 'raises Asr.Refused for an empty answer when it reads the item, and posts nothing' {
        Add-AsrFakeRoute -World $script:World -Method GET -Pattern '/replicationProtectedItems/[^/]+$' -Reply { $null }
        { & $script:Cleanup } | Should -Throw -ErrorId 'Asr.Refused'
        @(Get-AsrWorldCall -World $script:World -Method POST).Count | Should -Be 0
    }

    It 'refuses the run id <Label> before any call' -ForEach @(
        @{ Label = 'of spaces'; RunId = '   ' }, @{ Label = 'in upper case'; RunId = 'DR-1' }, @{ Label = 'with a space'; RunId = 'dr 1' }, @{ Label = 'with an underscore'; RunId = 'dr_1' }
        @{ Label = 'of 41 characters'; RunId = ('a' * 41) }, @{ Label = 'with a line feed'; RunId = "dr-1`n" }, @{ Label = 'with an invisible character'; RunId = "dr-1$([char]0x200B)" }
        @{ Label = 'that starts with a hyphen'; RunId = '-dr-1' }
    ) {
        { Start-AsrTestFailoverCleanup -Context $script:Context -ItemId $script:Item -RunId $RunId } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'accepts the run id <RunId>' -ForEach @(@{ RunId = 'a' }, @{ RunId = '0' }, @{ RunId = 'a-b' }, @{ RunId = ('a' * 40) }, @{ RunId = 'dr-20261107-0a1b2c3d' }) {
        $script:World.State.Operations = @()
        (Start-AsrTestFailoverCleanup -Context $script:Context -ItemId $script:Item -RunId $RunId) | Should -BeExactly 'already-clean'
    }

    It 'refuses an item id of a migration item before any call' {
        { Start-AsrTestFailoverCleanup -Context $script:Context -ItemId (Get-AsrTestId -Kind 'migrationItem') -RunId $script:RunId } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'sends no POST and returns nothing under -WhatIf, and still says already-clean for an item with nothing pending' {
        @(Start-AsrTestFailoverCleanup -Context $script:Context -ItemId $script:Item -RunId $script:RunId -WhatIf).Count | Should -Be 0
        @($script:World.Calls | ForEach-Object { $_.Method }) | Should -Be @('GET')
        $script:World.State.Operations = @()
        (Start-AsrTestFailoverCleanup -Context $script:Context -ItemId $script:Item -RunId $script:RunId -WhatIf) | Should -BeExactly 'already-clean'
    }
}

Describe 'Start-AsrTestMigrate and Start-AsrTestMigrateCleanup' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Migration = Install-MigrationItem -World $script:World
        $script:Clock = New-AsrFakeClock
        Install-AsrFakeClock -Clock $script:Clock
        $script:Context = New-AsrTestContext
        $script:Item = Get-AsrTestId -Kind 'migrationItem'
        $script:Network = Get-AsrTestId -Kind 'network'
        $script:JobName = 'migrate-job-1'
        $script:RunId = 'dr-20261107-0a1b2c3d'
        $script:Point = $script:Item + '/migrationRecoveryPoints/rp-3'
        $script:Migrate = { param($Point) Start-AsrTestMigrate -Context $script:Context -ItemId $script:Item -NetworkId $script:Network -RecoveryPointId $Point -Kind vmware-cbt }
        $script:MigrateCleanup = { Start-AsrTestMigrateCleanup -Context $script:Context -ItemId $script:Item -RunId $script:RunId }
    }

    It 'posts the test migration to the testMigrate path of the migration item with the agentless body, and returns the job name that the item shows' {
        Show-MigrationJobAfterPost -Migration $script:Migration -Scenario 'TestMigrate' -Request $script:Clock.Start -JobName $script:JobName
        (& $script:Migrate $script:Point) | Should -BeExactly $script:JobName
        $posts = @(Get-AsrWorldCall -World $script:World -Method POST)
        $posts.Count | Should -Be 1
        $posts[0].Path | Should -BeExactly ($script:Item + '/testMigrate')
        $posts[0].Query | Should -BeExactly 'api-version=2026-07-01'
        $body = ConvertTo-BodyObject -Body $posts[0].Body
        @($body.properties.PSObject.Properties.Name) | Should -Be @('providerSpecificDetails')
        @($body.properties.providerSpecificDetails.PSObject.Properties.Name) | Should -Be @('instanceType', 'recoveryPointId', 'networkId')
        $body.properties.providerSpecificDetails.instanceType | Should -BeExactly 'VMwareCbt'
        $body.properties.providerSpecificDetails.recoveryPointId | Should -BeExactly $script:Point
        $body.properties.providerSpecificDetails.networkId | Should -BeExactly $script:Network
    }

    # the body of Test Migrate is properties.providerSpecificDetails { instanceType VMwareCbt, recoveryPointId (required: the full id of a
    # migrationRecoveryPoints resource of the item, as the sample shows it), networkId (required: the full id of a virtual network), and the optional vmNics, osUpgradeVersion and
    # postMigrationSteps, which this module does not send }.
    It 'sends the body of the Learn page for a test migration, with the required members and no optional one' {
        Show-MigrationJobAfterPost -Migration $script:Migration -Scenario 'TestMigrate' -Request $script:Clock.Start -JobName $script:JobName
        $null = & $script:Migrate $script:Point
        $text = ConvertTo-Json -InputObject (@(Get-AsrWorldCall -World $script:World -Method POST))[0].Body -Depth 20 -Compress
        $text | Should -BeExactly ('{"properties":{"providerSpecificDetails":{"instanceType":"VMwareCbt","recoveryPointId":"' + $script:Point + '","networkId":"' + $script:Network + '"}}}')
        $script:Point | Should -Match '/replicationMigrationItems/[^/]+/migrationRecoveryPoints/[^/]+\z'
    }

    It 'accepts the answer of the service to a test migration and to its cleanup whether it is the migration item (200) or nothing (202)' -ForEach @(
        @{ Label = '200 with the item'; Answer = { @{ id = (Get-AsrTestId -Kind 'migrationItem'); properties = @{ allowedOperations = @('TestMigrateCleanup') } } } }
        @{ Label = '202 with no body'; Answer = { $null } }
    ) {
        Show-MigrationJobAfterPost -Migration $script:Migration -Scenario 'TestMigrate' -Request $script:Clock.Start -JobName $script:JobName
        $migration = $script:Migration
        $answer = $Answer
        Add-AsrFakeRoute -World $script:World -Method POST -Pattern '/(?:testMigrate|testMigrateCleanup)$' -Reply ({ $migration.Posted++; $migration.Reads = 0; & $answer }.GetNewClosure())
        (& $script:Migrate $script:Point) | Should -BeExactly $script:JobName
        Show-MigrationJobAfterPost -Migration $script:Migration -Scenario 'TestMigrateCleanup' -Request $script:Clock.Now -JobName 'migrate-cleanup-1'
        (& $script:MigrateCleanup) | Should -BeExactly 'migrate-cleanup-1'
    }

    It 'confirms the job from the current job of the migration item and never adopts another scenario: <Scenario>' -ForEach @(
        @{ Scenario = 'TestMigrateCleanup'; Adopted = $false }, @{ Scenario = 'None'; Adopted = $false }, @{ Scenario = 'TestFailover'; Adopted = $false }, @{ Scenario = 'testmigrate'; Adopted = $true }
    ) {
        Show-MigrationJobAfterPost -Migration $script:Migration -Scenario $Scenario -Request $script:Clock.Start -JobName $script:JobName
        if ($Adopted) { (& $script:Migrate $script:Point) | Should -BeExactly $script:JobName }
        else { { & $script:Migrate $script:Point } | Should -Throw -ErrorId 'Asr.JobUnconfirmed' }
    }

    It 'raises Asr.JobUnconfirmed after 300 seconds when the migration item never shows a job' {
        $failure = Get-Failure { & $script:Migrate $script:Point }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'Asr.JobUnconfirmed'
        $failure.Exception.SecondsWaited | Should -Be 300
    }

    # the recovery point of a migration item is a migrationRecoveryPoints resource of that item; the recoveryPoints collection is the one of a protected item.
    It 'refuses a test migration without a recovery point, or with a point of another item, of a protected item, or of the wrong collection, before any call' -ForEach @(
        @{ Point = $null }, @{ Point = ((Get-AsrTestId -Kind 'migrationItem') + '2/migrationRecoveryPoints/rp-3') }, @{ Point = '' }, @{ Point = ((Get-AsrTestId -Kind 'item') + '/recoveryPoints/rp-3') }
        @{ Point = ((Get-AsrTestId -Kind 'migrationItem') + '/recoveryPoints/rp-3') }, @{ Point = ((Get-AsrTestId -Kind 'item') + '/migrationRecoveryPoints/rp-3') }
        @{ Point = ((Get-AsrTestId -Kind 'migrationItem') + '/migrationRecoveryPoints/') }, @{ Point = 'rp-3' }
    ) {
        { & $script:Migrate $Point } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    # the name after <item>/migrationRecoveryPoints/ is one path segment of the module's own token class, as it is for a protected item.
    It 'refuses a recovery point whose name is <Label> for a test migration before any call' -ForEach (Get-AsrRecoveryPointNameCase -Kind Bad) {
        { & $script:Migrate ($script:Item + '/migrationRecoveryPoints/' + $Name) } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'sends a recovery point whose name is <Label> for a test migration' -ForEach (Get-AsrRecoveryPointNameCase -Kind Good) {
        Show-MigrationJobAfterPost -Migration $script:Migration -Scenario 'TestMigrate' -Request $script:Clock.Start -JobName $script:JobName
        $point = $script:Item + '/migrationRecoveryPoints/' + $Name
        (& $script:Migrate $point) | Should -BeExactly $script:JobName
        $posts = @(Get-AsrWorldCall -World $script:World -Method POST)
        $posts.Count | Should -Be 1
        [string]::Equals([string](ConvertTo-BodyObject -Body $posts[0].Body).properties.providerSpecificDetails.recoveryPointId, $point, [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'refuses the kind <Kind> with Asr.KindUnsupported before any call: only the agentless kind has an input' -ForEach @(
        @{ Kind = 'a2a' }, @{ Kind = 'hyperv' }, @{ Kind = 'vmware-modernized' }, @{ Kind = 'other' }, @{ Kind = 'VMwareCbt ' }
    ) {
        { Start-AsrTestMigrate -Context $script:Context -ItemId $script:Item -NetworkId $script:Network -RecoveryPointId $script:Point -Kind $Kind } | Should -Throw -ErrorId 'Asr.KindUnsupported'
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses the id of a protected item and a blank network before any call' {
        { Start-AsrTestMigrate -Context $script:Context -ItemId (Get-AsrTestId -Kind 'item') -NetworkId $script:Network -RecoveryPointId ((Get-AsrTestId -Kind 'item') + '/migrationRecoveryPoints/rp-3') -Kind vmware-cbt } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Start-AsrTestMigrate -Context $script:Context -ItemId $script:Item -NetworkId '  ' -RecoveryPointId $script:Point -Kind vmware-cbt } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'raises <ErrorId> for the status <Status> of the POST of the test migration and reads nothing after it' -ForEach @(
        @{ Status = 403; ErrorId = 'Asr.Forbidden' }, @{ Status = 409; ErrorId = 'Asr.Conflict' }, @{ Status = 400; ErrorId = 'Asr.Refused' }, @{ Status = 502; ErrorId = 'Asr.NoResponse' }
    ) {
        Add-AsrFakeRoute -World $script:World -Method POST -Pattern '/testMigrate$' -Reply { throw (New-AsrWrapperError -Status $Status) }
        { & $script:Migrate $script:Point } | Should -Throw -ErrorId $ErrorId
        @($script:World.Calls | ForEach-Object { $_.Method }) | Should -Be @('POST')
    }

    It 'sends nothing and returns nothing for a test migration under -WhatIf' {
        @(Start-AsrTestMigrate -Context $script:Context -ItemId $script:Item -NetworkId $script:Network -RecoveryPointId $script:Point -Kind vmware-cbt -WhatIf).Count | Should -Be 0
        $script:World.Calls.Count | Should -Be 0
    }

    It 'posts the cleanup of a test migration with the comment of the run after reading the item, and returns the cleanup job' {
        Show-MigrationJobAfterPost -Migration $script:Migration -Scenario 'TestMigrateCleanup' -Request $script:Clock.Start -JobName $script:JobName
        (& $script:MigrateCleanup) | Should -BeExactly $script:JobName
        @($script:World.Calls | ForEach-Object { $_.Method }) | Should -Be @('GET', 'POST', 'GET')
        $post = $script:World.Calls[1]
        $post.Path | Should -BeExactly ($script:Item + '/testMigrateCleanup')
        (ConvertTo-BodyObject -Body $post.Body).properties.comments | Should -BeExactly 'forge drill dr-20261107-0a1b2c3d'
    }

    # the body of Test Migrate Cleanup is properties.comments, a string of at most 1024 characters; the answers are 200 and 202 (see the test above).
    It 'sends the body of the Learn page for the cleanup of a test migration: properties.comments, one text that is far below 1024 characters' {
        Show-MigrationJobAfterPost -Migration $script:Migration -Scenario 'TestMigrateCleanup' -Request $script:Clock.Start -JobName $script:JobName
        $longest = 'a' * 40
        $null = Start-AsrTestMigrateCleanup -Context $script:Context -ItemId $script:Item -RunId $longest
        $post = @(Get-AsrWorldCall -World $script:World -Method POST)[0]
        (ConvertTo-Json -InputObject $post.Body -Depth 20 -Compress) | Should -BeExactly ('{"properties":{"comments":"forge drill ' + $longest + '"}}')
        (ConvertTo-BodyObject -Body $post.Body).properties.comments.Length | Should -BeLessOrEqual 1024
    }

    It 'returns already-clean and sends nothing when the migration item lists no cleanup operation: <Label>' -ForEach @(
        @{ Label = 'none'; Operations = @() }, @{ Label = 'the cleanup of a test failover'; Operations = @('TestFailoverCleanup') }, @{ Label = 'a migration'; Operations = @('Migrate') }
    ) {
        $script:Migration.Operations = $Operations
        (& $script:MigrateCleanup) | Should -BeExactly 'already-clean'
        @(Get-AsrWorldCall -World $script:World -Method POST).Count | Should -Be 0
    }

    It 'never adopts the scenario <Scenario> as the job of the cleanup of a test migration' -ForEach @(@{ Scenario = 'TestMigrate' }, @{ Scenario = 'None' }, @{ Scenario = 'TestFailoverCleanup' }) {
        Show-MigrationJobAfterPost -Migration $script:Migration -Scenario $Scenario -Request $script:Clock.Start -JobName $script:JobName
        { & $script:MigrateCleanup } | Should -Throw -ErrorId 'Asr.JobUnconfirmed'
    }

    It 'refuses an id of a protected item and a run id that is not one, for the cleanup of a test migration, before any call' {
        { Start-AsrTestMigrateCleanup -Context $script:Context -ItemId (Get-AsrTestId -Kind 'item') -RunId $script:RunId } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Start-AsrTestMigrateCleanup -Context $script:Context -ItemId $script:Item -RunId 'Bad Run' } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'sends no POST and returns nothing for the cleanup of a test migration under -WhatIf' {
        @(Start-AsrTestMigrateCleanup -Context $script:Context -ItemId $script:Item -RunId $script:RunId -WhatIf).Count | Should -Be 0
        @(Get-AsrWorldCall -World $script:World -Method POST).Count | Should -Be 0
    }
}

Describe 'Test-AsrPendingJob' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:State = $script:World.State
        $script:State.Operations = @('TestFailoverCleanup')
        $script:State.TestFailoverState = 'WaitingForCompletion'
        $script:State.ScenarioName = 'TestFailover'
        $script:State.JobId = (Get-AsrTestId -Kind 'vault') + '/replicationJobs/job-abc-1'
        $script:State.ScenarioStart = '2026-11-07T11:00:00Z'
        $script:RawItem = { ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject (New-AsrItemBody -State $script:State -Id (Get-AsrTestId -Kind 'item')) -Depth 20) }
    }

    It 'is pending and matches for the job that started the test failover: <Form>' -ForEach @(@{ Form = 'summary' }, @{ Form = 'raw item' }) {
        $item = $(if ($Form -eq 'summary') { New-ItemSummary -State $script:State } else { & $script:RawItem })
        $result = Test-AsrPendingJob -Item $item -JobId 'job-abc-1'
        $result.Pending | Should -BeTrue
        $result.JobMatches | Should -BeTrue
        $result.CurrentJobName | Should -BeExactly 'job-abc-1'
        $result.State | Should -BeExactly 'WaitingForCompletion'
        $result.Pending | Should -BeOfType ([bool])
        $result.JobMatches | Should -BeOfType ([bool])
    }

    It 'returns the four members in the order of the contract' {
        @((Test-AsrPendingJob -Item (New-ItemSummary -State $script:State) -JobId 'job-abc-1').PSObject.Properties.Name) | Should -Be @('Pending', 'JobMatches', 'CurrentJobName', 'State')
    }

    It 'compares the job name without regard to letter case, for a summary and for a raw item' {
        (Test-AsrPendingJob -Item (New-ItemSummary -State $script:State) -JobId 'JOB-ABC-1').JobMatches | Should -BeTrue
        (Test-AsrPendingJob -Item (& $script:RawItem) -JobId 'Job-Abc-1').JobMatches | Should -BeTrue
    }

    It 'is pending but does not match another job name: <JobId>' -ForEach @(
        @{ JobId = 'job-abc' }, @{ JobId = 'job-abc-12' }, @{ JobId = 'job-abc-2' }, @{ JobId = ' job-abc-1' }, @{ JobId = 'job-abc-1 ' }, @{ JobId = "job-abc-1`n" }
        @{ JobId = "job-abc-1$([char]0x200B)" }, @{ JobId = '' }, @{ JobId = '   ' }, @{ JobId = $null }, @{ JobId = 5 }, @{ JobId = @('job-abc-1') }, @{ JobId = 'job-abc-1/x' }
    ) {
        $result = Test-AsrPendingJob -Item (New-ItemSummary -State $script:State) -JobId $JobId
        $result.Pending | Should -BeTrue
        $result.JobMatches | Should -BeFalse
        $result.CurrentJobName | Should -BeExactly 'job-abc-1'
    }

    It 'is not pending, and never matches, when the item lists no cleanup operation: <Label>' -ForEach @(
        @{ Label = 'none'; Operations = @() }, @{ Label = 'only the test failover'; Operations = @('TestFailover') }, @{ Label = 'only the cleanup of a test migration'; Operations = @('TestMigrateCleanup') }
    ) {
        $script:State.Operations = $Operations
        foreach ($item in @((New-ItemSummary -State $script:State), (& $script:RawItem))) {
            $result = Test-AsrPendingJob -Item $item -JobId 'job-abc-1'
            $result.Pending | Should -BeFalse
            $result.JobMatches | Should -BeFalse
        }
    }

    It 'is not pending when the item names no current job, although it lists the cleanup operation' {
        $script:State.JobId = $null
        foreach ($item in @((New-ItemSummary -State $script:State), (& $script:RawItem))) {
            $result = Test-AsrPendingJob -Item $item -JobId 'job-abc-1'
            $result.Pending | Should -BeFalse
            $result.JobMatches | Should -BeFalse
            $result.CurrentJobName | Should -BeExactly ''
        }
    }

    # after a cleanup the item names the job None (currentScenario.jobId ends /replicationJobs/None) and its allowed operations may still list the cleanup for a moment. None is no job: the item is not pending through it, its CurrentJobName reads empty, and a caller that asks for the word None, or for any other name, never matches it.
    It 'is not pending through the job None, although the item lists the cleanup operation: <Form>' -ForEach @(@{ Form = 'summary' }, @{ Form = 'raw item' }, @{ Form = 'summary that carries the word' }) {
        $script:State.ScenarioName = 'TestFailoverCleanup'
        $script:State.JobId = (Get-AsrTestId -Kind 'vault') + '/replicationJobs/None'
        $script:State.TestFailoverState = 'MarkedForDeletion'
        $item = switch ($Form) {
            'summary' { New-ItemSummary -State $script:State }
            'raw item' { & $script:RawItem }
            default { [pscustomobject]@{ AllowedOperations = [string[]]@('TestFailoverCleanup'); CurrentJobName = 'None'; TestFailoverState = 'MarkedForDeletion' } }
        }
        foreach ($asked in @('None', 'job-abc-1', '', $null)) {
            $result = Test-AsrPendingJob -Item $item -JobId $asked
            $result.Pending | Should -BeFalse -Because "it was asked for '$asked'"
            $result.JobMatches | Should -BeFalse -Because "it was asked for '$asked'"
            $result.CurrentJobName | Should -BeExactly '' -Because "it was asked for '$asked'"
        }
    }

    It 'is not pending through the job None for a migration item either: <Form>' -ForEach @(@{ Form = 'raw item' }, @{ Form = 'summary that carries the word' }) {
        $item = $(if ($Form -eq 'raw item') { @{ id = 'x'; properties = @{ allowedOperations = @('TestMigrateCleanup'); testMigrateState = 'TestMigrationCleanupInProgress'; currentJob = @{ jobName = 'None'; jobId = '/a/replicationJobs/None'; startTime = '1753-01-01T01:01:01Z' } } } } else { [pscustomobject]@{ AllowedOperations = [string[]]@('TestMigrateCleanup'); CurrentJobName = 'None'; TestFailoverState = 'None' } })
        foreach ($asked in @('None', 'mig-job-7', '')) {
            $result = Test-AsrPendingJob -Item $item -JobId $asked -Kind migration
            $result.Pending | Should -BeFalse -Because "it was asked for '$asked'"
            $result.JobMatches | Should -BeFalse -Because "it was asked for '$asked'"
            $result.CurrentJobName | Should -BeExactly '' -Because "it was asked for '$asked'"
        }
    }

    # A documented choice: the quotes show one spelling, so only the exact word None is no job. An item whose job is named none or NONE is pending with that name, and one whose job only has None in its name
    # as well; a caller that asks for the word None never matches them (the word is no job), and one that asks for the name as it is spelled does.
    It 'is pending through a job named <Name>, and only a caller that asks for that name matches it' -ForEach @(
        @{ Name = 'none' }, @{ Name = 'NONE' }, @{ Name = 'None1' }, @{ Name = 'NoneX' }, @{ Name = 'xNone' }, @{ Name = 'None-1' }
    ) {
        $script:State.JobId = (Get-AsrTestId -Kind 'vault') + '/replicationJobs/' + $Name
        foreach ($item in @((New-ItemSummary -State $script:State), (& $script:RawItem))) {
            $result = Test-AsrPendingJob -Item $item -JobId $Name
            $result.Pending | Should -BeTrue
            $result.JobMatches | Should -BeTrue
            $result.CurrentJobName | Should -BeExactly $Name
            (Test-AsrPendingJob -Item $item -JobId 'job-abc-1').JobMatches | Should -BeFalse
            (Test-AsrPendingJob -Item $item -JobId 'None').JobMatches | Should -BeFalse
        }
    }

    It 'reads the migration operation for -Kind migration and the failover operation otherwise' {
        $summary = [pscustomobject]@{ AllowedOperations = [string[]]@('TestMigrateCleanup'); CurrentJobName = 'mig-job-1'; TestFailoverState = 'None' }
        (Test-AsrPendingJob -Item $summary -JobId 'mig-job-1' -Kind migration).JobMatches | Should -BeTrue
        (Test-AsrPendingJob -Item $summary -JobId 'mig-job-1' -Kind migration).Pending | Should -BeTrue
        (Test-AsrPendingJob -Item $summary -JobId 'mig-job-1').Pending | Should -BeFalse
        (Test-AsrPendingJob -Item $summary -JobId 'mig-job-1' -Kind failover).Pending | Should -BeFalse
        $failover = [pscustomobject]@{ AllowedOperations = [string[]]@('TestFailoverCleanup'); CurrentJobName = 'fo-job-1'; TestFailoverState = 'WaitingForCompletion' }
        (Test-AsrPendingJob -Item $failover -JobId 'fo-job-1' -Kind migration).Pending | Should -BeFalse
        (Test-AsrPendingJob -Item $failover -JobId 'fo-job-1').Pending | Should -BeTrue
    }

    It 'reads a raw migration item: the cleanup operation, the current job and the migration state' {
        $item = @{ id = 'x'; properties = @{ allowedOperations = @('TestMigrateCleanup'); testMigrateState = 'TestMigrationSucceeded'; currentJob = @{ jobName = 'TestMigrate'; jobId = '/a/replicationJobs/mig-job-7'; startTime = '2026-11-07T11:00:00Z' } } }
        $result = Test-AsrPendingJob -Item $item -JobId 'mig-job-7' -Kind migration
        $result.Pending | Should -BeTrue
        $result.JobMatches | Should -BeTrue
        $result.CurrentJobName | Should -BeExactly 'mig-job-7'
        $result.State | Should -BeExactly 'TestMigrationSucceeded'
        (Test-AsrPendingJob -Item $item -JobId 'mig-job-7').Pending | Should -BeFalse
    }

    It 'never throws and reads as not pending for an input that is not an item: <Label>' -ForEach @(
        @{ Label = 'null'; Item = $null }, @{ Label = 'an empty dictionary'; Item = @{} }, @{ Label = 'a text'; Item = 'text' }, @{ Label = 'a number'; Item = 5 }
        @{ Label = 'an empty list'; Item = @() }, @{ Label = 'an empty object'; Item = ([pscustomobject]@{}) }, @{ Label = 'properties that are a text'; Item = @{ properties = 'x' } }
        @{ Label = 'allowed operations that are a number'; Item = @{ properties = @{ allowedOperations = 5 } } }
        @{ Label = 'a summary of nulls'; Item = ([pscustomobject]@{ AllowedOperations = $null; CurrentJobName = $null }) }
        @{ Label = 'a summary with one member only'; Item = ([pscustomobject]@{ AllowedOperations = @('TestFailoverCleanup') }) }
    ) {
        $result = Test-AsrPendingJob -Item $Item -JobId 'job-abc-1'
        $result.Pending | Should -BeFalse
        $result.JobMatches | Should -BeFalse
    }

    It 'counts a text entry of the allowed operations only: numbers and nulls are no operation' {
        $item = @{ id = 'x'; properties = @{ allowedOperations = @(5, $null, 'TestFailoverCleanup'); currentScenario = @{ scenarioName = 'TestFailover'; jobId = 'job-1'; startTime = '2026-11-07T11:00:00Z' } } }
        (Test-AsrPendingJob -Item $item -JobId 'job-1').JobMatches | Should -BeTrue
        $item.properties.allowedOperations = @(5, $null)
        (Test-AsrPendingJob -Item $item -JobId 'job-1').Pending | Should -BeFalse
    }

    It 'makes no call' {
        $null = Test-AsrPendingJob -Item (New-ItemSummary -State $script:State) -JobId 'job-abc-1'
        $null = Test-AsrPendingJob -Item (& $script:RawItem) -JobId 'job-abc-1' -Kind migration
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses a -Kind outside failover and migration: <Kind>' -ForEach @(@{ Kind = 'Failover' }, @{ Kind = 'Migration' }, @{ Kind = 'other' }, @{ Kind = '' }) {
        { Test-AsrPendingJob -Item (New-ItemSummary -State $script:State) -JobId 'job-abc-1' -Kind $Kind } | Should -Throw
    }

    # an item lists the cleanup as pending when an operation is the same characters; a zero-width space or a soft hyphen in the word is another operation.
    It 'is not pending when the cleanup operation holds U+<Code>' -ForEach @(@{ Code = '200B'; Mark = [string][char]0x200B }, @{ Code = '00AD'; Mark = [string][char]0x00AD }) {
        $script:State.Operations = @(('TestFailover' + $Mark + 'Cleanup'), ('TestFailoverCleanup' + $Mark))
        foreach ($item in @((New-ItemSummary -State $script:State), (& $script:RawItem))) {
            $result = Test-AsrPendingJob -Item $item -JobId 'job-abc-1'
            $result.Pending | Should -BeFalse
            $result.JobMatches | Should -BeFalse
        }
    }
}

Describe 'Get-AsrRpoMeasurement' {
    BeforeEach {
        $script:Clock = New-AsrFakeClock
        $fakeClock = $script:Clock
        Mock -CommandName Get-AsrNow -ModuleName AsrReplication -MockWith ({ $fakeClock.Now }.GetNewClosure())
        $script:Summary = {
            param($Rpo, $At)
            $state = (New-AsrWorld).State
            if ($null -eq $Rpo) { $state.Details.Remove('rpoInSeconds') } else { $state.Details.rpoInSeconds = $Rpo }
            if ($null -eq $At) { $state.Details.Remove('lastRpoCalculatedTime') } else { $state.Details.lastRpoCalculatedTime = $At }
            New-ItemSummary -State $state
        }
    }

    It 'returns the one measurement of the contract for one item: replication.rpo, the value, s, platform and the time of the calculation' {
        $measurement = Get-AsrRpoMeasurement -Item (& $script:Summary 30 '2026-11-07T11:59:30Z')
        @($measurement.PSObject.Properties.Name) | Should -Be @('name', 'value', 'unit', 'source', 'observedAt')
        $measurement.name | Should -BeExactly 'replication.rpo'
        $measurement.value | Should -Be 30
        $measurement.value | Should -BeOfType ([double])
        $measurement.unit | Should -BeExactly 's'
        $measurement.source | Should -BeExactly 'platform'
        $measurement.observedAt | Should -BeExactly '2026-11-07T11:59:30.0000000Z'
    }

    It 'matches the canonical registry for the name and the unit' {
        $measurement = Get-AsrRpoMeasurement -Item (& $script:Summary 30 '2026-11-07T11:59:30Z')
        $row = Get-CanonicalMeasurementName -Name $measurement.name
        $row | Should -Not -BeNullOrEmpty
        $measurement.unit | Should -BeExactly $row.Unit
    }

    It 'returns the largest RPO of several items, at the latest calculation time of all of them' {
        $items = @((& $script:Summary 30 '2026-11-07T11:59:30Z'), (& $script:Summary 900 '2026-11-07T11:50:00Z'), (& $script:Summary 120 '2026-11-07T11:59:50Z'))
        $measurement = Get-AsrRpoMeasurement -Item $items
        $measurement.value | Should -Be 900
        $measurement.observedAt | Should -BeExactly '2026-11-07T11:59:50.0000000Z'
    }

    It 'returns the same measurement whatever the order of the items' {
        $items = @((& $script:Summary 30 '2026-11-07T11:59:30Z'), (& $script:Summary 900 '2026-11-07T11:50:00Z'), (& $script:Summary 120 '2026-11-07T11:59:50Z'))
        $forward = Get-AsrRpoMeasurement -Item $items
        $backward = Get-AsrRpoMeasurement -Item @($items[2], $items[1], $items[0])
        ($backward | ConvertTo-Json -Compress) | Should -BeExactly ($forward | ConvertTo-Json -Compress)
    }

    It 'returns nothing when any item reports no RPO, however large the others are' {
        @(Get-AsrRpoMeasurement -Item @((& $script:Summary 30 '2026-11-07T11:59:30Z'), (& $script:Summary $null '2026-11-07T11:59:30Z'))).Count | Should -Be 0
        @(Get-AsrRpoMeasurement -Item @((& $script:Summary $null $null), (& $script:Summary 900 '2026-11-07T11:59:30Z'))).Count | Should -Be 0
    }

    It 'returns nothing for no item at all: <Label>' -ForEach @(@{ Label = 'null'; Item = $null }, @{ Label = 'an empty list'; Item = @() }, @{ Label = 'nulls only'; Item = @($null, $null) }) {
        @(Get-AsrRpoMeasurement -Item $Item).Count | Should -Be 0
    }

    It 'never reads <Label> as an RPO' -ForEach @(
        @{ Label = 'a negative number'; Value = -1 }, @{ Label = 'a text'; Value = '30' }, @{ Label = 'NaN'; Value = [double]::NaN }, @{ Label = 'an infinity'; Value = [double]::PositiveInfinity }
        @{ Label = 'a boolean'; Value = $true }
    ) {
        $item = [pscustomobject]@{ RpoSeconds = $Value; RpoCalculatedUtc = [datetime]::new(2026, 11, 7, 11, 0, 0, [System.DateTimeKind]::Utc) }
        @(Get-AsrRpoMeasurement -Item $item).Count | Should -Be 0
    }

    It 'reads an RPO of zero as an RPO of zero and not as none' {
        $measurement = Get-AsrRpoMeasurement -Item (& $script:Summary 0 '2026-11-07T11:59:30Z')
        $measurement.value | Should -Be 0
    }

    It 'reads an item that is not a summary and has no RPO as no RPO: <Label>' -ForEach @(@{ Label = 'a text'; Item = 'text' }, @{ Label = 'an empty object'; Item = ([pscustomobject]@{}) }) {
        @(Get-AsrRpoMeasurement -Item @((& $script:Summary 30 '2026-11-07T11:59:30Z'), $Item)).Count | Should -Be 0
    }

    It 'observes at the moment of the read when no item carries a calculation time' {
        $measurement = Get-AsrRpoMeasurement -Item @((& $script:Summary 30 $null), (& $script:Summary 40 $null))
        $measurement.value | Should -Be 40
        $measurement.observedAt | Should -BeExactly $script:Clock.Start.ToString('o', [cultureinfo]::InvariantCulture)
    }

    It 'writes a calculation time of the kind Local as UTC' {
        $local = ([datetime]::new(2026, 11, 7, 11, 59, 30, [System.DateTimeKind]::Utc)).ToLocalTime()
        $measurement = Get-AsrRpoMeasurement -Item ([pscustomobject]@{ RpoSeconds = 12; RpoCalculatedUtc = $local })
        $measurement.observedAt | Should -BeExactly '2026-11-07T11:59:30.0000000Z'
    }

    It 'passes a time of unspecified kind over and observes at the moment of the read' {
        $unspecified = [datetime]::SpecifyKind([datetime]::new(2026, 11, 7, 11, 59, 30), [System.DateTimeKind]::Unspecified)
        $measurement = Get-AsrRpoMeasurement -Item ([pscustomobject]@{ RpoSeconds = 12; RpoCalculatedUtc = $unspecified })
        $measurement.observedAt | Should -BeExactly $script:Clock.Start.ToString('o', [cultureinfo]::InvariantCulture)
    }

    It 'makes no call to Azure' {
        Mock -CommandName Invoke-ScanAzRest -ModuleName AsrReplication -MockWith { throw 'no call is expected' }
        $null = Get-AsrRpoMeasurement -Item (& $script:Summary 30 '2026-11-07T11:59:30Z')
        Should -Invoke -CommandName Invoke-ScanAzRest -ModuleName AsrReplication -Exactly 0 -Scope It
    }
}

Describe 'Set-AsrRunTags' {
    BeforeEach {
        $script:World = New-AsrWorld
        Install-AsrWorld -World $script:World
        $script:Clock = New-AsrFakeClock
        Install-AsrFakeClock -Clock $script:Clock
        $script:Context = New-AsrTestContext
        $script:Machine = Get-AsrTestId -Kind 'machine'
        $script:RunId = 'dr-20261107-0a1b2c3d'
    }

    It 'merges the run tags onto the resource with one PATCH to its tags/default path and returns the tag set' {
        $tags = Set-AsrRunTags -Context $script:Context -ResourceId $script:Machine -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(90)
        $script:World.Calls.Count | Should -Be 1
        $call = $script:World.Calls[0]
        $call.Method | Should -BeExactly 'PATCH'
        $call.Path | Should -BeExactly ($script:Machine + '/providers/Microsoft.Resources/tags/default')
        $call.Query | Should -BeExactly 'api-version=2021-04-01'
        $body = ConvertTo-BodyObject -Body $call.Body
        @($body.PSObject.Properties.Name) | Should -Be @('operation', 'properties')
        $body.operation | Should -BeExactly 'Merge'
        @($body.properties.PSObject.Properties.Name) | Should -Be @('tags')
        $sent = $call.Body['properties']['tags']
        $sent['drillId'] | Should -BeExactly $script:RunId
        $sent['forge-drill-id'] | Should -BeExactly $script:RunId
        $sent['forge-ttl-minutes'] | Should -BeExactly '90'
        $sent['forge-expires-utc'] | Should -BeExactly '2026-11-07T13:30:00Z'
        $tags | Should -BeOfType ([hashtable])
        @($tags.Keys | Sort-Object) | Should -Be @('drillId', 'forge-drill-id', 'forge-expires-utc', 'forge-ttl-minutes')
        $tags['forge-expires-utc'] | Should -BeExactly '2026-11-07T13:30:00Z'
    }

    It 'counts whole minutes up to the expiry, rounded up, at least 1: <Seconds> seconds is <Minutes> minutes' -ForEach @(
        @{ Seconds = 5400; Minutes = 90 }, @{ Seconds = 5401; Minutes = 91 }, @{ Seconds = 5399; Minutes = 90 }, @{ Seconds = 1; Minutes = 1 }, @{ Seconds = 60; Minutes = 1 }
        @{ Seconds = 61; Minutes = 2 }, @{ Seconds = 0; Minutes = 1 }, @{ Seconds = -300; Minutes = 1 }, @{ Seconds = 28800; Minutes = 480 }, @{ Seconds = 28801; Minutes = 481 }
        @{ Seconds = 1209600; Minutes = 20160 }
    ) {
        $tags = Set-AsrRunTags -Context $script:Context -ResourceId $script:Machine -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddSeconds($Seconds)
        $tags['forge-ttl-minutes'] | Should -BeExactly ([string]$Minutes)
        $tags['forge-expires-utc'] | Should -BeExactly $script:Clock.Start.AddMinutes($Minutes).ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
    }

    It 'passes the number of minutes and the instant of the injected clock to Get-ForgeRunTag, and merges exactly the set that it returns' {
        $recorded = [System.Collections.Generic.List[object]]::new()
        Mock -CommandName Get-ForgeRunTag -ModuleName AsrReplication -MockWith ({
                param($RunId, $TtlMinutes, $Now)
                $recorded.Add(@{ RunId = $RunId; Ttl = $TtlMinutes; Now = $Now })
                @{ 'odd-key' = 'odd-value' }
            }.GetNewClosure())
        $tags = Set-AsrRunTags -Context $script:Context -ResourceId $script:Machine -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(45)
        $recorded.Count | Should -Be 1
        $recorded[0].RunId | Should -BeExactly $script:RunId
        $recorded[0].Ttl | Should -Be 45
        $recorded[0].Ttl | Should -BeOfType ([int])
        $recorded[0].Now | Should -Be $script:Clock.Start
        @($tags.Keys) | Should -Be @('odd-key')
        (ConvertTo-BodyObject -Body $script:World.Calls[0].Body).properties.tags.'odd-key' | Should -BeExactly 'odd-value'
    }

    It 'reads a local expiry as the instant that it is' {
        $tags = Set-AsrRunTags -Context $script:Context -ResourceId $script:Machine -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(30).ToLocalTime()
        $tags['forge-ttl-minutes'] | Should -BeExactly '30'
        $tags['forge-expires-utc'] | Should -BeExactly '2026-11-07T12:30:00Z'
    }

    It 'refuses an expiry of unspecified kind before any call' {
        $unspecified = [datetime]::SpecifyKind($script:Clock.Start.AddMinutes(30), [System.DateTimeKind]::Unspecified)
        { Set-AsrRunTags -Context $script:Context -ResourceId $script:Machine -RunId $script:RunId -ExpiresUtc $unspecified } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses an expiry more than 20160 minutes away, which Get-ForgeRunTag refuses, before any call' {
        { Set-AsrRunTags -Context $script:Context -ResourceId $script:Machine -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(20161) } | Should -Throw
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses the run id <Label> before any call' -ForEach @(
        @{ Label = 'in upper case'; RunId = 'DR-1' }, @{ Label = 'with a space'; RunId = 'dr 1' }, @{ Label = 'of 41 characters'; RunId = ('a' * 41) }, @{ Label = 'with a line feed'; RunId = "dr-1`n" }
        @{ Label = 'of spaces'; RunId = '   ' }
    ) {
        { Set-AsrRunTags -Context $script:Context -ResourceId $script:Machine -RunId $RunId -ExpiresUtc $script:Clock.Start.AddMinutes(30) } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses the resource id <Label> before any call' -ForEach @(
        @{ Label = 'that is a bare name'; Id = 'vm-app-01-test' }, @{ Label = 'of a subscription'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003' }
        @{ Label = 'with a query'; Id = ((Get-AsrTestId -Kind 'machine') + '?x=1') }, @{ Label = 'with a trailing slash'; Id = ((Get-AsrTestId -Kind 'machine') + '/') }
        @{ Label = 'with a dot segment as the group'; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/../providers/Microsoft.Compute/virtualMachines/vm' }
        @{ Label = 'with a line feed'; Id = ((Get-AsrTestId -Kind 'machine') + "`n") }, @{ Label = 'with a host'; Id = ('https://management.azure.com' + (Get-AsrTestId -Kind 'machine')) }
    ) {
        { Set-AsrRunTags -Context $script:Context -ResourceId $Id -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(30) } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'accepts the id of a machine, a network interface and a disk' -ForEach @(
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-dr-test/providers/Microsoft.Compute/virtualMachines/vm-app-01-test' }
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-dr-test/providers/Microsoft.Network/networkInterfaces/nic-1' }
        @{ Id = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-dr-test/providers/Microsoft.Compute/disks/disk_1' }
    ) {
        $null = Set-AsrRunTags -Context $script:Context -ResourceId $Id -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(30)
        $script:World.Calls[0].Path | Should -BeExactly ($Id + '/providers/Microsoft.Resources/tags/default')
    }

    # the tags go onto the machine that the platform created, its network interfaces and its disks, in the subscription of the run and outside the source CELL group,
    # never onto a replicated item, a vault, a network or a machine of the source (a forge-expires-utc on a source machine would hand it to a sweep of expired resources).
    It 'merges the tags onto <Label>' -ForEach (Get-AsrRunTagTargetCase -Kind Good) {
        $null = Set-AsrRunTags -Context $script:Context -ResourceId $Id -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(30)
        $script:World.Calls.Count | Should -Be 1
        [string]::Equals($script:World.Calls[0].Path, ($Id + '/providers/Microsoft.Resources/tags/default'), [System.StringComparison]::Ordinal) | Should -BeTrue
    }

    It 'refuses to merge the tags onto <Label>, with and without -WhatIf, before any call' -ForEach (Get-AsrRunTagTargetCase -Kind Bad) {
        { Set-AsrRunTags -Context $script:Context -ResourceId $Id -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(30) } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Set-AsrRunTags -Context $script:Context -ResourceId $Id -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(30) -WhatIf } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'refuses a context <Label>, with and without -WhatIf, before any call (it fails closed)' -ForEach @(
        @{ Label = 'with no SubscriptionId'; Context = [pscustomobject]@{ RunId = 'drill-test-1'; SourceCellRg = 'rg-src-test'; TwinRg = 'rg-twin-test'; ArtifactsDir = '' } }
        @{ Label = 'with an empty SubscriptionId'; Context = [pscustomobject]@{ RunId = 'drill-test-1'; SubscriptionId = ''; SourceCellRg = 'rg-src-test'; TwinRg = 'rg-twin-test'; ArtifactsDir = '' } }
        @{ Label = 'whose SubscriptionId is not a GUID'; Context = [pscustomobject]@{ RunId = 'drill-test-1'; SubscriptionId = 'not-a-guid'; SourceCellRg = 'rg-src-test'; TwinRg = 'rg-twin-test'; ArtifactsDir = '' } }
        @{ Label = 'whose SubscriptionId is not text'; Context = [pscustomobject]@{ RunId = 'drill-test-1'; SubscriptionId = 5; SourceCellRg = 'rg-src-test'; TwinRg = 'rg-twin-test'; ArtifactsDir = '' } }
        @{ Label = 'whose SubscriptionId is another subscription than the machine'; Context = [pscustomobject]@{ RunId = 'drill-test-1'; SubscriptionId = '00000000-0000-0000-0000-000000000002'; SourceCellRg = 'rg-src-test'; TwinRg = 'rg-twin-test'; ArtifactsDir = '' } }
        @{ Label = 'with no SourceCellRg'; Context = [pscustomobject]@{ RunId = 'drill-test-1'; SubscriptionId = '00000000-0000-0000-0000-000000000003'; TwinRg = 'rg-twin-test'; ArtifactsDir = '' } }
        @{ Label = 'with an empty SourceCellRg'; Context = [pscustomobject]@{ RunId = 'drill-test-1'; SubscriptionId = '00000000-0000-0000-0000-000000000003'; SourceCellRg = ' '; TwinRg = 'rg-twin-test'; ArtifactsDir = '' } }
        @{ Label = 'whose SourceCellRg is the group of the machine, in another letter case'; Context = [pscustomobject]@{ RunId = 'drill-test-1'; SubscriptionId = '00000000-0000-0000-0000-000000000003'; SourceCellRg = 'RG-DR-TEST'; TwinRg = 'rg-twin-test'; ArtifactsDir = '' } }
    ) {
        { Set-AsrRunTags -Context $Context -ResourceId $script:Machine -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(30) } | Should -Throw -ExceptionType ([System.ArgumentException])
        { Set-AsrRunTags -Context $Context -ResourceId $script:Machine -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(30) -WhatIf } | Should -Throw -ExceptionType ([System.ArgumentException])
        $script:World.Calls.Count | Should -Be 0
    }

    It 'matches the subscription of the machine with the one of the context in any letter case of the id' {
        $context = [pscustomobject]@{ RunId = 'drill-test-1'; SubscriptionId = '00000000-0000-0000-0000-00000000000a'; SourceCellRg = 'rg-src-test'; TwinRg = 'rg-twin-test'; ArtifactsDir = '' }
        $null = Set-AsrRunTags -Context $context -ResourceId '/subscriptions/00000000-0000-0000-0000-00000000000A/resourceGroups/rg-dr-test/providers/Microsoft.Compute/virtualMachines/vm-1' -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(30)
        $script:World.Calls.Count | Should -Be 1
    }

    It 'raises <ErrorId> for the status <Status> of the PATCH' -ForEach @(
        @{ Status = 400; ErrorId = 'Asr.Refused' }, @{ Status = 403; ErrorId = 'Asr.Forbidden' }, @{ Status = 404; ErrorId = 'Asr.NotFound' }, @{ Status = 409; ErrorId = 'Asr.Conflict' }
        @{ Status = 503; ErrorId = 'Asr.NoResponse' }
    ) {
        Add-AsrFakeRoute -World $script:World -Method PATCH -Pattern '/tags/default$' -Reply { throw (New-AsrWrapperError -Status $Status) }
        { Set-AsrRunTags -Context $script:Context -ResourceId $script:Machine -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(30) } | Should -Throw -ErrorId $ErrorId
    }

    It 'sends nothing under -WhatIf and still returns the tag set' {
        $tags = Set-AsrRunTags -Context $script:Context -ResourceId $script:Machine -RunId $script:RunId -ExpiresUtc $script:Clock.Start.AddMinutes(30) -WhatIf
        $script:World.Calls.Count | Should -Be 0
        $tags['drillId'] | Should -BeExactly $script:RunId
    }
}

Describe 'Write-AsrLease and Get-AsrLease' {
    BeforeAll {
        function Read-LeaseMember {
            # The members of a lease file in the order written, as {Name, Kind, Text}: nothing is converted (a time stays text).
            param([Parameter(Mandatory)][string]$Path)
            $document = [System.Text.Json.JsonDocument]::Parse([System.IO.File]::ReadAllText($Path))
            try {
                foreach ($property in $document.RootElement.EnumerateObject()) {
                    [pscustomobject]@{ Name = $property.Name; Kind = [string]$property.Value.ValueKind; Text = $(if ($property.Value.ValueKind -eq [System.Text.Json.JsonValueKind]::Null) { $null } else { $property.Value.ToString() }) }
                }
            }
            finally { $document.Dispose() }
        }
        function Get-ExpectedLeaseName {
            param([Parameter(Mandatory)][string]$RunId, [Parameter(Mandatory)][string]$ItemId)
            $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($ItemId.ToLowerInvariant()))
            'asr-lease-{0}-{1}.json' -f $RunId, [System.Convert]::ToHexString($hash).Substring(0, 12).ToLowerInvariant()
        }
    }

    BeforeEach {
        $script:Dir = Join-Path $TestDrive ('lease-' + [guid]::NewGuid().ToString('N'))
        $script:RunId = 'dr-20261107-0a1b2c3d'
        $script:Context = New-AsrTestContext -ArtifactsDir $script:Dir -RunId $script:RunId
        $script:Item = Get-AsrTestId -Kind 'item'
        $script:T0 = [datetime]::new(2026, 11, 7, 12, 0, 0, [System.DateTimeKind]::Utc)
    }

    # the hash part of the file name is lower-case hexadecimal, in that letter case exactly (Should -Be does not see the letter case).
    It 'writes the hash part of the file name in lower-case hexadecimal' {
        $null = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(480)
        $name = [string](Get-ChildItem -LiteralPath $script:Dir -Force | Select-Object -First 1 -ExpandProperty Name)
        $name | Should -BeExactly (Get-ExpectedLeaseName -RunId $script:RunId -ItemId $script:Item)
        [regex]::IsMatch($name, '\Aasr-lease-dr-20261107-0a1b2c3d-[0-9a-f]{12}\.json\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant) | Should -BeTrue
    }

    It 'writes one file with the documented name and the six members in order, with UTC whole seconds and a null job name' {
        $lease = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(480)
        $name = Get-ExpectedLeaseName -RunId $script:RunId -ItemId $script:Item
        @(Get-ChildItem -LiteralPath $script:Dir -Force | ForEach-Object { $_.Name }) | Should -Be @($name)
        $members = @(Read-LeaseMember -Path (Join-Path $script:Dir $name))
        @($members | ForEach-Object { $_.Name }) | Should -Be @('schemaVersion', 'runId', 'itemId', 'jobName', 'startRequestedUtc', 'expiresUtc')
        $members[0].Kind | Should -BeExactly 'Number'
        $members[0].Text | Should -BeExactly '1'
        $members[1].Text | Should -BeExactly $script:RunId
        $members[2].Text | Should -BeExactly $script:Item
        $members[3].Kind | Should -BeExactly 'Null'
        $members[4].Text | Should -BeExactly '2026-11-07T12:00:00Z'
        $members[5].Text | Should -BeExactly '2026-11-07T20:00:00Z'
        $lease.RunId | Should -BeExactly $script:RunId
        $lease.ItemId | Should -BeExactly $script:Item
        $lease.JobName | Should -BeNullOrEmpty
        $lease.StartRequestedUtc | Should -Be $script:T0
        $lease.ExpiresUtc | Should -Be $script:T0.AddMinutes(480)
    }

    It 'writes the file as UTF-8 without a byte order mark, with line feeds and one at the end, and leaves no temporary file' {
        $null = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1'
        $path = Join-Path $script:Dir (Get-ExpectedLeaseName -RunId $script:RunId -ItemId $script:Item)
        $bytes = [System.IO.File]::ReadAllBytes($path)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB) | Should -BeFalse
        $bytes[-1] | Should -Be 10
        $bytes[-2] | Should -Not -Be 10
        @($bytes | Where-Object { $_ -eq 13 }).Count | Should -Be 0
        @(Get-ChildItem -LiteralPath $script:Dir -Filter '*.tmp' -Force).Count | Should -Be 0
    }

    It 'cuts a fraction of a second and converts a local time to UTC' {
        $null = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0.AddMilliseconds(900) -ExpiresUtc $script:T0.AddMinutes(30).ToLocalTime()
        $members = @(Read-LeaseMember -Path (Join-Path $script:Dir (Get-ExpectedLeaseName -RunId $script:RunId -ItemId $script:Item)))
        $members[4].Text | Should -BeExactly '2026-11-07T12:00:00Z'
        $members[5].Text | Should -BeExactly '2026-11-07T12:30:00Z'
    }

    It 'creates the artifacts folder and its parents when they do not exist' {
        $deep = Join-Path $script:Dir 'a' 'b'
        $context = New-AsrTestContext -ArtifactsDir $deep -RunId $script:RunId
        $null = Write-AsrLease -Context $context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30)
        @(Get-ChildItem -LiteralPath $deep -File).Count | Should -Be 1
    }

    It 'writes the job name once it is known, keeps it when a later write gives none, and replaces it when a write gives another' {
        $path = Join-Path $script:Dir (Get-ExpectedLeaseName -RunId $script:RunId -ItemId $script:Item)
        $null = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30)
        (@(Read-LeaseMember -Path $path))[3].Kind | Should -BeExactly 'Null'
        $named = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1'
        $named.JobName | Should -BeExactly 'job-1'
        (@(Read-LeaseMember -Path $path))[3].Text | Should -BeExactly 'job-1'
        $kept = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0.AddMinutes(1) -ExpiresUtc $script:T0.AddMinutes(31)
        $kept.JobName | Should -BeExactly 'job-1'
        $members = @(Read-LeaseMember -Path $path)
        $members[3].Text | Should -BeExactly 'job-1'
        $members[4].Text | Should -BeExactly '2026-11-07T12:01:00Z'
        $null = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-2'
        (@(Read-LeaseMember -Path $path))[3].Text | Should -BeExactly 'job-2'
        @(Get-ChildItem -LiteralPath $script:Dir -File).Count | Should -Be 1
    }

    It 'names the same file for the same item in another letter case, and another file for another item and another run' {
        $null = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30)
        $null = Write-AsrLease -Context $script:Context -ItemId $script:Item.ToUpperInvariant() -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30)
        @(Get-ChildItem -LiteralPath $script:Dir -File).Count | Should -Be 1
        $null = Write-AsrLease -Context $script:Context -ItemId (Get-AsrTestId -Kind 'item2') -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30)
        $other = New-AsrTestContext -ArtifactsDir $script:Dir -RunId 'dr-20261107-ffffffff'
        $null = Write-AsrLease -Context $other -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30)
        @(Get-ChildItem -LiteralPath $script:Dir -File).Count | Should -Be 3
        @(Get-ChildItem -LiteralPath $script:Dir -File | ForEach-Object { $_.Name }) | Should -Contain (Get-ExpectedLeaseName -RunId 'dr-20261107-ffffffff' -ItemId $script:Item)
        @(Get-ChildItem -LiteralPath $script:Dir -File | ForEach-Object { $_.Name }) | Should -Contain (Get-ExpectedLeaseName -RunId $script:RunId -ItemId (Get-AsrTestId -Kind 'item2'))
    }

    It 'writes nothing under -WhatIf, not even the folder, and still returns the lease' {
        $lease = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -WhatIf
        Test-Path -LiteralPath $script:Dir | Should -BeFalse
        $lease.ItemId | Should -BeExactly $script:Item
    }

    It 'refuses <Label> before it writes anything' -ForEach @(
        @{ Label = 'a context with no artifacts folder'; Mutate = { param($LeaseArgs) $LeaseArgs['Context'] = [pscustomobject]@{ RunId = 'dr-1'; ArtifactsDir = '' } } }
        @{ Label = 'a context with no run id'; Mutate = { param($LeaseArgs, $LeaseDir) $LeaseArgs['Context'] = [pscustomobject]@{ ArtifactsDir = $LeaseDir } } }
        @{ Label = 'a context with a run id that is not one'; Mutate = { param($LeaseArgs, $LeaseDir) $LeaseArgs['Context'] = [pscustomobject]@{ RunId = 'DR 1'; ArtifactsDir = $LeaseDir } } }
        @{ Label = 'an item id of a migration item'; Mutate = { param($LeaseArgs) $LeaseArgs['ItemId'] = Get-AsrTestId -Kind 'migrationItem' } }
        @{ Label = 'a job name with a slash'; Mutate = { param($LeaseArgs) $LeaseArgs['JobName'] = 'a/b' } }
        @{ Label = 'an empty job name'; Mutate = { param($LeaseArgs) $LeaseArgs['JobName'] = '' } }
        @{ Label = 'a job name of 101 characters'; Mutate = { param($LeaseArgs) $LeaseArgs['JobName'] = ('a' * 101) } }
        @{ Label = 'a start of unspecified kind'; Mutate = { param($LeaseArgs) $LeaseArgs['StartRequestedUtc'] = [datetime]::SpecifyKind([datetime]::new(2026, 11, 7, 12, 0, 0), [System.DateTimeKind]::Unspecified) } }
        @{ Label = 'an expiry of unspecified kind'; Mutate = { param($LeaseArgs) $LeaseArgs['ExpiresUtc'] = [datetime]::SpecifyKind([datetime]::new(2026, 11, 7, 12, 30, 0), [System.DateTimeKind]::Unspecified) } }
    ) {
        $arguments = @{ Context = $script:Context; ItemId = $script:Item; StartRequestedUtc = $script:T0; ExpiresUtc = $script:T0.AddMinutes(30) }
        & $Mutate $arguments $script:Dir
        { Write-AsrLease @arguments } | Should -Throw
        Test-Path -LiteralPath $script:Dir | Should -BeFalse
    }

    # the move of the lease file into place is refused for a moment about once in 150 writes on some machines ("File.Move ... Access to the path is denied": a scanner or an
    # indexer holds the destination). Write-AsrLease tries the move 3 times and waits 0.2 and then 0.4 seconds between the tries through Start-AsrSleep (the fake clock records the waits: no test sleeps),
    # retries only an IOException or an UnauthorizedAccessException of the move, and keeps the design: the whole lease is written to a temporary file first and the move puts it in place.
    Context 'the move into place is refused for a moment' {
        BeforeEach {
            $script:Clock = New-AsrFakeClock
            Install-AsrFakeClock -Clock $script:Clock
            $script:Moves = [System.Collections.Generic.List[object]]::new()
            $script:Refusals = [System.Collections.Generic.List[object]]::new()
            $moves = $script:Moves
            $refusals = $script:Refusals
            Mock -CommandName Move-AsrLeaseFile -ModuleName AsrReplication -MockWith ({
                    param($Source, $Destination)
                    $moves.Add([pscustomobject]@{ Source = $Source; Destination = $Destination; Text = [System.IO.File]::ReadAllText($Source) })
                    if ($refusals.Count -ge $moves.Count) { throw $refusals[$moves.Count - 1] }
                    [System.IO.File]::Move($Source, $Destination, $true)
                }.GetNewClosure())
            $script:Path = Join-Path $script:Dir (Get-ExpectedLeaseName -RunId $script:RunId -ItemId $script:Item)
        }

        It 'moves once and never sleeps when the first move succeeds' {
            $null = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1'
            $script:Moves.Count | Should -Be 1
            $script:Clock.Sleeps.Count | Should -Be 0
            @(Get-AsrLease -Context $script:Context).Count | Should -Be 1
        }

        It 'retries the move after <Refused> refusal(s), <Label>, and writes the lease' -ForEach @(
            @{ Label = 'an UnauthorizedAccessException'; Make = { [System.UnauthorizedAccessException]::new('Access to the path is denied.') }; Refused = 1; Waits = @(0.2) }
            @{ Label = 'an IOException'; Make = { [System.IO.IOException]::new('The process cannot access the file because it is being used by another process.') }; Refused = 1; Waits = @(0.2) }
            @{ Label = 'an UnauthorizedAccessException'; Make = { [System.UnauthorizedAccessException]::new('Access to the path is denied.') }; Refused = 2; Waits = @(0.2, 0.4) }
            @{ Label = 'an IOException'; Make = { [System.IO.IOException]::new('sharing violation') }; Refused = 2; Waits = @(0.2, 0.4) }
            @{ Label = 'a FileNotFoundException, which is an IOException'; Make = { [System.IO.FileNotFoundException]::new('the temporary file is gone') }; Refused = 1; Waits = @(0.2) }
            @{ Label = 'a DirectoryNotFoundException, which is an IOException'; Make = { [System.IO.DirectoryNotFoundException]::new('the folder is gone') }; Refused = 1; Waits = @(0.2) }
        ) {
            for ($count = 0; $count -lt $Refused; $count++) { $script:Refusals.Add((& $Make)) }
            $lease = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1'
            $script:Moves.Count | Should -Be ($Refused + 1)
            $script:Clock.Sleeps.ToArray() | Should -Be $Waits
            $lease.JobName | Should -BeExactly 'job-1'
            $found = @(Get-AsrLease -Context $script:Context)
            $found.Count | Should -Be 1
            $found[0].JobName | Should -BeExactly 'job-1'
            $found[0].ItemId | Should -BeExactly $script:Item
            @(Get-ChildItem -LiteralPath $script:Dir -Filter '*.tmp' -Force).Count | Should -Be 0
        }

        It 'gives up after three refusals with the last exception as it was, waits twice and leaves the earlier lease in place: <Label>' -ForEach @(
            @{ Label = 'UnauthorizedAccessException'; Make = { [System.UnauthorizedAccessException]::new('Access to the path is denied.') }; Type = 'System.UnauthorizedAccessException' }
            @{ Label = 'IOException'; Make = { [System.IO.IOException]::new('The process cannot access the file because it is being used by another process.') }; Type = 'System.IO.IOException' }
        ) {
            $null = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1'
            $script:Moves.Clear()
            $script:Clock.Sleeps.Clear()
            for ($count = 0; $count -lt 3; $count++) { $script:Refusals.Add((& $Make)) }
            $thrown = Get-Failure { Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-2' }
            $thrown.Exception.GetType().FullName | Should -BeExactly $Type
            $thrown.Exception.Message | Should -BeExactly $script:Refusals[2].Message
            $script:Moves.Count | Should -Be 3
            $script:Clock.Sleeps.ToArray() | Should -Be @(0.2, 0.4)
            @(Get-AsrLease -Context $script:Context)[0].JobName | Should -BeExactly 'job-1'
        }

        It 'does not retry <Label>: one move, no wait, and the error as it was' -ForEach @(
            @{ Label = 'an ArgumentException'; Make = { [System.ArgumentException]::new('the path is not a path') }; Type = 'System.ArgumentException' }
            @{ Label = 'a NotSupportedException'; Make = { [System.NotSupportedException]::new('the path form is not supported') }; Type = 'System.NotSupportedException' }
            @{ Label = 'an InvalidOperationException'; Make = { [System.InvalidOperationException]::new('not now') }; Type = 'System.InvalidOperationException' }
            @{ Label = 'a plain Exception'; Make = { [System.Exception]::new('something else') }; Type = 'System.Exception' }
        ) {
            $script:Refusals.Add((& $Make))
            $thrown = Get-Failure { Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1' }
            $thrown.Exception.GetType().FullName | Should -BeExactly $Type
            $script:Moves.Count | Should -Be 1
            $script:Clock.Sleeps.Count | Should -Be 0
        }

        It 'never retries a bad argument: <Label> is refused before the move, with no wait' -ForEach @(@{ Label = 'a job name with a slash'; Bad = 'a/b' }, @{ Label = 'an empty job name'; Bad = '' }) {
            { Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName $Bad } | Should -Throw
            $script:Moves.Count | Should -Be 0
            $script:Clock.Sleeps.Count | Should -Be 0
        }

        It 'writes the whole lease to a temporary file next to it and moves that file into place, on every try' {
            $script:Refusals.Add([System.UnauthorizedAccessException]::new('Access to the path is denied.'))
            $null = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1'
            $script:Moves.Count | Should -Be 2
            foreach ($move in $script:Moves) {
                $move.Source | Should -BeExactly ($script:Path + '.tmp')
                $move.Destination | Should -BeExactly $script:Path
                $document = ConvertFrom-Json -InputObject $move.Text
                $document.jobName | Should -BeExactly 'job-1'
                $document.itemId | Should -BeExactly $script:Item
            }
            $script:Moves[0].Text | Should -BeExactly $script:Moves[1].Text
        }

        It 'moves nothing and waits never under -WhatIf' {
            $null = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -WhatIf
            $script:Moves.Count | Should -Be 0
            $script:Clock.Sleeps.Count | Should -Be 0
        }
    }

    # the client owns the retry, so the write of the temporary file is inside the same loop as the move (the provider wrappers are gone): a scanner can hold the file as well as the destination.
    # One loop of three tries in all covers both, with the waits of 0.2 and 0.4 seconds through Start-AsrSleep.
    Context 'the write of the temporary file is refused for a moment too' {
        BeforeEach {
            $script:Clock = New-AsrFakeClock
            Install-AsrFakeClock -Clock $script:Clock
            $script:Writes = [System.Collections.Generic.List[object]]::new()
            $script:Moves = [System.Collections.Generic.List[object]]::new()
            $script:WriteRefusals = [System.Collections.Generic.List[object]]::new()
            $script:MoveRefusals = [System.Collections.Generic.List[object]]::new()
            $writes = $script:Writes
            $moves = $script:Moves
            $writeRefusals = $script:WriteRefusals
            $moveRefusals = $script:MoveRefusals
            Mock -CommandName Write-AsrLeaseFile -ModuleName AsrReplication -MockWith ({
                    param($Path, $Text)
                    $writes.Add([pscustomobject]@{ Path = $Path; Text = $Text })
                    if ($writeRefusals.Count -ge $writes.Count) { throw $writeRefusals[$writes.Count - 1] }
                    [System.IO.File]::WriteAllText($Path, $Text, [System.Text.UTF8Encoding]::new($false))
                }.GetNewClosure())
            Mock -CommandName Move-AsrLeaseFile -ModuleName AsrReplication -MockWith ({
                    param($Source, $Destination)
                    $moves.Add([pscustomobject]@{ Source = $Source; Destination = $Destination })
                    if ($moveRefusals.Count -ge $moves.Count) { throw $moveRefusals[$moves.Count - 1] }
                    [System.IO.File]::Move($Source, $Destination, $true)
                }.GetNewClosure())
            $script:Path = Join-Path $script:Dir (Get-ExpectedLeaseName -RunId $script:RunId -ItemId $script:Item)
        }

        It 'writes once, moves once and never sleeps when nothing is refused' {
            $null = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1'
            $script:Writes.Count | Should -Be 1
            $script:Moves.Count | Should -Be 1
            $script:Clock.Sleeps.Count | Should -Be 0
            $script:Writes[0].Path | Should -BeExactly ($script:Path + '.tmp')
        }

        It 'retries the write after <Refused> refusal(s), <Label>, and writes the lease' -ForEach @(
            @{ Label = 'an UnauthorizedAccessException'; Make = { [System.UnauthorizedAccessException]::new('Access to the path is denied.') }; Refused = 1; Waits = @(0.2) }
            @{ Label = 'an IOException'; Make = { [System.IO.IOException]::new('The process cannot access the file because it is being used by another process.') }; Refused = 2; Waits = @(0.2, 0.4) }
        ) {
            for ($count = 0; $count -lt $Refused; $count++) { $script:WriteRefusals.Add((& $Make)) }
            $lease = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1'
            $script:Writes.Count | Should -Be ($Refused + 1)
            $script:Moves.Count | Should -Be 1 -Because 'nothing is moved before a write has succeeded'
            $script:Clock.Sleeps.ToArray() | Should -Be $Waits
            $lease.JobName | Should -BeExactly 'job-1'
            $found = @(Get-AsrLease -Context $script:Context)
            $found.Count | Should -Be 1
            $found[0].JobName | Should -BeExactly 'job-1'
            @(Get-ChildItem -LiteralPath $script:Dir -Filter '*.tmp' -Force).Count | Should -Be 0
        }

        It 'gives up after three refusals of the write with the last exception as it was, waits twice, moves nothing and leaves the earlier lease in place' {
            $null = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1'
            $script:Writes.Clear()
            $script:Moves.Clear()
            $script:Clock.Sleeps.Clear()
            foreach ($number in 1..3) { $script:WriteRefusals.Add([System.IO.IOException]::new("sharing violation $number")) }
            $thrown = Get-Failure { Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-2' }
            $thrown.Exception | Should -BeOfType ([System.IO.IOException])
            $thrown.Exception.Message | Should -BeExactly 'sharing violation 3'
            $script:Writes.Count | Should -Be 3
            $script:Moves.Count | Should -Be 0
            $script:Clock.Sleeps.ToArray() | Should -Be @(0.2, 0.4)
            @(Get-AsrLease -Context $script:Context)[0].JobName | Should -BeExactly 'job-1'
        }

        It 'does not retry <Label> of the write: one write, no move, no wait, and the error as it was' -ForEach @(
            @{ Label = 'an ArgumentException'; Make = { [System.ArgumentException]::new('the path is not a path') }; Type = 'System.ArgumentException' }
            @{ Label = 'a NotSupportedException'; Make = { [System.NotSupportedException]::new('the path form is not supported') }; Type = 'System.NotSupportedException' }
        ) {
            $script:WriteRefusals.Add((& $Make))
            $thrown = Get-Failure { Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1' }
            $thrown.Exception.GetType().FullName | Should -BeExactly $Type
            $script:Writes.Count | Should -Be 1
            $script:Moves.Count | Should -Be 0
            $script:Clock.Sleeps.Count | Should -Be 0
        }

        It 'shares the three tries between the write and the move: a refused write and a refused move use two of them, and the third succeeds' {
            # The first try: the write is refused. The second: the write passes and the first move is refused. The third: the write and the second move pass.
            $script:WriteRefusals.Add([System.UnauthorizedAccessException]::new('Access to the path is denied.'))
            $script:MoveRefusals.Add([System.IO.IOException]::new('The process cannot access the file because it is being used by another process.'))
            $lease = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1'
            $script:Writes.Count | Should -Be 3
            $script:Moves.Count | Should -Be 2
            $script:Clock.Sleeps.ToArray() | Should -Be @(0.2, 0.4)
            $lease.JobName | Should -BeExactly 'job-1'
            @(Get-AsrLease -Context $script:Context).Count | Should -Be 1
        }

        It 'gives up on the third refusal of the move when a refused write and a refused move came before: three tries in all, not three for each' {
            $script:WriteRefusals.Add([System.UnauthorizedAccessException]::new('Access to the path is denied.'))
            $script:MoveRefusals.Add([System.IO.IOException]::new('refused once'))
            $script:MoveRefusals.Add([System.IO.IOException]::new('refused twice'))
            $thrown = Get-Failure { Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1' }
            $thrown.Exception | Should -BeOfType ([System.IO.IOException])
            $thrown.Exception.Message | Should -BeExactly 'refused twice'
            $script:Writes.Count | Should -Be 3
            $script:Moves.Count | Should -Be 2
            $script:Clock.Sleeps.ToArray() | Should -Be @(0.2, 0.4)
            @(Get-AsrLease -Context $script:Context).Count | Should -Be 0
        }

        It 'writes the whole lease again on every try: a refused move is followed by a write of the same text to the same temporary file' {
            $script:MoveRefusals.Add([System.UnauthorizedAccessException]::new('Access to the path is denied.'))
            $null = Write-AsrLease -Context $script:Context -ItemId $script:Item -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName 'job-1'
            $script:Writes.Count | Should -Be 2
            $script:Writes[1].Path | Should -BeExactly $script:Writes[0].Path
            $script:Writes[1].Text | Should -BeExactly $script:Writes[0].Text
            (ConvertFrom-Json -InputObject $script:Writes[1].Text).jobName | Should -BeExactly 'job-1'
        }
    }

    Context 'reading' {
        BeforeEach {
            $script:Items = @((Get-AsrTestId -Kind 'item'), (Get-AsrTestId -Kind 'item2'))
            foreach ($id in $script:Items) { $null = Write-AsrLease -Context $script:Context -ItemId $id -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30) -JobName ('job-' + $id.Substring($id.Length - 2)) }
            $script:Other = New-AsrTestContext -ArtifactsDir $script:Dir -RunId 'dr-20261107-ffffffff'
            $null = Write-AsrLease -Context $script:Other -ItemId $script:Items[0] -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(60)
            $script:Valid = Join-Path $script:Dir (Get-ExpectedLeaseName -RunId $script:RunId -ItemId $script:Items[0])
            $script:ValidText = [System.IO.File]::ReadAllText($script:Valid)
        }

        It 'returns every lease with its members and types, in the order of the file names' {
            $leases = @(Get-AsrLease -Context $script:Context)
            $leases.Count | Should -Be 3
            $names = @($leases | ForEach-Object { Get-ExpectedLeaseName -RunId $_.RunId -ItemId $_.ItemId })
            $sorted = [string[]]$names.Clone()
            [System.Array]::Sort($sorted, [System.StringComparer]::Ordinal)
            $names | Should -Be @($sorted)
            @($leases[0].PSObject.Properties.Name) | Should -Be @('SchemaVersion', 'RunId', 'ItemId', 'JobName', 'StartRequestedUtc', 'ExpiresUtc')
            $leases[0].SchemaVersion | Should -Be 1
            $leases[0].StartRequestedUtc | Should -BeOfType ([datetime])
            $leases[0].StartRequestedUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
            $leases[0].ExpiresUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        }

        It 'narrows by the run id (ordinal) and by the item id (any letter case)' {
            @(Get-AsrLease -Context $script:Context -RunId $script:RunId).Count | Should -Be 2
            @(Get-AsrLease -Context $script:Context -RunId 'dr-20261107-ffffffff').Count | Should -Be 1
            @(Get-AsrLease -Context $script:Context -RunId 'DR-20261107-0A1B2C3D').Count | Should -Be 0
            @(Get-AsrLease -Context $script:Context -ItemId $script:Items[0]).Count | Should -Be 2
            @(Get-AsrLease -Context $script:Context -ItemId $script:Items[0].ToUpperInvariant()).Count | Should -Be 2
            @(Get-AsrLease -Context $script:Context -RunId $script:RunId -ItemId $script:Items[1]).Count | Should -Be 1
            @(Get-AsrLease -Context $script:Context -RunId 'no-such-run').Count | Should -Be 0
        }

        It 'returns nothing for a folder that does not exist and refuses a context with no folder' {
            @(Get-AsrLease -Context (New-AsrTestContext -ArtifactsDir (Join-Path $TestDrive 'no-such-folder'))).Count | Should -Be 0
            { Get-AsrLease -Context (New-AsrTestContext) } | Should -Throw -ExceptionType ([System.ArgumentException])
        }

        # the run id of a lease is the same characters as the one that is asked for; a zero-width space or a soft hyphen makes another run.
        It 'returns no lease of a run whose id holds U+<Code>' -ForEach @(@{ Code = '200B'; Mark = [string][char]0x200B }, @{ Code = '00AD'; Mark = [string][char]0x00AD }) {
            @(Get-AsrLease -Context $script:Context -RunId ($script:RunId + $Mark)).Count | Should -Be 0
            @(Get-AsrLease -Context $script:Context -RunId ($script:RunId.Substring(0, 5) + $Mark + $script:RunId.Substring(5))).Count | Should -Be 0
            @(Get-AsrLease -Context $script:Context -ItemId ($script:Items[0] + $Mark)).Count | Should -Be 0
            @(Get-AsrLease -Context $script:Context -RunId $script:RunId).Count | Should -Be 2
        }

        It 'skips a file that is <Label>, and still returns the others' -ForEach @(
            @{ Label = 'not JSON'; Make = { 'nope' } }
            @{ Label = 'a JSON array'; Make = { '[1]' } }
            @{ Label = 'missing a member'; Make = { param($LeaseText) $LeaseText.Replace('"jobName": "job-01",', '') } }
            @{ Label = 'an object with a seventh member'; Make = { param($LeaseText) $LeaseText.Replace('"schemaVersion": 1,', '"schemaVersion": 1, "extra": 1,') } }
            @{ Label = 'of schema version 2'; Make = { param($LeaseText) $LeaseText.Replace('"schemaVersion": 1', '"schemaVersion": 2') } }
            @{ Label = 'of schema version "1" as text'; Make = { param($LeaseText) $LeaseText.Replace('"schemaVersion": 1', '"schemaVersion": "1"') } }
            @{ Label = 'a job name that is a number'; Make = { param($LeaseText) $LeaseText.Replace('"jobName": "job-01"', '"jobName": 5') } }
            @{ Label = 'a job name that is not a job name'; Make = { param($LeaseText) $LeaseText.Replace('"jobName": "job-01"', '"jobName": "a/b"') } }
            @{ Label = 'a start with the wrong format'; Make = { param($LeaseText) $LeaseText.Replace('"startRequestedUtc": "2026-11-07T12:00:00Z"', '"startRequestedUtc": "2026-11-07 12:00:00"') } }
            @{ Label = 'a start with a fraction'; Make = { param($LeaseText) $LeaseText.Replace('"startRequestedUtc": "2026-11-07T12:00:00Z"', '"startRequestedUtc": "2026-11-07T12:00:00.5Z"') } }
            @{ Label = 'an expiry with an offset'; Make = { param($LeaseText) $LeaseText.Replace('"expiresUtc": "2026-11-07T12:30:00Z"', '"expiresUtc": "2026-11-07T12:30:00+00:00"') } }
            @{ Label = 'a run id that is not one'; Make = { param($LeaseText) $LeaseText.Replace('"runId": "dr-20261107-0a1b2c3d"', '"runId": "DR 1"') } }
            @{ Label = 'an item that is not an item id'; Make = { param($LeaseText) $LeaseText.Replace('/replicationProtectedItems/vm-app-01"', '/replicationProtectedItems"') } }
            @{ Label = 'a run id that the file name does not carry'; Make = { param($LeaseText) $LeaseText.Replace('"runId": "dr-20261107-0a1b2c3d"', '"runId": "dr-20261107-0a1b2c3e"') } }
            @{ Label = 'a member twice'; Make = { param($LeaseText) $LeaseText.Replace('"schemaVersion": 1,', '"schemaVersion": 1, "schemaVersion": 1,') } }
        ) {
            $text = & $Make $script:ValidText
            $text | Should -Not -BeExactly $script:ValidText
            [System.IO.File]::WriteAllText($script:Valid, $text)
            $leases = @(Get-AsrLease -Context $script:Context)
            $leases.Count | Should -Be 2
            @($leases | Where-Object { $_.RunId -eq $script:RunId -and $_.ItemId -eq $script:Items[0] }).Count | Should -Be 0
        }

        It 'skips a copy of a lease under a name that does not belong to its content' {
            [System.IO.File]::WriteAllText((Join-Path $script:Dir 'asr-lease-dr-20261107-0a1b2c3d-000000000000.json'), $script:ValidText)
            @(Get-AsrLease -Context $script:Context).Count | Should -Be 3
        }

        # a copy of a lease whose file name differs from the name that belongs to its content only in letter case is no lease of that content (the valid file is taken away first,
        # because a file system that ignores the letter case would give the copy the old name).
        It 'skips a copy of a lease whose file name differs from the right name only in letter case' {
            $right = Split-Path -Leaf $script:Valid
            $cut = $right.LastIndexOf('-') + 1
            $wrong = $right.Substring(0, $cut) + $right.Substring($cut).ToUpperInvariant()
            $wrong | Should -Not -BeExactly $right
            Remove-Item -LiteralPath $script:Valid
            [System.IO.File]::WriteAllText((Join-Path $script:Dir $wrong), $script:ValidText)
            $leases = @(Get-AsrLease -Context $script:Context)
            $leases.Count | Should -Be 2
            @($leases | Where-Object { [string]::Equals($_.RunId, $script:RunId, [System.StringComparison]::Ordinal) -and [string]::Equals($_.ItemId, $script:Items[0], [System.StringComparison]::Ordinal) }).Count | Should -Be 0
        }

        It 'reads the top-level asr-lease files only: a file of another name and a file in a folder are not leases' {
            [System.IO.File]::WriteAllText((Join-Path $script:Dir 'other.json'), $script:ValidText)
            $null = New-Item -ItemType Directory -Path (Join-Path $script:Dir 'nested')
            [System.IO.File]::WriteAllText((Join-Path $script:Dir 'nested' (Split-Path -Leaf $script:Valid)), $script:ValidText)
            @(Get-AsrLease -Context $script:Context).Count | Should -Be 3
        }

        It 'reads a lease that has no job name as a lease with a null job name' {
            $third = (Get-AsrTestId -Kind 'container') + '/replicationProtectedItems/vm-app-03'
            $null = Write-AsrLease -Context $script:Context -ItemId $third -StartRequestedUtc $script:T0 -ExpiresUtc $script:T0.AddMinutes(30)
            $lease = @(Get-AsrLease -Context $script:Context -RunId $script:RunId -ItemId $third)[0]
            $lease.JobName | Should -BeNullOrEmpty
            @(Get-AsrLease -Context $script:Context -RunId $script:RunId).Count | Should -Be 3
        }
    }
}

# Learn lists 2026-07-01 as a stable version of the six Site Recovery operations that the module sends (the protected
# item Get, the test failover and its cleanup, the job Get, the test migration and its cleanup; the newest is 2026-11-01 and the bodies are the same) and 2021-04-01 for Tags - Update At Scope:
# all seven are kept, so no constant changes, and this test fails when one does.
Describe 'the api-versions of the seven operations of the module' {

    It 'sends the item read, the job read and the four starts at 2026-07-01 and the tags merge at 2021-04-01' {
        $world = New-AsrWorld
        Install-AsrWorld -World $world
        $migration = Install-MigrationItem -World $world
        $clock = New-AsrFakeClock
        Install-AsrFakeClock -Clock $clock
        $context = New-AsrTestContext
        $vault = Get-AsrTestId -Kind 'vault'
        $item = Get-AsrTestId -Kind 'item'
        $migrationItem = Get-AsrTestId -Kind 'migrationItem'
        $network = Get-AsrTestId -Kind 'network'
        $world.State.Jobs['job-1'] = @{ id = "$vault/replicationJobs/job-1"; name = 'job-1'; properties = @{ state = 'Succeeded' } }
        $null = Get-AsrReplicatedItem -Context $context -VaultId $vault -ItemId $item
        $null = Get-AsrJob -Context $context -JobId 'job-1' -VaultId $vault
        Show-ScenarioAfterPost -World $world -Scenario 'TestFailover' -Request $clock.Start
        $null = Start-AsrTestFailover -Context $context -ItemId $item -NetworkId $network -RecoveryPointId $null -Kind a2a
        $world.State.Operations = @('TestFailoverCleanup')
        Show-ScenarioAfterPost -World $world -Scenario 'TestFailoverCleanup' -Request $clock.Now -JobName 'cleanup-1'
        $null = Start-AsrTestFailoverCleanup -Context $context -ItemId $item -RunId 'dr-20261107-0a1b2c3d'
        Show-MigrationJobAfterPost -Migration $migration -Scenario 'TestMigrate' -Request $clock.Now -JobName 'migrate-1'
        $null = Start-AsrTestMigrate -Context $context -ItemId $migrationItem -NetworkId $network -RecoveryPointId ($migrationItem + '/migrationRecoveryPoints/rp-1') -Kind vmware-cbt
        Show-MigrationJobAfterPost -Migration $migration -Scenario 'TestMigrateCleanup' -Request $clock.Now -JobName 'migrate-cleanup-1'
        $null = Start-AsrTestMigrateCleanup -Context $context -ItemId $migrationItem -RunId 'dr-20261107-0a1b2c3d'
        $null = Set-AsrRunTags -Context $context -ResourceId (Get-AsrTestId -Kind 'machine') -RunId 'dr-20261107-0a1b2c3d' -ExpiresUtc $clock.Start.AddMinutes(30)

        $seen = @($world.Calls | ForEach-Object { '{0} {1}' -f $_.Method, [regex]::Replace($_.Path, '\A.*?/(?<tail>(?:testFailoverCleanup|testFailover|testMigrateCleanup|testMigrate)|replicationJobs/[^/]+|replicationProtectedItems/[^/]+|replicationMigrationItems/[^/]+|tags/default)\z', '${tail}') } | Sort-Object -Unique)
        $seen | Should -Contain 'GET replicationProtectedItems/vm-app-01'
        $seen | Should -Contain 'GET replicationJobs/job-1'
        foreach ($action in @('testFailover', 'testFailoverCleanup', 'testMigrate', 'testMigrateCleanup')) { $seen | Should -Contain "POST $action" }
        $seen | Should -Contain 'PATCH tags/default'
        foreach ($call in $world.Calls) {
            $expected = $(if ($call.Path.EndsWith('/providers/Microsoft.Resources/tags/default', [System.StringComparison]::Ordinal)) { '2021-04-01' } else { '2026-07-01' })
            $call.ApiVersion | Should -BeExactly $expected -Because "$($call.Method) of a call of the module"
        }
        @($world.Calls | Where-Object { $_.ApiVersion -ceq '2021-04-01' }).Count | Should -Be 1
    }
}

Describe 'the call set of the module' {
    BeforeAll {
        $script:CallSetPath = Join-Path $script:RepoRoot 'tests' 'replication-restore' 'fixtures' 'library' 'callset.json'
        $script:AllowedPlaceholder = @('{subscriptionId}', '{resourceGroup}', '{vault}', '{fabric}', '{container}', '{item}', '{job}')

        function ConvertTo-CallPattern {
            # The path of a recorded call with every name replaced by the placeholder of its segment.
            param([Parameter(Mandatory)][string]$Path)
            $pattern = $Path
            $pattern = [regex]::Replace($pattern, '\A/subscriptions/[0-9A-Fa-f-]{36}', '/subscriptions/{subscriptionId}')
            $pattern = [regex]::Replace($pattern, '/resourceGroups/[^/]+', '/resourceGroups/{resourceGroup}')
            $pattern = [regex]::Replace($pattern, '/vaults/[^/]+', '/vaults/{vault}')
            $pattern = [regex]::Replace($pattern, '/replicationFabrics/[^/]+', '/replicationFabrics/{fabric}')
            $pattern = [regex]::Replace($pattern, '/replicationProtectionContainers/[^/]+', '/replicationProtectionContainers/{container}')
            $pattern = [regex]::Replace($pattern, '/(replicationProtectedItems|replicationMigrationItems)/[^/]+', '/$1/{item}')
            $pattern = [regex]::Replace($pattern, '/replicationJobs/[^/]+', '/replicationJobs/{job}')
            $pattern = [regex]::Replace($pattern, '/virtualMachines/[^/]+', '/virtualMachines/{item}')
            $pattern
        }

        function Get-SortedCallRow {
            # Distinct {method, pathPattern} rows ordered by pathPattern and then method, both ordinal, as the file orders them.
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)
            $keyed = @($Row | ForEach-Object { [pscustomobject]@{ Key = ($_.pathPattern + [string][char]0 + $_.method); Row = $_ } })
            $keys = [string[]]@($keyed | ForEach-Object { $_.Key } | Select-Object -Unique)
            [System.Array]::Sort($keys, [System.StringComparer]::Ordinal)
            foreach ($key in $keys) { ($keyed | Where-Object { [string]::Equals($_.Key, $key, [System.StringComparison]::Ordinal) } | Select-Object -First 1).Row }
        }

        function Get-RecordedCallRow {
            param([Parameter(Mandatory)][pscustomobject]$World)
            $rows = @($World.Calls | ForEach-Object { [pscustomobject]@{ method = $_.Method; pathPattern = (ConvertTo-CallPattern -Path $_.Path) } })
            @(Get-SortedCallRow -Row $rows)
        }

        function Find-UnapprovedWrite {
            # The rows that are a write other than the four start actions and the tags merge.
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)
            foreach ($row in $Row) {
                if ([string]::Equals([string]$row.method, 'GET', [System.StringComparison]::Ordinal)) { continue }
                $isAction = [string]::Equals([string]$row.method, 'POST', [System.StringComparison]::Ordinal) -and [regex]::IsMatch([string]$row.pathPattern, '/(?:testFailover|testFailoverCleanup|testMigrate|testMigrateCleanup)\z', [System.Text.RegularExpressions.RegexOptions]::CultureInvariant)
                $isTags = [string]::Equals([string]$row.method, 'PATCH', [System.StringComparison]::Ordinal) -and ([string]$row.pathPattern).EndsWith('/providers/Microsoft.Resources/tags/default', [System.StringComparison]::Ordinal)
                if (-not ($isAction -or $isTags)) { $row }
            }
        }

        function Invoke-CallSetFlow {
            # Runs every call that the module can make against a fresh world, in the phase that the call set names, and returns the world.
            param([Parameter(Mandatory)][ValidateSet('restore', 'cleanup')][string]$Phase)
            $world = New-AsrWorld
            $world.Phase = $Phase
            Install-AsrWorld -World $world
            $clock = New-AsrFakeClock
            Install-AsrFakeClock -Clock $clock
            $migration = Install-MigrationItem -World $world
            $context = New-AsrTestContext
            $vault = Get-AsrTestId -Kind 'vault'
            $item = Get-AsrTestId -Kind 'item'
            $migrationItem = Get-AsrTestId -Kind 'migrationItem'
            $job = 'call-set-job-1'
            $world.State.Jobs[$job] = @{ id = ($vault + '/replicationJobs/' + $job); name = $job; properties = @{ state = 'Succeeded' } }
            if ($Phase -eq 'restore') {
                Add-AsrFakeRoute -World $world -Method GET -Pattern '/(?:replicationAppliances|replicationRecoveryServicesProviders|replicationFabrics|replicationMigrationItems|migrationRecoveryPoints)$' -Reply { @{ value = @() } }
                $null = @(Get-AsrReplicationAppliance -Context $context -VaultId $vault)
                $null = @(Get-AsrRecoveryServicesProvider -Context $context -VaultId $vault)
                $null = @(Get-AsrReplicationFabric -Context $context -VaultId $vault)
                $null = @(Get-AsrMigrationItem -Context $context -VaultId $vault)
                $null = Get-AsrMigrationItem -Context $context -VaultId $vault -ItemId $migrationItem
                $null = @(Get-AsrMigrationRecoveryPoint -Context $context -ItemId $migrationItem)
                $null = @(Get-AsrReplicatedItem -Context $context -VaultId $vault)
                $null = Get-AsrReplicatedItem -Context $context -VaultId $vault -ItemId $item
                $world.State.Points = @(@{ id = ($item + '/recoveryPoints/rp-1'); name = 'rp-1'; properties = @{ recoveryPointTime = '2026-11-07T11:50:00Z'; recoveryPointType = 'CrashConsistent' } })
                $null = @(Get-AsrRecoveryPoint -Context $context -ItemId $item)
                $null = Get-AsrJob -Context $context -JobId $job -VaultId $vault
                $null = Wait-AsrJob -Context $context -JobId $job -VaultId $vault -TimeoutMinutes 1 -PollSeconds 5
                Show-ScenarioAfterPost -World $world -Scenario 'TestFailover' -Request $clock.Start -JobName $job
                $null = Start-AsrTestFailover -Context $context -ItemId $item -NetworkId (Get-AsrTestId -Kind 'network') -RecoveryPointId ($item + '/recoveryPoints/rp-1') -Kind a2a
                Show-MigrationJobAfterPost -Migration $migration -Scenario 'TestMigrate' -Request $clock.Start -JobName $job
                $null = Start-AsrTestMigrate -Context $context -ItemId $migrationItem -NetworkId (Get-AsrTestId -Kind 'network') -RecoveryPointId ($migrationItem + '/migrationRecoveryPoints/rp-1') -Kind vmware-cbt
                $null = Set-AsrRunTags -Context $context -ResourceId (Get-AsrTestId -Kind 'machine') -RunId 'dr-20261107-0a1b2c3d' -ExpiresUtc $clock.Start.AddMinutes(30)
            }
            else {
                $world.State.Operations = @('TestFailoverCleanup')
                Show-ScenarioAfterPost -World $world -Scenario 'TestFailoverCleanup' -Request $clock.Start -JobName $job
                $null = Start-AsrTestFailoverCleanup -Context $context -ItemId $item -RunId 'dr-20261107-0a1b2c3d'
                Show-MigrationJobAfterPost -Migration $migration -Scenario 'TestMigrateCleanup' -Request $clock.Start -JobName $job
                $null = Start-AsrTestMigrateCleanup -Context $context -ItemId $migrationItem -RunId 'dr-20261107-0a1b2c3d'
                $null = Wait-AsrJob -Context $context -JobId $job -VaultId $vault -TimeoutMinutes 1 -PollSeconds 5
            }
            $world
        }

        $script:CallSet = [System.IO.File]::ReadAllText($script:CallSetPath) | ConvertFrom-Json
    }

    It 'is the call set file: schema version 1, a restore list and a cleanup list, each row a method and a path pattern' {
        @($script:CallSet.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'restore', 'cleanup')
        $script:CallSet.schemaVersion | Should -Be 1
        foreach ($list in @('restore', 'cleanup')) {
            @($script:CallSet.$list).Count | Should -BeGreaterThan 0
            foreach ($row in @($script:CallSet.$list)) { @($row.PSObject.Properties.Name) | Should -Be @('method', 'pathPattern') }
        }
    }

    It 'has rows that are distinct and ordered by path pattern and then method, in both lists, with no api-version or query' {
        foreach ($list in @('restore', 'cleanup')) {
            $rows = @($script:CallSet.$list)
            $sorted = @(Get-SortedCallRow -Row $rows)
            $sorted.Count | Should -Be $rows.Count -Because "the rows of $list are distinct"
            @($rows | ForEach-Object { $_.method + ' ' + $_.pathPattern }) | Should -Be @($sorted | ForEach-Object { $_.method + ' ' + $_.pathPattern }) -Because "the rows of $list are in order"
            foreach ($row in $rows) {
                $row.pathPattern | Should -Not -Match '[?&=]|api-version'
                $row.pathPattern | Should -Match '\A/subscriptions/\{subscriptionId\}/resourceGroups/\{resourceGroup\}/providers/'
                $left = $row.pathPattern -replace '\{(?:subscriptionId|resourceGroup|vault|fabric|container|item|job)\}', ''
                $left | Should -Not -Match '[{}]'
            }
        }
    }

    It 'names only GET, POST and PATCH, and no write but the four start actions and the tags merge' {
        foreach ($list in @('restore', 'cleanup')) {
            foreach ($row in @($script:CallSet.$list)) { $row.method | Should -BeIn @('GET', 'POST', 'PATCH') }
            @(Find-UnapprovedWrite -Row @($script:CallSet.$list)).Count | Should -Be 0
        }
    }

    It 'holds the two cleanup POSTs in the cleanup list and no start action but the cleanups there' {
        $writes = @($script:CallSet.cleanup | Where-Object { -not [string]::Equals($_.method, 'GET', [System.StringComparison]::Ordinal) })
        @($writes | ForEach-Object { $_.pathPattern.Substring($_.pathPattern.LastIndexOf('/') + 1) }) | Should -Be @('testMigrateCleanup', 'testFailoverCleanup')
        @($script:CallSet.restore | Where-Object { $_.pathPattern -match '/test(?:Failover|Migrate)Cleanup\z' }).Count | Should -Be 0
    }

    It 'is what the module sends in a restore flow: every call recorded through the mock, normalised, equals the restore list' {
        $world = Invoke-CallSetFlow -Phase restore
        $recorded = @(Get-RecordedCallRow -World $world)
        @($recorded | ForEach-Object { $_.method + ' ' + $_.pathPattern }) | Should -Be @($script:CallSet.restore | ForEach-Object { $_.method + ' ' + $_.pathPattern })
        @(Find-UnapprovedWrite -Row $recorded).Count | Should -Be 0
    }

    It 'is what the module sends in a cleanup flow: every call recorded through the mock, normalised, equals the cleanup list' {
        $world = Invoke-CallSetFlow -Phase cleanup
        $recorded = @(Get-RecordedCallRow -World $world)
        @($recorded | ForEach-Object { $_.method + ' ' + $_.pathPattern }) | Should -Be @($script:CallSet.cleanup | ForEach-Object { $_.method + ' ' + $_.pathPattern })
        @(Find-UnapprovedWrite -Row $recorded).Count | Should -Be 0
    }

    It 'never sends a request that carries a query other than the api-version or any other host than the ARM host' {
        foreach ($phase in @('restore', 'cleanup')) {
            $world = Invoke-CallSetFlow -Phase $phase
            foreach ($call in $world.Calls) {
                $call.Query | Should -Match '\Aapi-version=[0-9]{4}-[0-9]{2}-[0-9]{2}\z'
                $call.Uri | Should -BeLike 'https://management.azure.com/subscriptions/*'
            }
        }
    }

    # the contract at the door of the wrapper. Every call of the module passes exactly Context, Method and Uri to Invoke-ScanAzRest, and a Body for a write; no header,
    # no resource, no token for another audience and nothing that the mock could not bind. (A page after the first also passes UriParameter: the reader tests pin that.)
    It 'passes exactly Context, Method and Uri to the wrapper for a read, and a Body besides for a write, in the <Phase> flow' -ForEach @(@{ Phase = 'restore' }, @{ Phase = 'cleanup' }) {
        $world = Invoke-CallSetFlow -Phase $Phase
        $world.Calls.Count | Should -BeGreaterThan 3
        foreach ($call in $world.Calls) {
            $expected = @('Context', 'Method', 'Uri') + $(if ([string]::Equals($call.Method, 'GET', [System.StringComparison]::Ordinal)) { @() } else { @('Body') })
            @($call.BoundKey | Sort-Object) | Should -Be @($expected | Sort-Object) -Because "$($call.Method) $($call.Path)"
            @($call.Extra).Count | Should -Be 0 -Because "$($call.Method) $($call.Path) passed a parameter that the mock could not bind"
        }
        @($world.Calls | Where-Object { -not [string]::Equals($_.Method, 'GET', [System.StringComparison]::Ordinal) }).Count | Should -BeGreaterThan 0
    }

    It 'finds a write that the call set must not hold: <Label>' -ForEach @(
        @{ Label = 'a PUT'; Method = 'PUT'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.Compute/virtualMachines/{item}' }
        @{ Label = 'a DELETE'; Method = 'DELETE'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.Compute/virtualMachines/{item}' }
        @{ Label = 'a POST of a planned failover'; Method = 'POST'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.RecoveryServices/vaults/{vault}/replicationFabrics/{fabric}/replicationProtectionContainers/{container}/replicationProtectedItems/{item}/plannedFailover' }
        @{ Label = 'a POST of a path that only starts like an action'; Method = 'POST'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.RecoveryServices/vaults/{vault}/replicationFabrics/{fabric}/replicationProtectionContainers/{container}/replicationProtectedItems/{item}/testFailoverNow' }
        @{ Label = 'a PATCH of something that is not the tags'; Method = 'PATCH'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.Compute/virtualMachines/{item}' }
        @{ Label = 'a GET-looking POST of a read'; Method = 'POST'; Path = '/subscriptions/{subscriptionId}/resourceGroups/{resourceGroup}/providers/Microsoft.RecoveryServices/vaults/{vault}/replicationJobs/{job}' }
    ) {
        @(Find-UnapprovedWrite -Row @([pscustomobject]@{ method = $Method; pathPattern = $Path })).Count | Should -Be 1
    }

    It 'passes the writes that the call set may hold: the four actions and the tags merge' {
        @(Find-UnapprovedWrite -Row @($script:CallSet.restore + $script:CallSet.cleanup)).Count | Should -Be 0
    }

    It 'fails the comparison when a call is added or changed: a control over the recorded rows' {
        $world = Invoke-CallSetFlow -Phase cleanup
        $world.Calls.Add([pscustomobject]@{ Method = 'DELETE'; Path = ((Get-AsrTestId -Kind 'item')); Uri = ''; Query = ''; Body = $null; UriParameter = $null; Phase = 'cleanup'; ApiVersion = '' })
        $recorded = @(Get-RecordedCallRow -World $world)
        (@($recorded | ForEach-Object { $_.method + ' ' + $_.pathPattern }) -join "`n") | Should -Not -BeExactly (@($script:CallSet.cleanup | ForEach-Object { $_.method + ' ' + $_.pathPattern }) -join "`n")
        @(Find-UnapprovedWrite -Row $recorded).Count | Should -Be 1
    }
}

# ---- end of part 4 ----
