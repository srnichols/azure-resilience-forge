#Requires -Version 7.4

# The fixtures of the collectors and the fake of Invoke-ScanAzRest: every fixture is labelled observed-shape, documented or derived, with the page or the fixture it rests on; the redaction check refuses a GUID, a host and a URL and
# lets the one all-zero subscription id stand; and the fake that every collector test uses behaves as the wrapper does. No test here says that a collector was validated live.

BeforeDiscovery {
    $script:FixtureName = @(
        'rs-job-backup.json', 'rs-recovery-point.json', 'rs-jobs-empty.json', 'asr-replicated-items-empty.json', 'rs-job-restore-completed.json', 'rs-jobs-restore-list.json',
        'dp-job-restore.json', 'dp-jobs-page1.json', 'dp-jobs-page2.json', 'dp-recovery-points.json', 'asr-job.json', 'asr-jobs.json', 'asr-replicated-items.json'
    ) | ForEach-Object { @{ Name = $_ } }
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'RecoveryCollectorsTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')
    $script:Import = Import-CollectorModule
    $script:RepoRoot = Get-CollectorRepoRoot
    $script:FixtureDir = Join-Path $script:RepoRoot 'tests' 'scoring' 'fixtures' 'collectors'
    $script:Labels = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'labels.json'))) -Depth 20 -AsHashtable
    $script:Context = [pscustomobject]@{ DeadlineUtc = [datetime]::UtcNow.AddMinutes(5) }

}

AfterAll {
    Remove-CollectorModule -State $script:Import
}

Describe 'the fixtures of the collectors: labels.json (the labels observed-shape, documented and derived)' {

    It 'lists every fixture of the folder, and the folder holds nothing else but labels.json' {
        $files = @(Get-ChildItem -LiteralPath $script:FixtureDir -File | ForEach-Object { $_.Name } | Where-Object { $_ -cne 'labels.json' } | Sort-Object)
        $listed = @($script:Labels['fixtures'].Keys | Sort-Object)
        $files | Should -Be $listed
        $files.Count | Should -BeGreaterOrEqual 13
    }

    It 'allows exactly the three labels' {
        @($script:Labels['labels'] | Sort-Object) | Should -Be @('derived', 'documented', 'observed-shape')
    }

    It 'labels <Name> with one of the three labels and names its source' -ForEach $script:FixtureName {
        $entry = $script:Labels['fixtures'][$Name]
        $entry | Should -Not -BeNullOrEmpty
        $entry['label'] | Should -BeIn @('observed-shape', 'documented', 'derived')
        [string]$entry['how'] | Should -Not -BeNullOrEmpty
        switch ($entry['label']) {
            'observed-shape' {
                $entry.ContainsKey('source') | Should -BeFalse -Because 'the recording that an observed-shape fixture follows is not part of this repository, so the entry names no file'
                $entry.ContainsKey('sha256') | Should -BeFalse -Because 'the file is written by hand and is no copy of a recording'
            }
            'derived' {
                Test-Path -LiteralPath (Join-Path $script:FixtureDir ([string]$entry['source'])) -PathType Leaf | Should -BeTrue -Because 'a derived fixture names the fixture it derives from'
                [string]$entry['source'] | Should -Not -Be $Name
            }
            'documented' {
                [string]$entry['page'] | Should -Match '^Learn: '
                [string]$entry['read'] | Should -Match '^20[0-9]{2}-[0-9]{2}-[0-9]{2}'
            }
        }
    }

    It 'keeps every label of a fixture that is not in labels.json out of the folder: a made-up folder with an unlisted file, a label that is none and a missing source is refused' {
        $problems = {
            param([string]$Folder, [hashtable]$Table)
            $found = [System.Collections.Generic.List[string]]::new()
            foreach ($file in @(Get-ChildItem -LiteralPath $Folder -File | Where-Object { $_.Name -cne 'labels.json' })) {
                if (-not $Table['fixtures'].ContainsKey($file.Name)) { $found.Add("$($file.Name) is not in labels.json"); continue }
                $entry = $Table['fixtures'][$file.Name]
                if ($entry['label'] -cnotin $Table['labels']) { $found.Add("$($file.Name) has a label that is none of the three") }
                if ([string]::IsNullOrEmpty([string]$entry['source']) -and [string]::IsNullOrEmpty([string]$entry['page'])) { $found.Add("$($file.Name) names no source") }
            }
            $found.ToArray()
        }
        $folder = Join-Path $TestDrive 'labels-proof'
        [void](New-Item -ItemType Directory -Path $folder -Force)
        [System.IO.File]::WriteAllText((Join-Path $folder 'listed.json'), '{}')
        [System.IO.File]::WriteAllText((Join-Path $folder 'unlisted.json'), '{}')
        [System.IO.File]::WriteAllText((Join-Path $folder 'badlabel.json'), '{}')
        [System.IO.File]::WriteAllText((Join-Path $folder 'nosource.json'), '{}')
        $table = @{
            labels   = @('observed-shape', 'documented', 'derived')
            fixtures = @{
                'listed.json'   = @{ label = 'documented'; page = 'Learn: a page'; source = '' }
                'badlabel.json' = @{ label = 'invented'; page = 'Learn: a page'; source = '' }
                'nosource.json' = @{ label = 'derived'; page = ''; source = '' }
            }
        }
        $found = @(& $problems $folder $table)
        $found | Should -Contain 'unlisted.json is not in labels.json'
        $found | Should -Contain 'badlabel.json has a label that is none of the three'
        $found | Should -Contain 'nosource.json names no source'
        $found | Should -HaveCount 3
    }
}

