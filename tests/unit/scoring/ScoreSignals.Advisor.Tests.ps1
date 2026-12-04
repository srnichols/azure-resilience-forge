#Requires -Version 7.4

# ScoreSignals.psm1, the module advisor-signal: the list read page by page (Read-SignalList), the order of the findings (Get-SignalOrderedRow) and the whole run of
# Invoke-AdvisorSignal over the fake of the wrapper. The fixtures say observed-shape for the member paths and everything in them is invented; nothing here calls Azure.

BeforeDiscovery {
    $script:BadLinkCase = @(
        @{ Title = 'a link to another path'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/suppressions?api-version=2025-01-01&$skiptoken=p2' }
        @{ Title = 'a link with another api-version'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2023-01-01&$skiptoken=p2' }
        @{ Title = 'a link that is not https'; Link = 'http://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01&$skiptoken=p2' }
        @{ Title = 'a link with no api-version'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?$skiptoken=p2' }
        @{ Title = 'a link that is only a path'; Link = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01&$skiptoken=p2' }
        @{ Title = 'a link that is a number'; Link = 5 }
        @{ Title = 'a link that is a list of one link'; Link = @('https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01&$skiptoken=p2') }
    )
    $script:EndLinkCase = @(
        @{ Title = 'no nextLink member'; Page = '{"value":[{"properties":{"category":"HighAvailability","impact":"Low","shortDescription":{"problem":"One"}}}]}' }
        @{ Title = 'a nextLink of $null'; Page = '{"value":[{"properties":{"category":"HighAvailability","impact":"Low","shortDescription":{"problem":"One"}}}],"nextLink":null}' }
        @{ Title = 'a nextLink of the empty text'; Page = '{"value":[{"properties":{"category":"HighAvailability","impact":"Low","shortDescription":{"problem":"One"}}}],"nextLink":""}' }
    )
    $script:NoListCase = @(
        @{ Title = 'an object with no value member'; Body = '{"count":0}' }
        @{ Title = 'a value that is a text'; Body = '{"value":"x"}' }
        @{ Title = 'a value that is an object'; Body = '{"value":{"a":1}}' }
        @{ Title = 'a value of $null'; Body = '{"value":null}' }
        @{ Title = 'an answer of $null (an empty body)'; Body = 'null' }
        @{ Title = 'an answer that is a list'; Body = '[1,2]' }
        @{ Title = 'an answer that is a text'; Body = '"x"' }
        @{ Title = 'an answer that is a number'; Body = '7' }
    )
    $script:NoSubscriptionCase = @(
        @{ Title = 'the empty text'; Value = '' }
        @{ Title = 'a word'; Value = 'not-a-guid' }
        @{ Title = '$null'; Value = $null }
        @{ Title = 'a GUID with a trailing space'; Value = '00000000-0000-0000-0000-000000000000 ' }
        @{ Title = 'a GUID with braces'; Value = '{00000000-0000-0000-0000-000000000000}' }
        @{ Title = 'a GUID with no hyphens'; Value = '00000000000000000000000000000000' }
        @{ Title = 'a number'; Value = 5 }
    )
    $script:OtherFailureCase = @(
        @{ Title = 'a 404'; Status = 404; Plain = $false }
        @{ Title = 'a 401'; Status = 401; Plain = $false }
        @{ Title = 'a 429'; Status = 429; Plain = $false }
        @{ Title = 'a 500'; Status = 500; Plain = $false }
        @{ Title = 'a plain error, as the stand-in for az of the stage-module framework kit throws'; Status = 0; Plain = $true }
    )
    $script:OptionRefusedCase = @(
        @{ Title = 'a timeout of 0'; Option = @{ timeoutMinutes = 0 } }
        @{ Title = 'a timeout of 241'; Option = @{ timeoutMinutes = 241 } }
        @{ Title = 'a timeout that is text'; Option = @{ timeoutMinutes = '15' } }
        @{ Title = 'an option that the module does not have'; Option = @{ other = 1 } }
        @{ Title = 'the option of the benchmark file'; Option = @{ resultPath = 'x' } }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreSignalsTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')
    $script:Import = Import-SignalModule -Orchestrator
    $script:Zero = '00000000-0000-0000-0000-000000000000'
    $script:AdvisorPath = '/providers/Microsoft\.Advisor/recommendations$'
    $script:RequestPath = "/subscriptions/$script:Zero/providers/Microsoft.Advisor/recommendations"
    $script:Filter = "Category eq 'HighAvailability'"
    $script:T0 = [datetimeoffset]::new(2026, 11, 12, 2, 0, 0, [timespan]::Zero)

    function New-SignalAdvisorPage {
        # A page of the list with <Count> reliability recommendations that are numbered from <First>, and a next link when -Link is given.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        [OutputType([string])]
        param([int]$Count, [int]$First = 1, [switch]$Link, [string]$Token = 'p2', [string]$Impact = 'Medium', [string]$Category = 'HighAvailability')

        $items = [System.Collections.Generic.List[object]]::new()
        for ($number = $First; $number -lt ($First + $Count); $number++) {
            $items.Add(@{
                    name       = "rec-$number"
                    properties = @{ category = $Category; impact = $Impact; impactedField = 'Microsoft.Compute/virtualMachines'; shortDescription = @{ problem = "Recommendation number $number" } }
                })
        }
        $page = [ordered]@{ value = $items.ToArray() }
        if ($Link) {
            $query = 'api-version=2025-01-01'
            if ($Token.Length -gt 0) { $query += '&$skiptoken=' + $Token }
            $page['nextLink'] = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?' + $query
        }
        ConvertTo-SignalJson -InputObject $page
    }

    function Add-SignalAdvisorPage {
        # The two pages of the fixtures as the two routes of the fake: the first is asked with the filter and the second with the skip token of the link.
        [CmdletBinding()]
        param([Parameter(Mandatory)][hashtable]$Fake, [hashtable]$NameMap = @{})

        Add-SignalRoute -Fake $Fake -Path $script:AdvisorPath -Parameter @{ '$filter' = 'HighAvailability' } -Json (Get-SignalFixtureText -Name 'advisor-page1.json' -NameMap $NameMap)
        Add-SignalRoute -Fake $Fake -Path $script:AdvisorPath -Parameter @{ '$skiptoken' = '^res-90$' } -Json (Get-SignalFixtureText -Name 'advisor-page2.json' -NameMap $NameMap)
    }

    function Read-SignalTestList {
        # Read-SignalList as the module calls it for Advisor, with the bounds as parameters.
        [CmdletBinding()]
        param([Parameter(Mandatory)][pscustomobject]$Context, [int]$MaxPage = 50, [int]$MaxItem = 500)

        InModuleScope ScoreSignals -Parameters @{ Context = $Context; MaxPage = $MaxPage; MaxItem = $MaxItem } {
            param($Context, $MaxPage, $MaxItem)
            Read-SignalList -Context $Context -Path '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations' -ApiVersion '2025-01-01' -MaxPage $MaxPage -MaxItem $MaxItem -UriParameter @{ '$filter' = "Category eq 'HighAvailability'" }
        }
    }

    function Get-SignalFindingTitle {
        [CmdletBinding()]
        [OutputType([string[]])]
        param([Parameter(Mandatory)][pscustomobject]$Result)

        [string[]]@($Result.findings | ForEach-Object { $_.title })
    }

    function Get-SignalResultLeakText {
        # The JSON of a result without its list of sources. A source names the API that was reached (Microsoft.Advisor@2025-01-01), which reads as an email address to the leak check and is no value of an answer.
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][pscustomobject]$Result)

        $tree = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $Result -Depth 12)
        $tree.module.sources = @()
        ConvertTo-Json -InputObject $tree -Depth 12
    }
}

AfterAll {
    Remove-SignalModule -State $script:Import
}

Describe 'Get-SignalOrderedRow: the one order of the findings of a module' {

    BeforeAll {
        function New-SignalSortRow {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            [CmdletBinding()]
            param([string]$Id, [int]$Rank, [string]$First = '', [string]$Second = '', [int]$Order = 0)
            [pscustomobject]@{ Id = $Id; Rank = $Rank; SortFirst = $First; SortSecond = $Second; Order = $Order }
        }
        function Get-SignalSortedId {
            [CmdletBinding()]
            [OutputType([string[]])]
            param([Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Row)

            $sorted = InModuleScope ScoreSignals -Parameters @{ Row = $Row } { param($Row) Get-SignalOrderedRow -Row $Row }
            [string[]]@($sorted | ForEach-Object { $_.Id })
        }
    }

    It 'puts the lower rank first, whatever the texts say' {
        $rows = @((New-SignalSortRow -Id 'x' -Rank 2 -First 'a'), (New-SignalSortRow -Id 'y' -Rank 0 -First 'z'), (New-SignalSortRow -Id 'z' -Rank 1 -First 'm'))
        Get-SignalSortedId -Row $rows | Should -Be @('y', 'z', 'x')
    }

    It 'compares the first text ordinally: digits, then capitals, then the underscore, then lower case' {
        $words = @('b', 'B', 'a', 'A', '_', '1', 'Z')
        $rows = @(for ($index = 0; $index -lt $words.Count; $index++) { New-SignalSortRow -Id $words[$index] -Rank 0 -First $words[$index] -Order $index })
        Get-SignalSortedId -Row $rows | Should -Be @('1', 'A', 'B', 'Z', '_', 'a', 'b')
    }

    It 'compares the second text, ordinally, when the first is the same' {
        $rows = @((New-SignalSortRow -Id 'one' -Rank 0 -First 'same' -Second 'b'), (New-SignalSortRow -Id 'two' -Rank 0 -First 'same' -Second 'B'), (New-SignalSortRow -Id 'three' -Rank 0 -First 'same' -Second ''))
        Get-SignalSortedId -Row $rows | Should -Be @('three', 'two', 'one')
    }

    It 'keeps the order of reading when everything else is the same, and does not depend on the order that the rows are given in' {
        $rows = @((New-SignalSortRow -Id 'late' -Rank 1 -First 'k' -Second 'k' -Order 5), (New-SignalSortRow -Id 'early' -Rank 1 -First 'k' -Second 'k' -Order 2), (New-SignalSortRow -Id 'middle' -Rank 1 -First 'k' -Second 'k' -Order 3))
        Get-SignalSortedId -Row $rows | Should -Be @('early', 'middle', 'late')
        Get-SignalSortedId -Row @($rows[2], $rows[0], $rows[1]) | Should -Be @('early', 'middle', 'late')
    }

    It 'gives a list for no row and for one row, and leaves the rows that it was given as they were' {
        $sorted = InModuleScope ScoreSignals { Get-SignalOrderedRow -Row @() }
        , $sorted | Should -BeOfType [object[]]
        @($sorted) | Should -HaveCount 0
        $one = @((New-SignalSortRow -Id 'only' -Rank 0))
        $result = InModuleScope ScoreSignals -Parameters @{ Row = $one } { param($Row) Get-SignalOrderedRow -Row $Row }
        , $result | Should -BeOfType [object[]]
        @($result) | Should -HaveCount 1
        $three = @((New-SignalSortRow -Id 'b' -Rank 1), (New-SignalSortRow -Id 'a' -Rank 0), (New-SignalSortRow -Id 'c' -Rank 2))
        $null = Get-SignalSortedId -Row $three
        @($three | ForEach-Object { $_.Id }) | Should -Be @('b', 'a', 'c')
    }
}

Describe 'Read-SignalList: pages, bounds and gaps' {

    BeforeEach {
        $script:Fake = New-SignalFake
        $script:Context = New-SignalContext -ArtifactsDir (Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N')))
        Mock Invoke-ScanAzRest -ModuleName ScoreSignals -MockWith { Set-StrictMode -Off; Invoke-SignalFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
    }

    It 'reads a single page with no link: its items, one page, no cut and one call at the path and the api-version of the request, with the filter' {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (Get-SignalFixtureText -Name 'advisor-page2.json')
        $read = Read-SignalTestList -Context $script:Context
        $read.Item | Should -HaveCount 3
        $read.Pages | Should -Be 1
        $read.Cut | Should -BeNullOrEmpty
        $script:Fake.Calls | Should -HaveCount 1
        $script:Fake.Calls[0].Uri | Should -BeExactly "$script:RequestPath`?api-version=2025-01-01"
        @($script:Fake.Calls[0].Parameter.Keys) | Should -Be @('$filter')
        $script:Fake.Calls[0].Parameter['$filter'] | Should -BeExactly $script:Filter
    }

    It 'follows the next link: the items of both pages in order, two pages, the second call asks with the skip token of the link and not with its host' {
        Add-SignalAdvisorPage -Fake $script:Fake
        $read = Read-SignalTestList -Context $script:Context
        $read.Item | Should -HaveCount 6
        @($read.Item | ForEach-Object { $_.properties.impact }) | Should -Be @('High', 'Medium', 'Low', 'High', 'Medium', 'High')
        $read.Pages | Should -Be 2
        $read.Cut | Should -BeNullOrEmpty
        $script:Fake.Calls | Should -HaveCount 2
        $script:Fake.Calls[1].Uri | Should -BeExactly "$script:RequestPath`?api-version=2025-01-01"
        @($script:Fake.Calls[1].Parameter.Keys) | Should -Be @('$skiptoken')
        $script:Fake.Calls[1].Parameter['$skiptoken'] | Should -BeExactly 'res-90'
        ($script:Fake.Calls | ForEach-Object { $_.Uri }) -join ' ' | Should -Not -Match 'example'
    }

    It 'passes the call with the keys Context, Uri and UriParameter and never a method, a body, headers or a resource' {
        Add-SignalAdvisorPage -Fake $script:Fake
        $null = Read-SignalTestList -Context $script:Context
        foreach ($call in $script:Fake.Calls) {
            ($call.Bound -join ',') | Should -BeExactly 'Context,Uri,UriParameter'
            $call.Method | Should -BeNullOrEmpty
        }
    }

    It 'passes no UriParameter at all when the link carries nothing but the api-version' {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Times 1 -Json (New-SignalAdvisorPage -Count 1 -Link -Token '')
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Parameter 'none' -Json (New-SignalAdvisorPage -Count 1 -First 2)
        $null = Read-SignalTestList -Context $script:Context
        $script:Fake.Calls | Should -HaveCount 2
        ($script:Fake.Calls[1].Bound -join ',') | Should -BeExactly 'Context,Uri'
    }

    It 'does not change the table of parameters that it was given' {
        Add-SignalAdvisorPage -Fake $script:Fake
        $given = @{ '$filter' = "Category eq 'HighAvailability'" }
        $null = InModuleScope ScoreSignals -Parameters @{ Context = $script:Context; Given = $given } {
            param($Context, $Given)
            Read-SignalList -Context $Context -Path '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations' -ApiVersion '2025-01-01' -MaxPage 50 -MaxItem 500 -UriParameter $Given
        }
        @($given.Keys) | Should -Be @('$filter')
        $given['$filter'] | Should -BeExactly $script:Filter
    }

    It 'ends the read at <Title>: the items of the page and no cut' -ForEach $script:EndLinkCase {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json $Page
        $read = Read-SignalTestList -Context $script:Context
        $read.Item | Should -HaveCount 1
        $read.Pages | Should -Be 1
        $read.Cut | Should -BeNullOrEmpty
        $script:Fake.Calls | Should -HaveCount 1
    }

    It 'takes 500 items of a page of 501 and cuts the read with item-limit, after one call' {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (New-SignalAdvisorPage -Count 501)
        $read = Read-SignalTestList -Context $script:Context
        $read.Item | Should -HaveCount 500
        $read.Cut | Should -BeExactly 'item-limit'
        $read.Pages | Should -Be 1
        $script:Fake.Calls | Should -HaveCount 1
        $read.Item[499].name | Should -BeExactly 'rec-500'
    }

    It 'takes a page of exactly 500 items with no link as the whole list, with no cut' {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (New-SignalAdvisorPage -Count 500)
        $read = Read-SignalTestList -Context $script:Context
        $read.Item | Should -HaveCount 500
        $read.Cut | Should -BeNullOrEmpty
    }

    It 'cuts the read with item-limit when a link is still open at 500 items, and does not follow it' {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (New-SignalAdvisorPage -Count 500 -Link)
        $read = Read-SignalTestList -Context $script:Context
        $read.Item | Should -HaveCount 500
        $read.Cut | Should -BeExactly 'item-limit'
        $script:Fake.Calls | Should -HaveCount 1
    }

    It 'takes only the 200 items of the second page that the bound leaves room for, after a first page of 300' {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Times 1 -Json (New-SignalAdvisorPage -Count 300 -Link)
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (New-SignalAdvisorPage -Count 300 -First 301)
        $read = Read-SignalTestList -Context $script:Context
        $read.Item | Should -HaveCount 500
        $read.Pages | Should -Be 2
        $read.Cut | Should -BeExactly 'item-limit'
        $read.Item[499].name | Should -BeExactly 'rec-500'
    }

    It 'reads two pages of 250 as exactly the bound, with no cut' {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Times 1 -Json (New-SignalAdvisorPage -Count 250 -Link)
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (New-SignalAdvisorPage -Count 250 -First 251)
        $read = Read-SignalTestList -Context $script:Context
        $read.Item | Should -HaveCount 500
        $read.Cut | Should -BeNullOrEmpty
    }

    It 'stops at the page bound: a link that is still open after the last page that the bound allows is a cut with item-limit' {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (New-SignalAdvisorPage -Count 1 -Link)
        $read = Read-SignalTestList -Context $script:Context -MaxPage 5
        $read.Pages | Should -Be 5
        $read.Item | Should -HaveCount 5
        $read.Cut | Should -BeExactly 'item-limit'
        $script:Fake.Calls | Should -HaveCount 5
    }

    It 'reads the last page that the bound allows when it has no link, with no cut' {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Times 2 -Json (New-SignalAdvisorPage -Count 1 -Link)
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (New-SignalAdvisorPage -Count 1)
        $read = Read-SignalTestList -Context $script:Context -MaxPage 3
        $read.Pages | Should -Be 3
        $read.Item | Should -HaveCount 3
        $read.Cut | Should -BeNullOrEmpty
    }

    It 'stops after 50 pages for Advisor when every page has a link, which is the page bound of the module' {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (New-SignalAdvisorPage -Count 1 -Link)
        $read = InModuleScope ScoreSignals -Parameters @{ Context = $script:Context } {
            param($Context)
            Read-SignalList -Context $Context -Path '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations' -ApiVersion '2025-01-01' -MaxPage $script:AdvisorMaxPages -MaxItem $script:MaxItems
        }
        $script:Fake.Calls | Should -HaveCount 50
        $read.Pages | Should -Be 50
        $read.Cut | Should -BeExactly 'item-limit'
    }

    It 'cuts the read with timeout when the deadline passes after a page, and keeps what the page gave' {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Times 1 -Json (New-SignalAdvisorPage -Count 2 -Link)
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Deadline
        $read = Read-SignalTestList -Context $script:Context
        $read.Item | Should -HaveCount 2
        $read.Pages | Should -Be 1
        $read.Cut | Should -BeExactly 'timeout'
        $script:Fake.Calls | Should -HaveCount 2
    }

    It 'lets the deadline of the first page go up as the typed error' {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Deadline
        $caught = $null
        try { $null = Read-SignalTestList -Context $script:Context }
        catch { $caught = $_ }
        $caught | Should -Not -BeNullOrEmpty
        $caught.Exception | Should -BeOfType ([ScanDeadlineExceeded])
    }

    It 'lets a failure of the first page go up: a 403 as the typed error with the status, and every other as it is (<Title>)' -ForEach @(
        @{ Title = 'a 403'; Status = 403 }
        @{ Title = 'a 500'; Status = 500 }
    ) {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Status $Status
        $caught = $null
        try { $null = Read-SignalTestList -Context $script:Context }
        catch { $caught = $_ }
        $caught.Exception | Should -BeOfType ([ScanAzRestFailed])
        $caught.Exception.StatusCode | Should -Be $Status
    }

    It 'lets a failure of a later page go up too: nothing that was read before it counts' {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Times 1 -Json (New-SignalAdvisorPage -Count 2 -Link)
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Status 500
        $caught = $null
        try { $null = Read-SignalTestList -Context $script:Context }
        catch { $caught = $_ }
        $caught.Exception | Should -BeOfType ([ScanAzRestFailed])
    }

    It 'cuts the read with input-format when the link is refused (<Title>) and never follows it' -ForEach $script:BadLinkCase {
        $page = ConvertFrom-SignalJsonText -Text (New-SignalAdvisorPage -Count 2 -Link)
        $page['nextLink'] = $Link
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (ConvertTo-SignalJson -InputObject $page)
        $read = Read-SignalTestList -Context $script:Context
        $read.Item | Should -HaveCount 2
        $read.Pages | Should -Be 1
        $read.Cut | Should -BeExactly 'input-format'
        $script:Fake.Calls | Should -HaveCount 1
    }

    It 'gives no page and the cut input-format for a first page that is no list: <Title>' -ForEach $script:NoListCase {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json $Body
        $read = Read-SignalTestList -Context $script:Context
        $read.Pages | Should -Be 0
        $read.Cut | Should -BeExactly 'input-format'
        @($read.Item) | Should -HaveCount 0
        $script:Fake.Calls | Should -HaveCount 1
    }

    It 'keeps the first page and cuts the read with input-format for a later page that is no list: <Title>' -ForEach $script:NoListCase {
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Times 1 -Json (New-SignalAdvisorPage -Count 2 -Link)
        Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json $Body
        $read = Read-SignalTestList -Context $script:Context
        $read.Item | Should -HaveCount 2
        $read.Pages | Should -Be 1
        $read.Cut | Should -BeExactly 'input-format'
    }
}

Describe 'Invoke-AdvisorSignal: the reliability recommendations of Azure Advisor (the member paths are observed-shape)' {

    BeforeEach {
        $script:Fake = New-SignalFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        $script:Context = New-SignalContext -ArtifactsDir $script:Directory
        $script:Clock = $script:T0
        Mock Invoke-ScanAzRest -ModuleName ScoreSignals -MockWith { Set-StrictMode -Off; Invoke-SignalFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-SignalNow -ModuleName ScoreSignals -MockWith { $script:Clock }
    }

    Context 'the result of a complete run' {

        It 'reads the two pages of the fixtures and returns one valid result of five recommendations of the stage score, advisory and not required, with no score and no evidence' {
            Add-SignalAdvisorPage -Fake $script:Fake
            $output = @(Invoke-AdvisorSignal -Context $script:Context -Options @{})
            $output | Should -HaveCount 1
            $result = $output[0]
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.stage | Should -BeExactly 'score'
            $result.module.id | Should -BeExactly 'advisor-signal'
            $result.module.version | Should -BeExactly '1.0.0'
            $result.module.class | Should -BeExactly 'metrics-collector'
            $result.module.maturity | Should -BeExactly 'ga'
            @($result.module.sources) | Should -Be @('Microsoft.Advisor@2025-01-01')
            $result.mode | Should -BeExactly 'advisory'
            $result.required | Should -BeFalse
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.fraction | Should -Be 1
            $result.coverage.scope.unit | Should -BeExactly 'recommendation'
            $result.coverage.scope.total | Should -Be 5
            $result.coverage.scope.inspected | Should -Be 5
            $result.coverage.scope.skipped | Should -Be 0
            $result.coverage.scope.timedOut | Should -Be 0
            $result.coverage.scope.failed | Should -Be 0
            @($result.measurements) | Should -HaveCount 0
            $result.PSObject.Properties.Name | Should -Not -Contain 'scores'
            $result.PSObject.Properties.Name | Should -Not -Contain 'evidence'
            $result.PSObject.Properties.Name | Should -Not -Contain 'cost'
        }

        It 'gives one finding for each recommendation of the category, sorted by severity, then by the text of the problem and the type, with the ids advisor-1 to advisor-5' {
            Add-SignalAdvisorPage -Fake $script:Fake
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            @($result.findings | ForEach-Object { $_.id }) | Should -Be @('advisor-1', 'advisor-2', 'advisor-3', 'advisor-4', 'advisor-5')
            @($result.findings | ForEach-Object { $_.severity }) | Should -Be @('medium', 'medium', 'low', 'low', 'info')
            Get-SignalFindingTitle -Result $result | Should -Be @(
                'Deploy the virtual machine across availability zones (Microsoft.Compute/virtualMachines)'
                'Enable soft delete protection on the key vault (Microsoft.KeyVault/vaults)'
                'Add a second gateway to the virtual network (MICROSOFT.NETWORK/VIRTUALNETWORKS)'
                'Review the backup configuration of the resource'
                'Enable geo-redundant storage for the storage account (Microsoft.Storage/storageAccounts)'
            )
            foreach ($finding in $result.findings) {
                $finding.category | Should -BeExactly 'availability'
                @($finding.PSObject.Properties.Name) | Should -Be @('id', 'severity', 'category', 'title')
            }
        }

        It 'never reports a finding above medium, whatever the impact word says' {
            Add-SignalAdvisorPage -Fake $script:Fake
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            @($result.findings | ForEach-Object { $_.severity }) | ForEach-Object { $_ | Should -BeIn @('medium', 'low', 'info') }
        }

        It 'gives the same findings when the same recommendations come in another order: the order is the one of the rule and not the one of the reading' {
            $items = @((Get-SignalTree -Name 'advisor-page1.json')['value']) + @((Get-SignalTree -Name 'advisor-page2.json')['value'])
            $items | Should -HaveCount 6
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (ConvertTo-SignalJson -InputObject ([ordered]@{ value = $items }))
            $ordered = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $script:Fake = New-SignalFake
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (ConvertTo-SignalJson -InputObject ([ordered]@{ value = @($items[4], $items[1], $items[5], $items[0], $items[3], $items[2]) }))
            $shuffled = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            @($ordered.findings) | Should -HaveCount 5
            ConvertTo-Json -InputObject $shuffled -Depth 12 | Should -BeExactly (ConvertTo-Json -InputObject $ordered -Depth 12)
        }

        It 'sorts the problems ordinally and not as numbers: 1, 10, 11, 12, 2 and so on' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (New-SignalAdvisorPage -Count 12 -First 1)
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $expected = [string[]]@(1..12 | ForEach-Object { "Recommendation number $_" })
            [array]::Sort($expected, [System.StringComparer]::Ordinal)
            Get-SignalFindingTitle -Result $result | Should -Be @($expected | ForEach-Object { "$_ (Microsoft.Compute/virtualMachines)" })
            @($result.findings | ForEach-Object { $_.id }) | Should -Be @(1..12 | ForEach-Object { "advisor-$_" })
        }

        It 'is complete with nothing inspected and no finding for a list with no recommendation, and for a list of other categories only' -ForEach @(
            @{ Title = 'an empty list'; Body = '{"value":[]}' }
            @{ Title = 'a list of one Security recommendation'; Body = '{"value":[{"properties":{"category":"Security","impact":"High","shortDescription":{"problem":"Close a port"}}}]}' }
            @{ Title = 'a list of a Cost and a Performance recommendation'; Body = '{"value":[{"properties":{"category":"Cost","impact":"Low"}},{"properties":{"category":"Performance","impact":"Medium"}}]}' }
        ) {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json $Body
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.scope.total | Should -Be 0
            $result.coverage.scope.inspected | Should -Be 0
            @($result.findings) | Should -HaveCount 0
        }

        It 'uses the empty fixture as a list with no recommendation' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (Get-SignalFixtureText -Name 'advisor-empty.json')
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.scope.total | Should -Be 0
        }
    }

    Context 'the request' {

        It 'asks the list of the subscription of the context at the api-version of the library, with the filter on the category and with nothing else' {
            Add-SignalAdvisorPage -Fake $script:Fake
            $null = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $script:Fake.Calls | Should -HaveCount 2
            $script:Fake.Calls[0].Uri | Should -BeExactly "/subscriptions/$script:Zero/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01"
            @($script:Fake.Calls[0].Parameter.Keys) | Should -Be @('$filter')
            $script:Fake.Calls[0].Parameter['$filter'] | Should -BeExactly "Category eq 'HighAvailability'"
            foreach ($call in $script:Fake.Calls) {
                $call.Method | Should -BeNullOrEmpty
                $call.Bound | Should -Not -Contain 'Method'
                $call.Bound | Should -Not -Contain 'Body'
                $call.Bound | Should -Not -Contain 'Headers'
                $call.Bound | Should -Not -Contain 'Resource'
            }
        }

        It 'writes the subscription of the context in lower case' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json '{"value":[]}'
            $context = $script:Context.PSObject.Copy()
            $context.SubscriptionId = '00000000-0000-0000-0000-00000000000A'
            $null = Invoke-AdvisorSignal -Context $context -Options @{}
            $script:Fake.Calls[0].Uri | Should -BeExactly '/subscriptions/00000000-0000-0000-0000-00000000000a/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01'
        }

        It 'answers unavailable(engine-error) with no finding and makes no call when the context holds no subscription that is a GUID: <Title>' -ForEach $script:NoSubscriptionCase {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json '{"value":[]}'
            $context = $script:Context.PSObject.Copy()
            $context.SubscriptionId = $Value
            $result = Invoke-AdvisorSignal -Context $context -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'engine-error'
            @($result.findings) | Should -HaveCount 0
            @($result.module.sources) | Should -HaveCount 0
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'reads no file and writes none: the folder of the artifacts is never made' {
            Add-SignalAdvisorPage -Fake $script:Fake
            $null = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            Test-Path -LiteralPath $script:Directory | Should -BeFalse
        }

        It 'does not change the context or the options that it is given' {
            Add-SignalAdvisorPage -Fake $script:Fake
            $before = ConvertTo-Json -InputObject $script:Context -Depth 6 -Compress
            $options = @{ timeoutMinutes = 30 }
            $null = Invoke-AdvisorSignal -Context $script:Context -Options $options
            ConvertTo-Json -InputObject $script:Context -Depth 6 -Compress | Should -BeExactly $before
            @($options.Keys) | Should -Be @('timeoutMinutes')
            $options['timeoutMinutes'] | Should -Be 30
        }
    }

    Context 'the items that cannot be read, the other categories and the texts that the rule refuses' {

        It 'counts the four items that cannot be read, ignores the item of another category and keeps the seven of the category: partial with input-format' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (Get-SignalFixtureText -Name 'advisor-edge-items.json')
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'input-format'
            $result.coverage.scope.unit | Should -BeExactly 'recommendation'
            $result.coverage.scope.total | Should -Be 11
            $result.coverage.scope.inspected | Should -Be 7
            $result.coverage.scope.failed | Should -Be 4
            $result.coverage.scope.skipped | Should -Be 0
            $result.coverage.scope.timedOut | Should -Be 0
            $result.coverage.fraction | Should -Be (7.0 / 11.0)
            @($result.findings) | Should -HaveCount 7
        }

        It 'writes the fixed title and the position for a problem that is shaped like an id, a URL or nothing, and the type of the impacted field only when it has the shape of a type' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (Get-SignalFixtureText -Name 'advisor-edge-items.json')
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            @($result.findings | ForEach-Object { $_.id }) | Should -Be @(1..7 | ForEach-Object { "advisor-$_" })
            @($result.findings | ForEach-Object { $_.severity }) | Should -Be @('medium', 'low', 'low', 'info', 'info', 'info', 'info')
            Get-SignalFindingTitle -Result $result | Should -Be @(
                'Azure Advisor recommendation 1'
                'Azure Advisor recommendation 2 (Microsoft.Sql/servers)'
                'Check the replication health of the resource'
                'Enable backup for the storage account (MICROSOFT.STORAGE/STORAGEACCOUNTS)'
                'Azure Advisor recommendation 5 (Microsoft.Web/sites)'
                'Replicate the workload to a second region (Microsoft.Compute/virtualMachines)'
                'Review the failover plan for the gateway (Microsoft.Network/virtualNetworkGateways)'
            )
        }

        It 'gives info for an impact word that is not High, Medium or Low, in any letter case: Critical and high' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (Get-SignalFixtureText -Name 'advisor-edge-items.json')
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $critical = @($result.findings | Where-Object { $_.title -like 'Replicate the workload*' })
            $lower = @($result.findings | Where-Object { $_.title -like 'Review the failover plan*' })
            $critical | Should -HaveCount 1
            $lower | Should -HaveCount 1
            $critical[0].severity | Should -BeExactly 'info'
            $lower[0].severity | Should -BeExactly 'info'
        }

        It 'counts the category in another letter case as the category, and a security item as no recommendation of this module' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (Get-SignalFixtureText -Name 'advisor-edge-items.json')
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            (Get-SignalFindingTitle -Result $result) -join '|' | Should -Match 'Enable backup for the storage account'
            (Get-SignalFindingTitle -Result $result) -join '|' | Should -Not -Match 'security recommendation'
        }

        It 'is unavailable(input-format) with no scope and no finding for a first page that has no value list' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (Get-SignalFixtureText -Name 'advisor-no-value.json')
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $check = Test-StageModuleResult -Result $result
            $check.Valid | Should -BeTrue
            @($check.Warnings) | Should -HaveCount 1
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
            $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
            @($result.findings) | Should -HaveCount 0
            @($result.module.sources) | Should -Be @('Microsoft.Advisor@2025-01-01')
        }

        It 'is unavailable(input-format) for a first page that is no list at all: <Title>' -ForEach $script:NoListCase {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json $Body
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
            @($result.findings) | Should -HaveCount 0
        }
    }

    Context 'the bounds, the gaps and the deadline' {

        It 'is complete with 500 of 500 for a list of exactly 500 recommendations, and partial with item-limit (501 in total, one skipped) for 501' -ForEach @(
            @{ Count = 500; State = 'complete'; Total = 500; Skipped = 0; Reason = '' }
            @{ Count = 501; State = 'partial'; Total = 501; Skipped = 1; Reason = 'item-limit' }
        ) {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (New-SignalAdvisorPage -Count $Count)
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly $State
            $result.coverage.scope.total | Should -Be $Total
            $result.coverage.scope.inspected | Should -Be 500
            $result.coverage.scope.skipped | Should -Be $Skipped
            @($result.findings) | Should -HaveCount 500
            if ($Reason.Length -gt 0) { $result.coverage.reason | Should -BeExactly $Reason }
            else { $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'reason' }
        }

        It 'is partial with item-limit when a link is still open at 500 recommendations, with a total one above the items read, and reads no further page' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (New-SignalAdvisorPage -Count 500 -Link)
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'item-limit'
            $result.coverage.scope.total | Should -Be 501
            $result.coverage.scope.inspected | Should -Be 500
            $result.coverage.scope.skipped | Should -Be 1
            $result.coverage.fraction | Should -Be (500.0 / 501.0)
            $script:Fake.Calls | Should -HaveCount 1
        }

        It 'is partial with item-limit at the page bound of 50, and complete when the 50th page has no link' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (New-SignalAdvisorPage -Count 1 -Link)
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $script:Fake.Calls | Should -HaveCount 50
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'item-limit'
            $result.coverage.scope.total | Should -Be 51
            $result.coverage.scope.inspected | Should -Be 50
            $script:Fake = New-SignalFake
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Times 49 -Json (New-SignalAdvisorPage -Count 1 -Link)
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (New-SignalAdvisorPage -Count 1)
            $whole = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $script:Fake.Calls | Should -HaveCount 50
            $whole.coverage.state | Should -BeExactly 'complete'
            $whole.coverage.scope.total | Should -Be 50
        }

        It 'is partial with timeout, with a total one above the items read and one timed out, when the deadline passes after a page; the findings of the page stay' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Times 1 -Json (New-SignalAdvisorPage -Count 3 -Link)
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Deadline
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'timeout'
            $result.coverage.scope.total | Should -Be 4
            $result.coverage.scope.inspected | Should -Be 3
            $result.coverage.scope.timedOut | Should -Be 1
            $result.coverage.scope.skipped | Should -Be 0
            $result.coverage.scope.failed | Should -Be 0
            $result.coverage.fraction | Should -Be 0.75
            @($result.findings) | Should -HaveCount 3
            @($result.module.sources) | Should -Be @('Microsoft.Advisor@2025-01-01')
        }

        It 'is unavailable(timeout) with no finding and no scope when the deadline passes before any page' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Deadline
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'timeout'
            @($result.findings) | Should -HaveCount 0
            $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
        }

        It 'is partial with input-format, a total one above the items read and one failed, when a link is refused (<Title>); the link is never followed' -ForEach $script:BadLinkCase {
            $page = ConvertFrom-SignalJsonText -Text (New-SignalAdvisorPage -Count 2 -Link)
            $page['nextLink'] = $Link
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (ConvertTo-SignalJson -InputObject $page)
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'input-format'
            $result.coverage.scope.total | Should -Be 3
            $result.coverage.scope.inspected | Should -Be 2
            $result.coverage.scope.failed | Should -Be 1
            $script:Fake.Calls | Should -HaveCount 1
        }

        It 'is partial with input-format and one failed when a later page is no list, and keeps the findings of the first page' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Times 1 -Json (New-SignalAdvisorPage -Count 2 -Link)
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json '{"count":0}'
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'input-format'
            $result.coverage.scope.total | Should -Be 3
            $result.coverage.scope.failed | Should -Be 1
            @($result.findings) | Should -HaveCount 2
        }

        It 'names the reason of the cut before the reason of the items that cannot be read: timeout, then item-limit, then input-format' {
            $bad = '{"value":["not an object",{"properties":{"category":"HighAvailability","impact":"Low","shortDescription":{"problem":"Good one"}}}],"nextLink":"https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01&$skiptoken=p2"}'
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Times 1 -Json $bad
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Deadline
            $timeout = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $timeout.coverage.reason | Should -BeExactly 'timeout'
            $timeout.coverage.scope.failed | Should -Be 1
            $timeout.coverage.scope.timedOut | Should -Be 1
            $timeout.coverage.scope.total | Should -Be 3
            $script:Fake = New-SignalFake
            $first = ConvertFrom-SignalJsonText -Text $bad
            $first['value'] = @($first['value'] + @(1..499 | ForEach-Object { [ordered]@{ properties = [ordered]@{ category = 'HighAvailability'; impact = 'Low' } } }))
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (ConvertTo-SignalJson -InputObject $first)
            $limit = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $limit.coverage.reason | Should -BeExactly 'item-limit'
            $limit.coverage.scope.skipped | Should -Be 1
            $limit.coverage.scope.failed | Should -Be 1
        }
    }

    Context 'the failures' {

        It 'is unavailable(role) with one info finding of the category configuration that names the role Reader at the scope of the subscription, for a 403 on the first page' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Status 403 -Code 'AuthorizationFailed'
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $check = Test-StageModuleResult -Result $result
            $check.Valid | Should -BeTrue
            @($check.Warnings) | Should -HaveCount 0
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'role'
            @($result.findings) | Should -HaveCount 1
            $result.findings[0].id | Should -BeExactly 'advisor-signal-role-missing'
            $result.findings[0].severity | Should -BeExactly 'info'
            $result.findings[0].category | Should -BeExactly 'configuration'
            $result.findings[0].title | Should -BeExactly 'The built-in role Reader is missing at the scope of the subscription.'
            $result.findings[0].remediation | Should -Match 'owner'
            @($result.module.sources) | Should -Be @('Microsoft.Advisor@2025-01-01')
        }

        It 'gives the same answer for a 403 on a later page, and drops what the first page gave' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Times 1 -Json (New-SignalAdvisorPage -Count 4 -Link)
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Status 403
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $result.coverage.reason | Should -BeExactly 'role'
            @($result.findings) | Should -HaveCount 1
            $result.findings[0].id | Should -BeExactly 'advisor-signal-role-missing'
            $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
        }

        It 'is unavailable(engine-error) with no finding for <Title>, and throws nothing' -ForEach $script:OtherFailureCase {
            if ($Plain) { Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Plain }
            else { Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Status $Status }
            $thrown = $null
            $result = $null
            try { $result = Invoke-AdvisorSignal -Context $script:Context -Options @{} }
            catch { $thrown = $_ }
            $thrown | Should -BeNullOrEmpty
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'engine-error'
            @($result.findings) | Should -HaveCount 0
        }

        It 'is unavailable(engine-error) for an exception of any other type, and keeps no text of the failure' {
            Mock Invoke-ScanAzRest -ModuleName ScoreSignals -MockWith { throw [System.InvalidOperationException]::new('the failure names CANARYNAME') }
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'engine-error'
            (ConvertTo-Json -InputObject $result -Depth 12) | Should -Not -Match 'CANARYNAME'
        }

        It 'is unavailable(engine-error) for a refused uri' {
            Mock Invoke-ScanAzRest -ModuleName ScoreSignals -MockWith { throw [ScanAzRestRefused]::new('The parameter -Uri cannot be passed to az safely.') }
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'engine-error'
        }

        It 'keeps no text of a failed call that names a resource: the message of a 500 with a canary in it is not in the result' {
            Mock Invoke-ScanAzRest -ModuleName ScoreSignals -MockWith {
                $failure = [ScanAzRestFailed]::new(1, 500, 'InternalError', [string[]]@(), 'az rest GET failed for CANARYNAME')
                throw [System.Management.Automation.ErrorRecord]::new($failure, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
            }
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $result.coverage.reason | Should -BeExactly 'engine-error'
            (ConvertTo-Json -InputObject $result -Depth 12) | Should -Not -Match 'CANARYNAME'
        }
    }

    Context 'the options, -Preflight and the clock' {

        It 'accepts the options that the descriptor declares: none, and a timeout inside the range' -ForEach @(
            @{ Option = @{} }
            @{ Option = @{ timeoutMinutes = 15 } }
            @{ Option = @{ timeoutMinutes = 240 } }
        ) {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json '{"value":[]}'
            $result = Invoke-AdvisorSignal -Context $script:Context -Options $Option
            $result.coverage.state | Should -BeExactly 'complete'
            $script:Fake.Calls | Should -HaveCount 1
        }

        It 'treats $null as no options' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json '{"value":[]}'
            $result = Invoke-AdvisorSignal -Context $script:Context -Options $null
            $result.coverage.state | Should -BeExactly 'complete'
        }

        It 'is unavailable(customer-config) with no call and no finding for an option that cannot be used: <Title>' -ForEach $script:OptionRefusedCase {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json '{"value":[]}'
            $result = Invoke-AdvisorSignal -Context $script:Context -Options $Option
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'customer-config'
            @($result.findings) | Should -HaveCount 0
            @($result.module.sources) | Should -HaveCount 0
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'returns the one prerequisite row for -Preflight, makes no call and writes nothing: ok for the default options, not ok for an option that cannot be used' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json '{"value":[]}'
            $row = Invoke-AdvisorSignal -Context $script:Context -Options @{} -Preflight
            @($row.PSObject.Properties.Name) | Should -Be @('id', 'ok', 'kind', 'message')
            $row.id | Should -BeExactly 'customer-config'
            $row.ok | Should -BeTrue
            $bad = Invoke-AdvisorSignal -Context $script:Context -Options @{ timeoutMinutes = 0 } -Preflight
            $bad.ok | Should -BeFalse
            $bad.message | Should -Match 'timeoutMinutes'
            $script:Fake.Calls | Should -HaveCount 0
            Test-Path -LiteralPath $script:Directory | Should -BeFalse
        }

        It 'takes the start and the end of the run from the clock of the module: two readings, the second later by the duration' {
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json '{"value":[]}'
            $script:Readings = [System.Collections.Generic.Queue[datetimeoffset]]::new()
            $script:Readings.Enqueue($script:T0)
            $script:Readings.Enqueue($script:T0.AddMilliseconds(7250))
            Mock Get-SignalNow -ModuleName ScoreSignals -MockWith { $script:Readings.Dequeue() }
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $result.durationMs | Should -Be 7250
            $result.startedAt | Should -Match '^2026-11-12T02:00:00\.0000000Z$'
            $result.completedAt | Should -Match '^2026-11-12T02:00:07\.2500000Z$'
            $script:Readings.Count | Should -Be 0
        }

        It 'gives the same result twice for the same answers (nothing in a result comes from anywhere but the answers and the clock)' {
            Add-SignalAdvisorPage -Fake $script:Fake
            $one = ConvertTo-Json -InputObject (Invoke-AdvisorSignal -Context $script:Context -Options @{}) -Depth 12
            $script:Fake = New-SignalFake
            Add-SignalAdvisorPage -Fake $script:Fake
            $two = ConvertTo-Json -InputObject (Invoke-AdvisorSignal -Context $script:Context -Options @{}) -Depth 12
            $two | Should -BeExactly $one
        }
    }

    Context 'no name and no id of a resource or a recommendation reaches a result' {

        It 'writes no name, no id, no GUID, no host and no URL of any fixture into any result, for the pages and for the edge items' {
            $names = @{}
            foreach ($number in 3, 31, 32, 33, 34, 35, 37) { $names[$number] = Get-SignalCanaryName -Prefix ('n' + $number) }
            (Get-SignalFixtureText -Name 'advisor-page1.json' -NameMap $names) | Should -Match ([regex]::Escape($names[31]))
            (Get-SignalFixtureText -Name 'advisor-edge-items.json' -NameMap $names) | Should -Match ([regex]::Escape($names[37]))
            @(Get-SignalFixtureLeakClass -Text ('a result that names ' + $names[31]) -KnownName @($names.Values)) | Should -Contain 'known name'
            Add-SignalAdvisorPage -Fake $script:Fake -NameMap $names
            $pages = Get-SignalResultLeakText -Result (Invoke-AdvisorSignal -Context $script:Context -Options @{})
            $script:Fake = New-SignalFake
            Add-SignalRoute -Fake $script:Fake -Path $script:AdvisorPath -Json (Get-SignalFixtureText -Name 'advisor-edge-items.json' -NameMap $names)
            $edge = Get-SignalResultLeakText -Result (Invoke-AdvisorSignal -Context $script:Context -Options @{})
            foreach ($text in $pages, $edge) {
                foreach ($name in $names.Values) { $text | Should -Not -Match ([regex]::Escape($name)) }
                @(Get-SignalFixtureLeakClass -Text $text -KnownName @($names.Values)) | Should -HaveCount 0
                $text | Should -Not -Match 'arm\.example\.invalid'
                $text | Should -Not -Match '/subscriptions/'
            }
        }

        It 'never copies the impacted value, the id, the name or the resource metadata of a recommendation, so a result holds nothing that the text of the problem and the type do not hold' {
            $names = @{}
            foreach ($number in 31, 32, 33, 34, 35) { $names[$number] = Get-SignalCanaryName -Prefix ('v' + $number) }
            Add-SignalAdvisorPage -Fake $script:Fake -NameMap $names
            $result = Invoke-AdvisorSignal -Context $script:Context -Options @{}
            $json = ConvertTo-Json -InputObject $result -Depth 12
            foreach ($name in $names.Values) { $json | Should -Not -Match ([regex]::Escape($name)) }
            $json | Should -Not -Match 'recommendationTypeId|lastUpdated|resourceMetadata|impactedValue|extendedProperties'
        }
    }
}

