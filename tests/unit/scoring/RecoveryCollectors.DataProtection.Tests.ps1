#Requires -Version 7.4

# Get-DataProtectionJobTiming and Get-RecoveryPointInfo for a Backup vault. Invoke-ScanAzRest is mocked with the fake of the
# support file. Every shape here is documented (labels.json, the dp-* fixtures): no Backup vault was available to read, so nothing of this vault kind was validated live. The job
# list documents no filter, so none is sent and every selection is made on the client; the vault, the job and the recovery point are invented and concrete.

BeforeDiscovery {
    $script:StatusCase = @(
        @{ Word = 'Completed'; State = 'finished'; Finished = $true }
        @{ Word = 'CompletedWithWarnings'; State = 'finished'; Finished = $true }
        @{ Word = 'InProgress'; State = 'in-progress'; Finished = $false }
        @{ Word = 'Failed'; State = 'failed'; Finished = $false }
        @{ Word = 'Cancelled'; State = 'failed'; Finished = $false }
        @{ Word = 'Cancelling'; State = 'other'; Finished = $false }
        @{ Word = 'completed'; State = 'other'; Finished = $false }
        @{ Word = ('Completed' + [char]0x200B); State = 'other'; Finished = $false }
    )
    $script:TimeFormCase = @(
        @{ Form = 'default'; Title = 'a [datetime] as ConvertFrom-Json gives it' }
        @{ Form = 'text'; Title = 'the text form' }
        @{ Form = 'local'; Title = 'a [datetime] of the kind Local (a local proof: the zone of CI is UTC)' }
        @{ Form = 'unspecified'; Title = 'a [datetime] of the kind Unspecified, which is no instant' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'RecoveryCollectorsTestSupport.ps1')
    $script:Import = Import-CollectorModule
    $script:Context = [pscustomobject]@{ DeadlineUtc = [datetime]::UtcNow.AddMinutes(5) }
    $script:Vault = Expand-CollectorText -Text $script:CollectorDpVaultTemplate
    $script:Point = Expand-CollectorText -Text $script:CollectorDpPointTemplate
    $script:Instance = $script:Point.Substring(0, $script:Point.IndexOf('/recoveryPoints/', [System.StringComparison]::Ordinal))
    $script:OtherPoint = $script:Instance + '/recoveryPoints/' + (Expand-CollectorText -Text '<guid-37>')
    $script:RequestedAt = [datetimeoffset]::new(2026, 11, 3, 15, 40, 0, [timespan]::Zero)
    $script:Now = [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero)
    $script:JobPath = "$script:Vault/backupJobs"
    $script:StartTicks = [datetimeoffset]::new(2026, 11, 3, 15, 40, 5, [timespan]::Zero).Ticks + 1000000
    $script:EndTicks = [datetimeoffset]::new(2026, 11, 3, 16, 5, 8, [timespan]::Zero).Ticks + 6000000
    $script:PointTicks = [datetimeoffset]::new(2026, 11, 3, 14, 9, 19, [timespan]::Zero).Ticks + 4822901

    function Get-CollectorDpRequest {
        [CmdletBinding()]
        param([hashtable]$Member = @{})
        $request = @{ VaultId = $script:Vault; JobResourceId = $null; RequestedAt = $script:RequestedAt; RecoveryPointId = $script:Point; LookbackMinutes = 480; Now = $script:Now }
        foreach ($key in $Member.Keys) { $request[$key] = $Member[$key] }
        [pscustomobject]$request
    }

    # The first documented page without its next link, the Restore job of the drill being value[1] (value[0] is a Backup job), edited by a block, as the JSON text of a route.
    function Get-CollectorDpListJson {
        [CmdletBinding()]
        param([scriptblock]$Edit = $null, [switch]$KeepNext)
        $tree = Get-CollectorTree -Name 'dp-jobs-page1.json'
        if (-not $KeepNext) { [void]$tree.Remove('nextLink') }
        if ($null -ne $Edit) { & $Edit $tree }
        ConvertTo-CollectorJson -InputObject $tree
    }

    function Add-CollectorDpList {
        [CmdletBinding()]
        param([string]$Json = '', [string]$Form = 'default')
        if ($Json.Length -eq 0) { $Json = Get-CollectorDpListJson }
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json $Json -Form $Form
    }
}

AfterAll {
    Remove-CollectorModule -State $script:Import
}

Describe 'Get-DataProtectionJobTiming: the restore job of a Backup vault (documented fixtures: no Backup vault was ever read)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
    }

    Context 'the list read and the selection on the client' {

        It 'reads the list once with no filter and no parameter, GET only, at the Data Protection api-version' {
            Add-CollectorDpList
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $script:Fake.Calls | Should -HaveCount 1
            $call = $script:Fake.Calls[0]
            $call.Path | Should -BeExactly $script:JobPath
            $call.Query | Should -BeExactly 'api-version=2026-07-01'
            $call.Parameter | Should -BeNullOrEmpty
            $call.Bound | Should -Be @('Context', 'Uri')
            $call.Method | Should -BeNullOrEmpty
            $observation.Outcome | Should -BeExactly 'found'
            $observation.Discovery | Should -BeExactly 'list'
        }

        It 'reads the times, the status, the duration and the recovery point time of the one candidate' {
            Add-CollectorDpList
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.State | Should -BeExactly 'finished'
            $observation.StartedAt.Ticks | Should -Be $script:StartTicks
            $observation.EndedAt.Ticks | Should -Be $script:EndTicks
            $observation.CompletedAt.Ticks | Should -Be $script:EndTicks
            $observation.DurationSeconds | Should -Be 1503.5
            $observation.DurationFormat | Should -BeExactly 'timespan'
            $observation.DurationConsistent | Should -BeTrue
            $observation.StatusToken | Should -BeExactly 'Completed'
            $observation.PointTime.Ticks | Should -Be $script:PointTicks
            $observation.Pages | Should -Be 1
            $observation.JobsSeen | Should -Be 2
            $observation.Candidates | Should -Be 1
            $observation.Ambiguous | Should -Be 0
            foreach ($name in 'startTime', 'endTime', 'duration', 'status', 'extendedInfo.sourceRecoverPoint.recoveryPointTime') { @($observation.FieldsRead) | Should -Contain $name }
        }

        It 'reads the times of the answer as <Title>' -ForEach $script:TimeFormCase {
            Add-CollectorDpList -Form $Form
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            if ($Form -ceq 'unspecified') {
                $observation.Outcome | Should -BeExactly 'not-found'
                $observation.StartedAt | Should -BeNullOrEmpty
            }
            else {
                $observation.Outcome | Should -BeExactly 'found'
                $observation.StartedAt.Ticks | Should -Be $script:StartTicks
                $observation.EndedAt.Ticks | Should -Be $script:EndTicks
                $observation.PointTime.Ticks | Should -Be $script:PointTicks
            }
        }

        It 'selects again on the client: the Backup job of the same instance is no candidate, though the service listed it' {
            Add-CollectorDpList
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.JobsSeen | Should -Be 2
            $observation.Candidates | Should -Be 1
            $observation.DurationSeconds | Should -Be 1503.5
        }

        It 'compares operationCategory exactly: <Word> is no restore' -ForEach @(
            @{ Word = 'restore' }
            @{ Word = 'RESTORE' }
            @{ Word = ('Restore' + [char]0x200B) }
            @{ Word = ('Rest' + [char]0xAD + 'ore') }
            @{ Word = 'Backup' }
        ) {
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['operationCategory'] = $Word }
            Add-CollectorDpList -Json $json
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.Outcome | Should -BeExactly 'not-found'
            $observation.Candidates | Should -Be 0
        }

        It 'reads operationCategory and not operation: a job whose operation says Restore and whose category says Backup is no candidate' {
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['operationCategory'] = 'Backup' }
            Add-CollectorDpList -Json $json
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)).Outcome | Should -BeExactly 'not-found'
        }

        It 'finds the job when only operationCategory says Restore and the operation member is absent' {
            $json = Get-CollectorDpListJson -Edit { param($tree) [void]$tree['value'][1]['properties'].Remove('operation') }
            Add-CollectorDpList -Json $json
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)).Outcome | Should -BeExactly 'found'
        }
    }

    Context 'the match with the restored recovery point' {

        It 'matches the recovery point that the job names, ignoring letter case' {
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['extendedInfo']['sourceRecoverPoint']['recoveryPointID'] = $script:Point.ToUpperInvariant() }
            Add-CollectorDpList -Json $json
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)).Outcome | Should -BeExactly 'found'
        }

        It 'does not take a job that names another recovery point, though its backup instance is the right one' {
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['extendedInfo']['sourceRecoverPoint']['recoveryPointID'] = $script:OtherPoint }
            Add-CollectorDpList -Json $json
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.Outcome | Should -BeExactly 'not-found'
            $observation.Candidates | Should -Be 0
        }

        It 'takes the backup instance when the job names no recovery point: <Case>' -ForEach @(
            @{ Case = 'no extendedInfo'; Change = { param($properties) [void]$properties.Remove('extendedInfo') } }
            @{ Case = 'no sourceRecoverPoint'; Change = { param($properties) [void]$properties['extendedInfo'].Remove('sourceRecoverPoint') } }
            @{ Case = 'no recoveryPointID'; Change = { param($properties) [void]$properties['extendedInfo']['sourceRecoverPoint'].Remove('recoveryPointID') } }
            @{ Case = 'an empty recoveryPointID'; Change = { param($properties) $properties['extendedInfo']['sourceRecoverPoint']['recoveryPointID'] = '' } }
            @{ Case = 'a recoveryPointID that is a number'; Change = { param($properties) $properties['extendedInfo']['sourceRecoverPoint']['recoveryPointID'] = 7 } }
        ) {
            $json = Get-CollectorDpListJson -Edit { param($tree) & $Change $tree['value'][1]['properties'] }
            Add-CollectorDpList -Json $json
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.Candidates | Should -Be 1
        }

        It 'compares the backup instance ignoring letter case' {
            $json = Get-CollectorDpListJson -Edit {
                param($tree)
                [void]$tree['value'][1]['properties'].Remove('extendedInfo')
                $tree['value'][1]['properties']['backupInstanceId'] = $script:Instance.ToUpperInvariant()
            }
            Add-CollectorDpList -Json $json
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)).Outcome | Should -BeExactly 'found'
        }

        It 'does not take a job of another backup instance when the job names no recovery point' {
            $json = Get-CollectorDpListJson -Edit {
                param($tree)
                [void]$tree['value'][1]['properties'].Remove('extendedInfo')
                $tree['value'][1]['properties']['backupInstanceId'] = $script:Vault + '/backupInstances/' + (Expand-CollectorText -Text '<name-15>')
            }
            Add-CollectorDpList -Json $json
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)).Outcome | Should -BeExactly 'not-found'
        }

        It 'does not take a job that names neither a recovery point nor a backup instance' {
            $json = Get-CollectorDpListJson -Edit {
                param($tree)
                [void]$tree['value'][1]['properties'].Remove('extendedInfo')
                [void]$tree['value'][1]['properties'].Remove('backupInstanceId')
            }
            Add-CollectorDpList -Json $json
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)).Outcome | Should -BeExactly 'not-found'
        }

        It 'finds no candidate, with no call, when the recovery point id is no Backup vault point: <Case>' -ForEach @(
            @{ Case = 'absent'; Id = $null }
            @{ Case = 'a Recovery Services point'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-contoso/backupFabrics/Azure/protectionContainers/c/protectedItems/i/recoveryPoints/1' }
            @{ Case = 'the id of the backup instance'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv-contoso/backupInstances/bi-contoso' }
            @{ Case = 'an id with a parenthesis'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv-contoso/backupInstances/bi-contoso/recoveryPoints/r(1)' }
        ) {
            Add-CollectorDpList
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ RecoveryPointId = $Id })
            $observation.Outcome | Should -BeExactly 'not-found'
            $observation.Candidates | Should -Be 0
            $script:Fake.Calls | Should -HaveCount 0
        }
    }

    Context 'the window, the choice among several candidates and the page bound' {

        It 'keeps a job that starts at the skew before the request instant and drops one that starts a second earlier' {
            $edge = $script:RequestedAt.AddSeconds(-300)
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['startTime'] = Format-CollectorInstant -Value $edge }
            Add-CollectorDpList -Json $json
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)).Outcome | Should -BeExactly 'found'
            $script:Fake = New-CollectorFake
            $early = $script:RequestedAt.AddSeconds(-301)
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['startTime'] = Format-CollectorInstant -Value $early }
            Add-CollectorDpList -Json $json
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)).Outcome | Should -BeExactly 'not-found'
        }

        It 'uses now minus the lookback as the earliest start when the request instant is unknown' {
            $inside = $script:Now.AddMinutes(-480)
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['startTime'] = Format-CollectorInstant -Value $inside }
            Add-CollectorDpList -Json $json
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ RequestedAt = $null })).Outcome | Should -BeExactly 'found'
            $script:Fake = New-CollectorFake
            $outside = $script:Now.AddMinutes(-481)
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['startTime'] = Format-CollectorInstant -Value $outside }
            Add-CollectorDpList -Json $json
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ RequestedAt = $null })).Outcome | Should -BeExactly 'not-found'
            $script:Fake = New-CollectorFake
            Add-CollectorDpList -Json $json
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ RequestedAt = $null; LookbackMinutes = 481 })).Outcome | Should -BeExactly 'found'
        }

        It 'cannot place a job in the window with no request instant and no clock: input-format, with no call' {
            Add-CollectorDpList
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ RequestedAt = $null; Now = $null })
            $observation.Outcome | Should -BeExactly 'input-format'
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'takes the earliest start at or after the request instant, not the earliest of all, when another candidate lies inside the skew before it' {
            $json = Get-CollectorDpListJson -Edit {
                param($tree)
                $second = Copy-CollectorTree -Tree $tree['value'][1]
                $second['properties']['startTime'] = '2026-11-03T15:37:00.0000000Z'
                $second['properties']['endTime'] = '2026-11-03T15:38:00.0000000Z'
                $tree['value'] = @($tree['value'][1], $second)
            }
            Add-CollectorDpList -Json $json
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.Candidates | Should -Be 2
            $observation.Ambiguous | Should -Be 0
            $observation.StartedAt.Minute | Should -Be 40
        }

        It 'says that two candidates for the same recovery point are ambiguous when they start <Gap> seconds apart' -ForEach @(
            @{ Gap = 59; Ambiguous = $true }
            @{ Gap = 60; Ambiguous = $true }
            @{ Gap = 61; Ambiguous = $false }
            @{ Gap = 0; Ambiguous = $true }
        ) {
            $json = Get-CollectorDpListJson -Edit {
                param($tree)
                $second = Copy-CollectorTree -Tree $tree['value'][1]
                $first = [datetimeoffset]::new(2026, 11, 3, 15, 40, 5, [timespan]::Zero).AddTicks(1000000)
                $second['properties']['startTime'] = Format-CollectorInstant -Value $first.AddSeconds($Gap)
                $tree['value'] = @($tree['value'][1], $second)
            }
            Add-CollectorDpList -Json $json
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.Candidates | Should -Be 2
            if ($Ambiguous) {
                $observation.Outcome | Should -BeExactly 'ambiguous'
                $observation.Ambiguous | Should -Be 2
                $observation.StartedAt | Should -BeNullOrEmpty
                $observation.DurationSeconds | Should -BeNullOrEmpty
            }
            else {
                $observation.Outcome | Should -BeExactly 'found'
                $observation.Ambiguous | Should -Be 0
            }
        }

        It 'does not call two jobs ambiguous when one of them restored another recovery point' {
            $json = Get-CollectorDpListJson -Edit {
                param($tree)
                $second = Copy-CollectorTree -Tree $tree['value'][1]
                $second['properties']['extendedInfo']['sourceRecoverPoint']['recoveryPointID'] = $script:OtherPoint
                $second['properties']['startTime'] = '2026-11-03T15:40:10.0000000Z'
                $tree['value'] = @($tree['value'][1], $second)
            }
            Add-CollectorDpList -Json $json
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.Candidates | Should -Be 1
        }

        It 'treats 60.0000001 seconds as not ambiguous and 60.0000000 as ambiguous (a tick decides)' {
            $first = [datetimeoffset]::new(2026, 11, 3, 15, 40, 5, [timespan]::Zero).AddTicks(1000000)
            foreach ($case in @(@{ Extra = 0; Expect = 'ambiguous' }, @{ Extra = 1; Expect = 'found' })) {
                $script:Fake = New-CollectorFake
                $json = Get-CollectorDpListJson -Edit {
                    param($tree)
                    $second = Copy-CollectorTree -Tree $tree['value'][1]
                    $second['properties']['startTime'] = Format-CollectorInstant -Value $first.AddSeconds(60).AddTicks($case.Extra)
                    $tree['value'] = @($tree['value'][1], $second)
                }
                Add-CollectorDpList -Json $json
                (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)).Outcome | Should -BeExactly $case.Expect
            }
        }

        It 'follows the next link of the documented first page, reads three jobs in all and finds the job of the first page' {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Parameter @{ '$skipToken' = '^p2$' } -Json (Get-CollectorFixtureText -Name 'dp-jobs-page2.json') -Times 1
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Parameter 'none' -Json (Get-CollectorFixtureText -Name 'dp-jobs-page1.json') -Times 1
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $script:Fake.Calls | Should -HaveCount 2
            $script:Fake.Calls[1].Uri | Should -BeExactly ($script:JobPath + '?api-version=2026-07-01')
            $script:Fake.Calls[1].Parameter['$skipToken'] | Should -BeExactly 'p2'
            $script:Fake.Calls[1].Bound | Should -Be @('Context', 'Uri', 'UriParameter')
            $observation.Pages | Should -Be 2
            $observation.JobsSeen | Should -Be 3
            $observation.Candidates | Should -Be 1
            $observation.Outcome | Should -BeExactly 'found'
        }

        It 'finds the job on the second page when the first page holds none, and a Restore job of another backup instance beside it is no candidate' {
            $page1 = Get-CollectorTree -Name 'dp-jobs-page1.json'
            $page2 = Get-CollectorTree -Name 'dp-jobs-page2.json'
            $second = Copy-CollectorTree -Tree $page1['value'][1]
            $page1['value'] = @($page1['value'][0])
            $page2['value'] = @($page2['value'][0], $second)
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Parameter @{ '$skipToken' = '^p2$' } -Json (ConvertTo-CollectorJson -InputObject $page2) -Times 1
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Parameter 'none' -Json (ConvertTo-CollectorJson -InputObject $page1) -Times 1
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.Candidates | Should -Be 1
            $observation.JobsSeen | Should -Be 3
            $observation.StartedAt.Ticks | Should -Be $script:StartTicks
        }

        It 'follows a next link up to the page bound of 5 and records a gap when a sixth page exists: <Pages> pages' -ForEach @(
            @{ Pages = 1; Calls = 1; Gap = $false }
            @{ Pages = 4; Calls = 4; Gap = $false }
            @{ Pages = 5; Calls = 5; Gap = $false }
            @{ Pages = 6; Calls = 5; Gap = $true }
        ) {
            for ($page = 1; $page -le $Pages; $page++) {
                $tree = @{ value = @() }
                if ($page -lt $Pages) { $tree['nextLink'] = ('https://arm.example.invalid' + $script:JobPath + '?api-version=2026-07-01&$skipToken=p' + ($page + 1)) }
                if ($page -eq 1) { $tree['value'] = @((Get-CollectorTree -Name 'dp-jobs-page1.json')['value'][1]) }
                $wanted = if ($page -eq 1) { 'none' } else { @{ '$skipToken' = ('^p' + $page + '$') } }
                Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Parameter $wanted -Json (ConvertTo-CollectorJson -InputObject $tree) -Times 1
            }
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $script:Fake.Calls | Should -HaveCount $Calls
            $observation.Pages | Should -Be $Calls
            if ($Gap) { @($observation.Gaps) | Should -Contain 'page-bound' } else { @($observation.Gaps) | Should -HaveCount 0 }
            $observation.Outcome | Should -BeExactly 'found'
        }

        It 'refuses a next link whose <What> differs, as a gap in the evidence, and makes no further call' -ForEach @(
            @{ What = 'path'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv-other/backupJobs?api-version=2026-07-01&$skipToken=p2' }
            @{ What = 'api-version'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv-contoso/backupJobs?api-version=2026-10-01&$skipToken=p2' }
            @{ What = 'parameters (one is repeated)'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv-contoso/backupJobs?api-version=2026-07-01&$skipToken=p2&$skipToken=p3' }
        ) {
            $tree = Get-CollectorTree -Name 'dp-jobs-page1.json'
            $tree['nextLink'] = $Link
            Add-CollectorDpList -Json (ConvertTo-CollectorJson -InputObject $tree)
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $script:Fake.Calls | Should -HaveCount 1
            @($observation.Gaps) | Should -Contain 'page-refused'
            $observation.Outcome | Should -BeExactly 'found'
        }

        It 'never takes the host of a next link: the second page is read at the path of the first, whatever host the link names' {
            $tree = Get-CollectorTree -Name 'dp-jobs-page1.json'
            $tree['nextLink'] = 'https://another.example.invalid' + $script:JobPath + '?api-version=2026-07-01&$skipToken=p2'
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Parameter @{ '$skipToken' = '^p2$' } -Json '{"value":[]}' -Times 1
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (ConvertTo-CollectorJson -InputObject $tree)
            [void](Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest))
            $script:Fake.Calls | Should -HaveCount 2
            $script:Fake.Calls[1].Uri | Should -BeExactly ($script:JobPath + '?api-version=2026-07-01')
            $script:Fake.Calls[1].Uri | Should -Not -Match 'another'
        }

        It 'finds no job in an empty list and says that it saw none' {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-empty.json')
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.Outcome | Should -BeExactly 'not-found'
            $observation.JobsSeen | Should -Be 0
            $observation.Candidates | Should -Be 0
            $observation.Pages | Should -Be 1
        }

        It 'refuses a vault that is not a Backup vault, with no call' {
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ VaultId = (Expand-CollectorText -Text $script:CollectorRsVaultTemplate) })
            $observation.Outcome | Should -BeExactly 'input-format'
            $script:Fake.Calls | Should -HaveCount 0
        }
    }

    Context 'the status of the job and the times that are left out' {

        It 'reads the status word <Word> as <State>: a finished job has a completion time and the others have none, even when an endTime is there' -ForEach $script:StatusCase {
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['status'] = $Word }
            Add-CollectorDpList -Json $json
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.State | Should -BeExactly $State
            $observation.StartedAt | Should -Not -BeNullOrEmpty
            if ($Finished) { $observation.CompletedAt | Should -Not -BeNullOrEmpty } else { $observation.CompletedAt | Should -BeNullOrEmpty }
            if ($Finished) { $observation.DurationSeconds | Should -Be 1503.5 } else { $observation.DurationSeconds | Should -BeNullOrEmpty }
        }

        It 'yields the start and no completion for a job with a startTime and no endTime (a Backup vault job still yields restore.job.started)' {
            $json = Get-CollectorDpListJson -Edit { param($tree) [void]$tree['value'][1]['properties'].Remove('endTime') }
            Add-CollectorDpList -Json $json
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.StartedAt.Ticks | Should -Be $script:StartTicks
            $observation.EndedAt | Should -BeNullOrEmpty
            $observation.CompletedAt | Should -BeNullOrEmpty
            $observation.DurationSeconds | Should -BeNullOrEmpty
            @($observation.FieldsRead) | Should -Not -Contain 'endTime'
        }

        It 'leaves a time out when it cannot be read: <Case>, and never replaces it with now' -ForEach @(
            @{ Case = 'an endTime that is a word'; Value = 'soon' }
            @{ Case = 'an endTime with eight digits'; Value = '2026-11-03T16:05:08.12345678Z' }
            @{ Case = 'an endTime that is null'; Value = $null }
            @{ Case = 'an endTime that is a number'; Value = 7 }
        ) {
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['endTime'] = $Value }
            Add-CollectorDpList -Json $json
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.StartedAt | Should -Not -BeNullOrEmpty
            $observation.EndedAt | Should -BeNullOrEmpty
            $observation.CompletedAt | Should -BeNullOrEmpty
        }

        It 'reads an endTime that carries an offset as the instant that it names: ConvertFrom-Json turns such a text into a [datetime] of the kind Local' {
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['endTime'] = '2026-11-03T17:05:08.6000000+01:00' }
            Add-CollectorDpList -Json $json
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.EndedAt.Ticks | Should -Be $script:EndTicks
            $observation.DurationSeconds | Should -Be 1503.5
        }

        It 'leaves the recovery point time out when the job holds none that can be read: <Case>' -ForEach @(
            @{ Case = 'a word'; Value = 'earlier' }
            @{ Case = 'eight digits'; Value = '2026-11-03T14:09:19.12345678Z' }
            @{ Case = 'a number'; Value = 7 }
            @{ Case = 'null'; Value = $null }
        ) {
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['extendedInfo']['sourceRecoverPoint']['recoveryPointTime'] = $Value }
            Add-CollectorDpList -Json $json
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.PointTime | Should -BeNullOrEmpty
            @($observation.FieldsRead) | Should -Not -Contain 'extendedInfo.sourceRecoverPoint.recoveryPointTime'
        }

        It 'gives no recovery point time when the job has no extendedInfo' {
            $json = Get-CollectorDpListJson -Edit { param($tree) [void]$tree['value'][1]['properties'].Remove('extendedInfo') }
            Add-CollectorDpList -Json $json
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)).PointTime | Should -BeNullOrEmpty
        }

        It 'computes restore.job.duration as end minus start, and the job duration only feeds the consistency check: <Why>' -ForEach @(
            @{ Why = 'the clock form that agrees'; Duration = '00:25:03.5'; Consistent = $true }
            @{ Why = 'the ISO 8601 form that agrees'; Duration = 'PT25M3.5S'; Consistent = $true }
            @{ Why = 'a duration 1.0 seconds off'; Duration = 'PT25M4.5S'; Consistent = $true }
            @{ Why = 'a duration 1.5 seconds off'; Duration = 'PT25M5S'; Consistent = $false }
            @{ Why = 'a duration far off'; Duration = 'PT3H'; Consistent = $false }
            @{ Why = 'a day, hours and a clock'; Duration = '0.00:25:03.5'; Consistent = $true }
            @{ Why = 'a duration that cannot be read'; Duration = 'twenty-five minutes'; Consistent = $null }
            @{ Why = 'no duration'; Duration = $null; Consistent = $null }
        ) {
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['duration'] = $Duration }
            Add-CollectorDpList -Json $json
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.DurationSeconds | Should -Be 1503.5 -Because 'the value is end minus start, whatever the job says'
            $observation.DurationConsistent | Should -Be $Consistent
        }

        It 'records the duration format: ISO 8601, the clock form, none and unreadable' -ForEach @(
            @{ Duration = 'PT25M3.5S'; Format = 'iso8601' }
            @{ Duration = '00:25:03.5'; Format = 'timespan' }
            @{ Duration = $null; Format = 'none' }
            @{ Duration = 'P1M'; Format = 'unreadable' }
            @{ Duration = '-00:25:03.5'; Format = 'unreadable' }
        ) {
            $json = Get-CollectorDpListJson -Edit { param($tree) $tree['value'][1]['properties']['duration'] = $Duration }
            Add-CollectorDpList -Json $json
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)).DurationFormat | Should -BeExactly $Format
        }
    }

    Context 'an explicit job id is read as itself, with one GET and no list' {

        BeforeAll {
            $script:JobId = $script:Vault + '/backupJobs/' + (Expand-CollectorText -Text '<guid-31>')
        }

        It 'reads the job alone: one GET of the id at the Data Protection api-version, no list, no parameter' {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs/[^/]+$' -Json (Get-CollectorFixtureText -Name 'dp-job-restore.json')
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ JobResourceId = $script:JobId })
            $script:Fake.Calls | Should -HaveCount 1
            $script:Fake.Calls[0].Uri | Should -BeExactly ($script:JobId + '?api-version=2026-07-01')
            $script:Fake.Calls[0].Parameter | Should -BeNullOrEmpty
            $observation.Outcome | Should -BeExactly 'found'
            $observation.Discovery | Should -BeExactly 'explicit'
            $observation.State | Should -BeExactly 'finished'
            $observation.DurationSeconds | Should -Be 1503.5
            $observation.PointTime.Ticks | Should -Be $script:PointTicks
            $observation.JobsSeen | Should -Be 1
        }

        It 'reads it as itself even when it is a Backup job of another instance that starts long before the drill (no selection is made)' {
            $tree = Get-CollectorTree -Name 'dp-job-restore.json'
            $tree['properties']['operationCategory'] = 'Backup'
            $tree['properties']['startTime'] = '2026-01-01T00:00:00.0000000Z'
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs/[^/]+$' -Json (ConvertTo-CollectorJson -InputObject $tree)
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ JobResourceId = $script:JobId; RecoveryPointId = $null })
            $observation.Outcome | Should -BeExactly 'found'
            $observation.StartedAt.Month | Should -Be 1
        }

        It 'refuses an id that is not a Backup vault job: <Case>, with no call' -ForEach @(
            @{ Case = 'a Recovery Services job'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v/backupJobs/j1' }
            @{ Case = 'a vault id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv' }
            @{ Case = 'a job id with a longer tail'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupJobs/j1/x' }
            @{ Case = 'a job id with an empty name'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupJobs/' }
            @{ Case = 'another collection'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupInstances/j1' }
            @{ Case = 'text that is no id'; Id = 'job-1' }
            @{ Case = 'an id with a parenthesis'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupJobs/j(1)' }
            @{ Case = 'an id with a percent sign'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupJobs/j%201' }
            @{ Case = 'an id with a space'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupJobs/j 1' }
            @{ Case = 'an id with a segment of dots'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupJobs/..' }
        ) {
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ JobResourceId = $Id })
            $observation.Outcome | Should -BeExactly 'input-format'
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'reports not-found when the job read gives nothing' {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs/[^/]+$' -Json 'null'
            (Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ JobResourceId = $script:JobId })).Outcome | Should -BeExactly 'not-found'
        }

        It 'reports not-found, with the tokens of the failure, when the service says 404' {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs/[^/]+$' -Status 404 -Code 'ResourceNotFound'
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ JobResourceId = $script:JobId })
            $observation.Outcome | Should -BeExactly 'not-found'
            $observation.Failure.StatusCode | Should -BeExactly '404'
            $observation.Failure.ServiceCode | Should -BeExactly 'ResourceNotFound'
        }
    }

    Context 'a failure of the read' {

        It 'lets a 403 through: the caller maps it to unavailable(role)' {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Status 403 -Code 'AuthorizationFailed'
            $record = $null
            try { [void](Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)) } catch { $record = $_ }
            $record.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            $record.Exception.StatusCode | Should -Be 403
        }

        It 'lets the deadline through' {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Deadline
            $record = $null
            try { [void](Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)) } catch { $record = $_ }
            $record.FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        }

        It 'records a failure that is not a 403 with its status and service code as tokens, and reads nothing more: <Status> <Code>' -ForEach @(
            @{ Status = 429; Code = 'TooManyRequests' }
            @{ Status = 500; Code = 'InternalServerError' }
            @{ Status = 404; Code = '' }
        ) {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Status $Status -Code $Code
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $script:Fake.Calls | Should -HaveCount 1 -Because 'the collectors never retry'
            $observation.Failure.StatusCode | Should -BeExactly ([string]$Status)
            $observation.Failure.ServiceCode | Should -BeExactly $(if ($Code.Length -gt 0) { $Code } else { 'none' })
            $observation.Reads | Should -Be 0
            $observation.Outcome | Should -BeExactly 'not-found'
        }

        It 'keeps what an earlier page gave when a later page fails, and counts the read' {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Parameter @{ '$skipToken' = '^p2$' } -Status 500 -Code 'InternalServerError'
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'dp-jobs-page1.json')
            $observation = Get-DataProtectionJobTiming -Context $script:Context -Request (Get-CollectorDpRequest)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.Reads | Should -Be 1
            $observation.Failure.StatusCode | Should -BeExactly '500'
            @($observation.Gaps) | Should -Contain 'page-failed'
        }
    }
}

