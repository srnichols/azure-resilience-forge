#Requires -Version 7.4

# The fixtures of the signals and the fakes that every test of the signals uses: every fixture is labelled documented, derived or observed-shape,
# with the basis it rests on; the redaction check refuses a GUID, a host and a URL and lets the one all-zero subscription id stand; the fake of Invoke-ScanAzRest behaves as the wrapper does; and the
# stand-in for az lets the REAL wrapper run, so that what the real parser makes of an error text is seen. No test here says that a module was validated live: no answer of Advisor, of the secure
# scores or of the benchmark file was ever read by a signal module, and every value of every fixture is invented.

BeforeDiscovery {
    $script:FixtureName = @(
        'advisor-page1.json', 'advisor-page2.json', 'advisor-empty.json', 'advisor-no-value.json', 'advisor-edge-items.json',
        'securescore-list.json', 'securescore-percentage-contradicts.json', 'securescore-no-ascscore.json', 'securescore-max-zero.json',
        'role-failure.json', 'wara-valid.json', 'wara-all-not-assessed.json', 'wara-unknown-status.json', 'wara-wrong-schema.json', 'wara-empty-items.json'
    ) | ForEach-Object { @{ Name = $_ } }
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreSignalsTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')
    $script:Import = Import-SignalModule -Orchestrator -LibraryOnly
    $script:RepoRoot = Get-SignalRepoRoot
    $script:FixtureDir = Get-SignalFixtureFolder
    $script:Labels = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'labels.json'))) -Depth 20 -AsHashtable
    $script:Zero = '00000000-0000-0000-0000-000000000000'
}

AfterAll {
    Remove-SignalModule -State $script:Import
}

Describe 'the fixtures of the signals: labels.json (the labels documented, derived and observed-shape)' {

    It 'lists every fixture of the folder, and the folder holds nothing else but labels.json' {
        $files = @(Get-ChildItem -LiteralPath $script:FixtureDir -File | ForEach-Object { $_.Name } | Where-Object { $_ -cne 'labels.json' } | Sort-Object)
        $listed = @($script:Labels['fixtures'].Keys | Sort-Object)
        $files | Should -Be $listed
        $files.Count | Should -BeGreaterOrEqual 15
    }

    It 'allows exactly the three labels, and the bare word observed is none of them (no signal module was run against a live answer)' {
        @($script:Labels['labels'] | Sort-Object) | Should -Be @('derived', 'documented', 'observed-shape')
        @($script:Labels['labels']) | Should -Not -Contain 'observed'
        $script:SignalFixtureLabel | Should -Be @('documented', 'derived', 'observed-shape')
    }

    It 'labels <Name> with one of the three labels and gives its basis' -ForEach $script:FixtureName {
        $entry = $script:Labels['fixtures'][$Name]
        $entry | Should -Not -BeNullOrEmpty
        $entry['label'] | Should -BeIn @('documented', 'derived', 'observed-shape')
        [string]$entry['basis'] | Should -Not -BeNullOrEmpty
        ([string]$entry['basis']).Length | Should -BeGreaterThan 20
    }

    It 'labels the files that follow the shape of a live answer as observed-shape, and the files of the Well-Architected format as derived' {
        foreach ($name in 'advisor-page1.json', 'advisor-page2.json', 'securescore-list.json') { $script:Labels['fixtures'][$name]['label'] | Should -BeExactly 'observed-shape' }
        foreach ($name in $script:Labels['fixtures'].Keys) {
            if ($name.StartsWith('wara-', [System.StringComparison]::Ordinal)) { $script:Labels['fixtures'][$name]['label'] | Should -BeExactly 'derived' }
        }
        $script:Labels['fixtures']['role-failure.json']['label'] | Should -BeExactly 'documented'
    }

    It 'says in its provenance that every value is synthetic and that the shapes were read once, read-only, on the two days of the reads, and that the role Reader was not observed' {
        $provenance = [string]$script:Labels['provenance']
        $provenance | Should -Match 'synthetic'
        $provenance | Should -Match 'read-only'
        $provenance | Should -Match '2026-11-11 and 2026-11-12'
        $provenance | Should -Match 'No fixture holds a value that a live answer held'
        $provenance | Should -Match 'Reader'
    }

    It 'keeps every file that is not in labels.json out of the folder: a made-up folder with an unlisted file, a label that is none, a bare observed and a missing basis is refused' {
        $problems = {
            param([string]$Folder, [hashtable]$Table)
            $found = [System.Collections.Generic.List[string]]::new()
            foreach ($file in @(Get-ChildItem -LiteralPath $Folder -File | Where-Object { $_.Name -cne 'labels.json' })) {
                if (-not $Table['fixtures'].ContainsKey($file.Name)) { $found.Add("$($file.Name) is not in labels.json"); continue }
                $entry = $Table['fixtures'][$file.Name]
                if ($entry['label'] -cnotin $Table['labels']) { $found.Add("$($file.Name) has a label that is none of the three") }
                if ([string]::IsNullOrEmpty([string]$entry['basis'])) { $found.Add("$($file.Name) names no basis") }
            }
            $found.ToArray()
        }
        $folder = Join-Path $TestDrive 'labels-proof'
        [void](New-Item -ItemType Directory -Path $folder -Force)
        foreach ($name in 'listed.json', 'unlisted.json', 'badlabel.json', 'observed.json', 'nobasis.json') { [System.IO.File]::WriteAllText((Join-Path $folder $name), '{}') }
        $table = @{
            labels   = @('documented', 'derived', 'observed-shape')
            fixtures = @{
                'listed.json'   = @{ label = 'documented'; basis = 'a page' }
                'badlabel.json' = @{ label = 'invented'; basis = 'a page' }
                'observed.json' = @{ label = 'observed'; basis = 'a page' }
                'nobasis.json'  = @{ label = 'derived'; basis = '' }
            }
        }
        $found = @(& $problems $folder $table)
        $found | Should -Contain 'unlisted.json is not in labels.json'
        $found | Should -Contain 'badlabel.json has a label that is none of the three'
        $found | Should -Contain 'observed.json has a label that is none of the three'
        $found | Should -Contain 'nobasis.json names no basis'
        $found | Should -HaveCount 4
    }
}