Describe 'the redaction of the fixtures: the one all-zero GUID that stands alone is the only exemption' {

    It 'finds no GUID, address, host, email, URL or secret in <Name>' -ForEach $script:FixtureName {
        @(Get-CollectorFixtureLeakClass -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name)))) | Should -HaveCount 0
    }

    It 'finds nothing in labels.json either' {
        @(Get-CollectorFixtureLeakClass -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'labels.json')))) | Should -HaveCount 0
    }

    It 'lets the all-zero subscription id stand and still refuses <Title>' -ForEach @(
        @{ Title = 'a GUID of another value'; Text = '{"id":"/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg"}'; Class = 'GUID' }
        @{ Title = 'a GUID that holds the all-zero one inside it'; Text = '{"id":"00000000-0000-0000-0000-0000000000001"}'; Class = 'GUID' }
        @{ Title = 'a GUID that starts with the all-zero one'; Text = '{"id":"00000000-0000-0000-0000-000000000000-1"}'; Class = 'GUID' }
        @{ Title = 'a host'; Text = '{"host":"vault.windows.net"}'; Class = 'Azure or Microsoft host' }
        @{ Title = 'a URL'; Text = '{"link":"https://example.org/x?api-version=2026-07-01"}'; Class = 'URL' }
        @{ Title = 'an IPv4 address'; Text = '{"ip":"192.0.2.3"}'; Class = 'IPv4 address' }
        @{ Title = 'an email address'; Text = '{"mail":"a@example.org"}'; Class = 'email address' }
    ) {
        @(Get-CollectorFixtureLeakClass -Text '{"id":"/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg"}') | Should -HaveCount 0
        @(Get-CollectorFixtureLeakClass -Text $Text) | Should -Contain $Class
    }
}

