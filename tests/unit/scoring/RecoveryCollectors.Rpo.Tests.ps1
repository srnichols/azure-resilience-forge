#Requires -Version 7.4

# Invoke-RpoCollector, the run of the module rpo-collector. Invoke-ScanAzRest is mocked with the fake of the support
# file and the one clock of the library is replaced, so that every instant of a result is known. The recovery point of a Recovery Services vault is observed-shape; the Backup vault and Site Recovery shapes are
# documented (labels.json): nothing of the Backup vault or Site Recovery path was validated live. The context of every run is built by New-StageContext, never by hand.

BeforeDiscovery {
    $script:ProvidedCase = @(
        @{ Case = 'the stage-result contract text'; Created = '2026-11-03T14:09:19.4822901Z' }
        @{ Case = 'a [datetime] of the kind Utc'; Created = [datetime]::new(2026, 11, 3, 14, 9, 19, [System.DateTimeKind]::Utc) }
        @{ Case = 'a [datetime] of the kind Local'; Created = [datetime]::new(2026, 11, 3, 14, 9, 19, [System.DateTimeKind]::Utc).ToLocalTime() }
        @{ Case = 'a [datetimeoffset]'; Created = [datetimeoffset]::new(2026, 11, 3, 14, 9, 19, [timespan]::Zero) }
    )
    $script:GapCase = @(
        @{ Case = 'absent'; Value = $null }
        @{ Case = 'an empty text'; Value = '' }
        @{ Case = 'a word'; Value = 'earlier' }
        @{ Case = 'a number'; Value = 7 }
        @{ Case = 'a text with an offset'; Value = '2026-11-03T15:09:19+01:00' }
        @{ Case = 'a text with eight digits'; Value = '2026-11-03T14:09:19.12345678Z' }
        @{ Case = 'a [datetime] of the kind Unspecified'; Value = [datetime]::SpecifyKind([datetime]::new(2026, 11, 3, 14, 9, 19), [System.DateTimeKind]::Unspecified) }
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

    function Get-CollectorDpTiming { [CmdletBinding()] param() Get-CollectorTimingObject -Member @{ requestedAt = '2026-11-03T15:40:00.0000000Z'; dataReadyAt = '2026-11-03T16:30:00.0000000Z' } }

    function Invoke-CollectorRpoRun {
        [CmdletBinding()]
        param(
            [object]$Timing = (Get-CollectorTimingObject),
            [object]$Point = (Get-CollectorPointObject),
            [AllowNull()][object]$Provider = $script:Native,
            [string[]]$SourceVaultId = @($script:RsVault),
            [hashtable]$Option = @{}
        )
        $context = Get-CollectorRunContext -Timing $Timing -Point $Point -Provider $Provider -SourceVaultId $SourceVaultId -ArtifactsDir $script:Directory
        Invoke-RpoCollector -Context $context -Options $Option
    }

    function Get-CollectorEvidence { [CmdletBinding()] param() Get-Content -LiteralPath (Join-Path $script:Directory 'rpo-collector.evidence.json') -Raw | ConvertFrom-Json }
    function Add-CollectorRsPoint { [CmdletBinding()] param([string]$Json = '') if ($Json.Length -eq 0) { $Json = Get-CollectorFixtureText -Name 'rs-recovery-point.json' } Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json $Json }
    function Add-CollectorRsJobs {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        [CmdletBinding()]
        param()
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json')
    }

    function Add-CollectorDpPoints {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        [CmdletBinding()]
        param()
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Json (Get-CollectorFixtureText -Name 'dp-recovery-points.json')
    }

    function Add-CollectorDpJobs {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        [CmdletBinding()]
        param([scriptblock]$Edit = $null)
        $tree = Get-CollectorTree -Name 'dp-jobs-page1.json'
        [void]$tree.Remove('nextLink')
        if ($null -ne $Edit) { & $Edit $tree }
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (ConvertTo-CollectorJson -InputObject $tree)
    }
    function Add-CollectorSrItems {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        [CmdletBinding()]
        param([string]$Json = '')
        if ($Json.Length -eq 0) { $Json = Get-CollectorFixtureText -Name 'asr-replicated-items.json' }
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationProtectedItems$' -Json $Json
    }
}

AfterAll {
    Remove-CollectorModule -State $script:Import
}

Describe 'Invoke-RpoCollector: the provider result is read first, so a provider that already holds the point time costs no call' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'makes no call, adds no measurement and is complete when the provider result carries the recovery point time: <Case>' -ForEach $script:ProvidedCase {
        $result = Invoke-CollectorRpoRun -Point (Get-CollectorPointObject -Member @{ createdAt = $Created })
        Should -Invoke Invoke-ScanAzRest -ModuleName RecoveryCollectors -Times 0 -Exactly
        $result.module.id | Should -BeExactly 'rpo-collector'
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.unit | Should -BeExactly 'field'
        $result.coverage.scope.total | Should -Be 1
        $result.coverage.scope.inspected | Should -Be 1
        @($result.measurements) | Should -HaveCount 0
        $result.PSObject.Properties.Name | Should -Not -Contain 'evidence'
        Test-Path -LiteralPath $script:Directory | Should -BeFalse
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'reads the platform when the provider result lacks the recovery point time: <Case>' -ForEach $script:GapCase {
        Add-CollectorRsPoint
        $result = Invoke-CollectorRpoRun -Point (Get-CollectorPointObject -Member @{ createdAt = $Value })
        $script:Fake.Calls | Should -HaveCount 1
        $result.coverage.state | Should -BeExactly 'complete'
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.created' | Should -Not -BeNullOrEmpty
    }

    It 'reads the replication RPO of a Site Recovery point even when the provider holds the point time, and nothing else' {
        Add-CollectorSrItems
        $point = Get-CollectorPointObject -Member @{ id = $script:AsrPoint; source = 'azure-site-recovery'; createdAt = '2026-11-03T14:09:19.4822901Z' }
        $result = Invoke-CollectorRpoRun -Point $point
        $script:Fake.Calls | Should -HaveCount 1
        $script:Fake.Calls[0].Path | Should -BeExactly ($script:RsVault + '/replicationProtectedItems')
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.total | Should -Be 2
        $result.coverage.scope.inspected | Should -Be 2
        @($result.measurements | ForEach-Object { $_.name }) | Should -Be @('replication.rpo')
    }

    It 'makes no call for a recovery point of another source when the provider holds the point time' {
        $point = Get-CollectorPointObject -Member @{ source = 'Azure-Site-Recovery'; createdAt = '2026-11-03T14:09:19.4822901Z' }
        $result = Invoke-CollectorRpoRun -Point $point
        $script:Fake.Calls | Should -HaveCount 0
        $result.coverage.state | Should -BeExactly 'complete'
    }
}

Describe 'Invoke-RpoCollector: the Recovery Services vault (observed-shape: the shape of the recovery point; the read of it by its id is unverified)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'writes the platform recovery point time and an age that starts at the request instant, which is a Forge timer measurement' {
        Add-CollectorRsPoint
        $result = Invoke-CollectorRpoRun
        $script:Fake.Calls | Should -HaveCount 1
        $script:Fake.Calls[0].Uri | Should -BeExactly ($script:RsPoint + '?api-version=2026-10-01')
        $result.coverage.state | Should -BeExactly 'complete'
        $result.module.sources | Should -Contain 'Microsoft.RecoveryServices@2026-10-01'
        @($result.measurements) | Should -HaveCount 2
        $created = Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.created'
        $created.value | Should -BeExactly '2026-11-03T14:09:19.4822901Z'
        $created.unit | Should -BeExactly 'utc'
        $created.source | Should -BeExactly 'platform'
        $created.observedAt | Should -BeExactly '2026-11-03T18:00:00.0000000Z'
        $age = Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.age'
        $age.value | Should -Be 4840.518
        $age.unit | Should -BeExactly 's'
        $age.source | Should -BeExactly 'forge-timer'
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount 0
    }

    It 'starts the age at the platform job when the request instant is unknown, and labels it platform' {
        Add-CollectorRsPoint
        Add-CollectorRsJobs
        $result = Invoke-CollectorRpoRun -Timing (Get-CollectorTimingObject -Remove @('requestedAt'))
        $script:Fake.Calls | Should -HaveCount 2
        $age = Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.age'
        $age.value | Should -Be 4845.641
        $age.source | Should -BeExactly 'platform'
        (Get-CollectorEvidence).discovery | Should -BeExactly 'list'
    }

    It 'writes the recovery point time and no age when there is no start: no request instant and no job' {
        Add-CollectorRsPoint
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-empty.json')
        $result = Invoke-CollectorRpoRun -Timing (Get-CollectorTimingObject -Remove @('requestedAt'))
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.created' | Should -Not -BeNullOrEmpty
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.age' | Should -BeNullOrEmpty
        $result.coverage.state | Should -BeExactly 'complete'
    }

    It 'does not read the job when the request instant is known: the age starts there' {
        Add-CollectorRsPoint
        Add-CollectorRsJobs
        [void](Invoke-CollectorRpoRun)
        $script:Fake.Calls | Should -HaveCount 1
    }

    It 'writes no age when the start is before the recovery point' {
        Add-CollectorRsPoint
        $result = Invoke-CollectorRpoRun -Timing (Get-CollectorTimingObject -Member @{ requestedAt = '2026-11-03T13:00:00.0000000Z' })
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.created' | Should -Not -BeNullOrEmpty
        Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.age' | Should -BeNullOrEmpty
    }

    It 'writes an age of zero when the start is the recovery point time' {
        Add-CollectorRsPoint
        $result = Invoke-CollectorRpoRun -Timing (Get-CollectorTimingObject -Member @{ requestedAt = '2026-11-03T14:09:19.4822901Z' })
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.age').value | Should -Be 0
    }

    It 'rounds the age to three decimals' {
        Add-CollectorRsPoint
        $result = Invoke-CollectorRpoRun -Timing (Get-CollectorTimingObject -Member @{ requestedAt = '2026-11-03T14:09:19.4832901Z' })
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.age').value | Should -Be 0.001
    }

    It 'records the consistency word and the tier words of the point in the evidence and in no measurement: <Word> is <Expected>' -ForEach @(
        @{ Word = 'CrashConsistent'; Expected = 'crash' }
        @{ Word = 'AppConsistent'; Expected = 'application' }
        @{ Word = 'FileSystemConsistent'; Expected = 'file-system' }
        @{ Word = 'appconsistent'; Expected = 'unknown' }
        @{ Word = 'Mystery'; Expected = 'unknown' }
        @{ Word = $null; Expected = 'unknown' }
    ) {
        $tree = Get-CollectorTree -Name 'rs-recovery-point.json'
        $tree['properties']['recoveryPointType'] = $Word
        Add-CollectorRsPoint -Json (ConvertTo-CollectorJson -InputObject $tree)
        $result = Invoke-CollectorRpoRun
        $evidence = Get-CollectorEvidence
        $evidence.consistency | Should -BeExactly $Expected
        @($evidence.tiers) | Should -Be @('InstantRP', 'HardenedRP')
        foreach ($name in 'recoveryPointTime', 'recoveryPointTierDetails') { @($evidence.fieldsRead) | Should -Contain $name }
        ConvertTo-Json -InputObject $result -Depth 8 | Should -Not -Match 'application|file-system'
    }

    It 'is partial(platform-field-absent) with no created measurement when the point is there and its time cannot be read' {
        $tree = Get-CollectorTree -Name 'rs-recovery-point.json'
        $tree['properties']['recoveryPointTime'] = 'earlier'
        Add-CollectorRsPoint -Json (ConvertTo-CollectorJson -InputObject $tree)
        $result = Invoke-CollectorRpoRun
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'platform-field-absent'
        $result.coverage.scope.inspected | Should -Be 0
        @($result.measurements) | Should -HaveCount 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'says unavailable(job-not-found) when the service answers 404 for the point, and with the failure tokens' {
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Status 404 -Code 'ResourceNotFound'
        $result = Invoke-CollectorRpoRun
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'job-not-found'
        (Get-CollectorEvidence).failure.StatusCode | Should -BeExactly '404'
    }

    It 'says unavailable(role) on a 403 and names the Backup Reader role' {
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Status 403 -Code 'AuthorizationFailed'
        $result = Invoke-CollectorRpoRun
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'role'
        $result.findings[0].title | Should -Match 'Backup Reader'
        (Get-CollectorEvidence).missingRole | Should -BeExactly 'Backup Reader'
        @($result.measurements) | Should -HaveCount 0
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'says unavailable(timeout) when the deadline passes and unavailable(engine-error) for another failure' {
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Deadline
        (Invoke-CollectorRpoRun).coverage.reason | Should -BeExactly 'timeout'
        $script:Fake = New-CollectorFake
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Status 500 -Code 'InternalServerError'
        $result = Invoke-CollectorRpoRun
        $result.coverage.reason | Should -BeExactly 'engine-error'
        (Get-CollectorEvidence).failure.ServiceCode | Should -BeExactly 'InternalServerError'
    }

    It 'says unavailable(input-format), with no call, for an explicit job id of no known shape' {
        $result = Invoke-CollectorRpoRun -Option @{ jobResourceId = 'job-1' }
        $script:Fake.Calls | Should -HaveCount 0
        $result.coverage.reason | Should -BeExactly 'input-format'
    }

    It 'says unavailable(job-not-found), with no call, when no source names a vault' {
        $result = Invoke-CollectorRpoRun -SourceVaultId @() -Point (Get-CollectorPointObject -Remove @('id'))
        $script:Fake.Calls | Should -HaveCount 0
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'job-not-found'
    }

    It 'says not-applicable(no-platform-job), with no call, for an open-source or partner provider, and for a vault of another kind' {
        $oss = Invoke-CollectorRpoRun -Provider ([pscustomobject]@{ id = 'p'; version = '1'; kind = 'oss' })
        $oss.coverage.state | Should -BeExactly 'not-applicable'
        $oss.coverage.reason | Should -BeExactly 'no-platform-job'
        $other = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.Storage/storageAccounts/stcontoso'
        $kind = Invoke-CollectorRpoRun -SourceVaultId @($other) -Point (Get-CollectorPointObject -Member @{ id = $other + '/x/1' })
        $kind.coverage.state | Should -BeExactly 'not-applicable'
        $script:Fake.Calls | Should -HaveCount 0
    }

    It 'fails the prerequisite row and the run for an option that cannot be used' {
        $context = Get-CollectorRunContext -ArtifactsDir $script:Directory
        @(Invoke-RpoCollector -Context $context -Options @{ lookbackMinutes = 0 } -Preflight)[0].ok | Should -BeFalse
        @(Invoke-RpoCollector -Context $context -Options @{} -Preflight)[0].ok | Should -BeTrue
        $result = Invoke-RpoCollector -Context $context -Options @{ lookbackMinutes = 0 }
        $result.coverage.reason | Should -BeExactly 'customer-config'
        $script:Fake.Calls | Should -HaveCount 0
        Test-Path -LiteralPath $script:Directory | Should -BeFalse
    }

    It 'writes the SHA-256 prefix of the recovery point id in the evidence, 12 lower-case characters, and no name' {
        Add-CollectorRsPoint
        [void](Invoke-CollectorRpoRun)
        $hash = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($script:RsPoint))
        $expected = (-join ($hash | ForEach-Object { $_.ToString('x2') })).Substring(0, 12)
        $evidence = Get-CollectorEvidence
        $evidence.recoveryPointIdSha256 | Should -BeExactly $expected
        $evidence.recoveryPointIdSha256.Length | Should -Be 12
        (Get-Content -LiteralPath (Join-Path $script:Directory 'rpo-collector.evidence.json') -Raw) | Should -Not -Match 'contoso|fabrikam|rsv|vm-'
    }
}