Describe 'the redaction of the fixtures: the one all-zero GUID that stands alone is the only exemption' {

    It 'finds no GUID, address, host, email, URL or secret in <Name>' -ForEach $script:FixtureName {
        @(Get-SignalFixtureLeakClass -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir $Name)))) | Should -HaveCount 0
    }

    It 'finds nothing in labels.json either' {
        @(Get-SignalFixtureLeakClass -Text ([System.IO.File]::ReadAllText((Join-Path $script:FixtureDir 'labels.json')))) | Should -HaveCount 0
    }

    It 'lets the all-zero subscription id stand and still refuses <Title>' -ForEach @(
        @{ Title = 'a GUID of another value'; Text = '{"id":"/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg"}'; Class = 'GUID' }
        @{ Title = 'a GUID that holds the all-zero one inside it'; Text = '{"id":"00000000-0000-0000-0000-0000000000001"}'; Class = 'GUID' }
        @{ Title = 'a GUID that starts with the all-zero one'; Text = '{"id":"00000000-0000-0000-0000-000000000000-1"}'; Class = 'GUID' }
        @{ Title = 'a host'; Text = '{"host":"vault.windows.net"}'; Class = 'Azure or Microsoft host' }
        @{ Title = 'a URL'; Text = '{"link":"https://example.org/x?api-version=2025-01-01"}'; Class = 'URL' }
        @{ Title = 'an IPv4 address'; Text = '{"ip":"192.0.2.3"}'; Class = 'IPv4 address' }
        @{ Title = 'an email address'; Text = '{"mail":"a@example.org"}'; Class = 'email address' }
    ) {
        @(Get-SignalFixtureLeakClass -Text '{"id":"/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg"}') | Should -HaveCount 0
        @(Get-SignalFixtureLeakClass -Text $Text) | Should -Contain $Class
    }

    It 'finds a name that it is told to look for, in any letter case, and no placeholder' {
        @(Get-SignalFixtureLeakClass -Text '{"name":"VM-Planted-01"}' -KnownName @('vm-planted-01')) | Should -Contain 'known name'
        @(Get-SignalFixtureLeakClass -Text '{"name":"<name-31>"}' -KnownName @('vm-planted-01')) | Should -HaveCount 0
    }

    It 'builds a canary that is unique, short and holds no letter-and-digit run of a secret shape' {
        $first = Get-SignalCanaryName -Prefix 'vm-'
        $second = Get-SignalCanaryName -Prefix 'vm-'
        $first | Should -Not -BeExactly $second
        $first | Should -Match '\Avm-zq[a-fk]{6}\z'
        $first.Length | Should -BeLessThan 16
        @(Get-SignalFixtureLeakClass -Text "{""name"":""$first""}") | Should -HaveCount 0
    }
}

