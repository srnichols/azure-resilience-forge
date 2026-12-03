#Requires -Version 7.4

# Get-SiteRecoveryJobTiming for a Recovery Services vault that replicates with Site Recovery. Invoke-ScanAzRest is mocked with the fake of the
# support file. Every shape here is documented (labels.json, the asr-* fixtures): the replicated items list that was read was empty and no replication job was ever read, so nothing
# of this path was validated live. The replication job list documents no filter, so none is sent and every selection is made on the client. The replication RPO comes from the replicated item.

BeforeDiscovery {
    $script:StatusCase = @(
        @{ Word = 'Succeeded'; State = 'finished'; Finished = $true }
        @{ Word = 'Failed'; State = 'failed'; Finished = $false }
        @{ Word = 'InProgress'; State = 'in-progress'; Finished = $false }
        @{ Word = 'Cancelled'; State = 'other'; Finished = $false }
        @{ Word = 'Completed'; State = 'other'; Finished = $false }
        @{ Word = 'succeeded'; State = 'other'; Finished = $false }
        @{ Word = ('Succeeded' + [char]0x200B); State = 'other'; Finished = $false }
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
    $script:Vault = Expand-CollectorText -Text $script:CollectorRsVaultTemplate
    $script:Point = Expand-CollectorText -Text $script:CollectorAsrPointTemplate
    $script:RequestedAt = [datetimeoffset]::new(2026, 11, 3, 15, 49, 0, [timespan]::Zero)
    $script:Now = [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero)
    $script:JobPath = "$script:Vault/replicationJobs"
    $script:ItemPath = "$script:Vault/replicationProtectedItems"
    $script:StartTicks = [datetimeoffset]::new(2026, 11, 3, 15, 50, 0, [timespan]::Zero).Ticks + 1234567
    $script:EndTicks = [datetimeoffset]::new(2026, 11, 3, 15, 55, 30, [timespan]::Zero).Ticks

    function Get-CollectorSrRequest {
        [CmdletBinding()]
        param([hashtable]$Member = @{})
        $request = @{ VaultId = $script:Vault; JobResourceId = $null; RequestedAt = $script:RequestedAt; RecoveryPointId = $script:Point; LookbackMinutes = 480; Now = $script:Now; Want = @('job') }
        foreach ($key in $Member.Keys) { $request[$key] = $Member[$key] }
        [pscustomobject]$request
    }

    # The documented list of replication jobs, the failover of the drill being value[0] and a recovery plan job of no replicated item of ours value[1], edited by a block, as the JSON text of a route.
    function Get-CollectorSrListJson {
        [CmdletBinding()]
        param([scriptblock]$Edit = $null)
        $tree = Get-CollectorTree -Name 'asr-jobs.json'
        if ($null -ne $Edit) { & $Edit $tree }
        ConvertTo-CollectorJson -InputObject $tree
    }

    function Add-CollectorSrList {
        [CmdletBinding()]
        param([string]$Json = '', [string]$Form = 'default')
        if ($Json.Length -eq 0) { $Json = Get-CollectorSrListJson }
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Json $Json -Form $Form
    }

    function Add-CollectorSrItems {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '')]
        [CmdletBinding()]
        param([string]$Json = '', [string]$Form = 'default')
        if ($Json.Length -eq 0) { $Json = Get-CollectorFixtureText -Name 'asr-replicated-items.json' }
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationProtectedItems$' -Json $Json -Form $Form
    }
}

AfterAll {
    Remove-CollectorModule -State $script:Import
}

