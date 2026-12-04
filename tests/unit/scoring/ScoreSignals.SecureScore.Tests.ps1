#Requires -Version 7.4

# ScoreSignals.psm1, the module secure-score-signal: the list of secure scores read page by page up to the item named ascScore (Read-SignalList with a stop name), what a cut
# leaves unread (Add-SignalCut), the path below the subscription (Get-SignalRequestPath) and the whole run of Invoke-SecureScoreSignal over the fake of the wrapper. The fixtures say observed-shape for the member
# paths, percentage is a fraction there and is never read, and everything in them is invented; nothing here calls Azure.

BeforeDiscovery {
    $script:ScoreOk = @(
        @{ Title = 'a score with a fraction'; Current = 16.33; Max = 35; Text = '16.33 of 35 (46.7 percent)' }
        @{ Title = 'the numbers of the fixture, a tie at the second decimal (53.25) that rounds to the even digit'; Current = 21.3; Max = 40; Text = '21.3 of 40 (53.2 percent)' }
        @{ Title = 'a tie at the second decimal (6.25) that rounds down to the even digit'; Current = 1; Max = 16; Text = '1 of 16 (6.2 percent)' }
        @{ Title = 'a tie at the second decimal (31.25) that rounds down to the even digit'; Current = 5; Max = 16; Text = '5 of 16 (31.2 percent)' }
        @{ Title = 'a tie at the second decimal (18.75) that rounds up to the even digit'; Current = 3; Max = 16; Text = '3 of 16 (18.8 percent)' }
        @{ Title = 'a zero score'; Current = 0; Max = 35; Text = '0 of 35 (0.0 percent)' }
        @{ Title = 'a full score'; Current = 35; Max = 35; Text = '35 of 35 (100.0 percent)' }
        @{ Title = 'whole numbers that are doubles'; Current = [double]16; Max = [double]35; Text = '16 of 35 (45.7 percent)' }
        @{ Title = 'a score of more than four decimals'; Current = 16.33333; Max = 35; Text = '16.3333 of 35 (46.7 percent)' }
        @{ Title = 'a maximum that is not whole'; Current = 1; Max = 2.5; Text = '1 of 2.5 (40.0 percent)' }
        @{ Title = 'a maximum at the ceiling of the module'; Current = 5; Max = 1000000; Text = '5 of 1000000 (0.0 percent)' }
    )
    $script:ScoreRefused = @(
        @{ Title = 'a maximum of zero'; Current = 0; Max = 0 }
        @{ Title = 'a negative maximum'; Current = 0; Max = -5 }
        @{ Title = 'a negative score'; Current = -1; Max = 35 }
        @{ Title = 'a score above the maximum'; Current = 36; Max = 35 }
        @{ Title = 'a maximum one above the ceiling of the module'; Current = 1; Max = 1000001 }
        @{ Title = 'a score that is text'; Current = '16'; Max = 35 }
        @{ Title = 'a maximum that is text'; Current = 16; Max = '35' }
        @{ Title = 'a score that is a Boolean'; Current = $true; Max = 35 }
        @{ Title = 'a score that is $null'; Current = $null; Max = 35 }
        @{ Title = 'a maximum that is $null'; Current = 16; Max = $null }
        @{ Title = 'a score that is a list'; Current = @(16); Max = 35 }
    )
    $script:PercentageValue = @(
        @{ Title = 'a fraction that contradicts the numbers'; Percentage = 0.9 }
        @{ Title = 'a number that reads as a percent'; Percentage = 53.25 }
        @{ Title = 'text'; Percentage = 'fifty' }
        @{ Title = 'a Boolean'; Percentage = $true }
        @{ Title = 'a list'; Percentage = @(1, 2) }
    )
    $script:OtherNameCase = @(
        @{ Title = 'a name in capitals'; Name = 'ASCSCORE' }
        @{ Title = 'a name in lower case'; Name = 'ascscore' }
        @{ Title = 'a name with a trailing space'; Name = 'ascScore ' }
        @{ Title = 'another name'; Name = 'otherScore' }
        @{ Title = 'an empty name'; Name = '' }
    )
    $script:NoCutCase = @(
        @{ Title = 'a cut of $null'; Cut = $null }
        @{ Title = 'the empty text'; Cut = '' }
        @{ Title = 'a word that is no cut'; Cut = 'Timeout' }
        @{ Title = 'another word'; Cut = 'role' }
    )
    $script:NoListCase = @(
        @{ Title = 'an object with no value member'; Body = '{"count":0}' }
        @{ Title = 'a value that is a text'; Body = '{"value":"x"}' }
        @{ Title = 'a value that is an object'; Body = '{"value":{"a":1}}' }
        @{ Title = 'a value of $null'; Body = '{"value":null}' }
        @{ Title = 'an answer of $null (an empty body)'; Body = 'null' }
        @{ Title = 'an answer that is a number'; Body = '7' }
    )
    $script:BadLinkCase = @(
        @{ Title = 'a link to another path'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Security/assessments?api-version=2020-01-01&$skiptoken=p2' }
        @{ Title = 'a link with another api-version'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Security/secureScores?api-version=2019-01-01&$skiptoken=p2' }
        @{ Title = 'a link that is not https'; Link = 'http://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Security/secureScores?api-version=2020-01-01&$skiptoken=p2' }
        @{ Title = 'a link that is a number'; Link = 5 }
    )
    $script:NoSubscriptionCase = @(
        @{ Title = 'the empty text'; Value = '' }
        @{ Title = 'a word'; Value = 'not-a-guid' }
        @{ Title = 'a GUID with a trailing space'; Value = '00000000-0000-0000-0000-000000000000 ' }
    )
    $script:OtherFailureCase = @(
        @{ Title = 'a 404'; Status = 404; Plain = $false }
        @{ Title = 'a 429'; Status = 429; Plain = $false }
        @{ Title = 'a 500'; Status = 500; Plain = $false }
        @{ Title = 'a plain error, as the stand-in for az of the stage-module framework kit throws'; Status = 0; Plain = $true }
    )
    $script:OptionRefusedCase = @(
        @{ Title = 'a timeout of 0'; Option = @{ timeoutMinutes = 0 } }
        @{ Title = 'a timeout of 241'; Option = @{ timeoutMinutes = 241 } }
        @{ Title = 'an option that the module does not have'; Option = @{ other = 1 } }
        @{ Title = 'the option of the benchmark file'; Option = @{ resultPath = 'x' } }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreSignalsTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')
    $script:Import = Import-SignalModule -Orchestrator
    $script:Zero = '00000000-0000-0000-0000-000000000000'
    $script:ScorePath = '/providers/Microsoft\.Security/secureScores$'
    $script:RequestPath = "/subscriptions/$script:Zero/providers/Microsoft.Security/secureScores"
    $script:T0 = [datetimeoffset]::new(2026, 11, 12, 3, 0, 0, [timespan]::Zero)

    function New-SignalScorePage {
        # A page of the list of secure scores: one item with the given name and numbers (or none with -Empty), and a next link when -Link is given.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        [OutputType([string])]
        param([string]$Name = 'ascScore', [AllowNull()][object]$Current = 16.33, [AllowNull()][object]$Max = 35, [AllowNull()][object]$Percentage = 0.4666, [switch]$Link, [string]$Token = 'p2', [switch]$Empty)

        $items = [System.Collections.Generic.List[object]]::new()
        if (-not $Empty) {
            $items.Add([ordered]@{
                    id         = "/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Security/secureScores/$Name"
                    name       = $Name
                    type       = 'Microsoft.Security/secureScores'
                    properties = [ordered]@{ displayName = 'ASC score'; score = [ordered]@{ max = $Max; current = $Current; percentage = $Percentage }; weight = 300 }
                })
        }
        $page = [ordered]@{ value = $items.ToArray() }
        if ($Link) {
            $query = 'api-version=2020-01-01'
            if ($Token.Length -gt 0) { $query += '&$skiptoken=' + $Token }
            $page['nextLink'] = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Security/secureScores?' + $query
        }
        ConvertTo-SignalJson -InputObject $page
    }

    function Read-SignalTestScoreList {
        # Read-SignalList as the module calls it for the secure scores, with the bounds and the stop name as parameters.
        [CmdletBinding()]
        param([Parameter(Mandatory)][pscustomobject]$Context, [int]$MaxPage = 5, [AllowEmptyString()][string]$StopName = 'ascScore')

        InModuleScope ScoreSignals -Parameters @{ Context = $Context; MaxPage = $MaxPage; StopName = $StopName } {
            param($Context, $MaxPage, $StopName)
            Read-SignalList -Context $Context -Path '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Security/secureScores' -ApiVersion '2020-01-01' -MaxPage $MaxPage -MaxItem 500 -StopName $StopName
        }
    }

    function Get-SignalResultLeakText {
        # The JSON of a result without its list of sources. A source names the API that was reached (Microsoft.Security@2020-01-01), which reads as an email address to the leak check and is no value of an answer.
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

Describe 'Add-SignalCut: what a cut leaves unread in a scope' {

    BeforeAll {
        function Invoke-SignalCutRule {
            [CmdletBinding()]
            param([AllowNull()][object]$Cut, [switch]$NewUnit, [hashtable]$Scope)

            InModuleScope ScoreSignals -Parameters @{ Cut = $Cut; NewUnit = [bool]$NewUnit; Scope = $Scope } {
                param($Cut, $NewUnit, $Scope)
                $reason = Add-SignalCut -Scope $Scope -Cut $Cut -NewUnit:$NewUnit
                [pscustomobject]@{ Reason = $reason; Scope = $Scope }
            }
        }
    }

    It 'adds one timed out unit and gives the reason timeout for the cut timeout, one skipped unit and item-limit for item-limit, one failed unit and input-format for input-format' -ForEach @(
        @{ Cut = 'timeout'; Member = 'timedOut'; Reason = 'timeout' }
        @{ Cut = 'item-limit'; Member = 'skipped'; Reason = 'item-limit' }
        @{ Cut = 'input-format'; Member = 'failed'; Reason = 'input-format' }
    ) {
        $scope = @{ unit = 'recommendation'; total = 4; inspected = 4; skipped = 0; timedOut = 0; failed = 0 }
        $outcome = Invoke-SignalCutRule -Cut $Cut -Scope $scope
        $outcome.Reason | Should -BeExactly $Reason
        $outcome.Scope[$Member] | Should -Be 1
        foreach ($other in 'skipped', 'timedOut', 'failed') { if ($other -cne $Member) { $outcome.Scope[$other] | Should -Be 0 } }
        $outcome.Scope['total'] | Should -Be 4
        $outcome.Scope['inspected'] | Should -Be 4
    }

    It 'adds one to the total as well when it is asked to: the unit that was not read is a new one' -ForEach @(
        @{ Cut = 'timeout' }
        @{ Cut = 'item-limit' }
        @{ Cut = 'input-format' }
    ) {
        $scope = @{ unit = 'recommendation'; total = 4; inspected = 4; skipped = 0; timedOut = 0; failed = 0 }
        $outcome = Invoke-SignalCutRule -Cut $Cut -Scope $scope -NewUnit
        $outcome.Scope['total'] | Should -Be 5
        $outcome.Scope['inspected'] | Should -Be 4
    }

    It 'adds to what the scope already holds' {
        $scope = @{ unit = 'recommendation'; total = 7; inspected = 4; skipped = 1; timedOut = 0; failed = 3 }
        $outcome = Invoke-SignalCutRule -Cut 'input-format' -Scope $scope -NewUnit
        $outcome.Scope['failed'] | Should -Be 4
        $outcome.Scope['skipped'] | Should -Be 1
        $outcome.Scope['total'] | Should -Be 8
    }

    It 'leaves the scope alone and gives no reason for no cut: <Title>' -ForEach $script:NoCutCase {
        $scope = @{ unit = 'recommendation'; total = 4; inspected = 4; skipped = 0; timedOut = 0; failed = 0 }
        $outcome = Invoke-SignalCutRule -Cut $Cut -Scope $scope -NewUnit
        $outcome.Reason | Should -BeNullOrEmpty
        ($scope.GetEnumerator() | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join ',' | Should -BeExactly 'failed=0,inspected=4,skipped=0,timedOut=0,total=4,unit=recommendation'
    }
}

Describe 'Get-SignalRequestPath: the path of a list below the subscription of the context' {

    It 'writes the subscription of the context in lower case in front of the suffix' {
        $context = [pscustomobject]@{ SubscriptionId = '00000000-0000-0000-0000-00000000000A' }
        $path = InModuleScope ScoreSignals -Parameters @{ Context = $context } { param($Context) Get-SignalRequestPath -Context $Context -Suffix '/providers/Microsoft.Security/secureScores' }
        $path | Should -BeExactly '/subscriptions/00000000-0000-0000-0000-00000000000a/providers/Microsoft.Security/secureScores'
    }

    It 'throws an invalid operation, with no value of the context in its message, for a context that has no subscription that is a GUID: <Title>' -ForEach @(
        @{ Title = 'a word'; Value = 'not-a-guid-canaryvalue' }
        @{ Title = 'the empty text'; Value = '' }
        @{ Title = 'a GUID with a trailing space'; Value = '00000000-0000-0000-0000-000000000000 ' }
    ) {
        $context = [pscustomobject]@{ SubscriptionId = $Value }
        $caught = $null
        try { $null = InModuleScope ScoreSignals -Parameters @{ Context = $context } { param($Context) Get-SignalRequestPath -Context $Context -Suffix '/x' } }
        catch { $caught = $_ }
        $caught | Should -Not -BeNullOrEmpty
        $caught.Exception | Should -BeOfType ([System.InvalidOperationException])
        $caught.Exception.Message | Should -Not -Match 'canaryvalue'
    }
}

Describe 'Read-SignalList: the stop at a named item (the secure scores)' {

    BeforeEach {
        $script:Fake = New-SignalFake
        $script:Context = New-SignalContext -ArtifactsDir (Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N')))
        Mock Invoke-ScanAzRest -ModuleName ScoreSignals -MockWith { Set-StrictMode -Off; Invoke-SignalFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
    }

    It 'stops after the page that holds the named item, and does not look at the link of that page' {
        Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Times 1 -Json (New-SignalScorePage -Link)
        Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Status 500
        $read = Read-SignalTestScoreList -Context $script:Context
        $read.Pages | Should -Be 1
        $read.Cut | Should -BeNullOrEmpty
        $read.Item | Should -HaveCount 1
        $script:Fake.Calls | Should -HaveCount 1
    }

    It 'goes on to the next page when the named item is not on the page, and stops after the page that has it' {
        Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Times 1 -Json (New-SignalScorePage -Name 'otherScore' -Link)
        Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Times 1 -Json (New-SignalScorePage -Link -Token 'p3')
        Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Status 500
        $read = Read-SignalTestScoreList -Context $script:Context
        $read.Pages | Should -Be 2
        $read.Item | Should -HaveCount 2
        @($read.Item | ForEach-Object { $_.name }) | Should -Be @('otherScore', 'ascScore')
        $script:Fake.Calls | Should -HaveCount 2
    }

    It 'compares the name ordinally and in the letter case that it is written: <Title> does not stop the read' -ForEach $script:OtherNameCase {
        Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Times 1 -Json (New-SignalScorePage -Name $Name -Link)
        Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (New-SignalScorePage -Empty)
        $read = Read-SignalTestScoreList -Context $script:Context
        $read.Pages | Should -Be 2
        $script:Fake.Calls | Should -HaveCount 2
    }

    It 'reads every page up to the page bound when no name is given' {
        Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (New-SignalScorePage -Link)
        $read = Read-SignalTestScoreList -Context $script:Context -StopName ''
        $read.Pages | Should -Be 5
        $read.Cut | Should -BeExactly 'item-limit'
    }

    It 'ignores an entry that is no record when it looks for the name' {
        Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Times 1 -Json '{"value":["ascScore",7,null,["ascScore"]],"nextLink":"https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Security/secureScores?api-version=2020-01-01&$skiptoken=p2"}'
        Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (New-SignalScorePage)
        $read = Read-SignalTestScoreList -Context $script:Context
        $read.Pages | Should -Be 2
    }

    It 'stops at the page bound of 5 when the name is on none of the pages: a link still open is a cut with item-limit' {
        Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (New-SignalScorePage -Name 'otherScore' -Link)
        $read = Read-SignalTestScoreList -Context $script:Context
        $read.Pages | Should -Be 5
        $read.Cut | Should -BeExactly 'item-limit'
        $script:Fake.Calls | Should -HaveCount 5
    }

    It 'stops at the page bound of the module for the secure scores, which is 5' {
        Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (New-SignalScorePage -Name 'otherScore' -Link)
        $null = InModuleScope ScoreSignals -Parameters @{ Context = $script:Context } {
            param($Context)
            Read-SignalList -Context $Context -Path '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Security/secureScores' -ApiVersion '2020-01-01' -MaxPage $script:SecureScoreMaxPages -MaxItem $script:MaxItems -StopName $script:SecureScoreItemName
        }
        $script:Fake.Calls | Should -HaveCount 5
    }
}

Describe 'Invoke-SecureScoreSignal: the secure score of the subscription (the member paths are observed-shape)' {

    BeforeEach {
        $script:Fake = New-SignalFake
        $script:Directory = Join-Path $TestDrive ('art-' + [guid]::NewGuid().ToString('N'))
        $script:Context = New-SignalContext -ArtifactsDir $script:Directory
        $script:Clock = $script:T0
        Mock Invoke-ScanAzRest -ModuleName ScoreSignals -MockWith { Set-StrictMode -Off; Invoke-SignalFakeRest -Fake $script:Fake -Context $Context -Uri $Uri -Method $Method -Body $Body -UriParameter $UriParameter -Headers $Headers -Resource $Resource }
        Mock Get-SignalNow -ModuleName ScoreSignals -MockWith { $script:Clock }
    }

    Context 'the result of a complete run' {

        It 'reads the fixture and returns one valid result of the stage score, advisory and not required, with one unit of scope, no score and no evidence' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-list.json')
            $output = @(Invoke-SecureScoreSignal -Context $script:Context -Options @{})
            $output | Should -HaveCount 1
            $result = $output[0]
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.stage | Should -BeExactly 'score'
            $result.module.id | Should -BeExactly 'secure-score-signal'
            $result.module.version | Should -BeExactly '1.0.0'
            $result.module.class | Should -BeExactly 'metrics-collector'
            $result.module.maturity | Should -BeExactly 'ga'
            @($result.module.sources) | Should -Be @('Microsoft.Security@2020-01-01')
            $result.mode | Should -BeExactly 'advisory'
            $result.required | Should -BeFalse
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.fraction | Should -Be 1
            $result.coverage.scope.unit | Should -BeExactly 'score'
            $result.coverage.scope.total | Should -Be 1
            $result.coverage.scope.inspected | Should -Be 1
            $result.coverage.scope.skipped | Should -Be 0
            $result.coverage.scope.timedOut | Should -Be 0
            $result.coverage.scope.failed | Should -Be 0
            @($result.measurements) | Should -HaveCount 0
            $result.PSObject.Properties.Name | Should -Not -Contain 'scores'
            $result.PSObject.Properties.Name | Should -Not -Contain 'evidence'
            $result.PSObject.Properties.Name | Should -Not -Contain 'cost'
        }

        It 'states the score in one info finding of the category compliance with the id secure-score and nothing else' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-list.json')
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            @($result.findings) | Should -HaveCount 1
            $result.findings[0].id | Should -BeExactly 'secure-score'
            $result.findings[0].severity | Should -BeExactly 'info'
            $result.findings[0].category | Should -BeExactly 'compliance'
            $result.findings[0].title | Should -BeExactly 'Defender for Cloud secure score: 21.3 of 40 (53.2 percent)'
            @($result.findings[0].PSObject.Properties.Name) | Should -Be @('id', 'severity', 'category', 'title')
        }

        It 'computes the percent from the score and the maximum, to one decimal, and rounds a tie to the even digit: <Title>' -ForEach $script:ScoreOk {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (New-SignalScorePage -Current $Current -Max $Max)
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'complete'
            $result.findings[0].title | Should -BeExactly "Defender for Cloud secure score: $Text"
        }

        It 'writes the same text in a culture that writes a comma for the decimal point' {
            $culture = $null
            try { $culture = [System.Globalization.CultureInfo]::GetCultureInfo('de-DE') }
            catch { $culture = $null }
            if ($null -eq $culture -or $culture.NumberFormat.NumberDecimalSeparator -cne ',') {
                Set-ItResult -Skipped -Because 'this machine has no culture that writes a comma for the decimal point'
                return
            }
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-list.json')
            $before = [System.Threading.Thread]::CurrentThread.CurrentCulture
            try {
                [System.Threading.Thread]::CurrentThread.CurrentCulture = $culture
                $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            }
            finally { [System.Threading.Thread]::CurrentThread.CurrentCulture = $before }
            $result.findings[0].title | Should -BeExactly 'Defender for Cloud secure score: 21.3 of 40 (53.2 percent)'
        }

        It 'never reads the field percentage: the title is the same for the fixture that contradicts it, and for <Title>' -ForEach $script:PercentageValue {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (New-SignalScorePage -Current 21.3 -Max 40 -Percentage $Percentage)
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'complete'
            $result.findings[0].title | Should -BeExactly 'Defender for Cloud secure score: 21.3 of 40 (53.2 percent)'
        }

        It 'gives the figure from the numbers for the fixture whose percentage contradicts them' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-percentage-contradicts.json')
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.findings[0].title | Should -BeExactly 'Defender for Cloud secure score: 21.3 of 40 (53.2 percent)'
        }

        It 'does not need the field percentage at all' {
            $tree = Get-SignalTree -Name 'securescore-list.json'
            $tree['value'][0]['properties']['score'].Remove('percentage')
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (ConvertTo-SignalJson -InputObject $tree)
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'complete'
            $result.findings[0].title | Should -BeExactly 'Defender for Cloud secure score: 21.3 of 40 (53.2 percent)'
        }

        It 'finds the item among other items and entries that are no records, and takes the first when the name is there twice' {
            $tree = Get-SignalTree -Name 'securescore-list.json'
            $twice = Copy-SignalTree -Tree $tree
            $twice['value'][0]['properties']['score']['current'] = 1
            $other = Get-SignalTree -Name 'securescore-no-ascscore.json'
            $tree['value'] = @('a text', 7, $null, $other['value'][0], $tree['value'][0], $twice['value'][0])
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (ConvertTo-SignalJson -InputObject $tree)
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'complete'
            $result.findings[0].title | Should -BeExactly 'Defender for Cloud secure score: 21.3 of 40 (53.2 percent)'
        }
    }

    Context 'the request' {

        It 'asks the list of the secure scores of the subscription at the api-version of the library, with no filter and no parameter, and with nothing else' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-list.json')
            $null = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $script:Fake.Calls | Should -HaveCount 1
            $script:Fake.Calls[0].Uri | Should -BeExactly "$script:RequestPath`?api-version=2020-01-01"
            $script:Fake.Calls[0].Parameter | Should -BeNullOrEmpty
            ($script:Fake.Calls[0].Bound -join ',') | Should -BeExactly 'Context,Uri'
            $script:Fake.Calls[0].Method | Should -BeNullOrEmpty
        }

        It 'writes the subscription of the context in lower case' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-list.json')
            $context = $script:Context.PSObject.Copy()
            $context.SubscriptionId = '00000000-0000-0000-0000-00000000000A'
            $null = Invoke-SecureScoreSignal -Context $context -Options @{}
            $script:Fake.Calls[0].Uri | Should -BeExactly '/subscriptions/00000000-0000-0000-0000-00000000000a/providers/Microsoft.Security/secureScores?api-version=2020-01-01'
        }

        It 'answers unavailable(engine-error) with no finding and no source and makes no call when the context holds no subscription that is a GUID: <Title>' -ForEach $script:NoSubscriptionCase {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-list.json')
            $context = $script:Context.PSObject.Copy()
            $context.SubscriptionId = $Value
            $result = Invoke-SecureScoreSignal -Context $context -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'engine-error'
            @($result.findings) | Should -HaveCount 0
            @($result.module.sources) | Should -HaveCount 0
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'reads no file and writes none, and changes neither the context nor the options' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-list.json')
            $before = ConvertTo-Json -InputObject $script:Context -Depth 6 -Compress
            $options = @{ timeoutMinutes = 30 }
            $null = Invoke-SecureScoreSignal -Context $script:Context -Options $options
            Test-Path -LiteralPath $script:Directory | Should -BeFalse
            ConvertTo-Json -InputObject $script:Context -Depth 6 -Compress | Should -BeExactly $before
            @($options.Keys) | Should -Be @('timeoutMinutes')
        }
    }

    Context 'an answer that cannot give the score' {

        It 'is unavailable(input-format) with no scope and no finding when the list has no item named ascScore' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-no-ascscore.json')
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $check = Test-StageModuleResult -Result $result
            $check.Valid | Should -BeTrue
            @($check.Warnings) | Should -HaveCount 1
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
            $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
            @($result.findings) | Should -HaveCount 0
            @($result.module.sources) | Should -Be @('Microsoft.Security@2020-01-01')
        }

        It 'is unavailable(input-format) for an item that has another name: <Title>' -ForEach $script:OtherNameCase {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (New-SignalScorePage -Name $Name)
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
            @($result.findings) | Should -HaveCount 0
        }

        It 'is unavailable(input-format) for an empty list' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (New-SignalScorePage -Empty)
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
        }

        It 'is unavailable(input-format) with no finding for the fixture whose maximum is zero' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-max-zero.json')
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
            @($result.findings) | Should -HaveCount 0
        }

        It 'is unavailable(input-format) with no finding for numbers that cannot be a score: <Title>' -ForEach $script:ScoreRefused {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (New-SignalScorePage -Current $Current -Max $Max)
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
            @($result.findings) | Should -HaveCount 0
        }

        It 'is unavailable(input-format) when the item has no properties, no score or a score that is no record' -ForEach @(
            @{ Title = 'no properties'; Item = '{"name":"ascScore"}' }
            @{ Title = 'properties that are a text'; Item = '{"name":"ascScore","properties":"x"}' }
            @{ Title = 'no score'; Item = '{"name":"ascScore","properties":{"displayName":"x"}}' }
            @{ Title = 'a score that is a number'; Item = '{"name":"ascScore","properties":{"score":5}}' }
            @{ Title = 'a score with no maximum'; Item = '{"name":"ascScore","properties":{"score":{"current":5}}}' }
            @{ Title = 'a score with no current value'; Item = '{"name":"ascScore","properties":{"score":{"max":5}}}' }
        ) {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json ('{"value":[' + $Item + ']}')
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
        }

        It 'is unavailable(input-format) for a first page that is no list: <Title>' -ForEach $script:NoListCase {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json $Body
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
            @($result.findings) | Should -HaveCount 0
        }
    }

    Context 'the pages, the page bound and the deadline' {

        It 'finds the item on the second page: complete, two calls, and the second call asks with the skip token of the link and not with its host' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Times 1 -Json (New-SignalScorePage -Name 'otherScore' -Link)
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Parameter @{ '$skiptoken' = '^p2$' } -Json (New-SignalScorePage)
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'complete'
            $script:Fake.Calls | Should -HaveCount 2
            $script:Fake.Calls[1].Parameter['$skiptoken'] | Should -BeExactly 'p2'
            $script:Fake.Calls[1].Uri | Should -BeExactly "$script:RequestPath`?api-version=2020-01-01"
            $result.findings[0].title | Should -BeExactly 'Defender for Cloud secure score: 16.33 of 35 (46.7 percent)'
        }

        It 'is complete after one call when the first page holds the item and a link that is never read, even a link that the rule refuses' {
            $page = ConvertFrom-SignalJsonText -Text (New-SignalScorePage -Link)
            $page['nextLink'] = 'http://arm.example.invalid/elsewhere'
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (ConvertTo-SignalJson -InputObject $page)
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'complete'
            $script:Fake.Calls | Should -HaveCount 1
        }

        It 'is partial with item-limit, nothing inspected and one skipped, when the item is on none of the five pages and a link is still open' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (New-SignalScorePage -Name 'otherScore' -Link)
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'item-limit'
            $result.coverage.scope.unit | Should -BeExactly 'score'
            $result.coverage.scope.total | Should -Be 1
            $result.coverage.scope.inspected | Should -Be 0
            $result.coverage.scope.skipped | Should -Be 1
            $result.coverage.scope.timedOut | Should -Be 0
            $result.coverage.scope.failed | Should -Be 0
            $result.coverage.fraction | Should -Be 0
            @($result.findings) | Should -HaveCount 0
            $script:Fake.Calls | Should -HaveCount 5
        }

        It 'is complete when the item is on the fifth page, the last page that the bound allows' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Times 4 -Json (New-SignalScorePage -Name 'otherScore' -Link)
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (New-SignalScorePage -Link)
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $script:Fake.Calls | Should -HaveCount 5
            $result.coverage.state | Should -BeExactly 'complete'
        }

        It 'is partial with timeout, nothing inspected and one timed out, when the deadline passes after a page that does not hold the item; the item is not there' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Times 1 -Json (New-SignalScorePage -Name 'otherScore' -Link)
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Deadline
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'timeout'
            $result.coverage.scope.total | Should -Be 1
            $result.coverage.scope.inspected | Should -Be 0
            $result.coverage.scope.timedOut | Should -Be 1
            @($result.findings) | Should -HaveCount 0
        }

        It 'is unavailable(timeout) with no scope when the deadline passes before any page' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Deadline
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'timeout'
            $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
        }

        It 'is partial with input-format, nothing inspected and one failed, when a link is refused (<Title>) and the item has not been seen' -ForEach $script:BadLinkCase {
            $page = ConvertFrom-SignalJsonText -Text (New-SignalScorePage -Name 'otherScore' -Link)
            $page['nextLink'] = $Link
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (ConvertTo-SignalJson -InputObject $page)
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'input-format'
            $result.coverage.scope.total | Should -Be 1
            $result.coverage.scope.inspected | Should -Be 0
            $result.coverage.scope.failed | Should -Be 1
            $script:Fake.Calls | Should -HaveCount 1
        }

        It 'is partial with input-format and one failed when a later page is no list and the item has not been seen' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Times 1 -Json (New-SignalScorePage -Name 'otherScore' -Link)
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json '{"count":0}'
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'input-format'
            $result.coverage.scope.failed | Should -Be 1
        }

        It 'is complete when the item was found before the cut: a later failure or deadline is never asked for' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Times 1 -Json (New-SignalScorePage -Link)
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Deadline
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.state | Should -BeExactly 'complete'
            $script:Fake.Calls | Should -HaveCount 1
        }
    }

    Context 'the failures' {

        It 'is unavailable(role) with one info finding of the category configuration that names the role Reader at the scope of the subscription, for a 403 on the first page' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Status 403 -Code 'AuthorizationFailed'
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $check = Test-StageModuleResult -Result $result
            $check.Valid | Should -BeTrue
            @($check.Warnings) | Should -HaveCount 0
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'role'
            @($result.findings) | Should -HaveCount 1
            $result.findings[0].id | Should -BeExactly 'secure-score-signal-role-missing'
            $result.findings[0].severity | Should -BeExactly 'info'
            $result.findings[0].category | Should -BeExactly 'configuration'
            $result.findings[0].title | Should -BeExactly 'The built-in role Reader is missing at the scope of the subscription.'
            @($result.module.sources) | Should -Be @('Microsoft.Security@2020-01-01')
        }

        It 'gives the same answer for a 403 on a later page' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Times 1 -Json (New-SignalScorePage -Name 'otherScore' -Link)
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Status 403
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.reason | Should -BeExactly 'role'
            @($result.findings) | Should -HaveCount 1
            $result.findings[0].id | Should -BeExactly 'secure-score-signal-role-missing'
        }

        It 'is unavailable(engine-error) with no finding for <Title>, and throws nothing' -ForEach $script:OtherFailureCase {
            if ($Plain) { Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Plain }
            else { Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Status $Status }
            $thrown = $null
            $result = $null
            try { $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{} }
            catch { $thrown = $_ }
            $thrown | Should -BeNullOrEmpty
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'engine-error'
            @($result.findings) | Should -HaveCount 0
        }

        It 'keeps no text of a failure: an exception of another type with a canary in its message is not in the result' {
            Mock Invoke-ScanAzRest -ModuleName ScoreSignals -MockWith { throw [System.InvalidOperationException]::new('the failure names CANARYNAME') }
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.coverage.reason | Should -BeExactly 'engine-error'
            (ConvertTo-Json -InputObject $result -Depth 12) | Should -Not -Match 'CANARYNAME'
        }
    }

    Context 'the options, -Preflight and the clock' {

        It 'accepts the options that the descriptor declares: none, and a timeout inside the range' -ForEach @(
            @{ Option = @{} }
            @{ Option = @{ timeoutMinutes = 1 } }
            @{ Option = @{ timeoutMinutes = 240 } }
        ) {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-list.json')
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options $Option
            $result.coverage.state | Should -BeExactly 'complete'
        }

        It 'is unavailable(customer-config) with no call for an option that cannot be used: <Title>' -ForEach $script:OptionRefusedCase {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-list.json')
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options $Option
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'customer-config'
            @($result.module.sources) | Should -HaveCount 0
            $script:Fake.Calls | Should -HaveCount 0
        }

        It 'returns the one prerequisite row for -Preflight, makes no call and writes nothing' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-list.json')
            $row = Invoke-SecureScoreSignal -Context $script:Context -Options @{} -Preflight
            @($row.PSObject.Properties.Name) | Should -Be @('id', 'ok', 'kind', 'message')
            $row.id | Should -BeExactly 'customer-config'
            $row.ok | Should -BeTrue
            $script:Fake.Calls | Should -HaveCount 0
            Test-Path -LiteralPath $script:Directory | Should -BeFalse
        }

        It 'takes the start and the end of the run from the clock of the module' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-list.json')
            $script:Readings = [System.Collections.Generic.Queue[datetimeoffset]]::new()
            $script:Readings.Enqueue($script:T0)
            $script:Readings.Enqueue($script:T0.AddMilliseconds(1500))
            Mock Get-SignalNow -ModuleName ScoreSignals -MockWith { $script:Readings.Dequeue() }
            $result = Invoke-SecureScoreSignal -Context $script:Context -Options @{}
            $result.durationMs | Should -Be 1500
            $result.startedAt | Should -Match '^2026-11-12T03:00:00\.0000000Z$'
        }

        It 'gives the same result twice for the same answer' {
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json (Get-SignalFixtureText -Name 'securescore-list.json')
            $one = ConvertTo-Json -InputObject (Invoke-SecureScoreSignal -Context $script:Context -Options @{}) -Depth 12
            $two = ConvertTo-Json -InputObject (Invoke-SecureScoreSignal -Context $script:Context -Options @{}) -Depth 12
            $two | Should -BeExactly $one
        }
    }

    Context 'no name and no id reaches a result' {

        It 'writes no id, no name, no GUID, no host and no URL of the answer into the result' {
            $names = @{ 3 = Get-SignalCanaryName -Prefix 'sc' }
            $tree = Get-SignalTree -Name 'securescore-list.json'
            $tree['value'][0]['properties']['displayName'] = $names[3]
            $tree['value'][0]['id'] = '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/' + $names[3] + '/providers/Microsoft.Security/secureScores/ascScore'
            $text = ConvertTo-SignalJson -InputObject $tree
            $text | Should -Match ([regex]::Escape($names[3]))
            Add-SignalRoute -Fake $script:Fake -Path $script:ScorePath -Json $text
            $json = Get-SignalResultLeakText -Result (Invoke-SecureScoreSignal -Context $script:Context -Options @{})
            $json | Should -Not -Match ([regex]::Escape($names[3]))
            @(Get-SignalFixtureLeakClass -Text $json -KnownName @($names[3])) | Should -HaveCount 0
            $json | Should -Not -Match '/subscriptions/'
            $json | Should -Not -Match 'ASC score'
        }
    }
}

