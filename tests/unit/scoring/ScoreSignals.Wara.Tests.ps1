#Requires -Version 7.4

# ScoreSignals.psm1, the module wara-benchmark: the benchmark file that the customer exported, read from disk and never written, no network, the size checked before the file is
# opened, strict UTF-8, one closed format (forge-benchmark-summary/1) and nothing else; and the whole run of Invoke-WaraBenchmark. No file of any other Well-Architected shape exists, so none is read. The files of
# the tests are written into the folder of the test (TestDrive) and nothing here calls Azure.

BeforeDiscovery {
    $script:OnWindows = $IsWindows
    $script:BadFileCase = @(
        @{ Title = 'no schema'; Edit = 'remove'; Path = @('schema'); Value = $null }
        @{ Title = 'a schema of another version'; Edit = 'set'; Path = @('schema'); Value = 'forge-benchmark-summary/2' }
        @{ Title = 'a schema in another letter case'; Edit = 'set'; Path = @('schema'); Value = 'Forge-Benchmark-Summary/1' }
        @{ Title = 'a schema with a trailing space'; Edit = 'set'; Path = @('schema'); Value = 'forge-benchmark-summary/1 ' }
        @{ Title = 'a schema that is a number'; Edit = 'set'; Path = @('schema'); Value = 1 }
        @{ Title = 'no assessedAt'; Edit = 'remove'; Path = @('assessedAt'); Value = $null }
        @{ Title = 'an assessedAt that is a number'; Edit = 'set'; Path = @('assessedAt'); Value = 20261028 }
        @{ Title = 'an assessedAt that is not a date'; Edit = 'set'; Path = @('assessedAt'); Value = 'yesterday' }
        @{ Title = 'an assessedAt that is a date that does not exist'; Edit = 'set'; Path = @('assessedAt'); Value = '2026-02-30T10:00:00Z' }
        @{ Title = 'an assessedAt that is a date with no time'; Edit = 'set'; Path = @('assessedAt'); Value = '2026-10-28' }
        @{ Title = 'an assessedAt that is $null'; Edit = 'set'; Path = @('assessedAt'); Value = $null }
        @{ Title = 'a source that is a number'; Edit = 'set'; Path = @('source'); Value = 7 }
        @{ Title = 'a source that is a list'; Edit = 'set'; Path = @('source'); Value = @('x') }
        @{ Title = 'no items'; Edit = 'remove'; Path = @('items'); Value = $null }
        @{ Title = 'items that are an object'; Edit = 'set'; Path = @('items'); Value = @{ a = 1 } }
        @{ Title = 'items that are a text'; Edit = 'set'; Path = @('items'); Value = 'x' }
        @{ Title = 'items that are $null'; Edit = 'set'; Path = @('items'); Value = $null }
        @{ Title = 'an item that is a text'; Edit = 'set'; Path = @('items', 0); Value = 'x' }
        @{ Title = 'an item that is a number'; Edit = 'set'; Path = @('items', 1); Value = 5 }
        @{ Title = 'an item that is $null'; Edit = 'set'; Path = @('items', 2); Value = $null }
        @{ Title = 'an item that is a list'; Edit = 'set'; Path = @('items', 3); Value = @('x') }
        @{ Title = 'an item with no id'; Edit = 'remove'; Path = @('items', 0, 'id'); Value = $null }
        @{ Title = 'an item with an empty id'; Edit = 'set'; Path = @('items', 0, 'id'); Value = '' }
        @{ Title = 'an item with an id of white space'; Edit = 'set'; Path = @('items', 1, 'id'); Value = '   ' }
        @{ Title = 'an item with an id that is a number'; Edit = 'set'; Path = @('items', 2, 'id'); Value = 5 }
        @{ Title = 'an item with no title'; Edit = 'remove'; Path = @('items', 0, 'title'); Value = $null }
        @{ Title = 'an item with an empty title'; Edit = 'set'; Path = @('items', 1, 'title'); Value = '' }
        @{ Title = 'an item with a title of white space'; Edit = 'set'; Path = @('items', 1, 'title'); Value = '  ' }
        @{ Title = 'an item with a title that is a number'; Edit = 'set'; Path = @('items', 4, 'title'); Value = 5 }
        @{ Title = 'an item with no impact'; Edit = 'remove'; Path = @('items', 0, 'impact'); Value = $null }
        @{ Title = 'an impact in capitals'; Edit = 'set'; Path = @('items', 1, 'impact'); Value = 'High' }
        @{ Title = 'an impact that is not listed'; Edit = 'set'; Path = @('items', 2, 'impact'); Value = 'critical' }
        @{ Title = 'an impact that is a number'; Edit = 'set'; Path = @('items', 3, 'impact'); Value = 3 }
        @{ Title = 'an impact that is $null'; Edit = 'set'; Path = @('items', 4, 'impact'); Value = $null }
        @{ Title = 'no status'; Edit = 'remove'; Path = @('items', 0, 'status'); Value = $null }
        @{ Title = 'a status in capitals'; Edit = 'set'; Path = @('items', 1, 'status'); Value = 'Compliant' }
        @{ Title = 'a status with a space instead of a hyphen'; Edit = 'set'; Path = @('items', 2, 'status'); Value = 'non compliant' }
        @{ Title = 'a status that is not listed'; Edit = 'set'; Path = @('items', 3, 'status'); Value = 'maybe' }
        @{ Title = 'a status that is a Boolean'; Edit = 'set'; Path = @('items', 4, 'status'); Value = $true }
        @{ Title = 'a status that is $null'; Edit = 'set'; Path = @('items', 4, 'status'); Value = $null }
    )
    $script:GoodFileCase = @(
        @{ Title = 'no source member'; Edit = 'remove'; Path = @('source'); Value = $null }
        @{ Title = 'a source that is $null'; Edit = 'set'; Path = @('source'); Value = $null }
        @{ Title = 'a source that is the empty text'; Edit = 'set'; Path = @('source'); Value = '' }
        @{ Title = 'a member that the format does not define at the root'; Edit = 'set'; Path = @('notes'); Value = 'ignored' }
        @{ Title = 'a member that the format does not define in an item'; Edit = 'set'; Path = @('items', 0, 'remediation'); Value = 'ignored' }
        @{ Title = 'an assessedAt with an offset'; Edit = 'set'; Path = @('assessedAt'); Value = '2026-10-28T09:30:00+01:00' }
        @{ Title = 'an assessedAt with fractions of a second'; Edit = 'set'; Path = @('assessedAt'); Value = '2026-10-28T09:30:00.1234567Z' }
        @{ Title = 'an assessedAt with no seconds'; Edit = 'set'; Path = @('assessedAt'); Value = '2026-10-28T09:30Z' }
    )
    $script:NetworkPathCase = @(
        @{ Title = 'a UNC path'; Path = '\\server\share\benchmark.json' }
        @{ Title = 'a UNC path with forward slashes'; Path = '//server/share/benchmark.json' }
        @{ Title = 'a URL'; Path = 'https://example.invalid/benchmark.json' }
        @{ Title = 'a file URL'; Path = 'file:///C:/files/benchmark.json' }
        @{ Title = 'a path with the extended prefix'; Path = '\\?\C:\files\benchmark.json' }
    )
    $script:NoPathCase = @(
        @{ Title = 'no option at all'; Option = @{} }
        @{ Title = 'a path of $null'; Option = @{ resultPath = $null } }
        @{ Title = 'a path that is the empty text'; Option = @{ resultPath = '' } }
        @{ Title = 'a path of white space'; Option = @{ resultPath = '   ' } }
    )
    $script:UnusablePathCase = @(
        @{ Title = 'a path that is a number'; Option = @{ resultPath = 5 } }
        @{ Title = 'a path that is a list'; Option = @{ resultPath = @('a.json') } }
        @{ Title = 'a path of 513 characters'; Option = @{ resultPath = ('C:\' + ('a' * 510)) } }
        @{ Title = 'an option that the module does not have'; Option = @{ resultPath = 'a.json'; other = 1 } }
        @{ Title = 'a timeout of 0'; Option = @{ resultPath = 'a.json'; timeoutMinutes = 0 } }
        @{ Title = 'a timeout of 241'; Option = @{ resultPath = 'a.json'; timeoutMinutes = 241 } }
    )
    $script:UnreadableCase = @(
        @{ Title = 'a text that is no JSON'; Text = 'this is not json' }
        @{ Title = 'a JSON text that is cut off'; Text = '{"schema":"forge-benchmark-summary/1","items":[' }
        @{ Title = 'the empty file'; Text = '' }
        @{ Title = 'a file of white space only'; Text = "  `r`n  " }
        @{ Title = 'a list at the top'; Text = '[1,2,3]' }
        @{ Title = 'a number at the top'; Text = '42' }
        @{ Title = 'a text at the top'; Text = '"forge-benchmark-summary/1"' }
        @{ Title = 'null at the top'; Text = 'null' }
        @{ Title = 'an empty object'; Text = '{}' }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreSignalsTestSupport.ps1')
    . (Join-Path $PSScriptRoot '..' '..' 'core-security' '_common.ps1')
    $script:Import = Import-SignalModule -Orchestrator
    $script:T0 = [datetimeoffset]::new(2026, 11, 12, 4, 0, 0, [timespan]::Zero)

    function Set-SignalTreeMember {
        # Sets or removes one member of a tree at a path of keys and indexes, in the tree that the test owns.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        param([Parameter(Mandatory)][object]$Tree, [Parameter(Mandatory)][object[]]$Path, [AllowNull()][object]$Value, [switch]$Remove)

        $node = $Tree
        for ($step = 0; $step -lt ($Path.Count - 1); $step++) { $node = $node[$Path[$step]] }
        $last = $Path[$Path.Count - 1]
        if ($Remove) { $node.Remove($last) }
        else { $node[$last] = $Value }
    }

    function New-SignalEditedFile {
        # A benchmark file of the folder of the test: the valid fixture with one edit, or the text that is given.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][string]$Folder, [string]$Edit = '', [object[]]$Path = @(), [AllowNull()][object]$Value = $null, [hashtable]$NameMap = @{}, [string]$Fixture = 'wara-valid.json')

        $tree = Get-SignalTree -Name $Fixture -NameMap $NameMap
        if ($Edit -ceq 'remove') { Set-SignalTreeMember -Tree $tree -Path $Path -Remove }
        elseif ($Edit -ceq 'set') { Set-SignalTreeMember -Tree $tree -Path $Path -Value $Value }
        New-SignalBenchmarkFile -Folder $Folder -Text (ConvertTo-SignalJson -InputObject $tree)
    }

    function Get-SignalFolderState {
        # What a folder holds, so that a test can show that a run changed nothing in it: the names, the lengths and the times of last writing.
        [CmdletBinding()]
        [OutputType([string])]
        param([Parameter(Mandatory)][string]$Folder)

        (Get-ChildItem -LiteralPath $Folder -Recurse -Force | Sort-Object FullName | ForEach-Object { '{0}|{1}|{2}' -f $_.FullName, $_.Length, $_.LastWriteTimeUtc.Ticks }) -join "`n"
    }

    function Get-SignalFindingTitle {
        [CmdletBinding()]
        [OutputType([string[]])]
        param([Parameter(Mandatory)][pscustomobject]$Result)

        [string[]]@($Result.findings | ForEach-Object { $_.title })
    }
}

AfterAll {
    Remove-SignalModule -State $script:Import
}

Describe 'Test-SignalInstant: an instant is a [datetime], a [datetimeoffset] or an ISO 8601 text with a time and a zone that is a real date' {

    It 'accepts <Title>' -ForEach @(
        @{ Title = 'a [datetime]'; Value = [datetime]::new(2026, 10, 28, 9, 30, 0, [System.DateTimeKind]::Utc) }
        @{ Title = 'a [datetimeoffset]'; Value = [datetimeoffset]::new(2026, 10, 28, 9, 30, 0, [timespan]::Zero) }
        @{ Title = 'a text with a Z'; Value = '2026-10-28T09:30:00Z' }
        @{ Title = 'a text with an offset'; Value = '2026-10-28T09:30:00+01:00' }
        @{ Title = 'a text with fractions of a second'; Value = '2026-10-28T09:30:00.123Z' }
        @{ Title = 'a text with no seconds'; Value = '2026-10-28T09:30Z' }
    ) {
        InModuleScope ScoreSignals -Parameters @{ Value = $Value } { param($Value) Test-SignalInstant -Value $Value } | Should -BeTrue
    }

    It 'refuses <Title>' -ForEach @(
        @{ Title = 'a date with no time'; Value = '2026-10-28' }
        @{ Title = 'a time with no zone'; Value = '2026-10-28T09:30:00' }
        @{ Title = 'a date that does not exist'; Value = '2026-02-30T10:00:00Z' }
        @{ Title = 'an hour that does not exist'; Value = '2026-10-28T25:00:00Z' }
        @{ Title = 'a word'; Value = 'yesterday' }
        @{ Title = 'a text with a trailing space'; Value = '2026-10-28T09:30:00Z ' }
        @{ Title = 'a number'; Value = 20261028 }
        @{ Title = 'a Boolean'; Value = $true }
        @{ Title = 'a list'; Value = @('2026-10-28T09:30:00Z') }
    ) {
        InModuleScope ScoreSignals -Parameters @{ Value = $Value } { param($Value) Test-SignalInstant -Value $Value } | Should -BeFalse
    }

    It 'refuses $null' {
        InModuleScope ScoreSignals { Test-SignalInstant -Value $null } | Should -BeFalse
    }
}

Describe 'ConvertFrom-SignalBenchmark: the one closed format of the benchmark file' {

    It 'gives the rows of the valid fixture, with the status, the severity rank and the texts that are used, and nothing that the module may not copy' {
        $tree = Get-SignalFixture -Name 'wara-valid.json'
        $rows = InModuleScope ScoreSignals -Parameters @{ Tree = $tree } { param($Tree) ConvertFrom-SignalBenchmark -Tree $Tree }
        $rows | Should -HaveCount 5
        @($rows | ForEach-Object { $_.Status }) | Should -Be @('non-compliant', 'non-compliant', 'compliant', 'non-compliant', 'not-assessed')
        @($rows | ForEach-Object { $_.Impact }) | Should -Be @('high', 'medium', 'low', 'low', 'medium')
        @($rows | ForEach-Object { $_.Title })[0] | Should -BeExactly 'Use zone redundancy for the production database'
        @($rows[0].PSObject.Properties.Name) | Should -Be @('Id', 'Title', 'Impact', 'Status')
    }

    It 'gives $null for a file that is not of the format: <Title>' -ForEach $script:BadFileCase {
        $tree = Get-SignalTree -Name 'wara-valid.json'
        if ($Edit -ceq 'remove') { Set-SignalTreeMember -Tree $tree -Path $Path -Remove }
        else { Set-SignalTreeMember -Tree $tree -Path $Path -Value $Value }
        $json = ConvertTo-SignalJson -InputObject $tree
        $parsed = ConvertFrom-Json -InputObject $json -Depth 30
        $rows = InModuleScope ScoreSignals -Parameters @{ Tree = $parsed } { param($Tree) , (ConvertFrom-SignalBenchmark -Tree $Tree) }
        $null -eq $rows | Should -BeTrue
    }

    It 'recognises the file with <Title>' -ForEach $script:GoodFileCase {
        $tree = Get-SignalTree -Name 'wara-valid.json'
        if ($Edit -ceq 'remove') { Set-SignalTreeMember -Tree $tree -Path $Path -Remove }
        else { Set-SignalTreeMember -Tree $tree -Path $Path -Value $Value }
        $parsed = ConvertFrom-Json -InputObject (ConvertTo-SignalJson -InputObject $tree) -Depth 30
        $rows = InModuleScope ScoreSignals -Parameters @{ Tree = $parsed } { param($Tree) ConvertFrom-SignalBenchmark -Tree $Tree }
        $rows | Should -HaveCount 5
    }

    It 'gives no row, and not $null, for a recognised file with an empty items list' {
        $tree = Get-SignalFixture -Name 'wara-empty-items.json'
        $rows = InModuleScope ScoreSignals -Parameters @{ Tree = $tree } { param($Tree) , (ConvertFrom-SignalBenchmark -Tree $Tree) }
        $null -eq $rows | Should -BeFalse
        @($rows).Count | Should -Be 0
    }
}

Describe 'the readers of the file: its length, its text and the path that names it' {

    BeforeAll {
        $script:Folder = Join-Path $TestDrive ('files-' + [guid]::NewGuid().ToString('N'))
        [void][System.IO.Directory]::CreateDirectory($script:Folder)
    }

    It 'gives the length of a file in bytes, 0 for an empty file, and $null for a path that is no file: a missing path, a folder, a name with a character that no path holds' {
        $file = Join-Path $script:Folder 'ten.bin'
        [System.IO.File]::WriteAllBytes($file, [byte[]]::new(10))
        $empty = Join-Path $script:Folder 'empty.bin'
        [System.IO.File]::WriteAllBytes($empty, [byte[]]::new(0))
        (InModuleScope ScoreSignals -Parameters @{ Path = $file } { param($Path) Get-SignalFileLength -Path $Path }) | Should -Be 10
        $zero = InModuleScope ScoreSignals -Parameters @{ Path = $empty } { param($Path) Get-SignalFileLength -Path $Path }
        $null -eq $zero | Should -BeFalse
        $zero | Should -Be 0
        foreach ($path in (Join-Path $script:Folder 'missing.bin'), $script:Folder) {
            $length = InModuleScope ScoreSignals -Parameters @{ Path = $path } { param($Path) Get-SignalFileLength -Path $Path }
            $null -eq $length | Should -BeTrue
        }
    }

    It 'reads UTF-8 text, drops a byte order mark, and reads a file of exactly the bound' {
        $plain = Join-Path $script:Folder 'plain.txt'
        [System.IO.File]::WriteAllBytes($plain, [System.Text.Encoding]::UTF8.GetBytes('abc' + [char]0x00E9))
        $bom = Join-Path $script:Folder 'bom.txt'
        [System.IO.File]::WriteAllBytes($bom, [byte[]](0xEF, 0xBB, 0xBF) + [System.Text.Encoding]::UTF8.GetBytes('abc'))
        $exact = Join-Path $script:Folder 'exact.txt'
        [System.IO.File]::WriteAllBytes($exact, [System.Text.Encoding]::ASCII.GetBytes('x' * 10))
        (InModuleScope ScoreSignals -Parameters @{ Path = $plain } { param($Path) Read-SignalFileText -Path $Path -MaxByte 10 }) | Should -BeExactly ('abc' + [char]0x00E9)
        (InModuleScope ScoreSignals -Parameters @{ Path = $bom } { param($Path) Read-SignalFileText -Path $Path -MaxByte 10 }) | Should -BeExactly 'abc'
        (InModuleScope ScoreSignals -Parameters @{ Path = $exact } { param($Path) Read-SignalFileText -Path $Path -MaxByte 10 }) | Should -BeExactly ('x' * 10)
    }

    It 'gives $null for a file that is one byte over the bound, even when it was asked for the bound only' {
        $over = Join-Path $script:Folder 'over.txt'
        [System.IO.File]::WriteAllBytes($over, [System.Text.Encoding]::ASCII.GetBytes('x' * 11))
        $text = InModuleScope ScoreSignals -Parameters @{ Path = $over } { param($Path) Read-SignalFileText -Path $Path -MaxByte 10 }
        $null -eq $text | Should -BeTrue
    }

    It 'throws for bytes that are no UTF-8, because the decoding is strict: a lone continuation byte, a cut sequence, a UTF-16 file' -ForEach @(
        @{ Title = 'a lone continuation byte'; Bytes = [byte[]](0x61, 0x80, 0x62) }
        @{ Title = 'a sequence that is cut off'; Bytes = [byte[]](0x61, 0xC3) }
        @{ Title = 'a UTF-16 file'; Bytes = [byte[]](0xFF, 0xFE, 0x61, 0x00) }
    ) {
        $file = Join-Path $script:Folder ('bad-' + [guid]::NewGuid().ToString('N') + '.txt')
        [System.IO.File]::WriteAllBytes($file, $Bytes)
        $caught = $null
        try { $null = InModuleScope ScoreSignals -Parameters @{ Path = $file } { param($Path) Read-SignalFileText -Path $Path -MaxByte 100 } }
        catch { $caught = $_ }
        $caught | Should -Not -BeNullOrEmpty
        $caught.Exception.GetBaseException() | Should -BeOfType ([System.Text.DecoderFallbackException])
    }

    It 'resolves a relative path against the current location of the session and a path of the file system as it is, and never reads the file' {
        $file = New-SignalBenchmarkFile -Folder $script:Folder -Name 'relative.json'
        $here = (Get-Location).Path
        try {
            Set-Location -LiteralPath $script:Folder
            $resolved = InModuleScope ScoreSignals { Resolve-SignalResultPath -Path 'relative.json' }
            $dotted = InModuleScope ScoreSignals { Resolve-SignalResultPath -Path ('.' + [System.IO.Path]::DirectorySeparatorChar + 'relative.json') }
        }
        finally { Set-Location -LiteralPath $here }
        $resolved | Should -BeExactly $file
        $dotted | Should -BeExactly $file
        (InModuleScope ScoreSignals -Parameters @{ Path = $file } { param($Path) Resolve-SignalResultPath -Path $Path }) | Should -BeExactly $file
    }

    It 'resolves a path of the form FileSystem::\\server\share to the UNC path that it names, so that the network rule sees it' -Skip:(-not $script:OnWindows) {
        $resolved = InModuleScope ScoreSignals { Resolve-SignalResultPath -Path 'FileSystem::\\server\share\benchmark.json' }
        $resolved | Should -BeExactly '\\server\share\benchmark.json'
        (InModuleScope ScoreSignals -Parameters @{ Text = $resolved } { param($Text) Test-SignalNetworkPath -Text $Text }) | Should -BeTrue
    }

    It 'says that a path whose root the system cannot look at (the extended form of a drive) is no network drive, and throws nothing' {
        foreach ($extended in '\\?\C:\benchmark.json', '\\.\C:\benchmark.json') {
            (InModuleScope ScoreSignals -Parameters @{ Path = $extended } { param($Path) Test-SignalNetworkDrive -Path $Path }) | Should -BeFalse
        }
    }

    It 'says that an ordinary local drive is no network drive, and that a path with no root is none' {
        $inside = InModuleScope ScoreSignals -Parameters @{ Path = (Join-Path $script:Folder 'x.json') } { param($Path) Test-SignalNetworkDrive -Path $Path }
        $inside | Should -BeFalse
        (InModuleScope ScoreSignals { Test-SignalNetworkDrive -Path 'relative.json' }) | Should -BeFalse
    }
}

Describe 'Invoke-WaraBenchmark: the benchmark file of the customer (the format is the one that the module defines, no real file was seen)' {

    BeforeEach {
        $script:Folder = Join-Path $TestDrive ('bench-' + [guid]::NewGuid().ToString('N'))
        [void][System.IO.Directory]::CreateDirectory($script:Folder)
        $script:Context = New-SignalContext -ArtifactsDir (Join-Path $script:Folder 'artifacts')
        $script:Clock = $script:T0
        Mock Get-SignalNow -ModuleName ScoreSignals -MockWith { $script:Clock }
        Mock Invoke-ScanAzRest -ModuleName ScoreSignals -MockWith { throw [System.InvalidOperationException]::new('the benchmark module must never reach Azure') }
    }

    Context 'the result of a run over the valid fixture' {

        It 'returns one valid result of the stage score, advisory and not required, partial because one item is not assessed, with no source, no score and no evidence' {
            $file = New-SignalBenchmarkFile -Folder $script:Folder
            $output = @(Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file })
            $output | Should -HaveCount 1
            $result = $output[0]
            $check = Test-StageModuleResult -Result $result
            $check.Valid | Should -BeTrue
            @($check.Warnings) | Should -HaveCount 0
            $result.stage | Should -BeExactly 'score'
            $result.module.id | Should -BeExactly 'wara-benchmark'
            $result.module.version | Should -BeExactly '1.0.0'
            $result.module.class | Should -BeExactly 'metrics-collector'
            $result.module.maturity | Should -BeExactly 'ga'
            @($result.module.sources) | Should -HaveCount 0
            $result.mode | Should -BeExactly 'advisory'
            $result.required | Should -BeFalse
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'not-assessed'
            $result.coverage.scope.unit | Should -BeExactly 'item'
            $result.coverage.scope.total | Should -Be 5
            $result.coverage.scope.inspected | Should -Be 4
            $result.coverage.scope.skipped | Should -Be 1
            $result.coverage.scope.timedOut | Should -Be 0
            $result.coverage.scope.failed | Should -Be 0
            $result.coverage.fraction | Should -Be 0.8
            @($result.measurements) | Should -HaveCount 0
            $result.PSObject.Properties.Name | Should -Not -Contain 'scores'
            $result.PSObject.Properties.Name | Should -Not -Contain 'evidence'
            $result.PSObject.Properties.Name | Should -Not -Contain 'cost'
        }

        It 'gives one finding for each non-compliant item, sorted by severity, then by title, then by benchmark id, with the ids wara-1 to wara-3, the category availability and no resource reference' {
            $file = New-SignalBenchmarkFile -Folder $script:Folder
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            @($result.findings | ForEach-Object { $_.id }) | Should -Be @('wara-1', 'wara-2', 'wara-3')
            @($result.findings | ForEach-Object { $_.severity }) | Should -Be @('medium', 'low', 'info')
            Get-SignalFindingTitle -Result $result | Should -Be @(
                'Use zone redundancy for the production database'
                'Test the failover of the primary region at least once a year'
                'Monitor the health of the gateway'
            )
            foreach ($finding in $result.findings) {
                $finding.category | Should -BeExactly 'availability'
                @($finding.PSObject.Properties.Name) | Should -Be @('id', 'severity', 'category', 'title')
            }
        }

        It 'never reports a finding above medium' {
            $file = New-SignalBenchmarkFile -Folder $script:Folder
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            foreach ($finding in $result.findings) { $finding.severity | Should -BeIn @('medium', 'low', 'info') }
        }

        It 'reads nothing but the file: no call of the wrapper, and the folder is as it was' {
            $file = New-SignalBenchmarkFile -Folder $script:Folder
            $before = Get-SignalFolderState -Folder $script:Folder
            $null = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            Should -Invoke Invoke-ScanAzRest -ModuleName ScoreSignals -Times 0 -Exactly
            Get-SignalFolderState -Folder $script:Folder | Should -BeExactly $before
            Test-Path -LiteralPath (Join-Path $script:Folder 'artifacts') | Should -BeFalse
        }

        It 'accepts the options that the descriptor declares next to the path: a timeout inside the range' -ForEach @(
            @{ Timeout = 1 }
            @{ Timeout = 15 }
            @{ Timeout = 240 }
        ) {
            $file = New-SignalBenchmarkFile -Folder $script:Folder
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file; timeoutMinutes = $Timeout }
            $result.coverage.state | Should -BeExactly 'partial'
        }

        It 'takes the file at a relative path from the current location of the session' {
            $null = New-SignalBenchmarkFile -Folder $script:Folder -Name 'here.json'
            $here = (Get-Location).Path
            try {
                Set-Location -LiteralPath $script:Folder
                $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = 'here.json' }
            }
            finally { Set-Location -LiteralPath $here }
            $result.coverage.state | Should -BeExactly 'partial'
            @($result.findings) | Should -HaveCount 3
        }

        It 'reads a file that starts with a byte order mark and uses Windows line endings' {
            $tree = Get-SignalFixtureText -Name 'wara-valid.json'
            $file = Join-Path $script:Folder 'bom.json'
            [System.IO.File]::WriteAllBytes($file, [byte[]](0xEF, 0xBB, 0xBF) + [System.Text.UTF8Encoding]::new($false).GetBytes($tree.Replace("`r`n", "`n").Replace("`n", "`r`n")))
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            @($result.findings) | Should -HaveCount 3
        }

        It 'gives the same result twice for the same file' {
            $file = New-SignalBenchmarkFile -Folder $script:Folder
            $one = ConvertTo-Json -InputObject (Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }) -Depth 12
            $two = ConvertTo-Json -InputObject (Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }) -Depth 12
            $two | Should -BeExactly $one
        }

        It 'takes the start and the end of the run from the clock of the module' {
            $file = New-SignalBenchmarkFile -Folder $script:Folder
            $script:Readings = [System.Collections.Generic.Queue[datetimeoffset]]::new()
            $script:Readings.Enqueue($script:T0)
            $script:Readings.Enqueue($script:T0.AddMilliseconds(2500))
            Mock Get-SignalNow -ModuleName ScoreSignals -MockWith { $script:Readings.Dequeue() }
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $result.durationMs | Should -Be 2500
        }
    }

    Context 'the items' {

        It 'is complete with the items inspected and no finding when every item is compliant' {
            $tree = Get-SignalTree -Name 'wara-valid.json'
            foreach ($item in $tree['items']) { $item['status'] = 'compliant' }
            $file = New-SignalBenchmarkFile -Folder $script:Folder -Text (ConvertTo-SignalJson -InputObject $tree)
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.scope.total | Should -Be 5
            $result.coverage.scope.inspected | Should -Be 5
            $result.coverage.scope.skipped | Should -Be 0
            $result.coverage.fraction | Should -Be 1
            @($result.findings) | Should -HaveCount 0
        }

        It 'is complete with 0 of 0 for a recognised file with no item' {
            $file = New-SignalBenchmarkFile -Folder $script:Folder -Fixture 'wara-empty-items.json'
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'complete'
            $result.coverage.scope.total | Should -Be 0
            $result.coverage.scope.inspected | Should -Be 0
            @($result.findings) | Should -HaveCount 0
        }

        It 'is partial with the reason not-assessed and a fraction of 0 when every item is not assessed, and gives no finding' {
            $file = New-SignalBenchmarkFile -Folder $script:Folder -Fixture 'wara-all-not-assessed.json'
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'not-assessed'
            $result.coverage.scope.total | Should -Be 3
            $result.coverage.scope.inspected | Should -Be 0
            $result.coverage.scope.skipped | Should -Be 3
            $result.coverage.fraction | Should -Be 0
            @($result.findings) | Should -HaveCount 0
        }

        It 'counts a compliant item as inspected and a not-assessed item as skipped, so that each not-assessed item lowers the fraction' -ForEach @(
            @{ NotAssessed = 1; Total = 5; Fraction = 0.8 }
            @{ NotAssessed = 2; Total = 5; Fraction = 0.6 }
            @{ NotAssessed = 4; Total = 5; Fraction = 0.2 }
        ) {
            $tree = Get-SignalTree -Name 'wara-valid.json'
            for ($index = 0; $index -lt 5; $index++) { $tree['items'][$index]['status'] = $(if ($index -lt $NotAssessed) { 'not-assessed' } else { 'compliant' }) }
            $file = New-SignalBenchmarkFile -Folder $script:Folder -Text (ConvertTo-SignalJson -InputObject $tree)
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $result.coverage.scope.total | Should -Be $Total
            $result.coverage.scope.skipped | Should -Be $NotAssessed
            $result.coverage.scope.inspected | Should -Be ($Total - $NotAssessed)
            $result.coverage.fraction | Should -Be $Fraction
        }

        It 'orders the findings by severity, then by the text of the title, then by the benchmark id, all ordinally, and numbers them in that order' {
            $items = @(
                [ordered]@{ id = 'z-3'; title = 'beta'; impact = 'low'; status = 'non-compliant' }
                [ordered]@{ id = 'z-1'; title = 'Beta'; impact = 'low'; status = 'non-compliant' }
                [ordered]@{ id = 'a-2'; title = 'beta'; impact = 'low'; status = 'non-compliant' }
                [ordered]@{ id = 'm-9'; title = 'zeta'; impact = 'high'; status = 'non-compliant' }
                [ordered]@{ id = 'm-8'; title = 'Alpha'; impact = 'medium'; status = 'non-compliant' }
            )
            $tree = [ordered]@{ schema = 'forge-benchmark-summary/1'; assessedAt = '2026-10-28T09:30:00Z'; source = 'x'; items = $items }
            $file = New-SignalBenchmarkFile -Folder $script:Folder -Text (ConvertTo-SignalJson -InputObject $tree)
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            @($result.findings | ForEach-Object { $_.severity }) | Should -Be @('medium', 'low', 'info', 'info', 'info')
            Get-SignalFindingTitle -Result $result | Should -Be @('zeta', 'Alpha', 'Beta', 'beta', 'beta')
            @($result.findings | ForEach-Object { $_.id }) | Should -Be @('wara-1', 'wara-2', 'wara-3', 'wara-4', 'wara-5')
        }

        It 'orders two items that have the same severity and title by the benchmark id, and gives the same ids when the file lists them the other way round' {
            $one = [ordered]@{ id = 'item-b'; title = 'Same title'; impact = 'high'; status = 'non-compliant' }
            $two = [ordered]@{ id = 'item-a'; title = 'Same title'; impact = 'high'; status = 'non-compliant' }
            $first = [ordered]@{ schema = 'forge-benchmark-summary/1'; assessedAt = '2026-10-28T09:30:00Z'; items = @($one, $two) }
            $second = [ordered]@{ schema = 'forge-benchmark-summary/1'; assessedAt = '2026-10-28T09:30:00Z'; items = @($two, $one) }
            $a = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = (New-SignalBenchmarkFile -Folder $script:Folder -Text (ConvertTo-SignalJson -InputObject $first)) }
            $b = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = (New-SignalBenchmarkFile -Folder $script:Folder -Text (ConvertTo-SignalJson -InputObject $second)) }
            ConvertTo-Json -InputObject $b -Depth 12 | Should -BeExactly (ConvertTo-Json -InputObject $a -Depth 12)
        }

        It 'writes the fixed title and the position for a title that is shaped like an id, a URL, an address or a token, or is too long, and keeps a plain title' {
            $texts = @(
                '00000000-0000-0000-0000-000000000008'
                'Read https://arm.example.invalid/page'
                'Mail ops@example.invalid about it'
                ('Token ' + ('a' * 24))
                ('word ' * 41)
                'A plain sentence of the benchmark'
            )
            $items = @(for ($index = 0; $index -lt $texts.Count; $index++) { [ordered]@{ id = "i-$index"; title = $texts[$index]; impact = 'low'; status = 'non-compliant' } })
            $tree = [ordered]@{ schema = 'forge-benchmark-summary/1'; assessedAt = '2026-10-28T09:30:00Z'; items = $items }
            $file = New-SignalBenchmarkFile -Folder $script:Folder -Text (ConvertTo-SignalJson -InputObject $tree)
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $titles = Get-SignalFindingTitle -Result $result
            $titles | Should -HaveCount 6
            @($titles | Where-Object { $_ -like 'Well-Architected benchmark item *' }) | Should -HaveCount 5
            @($titles | Where-Object { $_ -ceq 'A plain sentence of the benchmark' }) | Should -HaveCount 1
            @($result.findings | ForEach-Object { $_.id }) | Should -Be @(1..6 | ForEach-Object { "wara-$_" })
        }

        It 'writes the position of the sorted finding in the fixed title, so that Well-Architected benchmark item 2 is wara-2' {
            $items = @(
                [ordered]@{ id = 'i-1'; title = 'An ordinary title'; impact = 'high'; status = 'non-compliant' }
                [ordered]@{ id = 'i-2'; title = '00000000-0000-0000-0000-000000000008'; impact = 'low'; status = 'non-compliant' }
            )
            $tree = [ordered]@{ schema = 'forge-benchmark-summary/1'; assessedAt = '2026-10-28T09:30:00Z'; items = $items }
            $file = New-SignalBenchmarkFile -Folder $script:Folder -Text (ConvertTo-SignalJson -InputObject $tree)
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $result.findings[1].id | Should -BeExactly 'wara-2'
            $result.findings[1].title | Should -BeExactly 'Well-Architected benchmark item 2'
        }

        It 'ignores a member that the format does not define, and never copies it, the id of an item, the source or the instant' {
            $tree = Get-SignalTree -Name 'wara-valid.json'
            $canaries = [System.Collections.Generic.List[string]]::new()
            for ($index = 0; $index -lt 5; $index++) {
                $tree['items'][$index]['id'] = Get-SignalCanaryName -Prefix ('b' + $index)
                $canaries.Add($tree['items'][$index]['id'])
            }
            $tree['source'] = Get-SignalCanaryName -Prefix 'src'
            $tree['owner'] = Get-SignalCanaryName -Prefix 'own'
            $tree['items'][0]['remediation'] = Get-SignalCanaryName -Prefix 'rem'
            $canaries.Add($tree['source'])
            $canaries.Add($tree['owner'])
            $canaries.Add($tree['items'][0]['remediation'])
            $text = ConvertTo-SignalJson -InputObject $tree
            $file = New-SignalBenchmarkFile -Folder $script:Folder -Text $text
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $json = ConvertTo-Json -InputObject $result -Depth 12
            foreach ($canary in $canaries) {
                $text | Should -Match ([regex]::Escape($canary))
                $json | Should -Not -Match ([regex]::Escape($canary))
            }
            $json | Should -Not -Match '2026-10-28'
            @(Get-SignalFixtureLeakClass -Text $json -KnownName $canaries.ToArray()) | Should -HaveCount 0
            @(Get-SignalFixtureLeakClass -Text ('names ' + $canaries[0]) -KnownName $canaries.ToArray()) | Should -Contain 'known name'
        }
    }

    Context 'a file that is not of the format' {

        It 'is unavailable(input-format) with no scope and no finding for the whole file when <Title>' -ForEach $script:BadFileCase {
            $file = New-SignalEditedFile -Folder $script:Folder -Edit $Edit -Path $Path -Value $Value
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $check = Test-StageModuleResult -Result $result
            $check.Valid | Should -BeTrue
            @($check.Warnings) | Should -HaveCount 1
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
            $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
            @($result.findings) | Should -HaveCount 0
        }

        It 'reads the file that has <Title>' -ForEach $script:GoodFileCase {
            $file = New-SignalEditedFile -Folder $script:Folder -Edit $Edit -Path $Path -Value $Value
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $result.coverage.state | Should -BeExactly 'partial'
            $result.coverage.reason | Should -BeExactly 'not-assessed'
            @($result.findings) | Should -HaveCount 3
        }

        It 'is unavailable(input-format) for a file that is not JSON or is not an object: <Title>' -ForEach $script:UnreadableCase {
            $file = New-SignalBenchmarkFile -Folder $script:Folder -Text $Text
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
            @($result.findings) | Should -HaveCount 0
        }

        It 'is unavailable(input-format) for the fixtures of a wrong schema, an unknown status and no recognised shape' -ForEach @(
            @{ Fixture = 'wara-wrong-schema.json' }
            @{ Fixture = 'wara-unknown-status.json' }
        ) {
            $file = New-SignalBenchmarkFile -Folder $script:Folder -Fixture $Fixture
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
            @($result.findings) | Should -HaveCount 0
        }

        It 'is unavailable(input-format) for a file that is not UTF-8 or is UTF-16' -ForEach @(
            @{ Title = 'a lone continuation byte'; Bytes = [byte[]](0x7B, 0x80, 0x7D) }
            @{ Title = 'a UTF-16 file with a byte order mark'; Bytes = [byte[]](0xFF, 0xFE) + [System.Text.Encoding]::Unicode.GetBytes('{}') }
        ) {
            $file = Join-Path $script:Folder 'bytes.json'
            [System.IO.File]::WriteAllBytes($file, $Bytes)
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
        }

        It 'is unavailable(input-format) for a path that names no file: a missing file and a folder' -ForEach @(
            @{ Title = 'a missing file'; Name = 'missing.json' }
            @{ Title = 'the folder itself'; Name = '' }
        ) {
            $path = if ($Name.Length -gt 0) { Join-Path $script:Folder $Name } else { $script:Folder }
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $path }
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
            @($result.findings) | Should -HaveCount 0
        }

        It 'is unavailable(input-format) for a path that no provider can resolve' {
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = 'NoSuchDrive9:\benchmark.json' }
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
        }
    }

    Context 'the size of the file, checked before the file is opened' {

        It 'does not open a file that is over the bound: unavailable(input-format) and Read-SignalFileText is never called' {
            $file = Join-Path $script:Folder 'big.json'
            $stream = [System.IO.File]::Create($file)
            try { $stream.SetLength(5242881) }
            finally { $stream.Dispose() }
            Mock Read-SignalFileText -ModuleName ScoreSignals -MockWith { 'must not be read' }
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
            Should -Invoke Read-SignalFileText -ModuleName ScoreSignals -Times 0 -Exactly
        }

        It 'reads a file of exactly 5,242,880 bytes, the bound, when it is a valid file' {
            $text = Get-SignalFixtureText -Name 'wara-valid.json'
            $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($text)
            $padded = [byte[]]::new(5242880)
            [System.Array]::Fill($padded, [byte]0x20)
            [System.Array]::Copy($bytes, 0, $padded, 0, $bytes.Length)
            $file = Join-Path $script:Folder 'exact.json'
            [System.IO.File]::WriteAllBytes($file, $padded)
            (Get-Item -LiteralPath $file).Length | Should -Be 5242880
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $result.coverage.state | Should -BeExactly 'partial'
            @($result.findings) | Should -HaveCount 3
        }

        It 'does not trust a length that was read before: a file that grew past the bound is unavailable(input-format)' {
            $file = Join-Path $script:Folder 'grew.json'
            $stream = [System.IO.File]::Create($file)
            try { $stream.SetLength(5242881) }
            finally { $stream.Dispose() }
            Mock Get-SignalFileLength -ModuleName ScoreSignals -MockWith { 10 }
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'input-format'
        }

        It 'asks for the length of the path that it resolved, once, and for the text only when the length is inside the bound' {
            $file = New-SignalBenchmarkFile -Folder $script:Folder
            Mock Get-SignalFileLength -ModuleName ScoreSignals -MockWith { 5242880 }
            Mock Read-SignalFileText -ModuleName ScoreSignals -MockWith { $null }
            $null = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            Should -Invoke Get-SignalFileLength -ModuleName ScoreSignals -Times 1 -Exactly -ParameterFilter { $Path -ceq $file }
            Should -Invoke Read-SignalFileText -ModuleName ScoreSignals -Times 1 -Exactly -ParameterFilter { $Path -ceq $file -and $MaxByte -eq 5242880 }
        }
    }

    Context 'the network is never read' {

        It 'is unavailable(customer-config) and opens nothing for <Title>' -ForEach $script:NetworkPathCase {
            Mock Get-SignalFileLength -ModuleName ScoreSignals -MockWith { 10 }
            Mock Read-SignalFileText -ModuleName ScoreSignals -MockWith { '{}' }
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $Path }
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'customer-config'
            @($result.findings) | Should -HaveCount 0
            Should -Invoke Get-SignalFileLength -ModuleName ScoreSignals -Times 0 -Exactly
            Should -Invoke Read-SignalFileText -ModuleName ScoreSignals -Times 0 -Exactly
        }

        It 'is unavailable(customer-config) for a provider path that resolves to a UNC path, and opens nothing' -Skip:(-not $script:OnWindows) {
            Mock Get-SignalFileLength -ModuleName ScoreSignals -MockWith { 10 }
            Mock Read-SignalFileText -ModuleName ScoreSignals -MockWith { '{}' }
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = 'FileSystem::\\server\share\benchmark.json' }
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'customer-config'
            Should -Invoke Get-SignalFileLength -ModuleName ScoreSignals -Times 0 -Exactly
            Should -Invoke Read-SignalFileText -ModuleName ScoreSignals -Times 0 -Exactly
        }

        It 'is unavailable(customer-config) and opens nothing for a file on a drive that the system says is a network drive' {
            $file = New-SignalBenchmarkFile -Folder $script:Folder
            Mock Test-SignalNetworkDrive -ModuleName ScoreSignals -MockWith { $true }
            Mock Read-SignalFileText -ModuleName ScoreSignals -MockWith { '{}' }
            $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file }
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'customer-config'
            Should -Invoke Read-SignalFileText -ModuleName ScoreSignals -Times 0 -Exactly
        }
    }

    Context 'the options and -Preflight' {

        It 'is unavailable(customer-config) with no finding and no scope when no path is given: <Title>' -ForEach $script:NoPathCase {
            $result = Invoke-WaraBenchmark -Context $script:Context -Options $Option
            (Test-StageModuleResult -Result $result).Valid | Should -BeTrue
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'customer-config'
            @($result.findings) | Should -HaveCount 0
            $result.coverage.PSObject.Properties.Name | Should -Not -Contain 'scope'
        }

        It 'is unavailable(customer-config) for an option that cannot be used: <Title>' -ForEach $script:UnusablePathCase {
            $result = Invoke-WaraBenchmark -Context $script:Context -Options $Option
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'customer-config'
        }

        It 'treats $null as no options, which is no path' {
            $result = Invoke-WaraBenchmark -Context $script:Context -Options $null
            $result.coverage.reason | Should -BeExactly 'customer-config'
        }

        It 'returns the one prerequisite row for -Preflight and touches no file: not ok without a path, ok with a path that can be used, and the row never holds the path' {
            Mock Get-SignalFileLength -ModuleName ScoreSignals -MockWith { 10 }
            Mock Read-SignalFileText -ModuleName ScoreSignals -MockWith { '{}' }
            $missing = Invoke-WaraBenchmark -Context $script:Context -Options @{} -Preflight
            @($missing.PSObject.Properties.Name) | Should -Be @('id', 'ok', 'kind', 'message', 'remediation')
            $missing.id | Should -BeExactly 'customer-config'
            $missing.ok | Should -BeFalse
            $missing.message | Should -Match 'resultPath'
            $canary = Get-SignalCanaryName -Prefix 'p'
            $given = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = "C:\$canary\benchmark.json" } -Preflight
            $given.ok | Should -BeTrue
            @($given.PSObject.Properties.Name) | Should -Be @('id', 'ok', 'kind', 'message')
            (ConvertTo-Json -InputObject $given) | Should -Not -Match $canary
            Should -Invoke Get-SignalFileLength -ModuleName ScoreSignals -Times 0 -Exactly
            Should -Invoke Read-SignalFileText -ModuleName ScoreSignals -Times 0 -Exactly
            Should -Invoke Get-SignalNow -ModuleName ScoreSignals -Times 0 -Exactly
        }

        It 'does not change the context or the options that it is given' {
            $file = New-SignalBenchmarkFile -Folder $script:Folder
            $options = @{ resultPath = $file; timeoutMinutes = 30 }
            $before = ConvertTo-Json -InputObject $script:Context -Depth 6 -Compress
            $null = Invoke-WaraBenchmark -Context $script:Context -Options $options
            ConvertTo-Json -InputObject $script:Context -Depth 6 -Compress | Should -BeExactly $before
            @($options.Keys | Sort-Object) | Should -Be @('resultPath', 'timeoutMinutes')
            $options['resultPath'] | Should -BeExactly $file
        }
    }

    Context 'a failure of the reading is a result and never an exception' {

        It 'is unavailable(engine-error), with no text of the failure, when the result cannot be put together' {
            $file = New-SignalBenchmarkFile -Folder $script:Folder
            Mock ConvertTo-SignalTitle -ModuleName ScoreSignals -MockWith { throw [System.InvalidOperationException]::new('the failure names CANARYNAME') }
            $thrown = $null
            $result = $null
            try { $result = Invoke-WaraBenchmark -Context $script:Context -Options @{ resultPath = $file } }
            catch { $thrown = $_ }
            $thrown | Should -BeNullOrEmpty
            $result.coverage.state | Should -BeExactly 'unavailable'
            $result.coverage.reason | Should -BeExactly 'engine-error'
            @($result.findings) | Should -HaveCount 0
            (ConvertTo-Json -InputObject $result -Depth 12) | Should -Not -Match 'CANARYNAME'
        }
    }
}
