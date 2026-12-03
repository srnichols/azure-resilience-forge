#Requires -Version 7.4

# Invoke-RtoCollector, the run of the module rto-collector. Invoke-ScanAzRest is mocked with the fake of the support file and the one
# clock of the library is replaced, so that every instant of a result is known. Every platform shape here is observed-shape, documented or derived (labels.json): no restore job, Backup vault
# job or replication job was available to read, so no collector was validated live. The context of every run is built by New-StageContext, never by hand.

BeforeDiscovery {
    $script:GapCase = @(
        @{ Case = 'only the job start'; Member = @{ jobStartedAt = '2026-11-03T15:30:05.1234567Z' } }
        @{ Case = 'only the job completion'; Member = @{ jobCompletedAt = '2026-11-03T15:42:35.6234567Z' } }
        @{ Case = 'a job start that is an empty text'; Member = @{ jobStartedAt = ''; jobCompletedAt = '2026-11-03T15:42:35.6234567Z' } }
        @{ Case = 'a job start that is a word'; Member = @{ jobStartedAt = 'soon'; jobCompletedAt = '2026-11-03T15:42:35.6234567Z' } }
        @{ Case = 'a job start that is a number'; Member = @{ jobStartedAt = 7; jobCompletedAt = '2026-11-03T15:42:35.6234567Z' } }
        @{ Case = 'a job start with an offset in the text'; Member = @{ jobStartedAt = '2026-11-03T16:30:05+01:00'; jobCompletedAt = '2026-11-03T15:42:35.6234567Z' } }
        @{ Case = 'a job start with eight digits'; Member = @{ jobStartedAt = '2026-11-03T15:30:05.12345678Z'; jobCompletedAt = '2026-11-03T15:42:35.6234567Z' } }
        @{ Case = 'a job start that is a [datetime] of the kind Unspecified'; Member = @{ jobStartedAt = [datetime]::SpecifyKind([datetime]::new(2026, 11, 3, 15, 30, 5), [System.DateTimeKind]::Unspecified); jobCompletedAt = '2026-11-03T15:42:35.6234567Z' } }
    )
    $script:ProvidedCase = @(
        @{ Case = 'the stage-result contract text'; Started = '2026-11-03T15:30:05.1234567Z'; Completed = '2026-11-03T15:42:35.6234567Z' }
        @{ Case = 'a [datetime] of the kind Utc'; Started = [datetime]::new(2026, 11, 3, 15, 30, 5, [System.DateTimeKind]::Utc); Completed = [datetime]::new(2026, 11, 3, 15, 42, 35, [System.DateTimeKind]::Utc) }
        @{ Case = 'a [datetime] of the kind Local'; Started = [datetime]::new(2026, 11, 3, 15, 30, 5, [System.DateTimeKind]::Utc).ToLocalTime(); Completed = [datetime]::new(2026, 11, 3, 15, 42, 35, [System.DateTimeKind]::Utc).ToLocalTime() }
        @{ Case = 'a [datetimeoffset]'; Started = [datetimeoffset]::new(2026, 11, 3, 15, 30, 5, [timespan]::Zero); Completed = [datetimeoffset]::new(2026, 11, 3, 15, 42, 35, [timespan]::Zero) }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'RecoveryCollectorsTestSupport.ps1')
    $script:Import = Import-CollectorModule -Orchestrator
    $script:RsVault = Expand-CollectorText -Text $script:CollectorRsVaultTemplate
    $script:DpVault = Expand-CollectorText -Text $script:CollectorDpVaultTemplate
    $script:RsPoint = Expand-CollectorText -Text $script:CollectorRsPointTemplate
    $script:DpPoint = Expand-CollectorText -Text $script:CollectorDpPointTemplate
    $script:AsrPoint = Expand-CollectorText -Text $script:CollectorAsrPointTemplate
    $script:Native = [pscustomobject]@{ id = 'recovery-services-native'; version = '1.0.0'; kind = 'native' }
    $script:Now = '2026-11-03T18:00:00.0000000Z'

    # The timings of the Backup vault scenario (the job of the fixture starts at 15:40:05.1) and of the Site Recovery scenario (its job starts at 15:50:00.1).
    function Get-CollectorDpTiming { [CmdletBinding()] param() Get-CollectorTimingObject -Member @{ requestedAt = '2026-11-03T15:40:00.0000000Z'; dataReadyAt = '2026-11-03T16:30:00.0000000Z' } }
    function Get-CollectorSrTiming { [CmdletBinding()] param() Get-CollectorTimingObject -Member @{ requestedAt = '2026-11-03T15:49:00.0000000Z'; dataReadyAt = '2026-11-03T16:20:00.0000000Z' } }

    function Invoke-CollectorRtoRun {
        [CmdletBinding()]
        param(
            [object]$Timing = (Get-CollectorTimingObject),
            [object]$Point = (Get-CollectorPointObject),
            [AllowNull()][object]$Provider = $script:Native,
            [string[]]$SourceVaultId = @($script:RsVault),
            [hashtable]$Option = @{}
        )
        $context = Get-CollectorRunContext -Timing $Timing -Point $Point -Provider $Provider -SourceVaultId $SourceVaultId -ArtifactsDir $script:Directory
        Invoke-RtoCollector -Context $context -Options $Option
    }

    function Add-CollectorRsJobs {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        [CmdletBinding()]
        param([string]$Json = '')
        if ($Json.Length -eq 0) { $Json = Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json' }
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json $Json
    }

    function Add-CollectorDpJobs {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        [CmdletBinding()]
        param([string]$Json = '')
        if ($Json.Length -eq 0) { $Json = Get-CollectorFixtureText -Name 'dp-jobs-page2.json' }
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json $Json
    }

    # The Backup vault job list without its next link: the Backup job and the Restore job of the fixture.
    function Get-CollectorDpOnePageJson {
        [CmdletBinding()]
        param([scriptblock]$Edit = $null)
        $tree = Get-CollectorTree -Name 'dp-jobs-page1.json'
        [void]$tree.Remove('nextLink')
        if ($null -ne $Edit) { & $Edit $tree }
        ConvertTo-CollectorJson -InputObject $tree
    }
}

AfterAll {
    Remove-CollectorModule -State $script:Import
}

Describe 'Invoke-RtoCollector: the provider result is read first, so a provider that already timed the job costs no call' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'makes no call, adds no measurement and is complete when the provider result carries both job timings: <Case>' -ForEach $script:ProvidedCase {
        $timing = Get-CollectorTimingObject -Member @{ jobStartedAt = $Started; jobCompletedAt = $Completed }
        $result = Invoke-CollectorRtoRun -Timing $timing
        Should -Invoke Invoke-ScanAzRest -ModuleName RecoveryCollectors -Times 0 -Exactly
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.fraction | Should -Be 1
        $result.coverage.scope.unit | Should -BeExactly 'field'
        $result.coverage.scope.total | Should -Be 2
        $result.coverage.scope.inspected | Should -Be 2
        @($result.measurements) | Should -HaveCount 0
        $result.PSObject.Properties.Name | Should -Not -Contain 'evidence'
        Test-Path -LiteralPath $script:Directory | Should -BeFalse -Because 'a run that read nothing writes nothing'
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'reads the platform for what the provider result lacks: <Case>' -ForEach $script:GapCase {
        Add-CollectorRsJobs
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorTimingObject -Member $Member)
        $script:Fake.Calls | Should -HaveCount 1
        $result.coverage.state | Should -BeExactly 'complete'
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.started' | Should -Not -BeNullOrEmpty
    }

    It 'is complete with no call even when the timers are absent: the timers are written in the gap branch only' {
        $timing = Get-CollectorTimingObject -Member @{ jobStartedAt = '2026-11-03T15:30:05.1234567Z'; jobCompletedAt = '2026-11-03T15:42:35.6234567Z' } -Remove @('requestedAt', 'dataReadyAt')
        $result = Invoke-CollectorRtoRun -Timing $timing
        $script:Fake.Calls | Should -HaveCount 0
        @($result.measurements) | Should -HaveCount 0
    }

    It 'adds no timer in the no-gap branch even though the timings hold them' {
        $timing = Get-CollectorTimingObject -Member @{ jobStartedAt = '2026-11-03T15:30:05.1234567Z'; jobCompletedAt = '2026-11-03T15:42:35.6234567Z' }
        $result = Invoke-CollectorRtoRun -Timing $timing
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.requested' | Should -BeNullOrEmpty
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.data.ready' | Should -BeNullOrEmpty
    }

    It 'is not fooled by a context with no Restore member, no Timings or an empty Restore: it reads the platform or says that it found no job' {
        $context = [pscustomobject]@{ Stage = 'score'; DeadlineUtc = [datetime]::UtcNow.AddMinutes(5); ArtifactsDir = $script:Directory }
        $result = Invoke-RtoCollector -Context $context -Options @{}
        $script:Fake.Calls | Should -HaveCount 0
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'job-not-found'
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }
}