Describe 'Invoke-RpoCollector: the Backup vault (documented fixtures: no Backup vault was ever read)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'takes the recovery point time from the matched restore job first and reads no recovery point list' {
        Add-CollectorDpJobs
        $point = Get-CollectorPointObject -Member @{ id = $script:DpPoint }
        $result = Invoke-CollectorRpoRun -Timing (Get-CollectorDpTiming) -Point $point -SourceVaultId @($script:DpVault)
        $script:Fake.Calls | Should -HaveCount 1
        $script:Fake.Calls[0].Path | Should -BeExactly ($script:DpVault + '/backupJobs')
        $result.coverage.state | Should -BeExactly 'complete'
        $result.module.sources | Should -Contain 'Microsoft.DataProtection@2026-07-01'
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.created').value | Should -BeExactly '2026-11-03T14:09:19.4822901Z'
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.age').value | Should -Be 5440.518
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.age').source | Should -BeExactly 'forge-timer'
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'reads the recovery points of the backup instance when the job names no time, and never reads a Data Protection point as application-consistent' {
        Add-CollectorDpJobs -Edit { param($tree) [void]$tree['value'][1]['properties'].Remove('extendedInfo'); $tree['value'][1]['properties']['backupInstanceId'] = $script:DpPoint.Substring(0, $script:DpPoint.IndexOf('/recoveryPoints/')) }
        $list = Get-CollectorTree -Name 'dp-recovery-points.json'
        $list['value'][1]['properties']['recoveryPointType'] = 'AppConsistent'
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Json (ConvertTo-CollectorJson -InputObject $list)
        $point = Get-CollectorPointObject -Member @{ id = $script:DpPoint }
        $result = Invoke-CollectorRpoRun -Timing (Get-CollectorDpTiming) -Point $point -SourceVaultId @($script:DpVault)
        $script:Fake.Calls | Should -HaveCount 2
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.created').value | Should -BeExactly '2026-11-03T14:09:19.4822901Z'
        $evidence = Get-CollectorEvidence
        $evidence.consistency | Should -BeExactly 'unknown'
        @($evidence.tiers) | Should -Be @('OperationalStore', 'VaultStore')
    }

    It 'still reads the recovery points of the backup instance when two restore jobs are ambiguous' {
        Add-CollectorDpJobs -Edit {
            param($tree)
            $second = Copy-CollectorTree -Tree $tree['value'][1]
            $second['properties']['startTime'] = '2026-11-03T15:40:30.0000000Z'
            $tree['value'] = @($tree['value'][1], $second)
        }
        Add-CollectorDpPoints
        $point = Get-CollectorPointObject -Member @{ id = $script:DpPoint }
        $result = Invoke-CollectorRpoRun -Timing (Get-CollectorDpTiming) -Point $point -SourceVaultId @($script:DpVault)
        (Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.created') | Should -Not -BeNullOrEmpty
        $result.coverage.state | Should -BeExactly 'complete'
    }

    It 'starts the age at the job when the request instant is unknown, with the job read once' {
        Add-CollectorDpJobs
        $point = Get-CollectorPointObject -Member @{ id = $script:DpPoint }
        $result = Invoke-CollectorRpoRun -Timing (Get-CollectorTimingObject -Remove @('requestedAt')) -Point $point -SourceVaultId @($script:DpVault)
        $script:Fake.Calls | Should -HaveCount 1
        $age = Get-CollectorNamedMeasurement -Result $result -Name 'restore.recoverypoint.age'
        $age.value | Should -Be 5445.618
        $age.source | Should -BeExactly 'platform'
    }

    It 'says unavailable(job-not-found) when neither the job nor the recovery point list holds the point' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-empty.json')
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-empty.json')
        $point = Get-CollectorPointObject -Member @{ id = $script:DpPoint }
        $result = Invoke-CollectorRpoRun -Timing (Get-CollectorDpTiming) -Point $point -SourceVaultId @($script:DpVault)
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'job-not-found'
    }

    It 'names the role Reader for a 403 on a Backup vault' {
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Status 403 -Code 'AuthorizationFailed'
        $point = Get-CollectorPointObject -Member @{ id = $script:DpPoint }
        $result = Invoke-CollectorRpoRun -Timing (Get-CollectorDpTiming) -Point $point -SourceVaultId @($script:DpVault)
        $result.coverage.reason | Should -BeExactly 'role'
        (Get-CollectorEvidence).missingRole | Should -BeExactly 'Reader'
    }
}

