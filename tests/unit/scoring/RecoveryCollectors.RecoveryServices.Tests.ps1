#Requires -Version 7.4

# Get-BackupJobTiming and Get-RecoveryPointInfo for a Recovery Services vault. Invoke-ScanAzRest is mocked with the fake of
# the support file; the shapes are observed-shape, documented or derived (labels.json): no job, recovery point or replicated item was available to read, so no collector was
# validated live and a restore job of this vault kind was never observed. Every list read is a GET with the one filter that the service accepted; every candidate is selected again here.

BeforeDiscovery {
    $script:StatusCase = @(
        @{ Word = 'Completed'; State = 'finished'; Finished = $true }
        @{ Word = 'CompletedWithWarnings'; State = 'finished'; Finished = $true }
        @{ Word = 'InProgress'; State = 'in-progress'; Finished = $false }
        @{ Word = 'Failed'; State = 'failed'; Finished = $false }
        @{ Word = 'Cancelled'; State = 'cancelled'; Finished = $false }
        @{ Word = 'Cancelling'; State = 'other'; Finished = $false }
        @{ Word = 'Started'; State = 'other'; Finished = $false }
        @{ Word = 'completed'; State = 'other'; Finished = $false }
        @{ Word = 'COMPLETED'; State = 'other'; Finished = $false }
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
    $script:Vault = Expand-CollectorText -Text $script:CollectorRsVaultTemplate
    $script:Point = Expand-CollectorText -Text $script:CollectorRsPointTemplate
    $script:RequestedAt = [datetimeoffset]::new(2026, 11, 3, 15, 30, 0, [timespan]::Zero)
    $script:Now = [datetimeoffset]::new(2026, 11, 3, 18, 0, 0, [timespan]::Zero)
    $script:JobPath = "$script:Vault/backupJobs"

    function New-Request {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([hashtable]$Member = @{})
        $request = @{ VaultId = $script:Vault; JobResourceId = $null; RequestedAt = $script:RequestedAt; RecoveryPointId = $script:Point; LookbackMinutes = 480; Now = $script:Now }
        foreach ($key in $Member.Keys) { $request[$key] = $Member[$key] }
        [pscustomobject]$request
    }

    # The list of Restore jobs with the one job of the fixture edited (a hashtable tree), as the JSON text of a route.
    function Get-ListJson {
        param([scriptblock]$Edit = $null)
        $tree = Get-CollectorTree -Name 'rs-jobs-restore-list.json'
        if ($null -ne $Edit) { & $Edit $tree }
        ConvertTo-CollectorJson -InputObject $tree
    }

    function Add-RestoreList {
        param([string]$Json = '', [string]$Form = 'default')
        if ($Json.Length -eq 0) { $Json = Get-CollectorFixtureText -Name 'rs-jobs-restore-list.json' }
        Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json $Json -Form $Form
    }
}

AfterAll {
    Remove-CollectorModule -State $script:Import
}

Describe 'Get-BackupJobTiming: the restore job of a Recovery Services vault (derived fixtures: the shape of a restore job is an assumption)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
    }

    Context 'the list read and the selection on the client' {

        It 'reads the list once with the one filter that the service accepted, GET only, and sends no time window' {
            Add-RestoreList
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $script:Fake.Calls | Should -HaveCount 1
            $call = $script:Fake.Calls[0]
            $call.Path | Should -BeExactly $script:JobPath
            $call.Query | Should -BeExactly 'api-version=2026-10-01'
            @($call.Parameter.Keys) | Should -Be @('$filter')
            $call.Parameter['$filter'] | Should -BeExactly "operation eq 'Restore'"
            $call.Parameter['$filter'] | Should -Not -Match 'startTime|endTime'
            $call.Bound | Should -Be @('Context', 'Uri', 'UriParameter')
            $call.Method | Should -BeNullOrEmpty
            $observation.Outcome | Should -BeExactly 'found'
        }

        It 'reads the times, the status and the duration of the one candidate' {
            Add-RestoreList
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.State | Should -BeExactly 'finished'
            $observation.StartedAt.Ticks | Should -Be ([datetimeoffset]::new(2026, 11, 3, 15, 30, 5, [timespan]::Zero).Ticks + 1234567)
            $observation.EndedAt.Ticks | Should -Be ([datetimeoffset]::new(2026, 11, 3, 15, 42, 35, [timespan]::Zero).Ticks + 6234567)
            $observation.DurationSeconds | Should -Be 750.5
            $observation.DurationFormat | Should -BeExactly 'iso8601'
            $observation.DurationConsistent | Should -BeTrue
            $observation.StatusToken | Should -BeExactly 'Completed'
            $observation.Pages | Should -Be 1
            $observation.JobsSeen | Should -Be 3
            $observation.Candidates | Should -Be 1
            $observation.Ambiguous | Should -Be 0
            @($observation.FieldsRead) | Should -Contain 'startTime'
            @($observation.FieldsRead) | Should -Contain 'endTime'
            @($observation.FieldsRead) | Should -Contain 'duration'
            @($observation.FieldsRead) | Should -Contain 'status'
        }

        It 'reads the times of the answer as <Title>' -ForEach $script:TimeFormCase {
            Add-RestoreList -Form $Form
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            if ($Form -ceq 'unspecified') {
                # A date with no kind is no instant: the job has no start, so it is no candidate at all.
                $observation.Outcome | Should -BeExactly 'not-found'
                $observation.StartedAt | Should -BeNullOrEmpty
            }
            else {
                $observation.Outcome | Should -BeExactly 'found'
                $observation.StartedAt.Ticks | Should -Be ([datetimeoffset]::new(2026, 11, 3, 15, 30, 5, [timespan]::Zero).Ticks + 1234567)
                $observation.EndedAt.Ticks | Should -Be ([datetimeoffset]::new(2026, 11, 3, 15, 42, 35, [timespan]::Zero).Ticks + 6234567)
            }
        }

        It 'selects again on the client: a Backup job of the same VM and a Restore job of another VM are no candidates, though the service listed them' {
            Add-RestoreList
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $observation.JobsSeen | Should -Be 3
            $observation.Candidates | Should -Be 1
            $observation.StatusToken | Should -BeExactly 'Completed'
            $observation.DurationSeconds | Should -Be 750.5
        }

        It 'compares the operation exactly: a job whose operation is restore, RESTORE or Restore with an invisible character is no candidate' -ForEach @(
            @{ Operation = 'restore' }
            @{ Operation = 'RESTORE' }
            @{ Operation = ('Restore' + [char]0x200B) }
            @{ Operation = ('Rest' + [char]0xAD + 'ore') }
            @{ Operation = 'Backup' }
        ) {
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['operation'] = $Operation }
            Add-RestoreList -Json $json
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $observation.Outcome | Should -BeExactly 'not-found'
            $observation.Candidates | Should -Be 0
        }

        It 'compares the friendly name with the last segment of the protected item name of the recovery point, ignoring letter case' {
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['entityFriendlyName'] = 'VM-CONTOSO' }
            Add-RestoreList -Json $json
            (Get-BackupJobTiming -Context $script:Context -Request (New-Request)).Outcome | Should -BeExactly 'found'
        }

        It 'finds no candidate when the friendly name is another name, or only a part of the name' -ForEach @(
            @{ Name = 'vm-fabrikam' }
            @{ Name = 'vm-contoso-2' }
            @{ Name = 'm-contoso' }
            @{ Name = ('vm-contoso' + [char]0x200B) }
        ) {
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['entityFriendlyName'] = $Name }
            Add-RestoreList -Json $json
            (Get-BackupJobTiming -Context $script:Context -Request (New-Request)).Outcome | Should -BeExactly 'not-found'
        }

        It 'finds no candidate when the recovery point id names no protected item: it cannot say which VM the job restored' {
            Add-RestoreList
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request -Member @{ RecoveryPointId = $null })
            $observation.Outcome | Should -BeExactly 'not-found'
            $observation.Candidates | Should -Be 0
            (Get-BackupJobTiming -Context $script:Context -Request (New-Request -Member @{ RecoveryPointId = ($script:Vault + '/backupFabrics/Azure') })).Outcome | Should -BeExactly 'not-found'
        }

        It 'keeps a job that starts at the skew before the request instant and drops one that starts a second earlier' {
            $edge = $script:RequestedAt.AddSeconds(-300)
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['startTime'] = Format-CollectorInstant -Value $edge }
            Add-RestoreList -Json $json
            (Get-BackupJobTiming -Context $script:Context -Request (New-Request)).Outcome | Should -BeExactly 'found'
            $script:Fake = New-CollectorFake
            $early = $script:RequestedAt.AddSeconds(-301)
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['startTime'] = Format-CollectorInstant -Value $early }
            Add-RestoreList -Json $json
            (Get-BackupJobTiming -Context $script:Context -Request (New-Request)).Outcome | Should -BeExactly 'not-found'
        }

        It 'uses now minus the lookback as the earliest start when the request instant is unknown' {
            $inside = $script:Now.AddMinutes(-480)
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['startTime'] = Format-CollectorInstant -Value $inside }
            Add-RestoreList -Json $json
            (Get-BackupJobTiming -Context $script:Context -Request (New-Request -Member @{ RequestedAt = $null })).Outcome | Should -BeExactly 'found'
            $script:Fake = New-CollectorFake
            $outside = $script:Now.AddMinutes(-481)
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['startTime'] = Format-CollectorInstant -Value $outside }
            Add-RestoreList -Json $json
            (Get-BackupJobTiming -Context $script:Context -Request (New-Request -Member @{ RequestedAt = $null })).Outcome | Should -BeExactly 'not-found'
            $script:Fake = New-CollectorFake
            Add-RestoreList -Json $json
            (Get-BackupJobTiming -Context $script:Context -Request (New-Request -Member @{ RequestedAt = $null; LookbackMinutes = 481 })).Outcome | Should -BeExactly 'found'
        }

        It 'takes the earliest start at or after the request instant when several jobs match, and says how many it saw' {
            $json = Get-ListJson -Edit {
                param($tree)
                $second = Copy-CollectorTree -Tree $tree['value'][0]
                $second['name'] = 'second'
                $second['properties']['startTime'] = '2026-11-03T15:36:00.0000000Z'
                $second['properties']['endTime'] = '2026-11-03T15:50:00.0000000Z'
                $second['properties']['duration'] = 'PT14M'
                $tree['value'] = @($tree['value'] + @($second))
            }
            Add-RestoreList -Json $json
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.Candidates | Should -Be 2
            $observation.Ambiguous | Should -Be 0
            $observation.StartedAt.Minute | Should -Be 30
        }

        It 'takes the earliest start at or after the request instant, not the earliest of all, when another job lies inside the skew before it' {
            $json = Get-ListJson -Edit {
                param($tree)
                $second = Copy-CollectorTree -Tree $tree['value'][0]
                $second['properties']['startTime'] = '2026-11-03T15:27:00.0000000Z'
                $second['properties']['endTime'] = '2026-11-03T15:28:00.0000000Z'
                $second['properties']['duration'] = 'PT1M'
                $tree['value'] = @($tree['value'][0], $second)
            }
            Add-RestoreList -Json $json
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $observation.Candidates | Should -Be 2
            $observation.Ambiguous | Should -Be 0
            $observation.StartedAt.Minute | Should -Be 30 -Because 'the job at 15:27 starts before the request instant; the one after it is taken'
        }

        It 'takes the earliest of the candidates when none starts at or after the request instant' {
            $json = Get-ListJson -Edit {
                param($tree)
                $second = Copy-CollectorTree -Tree $tree['value'][0]
                $tree['value'][0]['properties']['startTime'] = '2026-11-03T15:27:00.0000000Z'
                $tree['value'][0]['properties']['endTime'] = '2026-11-03T15:28:00.0000000Z'
                $second['properties']['startTime'] = '2026-11-03T15:29:00.0000000Z'
                $second['properties']['endTime'] = '2026-11-03T15:31:00.0000000Z'
                $tree['value'] = @($tree['value'][0], $second)
            }
            Add-RestoreList -Json $json
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request -Member @{ RequestedAt = $script:RequestedAt.AddMinutes(1) })
            $observation.Candidates | Should -Be 2
            $observation.StartedAt.Minute | Should -Be 27
        }

        It 'says that two candidates are ambiguous when they start <Gap> seconds apart' -ForEach @(
            @{ Gap = 59; Ambiguous = $true }
            @{ Gap = 60; Ambiguous = $true }
            @{ Gap = 61; Ambiguous = $false }
            @{ Gap = 0; Ambiguous = $true }
        ) {
            $json = Get-ListJson -Edit {
                param($tree)
                $second = Copy-CollectorTree -Tree $tree['value'][0]
                $first = [datetimeoffset]::new(2026, 11, 3, 15, 30, 5, [timespan]::Zero).AddTicks(1234567)
                $second['properties']['startTime'] = Format-CollectorInstant -Value $first.AddSeconds($Gap)
                $tree['value'] = @($tree['value'][0], $second)
            }
            Add-RestoreList -Json $json
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            if ($Ambiguous) {
                $observation.Outcome | Should -BeExactly 'ambiguous'
                $observation.Candidates | Should -Be 2
                $observation.Ambiguous | Should -Be 2
                $observation.StartedAt | Should -BeNullOrEmpty
            }
            else {
                $observation.Outcome | Should -BeExactly 'found'
                $observation.Candidates | Should -Be 2
                $observation.Ambiguous | Should -Be 0
            }
        }

        It 'treats 60.0000001 seconds as not ambiguous and 60.0000000 as ambiguous (a tick decides)' {
            $first = [datetimeoffset]::new(2026, 11, 3, 15, 30, 5, [timespan]::Zero).AddTicks(1234567)
            foreach ($case in @(@{ Extra = 0; Expect = 'ambiguous' }, @{ Extra = 1; Expect = 'found' })) {
                $script:Fake = New-CollectorFake
                $json = Get-ListJson -Edit {
                    param($tree)
                    $second = Copy-CollectorTree -Tree $tree['value'][0]
                    $second['properties']['startTime'] = Format-CollectorInstant -Value $first.AddSeconds(60).AddTicks($case.Extra)
                    $tree['value'] = @($tree['value'][0], $second)
                }
                Add-RestoreList -Json $json
                (Get-BackupJobTiming -Context $script:Context -Request (New-Request)).Outcome | Should -BeExactly $case.Expect
            }
        }

        It 'follows a next link up to the page bound of 5 and records a gap when a sixth page exists, and follows none at 4 or 5 pages' -ForEach @(
            @{ Pages = 1; Calls = 1; Gap = $false }
            @{ Pages = 4; Calls = 4; Gap = $false }
            @{ Pages = 5; Calls = 5; Gap = $false }
            @{ Pages = 6; Calls = 5; Gap = $true }
        ) {
            for ($page = 1; $page -le $Pages; $page++) {
                $tree = @{ value = @() }
                if ($page -lt $Pages) { $tree['nextLink'] = ('https://arm.example.invalid' + $script:JobPath + '?api-version=2026-10-01&$skipToken=p' + ($page + 1)) }
                if ($page -eq 1) { $tree['value'] = @((Get-CollectorTree -Name 'rs-jobs-restore-list.json')['value'][0]) }
                $wanted = if ($page -eq 1) { @{ '$filter' = '.' } } else { @{ '$skipToken' = ('^p' + $page + '$') } }
                Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Parameter $wanted -Json (ConvertTo-CollectorJson -InputObject $tree) -Times 1
            }
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $script:Fake.Calls | Should -HaveCount $Calls
            $observation.Pages | Should -Be $Calls
            if ($Gap) { @($observation.Gaps) | Should -Contain 'page-bound' } else { @($observation.Gaps) | Should -HaveCount 0 }
            $observation.Outcome | Should -BeExactly 'found'
            for ($index = 1; $index -lt $script:Fake.Calls.Count; $index++) { $script:Fake.Calls[$index].Parameter['$skipToken'] | Should -BeExactly ('p' + ($index + 1)) }
        }

        It 'refuses a next link whose <What> differs, as a gap in the evidence, and makes no further call' -ForEach @(
            @{ What = 'path'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-other/backupJobs?api-version=2026-10-01&$skipToken=p2' }
            @{ What = 'api-version'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-contoso/backupJobs?api-version=2026-07-01&$skipToken=p2' }
            @{ What = 'parameters (one is repeated)'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-contoso/backupJobs?api-version=2026-10-01&$skipToken=p2&$skipToken=p3' }
        ) {
            $tree = Get-CollectorTree -Name 'rs-jobs-restore-list.json'
            $tree['nextLink'] = $Link
            Add-RestoreList -Json (ConvertTo-CollectorJson -InputObject $tree)
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $script:Fake.Calls | Should -HaveCount 1
            @($observation.Gaps) | Should -Contain 'page-refused'
            $observation.Outcome | Should -BeExactly 'found'
        }

        It 'never takes the host of a next link: the second page is read at the path of the first, whatever host the link names' {
            $tree = Get-CollectorTree -Name 'rs-jobs-restore-list.json'
            $tree['nextLink'] = 'https://another.example.invalid' + $script:JobPath + '?api-version=2026-10-01&$skipToken=p2'
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Parameter @{ '$skipToken' = '^p2$' } -Json '{"value":[]}' -Times 1
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (ConvertTo-CollectorJson -InputObject $tree)
            [void](Get-BackupJobTiming -Context $script:Context -Request (New-Request))
            $script:Fake.Calls | Should -HaveCount 2
            $script:Fake.Calls[1].Uri | Should -BeExactly ($script:JobPath + '?api-version=2026-10-01')
            $script:Fake.Calls[1].Uri | Should -Not -Match 'another'
        }

        It 'finds no job in an empty list (the observed answer) and says that it saw none' {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (Get-CollectorFixtureText -Name 'rs-jobs-empty.json')
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $observation.Outcome | Should -BeExactly 'not-found'
            $observation.JobsSeen | Should -Be 0
            $observation.Candidates | Should -Be 0
            $observation.Pages | Should -Be 1
        }
    }

    Context 'the status of the job and the times that are left out' {

        It 'reads the status word <Word> as <State>: a finished job has a completion time and the others have none, even when an endTime is there' -ForEach $script:StatusCase {
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['status'] = $Word }
            Add-RestoreList -Json $json
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.State | Should -BeExactly $State
            $observation.StartedAt | Should -Not -BeNullOrEmpty
            if ($Finished) { $observation.CompletedAt | Should -Not -BeNullOrEmpty } else { $observation.CompletedAt | Should -BeNullOrEmpty }
            if ($Finished) { $observation.DurationSeconds | Should -Be 750.5 } else { $observation.DurationSeconds | Should -BeNullOrEmpty }
        }

        It 'records the status word as a token and only when it looks like a word of the API' {
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['status'] = 'Cancelling' }
            Add-RestoreList -Json $json
            (Get-BackupJobTiming -Context $script:Context -Request (New-Request)).StatusToken | Should -BeExactly 'Cancelling'
            $script:Fake = New-CollectorFake
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['status'] = ('vm-contoso' + [char]0x200B) }
            Add-RestoreList -Json $json
            (Get-BackupJobTiming -Context $script:Context -Request (New-Request)).StatusToken | Should -BeExactly 'unreadable'
        }

        It 'yields the start and no completion for a job with a startTime and no endTime (the case that must fail)' {
            $json = Get-ListJson -Edit { param($tree) [void]$tree['value'][0]['properties'].Remove('endTime') }
            Add-RestoreList -Json $json
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.StartedAt | Should -Not -BeNullOrEmpty
            $observation.EndedAt | Should -BeNullOrEmpty
            $observation.CompletedAt | Should -BeNullOrEmpty
            $observation.DurationSeconds | Should -BeNullOrEmpty
            @($observation.FieldsRead) | Should -Not -Contain 'endTime'
        }

        It 'leaves a time out when it cannot be read: <Case>, and never replaces it with now' -ForEach @(
            @{ Case = 'an endTime that is a word'; Field = 'endTime'; Value = 'soon' }
            @{ Case = 'an endTime with eight digits'; Field = 'endTime'; Value = '2026-11-03T15:42:35.12345678Z' }
            @{ Case = 'an endTime that is null'; Field = 'endTime'; Value = $null }
            @{ Case = 'an endTime that is a number'; Field = 'endTime'; Value = 7 }
        ) {
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties'][$Field] = $Value }
            Add-RestoreList -Json $json
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.StartedAt | Should -Not -BeNullOrEmpty
            $observation.EndedAt | Should -BeNullOrEmpty
            $observation.CompletedAt | Should -BeNullOrEmpty
        }

        It 'reads an endTime that carries an offset as the instant that it names: ConvertFrom-Json turns such a text into a [datetime] of the kind Local' {
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['endTime'] = '2026-11-03T16:42:35.6234567+01:00' }
            Add-RestoreList -Json $json
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $observation.EndedAt.Ticks | Should -Be ([datetimeoffset]::new(2026, 11, 3, 15, 42, 35, [timespan]::Zero).Ticks + 6234567)
            $observation.DurationSeconds | Should -Be 750.5
        }

        It 'finds no candidate for a job whose start cannot be read, because it cannot be placed in the window' {
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['startTime'] = 'soon' }
            Add-RestoreList -Json $json
            (Get-BackupJobTiming -Context $script:Context -Request (New-Request)).Outcome | Should -BeExactly 'not-found'
        }

        It 'computes restore.job.duration as end minus start, and the job duration only feeds the consistency check: <Why>' -ForEach @(
            @{ Why = 'a duration that agrees'; Duration = 'PT12M30.5S'; Consistent = $true }
            @{ Why = 'a duration 0.9 seconds off'; Duration = 'PT12M31.4S'; Consistent = $true }
            @{ Why = 'a duration 1.0 seconds off'; Duration = 'PT12M31.5S'; Consistent = $true }
            @{ Why = 'a duration 1.5 seconds off'; Duration = 'PT12M32S'; Consistent = $false }
            @{ Why = 'a duration far off'; Duration = 'PT1H'; Consistent = $false }
            @{ Why = 'the form hh:mm:ss that agrees'; Duration = '00:12:30.5'; Consistent = $true }
            @{ Why = 'a duration that cannot be read'; Duration = 'twelve minutes'; Consistent = $null }
            @{ Why = 'no duration'; Duration = $null; Consistent = $null }
        ) {
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['duration'] = $Duration }
            Add-RestoreList -Json $json
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $observation.DurationSeconds | Should -Be 750.5 -Because 'the value is end minus start, whatever the job says'
            $observation.DurationConsistent | Should -Be $Consistent
        }

        It 'records the duration format: ISO 8601, the clock form, none and unreadable' -ForEach @(
            @{ Duration = 'PT12M30.5S'; Format = 'iso8601' }
            @{ Duration = '00:12:30.5'; Format = 'timespan' }
            @{ Duration = $null; Format = 'none' }
            @{ Duration = 'P1M'; Format = 'unreadable' }
        ) {
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['duration'] = $Duration }
            Add-RestoreList -Json $json
            (Get-BackupJobTiming -Context $script:Context -Request (New-Request)).DurationFormat | Should -BeExactly $Format
        }

        It 'writes no duration when the end is before the start, and still gives both times' {
            $json = Get-ListJson -Edit { param($tree) $tree['value'][0]['properties']['endTime'] = '2026-11-03T15:30:00.0000000Z' }
            Add-RestoreList -Json $json
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $observation.EndedAt | Should -Not -BeNullOrEmpty
            $observation.DurationSeconds | Should -BeNullOrEmpty
        }
    }

    Context 'an explicit job id is read as itself, with one GET and no list' {

        BeforeAll {
            $script:JobId = $script:Vault + '/backupJobs/' + (Expand-CollectorText -Text '<guid-21>')
        }

        It 'reads the job alone: one GET of the id at the Backup api-version, no list, no filter' {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs/[^/]+$' -Json (Get-CollectorFixtureText -Name 'rs-job-restore-completed.json')
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request -Member @{ JobResourceId = $script:JobId })
            $script:Fake.Calls | Should -HaveCount 1
            $script:Fake.Calls[0].Uri | Should -BeExactly ($script:JobId + '?api-version=2026-10-01')
            $script:Fake.Calls[0].Parameter | Should -BeNullOrEmpty
            $observation.Outcome | Should -BeExactly 'found'
            $observation.State | Should -BeExactly 'finished'
            $observation.DurationSeconds | Should -Be 750.5
            $observation.JobsSeen | Should -Be 1
        }

        It 'reads it as itself even when its friendly name and its start are not those of the drill (no selection is made)' {
            $tree = Get-CollectorTree -Name 'rs-job-restore-completed.json'
            $tree['properties']['entityFriendlyName'] = 'another-vm'
            $tree['properties']['startTime'] = '2026-01-01T00:00:00.0000000Z'
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs/[^/]+$' -Json (ConvertTo-CollectorJson -InputObject $tree)
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request -Member @{ JobResourceId = $script:JobId })
            $observation.Outcome | Should -BeExactly 'found'
            $observation.StartedAt.Year | Should -Be 2026
            $observation.StartedAt.Month | Should -Be 1
        }

        It 'refuses an id that is not a Recovery Services job: <Case>, with no call' -ForEach @(
            @{ Case = 'a Data Protection job'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupJobs/j1' }
            @{ Case = 'a Site Recovery job'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v/replicationJobs/j1' }
            @{ Case = 'a vault id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v' }
            @{ Case = 'a job id with a longer tail'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v/backupJobs/j1/x' }
            @{ Case = 'a job id with an empty name'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v/backupJobs/' }
            @{ Case = 'text that is no id'; Id = 'job-1' }
            @{ Case = 'an id with a parenthesis'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v/backupJobs/j(1)' }
            @{ Case = 'an id with a percent sign'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v/backupJobs/j%201' }
            @{ Case = 'an id with a space'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/v/backupJobs/j 1' }
        ) {
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request -Member @{ JobResourceId = $Id })
            $observation.Outcome | Should -BeExactly 'input-format'
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'reports not-found when the job read gives nothing' {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs/[^/]+$' -Json 'null'
            (Get-BackupJobTiming -Context $script:Context -Request (New-Request -Member @{ JobResourceId = $script:JobId })).Outcome | Should -BeExactly 'not-found'
        }
    }

    Context 'a failure of the read' {

        It 'lets a 403 through: the caller maps it to unavailable(role)' {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Status 403 -Code 'AuthorizationFailed'
            $record = $null
            try { [void](Get-BackupJobTiming -Context $script:Context -Request (New-Request)) } catch { $record = $_ }
            $record.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            $record.Exception.StatusCode | Should -Be 403
        }

        It 'lets the deadline through' {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Deadline
            $record = $null
            try { [void](Get-BackupJobTiming -Context $script:Context -Request (New-Request)) } catch { $record = $_ }
            $record.FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        }

        It 'records a failure that is not a 403 with its status and service code as tokens, and reads nothing more: <Status> <Code>' -ForEach @(
            @{ Status = 429; Code = 'TooManyRequests' }
            @{ Status = 500; Code = 'InternalServerError' }
            @{ Status = 401; Code = 'ExpiredAuthenticationToken' }
            @{ Status = 404; Code = '' }
        ) {
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Status $Status -Code $Code
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $script:Fake.Calls | Should -HaveCount 1 -Because 'the collectors never retry'
            $observation.Failure | Should -Not -BeNullOrEmpty
            $observation.Failure.StatusCode | Should -BeExactly ([string]$Status)
            $observation.Failure.ServiceCode | Should -BeExactly $(if ($Code.Length -gt 0) { $Code } else { 'none' })
            $observation.Reads | Should -Be 0
            $observation.Outcome | Should -BeExactly 'not-found'
        }

        It 'keeps what an earlier page gave when a later page fails, and counts the read' {
            $tree = Get-CollectorTree -Name 'rs-jobs-restore-list.json'
            $tree['nextLink'] = 'https://arm.example.invalid' + $script:JobPath + '?api-version=2026-10-01&$skipToken=p2'
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Parameter @{ '$skipToken' = '^p2$' } -Status 500 -Code 'InternalServerError'
            Add-CollectorRoute -Fake $script:Fake -Path '/backupJobs$' -Json (ConvertTo-CollectorJson -InputObject $tree)
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request)
            $observation.Outcome | Should -BeExactly 'found'
            $observation.Reads | Should -Be 1
            $observation.Failure.StatusCode | Should -BeExactly '500'
            @($observation.Gaps) | Should -Contain 'page-failed'
        }

        It 'refuses a vault that is not a Recovery Services vault, with no call' {
            $observation = Get-BackupJobTiming -Context $script:Context -Request (New-Request -Member @{ VaultId = (Expand-CollectorText -Text $script:CollectorDpVaultTemplate) })
            $observation.Outcome | Should -BeExactly 'input-format'
            $script:Fake.Calls | Should -HaveCount 0
        }
    }
}

Describe 'Get-RecoveryPointInfo for a Recovery Services vault (observed-shape: the shape of the recovery point; the read of the point by its id is unverified)' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
    }

    It 'reads the point by its id with one GET at the Backup api-version, and gives the creation time, the consistency and the tiers of the observed point' {
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (Get-CollectorFixtureText -Name 'rs-recovery-point.json')
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (New-Request -Member @{ Kind = 'recovery-services' })
        $script:Fake.Calls | Should -HaveCount 1
        $script:Fake.Calls[0].Uri | Should -BeExactly ($script:Point + '?api-version=2026-10-01')
        $script:Fake.Calls[0].Parameter | Should -BeNullOrEmpty
        $info.Found | Should -BeTrue
        $info.CreatedAt.Ticks | Should -Be ([datetimeoffset]::new(2026, 11, 3, 14, 9, 19, [timespan]::Zero).Ticks + 4822901)
        $info.Consistency | Should -BeExactly 'crash'
        @($info.Tier) | Should -Be @('InstantRP', 'HardenedRP')
        @($info.FieldsRead) | Should -Contain 'recoveryPointTime'
        @($info.FieldsRead) | Should -Contain 'recoveryPointType'
    }

    It 'maps the type word to the consistency of the contract: <Word> gives <Expected>' -ForEach @(
        @{ Word = 'AppConsistent'; Expected = 'application' }
        @{ Word = 'FileSystemConsistent'; Expected = 'file-system' }
        @{ Word = 'CrashConsistent'; Expected = 'crash' }
        @{ Word = 'Mystery'; Expected = 'unknown' }
        @{ Word = 'appconsistent'; Expected = 'unknown' }
        @{ Word = $null; Expected = 'unknown' }
    ) {
        $tree = Get-CollectorTree -Name 'rs-recovery-point.json'
        $tree['properties']['recoveryPointType'] = $Word
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        (Get-RecoveryPointInfo -Context $script:Context -Request (New-Request -Member @{ Kind = 'recovery-services' })).Consistency | Should -BeExactly $Expected
    }

    It 'reads recoveryPointTimeInUTC when the point has no recoveryPointTime (the member of an Azure Workload point)' {
        $tree = Get-CollectorTree -Name 'rs-recovery-point.json'
        [void]$tree['properties'].Remove('recoveryPointTime')
        $tree['properties']['recoveryPointTimeInUTC'] = '2026-11-03T14:09:19.4822901Z'
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (New-Request -Member @{ Kind = 'recovery-services' })
        $info.Found | Should -BeTrue
        $info.CreatedAt.Ticks | Should -Be ([datetimeoffset]::new(2026, 11, 3, 14, 9, 19, [timespan]::Zero).Ticks + 4822901)
        @($info.FieldsRead) | Should -Contain 'recoveryPointTimeInUTC'
    }

    It 'prefers recoveryPointTime to recoveryPointTimeInUTC when both are there' {
        $tree = Get-CollectorTree -Name 'rs-recovery-point.json'
        $tree['properties']['recoveryPointTimeInUTC'] = '2026-01-01T00:00:00.0000000Z'
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        (Get-RecoveryPointInfo -Context $script:Context -Request (New-Request -Member @{ Kind = 'recovery-services' })).CreatedAt.Year | Should -Be 2026
        (Get-RecoveryPointInfo -Context $script:Context -Request (New-Request -Member @{ Kind = 'recovery-services' })).CreatedAt.Month | Should -Be 11
    }

    It 'leaves the creation time out when the point has no readable time, and never guesses' -ForEach @(
        @{ Value = 'earlier' }
        @{ Value = '2026-11-03T14:09:19.12345678Z' }
        @{ Value = 7 }
        @{ Value = $null }
    ) {
        $tree = Get-CollectorTree -Name 'rs-recovery-point.json'
        $tree['properties']['recoveryPointTime'] = $Value
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (New-Request -Member @{ Kind = 'recovery-services' })
        $info.Found | Should -BeTrue
        $info.CreatedAt | Should -BeNullOrEmpty
    }

    It 'records tier words that look like words of the API, once each, and drops the rest' {
        $tree = Get-CollectorTree -Name 'rs-recovery-point.json'
        $tree['properties']['recoveryPointTierDetails'] = @(@{ type = 'InstantRP'; status = 'Valid' }, @{ type = 'InstantRP'; status = 'Valid' }, @{ type = 'vm-contoso name'; status = 'Valid' }, @{ type = 7; status = 'x' }, @{ status = 'Valid' })
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (ConvertTo-CollectorJson -InputObject $tree)
        @((Get-RecoveryPointInfo -Context $script:Context -Request (New-Request -Member @{ Kind = 'recovery-services' })).Tier) | Should -Be @('InstantRP')
    }

    It 'reports not found, with no call, when the recovery point id is no Recovery Services point: <Case>' -ForEach @(
        @{ Case = 'absent'; Id = $null }
        @{ Case = 'a vault id'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv-contoso' }
        @{ Case = 'a Data Protection point'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.DataProtection/backupVaults/bv/backupInstances/bi/recoveryPoints/r1' }
        @{ Case = 'an id with a parenthesis'; Id = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-contoso/providers/Microsoft.RecoveryServices/vaults/rsv/backupFabrics/Azure/protectionContainers/c/protectedItems/i/recoveryPoints/r(1)' }
    ) {
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (New-Request -Member @{ Kind = 'recovery-services'; RecoveryPointId = $Id })
        $info.Found | Should -BeFalse
        $script:Fake.Calls | Should -HaveCount 0
    }

    It 'lets a 403 through and records another failure as tokens' {
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Status 403 -Code 'AuthorizationFailed'
        $record = $null
        try { [void](Get-RecoveryPointInfo -Context $script:Context -Request (New-Request -Member @{ Kind = 'recovery-services' })) } catch { $record = $_ }
        $record.Exception.StatusCode | Should -Be 403
        $script:Fake = New-CollectorFake
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Status 500 -Code 'InternalServerError'
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (New-Request -Member @{ Kind = 'recovery-services' })
        $info.Found | Should -BeFalse
        $info.Failure.StatusCode | Should -BeExactly '500'
        $info.Reads | Should -Be 0
    }

    It 'reads the observed point with the time as <Title>' -ForEach $script:TimeFormCase {
        Add-CollectorRoute -Fake $script:Fake -Path '/recoveryPoints/[^/]+$' -Json (Get-CollectorFixtureText -Name 'rs-recovery-point.json') -Form $Form
        $info = Get-RecoveryPointInfo -Context $script:Context -Request (New-Request -Member @{ Kind = 'recovery-services' })
        if ($Form -ceq 'unspecified') { $info.CreatedAt | Should -BeNullOrEmpty }
        else { $info.CreatedAt.Ticks | Should -Be ([datetimeoffset]::new(2026, 11, 3, 14, 9, 19, [timespan]::Zero).Ticks + 4822901) }
    }
}