Describe 'Get-SiteRecoveryJobTiming: the replication job of a Recovery Services vault (documented fixtures: no replication job was ever read)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
    }

    Context 'the list read and the selection on the client' {

        It 'reads the list once with no filter and no parameter, GET only, at the Site Recovery api-version, and reads no replicated item when only the job is wanted' {
            Add-CollectorSrList
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $script:Fake.Calls | Should -HaveCount 1
            $call = $script:Fake.Calls[0]
            $call.Path | Should -BeExactly $script:JobPath
            $call.Query | Should -BeExactly 'api-version=2026-07-01'
            $call.Parameter | Should -BeNullOrEmpty
            $call.Bound | Should -Be @('Context', 'Uri')
            $call.Method | Should -BeNullOrEmpty
            $observation.Outcome | Should -BeExactly 'found'
            $observation.Discovery | Should -BeExactly 'list'
            $observation.RpoOutcome | Should -BeExactly 'skipped'
            $observation.RpoSeconds | Should -BeNullOrEmpty
        }

        It 'reads the times and the state of the one candidate, and reads no duration: the job has none' {
            Add-CollectorSrList
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $observation.State | Should -BeExactly 'finished'
            $observation.StartedAt.Ticks | Should -Be $script:StartTicks
            $observation.EndedAt.Ticks | Should -Be $script:EndTicks
            $observation.CompletedAt.Ticks | Should -Be $script:EndTicks
            $observation.DurationSeconds | Should -Be 329.877
            $observation.DurationFormat | Should -BeExactly 'none'
            $observation.DurationConsistent | Should -BeNullOrEmpty
            $observation.StatusToken | Should -BeExactly 'Succeeded'
            $observation.PointTime | Should -BeNullOrEmpty
            $observation.Pages | Should -Be 1
            $observation.JobsSeen | Should -Be 2
            $observation.Candidates | Should -Be 1
            $observation.Ambiguous | Should -Be 0
            foreach ($name in 'startTime', 'endTime', 'state') { @($observation.FieldsRead) | Should -Contain $name }
            @($observation.FieldsRead) | Should -Not -Contain 'duration'
        }

        It 'does not read a duration member even when the job has one' {
            $json = Get-CollectorSrListJson -Edit { param($tree) $tree['value'][0]['properties']['duration'] = 'PT5M' }
            Add-CollectorSrList -Json $json
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $observation.DurationFormat | Should -BeExactly 'none'
            $observation.DurationConsistent | Should -BeNullOrEmpty
            $observation.DurationSeconds | Should -Be 329.877
        }

        It 'reads the times of the answer as <Title>' -ForEach $script:TimeFormCase {
            Add-CollectorSrList -Form $Form
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            if ($Form -ceq 'unspecified') {
                $observation.Outcome | Should -BeExactly 'not-found'
                $observation.StartedAt | Should -BeNullOrEmpty
            }
            else {
                $observation.Outcome | Should -BeExactly 'found'
                $observation.StartedAt.Ticks | Should -Be $script:StartTicks
                $observation.EndedAt.Ticks | Should -Be $script:EndTicks
            }
        }

        It 'selects again on the client: the recovery plan job of another target is no candidate, though the service listed it' {
            Add-CollectorSrList
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $observation.JobsSeen | Should -Be 2
            $observation.Candidates | Should -Be 1
        }

        It 'compares the target with the replicated item of the recovery point, ignoring letter case, and takes no other: <Target>' -ForEach @(
            @{ Target = 'VM-ASR'; Found = $true }
            @{ Target = 'vm-asr'; Found = $true }
            @{ Target = 'vm-asr-two'; Found = $false }
            @{ Target = 'vm-as'; Found = $false }
            @{ Target = ('vm-asr' + [char]0x200B); Found = $false }
            @{ Target = $null; Found = $false }
        ) {
            $json = Get-CollectorSrListJson -Edit { param($tree) $tree['value'][0]['properties']['targetObjectName'] = $Target }
            Add-CollectorSrList -Json $json
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            if ($Found) { $observation.Outcome | Should -BeExactly 'found' } else { $observation.Outcome | Should -BeExactly 'not-found' }
        }

        It 'finds no candidate, with no call, when the recovery point id names no replicated item: <Case>' -ForEach @(
            @{ Case = 'absent'; Id = $null }
            @{ Case = 'a Backup recovery point'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-contoso/backupFabrics/Azure/protectionContainers/c/protectedItems/i/recoveryPoints/1' }
            @{ Case = 'a Backup vault recovery point'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupInstances/bi/recoveryPoints/r1' }
            @{ Case = 'the id of the vault'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-contoso' }
            @{ Case = 'an item segment with no name after it'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-contoso/replicationProtectedItems' }
        ) {
            Add-CollectorSrList
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ RecoveryPointId = $Id })
            $observation.Outcome | Should -BeExactly 'not-found'
            $observation.Candidates | Should -Be 0
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'keeps a job that starts at the skew before the request instant and drops one that starts a second earlier' {
            $edge = $script:RequestedAt.AddSeconds(-300)
            $json = Get-CollectorSrListJson -Edit { param($tree) $tree['value'][0]['properties']['startTime'] = Format-CollectorInstant -Value $edge }
            Add-CollectorSrList -Json $json
            (Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)).Outcome | Should -BeExactly 'found'
            $script:Fake = New-CollectorFake
            $early = $script:RequestedAt.AddSeconds(-301)
            $json = Get-CollectorSrListJson -Edit { param($tree) $tree['value'][0]['properties']['startTime'] = Format-CollectorInstant -Value $early }
            Add-CollectorSrList -Json $json
            (Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)).Outcome | Should -BeExactly 'not-found'
        }

        It 'uses now minus the lookback as the earliest start when the request instant is unknown' {
            $inside = $script:Now.AddMinutes(-480)
            $json = Get-CollectorSrListJson -Edit { param($tree) $tree['value'][0]['properties']['startTime'] = Format-CollectorInstant -Value $inside }
            Add-CollectorSrList -Json $json
            (Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ RequestedAt = $null })).Outcome | Should -BeExactly 'found'
            $script:Fake = New-CollectorFake
            $outside = $script:Now.AddMinutes(-481)
            $json = Get-CollectorSrListJson -Edit { param($tree) $tree['value'][0]['properties']['startTime'] = Format-CollectorInstant -Value $outside }
            Add-CollectorSrList -Json $json
            (Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ RequestedAt = $null })).Outcome | Should -BeExactly 'not-found'
            $script:Fake = New-CollectorFake
            Add-CollectorSrList -Json $json
            (Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ RequestedAt = $null; LookbackMinutes = 481 })).Outcome | Should -BeExactly 'found'
        }

        It 'takes the earliest start at or after the request instant, not the earliest of all, when another job of the item lies inside the skew before it' {
            $json = Get-CollectorSrListJson -Edit {
                param($tree)
                $second = Copy-CollectorTree -Tree $tree['value'][0]
                $second['properties']['startTime'] = '2026-11-03T15:46:00.0000000Z'
                $second['properties']['endTime'] = '2026-11-03T15:47:00Z'
                $tree['value'] = @($tree['value'][0], $second)
            }
            Add-CollectorSrList -Json $json
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $observation.Candidates | Should -Be 2
            $observation.Ambiguous | Should -Be 0
            $observation.StartedAt.Minute | Should -Be 50
        }

        It 'says that two candidates for the same replicated item are ambiguous when they start <Gap> seconds apart' -ForEach @(
            @{ Gap = 59; Ambiguous = $true }
            @{ Gap = 60; Ambiguous = $true }
            @{ Gap = 61; Ambiguous = $false }
            @{ Gap = 0; Ambiguous = $true }
        ) {
            $json = Get-CollectorSrListJson -Edit {
                param($tree)
                $second = Copy-CollectorTree -Tree $tree['value'][0]
                $first = [datetimeoffset]::new(2026, 11, 3, 15, 50, 0, [timespan]::Zero).AddTicks(1234567)
                $second['properties']['startTime'] = Format-CollectorInstant -Value $first.AddSeconds($Gap)
                $tree['value'] = @($tree['value'][0], $second)
            }
            Add-CollectorSrList -Json $json
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $observation.Candidates | Should -Be 2
            if ($Ambiguous) {
                $observation.Outcome | Should -BeExactly 'ambiguous'
                $observation.Ambiguous | Should -Be 2
                $observation.StartedAt | Should -BeNullOrEmpty
            }
            else {
                $observation.Outcome | Should -BeExactly 'found'
                $observation.Ambiguous | Should -Be 0
            }
        }

        It 'treats 60.0000001 seconds as not ambiguous and 60.0000000 as ambiguous (a tick decides)' {
            $first = [datetimeoffset]::new(2026, 11, 3, 15, 50, 0, [timespan]::Zero).AddTicks(1234567)
            foreach ($case in @(@{ Extra = 0; Expect = 'ambiguous' }, @{ Extra = 1; Expect = 'found' })) {
                $script:Fake = New-CollectorFake
                $json = Get-CollectorSrListJson -Edit {
                    param($tree)
                    $second = Copy-CollectorTree -Tree $tree['value'][0]
                    $second['properties']['startTime'] = Format-CollectorInstant -Value $first.AddSeconds(60).AddTicks($case.Extra)
                    $tree['value'] = @($tree['value'][0], $second)
                }
                Add-CollectorSrList -Json $json
                (Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)).Outcome | Should -BeExactly $case.Expect
            }
        }

        It 'follows the next link to a second page and finds the job there, counting the jobs of both pages' {
            $first = Get-CollectorTree -Name 'asr-jobs.json'
            $second = Copy-CollectorTree -Tree $first
            $first['value'] = @($first['value'][1])
            $first['nextLink'] = 'https://arm.example.invalid' + $script:JobPath + '?api-version=2026-07-01&$skipToken=p2'
            $second['value'] = @($second['value'][0])
            Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Parameter @{ '$skipToken' = '^p2$' } -Json (ConvertTo-CollectorJson -InputObject $second) -Times 1
            Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Parameter 'none' -Json (ConvertTo-CollectorJson -InputObject $first) -Times 1
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $script:Fake.Calls | Should -HaveCount 2
            $script:Fake.Calls[1].Uri | Should -BeExactly ($script:JobPath + '?api-version=2026-07-01')
            $script:Fake.Calls[1].Parameter['$skipToken'] | Should -BeExactly 'p2'
            $observation.Pages | Should -Be 2
            $observation.JobsSeen | Should -Be 2
            $observation.Outcome | Should -BeExactly 'found'
        }

        It 'follows a next link up to the page bound of 5 and records a gap when a sixth page exists: <Pages> pages' -ForEach @(
            @{ Pages = 1; Calls = 1; Gap = $false }
            @{ Pages = 5; Calls = 5; Gap = $false }
            @{ Pages = 6; Calls = 5; Gap = $true }
        ) {
            for ($page = 1; $page -le $Pages; $page++) {
                $tree = @{ value = @() }
                if ($page -lt $Pages) { $tree['nextLink'] = ('https://arm.example.invalid' + $script:JobPath + '?api-version=2026-07-01&$skipToken=p' + ($page + 1)) }
                if ($page -eq 1) { $tree['value'] = @((Get-CollectorTree -Name 'asr-jobs.json')['value'][0]) }
                $wanted = if ($page -eq 1) { 'none' } else { @{ '$skipToken' = ('^p' + $page + '$') } }
                Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Parameter $wanted -Json (ConvertTo-CollectorJson -InputObject $tree) -Times 1
            }
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $script:Fake.Calls | Should -HaveCount $Calls
            $observation.Pages | Should -Be $Calls
            if ($Gap) { @($observation.Gaps) | Should -Contain 'page-bound' } else { @($observation.Gaps) | Should -HaveCount 0 }
            $observation.Outcome | Should -BeExactly 'found'
        }

        It 'refuses a next link whose <What> differs, as a gap in the evidence, and makes no further call' -ForEach @(
            @{ What = 'path'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-other/replicationJobs?api-version=2026-07-01&$skipToken=p2' }
            @{ What = 'api-version'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-contoso/replicationJobs?api-version=2026-10-01&$skipToken=p2' }
            @{ What = 'parameters (one is repeated)'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-contoso/replicationJobs?api-version=2026-07-01&$skipToken=p2&$skipToken=p3' }
        ) {
            $tree = Get-CollectorTree -Name 'asr-jobs.json'
            $tree['nextLink'] = $Link
            Add-CollectorSrList -Json (ConvertTo-CollectorJson -InputObject $tree)
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $script:Fake.Calls | Should -HaveCount 1
            @($observation.Gaps) | Should -Contain 'page-refused'
            $observation.Outcome | Should -BeExactly 'found'
        }

        It 'finds no job in an empty list and says that it saw none' {
            Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-empty.json')
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $observation.Outcome | Should -BeExactly 'not-found'
            $observation.JobsSeen | Should -Be 0
            $observation.Pages | Should -Be 1
        }

        It 'refuses a vault that is not a Recovery Services vault, with no call' {
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ VaultId = (Expand-CollectorText -Text $script:CollectorDpVaultTemplate) })
            $observation.Outcome | Should -BeExactly 'input-format'
            $script:Fake.Calls | Should -HaveCount 0
        }
    }

    Context 'the state of the job and the times that are left out' {

        It 'reads the state word <Word> as <State>: a finished job has a completion time and the others have none, even when an endTime is there' -ForEach $script:StatusCase {
            $json = Get-CollectorSrListJson -Edit { param($tree) $tree['value'][0]['properties']['state'] = $Word }
            Add-CollectorSrList -Json $json
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.State | Should -BeExactly $State
            $observation.StartedAt | Should -Not -BeNullOrEmpty
            if ($Finished) { $observation.CompletedAt | Should -Not -BeNullOrEmpty } else { $observation.CompletedAt | Should -BeNullOrEmpty }
            if ($Finished) { $observation.DurationSeconds | Should -Be 329.877 } else { $observation.DurationSeconds | Should -BeNullOrEmpty }
        }

        It 'reads the state member and not the status member' {
            $json = Get-CollectorSrListJson -Edit { param($tree) $tree['value'][0]['properties']['status'] = 'Failed' }
            Add-CollectorSrList -Json $json
            (Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)).State | Should -BeExactly 'finished'
        }

        It 'yields the start and no completion for a job with a startTime and no endTime' {
            $json = Get-CollectorSrListJson -Edit { param($tree) [void]$tree['value'][0]['properties'].Remove('endTime') }
            Add-CollectorSrList -Json $json
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.StartedAt.Ticks | Should -Be $script:StartTicks
            $observation.EndedAt | Should -BeNullOrEmpty
            $observation.CompletedAt | Should -BeNullOrEmpty
            $observation.DurationSeconds | Should -BeNullOrEmpty
            @($observation.FieldsRead) | Should -Not -Contain 'endTime'
        }

        It 'leaves a time out when it cannot be read: <Case>, and never replaces it with now' -ForEach @(
            @{ Case = 'an endTime that is a word'; Value = 'soon' }
            @{ Case = 'an endTime with eight digits'; Value = '2026-11-03T15:55:30.12345678Z' }
            @{ Case = 'an endTime that is null'; Value = $null }
            @{ Case = 'an endTime that is a number'; Value = 7 }
        ) {
            $json = Get-CollectorSrListJson -Edit { param($tree) $tree['value'][0]['properties']['endTime'] = $Value }
            Add-CollectorSrList -Json $json
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.StartedAt | Should -Not -BeNullOrEmpty
            $observation.EndedAt | Should -BeNullOrEmpty
            $observation.CompletedAt | Should -BeNullOrEmpty
        }

        It 'finds no candidate for a job whose start cannot be read, because it cannot be placed in the window' {
            $json = Get-CollectorSrListJson -Edit { param($tree) $tree['value'][0]['properties']['startTime'] = 'soon' }
            Add-CollectorSrList -Json $json
            (Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)).Outcome | Should -BeExactly 'not-found'
        }

        It 'reads an endTime that carries an offset as the instant that it names: ConvertFrom-Json turns such a text into a [datetime] of the kind Local' {
            $json = Get-CollectorSrListJson -Edit { param($tree) $tree['value'][0]['properties']['endTime'] = '2026-11-03T16:55:30+01:00' }
            Add-CollectorSrList -Json $json
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $observation.EndedAt.Ticks | Should -Be $script:EndTicks
            $observation.DurationSeconds | Should -Be 329.877
        }

        It 'writes no duration when the end is before the start, and still gives both times' {
            $json = Get-CollectorSrListJson -Edit { param($tree) $tree['value'][0]['properties']['endTime'] = '2026-11-03T15:50:00Z' }
            Add-CollectorSrList -Json $json
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $observation.EndedAt | Should -Not -BeNullOrEmpty
            $observation.CompletedAt | Should -Not -BeNullOrEmpty
            $observation.DurationSeconds | Should -BeNullOrEmpty
        }
    }

    Context 'an explicit job id is read as itself, with one GET and no list' {

        BeforeAll {
            $script:JobId = $script:Vault + '/replicationJobs/' + (Expand-CollectorText -Text '<guid-41>')
        }

        It 'reads the job alone: one GET of the id at the Site Recovery api-version, no list, no parameter' {
            Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs/[^/]+$' -Json (Get-CollectorFixtureText -Name 'asr-job.json')
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ JobResourceId = $script:JobId; RecoveryPointId = $null })
            $script:Fake.Calls | Should -HaveCount 1
            $script:Fake.Calls[0].Uri | Should -BeExactly ($script:JobId + '?api-version=2026-07-01')
            $script:Fake.Calls[0].Parameter | Should -BeNullOrEmpty
            $observation.Outcome | Should -BeExactly 'found'
            $observation.Discovery | Should -BeExactly 'explicit'
            $observation.State | Should -BeExactly 'finished'
            $observation.StartedAt.Ticks | Should -Be $script:StartTicks
            $observation.JobsSeen | Should -Be 1
        }

        It 'reads it as itself even when its target and its start are not those of the drill (no selection is made)' {
            $tree = Get-CollectorTree -Name 'asr-job.json'
            $tree['properties']['targetObjectName'] = 'another-machine'
            $tree['properties']['startTime'] = '2026-01-01T00:00:00.0000000Z'
            Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs/[^/]+$' -Json (ConvertTo-CollectorJson -InputObject $tree)
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ JobResourceId = $script:JobId })
            $observation.Outcome | Should -BeExactly 'found'
            $observation.StartedAt.Month | Should -Be 1
        }

        It 'refuses an id that is not a replication job of a Recovery Services vault: <Case>, with no call' -ForEach @(
            @{ Case = 'a Backup job'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v/backupJobs/j1' }
            @{ Case = 'a Data Protection job'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupJobs/j1' }
            @{ Case = 'a replication job of a Backup vault'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/replicationJobs/j1' }
            @{ Case = 'a vault id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v' }
            @{ Case = 'a job id with a longer tail'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v/replicationJobs/j1/x' }
            @{ Case = 'a job id with an empty name'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v/replicationJobs/' }
            @{ Case = 'text that is no id'; Id = 'job-1' }
            @{ Case = 'an id with a parenthesis'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v/replicationJobs/j(1)' }
            @{ Case = 'an id with a space'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v/replicationJobs/j 1' }
        ) {
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ JobResourceId = $Id })
            $observation.Outcome | Should -BeExactly 'input-format'
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'reports not-found when the job read gives nothing, and with the tokens of the failure on a 404' {
            Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs/[^/]+$' -Json 'null' -Times 1
            (Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ JobResourceId = $script:JobId })).Outcome | Should -BeExactly 'not-found'
            Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs/[^/]+$' -Status 404 -Code 'ResourceNotFound'
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ JobResourceId = $script:JobId })
            $observation.Outcome | Should -BeExactly 'not-found'
            $observation.Failure.StatusCode | Should -BeExactly '404'
        }
    }

    Context 'a failure of the job read' {

        It 'lets a 403 through: the caller maps it to unavailable(role)' {
            Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Status 403 -Code 'AuthorizationFailed'
            $record = $null
            try { [void](Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)) } catch { $record = $_ }
            $record.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            $record.Exception.StatusCode | Should -Be 403
        }

        It 'lets the deadline through' {
            Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Deadline
            $record = $null
            try { [void](Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)) } catch { $record = $_ }
            $record.FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        }

        It 'records a failure that is not a 403 with its status and service code as tokens, and reads nothing more: <Status> <Code>' -ForEach @(
            @{ Status = 429; Code = 'TooManyRequests' }
            @{ Status = 500; Code = 'InternalServerError' }
            @{ Status = 404; Code = '' }
        ) {
            Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Status $Status -Code $Code
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $script:Fake.Calls | Should -HaveCount 1 -Because 'the collectors never retry'
            $observation.Failure.StatusCode | Should -BeExactly ([string]$Status)
            $observation.Failure.ServiceCode | Should -BeExactly $(if ($Code.Length -gt 0) { $Code } else { 'none' })
            $observation.Reads | Should -Be 0
            $observation.Outcome | Should -BeExactly 'not-found'
        }

        It 'keeps what an earlier page gave when a later page fails, and counts the read' {
            $tree = Get-CollectorTree -Name 'asr-jobs.json'
            $tree['nextLink'] = 'https://arm.example.invalid' + $script:JobPath + '?api-version=2026-07-01&$skipToken=p2'
            Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Parameter @{ '$skipToken' = '^p2$' } -Status 500 -Code 'InternalServerError'
            Add-CollectorRoute -Fake $script:Fake -Path '/replicationJobs$' -Json (ConvertTo-CollectorJson -InputObject $tree)
            $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.Reads | Should -Be 1
            $observation.Failure.StatusCode | Should -BeExactly '500'
            @($observation.Gaps) | Should -Contain 'page-failed'
        }
    }
}