Describe 'Get-RecoveryPointInfo for a Backup vault (documented fixtures: a Data Protection recovery point documents no consistency level)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
    }

    It 'lists the recovery points of the backup instance with one GET, finds the point by its id and gives its time, its tiers and no consistency' {
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Json (Get-CollectorFixtureText -Name 'dp-recovery-points.json')
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ Kind = 'backup-vault' })
        $script:Fake.Calls | Should -HaveCount 1
        $script:Fake.Calls[0].Uri | Should -BeExactly ($script:Instance + '/recoveryPoints?api-version=2026-07-01')
        $script:Fake.Calls[0].Parameter | Should -BeNullOrEmpty
        $script:Fake.Calls[0].Bound | Should -Be @('Context', 'Uri')
        $info.Found | Should -BeTrue
        $info.CreatedAt.Ticks | Should -Be $script:PointTicks
        $info.Consistency | Should -BeExactly 'unknown'
        @($info.Tier) | Should -Be @('OperationalStore', 'VaultStore')
        @($info.FieldsRead) | Should -Contain 'recoveryPointTime'
        @($info.FieldsRead) | Should -Contain 'recoveryPointDataStoresDetails'
        $info.Pages | Should -Be 1
    }

    It 'never reads a Data Protection point as application-consistent, whatever its type word says: <Word>' -ForEach @(
        @{ Word = 'AppConsistent' }
        @{ Word = 'FileSystemConsistent' }
        @{ Word = 'CrashConsistent' }
        @{ Word = 'Full' }
        @{ Word = $null }
    ) {
        $tree = Get-CollectorTree -Name 'dp-recovery-points.json'
        $tree['value'][1]['properties']['recoveryPointType'] = $Word
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        (Get-RecoveryPointInfo -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ Kind = 'backup-vault' })).Consistency | Should -BeExactly 'unknown'
    }

    It 'finds the point by its name when the entry has no id, and by its id ignoring letter case' -ForEach @(
        @{ Case = 'no id'; Edit = { param($entry) [void]$entry.Remove('id') } }
        @{ Case = 'an id in upper case'; Edit = { param($entry) $entry['id'] = ([string]$entry['id']).ToUpperInvariant(); [void]$entry.Remove('name') } }
        @{ Case = 'a name in upper case and no id'; Edit = { param($entry) $entry['name'] = ([string]$entry['name']).ToUpperInvariant(); [void]$entry.Remove('id') } }
    ) {
        $tree = Get-CollectorTree -Name 'dp-recovery-points.json'
        & $Edit $tree['value'][1]
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ Kind = 'backup-vault' })
        $info.Found | Should -BeTrue
        $info.CreatedAt.Ticks | Should -Be $script:PointTicks
    }

    It 'does not take another point of the instance, and says that it was not found' {
        $tree = Get-CollectorTree -Name 'dp-recovery-points.json'
        $tree['value'] = @($tree['value'][0])
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ Kind = 'backup-vault' })
        $info.Found | Should -BeFalse
        $info.CreatedAt | Should -BeNullOrEmpty
        $info.Pages | Should -Be 1
    }

    It 'leaves the creation time out when the point has no readable time, and never guesses: <Value>' -ForEach @(
        @{ Value = 'earlier' }
        @{ Value = '2026-11-03T14:09:19.12345678Z' }
        @{ Value = 7 }
        @{ Value = $null }
    ) {
        $tree = Get-CollectorTree -Name 'dp-recovery-points.json'
        $tree['value'][1]['properties']['recoveryPointTime'] = $Value
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ Kind = 'backup-vault' })
        $info.Found | Should -BeTrue
        $info.CreatedAt | Should -BeNullOrEmpty
    }

    It 'follows the next link to find the point on the second page' {
        $first = Get-CollectorTree -Name 'dp-recovery-points.json'
        $second = Copy-CollectorTree -Tree $first
        $first['value'] = @($first['value'][0])
        $first['nextLink'] = 'https://arm.example.invalid' + $script:Instance + '/recoveryPoints?api-version=2026-07-01&$skipToken=p2'
        $second['value'] = @($second['value'][1])
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Parameter @{ '$skipToken' = '^p2$' } -Json (ConvertTo-CollectorJson -InputObject $second) -Times 1
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Parameter 'none' -Json (ConvertTo-CollectorJson -InputObject $first) -Times 1
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ Kind = 'backup-vault' })
        $script:Fake.Calls | Should -HaveCount 2
        $script:Fake.Calls[1].Uri | Should -BeExactly ($script:Instance + '/recoveryPoints?api-version=2026-07-01')
        $info.Found | Should -BeTrue
        $info.Pages | Should -Be 2
    }

    It 'stops at the page bound of 5 and says that it did, when the point is on a sixth page: <Pages> pages' -ForEach @(
        @{ Pages = 5; Found = $true; Gap = $false }
        @{ Pages = 6; Found = $false; Gap = $true }
    ) {
        for ($page = 1; $page -le $Pages; $page++) {
            $tree = @{ value = @() }
            if ($page -lt $Pages) { $tree['nextLink'] = ('https://arm.example.invalid' + $script:Instance + '/recoveryPoints?api-version=2026-07-01&$skipToken=p' + ($page + 1)) }
            if ($page -eq $Pages) { $tree['value'] = @((Get-CollectorTree -Name 'dp-recovery-points.json')['value'][1]) }
            $wanted = if ($page -eq 1) { 'none' } else { @{ '$skipToken' = ('^p' + $page + '$') } }
            Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Parameter $wanted -Json (ConvertTo-CollectorJson -InputObject $tree) -Times 1
        }
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ Kind = 'backup-vault' })
        $script:Fake.Calls | Should -HaveCount 5
        $info.Found | Should -Be $Found
        if ($Gap) { @($info.Gaps) | Should -Contain 'page-bound' } else { @($info.Gaps) | Should -HaveCount 0 }
    }

    It 'refuses a next link whose path differs, as a gap in the evidence' {
        $tree = Get-CollectorTree -Name 'dp-recovery-points.json'
        $tree['value'] = @($tree['value'][0])
        $tree['nextLink'] = 'https://arm.example.invalid' + $script:Vault + '/backupInstances/bi-other/recoveryPoints?api-version=2026-07-01&$skipToken=p2'
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ Kind = 'backup-vault' })
        $script:Fake.Calls | Should -HaveCount 1
        $info.Found | Should -BeFalse
        @($info.Gaps) | Should -Contain 'page-refused'
    }

    It 'reads the points with the time as <Title>' -ForEach $script:TimeFormCase {
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Json (Get-CollectorFixtureText -Name 'dp-recovery-points.json') -Form $Form
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ Kind = 'backup-vault' })
        if ($Form -ceq 'unspecified') { $info.CreatedAt | Should -BeNullOrEmpty }
        else { $info.CreatedAt.Ticks | Should -Be $script:PointTicks }
    }

    It 'reports not found, with no call, when the recovery point id is no Backup vault point: <Case>' -ForEach @(
        @{ Case = 'absent'; Id = $null }
        @{ Case = 'a vault id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv-contoso' }
        @{ Case = 'a Recovery Services point'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv/backupFabrics/Azure/protectionContainers/c/protectedItems/i/recoveryPoints/r1' }
        @{ Case = 'an id with a parenthesis'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupInstances/bi/recoveryPoints/r(1)' }
        @{ Case = 'an id with a segment of dots'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupInstances/../recoveryPoints/r1' }
        @{ Case = 'an id with a longer tail'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupInstances/bi/recoveryPoints/r1/x' }
    ) {
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ Kind = 'backup-vault'; RecoveryPointId = $Id })
        $info.Found | Should -BeFalse
        $script:Fake.Calls | Should -HaveCount 0
    }

    It 'lets a 403 through and records another failure as tokens' {
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Status 403 -Code 'AuthorizationFailed'
        $record = $null
        try { [void](Get-RecoveryPointInfo -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ Kind = 'backup-vault' })) } catch { $record = $_ }
        $record.Exception.StatusCode | Should -Be 403
        $script:Fake = New-CollectorFake
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints$' -Status 500 -Code 'InternalServerError'
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (Get-CollectorDpRequest -Member @{ Kind = 'backup-vault' })
        $info.Found | Should -BeFalse
        $info.Failure.StatusCode | Should -BeExactly '500'
        $info.Reads | Should -Be 0
    }
}