Describe 'Invoke-SecureScoreSignal through the real wrapper (a stand-in for az that records what it is asked)' {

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

    It 'calls az rest with the method get, the path of the subscription, the api-version of the library and no other parameter, and nothing else' {
        $context = New-SignalContext -ArtifactsDir $script:Directory
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Json = (Get-SignalFixtureText -Name 'securescore-list.json') })
        $result = Invoke-SecureScoreSignal -Context $context -Options @{}
        $calls = Get-SignalAzCall
        $calls | Should -HaveCount 1
        @(Get-SignalCallProblem -Call $calls) | Should -HaveCount 0
        $calls[0].Url | Should -BeExactly "/subscriptions/$script:Zero/providers/Microsoft.Security/secureScores?api-version=2020-01-01"
        $calls[0].UriParameter | Should -BeNullOrEmpty
        $result.coverage.state | Should -BeExactly 'complete'
        $result.findings[0].title | Should -BeExactly 'Defender for Cloud secure score: 21.3 of 40 (53.2 percent)'
    }

    It 'is unavailable(role) when the real parser reads a Forbidden error line, unavailable(timeout) with no call when the deadline has passed, and unavailable(engine-error) for a plain error' {
        $failure = Get-SignalFixture -Name 'role-failure.json'
        $line = 'ERROR: Forbidden({"error":{"code":"' + $failure.code + '","message":"redacted"}})'
        $context = New-SignalContext -ArtifactsDir $script:Directory
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Error = $line })
        $role = Invoke-SecureScoreSignal -Context $context -Options @{}
        $role.coverage.reason | Should -BeExactly 'role'
        Disable-SignalAzStandIn -State $script:Stand
        $script:Stand = Enable-SignalAzStandIn -Answer @()
        $late = New-SignalContext -ArtifactsDir $script:Directory -DeadlineUtc ([datetime]::UtcNow.AddSeconds(-5))
        $timeout = Invoke-SecureScoreSignal -Context $late -Options @{}
        $timeout.coverage.reason | Should -BeExactly 'timeout'
        $calls = Get-SignalAzCall
        $calls | Should -HaveCount 0
        Disable-SignalAzStandIn -State $script:Stand
        $script:Stand = Enable-SignalAzStandIn -Answer @(@{ Plain = $true })
        $plain = Invoke-SecureScoreSignal -Context $context -Options @{}
        $plain.coverage.reason | Should -BeExactly 'engine-error'
    }
}