Describe 'Get-SiteRecoveryJobTiming: the replication RPO of the replicated item (documented fixtures)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
    }

    It 'lists the replicated items of the vault with one GET, finds the item of the recovery point and reads rpoInSeconds, and reads no job when only the RPO is wanted' {
        Add-CollectorSrItems
        $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo') })
        $script:Fake.Calls | Should -HaveCount 1
        $script:Fake.Calls[0].Uri | Should -BeExactly ($script:ItemPath + '?api-version=2026-07-01')
        $script:Fake.Calls[0].Parameter | Should -BeNullOrEmpty
        $script:Fake.Calls[0].Bound | Should -Be @('Context', 'Uri')
        $observation.RpoOutcome | Should -BeExactly 'found'
        $observation.RpoSeconds | Should -Be 25
        $observation.Outcome | Should -BeExactly 'skipped'
        @($observation.FieldsRead) | Should -Contain 'rpoInSeconds'
        @($observation.FieldsRead) | Should -Contain 'lastRpoCalculatedTime'
        $observation.Reads | Should -Be 1
        $observation.Pages | Should -Be 1
    }

    It 'reads the item of the recovery point and not another one of the vault' {
        Add-CollectorSrItems
        (Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo') })).RpoSeconds | Should -Be 25
        $script:Fake = New-CollectorFake
        Add-CollectorSrItems
        $other = $script:Point.Replace('replicationProtectedItems/vm-asr/', 'replicationProtectedItems/vm-asr-two/')
        (Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo'); RecoveryPointId = $other })).RpoSeconds | Should -Be 900
    }

    It 'compares the name of the item ignoring letter case' {
        Add-CollectorSrItems
        $upper = $script:Point.Replace('replicationProtectedItems/vm-asr/', 'replicationProtectedItems/VM-ASR/')
        (Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo'); RecoveryPointId = $upper })).RpoSeconds | Should -Be 25
    }

    It 'says not-found when the list holds no such item, and when it is empty' {
        Add-CollectorSrItems
        $gone = $script:Point.Replace('replicationProtectedItems/vm-asr/', 'replicationProtectedItems/vm-gone/')
        $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo'); RecoveryPointId = $gone })
        $observation.RpoOutcome | Should -BeExactly 'not-found'
        $observation.RpoSeconds | Should -BeNullOrEmpty
        $script:Fake = New-CollectorFake
        Add-CollectorSrItems -Json (Get-CollectorFixtureText -Name 'asr-replicated-items-empty.json')
        $empty = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo') })
        $empty.RpoOutcome | Should -BeExactly 'not-found'
        $empty.Pages | Should -Be 1
    }

    It 'reads rpoInSeconds as a number and leaves it out otherwise: <Case>' -ForEach @(
        @{ Case = 'an integer'; Value = 25; Expected = 25 }
        @{ Case = 'zero'; Value = 0; Expected = 0 }
        @{ Case = 'a fraction'; Value = 25.5; Expected = 25.5 }
        @{ Case = 'a negative number'; Value = -1; Expected = $null }
        @{ Case = 'a text that looks like a number'; Value = '25'; Expected = $null }
        @{ Case = 'a boolean'; Value = $true; Expected = $null }
        @{ Case = 'null'; Value = $null; Expected = $null }
    ) {
        $tree = Get-CollectorTree -Name 'asr-replicated-items.json'
        $tree['value'][0]['properties']['providerSpecificDetails']['rpoInSeconds'] = $Value
        Add-CollectorSrItems -Json (ConvertTo-CollectorJson -InputObject $tree)
        $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo') })
        $observation.RpoOutcome | Should -BeExactly 'found' -Because 'the item is there; only its field is not'
        if ($null -eq $Expected) {
            $observation.RpoSeconds | Should -BeNullOrEmpty
            @($observation.FieldsRead) | Should -Not -Contain 'rpoInSeconds'
        }
        else {
            $observation.RpoSeconds | Should -Be $Expected
            @($observation.FieldsRead) | Should -Contain 'rpoInSeconds'
        }
    }

    It 'leaves rpoInSeconds out when the item has no provider-specific details' {
        $tree = Get-CollectorTree -Name 'asr-replicated-items.json'
        [void]$tree['value'][0]['properties'].Remove('providerSpecificDetails')
        Add-CollectorSrItems -Json (ConvertTo-CollectorJson -InputObject $tree)
        $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo') })
        $observation.RpoOutcome | Should -BeExactly 'found'
        $observation.RpoSeconds | Should -BeNullOrEmpty
        @($observation.FieldsRead) | Should -HaveCount 0
    }

    It 'counts lastRpoCalculatedTime among the fields read only when it can be read, and never turns it into a value' -ForEach @(
        @{ Value = '2026-11-03T15:49:30.0000000Z'; Read = $true }
        @{ Value = 'earlier'; Read = $false }
        @{ Value = $null; Read = $false }
    ) {
        $tree = Get-CollectorTree -Name 'asr-replicated-items.json'
        $tree['value'][0]['properties']['providerSpecificDetails']['lastRpoCalculatedTime'] = $Value
        Add-CollectorSrItems -Json (ConvertTo-CollectorJson -InputObject $tree)
        $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo') })
        $observation.RpoSeconds | Should -Be 25
        if ($Read) { @($observation.FieldsRead) | Should -Contain 'lastRpoCalculatedTime' } else { @($observation.FieldsRead) | Should -Not -Contain 'lastRpoCalculatedTime' }
    }

    It 'makes no call and says not-found when the recovery point id names no replicated item: <Case>' -ForEach @(
        @{ Case = 'absent'; Id = $null }
        @{ Case = 'a Backup recovery point'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-contoso/backupFabrics/Azure/protectionContainers/c/protectedItems/i/recoveryPoints/1' }
    ) {
        Add-CollectorSrItems
        $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo'); RecoveryPointId = $Id })
        $observation.RpoOutcome | Should -BeExactly 'not-found'
        $script:Fake.Calls | Should -HaveCount 0
    }

    It 'follows the next link to find the item on the second page' {
        $first = Get-CollectorTree -Name 'asr-replicated-items.json'
        $second = Copy-CollectorTree -Tree $first
        $first['value'] = @($first['value'][1])
        $first['nextLink'] = 'https://arm.example.invalid' + $script:ItemPath + '?api-version=2026-07-01&$skipToken=p2'
        $second['value'] = @($second['value'][0])
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationProtectedItems$' -Parameter @{ '$skipToken' = '^p2$' } -Json (ConvertTo-CollectorJson -InputObject $second) -Times 1
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationProtectedItems$' -Parameter 'none' -Json (ConvertTo-CollectorJson -InputObject $first) -Times 1
        $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo') })
        $script:Fake.Calls | Should -HaveCount 2
        $script:Fake.Calls[1].Parameter['$skipToken'] | Should -BeExactly 'p2'
        $observation.RpoSeconds | Should -Be 25
        $observation.Pages | Should -Be 2
    }

    It 'stops at the page bound of 5 and says that it did, when the item is on a sixth page: <Pages> pages' -ForEach @(
        @{ Pages = 5; Found = $true; Gap = $false }
        @{ Pages = 6; Found = $false; Gap = $true }
    ) {
        for ($page = 1; $page -le $Pages; $page++) {
            $tree = @{ value = @() }
            if ($page -lt $Pages) { $tree['nextLink'] = ('https://arm.example.invalid' + $script:ItemPath + '?api-version=2026-07-01&$skipToken=p' + ($page + 1)) }
            if ($page -eq $Pages) { $tree['value'] = @((Get-CollectorTree -Name 'asr-replicated-items.json')['value'][0]) }
            $wanted = if ($page -eq 1) { 'none' } else { @{ '$skipToken' = ('^p' + $page + '$') } }
            Add-CollectorRoute -Fake $script:Fake -Path '/replicationProtectedItems$' -Parameter $wanted -Json (ConvertTo-CollectorJson -InputObject $tree) -Times 1
        }
        $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo') })
        $script:Fake.Calls | Should -HaveCount 5
        if ($Found) { $observation.RpoOutcome | Should -BeExactly 'found' } else { $observation.RpoOutcome | Should -BeExactly 'not-found' }
        if ($Gap) { @($observation.Gaps) | Should -Contain 'page-bound' } else { @($observation.Gaps) | Should -HaveCount 0 }
    }

    It 'reads the items with the times as <Title>' -ForEach $script:TimeFormCase {
        Add-CollectorSrItems -Form $Form
        $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo') })
        $observation.RpoSeconds | Should -Be 25
        if ($Form -ceq 'unspecified') { @($observation.FieldsRead) | Should -Not -Contain 'lastRpoCalculatedTime' } else { @($observation.FieldsRead) | Should -Contain 'lastRpoCalculatedTime' }
    }

    It 'lets a 403 through and records another failure as tokens' {
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationProtectedItems$' -Status 403 -Code 'AuthorizationFailed'
        $record = $null
        try { [void](Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo') })) } catch { $record = $_ }
        $record.Exception.StatusCode | Should -Be 403
        $script:Fake = New-CollectorFake
        Add-CollectorRoute -Fake $script:Fake -Path '/replicationProtectedItems$' -Status 500 -Code 'InternalServerError'
        $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('rpo') })
        $observation.RpoOutcome | Should -BeExactly 'not-found'
        $observation.Failure.StatusCode | Should -BeExactly '500'
        $observation.Reads | Should -Be 0
    }

    It 'reads the job and the item in one observation when both are wanted, and both by default' -ForEach @(
        @{ Want = @('job', 'rpo') }
        @{ Want = $null }
    ) {
        Add-CollectorSrList
        Add-CollectorSrItems
        $member = @{ }
        if ($null -ne $Want) { $member['Want'] = $Want }
        $request = Get-CollectorSrRequest -Member $member
        if ($null -eq $Want) { $request.PSObject.Properties.Remove('Want') }
        $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request $request
        $script:Fake.Calls | Should -HaveCount 2
        $script:Fake.Calls[0].Path | Should -BeExactly $script:JobPath
        $script:Fake.Calls[1].Path | Should -BeExactly $script:ItemPath
        $observation.Outcome | Should -BeExactly 'found'
        $observation.RpoOutcome | Should -BeExactly 'found'
        $observation.RpoSeconds | Should -Be 25
        $observation.Reads | Should -Be 2
        $observation.Pages | Should -Be 2
        foreach ($name in 'startTime', 'endTime', 'state', 'rpoInSeconds', 'lastRpoCalculatedTime') { @($observation.FieldsRead) | Should -Contain $name }
    }

    It 'reads nothing when neither is wanted, and ignores a word that it does not know' {
        Add-CollectorSrList
        Add-CollectorSrItems
        $observation = Get-SiteRecoveryJobTiming -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Want = @('JOB', 'everything') })
        $script:Fake.Calls | Should -HaveCount 0
        $observation.Outcome | Should -BeExactly 'skipped'
        $observation.RpoOutcome | Should -BeExactly 'skipped'
    }
}

Describe 'Get-RecoveryPointInfo for a Site Recovery recovery point (no reader of its time is documented)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
    }

    It 'does not read the point and says that it was not found, with no call: the point of a replicated item is no Azure Backup recovery point' {
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (Get-CollectorSrRequest -Member @{ Kind = 'recovery-services' })
        $info.Found | Should -BeFalse
        $info.CreatedAt | Should -BeNullOrEmpty
        $script:Fake.Calls | Should -HaveCount 0
    }
}