Describe 'the fixtures as the wrapper hands them over: placeholders expanded, one object per call' {

    It 'turns every placeholder of <Name> into a concrete invented value and leaves no angle bracket' -ForEach $script:FixtureName {
        $text = Get-CollectorFixtureText -Name $Name
        $text | Should -Not -Match '<(guid|name|host)-[0-9]+>'
        { ConvertFrom-Json -InputObject $text -Depth 30 } | Should -Not -Throw
    }

    It 'gives the one subscription of the fixtures as the all-zero id, and the same name for the same placeholder everywhere' {
        Expand-CollectorText -Text '<guid-1>' | Should -BeExactly '00000000-0000-0000-0000-000000000000'
        Expand-CollectorText -Text '<name-11>-<name-11>' | Should -BeExactly 'vm-contoso-vm-contoso'
        Expand-CollectorText -Text '<name-99>' | Should -BeExactly 'res-99'
        Expand-CollectorText -Text '<guid-34>' | Should -MatchExactly '^[0-9a-f]{8}-0000-4000-8000-[0-9a-f]{12}$'
        Expand-CollectorText -Text '<name-11>' -Name @{ 11 = 'canary-one' } | Should -BeExactly 'canary-one'
        Expand-CollectorText -Text 'https://<host-1>/x' | Should -BeExactly 'https://arm.example.invalid/x'
    }

    It 'reads the times of a fixture as [datetime] values, as ConvertFrom-Json does, and a new object on every call' {
        $first = Get-CollectorFixture -Name 'rs-job-restore-completed.json'
        $second = Get-CollectorFixture -Name 'rs-job-restore-completed.json'
        $first.properties.startTime | Should -BeOfType [datetime]
        $first | Should -Not -BeExactly $second
        $first.properties.operation | Should -BeExactly 'Restore'
    }
}