Describe 'Invoke-RtoCollector: the Recovery Services vault (derived fixtures: the shape of a restore job is an assumption)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'writes the two Forge timers and the three platform measurements of the job, each with its source, its unit and its observation time' {
        Add-CollectorRsJobs
        $result = Invoke-CollectorRtoRun
        $script:Fake.Calls | Should -HaveCount 1
        $result.stage | Should -BeExactly 'score'
        $result.module.id | Should -BeExactly 'rto-collector'
        $result.module.class | Should -BeExactly 'metrics-collector'
        $result.module.maturity | Should -BeExactly 'ga'
        $result.module.sources | Should -Contain 'Microsoft.RecoveryServices@2026-10-01'
        $result.mode | Should -BeExactly 'advisory'
        $result.required | Should -BeFalse
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.total | Should -Be 2
        $result.coverage.scope.inspected | Should -Be 2
        @($result.findings) | Should -HaveCount 0
        @($result.measurements) | Should -HaveCount 5
        $expected = @(
            @{ Name = 'restore.requested'; Value = '2026-11-03T15:30:00.0000000Z'; Unit = 'utc'; Source = 'forge-timer'; ObservedAt = '2026-11-03T15:30:00.0000000Z' }
            @{ Name = 'restore.data.ready'; Value = '2026-11-03T16:10:00.0000000Z'; Unit = 'utc'; Source = 'forge-timer'; ObservedAt = '2026-11-03T16:10:00.0000000Z' }
            @{ Name = 'restore.job.started'; Value = '2026-11-03T15:30:05.1234567Z'; Unit = 'utc'; Source = 'platform'; ObservedAt = '2026-11-03T18:00:00.0000000Z' }
            @{ Name = 'restore.job.completed'; Value = '2026-11-03T15:42:35.6234567Z'; Unit = 'utc'; Source = 'platform'; ObservedAt = '2026-11-03T18:00:00.0000000Z' }
            @{ Name = 'restore.job.duration'; Value = 750.5; Unit = 's'; Source = 'platform'; ObservedAt = '2026-11-03T18:00:00.0000000Z' }
        )
        foreach ($row in $expected) {
            $measurement = Get-CollectorNamedMeasurement -Result $result -Name $row.Name
            $measurement | Should -Not -BeNullOrEmpty -Because $row.Name
            $measurement.value | Should -Be $row.Value
            $measurement.unit | Should -BeExactly $row.Unit
            $measurement.source | Should -BeExactly $row.Source
            $measurement.observedAt | Should -BeExactly $row.ObservedAt
        }
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Errors) | Should -HaveCount 0
        @($check.Warnings) | Should -HaveCount 0
    }

    It 'writes the platform start and no completion for a job that is still in progress, and is partial with the reason platform-field-absent' {
        $json = Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json'
        $tree = ConvertFrom-CollectorJsonText -Text $json
        $tree['value'][0]['properties']['status'] = 'InProgress'
        Add-CollectorRsJobs -Json (ConvertTo-CollectorJson -InputObject $tree)
        $result = Invoke-CollectorRtoRun
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'platform-field-absent'
        $result.coverage.scope.total | Should -Be 2
        $result.coverage.scope.inspected | Should -Be 1
        $result.coverage.scope.skipped | Should -Be 1
        $result.coverage.fraction | Should -Be 0.5
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.started' | Should -Not -BeNullOrEmpty
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.completed' | Should -BeNullOrEmpty
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.duration' | Should -BeNullOrEmpty
        @($result.findings) | Should -HaveCount 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'gives a recovery finding of severity high for a failed job, with no name and no resource reference, and no completion' {
        $tree = ConvertFrom-CollectorJsonText -Text (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        $tree['value'][0]['properties']['status'] = 'Failed'
        Add-CollectorRsJobs -Json (ConvertTo-CollectorJson -InputObject $tree)
        $result = Invoke-CollectorRtoRun
        $result.coverage.state | Should -BeExactly 'partial'
        @($result.findings) | Should -HaveCount 1
        $finding = $result.findings[0]
        $finding.severity | Should -BeExactly 'high'
        $finding.category | Should -BeExactly 'recovery'
        $finding.id | Should -BeExactly 'rto-collector-job-failed'
        $finding.PSObject.Properties.Name | Should -Not -Contain 'resourceRef'
        ConvertTo-Json -InputObject $finding -Depth 4 | Should -Not -Match 'contoso|fabrikam|rsv'
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.completed' | Should -BeNullOrEmpty
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'gives <Finding> for the status word <Word> of a Recovery Services job and is <State>' -ForEach @(
        @{ Word = 'Completed'; Finding = 0; State = 'complete' }
        @{ Word = 'CompletedWithWarnings'; Finding = 0; State = 'complete' }
        @{ Word = 'InProgress'; Finding = 0; State = 'partial' }
        @{ Word = 'Failed'; Finding = 1; State = 'partial' }
        @{ Word = 'Cancelled'; Finding = 0; State = 'partial' }
        @{ Word = 'Started'; Finding = 0; State = 'partial' }
        @{ Word = 'completed'; Finding = 0; State = 'partial' }
        @{ Word = ('Completed' + [char]0x200B); Finding = 0; State = 'partial' }
    ) {
        $tree = ConvertFrom-CollectorJsonText -Text (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        $tree['value'][0]['properties']['status'] = $Word
        Add-CollectorRsJobs -Json (ConvertTo-CollectorJson -InputObject $tree)
        $result = Invoke-CollectorRtoRun
        $result.coverage.state | Should -BeExactly $State
        @($result.findings) | Should -HaveCount $Finding
        if ($State -ceq 'complete') { Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.completed' | Should -Not -BeNullOrEmpty }
        else { Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.completed' | Should -BeNullOrEmpty }
    }

    It 'yields restore.job.started and no restore.job.completed for a job with a startTime and no endTime (the case that must fail), and is partial' {
        $tree = ConvertFrom-CollectorJsonText -Text (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        [void]$tree['value'][0]['properties'].Remove('endTime')
        Add-CollectorRsJobs -Json (ConvertTo-CollectorJson -InputObject $tree)
        $result = Invoke-CollectorRtoRun
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.started' | Should -Not -BeNullOrEmpty
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.completed' | Should -BeNullOrEmpty
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.duration' | Should -BeNullOrEmpty
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'platform-field-absent'
    }

    It 'never replaces a missing time with the clock: the one clock reading is 18:00 and no measurement carries it as a value' {
        $tree = ConvertFrom-CollectorJsonText -Text (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        [void]$tree['value'][0]['properties'].Remove('endTime')
        Add-CollectorRsJobs -Json (ConvertTo-CollectorJson -InputObject $tree)
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorTimingObject -Remove @('requestedAt', 'dataReadyAt'))
        foreach ($measurement in @($result.measurements)) { if ($measurement.unit -ceq 'utc') { $measurement.value | Should -Not -Match '^2026-11-03T18:00' } }
    }

    It 'counts a timing that the provider supplied as a field that is known, and still reads the job for the other one' {
        Add-CollectorRsJobs
        $timing = Get-CollectorTimingObject -Member @{ jobStartedAt = '2026-11-03T15:30:05.1234567Z' }
        $result = Invoke-CollectorRtoRun -Timing $timing
        $script:Fake.Calls | Should -HaveCount 1
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.inspected | Should -Be 2
    }

    It 'is partial when the provider supplied the start and the job is in progress: one of two fields' {
        $tree = ConvertFrom-CollectorJsonText -Text (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        $tree['value'][0]['properties']['status'] = 'InProgress'
        Add-CollectorRsJobs -Json (ConvertTo-CollectorJson -InputObject $tree)
        $timing = Get-CollectorTimingObject -Member @{ jobStartedAt = '2026-11-03T15:30:05.1234567Z' }
        $result = Invoke-CollectorRtoRun -Timing $timing
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.scope.inspected | Should -Be 1
    }

    It 'says unavailable(job-not-found) when the list holds no restore job of the item, and still writes the timers' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-empty.json')
        $result = Invoke-CollectorRtoRun
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'job-not-found'
        @($result.measurements | ForEach-Object { $_.name } | Sort-Object) | Should -Be @('restore.data.ready', 'restore.requested')
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount 1
    }

    It 'says unavailable(job-not-found) with the candidate count in the evidence and no platform measurement when two restore jobs of the item start within 60 seconds' {
        $tree = ConvertFrom-CollectorJsonText -Text (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        $second = Copy-CollectorTree -Tree $tree['value'][0]
        $second['properties']['startTime'] = '2026-11-03T15:30:40.0000000Z'
        $tree['value'] = @($tree['value'][0], $second)
        Add-CollectorRsJobs -Json (ConvertTo-CollectorJson -InputObject $tree)
        $result = Invoke-CollectorRtoRun
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'job-not-found'
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.started' | Should -BeNullOrEmpty
        $evidence = Get-Content -LiteralPath (Join-Path $script:Directory 'rto-collector.evidence.json') -Raw | ConvertFrom-Json
        $evidence.candidates | Should -Be 2
        $evidence.ambiguousCandidates | Should -Be 2
        $evidence.outcome | Should -BeExactly 'ambiguous'
    }

    It 'says unavailable(role) on a 403, names the missing role by its name in one info finding and in the evidence, and keeps the timers' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Status 403 -Code 'AuthorizationFailed'
        $result = Invoke-CollectorRtoRun
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'role'
        @($result.findings) | Should -HaveCount 1
        $result.findings[0].severity | Should -BeExactly 'info'
        $result.findings[0].category | Should -BeExactly 'configuration'
        $result.findings[0].title | Should -Match 'Backup Reader'
        @($result.measurements | ForEach-Object { $_.name } | Sort-Object) | Should -Be @('restore.data.ready', 'restore.requested')
        (Get-Content -LiteralPath (Join-Path $script:Directory 'rto-collector.evidence.json') -Raw | ConvertFrom-Json).missingRole | Should -BeExactly 'Backup Reader'
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'says unavailable(timeout) when the deadline passes' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Deadline
        $result = Invoke-CollectorRtoRun
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'timeout'
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'says unavailable(engine-error), with the two tokens of the failure in the evidence and never its message, when the first read fails with <Status>' -ForEach @(
        @{ Status = 429; Code = 'TooManyRequests' }
        @{ Status = 500; Code = 'InternalServerError' }
        @{ Status = 401; Code = 'ExpiredAuthenticationToken' }
    ) {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Status $Status -Code $Code
        $result = Invoke-CollectorRtoRun
        $script:Fake.Calls | Should -HaveCount 1 -Because 'the collectors never retry'
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'engine-error'
        $evidence = Get-Content -LiteralPath (Join-Path $script:Directory 'rto-collector.evidence.json') -Raw | ConvertFrom-Json
        $evidence.failure.StatusCode | Should -BeExactly ([string]$Status)
        $evidence.failure.ServiceCode | Should -BeExactly $Code
        (Test-StageModuleResult -Result $result).Warnings | Should -HaveCount 0
    }

    It 'says unavailable(job-not-found) and not an engine error when the service answers 404' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Status 404 -Code 'ResourceNotFound'
        $result = Invoke-CollectorRtoRun
        $result.coverage.reason | Should -BeExactly 'job-not-found'
    }

    It 'is partial(platform-field-absent) with the failure in the evidence when a later page fails after the job was read' {
        $tree = ConvertFrom-CollectorJsonText -Text (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        $tree['nextLink'] = 'https://arm.example.invalid' + $script:RsVault + '/backupJobs?api-version=2026-10-01&$skipToken=p2'
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Parameter @{ '$skipToken' = '^p2$' } -Status 500 -Code 'InternalServerError'
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        $result = Invoke-CollectorRtoRun
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'platform-field-absent'
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.started' | Should -Not -BeNullOrEmpty
        $evidence = Get-Content -LiteralPath (Join-Path $script:Directory 'rto-collector.evidence.json') -Raw | ConvertFrom-Json
        $evidence.gaps | Should -Contain 'page-failed'
        $evidence.failure.StatusCode | Should -BeExactly '500'
    }

    It 'is partial(platform-field-absent) and records the gap when the page bound is reached, though the job was found' {
        $tree = ConvertFrom-CollectorJsonText -Text (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        $tree['nextLink'] = 'https://arm.example.invalid' + $script:RsVault + '/backupJobs?api-version=2026-10-01&$skipToken=p2'
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Parameter @{ '$skipToken' = '^p[0-9]$' } -Json (ConvertTo-CollectorJson -InputObject @{ value = @(); nextLink = ('https://arm.example.invalid' + $script:RsVault + '/backupJobs?api-version=2026-10-01&$skipToken=p3') })
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        $result = Invoke-CollectorRtoRun
        $result.coverage.state | Should -BeExactly 'partial'
        (Get-Content -LiteralPath (Join-Path $script:Directory 'rto-collector.evidence.json') -Raw | ConvertFrom-Json).gaps | Should -Contain 'page-bound'
    }

    It 'passes through an exception that is neither a 403 nor the deadline' {
        Add-CollectorRsJobs
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { throw [System.InvalidOperationException]::new('an unexpected failure') }
        { Invoke-CollectorRtoRun } | Should -Throw
    }
}

Describe 'Invoke-RtoCollector: the Backup vault (documented fixtures: no Backup vault was ever read)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'finds the restore job by the recovery point that it names and writes the three platform measurements and the timers' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorDpOnePageJson)
        $point = Get-CollectorPointObject -Member @{ id = $script:DpPoint; source = 'azure-backup' }
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorDpTiming) -Point $point -SourceVaultId @($script:DpVault)
        $script:Fake.Calls | Should -HaveCount 1
        $script:Fake.Calls[0].Uri | Should -BeExactly ($script:DpVault + '/backupJobs?api-version=2026-07-01')
        $result.coverage.state | Should -BeExactly 'complete'
        $result.module.sources | Should -Contain 'Microsoft.DataProtection@2026-07-01'
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.started').value | Should -BeExactly '2026-11-03T15:40:05.1000000Z'
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.completed').value | Should -BeExactly '2026-11-03T16:05:08.6000000Z'
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.duration').value | Should -Be 1503.5
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.requested').value | Should -BeExactly '2026-11-03T15:40:00.0000000Z'
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'still yields restore.job.started for a Backup vault job without an endTime' {
        $json = Get-CollectorDpOnePageJson -Edit { param($tree) [void]$tree['value'][1]['properties'].Remove('endTime') }
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json $json
        $point = Get-CollectorPointObject -Member @{ id = $script:DpPoint }
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorDpTiming) -Point $point -SourceVaultId @($script:DpVault)
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.started' | Should -Not -BeNullOrEmpty
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.completed' | Should -BeNullOrEmpty
        $result.coverage.state | Should -BeExactly 'partial'
    }

    It 'says unavailable(job-not-found), with no platform measurement, when two restore jobs of the same recovery point start within 60 seconds' {
        $json = Get-CollectorDpOnePageJson -Edit {
            param($tree)
            $second = Copy-CollectorTree -Tree $tree['value'][1]
            $second['properties']['startTime'] = '2026-11-03T15:40:50.0000000Z'
            $tree['value'] = @($tree['value'][1], $second)
        }
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json $json
        $point = Get-CollectorPointObject -Member @{ id = $script:DpPoint }
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorDpTiming) -Point $point -SourceVaultId @($script:DpVault)
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'job-not-found'
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.started' | Should -BeNullOrEmpty
        (Get-Content -LiteralPath (Join-Path $script:Directory 'rto-collector.evidence.json') -Raw | ConvertFrom-Json).ambiguousCandidates | Should -Be 2
    }

    It 'gives a recovery finding for a Data Protection job that was <Word>, and none for a job that is in progress' -ForEach @(
        @{ Word = 'Failed'; Finding = 1 }
        @{ Word = 'Cancelled'; Finding = 1 }
        @{ Word = 'InProgress'; Finding = 0 }
        @{ Word = 'Started'; Finding = 0 }
    ) {
        $json = Get-CollectorDpOnePageJson -Edit { param($tree) $tree['value'][1]['properties']['status'] = $Word }
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json $json
        $point = Get-CollectorPointObject -Member @{ id = $script:DpPoint }
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorDpTiming) -Point $point -SourceVaultId @($script:DpVault)
        @($result.findings) | Should -HaveCount $Finding
        if ($Finding -gt 0) { $result.findings[0].severity | Should -BeExactly 'high' }
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.completed' | Should -BeNullOrEmpty
        $result.coverage.state | Should -BeExactly 'partial'
    }

    It 'names the role Reader for a 403 on a Backup vault' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Status 403 -Code 'AuthorizationFailed'
        $point = Get-CollectorPointObject -Member @{ id = $script:DpPoint }
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorDpTiming) -Point $point -SourceVaultId @($script:DpVault)
        $result.coverage.reason | Should -BeExactly 'role'
        $result.findings[0].title | Should -Match 'Reader'
        $result.findings[0].title | Should -Not -Match 'Backup Reader'
        (Get-Content -LiteralPath (Join-Path $script:Directory 'rto-collector.evidence.json') -Raw | ConvertFrom-Json).missingRole | Should -BeExactly 'Reader'
    }
}

Describe 'Invoke-RtoCollector: the Site Recovery path (documented fixtures: the replication jobs read is unverified)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'reads the replication job only when the recovery point says that Site Recovery holds it, and writes its times' {
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Json (Get-CollectorFixtureText -Name 'asr-jobs.json')
        $point = Get-CollectorPointObject -Member @{ id = $script:AsrPoint; source = 'azure-site-recovery' }
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorSrTiming) -Point $point
        $script:Fake.Calls | Should -HaveCount 1
        $script:Fake.Calls[0].Path | Should -BeExactly ($script:RsVault + '/replicationJobs')
        $script:Fake.Calls[0].Query | Should -BeExactly 'api-version=2026-07-01'
        $result.coverage.state | Should -BeExactly 'complete'
        $result.module.sources | Should -Contain 'Microsoft.RecoveryServices@2026-07-01'
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.started').value | Should -BeExactly '2026-11-03T15:50:00.1234567Z'
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.completed').value | Should -BeExactly '2026-11-03T15:55:30.0000000Z'
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.duration').value | Should -Be 329.877
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'does not take the Site Recovery path for a recovery point of another source: <Source>' -ForEach @(
        @{ Source = 'azure-backup' }
        @{ Source = 'Azure-Site-Recovery' }
        @{ Source = 'azure-site-recovery ' }
        @{ Source = $null }
    ) {
        Add-CollectorRsJobs
        $point = Get-CollectorPointObject -Member @{ source = $Source }
        $result = Invoke-CollectorRtoRun -Point $point
        $script:Fake.Calls[0].Path | Should -BeExactly ($script:RsVault + '/backupJobs')
        $result.coverage.state | Should -BeExactly 'complete'
    }

    It 'names the role Site Recovery Reader for a 403 on the Site Recovery path' {
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Status 403 -Code 'AuthorizationFailed'
        $point = Get-CollectorPointObject -Member @{ id = $script:AsrPoint; source = 'azure-site-recovery' }
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorSrTiming) -Point $point
        $result.coverage.reason | Should -BeExactly 'role'
        $result.findings[0].title | Should -Match 'Site Recovery Reader'
    }

    It 'gives a recovery finding for a failed replication job and no completion' {
        $json = ConvertTo-CollectorJson -InputObject (& { $tree = Get-CollectorTree -Name 'asr-jobs.json'; $tree['value'][0]['properties']['state'] = 'Failed'; $tree })
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Json $json
        $point = Get-CollectorPointObject -Member @{ id = $script:AsrPoint; source = 'azure-site-recovery' }
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorSrTiming) -Point $point
        @($result.findings) | Should -HaveCount 1
        $result.findings[0].category | Should -BeExactly 'recovery'
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.job.completed' | Should -BeNullOrEmpty
    }
}