Describe 'the fixtures as the wrapper hands them over: placeholders expanded, one object per call' {

    It 'turns every placeholder of <Name> into a concrete invented value and leaves no angle bracket' -ForEach $script:FixtureName {
        $text = Get-SignalFixtureText -Name $Name
        $text | Should -Not -Match '<(guid|name|host)-[0-9]+>'
        { ConvertFrom-Json -InputObject $text -Depth 30 } | Should -Not -Throw
    }

    It 'gives the one subscription of the fixtures as the all-zero id, and the same name for the same placeholder everywhere' {
        Expand-SignalText -Text '<guid-1>' | Should -BeExactly '00000000-0000-0000-0000-000000000000'
        Expand-SignalText -Text '<name-31>-<name-31>' | Should -BeExactly 'vm-synthetic-01-vm-synthetic-01'
        Expand-SignalText -Text '<guid-21>' | Should -BeExactly ('{0:x8}-0000-4000-8000-{0:x12}' -f 21)
        Expand-SignalText -Text '<name-77>' | Should -BeExactly 'res-77'
        Expand-SignalText -Text '<host-1>' | Should -BeExactly 'arm.example.invalid'
    }

    It 'lets a test plant its own name for a placeholder, and only for that one' {
        $text = Expand-SignalText -Text '<name-31> and <name-32>' -Name @{ 31 = 'vm-planted' }
        $text | Should -BeExactly 'vm-planted and vnet-synthetic-01'
    }

    It 'gives the first page of the Advisor list as an object with a value array of three items and an absolute next link of the reserved zone' {
        $page = Get-SignalFixture -Name 'advisor-page1.json'
        $page.value | Should -HaveCount 3
        $page.nextLink | Should -BeExactly 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01&$skiptoken=res-90'
    }

    It 'gives the last page of the list with no next link, and the empty list with an empty value array' {
        $page = Get-SignalFixture -Name 'advisor-page2.json'
        $page.value | Should -HaveCount 3
        $page.PSObject.Properties.Name | Should -Not -Contain 'nextLink'
        $empty = Get-SignalFixture -Name 'advisor-empty.json'
        $empty.value -is [System.Array] | Should -BeTrue
        @($empty.value) | Should -HaveCount 0
    }

    It 'holds in the first item of the first page the members of the observed shape: category, impact, impactedField (a type), impactedValue (a name), lastUpdated, shortDescription.problem and the resource id' {
        $item = (Get-SignalFixture -Name 'advisor-page1.json').value[0]
        $item.type | Should -BeExactly 'Microsoft.Advisor/recommendations'
        $item.properties.category | Should -BeExactly 'HighAvailability'
        $item.properties.impact | Should -BeExactly 'High'
        $item.properties.impactedField | Should -BeExactly 'Microsoft.Compute/virtualMachines'
        $item.properties.impactedValue | Should -BeExactly 'vm-synthetic-01'
        $item.properties.shortDescription.problem | Should -BeOfType [string]
        $item.properties.shortDescription.solution | Should -BeOfType [string]
        $item.properties.resourceMetadata.resourceId | Should -Match '\A/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/'
        $item.properties.extendedProperties.PSObject.Properties.Name | Should -Contain 'recommendationSubCategory'
    }

    It 'hands lastUpdated over as a [datetime], which is what ConvertFrom-Json makes of the text, so a module never meets the text of a time' {
        $item = (Get-SignalFixture -Name 'advisor-page1.json').value[0]
        $item.properties.lastUpdated | Should -BeOfType [datetime]
    }

    It 'has in the first Advisor page one item of each impact word that the module maps (High, Medium and Low), in mixed letter case for the type field of one of them' {
        $items = @((Get-SignalFixture -Name 'advisor-page1.json').value)
        @($items | ForEach-Object { $_.properties.impact }) | Should -Be @('High', 'Medium', 'Low')
        $items[1].properties.impactedField | Should -BeExactly 'MICROSOFT.NETWORK/VIRTUALNETWORKS'
    }

    It 'has in the last Advisor page one item of another category and one with an empty impactedField' {
        $items = @((Get-SignalFixture -Name 'advisor-page2.json').value)
        @($items | ForEach-Object { $_.properties.category }) | Should -Be @('HighAvailability', 'HighAvailability', 'Security')
        $items[1].properties.impactedField | Should -BeExactly ''
    }

    It 'has in the edge fixture two items that are no object, one with no properties and one with no category, and the planted name in every item that has properties' {
        $items = @((Get-SignalFixture -Name 'advisor-edge-items.json').value)
        $items | Should -HaveCount 12
        $items[0] | Should -BeOfType [string]
        $items[1] | Should -BeOfType [long]
        $items[2].PSObject.Properties.Name | Should -Not -Contain 'properties'
        $items[3].properties.PSObject.Properties.Name | Should -Not -Contain 'category'
        foreach ($item in ($items | Select-Object -Skip 3)) { $item.properties.impactedValue | Should -BeExactly 'res-synthetic-37' }
    }

    It 'has no value array in the Advisor body that has none' {
        $body = Get-SignalFixture -Name 'advisor-no-value.json'
        $body.PSObject.Properties.Name | Should -Not -Contain 'value'
    }

    It 'gives the secure score list as one item named ascScore with a percentage that is a fraction of the two numbers, and the contradicting file with a fraction that is not' {
        $item = (Get-SignalFixture -Name 'securescore-list.json').value[0]
        $item.name | Should -BeExactly 'ascScore'
        $item.type | Should -BeExactly 'Microsoft.Security/secureScores'
        $item.properties.score.current | Should -Be 21.3
        $item.properties.score.max | Should -Be 40
        [math]::Abs($item.properties.score.percentage - ($item.properties.score.current / $item.properties.score.max)) | Should -BeLessThan 0.001
        $other = (Get-SignalFixture -Name 'securescore-percentage-contradicts.json').value[0]
        $other.properties.score.current | Should -Be 21.3
        $other.properties.score.max | Should -Be 40
        [math]::Abs($other.properties.score.percentage - ($other.properties.score.current / $other.properties.score.max)) | Should -BeGreaterThan 0.3
    }

    It 'gives the other two secure score files as a list with no ascScore and as an item with a maximum of zero' {
        (Get-SignalFixture -Name 'securescore-no-ascscore.json').value[0].name | Should -Not -BeExactly 'ascScore'
        $zero = (Get-SignalFixture -Name 'securescore-max-zero.json').value[0]
        $zero.name | Should -BeExactly 'ascScore'
        $zero.properties.score.max | Should -Be 0
    }

    It 'describes the authorization failure as status 403 and the code AuthorizationFailed, and nothing else' {
        $failure = Get-SignalFixture -Name 'role-failure.json'
        $failure.status | Should -Be 403
        $failure.code | Should -BeExactly 'AuthorizationFailed'
        @($failure.PSObject.Properties.Name) | Should -Be @('status', 'code')
    }

    It 'gives the benchmark file with five items of the three statuses and the three impact words, an instant as a [datetime] and the format text exactly' {
        $file = Get-SignalFixture -Name 'wara-valid.json'
        $file.schema | Should -BeExactly 'forge-benchmark-summary/1'
        $file.assessedAt | Should -BeOfType [datetime]
        @($file.items | ForEach-Object { $_.status }) | Should -Be @('non-compliant', 'non-compliant', 'compliant', 'non-compliant', 'not-assessed')
        @($file.items | ForEach-Object { $_.impact }) | Should -Be @('high', 'medium', 'low', 'low', 'medium')
        $file.items[0].id | Should -Match '\A[0-9a-f]{8}-0000-4000-8000-[0-9a-f]{12}\z'
    }

    It 'gives the other benchmark files as an all-not-assessed file, one with an unknown status, one with another schema text and one with an empty items array' {
        @((Get-SignalFixture -Name 'wara-all-not-assessed.json').items | ForEach-Object { $_.status } | Select-Object -Unique) | Should -Be @('not-assessed')
        @((Get-SignalFixture -Name 'wara-unknown-status.json').items | ForEach-Object { $_.status }) | Should -Be @('non-compliant', 'maybe')
        (Get-SignalFixture -Name 'wara-wrong-schema.json').schema | Should -BeExactly 'forge-benchmark-summary/2'
        $empty = Get-SignalFixture -Name 'wara-empty-items.json'
        $empty.items -is [System.Array] | Should -BeTrue
        @($empty.items) | Should -HaveCount 0
    }

    It 'turns a fixture into a tree that keeps a time as the text that was written, and writes it back with the edit' {
        $tree = Get-SignalTree -Name 'wara-valid.json'
        $tree['assessedAt'] | Should -BeExactly '2026-10-28T09:30:00Z'
        $tree['items'][0]['status'] = 'compliant'
        $copy = Copy-SignalTree -Tree $tree
        $copy['items'][0]['status'] | Should -BeExactly 'compliant'
        $tree['items'][0]['status'] = 'non-compliant'
        $copy['items'][0]['status'] | Should -BeExactly 'compliant'
        (ConvertFrom-Json -InputObject (ConvertTo-SignalJson -InputObject $copy)).items[0].status | Should -BeExactly 'compliant'
    }
}