Describe 'Invoke-RpoCollector: the Site Recovery path (documented fixtures: no replicated item was ever read)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-CollectorNow -ModuleName RecoveryCollectors -MockWith { [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero) }
    }

    It 'writes replication.rpo in seconds from the replicated item of the recovery point, source platform' {
        Add-CollectorSrItems
        $point = Get-CollectorPointObject -Member @{ id = $script:AsrPoint; source = 'azure-site-recovery'; createdAt = '2026-11-03T14:09:19.4822901Z' }
        $result = Invoke-CollectorRpoRun -Point $point
        $rpo = Get-CollectorNamedMeasurement -Result $result -Name 'replication.rpo'
        $rpo.value | Should -Be 25
        $rpo.unit | Should -BeExactly 's'
        $rpo.source | Should -BeExactly 'platform'
        $rpo.observedAt | Should -BeExactly '2026-11-03T18:00:00.0000000Z'
        $result.module.sources | Should -Contain 'Microsoft.RecoveryServices@2026-07-01'
        $result.coverage.state | Should -BeExactly 'complete'
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
    }

    It 'is partial(platform-field-absent) with the RPO and no recovery point time when the provider holds none: no read of the time of a replicated item point is documented' {
        Add-CollectorSrItems
        $point = Get-CollectorPointObject -Member @{ id = $script:AsrPoint; source = 'azure-site-recovery' }
        $result = Invoke-CollectorRpoRun -Point $point
        $script:Fake.Calls | Should -HaveCount 1
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly 'platform-field-absent'
        $result.coverage.scope.total | Should -Be 2
        $result.coverage.scope.inspected | Should -Be 1
        @($result.measurements | ForEach-Object { $_.name }) | Should -Be @('replication.rpo')
    }

    It 'says unavailable(job-not-found) when the item is not among the replicated items' {
        Add-CollectorSrItems -Json (Get-CollectorFixtureText -Name 'asr-replicated-items-empty.json')
        $point = Get-CollectorPointObject -Member @{ id = $script:AsrPoint; source = 'azure-site-recovery'; createdAt = '2026-11-03T14:09:19.4822901Z' }
        $result = Invoke-CollectorRpoRun -Point $point
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'job-not-found'
    }

    It 'is partial(platform-field-absent) when the item is there and holds no rpoInSeconds' {
        $tree = Get-CollectorTree -Name 'asr-replicated-items.json'
        [void]$tree['value'][0]['properties']['providerSpecificDetails'].Remove('rpoInSeconds')
        Add-CollectorSrItems -Json (ConvertTo-CollectorJson -InputObject $tree)
        $point = Get-CollectorPointObject -Member @{ id = $script:AsrPoint; source = 'azure-site-recovery'; createdAt = '2026-11-03T14:09:19.4822901Z' }
        $result = Invoke-CollectorRpoRun -Point $point
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.scope.inspected | Should -Be 1
        @($result.measurements) | Should -HaveCount 0
    }

    It 'takes the Site Recovery path for an explicit replication job id even when the recovery point says another source' {
        Add-CollectorSrItems
        $jobId = $script:RsVault + '/replicationJobs/' + (Expand-CollectorText -Text '<guid-41>')
        $point = Get-CollectorPointObject -Member @{ id = $script:AsrPoint; source = 'azure-backup' }
        $result = Invoke-CollectorRpoRun -Point $point -Option @{ jobResourceId = $jobId }
        $script:Fake.Calls | Should -HaveCount 1
        $script:Fake.Calls[0].Path | Should -BeExactly ($script:RsVault + '/replicationProtectedItems')
        @($result.measurements | ForEach-Object { $_.name }) | Should -Be @('replication.rpo')
    }

    It 'names the role Site Recovery Reader for a 403' {
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationProtectedItems$' -Status 403 -Code 'AuthorizationFailed'
        $point = Get-CollectorPointObject -Member @{ id = $script:AsrPoint; source = 'azure-site-recovery'; createdAt = '2026-11-03T14:09:19.4822901Z' }
        $result = Invoke-CollectorRpoRun -Point $point
        $result.coverage.reason | Should -BeExactly 'role'
        $result.findings[0].title | Should -Match 'Site Recovery Reader'
    }

    It 'writes only the names of its own list: no job measurement and no timer' {
        Add-CollectorSrItems
        $point = Get-CollectorPointObject -Member @{ id = $script:AsrPoint; source = 'azure-site-recovery'; createdAt = '2026-11-03T14:09:19.4822901Z' }
        $result = Invoke-CollectorRpoRun -Point $point
        $own = @('restore.recoverypoint.created', 'restore.recoverypoint.age', 'replication.rpo')
        foreach ($measurement in @($result.measurements)) { $own | Should -Contain $measurement.name }
    }
}