Describe 'Invoke-RtoCollector: the explicit job id and the vault that decides' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'reads an explicit Recovery Services job id alone, with one GET and no list, whatever the recovery point says' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs/[^/]+$' -Json (Get-CollectorFixtureText -Name 'rs-job-restore-completed.json')
        $jobId = $script:RsVault + '/backupJobs/' + (Expand-CollectorText -Text '<guid-21>')
        $result = Invoke-CollectorRtoRun -Option @{ jobResourceId = $jobId } -Point (Get-CollectorPointObject -Remove @('id'))
        $script:Fake.Calls | Should -HaveCount 1
        $script:Fake.Calls[0].Uri | Should -BeExactly ($jobId + '?api-version=2026-10-01')
        $result.coverage.state | Should -BeExactly 'complete'
        $evidence = Get-Content -LiteralPath (Join-Path $script:Directory 'rto-collector.evidence.json') -Raw | ConvertFrom-Json
        $evidence.discovery | Should -BeExactly 'explicit'
        $evidence.vaultSource | Should -BeExactly 'restored-refs'
    }

    It 'takes the vault of an explicit job id when the restored refs name none, and says so in the evidence' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs/[^/]+$' -Json (Get-CollectorFixtureText -Name 'rs-job-restore-completed.json')
        $jobId = $script:RsVault + '/backupJobs/' + (Expand-CollectorText -Text '<guid-21>')
        $result = Invoke-CollectorRtoRun -Option @{ jobResourceId = $jobId } -SourceVaultId @() -Point (Get-CollectorPointObject -Remove @('id'))
        $result.coverage.state | Should -BeExactly 'complete'
        $evidence = Get-Content -LiteralPath (Join-Path $script:Directory 'rto-collector.evidence.json') -Raw | ConvertFrom-Json
        $evidence.vaultSource | Should -BeExactly 'job-resource-id'
        $evidence.vaultKind | Should -BeExactly 'recovery-services'
    }

    It 'takes the vault of the recovery point id when nothing else names one, and says so in the evidence' {
        Add-CollectorRsJobs
        $result = Invoke-CollectorRtoRun -SourceVaultId @()
        $result.coverage.state | Should -BeExactly 'complete'
        (Get-Content -LiteralPath (Join-Path $script:Directory 'rto-collector.evidence.json') -Raw | ConvertFrom-Json).vaultSource | Should -BeExactly 'recovery-point'
    }

    It 'takes the vault of the restored refs before the explicit job id and the recovery point id' {
        Add-CollectorRsJobs
        $result = Invoke-CollectorRtoRun -SourceVaultId @($script:RsVault.ToUpperInvariant())
        $result.coverage.state | Should -BeExactly 'complete'
        (Get-Content -LiteralPath (Join-Path $script:Directory 'rto-collector.evidence.json') -Raw | ConvertFrom-Json).vaultSource | Should -BeExactly 'restored-refs'
    }

    It 'accepts the same vault named twice with another letter case, and says unavailable(input-format) for two different vaults, with no call' {
        Add-CollectorRsJobs
        $same = Invoke-CollectorRtoRun -SourceVaultId @($script:RsVault, $script:RsVault.ToUpperInvariant())
        $same.coverage.state | Should -BeExactly 'complete'
        $script:Fake = New-CollectorFake
        $other = $script:RsVault.Replace('rsv-contoso', 'rsv-other')
        $different = Invoke-CollectorRtoRun -SourceVaultId @($script:RsVault, $other)
        $script:Fake.Calls | Should -HaveCount 0
        $different.coverage.state | Should -BeExactly 'unavailable'
        $different.coverage.reason | Should -BeExactly 'input-format'
        @($different.measurements | ForEach-Object { $_.name } | Sort-Object) | Should -Be @('restore.data.ready', 'restore.requested')
    }

    It 'says unavailable(input-format), with no call, when the explicit job id is <Case>' -ForEach @(
        @{ Case = 'of no known shape'; Id = 'job-1' }
        @{ Case = 'a vault id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-contoso' }
        @{ Case = 'a job of a vault kind that contradicts the vault of the restored refs'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv-contoso/backupJobs/j1' }
        @{ Case = 'a job with a parenthesis'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-contoso/backupJobs/j(1)' }
    ) {
        $result = Invoke-CollectorRtoRun -Option @{ jobResourceId = $Id }
        $script:Fake.Calls | Should -HaveCount 0
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'input-format'
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'says unavailable(job-not-found), with no call and the timers, when no source names a vault: <Case>' -ForEach @(
        @{ Case = 'no vault anywhere'; Point = @{ id = $null }; Vault = @() }
        @{ Case = 'a vault id that is no resource id'; Point = @{ id = $null }; Vault = @('not-an-id') }
        @{ Case = 'a recovery point id that is no resource id'; Point = @{ id = 'point-1' }; Vault = @() }
    ) {
        $result = Invoke-CollectorRtoRun -Point (Get-CollectorPointObject -Member $Point) -SourceVaultId $Vault
        $script:Fake.Calls | Should -HaveCount 0
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'job-not-found'
        @($result.measurements | ForEach-Object { $_.name } | Sort-Object) | Should -Be @('restore.data.ready', 'restore.requested')
    }

    It 'says not-applicable(no-platform-job), with no call, for a vault of another kind, and keeps the timers' {
        $other = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.Storage/storageAccounts/stcontoso'
        $result = Invoke-CollectorRtoRun -SourceVaultId @($other) -Point (Get-CollectorPointObject -Member @{ id = $other + '/x/1' })
        $script:Fake.Calls | Should -HaveCount 0
        $result.coverage.state | Should -BeExactly 'not-applicable'
        $result.coverage.reason | Should -BeExactly 'no-platform-job'
        @($result.measurements | ForEach-Object { $_.name } | Sort-Object) | Should -Be @('restore.data.ready', 'restore.requested')
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'compares the namespace and the type of the vault as whole segments: a vault whose name holds RecoveryServices is not one' {
        $vault = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.Storage/storageAccounts/vaultsRecoveryServices'
        $result = Invoke-CollectorRtoRun -SourceVaultId @($vault) -Point (Get-CollectorPointObject -Remove @('id'))
        $result.coverage.state | Should -BeExactly 'not-applicable'
        $script:Fake.Calls | Should -HaveCount 0
    }

    It 'makes no platform job read for an open-source or partner provider, and is not-applicable(no-platform-job) before anything else: <Kind>' -ForEach @(
        @{ Kind = 'oss' }
        @{ Kind = 'partner' }
    ) {
        $provider = [pscustomobject]@{ id = 'a-provider'; version = '1.0.0'; kind = $Kind }
        $result = Invoke-CollectorRtoRun -Provider $provider -SourceVaultId @()
        $script:Fake.Calls | Should -HaveCount 0
        $result.coverage.state | Should -BeExactly 'not-applicable'
        $result.coverage.reason | Should -BeExactly 'no-platform-job'
        @($result.measurements) | Should -HaveCount 0
        Test-Path -LiteralPath $script:Directory | Should -BeFalse
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'does not let a provider that is not an object with the kind oss or partner skip the platform: <Case>' -ForEach @(
        @{ Case = 'a native provider'; Provider = ([pscustomobject]@{ id = 'p'; version = '1'; kind = 'native' }) }
        @{ Case = 'a provider named by a text'; Provider = 'partner' }
        @{ Case = 'no provider'; Provider = $null }
        @{ Case = 'the kind in another letter case'; Provider = ([pscustomobject]@{ id = 'p'; version = '1'; kind = 'OSS' }) }
        @{ Case = 'a kind with an invisible character'; Provider = ([pscustomobject]@{ id = 'p'; version = '1'; kind = ('oss' + [char]0x200B) }) }
    ) {
        Add-CollectorRsJobs
        $result = Invoke-CollectorRtoRun -Provider $Provider
        $script:Fake.Calls | Should -HaveCount 1
        $result.coverage.state | Should -BeExactly 'complete'
    }
}

Describe 'Invoke-RtoCollector: the Forge timers' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'gives a timer for each key that holds an instant and none for a key that is absent, null or unreadable: <Case>' -ForEach @(
        @{ Case = 'both'; Member = @{}; Remove = @(); Names = @('restore.data.ready', 'restore.requested') }
        @{ Case = 'no requestedAt'; Member = @{}; Remove = @('requestedAt'); Names = @('restore.data.ready') }
        @{ Case = 'no dataReadyAt'; Member = @{}; Remove = @('dataReadyAt'); Names = @('restore.requested') }
        @{ Case = 'a null requestedAt'; Member = @{ requestedAt = $null }; Remove = @(); Names = @('restore.data.ready') }
        @{ Case = 'an unreadable requestedAt'; Member = @{ requestedAt = 'soon' }; Remove = @(); Names = @('restore.data.ready') }
        @{ Case = 'a dataReadyAt of the kind Unspecified'; Member = @{ dataReadyAt = [datetime]::SpecifyKind([datetime]::new(2026, 11, 3, 16, 10, 0), [System.DateTimeKind]::Unspecified) }; Remove = @(); Names = @('restore.requested') }
        @{ Case = 'neither'; Member = @{ requestedAt = $null; dataReadyAt = $null }; Remove = @(); Names = @() }
    ) {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-empty.json')
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorTimingObject -Member $Member -Remove $Remove)
        @($result.measurements | ForEach-Object { $_.name } | Sort-Object) | Should -Be @($Names)
        foreach ($measurement in @($result.measurements)) { $measurement.source | Should -BeExactly 'forge-timer' }
    }

    It 'writes a timer as the stage-result contract text of its instant, with observedAt equal to that instant, whatever form the instant arrives in: <Case>' -ForEach $script:ProvidedCase {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-empty.json')
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorTimingObject -Member @{ requestedAt = $Started })
        $timer = Get-CollectorNamedMeasurement -Result $result -Name 'restore.requested'
        $timer.value | Should -BeExactly $timer.observedAt
        $timer.value | Should -Match '^2026-11-03T15:30:05(\.[0-9]{7})?Z$'
    }

    It 'never reads the clock to make a timer: the clock is read for the times of the run and no timer carries it' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-empty.json')
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorTimingObject -Member @{ requestedAt = $null; dataReadyAt = $null })
        @($result.measurements) | Should -HaveCount 0
    }

    It 'Get-ForgeTimerMeasurements copies the two instants of Timings and nothing else, and reads no clock' {
        $restore = [pscustomobject]@{ Timings = [pscustomobject]@{ requestedAt = '2026-11-03T15:30:00Z'; jobStartedAt = '2026-11-03T15:30:05Z'; dataReadyAt = [datetime]::new(2026, 11, 3, 16, 10, 0, [System.DateTimeKind]::Utc) } }
        $timer = @(Get-ForgeTimerMeasurements -Restore $restore)
        $timer | Should -HaveCount 2
        @($timer | ForEach-Object { $_.name }) | Should -Be @('restore.requested', 'restore.data.ready')
        foreach ($item in $timer) { $item.source | Should -BeExactly 'forge-timer'; $item.unit | Should -BeExactly 'utc' }
        $timer[1].value | Should -BeExactly '2026-11-03T16:10:00.0000000Z'
        Should -Invoke Get-CollectorNow -ModuleName RecoveryCollectors -Times 0 -Exactly
        @(Get-ForgeTimerMeasurements -Restore $null) | Should -HaveCount 0
        @(Get-ForgeTimerMeasurements -Restore ([pscustomobject]@{})) | Should -HaveCount 0
    }
}