Describe 'the fake of Invoke-ScanAzRest behaves as the wrapper does' {

    BeforeEach {
        $script:Fake = New-SignalFake
    }

    It 'records the call with the path, the query, the parameter and the keys that were passed, and answers with ConvertFrom-Json of the text of the route' {
        Add-SignalRoute -Fake $script:Fake -Path '/recommendations$' -Json (Get-SignalFixtureText -Name 'advisor-page1.json')
        $uri = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01'
        $answer = Invoke-SignalFakeRest -Fake $script:Fake -Context ([pscustomobject]@{}) -Uri $uri -UriParameter @{ '$filter' = "Category eq 'HighAvailability'" }
        $answer.value | Should -HaveCount 3
        $answer.value[0].properties.lastUpdated | Should -BeOfType [datetime]
        $script:Fake.Calls | Should -HaveCount 1
        $call = $script:Fake.Calls[0]
        $call.Uri | Should -BeExactly $uri
        $call.Path | Should -BeExactly '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations'
        $call.Query | Should -BeExactly 'api-version=2025-01-01'
        $call.Parameter['$filter'] | Should -BeExactly "Category eq 'HighAvailability'"
        $call.Bound | Should -Be @('Context', 'Uri', 'UriParameter')
        $call.Method | Should -BeNullOrEmpty
    }

    It 'sees a method, a body, a header and a resource when a call passes them, so that a test can assert that none was passed (a positive control)' {
        Add-SignalRoute -Fake $script:Fake -Path '/x$' -Json '{}'
        [void](Invoke-SignalFakeRest -Fake $script:Fake -Context ([pscustomobject]@{}) -Uri '/x' -Method 'POST' -Body @{ a = 1 } -Headers @{ b = 'c' } -Resource 'https://example.invalid')
        $script:Fake.Calls[0].Bound | Should -Be @('Body', 'Context', 'Headers', 'Method', 'Resource', 'Uri')
        $script:Fake.Calls[0].Method | Should -BeExactly 'POST'
    }

    It 'refuses a -Uri that holds <Title>, as the wrapper does, with the typed error and no route used' -ForEach @(
        @{ Title = 'an ampersand'; Char = '&' }
        @{ Title = 'a percent sign'; Char = '%' }
        @{ Title = 'a caret'; Char = '^' }
        @{ Title = 'a vertical bar'; Char = '|' }
        @{ Title = 'a less-than sign'; Char = '<' }
        @{ Title = 'a greater-than sign'; Char = '>' }
        @{ Title = 'an opening parenthesis'; Char = '(' }
        @{ Title = 'a closing parenthesis'; Char = ')' }
        @{ Title = 'a double quote'; Char = '"' }
        @{ Title = 'a line feed'; Char = "`n" }
        @{ Title = 'a carriage return'; Char = "`r" }
    ) {
        Add-SignalRoute -Fake $script:Fake -Path '.' -Json '{}'
        $thrown = $null
        try { [void](Invoke-SignalFakeRest -Fake $script:Fake -Context ([pscustomobject]@{}) -Uri "/x?api-version=1${Char}y") }
        catch { $thrown = $_ }
        $thrown | Should -Not -BeNullOrEmpty
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestRefused'
        $thrown.Exception.GetType().Name | Should -BeExactly 'ScanAzRestRefused'
        $script:Fake.Calls | Should -HaveCount 1
    }

    It 'throws a message that names the path when no route matches, as the default mock that every filtered mock needs does' {
        Add-SignalRoute -Fake $script:Fake -Path '/known$' -Json '{}'
        { Invoke-SignalFakeRest -Fake $script:Fake -Context ([pscustomobject]@{}) -Uri '/other?api-version=1' } | Should -Throw '*/other*'
    }

    It 'uses the first route that matches, lets a route answer a limited number of times, and matches parameters by regular expression or by their absence' {
        Add-SignalRoute -Fake $script:Fake -Path '/list$' -Parameter @{ '$skiptoken' = '^res-90$' } -Json '{"page":2}'
        Add-SignalRoute -Fake $script:Fake -Path '/list$' -Parameter 'none' -Json '{"page":1}' -Times 1
        $context = [pscustomobject]@{}
        (Invoke-SignalFakeRest -Fake $script:Fake -Context $context -Uri '/list?api-version=1').page | Should -Be 1
        { Invoke-SignalFakeRest -Fake $script:Fake -Context $context -Uri '/list?api-version=1' } | Should -Throw
        (Invoke-SignalFakeRest -Fake $script:Fake -Context $context -Uri '/list?api-version=1' -UriParameter @{ '$skiptoken' = 'res-90' }).page | Should -Be 2
        { Invoke-SignalFakeRest -Fake $script:Fake -Context $context -Uri '/list?api-version=1' -UriParameter @{ '$skiptoken' = 'res-91' } } | Should -Throw
        { Invoke-SignalFakeRest -Fake $script:Fake -Context $context -Uri '/list?api-version=1' -UriParameter @{ '$other' = 'res-90' } } | Should -Throw
    }

    It 'fails with the real [ScanAzRestFailed] inside an ErrorRecord whose id is ScanAzRestFailed, with the status as an integer and the service code' {
        $failure = Get-SignalFixture -Name 'role-failure.json'
        Add-SignalRoute -Fake $script:Fake -Path '/x$' -Status $failure.status -Code $failure.code
        $thrown = $null
        try { [void](Invoke-SignalFakeRest -Fake $script:Fake -Context ([pscustomobject]@{}) -Uri '/x?api-version=1') }
        catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        $thrown.Exception | Should -BeOfType ([ScanAzRestFailed])
        $thrown.Exception.StatusCode | Should -BeOfType [int]
        $thrown.Exception.StatusCode | Should -Be 403
        $thrown.Exception.ServiceErrorCode | Should -BeExactly 'AuthorizationFailed'
    }

    It 'fails with the real [ScanDeadlineExceeded] when a route says so, and with a plain exception that is neither typed error when a route says plain' {
        Add-SignalRoute -Fake $script:Fake -Path '/deadline$' -Deadline
        Add-SignalRoute -Fake $script:Fake -Path '/plain$' -Plain
        $thrown = $null
        try { [void](Invoke-SignalFakeRest -Fake $script:Fake -Context ([pscustomobject]@{}) -Uri '/deadline?api-version=1') }
        catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ScanDeadlineExceeded'
        $thrown.Exception | Should -BeOfType ([ScanDeadlineExceeded])
        $plain = $null
        try { [void](Invoke-SignalFakeRest -Fake $script:Fake -Context ([pscustomobject]@{}) -Uri '/plain?api-version=1') }
        catch { $plain = $_ }
        $plain.Exception | Should -Not -BeOfType ([ScanAzRestFailed])
        $plain.Exception | Should -Not -BeOfType ([ScanDeadlineExceeded])
        $plain.Exception.Message | Should -Match 'az was called'
    }

    It 'keeps more than one of everything that a module limits or chooses among: two pages of one list, a list of 500 items and a failure on the second page' {
        Add-SignalRoute -Fake $script:Fake -Path '/list$' -Parameter 'none' -Json (Get-SignalFixtureText -Name 'advisor-page1.json')
        Add-SignalRoute -Fake $script:Fake -Path '/list$' -Parameter @{ '$skiptoken' = '^res-90$' } -Json (Get-SignalFixtureText -Name 'advisor-page2.json')
        Add-SignalRoute -Fake $script:Fake -Path '/list$' -Parameter @{ '$skiptoken' = '^bad$' } -Status 500 -Code 'InternalServerError'
        $context = [pscustomobject]@{}
        (Invoke-SignalFakeRest -Fake $script:Fake -Context $context -Uri '/list?api-version=1').value | Should -HaveCount 3
        (Invoke-SignalFakeRest -Fake $script:Fake -Context $context -Uri '/list?api-version=1' -UriParameter @{ '$skiptoken' = 'res-90' }).value | Should -HaveCount 3
        $thrown = $null
        try { [void](Invoke-SignalFakeRest -Fake $script:Fake -Context $context -Uri '/list?api-version=1' -UriParameter @{ '$skiptoken' = 'bad' }) }
        catch { $thrown = $_ }
        $thrown.Exception.StatusCode | Should -Be 500
        $script:Fake.Calls | Should -HaveCount 3
    }
}

