#Requires -Version 7.4

# ScoreSignals.psm1, the rules that the three modules share: the next link, the options and the prerequisite row, the test for a path that is a
# network read, the failure policy and the builder of a result. Nothing here calls Azure.

BeforeDiscovery {
    $script:OptionOk = @(
        @{ Title = 'no option at all'; Module = 'advisor-signal'; Option = @{} }
        @{ Title = 'no option at all'; Module = 'secure-score-signal'; Option = @{} }
        @{ Title = 'a timeout of 15 minutes'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = 15 } }
        @{ Title = 'a timeout of 1 minute, the lower end of the range'; Module = 'secure-score-signal'; Option = @{ timeoutMinutes = 1 } }
        @{ Title = 'a timeout of 240 minutes, the upper end of the range'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = 240 } }
        @{ Title = 'a timeout that is a [long]'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = [long]30 } }
        @{ Title = 'a timeout that is a whole [double]'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = [double]30 } }
        @{ Title = 'a timeout that is a [decimal]'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = [decimal]30 } }
    )
    $script:OptionRefused = @(
        @{ Title = 'a timeout of 0'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = 0 }; Name = 'timeoutMinutes'; Kind = 'invalid' }
        @{ Title = 'a timeout of 241, one above the range'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = 241 }; Name = 'timeoutMinutes'; Kind = 'invalid' }
        @{ Title = 'a timeout of 240.5'; Module = 'secure-score-signal'; Option = @{ timeoutMinutes = 240.5 }; Name = 'timeoutMinutes'; Kind = 'invalid' }
        @{ Title = 'a negative timeout'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = -1 }; Name = 'timeoutMinutes'; Kind = 'invalid' }
        @{ Title = 'a timeout of 15.5'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = 15.5 }; Name = 'timeoutMinutes'; Kind = 'invalid' }
        @{ Title = 'a timeout that is text'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = '15' }; Name = 'timeoutMinutes'; Kind = 'invalid' }
        @{ Title = 'a timeout that is a Boolean'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = $true }; Name = 'timeoutMinutes'; Kind = 'invalid' }
        @{ Title = 'a timeout that is $null'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = $null }; Name = 'timeoutMinutes'; Kind = 'invalid' }
        @{ Title = 'a timeout that is not a number'; Module = 'secure-score-signal'; Option = @{ timeoutMinutes = [double]::NaN }; Name = 'timeoutMinutes'; Kind = 'invalid' }
        @{ Title = 'a timeout that is infinite'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = [double]::PositiveInfinity }; Name = 'timeoutMinutes'; Kind = 'invalid' }
        @{ Title = 'a timeout that is a list'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = @(15) }; Name = 'timeoutMinutes'; Kind = 'invalid' }
        @{ Title = 'an option that the module does not have'; Module = 'advisor-signal'; Option = @{ other = 1 }; Name = 'unknown-option'; Kind = 'unknown' }
        @{ Title = 'a key in another letter case'; Module = 'advisor-signal'; Option = @{ TimeoutMinutes = 15 }; Name = 'unknown-option'; Kind = 'unknown' }
        @{ Title = 'the key of the benchmark file on a module that reads Azure'; Module = 'advisor-signal'; Option = @{ resultPath = 'x' }; Name = 'unknown-option'; Kind = 'unknown' }
        @{ Title = 'the key of the benchmark file on the secure score'; Module = 'secure-score-signal'; Option = @{ resultPath = 'x' }; Name = 'unknown-option'; Kind = 'unknown' }
        @{ Title = 'a key that is a number'; Module = 'advisor-signal'; Option = @{ 1 = 2 }; Name = 'unknown-option'; Kind = 'unknown' }
        @{ Title = 'a good key and an unknown one'; Module = 'advisor-signal'; Option = @{ timeoutMinutes = 15; other = 1 }; Name = 'unknown-option'; Kind = 'unknown' }
    )
    $script:PathOk = @(
        @{ Title = 'an absolute Windows path'; Path = 'C:\files\benchmark.json' }
        @{ Title = 'an absolute path with forward slashes'; Path = 'C:/files/benchmark.json' }
        @{ Title = 'an absolute Linux path'; Path = '/mnt/data/benchmark.json' }
        @{ Title = 'a relative path'; Path = './benchmark.json' }
        @{ Title = 'a bare file name'; Path = 'benchmark.json' }
        @{ Title = 'a path with one leading backslash'; Path = '\files\benchmark.json' }
        @{ Title = 'a path with a double slash inside it'; Path = 'C:\files//benchmark.json' }
        @{ Title = 'a path with a drive of a PowerShell drive name'; Path = 'TestDrive:\benchmark.json' }
    )
    $script:PathNetwork = @(
        @{ Title = 'a UNC path'; Path = '\\server\share\benchmark.json'; Network = $true }
        @{ Title = 'a UNC path with forward slashes'; Path = '//server/share/benchmark.json'; Network = $true }
        @{ Title = 'a URL'; Path = 'https://example.invalid/benchmark.json'; Network = $true }
        @{ Title = 'a text with a scheme separator inside it'; Path = 'C:\files\a://b.json'; Network = $true }
        @{ Title = 'a path with the extended prefix'; Path = '\\?\C:\files\benchmark.json'; Network = $true }
        @{ Title = 'a file URL'; Path = 'file:///C:/files/benchmark.json'; Network = $true }
        @{ Title = 'an absolute Windows path'; Path = 'C:\files\benchmark.json'; Network = $false }
        @{ Title = 'an absolute Linux path'; Path = '/mnt/data/benchmark.json'; Network = $false }
        @{ Title = 'a path with one leading backslash'; Path = '\files\benchmark.json'; Network = $false }
        @{ Title = 'a path with one leading slash'; Path = '/files/benchmark.json'; Network = $false }
        @{ Title = 'a path with a double slash inside it'; Path = 'C:\files//benchmark.json'; Network = $false }
        @{ Title = 'a path with two backslashes inside it'; Path = 'C:\files\\benchmark.json'; Network = $false }
        @{ Title = 'a relative path'; Path = 'benchmark.json'; Network = $false }
        @{ Title = 'the empty text'; Path = ''; Network = $false }
    )
    $script:FailureMake = @(
        @{ Title = 'a refused uri'; Make = 'refused' }
        @{ Title = 'a plain exception'; Make = 'invalid-operation' }
        @{ Title = 'an exception of the base type'; Make = 'base' }
        @{ Title = 'an argument exception'; Make = 'argument' }
        @{ Title = 'a text'; Make = 'text' }
        @{ Title = '$null'; Make = 'null' }
    )
    $script:FailureRow = @(
        @{ Title = 'a 403'; Status = 403; Role = $true; State = 'unavailable'; Reason = 'role' }
        @{ Title = 'a 404'; Status = 404; Role = $false; State = 'unavailable'; Reason = 'engine-error' }
        @{ Title = 'a 401'; Status = 401; Role = $false; State = 'unavailable'; Reason = 'engine-error' }
        @{ Title = 'a 429'; Status = 429; Role = $false; State = 'unavailable'; Reason = 'engine-error' }
        @{ Title = 'a 500'; Status = 500; Role = $false; State = 'unavailable'; Reason = 'engine-error' }
        @{ Title = 'a status that is unknown'; Status = $null; Role = $false; State = 'unavailable'; Reason = 'engine-error' }
        @{ Title = 'a status of 403 that is text'; Status = '403'; Role = $false; State = 'unavailable'; Reason = 'engine-error' }
        @{ Title = 'a status of 403 that is a [double]'; Status = [double]403; Role = $false; State = 'unavailable'; Reason = 'engine-error' }
        @{ Title = 'a status of 402'; Status = 402; Role = $false; State = 'unavailable'; Reason = 'engine-error' }
        @{ Title = 'a status of 404 (the case that is not a role)'; Status = 404; Role = $false; State = 'unavailable'; Reason = 'engine-error' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreSignalsTestSupport.ps1')
    $script:Import = Import-SignalModule -Orchestrator
    $script:Zero = '00000000-0000-0000-0000-000000000000'
}

AfterAll {
    Remove-SignalModule -State $script:Import
}

Describe 'ConvertFrom-SignalNextLink: a next link is read for its path and its query only' {

    BeforeAll {
        $script:Path = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations'
        function Get-SignalLinkText {
            param([string]$Query, [string]$LinkPath = $script:Path, [string]$Scheme = 'https', [string]$Link = '')
            if ($Link.Length -gt 0) { return $Link }
            "${Scheme}://arm.example.invalid${LinkPath}?${Query}"
        }
        function Read-SignalLink {
            param([Parameter(Mandatory)][AllowEmptyString()][string]$Link, [string]$Path = $script:Path, [string]$ApiVersion = '2025-01-01')
            InModuleScope ScoreSignals -Parameters @{ Link = $Link; Path = $Path; ApiVersion = $ApiVersion } { param($Link, $Path, $ApiVersion) ConvertFrom-SignalNextLink -NextLink $Link -Path $Path -ApiVersion $ApiVersion }
        }
    }

    It 'gives the path and the api-version of the request as the uri, and the other parameters as UriParameter, never the host' {
        $next = Read-SignalLink -Link (Get-SignalLinkText -Query 'api-version=2025-01-01&$skiptoken=p2')
        $next | Should -Not -BeNullOrEmpty
        $next.Uri | Should -BeExactly ($script:Path + '?api-version=2025-01-01')
        $next.UriParameter | Should -BeOfType [hashtable]
        $next.UriParameter.Keys | Should -HaveCount 1
        $next.UriParameter['$skiptoken'] | Should -BeExactly 'p2'
        $next.Uri | Should -Not -Match 'example'
    }

    It 'keeps a filter that the link repeats, and every other parameter, in the hashtable' {
        $next = Read-SignalLink -Link (Get-SignalLinkText -Query "api-version=2025-01-01&`$filter=Category%20eq%20%27HighAvailability%27&`$skiptoken=p2")
        $next.UriParameter['$filter'] | Should -BeExactly "Category eq 'HighAvailability'"
        $next.UriParameter['$skiptoken'] | Should -BeExactly 'p2'
        $next.UriParameter.Keys | Should -HaveCount 2
    }

    It 'reads a link whose host is another host as the same link: the host is never taken from an answer' {
        $link = 'https://elsewhere.example.invalid' + $script:Path + '?api-version=2025-01-01&$skiptoken=p3'
        (Read-SignalLink -Link $link).Uri | Should -BeExactly ($script:Path + '?api-version=2025-01-01')
    }

    It 'decodes a value once' {
        (Read-SignalLink -Link (Get-SignalLinkText -Query 'api-version=2025-01-01&$skiptoken=a%2520b')).UriParameter['$skiptoken'] | Should -BeExactly 'a%20b'
        (Read-SignalLink -Link (Get-SignalLinkText -Query 'api-version=2025-01-01&$skiptoken=a%3Db')).UriParameter['$skiptoken'] | Should -BeExactly 'a=b'
    }

    It 'reads the path in any letter case, because a resource id is case-insensitive' {
        $link = Get-SignalLinkText -Query 'api-version=2025-01-01&$skiptoken=p2' -LinkPath $script:Path.ToUpperInvariant()
        (Read-SignalLink -Link $link) | Should -Not -BeNullOrEmpty
    }

    It 'reads the api-version name in any letter case and compares its value ordinally' {
        (Read-SignalLink -Link (Get-SignalLinkText -Query 'API-VERSION=2025-01-01&$skiptoken=p2')) | Should -Not -BeNullOrEmpty
    }

    It 'refuses <Title>' -ForEach @(
        @{ Title = 'another path'; Link = ''; Query = 'api-version=2025-01-01&$skiptoken=p2'; LinkPath = '/subscriptions/00000000-0000-0000-0000-000000000003/providers/Microsoft.Advisor/recommendations'; Scheme = 'https' }
        @{ Title = 'a path with a trailing slash'; Link = ''; Query = 'api-version=2025-01-01&$skiptoken=p2'; LinkPath = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations/'; Scheme = 'https' }
        @{ Title = 'a longer path'; Link = ''; Query = 'api-version=2025-01-01&$skiptoken=p2'; LinkPath = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations/x'; Scheme = 'https' }
        @{ Title = 'the path of the other read'; Link = ''; Query = 'api-version=2025-01-01&$skiptoken=p2'; LinkPath = '/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Security/secureScores'; Scheme = 'https' }
        @{ Title = 'another api-version'; Link = ''; Query = 'api-version=2023-01-01&$skiptoken=p2'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'a preview api-version'; Link = ''; Query = 'api-version=2025-01-01-preview&$skiptoken=p2'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'a query with no api-version'; Link = ''; Query = '$skiptoken=p2'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'an api-version given twice'; Link = ''; Query = 'api-version=2025-01-01&api-version=2025-01-01&$skiptoken=p2'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'a parameter given twice'; Link = ''; Query = 'api-version=2025-01-01&$skiptoken=p2&$skiptoken=p3'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'a parameter given twice in other letter case'; Link = ''; Query = 'api-version=2025-01-01&$skiptoken=p2&$SKIPTOKEN=p3'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'a parameter with no value sign'; Link = ''; Query = 'api-version=2025-01-01&skip'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'a parameter with no name'; Link = ''; Query = 'api-version=2025-01-01&=p2'; LinkPath = ''; Scheme = 'https' }
        @{ Title = 'a scheme that is not https'; Link = ''; Query = 'api-version=2025-01-01&$skiptoken=p2'; LinkPath = ''; Scheme = 'http' }
        @{ Title = 'a link with a fragment'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01&$skiptoken=p2#frag'; Query = ''; LinkPath = ''; Scheme = '' }
        @{ Title = 'a link with a space'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01&$skiptoken=p 2'; Query = ''; LinkPath = ''; Scheme = '' }
        @{ Title = 'a link with a line feed'; Link = "https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01&`$skiptoken=p2`n"; Query = ''; LinkPath = ''; Scheme = '' }
        @{ Title = 'a link with a backslash in place of the path'; Link = 'https://arm.example.invalid\subscriptions?api-version=2025-01-01'; Query = ''; LinkPath = ''; Scheme = '' }
        @{ Title = 'a link with a backslash in a value of its query, and nothing else wrong'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations?api-version=2025-01-01&$skiptoken=p\2'; Query = ''; LinkPath = ''; Scheme = '' }
        @{ Title = 'a link with no query'; Link = 'https://arm.example.invalid/subscriptions/00000000-0000-0000-0000-000000000000/providers/Microsoft.Advisor/recommendations'; Query = ''; LinkPath = ''; Scheme = '' }
        @{ Title = 'a link that is not a url'; Link = 'p2'; Query = ''; LinkPath = ''; Scheme = '' }
        @{ Title = 'the empty text'; Link = ''; Query = ''; LinkPath = ''; Scheme = '' }
    ) {
        $link = if ($Title -ceq 'the empty text') { '' } elseif ($Link.Length -gt 0) { $Link } else { Get-SignalLinkText -Query $Query -LinkPath $(if ($LinkPath.Length -gt 0) { $LinkPath } else { $script:Path }) -Scheme $Scheme }
        Read-SignalLink -Link $link | Should -BeNullOrEmpty
    }

    It 'refuses a link that is $null, a number or a list, and never throws for any of them' {
        foreach ($value in @($null, 5, @('https://example.org'), $true)) {
            $next = InModuleScope ScoreSignals -Parameters @{ Link = $value } { param($Link) ConvertFrom-SignalNextLink -NextLink $Link -Path '/p' -ApiVersion '1' }
            $next | Should -BeNullOrEmpty
        }
    }
}

Describe 'Get-SignalOption: one reader for the three modules' {

    It 'reads <Title> of <Module> as usable, with no path' -ForEach $script:OptionOk {
        $parsed = InModuleScope ScoreSignals -Parameters @{ Option = $Option; Module = $Module } { param($Option, $Module) Get-SignalOption -Option $Option -ModuleId $Module }
        $parsed.Problem | Should -BeNullOrEmpty
        $parsed.Kind | Should -BeNullOrEmpty
        $parsed.ResultPath | Should -BeNullOrEmpty
    }

    It 'refuses <Title> of <Module>, names <Name> and says <Kind>' -ForEach $script:OptionRefused {
        $parsed = InModuleScope ScoreSignals -Parameters @{ Option = $Option; Module = $Module } { param($Option, $Module) Get-SignalOption -Option $Option -ModuleId $Module }
        $parsed.Problem | Should -BeExactly $Name
        $parsed.Kind | Should -BeExactly $Kind
        $parsed.ResultPath | Should -BeNullOrEmpty
    }

    It 'reads <Title> as the result path of the benchmark file' -ForEach $script:PathOk {
        $parsed = InModuleScope ScoreSignals -Parameters @{ Path = $Path } { param($Path) Get-SignalOption -Option @{ resultPath = $Path } -ModuleId 'wara-benchmark' }
        $parsed.Problem | Should -BeNullOrEmpty
        $parsed.ResultPath | Should -BeExactly $Path
    }

    It 'says that the path is missing when the benchmark module is given no path: <Title>' -ForEach @(
        @{ Title = 'no option'; Option = @{} }
        @{ Title = 'a path that is $null'; Option = @{ resultPath = $null } }
        @{ Title = 'a path that is the empty text'; Option = @{ resultPath = '' } }
        @{ Title = 'a path that is white space'; Option = @{ resultPath = '   ' } }
        @{ Title = 'a timeout and no path'; Option = @{ timeoutMinutes = 15 } }
    ) {
        $parsed = InModuleScope ScoreSignals -Parameters @{ Option = $Option } { param($Option) Get-SignalOption -Option $Option -ModuleId 'wara-benchmark' }
        $parsed.Problem | Should -BeExactly 'resultPath'
        $parsed.Kind | Should -BeExactly 'missing'
        $parsed.ResultPath | Should -BeNullOrEmpty
    }

    It 'refuses the path <Title> of the benchmark module as invalid: <Why>' -ForEach @(
        @{ Title = 'a UNC path'; Value = '\\server\share\benchmark.json'; Why = 'a UNC path is a network read' }
        @{ Title = 'a UNC path with forward slashes'; Value = '//server/share/benchmark.json'; Why = 'a UNC path is a network read' }
        @{ Title = 'a URL'; Value = 'https://example.invalid/benchmark.json'; Why = 'no network' }
        @{ Title = 'a text with a scheme separator inside it'; Value = 'C:\files\a://b.json'; Why = 'no network' }
        @{ Title = 'a number'; Value = 5; Why = 'a path is text' }
        @{ Title = 'a Boolean'; Value = $true; Why = 'a path is text' }
        @{ Title = 'a list of one path'; Value = @('C:\files\benchmark.json'); Why = 'a path is text' }
        @{ Title = 'a text of 513 characters'; Value = ('C:\' + ('a' * 510)); Why = 'the bound is 512' }
    ) {
        $parsed = InModuleScope ScoreSignals -Parameters @{ Value = $Value } { param($Value) Get-SignalOption -Option @{ resultPath = $Value } -ModuleId 'wara-benchmark' }
        $parsed.Problem | Should -BeExactly 'resultPath'
        $parsed.Kind | Should -BeExactly 'invalid'
        $parsed.ResultPath | Should -BeNullOrEmpty
    }

    It 'accepts a path of 512 characters and refuses one of 513' {
        $edge = 'C:\' + ('a' * 509)
        $edge.Length | Should -Be 512
        (InModuleScope ScoreSignals -Parameters @{ Value = $edge } { param($Value) Get-SignalOption -Option @{ resultPath = $Value } -ModuleId 'wara-benchmark' }).Problem | Should -BeNullOrEmpty
        (InModuleScope ScoreSignals -Parameters @{ Value = ($edge + 'a') } { param($Value) Get-SignalOption -Option @{ resultPath = $Value } -ModuleId 'wara-benchmark' }).Problem | Should -BeExactly 'resultPath'
    }

    It 'checks the path before the timeout, and the timeout when the path is good' {
        $both = InModuleScope ScoreSignals { Get-SignalOption -Option @{ timeoutMinutes = 0 } -ModuleId 'wara-benchmark' }
        $both.Problem | Should -BeExactly 'resultPath'
        $late = InModuleScope ScoreSignals { Get-SignalOption -Option @{ resultPath = 'C:\f.json'; timeoutMinutes = 241 } -ModuleId 'wara-benchmark' }
        $late.Problem | Should -BeExactly 'timeoutMinutes'
        $late.ResultPath | Should -BeNullOrEmpty
        $good = InModuleScope ScoreSignals { Get-SignalOption -Option @{ resultPath = 'C:\f.json'; timeoutMinutes = 240 } -ModuleId 'wara-benchmark' }
        $good.Problem | Should -BeNullOrEmpty
        $good.ResultPath | Should -BeExactly 'C:\f.json'
    }

    It 'refuses an unknown key before it looks at a value, on every module' {
        foreach ($module in 'advisor-signal', 'secure-score-signal', 'wara-benchmark') {
            $parsed = InModuleScope ScoreSignals -Parameters @{ Module = $module } { param($Module) Get-SignalOption -Option @{ resultPath = 'C:\f.json'; timeoutMinutes = 15; sneaky = 1 } -ModuleId $Module }
            $parsed.Problem | Should -BeExactly 'unknown-option'
        }
    }

    It 'never changes the options it is given' {
        $option = @{ timeoutMinutes = 15; resultPath = 'C:\f.json' }
        [void](InModuleScope ScoreSignals -Parameters @{ Option = $option } { param($Option) Get-SignalOption -Option $Option -ModuleId 'wara-benchmark' })
        @($option.Keys | Sort-Object) | Should -Be @('resultPath', 'timeoutMinutes')
        $option['timeoutMinutes'] | Should -Be 15
        $option['resultPath'] | Should -BeExactly 'C:\f.json'
    }
}

Describe 'Test-SignalNetworkPath: a path that is a network read' {

    It 'says <Network> for <Title>' -ForEach $script:PathNetwork {
        $answer = InModuleScope ScoreSignals -Parameters @{ Path = $Path } { param($Path) Test-SignalNetworkPath -Text $Path }
        $answer | Should -BeOfType [bool]
        $answer | Should -Be $Network
    }
}

Describe 'Get-SignalPreflight: the one prerequisite row, which names an option and never a value' {

    It 'answers ok with the three members of a row and no remediation when the options can be used' {
        $row = InModuleScope ScoreSignals { Get-SignalPreflight -Parsed ([pscustomobject]@{ Problem = $null; Kind = $null; ResultPath = $null }) }
        @($row.PSObject.Properties.Name) | Should -Be @('id', 'ok', 'kind', 'message')
        $row.id | Should -BeExactly 'customer-config'
        $row.kind | Should -BeExactly 'customer-config'
        $row.ok | Should -BeOfType [bool]
        $row.ok | Should -BeTrue
        $row.message | Should -BeExactly 'The options can be used.'
    }

    It 'answers not ok with a remediation for <Title>' -ForEach @(
        @{ Title = 'an option that cannot be used'; Name = 'timeoutMinutes'; Kind = 'invalid'; Message = 'The option timeoutMinutes cannot be used.' }
        @{ Title = 'a path that cannot be used'; Name = 'resultPath'; Kind = 'invalid'; Message = 'The option resultPath cannot be used.' }
        @{ Title = 'a path that is not given'; Name = 'resultPath'; Kind = 'missing'; Message = 'The option resultPath is not given.' }
        @{ Title = 'an option that the module does not have'; Name = 'unknown-option'; Kind = 'unknown'; Message = 'An option that the module does not have was given.' }
    ) {
        $row = InModuleScope ScoreSignals -Parameters @{ Name = $Name; Kind = $Kind } { param($Name, $Kind) Get-SignalPreflight -Parsed ([pscustomobject]@{ Problem = $Name; Kind = $Kind; ResultPath = $null }) }
        @($row.PSObject.Properties.Name) | Should -Be @('id', 'ok', 'kind', 'message', 'remediation')
        $row.id | Should -BeExactly 'customer-config'
        $row.ok | Should -BeFalse
        $row.ok | Should -BeOfType [bool]
        $row.message | Should -BeExactly $Message
        $row.remediation | Should -BeOfType [string]
        $row.remediation.Length | Should -BeGreaterThan 20
    }

    It 'never holds the value of an option in the row: a path with a name in it is not in the message or the remediation' {
        $name = Get-SignalCanaryName -Prefix 'srv-'
        $parsed = InModuleScope ScoreSignals -Parameters @{ Value = "\\$name\share\f.json" } { param($Value) Get-SignalOption -Option @{ resultPath = $Value } -ModuleId 'wara-benchmark' }
        $row = InModuleScope ScoreSignals -Parameters @{ Parsed = $parsed } { param($Parsed) Get-SignalPreflight -Parsed $Parsed }
        $row.ok | Should -BeFalse
        ($row | ConvertTo-Json -Compress) | Should -Not -Match ([regex]::Escape($name))
    }
}

Describe 'Resolve-SignalFailure: every failure is a result, and a 403 names the role' {

    BeforeAll {
        function Get-SignalPlanFailure {
            param([Parameter(Mandatory)][string]$Module, [AllowNull()][object]$Failure)
            InModuleScope ScoreSignals -Parameters @{ Module = $Module; Failure = $Failure } {
                param($Module, $Failure)
                $plan = Initialize-SignalPlan -ModuleId $Module
                $plan.State = 'partial'
                $plan.Scope = @{ unit = 'recommendation'; total = 3; inspected = 2; skipped = 0; timedOut = 0; failed = 1 }
                $plan.Finding.Add(@{ id = 'advisor-1'; severity = 'low'; category = 'availability'; title = 'a finding that was read before' })
                Resolve-SignalFailure -Plan $plan -Failure $Failure
                $plan
            }
        }
        function New-SignalTypedFailure {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([AllowNull()][object]$Status)
            [ScanAzRestFailed]::new(1, $Status, 'AuthorizationFailed', [string[]]@(), 'a failure')
        }
        function New-SignalPlainFailure {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Make)
            switch ($Make) {
                'refused' { [ScanAzRestRefused]::new('The parameter -Uri cannot be passed to az safely.') }
                'invalid-operation' { [System.InvalidOperationException]::new('az was called: the contract suite must not reach Azure') }
                'base' { [System.Exception]::new('something') }
                'argument' { [System.ArgumentException]::new('something') }
                'text' { 'a failure that is only text' }
                default { $null }
            }
        }
    }

    It 'turns <Title> of the module <Module> into <State> with the reason <Reason> and drops what was read before' -ForEach @(
        foreach ($module in 'advisor-signal', 'secure-score-signal') { foreach ($failureCase in $script:FailureRow) { @{ Module = $module; Title = $failureCase.Title; Status = $failureCase.Status; Role = $failureCase.Role; State = $failureCase.State; Reason = $failureCase.Reason } } }
    ) {
        $plan = Get-SignalPlanFailure -Module $Module -Failure (New-SignalTypedFailure -Status $Status)
        $plan.State | Should -BeExactly $State
        $plan.Reason | Should -BeExactly $Reason
        $plan.Scope | Should -BeNullOrEmpty
        if ($Role) { $plan.Finding | Should -HaveCount 1 }
        else { $plan.Finding | Should -HaveCount 0 }
    }

    It 'gives the finding of a missing role the id of its module, the severity info, the category configuration, a title that names the role Reader at the scope of the subscription, and a remediation that says who grants it' -ForEach @(
        @{ Module = 'advisor-signal' }
        @{ Module = 'secure-score-signal' }
    ) {
        $plan = Get-SignalPlanFailure -Module $Module -Failure (New-SignalTypedFailure -Status 403)
        $finding = $plan.Finding[0]
        $finding['id'] | Should -BeExactly "$Module-role-missing"
        $finding['severity'] | Should -BeExactly 'info'
        $finding['category'] | Should -BeExactly 'configuration'
        $finding['category'] | Should -Not -BeExactly 'advisory'
        $finding['title'] | Should -BeExactly 'The built-in role Reader is missing at the scope of the subscription.'
        $finding['remediation'] | Should -Match '\bowner\b'
        $finding['remediation'] | Should -Match 'Reader'
        $finding['remediation'] | Should -Match 'scope of the subscription'
        @($finding.Keys | Sort-Object) | Should -Be @('category', 'id', 'remediation', 'severity', 'title')
    }

    It 'turns the deadline into unavailable with the reason timeout, with no finding' {
        $failure = [ScanDeadlineExceeded]::new('The module deadline passed before the request was sent.')
        $plan = Get-SignalPlanFailure -Module 'advisor-signal' -Failure $failure
        $plan.State | Should -BeExactly 'unavailable'
        $plan.Reason | Should -BeExactly 'timeout'
        $plan.Finding | Should -HaveCount 0
        $plan.Scope | Should -BeNullOrEmpty
    }

    It 'turns <Title> into unavailable with the reason engine-error, with no finding' -ForEach $script:FailureMake {
        $plan = Get-SignalPlanFailure -Module 'secure-score-signal' -Failure (New-SignalPlainFailure -Make $Make)
        $plan.State | Should -BeExactly 'unavailable'
        $plan.Reason | Should -BeExactly 'engine-error'
        $plan.Finding | Should -HaveCount 0
    }

    It 'gives the benchmark module no role finding even for a 403, because it reads no Azure: it is an engine error' {
        $plan = Get-SignalPlanFailure -Module 'wara-benchmark' -Failure (New-SignalTypedFailure -Status 403)
        $plan.State | Should -BeExactly 'unavailable'
        $plan.Reason | Should -BeExactly 'engine-error'
        $plan.Finding | Should -HaveCount 0
    }
}

Describe 'Initialize-SignalPlan and Complete-SignalRun: the builder of a result' {

    BeforeAll {
        function Get-SignalPlanResult {
            param([Parameter(Mandatory)][string]$Module, [scriptblock]$Fill, [Parameter(Mandatory)][datetimeoffset]$Started, [Parameter(Mandatory)][datetimeoffset]$Completed, [hashtable]$Data = @{})
            $script:Clock = $Completed
            InModuleScope ScoreSignals -Parameters @{ Module = $Module; Fill = $Fill; Started = $Started; Data = $Data } {
                param($Module, $Fill, $Started, $Data)
                $plan = Initialize-SignalPlan -ModuleId $Module
                & $Fill $plan $Data
                Complete-SignalRun -Plan $plan -Started $Started
            }
        }
        $script:T0 = [datetimeoffset]::new(2026, 11, 12, 1, 0, 0, [timespan]::Zero)
    }

    BeforeEach {
        $script:Clock = $script:T0
        Mock Get-SignalNow -ModuleName ScoreSignals -MockWith { $script:Clock }
    }

    It 'starts a plan that is complete, has no reason, no scope, no finding and no source' {
        $plan = InModuleScope ScoreSignals { Initialize-SignalPlan -ModuleId 'advisor-signal' }
        $plan.ModuleId | Should -BeExactly 'advisor-signal'
        $plan.State | Should -BeExactly 'complete'
        $plan.Reason | Should -BeNullOrEmpty
        $plan.Scope | Should -BeNullOrEmpty
        $plan.Finding.Count | Should -Be 0
        $plan.Source.Count | Should -Be 0
    }

    It 'builds a complete result of <Module> that passes Test-StageModuleResult and says what it is: the stage score, the class metrics-collector, advisory, not required, no scores, no measurement' -ForEach @(
        @{ Module = 'advisor-signal' }
        @{ Module = 'secure-score-signal' }
        @{ Module = 'wara-benchmark' }
    ) {
        $result = Get-SignalPlanResult -Module $Module -Started $script:T0 -Completed $script:T0.AddSeconds(5) -Fill {
            param($plan)
            $plan.Scope = @{ unit = 'recommendation'; total = 2; inspected = 2; skipped = 0; timedOut = 0; failed = 0 }
            $plan.Finding.Add(@{ id = 'x-1'; severity = 'low'; category = 'availability'; title = 'a title' })
            $plan.Source.Add('Microsoft.Advisor@2025-01-01')
        }
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Errors) | Should -HaveCount 0
        @($check.Warnings) | Should -HaveCount 0
        $result.schemaVersion | Should -BeExactly '2.0'
        $result.stage | Should -BeExactly 'score'
        $result.module.id | Should -BeExactly $Module
        $result.module.version | Should -BeExactly '1.0.0'
        $result.module.class | Should -BeExactly 'metrics-collector'
        $result.module.maturity | Should -BeExactly 'ga'
        @($result.module.sources) | Should -Be @('Microsoft.Advisor@2025-01-01')
        $result.mode | Should -BeExactly 'advisory'
        $result.required | Should -BeFalse
        $result.PSObject.Properties.Name | Should -Not -Contain 'scores'
        @($result.measurements) | Should -HaveCount 0
        @($result.findings) | Should -HaveCount 1
        $result.coverage.state | Should -BeExactly 'complete'
        $result.coverage.fraction | Should -Be 1
        $result.coverage.scope.unit | Should -BeExactly 'recommendation'
    }

    It 'writes the start of the run and one reading of the clock for the end, and never an end before the start' {
        $result = Get-SignalPlanResult -Module 'advisor-signal' -Started $script:T0 -Completed $script:T0.AddSeconds(5) -Fill { param($plan) $plan.Scope = @{ unit = 'recommendation'; total = 0; inspected = 0; skipped = 0; timedOut = 0; failed = 0 } }
        $result.startedAt | Should -BeExactly '2026-11-12T01:00:00.0000000Z'
        $result.completedAt | Should -BeExactly '2026-11-12T01:00:05.0000000Z'
        $result.durationMs | Should -Be 5000
        $back = Get-SignalPlanResult -Module 'advisor-signal' -Started $script:T0 -Completed $script:T0.AddSeconds(-3) -Fill { param($plan) $plan.Scope = @{ unit = 'recommendation'; total = 0; inspected = 0; skipped = 0; timedOut = 0; failed = 0 } }
        $back.completedAt | Should -BeExactly '2026-11-12T01:00:00.0000000Z'
        $back.durationMs | Should -Be 0
    }

    It 'builds a partial result with its reason, its scope and a fraction of inspected over total, with no registry warning for a reason that is listed in the descriptor' -ForEach @(
        @{ Reason = 'timeout'; Total = 4; Inspected = 3 }
        @{ Reason = 'item-limit'; Total = 501; Inspected = 500 }
        @{ Reason = 'input-format'; Total = 11; Inspected = 7 }
        @{ Reason = 'not-assessed'; Total = 5; Inspected = 4 }
    ) {
        $result = Get-SignalPlanResult -Module 'advisor-signal' -Started $script:T0 -Completed $script:T0.AddSeconds(1) -Data @{ Reason = $Reason; Total = $Total; Inspected = $Inspected } -Fill {
            param($plan, $data)
            $plan.State = 'partial'
            $plan.Reason = $data.Reason
            $plan.Scope = @{ unit = 'recommendation'; total = $data.Total; inspected = $data.Inspected; skipped = 0; timedOut = 0; failed = 0 }
        }
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount 0
        $result.coverage.state | Should -BeExactly 'partial'
        $result.coverage.reason | Should -BeExactly $Reason
        $result.coverage.scope.total | Should -Be $Total
        $result.coverage.scope.inspected | Should -Be $Inspected
        $result.coverage.fraction | Should -BeGreaterThan 0
        [math]::Abs($result.coverage.fraction - ($Inspected / $Total)) | Should -BeLessThan 1e-9
    }

    It 'builds an unavailable result with its reason and no scope: <Reason> gives <Warnings> registry warning(s)' -ForEach @(
        @{ Reason = 'customer-config'; Warnings = 0 }
        @{ Reason = 'role'; Warnings = 0 }
        @{ Reason = 'timeout'; Warnings = 0 }
        @{ Reason = 'engine-error'; Warnings = 0 }
        @{ Reason = 'input-format'; Warnings = 1 }
    ) {
        $result = Get-SignalPlanResult -Module 'secure-score-signal' -Started $script:T0 -Completed $script:T0.AddSeconds(1) -Data @{ Reason = $Reason } -Fill { param($plan, $data) $plan.State = 'unavailable'; $plan.Reason = $data.Reason }
        $check = Test-StageModuleResult -Result $result
        $check.Valid | Should -BeTrue
        @($check.Warnings) | Should -HaveCount $Warnings
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly $Reason
        $result.coverage.fraction | Should -Be 0
        $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
    }

    It 'falls back to unavailable(engine-error) with no finding when the result cannot be built, and never throws (a finding with a severity that the stage-result contract does not know)' {
        $result = Get-SignalPlanResult -Module 'advisor-signal' -Started $script:T0 -Completed $script:T0.AddSeconds(1) -Fill {
            param($plan)
            $plan.Scope = @{ unit = 'recommendation'; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }
            $plan.Finding.Add(@{ id = 'advisor-1'; severity = 'severe'; category = 'availability'; title = 'a title' })
        }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.state | Should -BeExactly 'unavailable'
        $result.coverage.reason | Should -BeExactly 'engine-error'
        @($result.findings) | Should -HaveCount 0
        $result.module.id | Should -BeExactly 'advisor-signal'
        $result.stage | Should -BeExactly 'score'
    }

    It 'falls back the same way for a partial plan that has no scope' {
        $result = Get-SignalPlanResult -Module 'wara-benchmark' -Started $script:T0 -Completed $script:T0.AddSeconds(1) -Fill { param($plan) $plan.State = 'partial'; $plan.Reason = 'not-assessed' }
        (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
        $result.coverage.reason | Should -BeExactly 'engine-error'
    }
}

Describe 'Get-SignalNow: the one reading of the clock of the module' {

    It 'reads the clock in UTC, as a [datetimeoffset]' {
        $now = InModuleScope ScoreSignals { Get-SignalNow }
        $now | Should -BeOfType [datetimeoffset]
        $now.Offset | Should -Be ([timespan]::Zero)
        [math]::Abs(([datetimeoffset]::UtcNow - $now).TotalSeconds) | Should -BeLessThan 30
    }
}