Describe 'the fake of Invoke-ScanAzRest behaves as the wrapper does' {

    BeforeEach {
        $script:Fake = New-CollectorFake
        Mock Invoke-ScanAzRest -ModuleName RecoveryCollectors -MockWith { Set-StrictMode -Off; Invoke-CollectorFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
    }

    It 'answers with ConvertFrom-Json of the text of the route, so that an ISO 8601 time arrives as a [datetime]' {
        Add-CollectorRoute -Fake $script:Fake -Path '/a/b$' -Json '{"t":"2026-11-03T15:30:05.1234567Z","n":1,"s":"text"}'
        $answer = InModuleScope RecoveryCollectors { Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri '/a/b?api-version=2026-10-01' }
        $answer.t | Should -BeOfType [datetime]
        $answer.t.Kind | Should -BeIn @([System.DateTimeKind]::Utc, [System.DateTimeKind]::Local)
        $answer.n | Should -BeOfType [long]
        $script:Fake.Calls | Should -HaveCount 1
        $script:Fake.Calls[0].Path | Should -BeExactly '/a/b'
        $script:Fake.Calls[0].Query | Should -BeExactly 'api-version=2026-10-01'
    }

    It 'gives the time of an answer as <Form> when the route says so' -ForEach @(
        @{ Form = 'text'; Type = [string] }
        @{ Form = 'local'; Type = [datetime] }
        @{ Form = 'unspecified'; Type = [datetime] }
    ) {
        Add-CollectorRoute -Fake $script:Fake -Path '/a' -Json '{"t":"2026-11-03T15:30:05.1234567Z","list":[{"u":"2026-11-03T15:30:06Z"}]}' -Form $Form
        $answer = InModuleScope RecoveryCollectors { Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri '/a?api-version=2026-10-01' }
        $answer.t | Should -BeOfType $Type
        @($answer.list)[0].u | Should -BeOfType $Type
        if ($Form -ceq 'local') { $answer.t.Kind | Should -Be ([System.DateTimeKind]::Local) }
        if ($Form -ceq 'unspecified') { $answer.t.Kind | Should -Be ([System.DateTimeKind]::Unspecified) }
        if ($Form -ceq 'text') { $answer.t | Should -BeExactly '2026-11-03T15:30:05.1234567Z' }
    }

    It 'refuses a -Uri that holds <Character> before it answers, as the wrapper does' -ForEach @(
        @{ Character = 'an ampersand'; Uri = '/a?api-version=1&b=2' }
        @{ Character = 'a percent sign'; Uri = '/a%20b?api-version=1' }
        @{ Character = 'a caret'; Uri = '/a^b?api-version=1' }
        @{ Character = 'a vertical bar'; Uri = '/a|b?api-version=1' }
        @{ Character = 'a less-than sign'; Uri = '/a<b?api-version=1' }
        @{ Character = 'a greater-than sign'; Uri = '/a>b?api-version=1' }
        @{ Character = 'an opening parenthesis'; Uri = '/a(b?api-version=1' }
        @{ Character = 'a closing parenthesis'; Uri = '/a)b?api-version=1' }
        @{ Character = 'a double quote'; Uri = '/a"b?api-version=1' }
        @{ Character = 'a line feed'; Uri = "/a`nb?api-version=1" }
    ) {
        Add-CollectorRoute -Fake $script:Fake -Path '/a'
        $record = $null
        try { [void](InModuleScope RecoveryCollectors -Parameters @{ Uri = $Uri } { param($Uri) Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri $Uri }) }
        catch { $record = $_ }
        $record.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestRefused'
    }

    It 'throws, like a default mock, for a call that no route answers, and still records it' {
        Add-CollectorRoute -Fake $script:Fake -Path '/known'
        { InModuleScope RecoveryCollectors { Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri '/unknown?api-version=1' } } | Should -Throw -ExpectedMessage '*no route*'
        $script:Fake.Calls | Should -HaveCount 1
    }

    It 'matches the -UriParameter of a route: a required name and value, or none at all' {
        Add-CollectorRoute -Fake $script:Fake -Path '/list' -Parameter @{ '$filter' = "^operation eq 'Restore'$" } -Json '{"v":"filtered"}'
        Add-CollectorRoute -Fake $script:Fake -Path '/list' -Parameter 'none' -Json '{"v":"plain"}'
        $filtered = InModuleScope RecoveryCollectors { Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri '/list?api-version=1' -UriParameter @{ '$filter' = "operation eq 'Restore'" } }
        $plain = InModuleScope RecoveryCollectors { Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri '/list?api-version=1' }
        $filtered.v | Should -BeExactly 'filtered'
        $plain.v | Should -BeExactly 'plain'
        $script:Fake.Calls[0].Parameter['$filter'] | Should -BeExactly "operation eq 'Restore'"
        $script:Fake.Calls[0].Bound | Should -Be @('Context', 'Uri', 'UriParameter')
        $script:Fake.Calls[1].Bound | Should -Be @('Context', 'Uri')
    }

    It 'answers a route a limited number of times, then the next route' {
        Add-CollectorRoute -Fake $script:Fake -Path '/p' -Json '{"v":1}' -Times 1
        Add-CollectorRoute -Fake $script:Fake -Path '/p' -Json '{"v":2}'
        $values = @(1..3 | ForEach-Object { (InModuleScope RecoveryCollectors { Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri '/p?api-version=1' }).v })
        $values | Should -Be @(1, 2, 2)
    }

    It 'raises a failure as the real [ScanAzRestFailed] inside an ErrorRecord with the id ScanAzRestFailed, with the status and the code' {
        Add-CollectorRoute -Fake $script:Fake -Path '/denied' -Status 403 -Code 'AuthorizationFailed'
        $record = $null
        try { [void](InModuleScope RecoveryCollectors { Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri '/denied?api-version=1' }) }
        catch { $record = $_ }
        $record.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        $record.Exception | Should -BeOfType 'ScanAzRestFailed'
        $record.Exception.StatusCode | Should -Be 403
        $record.Exception.ServiceErrorCode | Should -BeExactly 'AuthorizationFailed'
    }

    It 'raises the deadline as the real [ScanDeadlineExceeded] with the id ScanDeadlineExceeded' {
        Add-CollectorRoute -Fake $script:Fake -Path '/late' -Deadline
        $record = $null
        try { [void](InModuleScope RecoveryCollectors { Invoke-ScanAzRest -Context ([pscustomobject]@{}) -Uri '/late?api-version=1' }) }
        catch { $record = $_ }
        $record.FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        $record.Exception | Should -BeOfType 'ScanDeadlineExceeded'
    }
}