Describe 'Invoke-RtoCollector: the options, the prerequisite row and what the module writes' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'returns one prerequisite row for -Preflight, makes no call and writes nothing, and the row passes for the default options' {
        $context = Get-CollectorRunContext -ArtifactsDir $script:Directory
        $rows = @(Invoke-RtoCollector -Context $context -Options @{} -Preflight)
        $rows | Should -HaveCount 1
        $rows[0].id | Should -BeExactly 'customer-config'
        $rows[0].ok | Should -BeTrue
        $script:Fake.Calls | Should -HaveCount 0
        Test-Path -LiteralPath $script:Directory | Should -BeFalse
    }

    It 'fails the prerequisite row and the run for an option that cannot be used: <Case>' -ForEach @(
        @{ Case = 'a lookback of 0'; Option = @{ lookbackMinutes = 0 } }
        @{ Case = 'a lookback of 1441'; Option = @{ lookbackMinutes = 1441 } }
        @{ Case = 'a lookback that is a fraction'; Option = @{ lookbackMinutes = 1.5 } }
        @{ Case = 'a lookback that is a text'; Option = @{ lookbackMinutes = '480' } }
        @{ Case = 'a timeout of 0'; Option = @{ timeoutMinutes = 0 } }
        @{ Case = 'a timeout of 241'; Option = @{ timeoutMinutes = 241 } }
        @{ Case = 'a timeout that is a boolean'; Option = @{ timeoutMinutes = $true } }
        @{ Case = 'a job id that is a number'; Option = @{ jobResourceId = 7 } }
        @{ Case = 'a job id of 513 characters'; Option = @{ jobResourceId = ('/' + ('a' * 512)) } }
    ) {
        $context = Get-CollectorRunContext -ArtifactsDir $script:Directory
        $row = @(Invoke-RtoCollector -Context $context -Options $Option -Preflight)[0]
        $row.ok | Should -BeFalse
        $row.kind | Should -BeExactly 'customer-config'
        $row.PSObject.Properties.Name | Should -Contain 'remediation'
        $result = Invoke-RtoCollector -Context $context -Options $Option
        $script:Fake.Calls | Should -HaveCount 0
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'customer-config'
        @($result.measurements) | Should -HaveCount 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'accepts the options at the ends of their ranges: <Case>' -ForEach @(
        @{ Case = 'a lookback of 1'; Option = @{ lookbackMinutes = 1 } }
        @{ Case = 'a lookback of 1440'; Option = @{ lookbackMinutes = 1440 } }
        @{ Case = 'a timeout of 1'; Option = @{ timeoutMinutes = 1 } }
        @{ Case = 'a timeout of 240'; Option = @{ timeoutMinutes = 240 } }
        @{ Case = 'a job id of 512 characters that is no job id'; Option = @{ jobResourceId = ('/' + ('a' * 511)) } }
        @{ Case = 'an empty job id'; Option = @{ jobResourceId = '' } }
        @{ Case = 'a null job id'; Option = @{ jobResourceId = $null } }
    ) {
        Add-CollectorRsJobs
        $context = Get-CollectorRunContext -ArtifactsDir $script:Directory
        $row = @(Invoke-RtoCollector -Context $context -Options $Option -Preflight)[0]
        $row.ok | Should -BeTrue
    }

    It 'uses the lookback option as the earliest start when the request instant is unknown, 480 minutes by default' -ForEach @(
        @{ Option = @{}; Found = $true }
        @{ Option = @{ lookbackMinutes = 480 }; Found = $true }
        @{ Option = @{ lookbackMinutes = 120 }; Found = $false }
    ) {
        $tree = ConvertFrom-CollectorJsonText -Text (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
        $tree['value'][0]['properties']['startTime'] = '2026-11-03T14:30:00.0000000Z'
        $tree['value'][0]['properties']['endTime'] = '2026-11-03T14:40:00.0000000Z'
        Add-CollectorRsJobs -Json (ConvertTo-CollectorJson -InputObject $tree)
        $result = Invoke-CollectorRtoRun -Timing (Get-CollectorTimingObject -Remove @('requestedAt')) -Option $Option
        if ($Found) { $result.coverage.state | Should -BeExactly 'complete' } else { $result.coverage.reason | Should -BeExactly 'job-not-found' }
    }

    It 'writes only the names of its own list: no replication.rpo, no recovery point name, no app.ready' {
        Add-CollectorRsJobs
        $result = Invoke-CollectorRtoRun
        $own = @('restore.job.started', 'restore.job.completed', 'restore.job.duration', 'restore.requested', 'restore.data.ready')
        foreach ($measurement in @($result.measurements)) { $own | Should -Contain $measurement.name }
    }

    It 'sends only GET: every recorded call has the default method, no body, no headers and no resource' {
        Add-CollectorRsJobs
        [void](Invoke-CollectorRtoRun)
        foreach ($call in $script:Fake.Calls) {
            $call.Method | Should -BeNullOrEmpty
            foreach ($name in $call.Bound) { @('Context', 'Uri', 'UriParameter') | Should -Contain $name }
        }
    }

    It 'passes the one filter that the service accepted and no time window' {
        Add-CollectorRsJobs
        [void](Invoke-CollectorRtoRun)
        $script:Fake.Calls[0].Parameter['$filter'] | Should -BeExactly "operation eq 'Restore'"
        @($script:Fake.Calls[0].Parameter.Keys) | Should -HaveCount 1
        $script:Fake.Calls[0].Uri | Should -Not -Match 'startTime|endTime|2015-04-01'
    }
}