Describe 'Invoke-AdvisorSignal through the real wrapper (a stand-in for az that records what it is asked)' {

    BeforeEach {
        $script:Stand = $null
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        $script:Clock = $script:T0
        Mock Get-SignalNow -ModuleName ScoreSignals -MockWith { $script:Clock }
    }

    AfterEach {
        if ($null -ne $script:Stand) { Disable-SignalAzStandIn -State $script:Stand }
        $script:Stand = $null
    }

    It 'calls az rest with the method get, the path of the subscription, the api-version of the library and the filter in the file of the uri parameters, and nothing else' {
        $context = New-SignalContext -ArtifactsDir $script:Directory
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Json = (Get-SignalFixtureText -Name 'advisor-page1.json') }, @{ Json = (Get-SignalFixtureText -Name 'advisor-page2.json') })
        $result = Invoke-AdvisorSignal -Context $context -Options @{}
        $calls = Get-SignalAzCall
        $calls | Should -HaveCount 2
        @(Get-SignalCallProblem -Call $calls) | Should -HaveCount 0
        $calls[0].Url | Should -BeExactly "/subscriptions/$script:Zero/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01"
        $calls[0].UriParameter['$filter'] | Should -BeExactly "Category eq 'HighAvailability'"
        $calls[1].UriParameter['$skiptoken'] | Should -BeExactly 'res-90'
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.scope.total | Should -Be 5
    }

    It 'is unavailable(role) when the real parser reads a Forbidden error line, and unavailable(timeout) with no call to az when the deadline of the context has passed' {
        $failure = Get-SignalFixture -Name 'role-failure.json'
        $line = 'ERROR: Forbidden({"error":{"code":"' + $failure.code + '","message":"redacted"}})'
        $context = New-SignalContext -ArtifactsDir $script:Directory
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Error = $line })
        $role = Invoke-AdvisorSignal -Context $context -Options @{}
        $role.coverage.reason | Should -BeExactly 'role'
        $role.findings[0].id | Should -BeExactly 'advisor-signal-role-missing'
        Disable-SignalAzStandIn -State $script:Stand
        $script:Stand = Enable-SignalAzStandIn -Answer @()
        $late = New-SignalContext -ArtifactsDir $script:Directory -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-5))
        $timeout = Invoke-AdvisorSignal -Context $late -Options @{}
        $timeout.coverage.state | Should -BeExactly 'unavailable'
        $timeout.coverage.reason | Should -BeExactly 'timeout'
        $calls = Get-SignalAzCall
        $calls | Should -HaveCount 0
    }

    It 'is unavailable(engine-error) when the stand-in throws a plain error, as the stand-in of the stage-module framework kit does' {
        $context = New-SignalContext -ArtifactsDir $script:Directory
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Plain = $true })
        $result = Invoke-AdvisorSignal -Context $context -Options @{}
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'engine-error'
        @($result.findings) | Should -HaveCount 0
    }

    It 'reads an empty answer, which the wrapper gives as $null, as a first page that is no list' {
        $context = New-SignalContext -ArtifactsDir $script:Directory
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Json = '' })
        $result = Invoke-AdvisorSignal -Context $context -Options @{}
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'input-format'
    }
}