Describe 'the stand-in for az lets the REAL Invoke-ScanAzRest run, so that a test sees what the real parser makes of an error text' {

    BeforeEach {
        $script:Stand = $null
        $script:Subscription = '/subscriptions/00000000-0000-0000-0000-000000000000'
        $script:Context = [pscustomobject]@{}
    }

    AfterEach {
        if ($null -ne $script:Stand) { Disable-SignalAzStandIn -State $script:Stand }
        $script:Stand = $null
    }

    It 'returns the parsed answer, and records a call that is a GET with the url, the parameters and no body, no header and no resource' {
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Json = (Get-SignalFixtureText -Name 'advisor-page1.json') })
        (Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
        $answer = Invoke-ScanAzRest -Context $script:Context -Uri "$script:Subscription/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01" -UriParameter @{ '$filter' = "Category eq 'HighAvailability'" }
        $answer.value | Should -HaveCount 3
        $calls = Get-SignalAzCall
        $calls | Should -HaveCount 1
        $calls[0].Method | Should -BeExactly 'get'
        $calls[0].Url | Should -BeExactly "$script:Subscription/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01"
        $calls[0].UriParameter['$filter'] | Should -BeExactly "Category eq 'HighAvailability'"
        @(Get-SignalCallProblem -Call $calls) | Should -HaveCount 0
    }

    It 'gives $null for an empty answer, as the wrapper does' {
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Json = '' })
        Invoke-ScanAzRest -Context $script:Context -Uri "$script:Subscription/providers/Microsoft.Security/secureScores?api-version=2020-01-01" | Should -BeNullOrEmpty
    }

    It 'raises the real [ScanAzRestFailed] with status 403 and the service code for an error line that says Forbidden' {
        $failure = Get-SignalFixture -Name 'role-failure.json'
        $line = 'ERROR: Forbidden({"error":{"code":"' + $failure.code + '","message":"redacted"}})'
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Error = $line })
        $thrown = $null
        try { [void](Invoke-ScanAzRest -Context $script:Context -Uri "$script:Subscription/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01") }
        catch { $thrown = $_ }
        $thrown.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
        $thrown.Exception | Should -BeOfType ([ScanAzRestFailed])
        $thrown.Exception.StatusCode | Should -BeOfType [int]
        $thrown.Exception.StatusCode | Should -Be 403
        $thrown.Exception.ServiceErrorCode | Should -BeExactly $failure.code
    }

    It 'raises the real [ScanAzRestFailed] with the status <Status> for the error line <Line>' -ForEach @(
        @{ Line = 'ERROR: Not Found({"error":{"code":"ResourceNotFound"}})'; Status = 404 }
        @{ Line = 'ERROR: Internal Server Error({"error":{"code":"InternalServerError"}})'; Status = 500 }
        @{ Line = 'ERROR: 429 Client Error'; Status = 429 }
        @{ Line = 'ERROR: something that names no status'; Status = $null }
    ) {
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Error = $Line })
        $thrown = $null
        try { [void](Invoke-ScanAzRest -Context $script:Context -Uri "$script:Subscription/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01") }
        catch { $thrown = $_ }
        $thrown.Exception | Should -BeOfType ([ScanAzRestFailed])
        $thrown.Exception.StatusCode | Should -Be $Status
    }

    It 'lets the stand-in throw a plain error that is neither typed error, as the stand-in of the stage-module framework kit does, and fails when it has no answer left' {
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Plain = $true })
        $plain = $null
        try { [void](Invoke-ScanAzRest -Context $script:Context -Uri "$script:Subscription/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01") }
        catch { $plain = $_ }
        $plain.Exception | Should -Not -BeOfType ([ScanAzRestFailed])
        $plain.Exception.Message | Should -Match 'az was called'
        $thrown = $null
        try { [void](Invoke-ScanAzRest -Context $script:Context -Uri "$script:Subscription/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01") }
        catch { $thrown = $_ }
        $thrown.Exception | Should -BeOfType ([ScanAzRestFailed])
    }

    It 'answers in the order of the calls and records every call, so that a list of two pages is two calls' {
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Json = (Get-SignalFixtureText -Name 'advisor-page1.json') }, @{ Json = (Get-SignalFixtureText -Name 'advisor-page2.json') })
        $first = Invoke-ScanAzRest -Context $script:Context -Uri "$script:Subscription/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01"
        $second = Invoke-ScanAzRest -Context $script:Context -Uri "$script:Subscription/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01" -UriParameter @{ '$skiptoken' = 'res-90' }
        $first.value[0].properties.impact | Should -BeExactly 'High'
        $second.value[0].properties.impact | Should -BeExactly 'High'
        $calls = Get-SignalAzCall
        $calls | Should -HaveCount 2
        $calls[0].UriParameter | Should -BeNullOrEmpty
        $calls[1].UriParameter['$skiptoken'] | Should -BeExactly 'res-90'
    }

    It 'gives the session back as it was: no function named az, no record, and a function named az that was there before is defined again with its text' {
        function global:az { 'an earlier stand-in' }
        try {
            $before = (Get-Item -LiteralPath 'Function:\az').Definition
            $state = Enable-SignalAzStandIn -Answer @()
            (Get-Item -LiteralPath 'Function:\az').Definition | Should -Not -BeExactly $before
            Disable-SignalAzStandIn -State $state
            (Get-Item -LiteralPath 'Function:\az').Definition | Should -BeExactly $before
            (Get-Variable -Name SignalAzWorld -Scope Global -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty
        }
        finally { Remove-Item -LiteralPath 'Function:\az' -Force -ErrorAction SilentlyContinue }
        $state2 = Enable-SignalAzStandIn -Answer @()
        Disable-SignalAzStandIn -State $state2
        (Get-Item -LiteralPath 'Function:\az' -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty
    }

    It 'finds what is wrong with a call that is not a plain GET: <Title>' -ForEach @(
        @{ Title = 'a method that is not get'; Argument = @('rest', '--method', 'post', '--url', '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01'); Because = 'exactly one method that is get' }
        @{ Title = 'a method in capital letters'; Argument = @('rest', '--method', 'GET', '--url', '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01'); Because = 'exactly one method that is get' }
        @{ Title = 'a body'; Argument = @('rest', '--method', 'get', '--url', '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01', '--body', '@file'); Because = '--body' }
        @{ Title = 'a header'; Argument = @('rest', '--method', 'get', '--url', '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01', '--headers', '@file'); Because = '--headers' }
        @{ Title = 'a resource'; Argument = @('rest', '--method', 'get', '--url', '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01', '--resource', 'x'); Because = '--resource' }
        @{ Title = 'a host in the url'; Argument = @('rest', '--method', 'get', '--url', 'https://management.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01'); Because = 'not a path of the subscription' }
        @{ Title = 'a url of another provider'; Argument = @('rest', '--method', 'get', '--url', '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Compute/virtualMachines?api-version=2025-01-01'); Because = 'not a path of the subscription' }
        @{ Title = 'a command that is not az rest'; Argument = @('account', 'show'); Because = 'not an az rest call' }
        @{ Title = 'two methods'; Argument = @('rest', '--method', 'get', '--method', 'get', '--url', '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01'); Because = 'exactly one method that is get' }
    ) {
        $problems = @(Get-SignalCallProblem -Call @([pscustomobject]@{ Argument = $Argument }))
        $problems | Should -HaveCount 1
        $problems[0] | Should -BeLike "*$Because*"
    }

    It 'accepts the calls of a list of two pages and of the secure scores, and finds nothing in no call' {
        $page = @{ Argument = @('rest', '--method', 'get', '--url', '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01', '--uri-parameters', '@file', '--only-show-errors', '-o', 'json') }
        $score = @{ Argument = @('rest', '--method', 'get', '--url', '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Security/secureScores?api-version=2020-01-01', '--only-show-errors', '-o', 'json') }
        @(Get-SignalCallProblem -Call @([pscustomobject]$page, [pscustomobject]$page, [pscustomobject]$score)) | Should -HaveCount 0
        @(Get-SignalCallProblem -Call @()) | Should -HaveCount 0
    }
}

Describe 'the support builds what a test needs and nothing by hand' {

    It 'builds the context with New-StageContext: the stage score, the all-zero subscription, a deadline that is a [datetime] of the kind Utc and an artifacts folder' {
        $context = New-SignalContext -ArtifactsDir (Join-Path $TestDrive 'artifacts')
        $context.Stage | Should -BeExactly 'score'
        $context.SubscriptionId | Should -BeExactly '00000000-0000-0000-0000-000000000000'
        $context.DeadlineUtc | Should -BeOfType [datetime]
        $context.DeadlineUtc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $context.ArtifactsDir | Should -BeExactly (Join-Path $TestDrive 'artifacts')
        Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse -Because 'New-StageContext never creates the folder'
    }

    It 'gives a context the deadline that a test asks for' {
        $deadline = [datetime]::UtcNow.AddSeconds(-5)
        (New-SignalContext -ArtifactsDir $TestDrive -DeadlineUtc $deadline).DeadlineUtc | Should -Be $deadline
    }

    It 'writes a benchmark file as UTF-8 with no byte order mark, with the placeholders expanded, under the folder of the test' {
        $path = New-SignalBenchmarkFile -Folder (Join-Path $TestDrive 'files') -Fixture 'wara-valid.json'
        $path.StartsWith($TestDrive, [System.StringComparison]::OrdinalIgnoreCase) | Should -BeTrue
        $bytes = [System.IO.File]::ReadAllBytes($path)
        ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse
        [System.IO.File]::ReadAllText($path) | Should -Not -Match '<(guid|name|host)-[0-9]+>'
        (ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path))).items | Should -HaveCount 5
    }

    It 'writes the text that a test gives instead of a fixture, under the name that it gives' {
        $path = New-SignalBenchmarkFile -Folder (Join-Path $TestDrive 'files2') -Text '{"a":1}' -Name 'own.json'
        [System.IO.Path]::GetFileName($path) | Should -BeExactly 'own.json'
        [System.IO.File]::ReadAllText($path) | Should -BeExactly '{"a":1}'
    }

    It 'names the three module ids of the signals, which are the ids that corroborationModules of definition.json lists' {
        $definition = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:RepoRoot 'tests' 'scoring' 'fixtures' 'score' 'definition.json')))
        @($definition.corroborationModules | Sort-Object) | Should -Be @($script:SignalModuleIds | Sort-Object)
    }

    It 'loads and removes only its own modules: a module that was loaded before the import stays after the removal' {
        $loadedBefore = @(Get-Module -Name 'ScanEngine.Common').Count -gt 0
        $second = Import-SignalModule -LibraryOnly
        Remove-SignalModule -State $second
        (@(Get-Module -Name 'ScanEngine.Common').Count -gt 0) | Should -Be $loadedBefore
        if ($loadedBefore) { @($second.Before) | Should -Contain 'ScanEngine.Common' }
    }
}
