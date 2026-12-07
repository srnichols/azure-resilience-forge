#Requires -Version 7.4
#Requires -Modules Pester

# Every hybrid-connect module and tool has a test file that plants a canary, built at run time, in its inputs and
# looks for it in its outputs. Form B is the first Describe: a closed table of subjects, each with the files that hold its canary tests, and the rule that each of those files still plants one.
# Form (A) is the second: the stage modules of the protect stage that the group adds (the two ingest readers, connect-recommend and egress-cost-model) run for real, one table of rows, each with a canary
# in the answers of the mocked service, in the options, in the report that is read or in the rates of a customer; the two providers of the restore stage have their rows in Coherence.Worlds.Tests.ps1.
# A canary is looked for in every place that a subject can put one: the objects it returns, its errors, its other streams, and the names and the content of the files it writes. The two Describes after
# them prove the scan. The discovery tools, the host script, the installer and the package are not in form (A): they keep the canary tests of their own files, which form (B) holds to. Nothing here reaches Azure.

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    . (Join-Path $PSScriptRoot '..' '..' 'hybrid-connect' '_common.ps1')
    . (Join-Path $PSScriptRoot 'Coherence.Support.ps1')
    # What the file loads is put back in AfterAll: CI runs every file of tests/unit in one Pester process.
    $script:ModuleNameBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitBefore = Get-ExitCodeState
    $script:UnitDir = Join-Path $script:RepoRoot 'tests' 'unit' 'hybrid-connect'
}

AfterAll {
    Restore-ExitCodeState -State $script:ExitBefore
    Remove-ModuleLoadedSince -Before $script:ModuleNameBefore
}

Describe 'canary: the subjects of the group and the test files that plant a canary for each' {

    It 'holds for <Subject>: its source exists and each of its test files plants a canary that is built at run time' -ForEach @(
        @{ Subject = 'connect-discovery and Get-ForgeHostDiscovery.ps1'; Source = @('src/scripts/dr-pipeline/stage-modules/protect/connect-discovery.ps1', 'src/scripts/dr-pipeline/lib/ConnectDiscovery.psm1', 'src/scripts/Get-ForgeHostDiscovery.ps1'); Test = @('ConnectDiscovery.Tests.ps1') }
        @{ Subject = 'connect-recommend'; Source = @('src/scripts/dr-pipeline/stage-modules/protect/connect-recommend.ps1', 'src/scripts/dr-pipeline/lib/ConnectRecommend.psm1'); Test = @('ConnectRecommend.Tests.ps1') }
        @{ Subject = 'egress-cost-model'; Source = @('src/scripts/dr-pipeline/stage-modules/protect/egress-cost-model.ps1', 'src/scripts/dr-pipeline/lib/EgressCostModel.psm1'); Test = @('EgressCostModel.Tests.ps1') }
        @{ Subject = 'storage-mover-ingest and file-sync-ingest'; Source = @('src/scripts/dr-pipeline/stage-modules/protect/storage-mover-ingest.ps1', 'src/scripts/dr-pipeline/stage-modules/protect/file-sync-ingest.ps1', 'src/scripts/dr-pipeline/lib/IngestPath.psm1'); Test = @('IngestPath.Tests.ps1') }
        @{ Subject = 'mars-restore'; Source = @('src/scripts/dr-pipeline/stage-modules/restore/mars-restore.ps1', 'src/scripts/dr-pipeline/lib/MarsRestore.psm1'); Test = @('MarsRestore.Tests.ps1') }
        @{ Subject = 'mabs-restore'; Source = @('src/scripts/dr-pipeline/stage-modules/restore/mabs-restore.ps1'); Test = @('MabsRestore.Tests.ps1') }
        @{ Subject = 'MarsHostRestore.ps1'; Source = @('src/scripts/dr-pipeline/lib/MarsHostRestore.ps1'); Test = @('MarsHostRestore.Tests.ps1') }
        @{ Subject = 'Install-ForgeConnect.ps1 and ConnectInstall.psm1'; Source = @('src/scripts/Install-ForgeConnect.ps1', 'src/scripts/dr-pipeline/lib/ConnectInstall.psm1'); Test = @('ConnectInstall.Plan.Tests.ps1', 'ConnectInstall.Mars.Tests.ps1') }
        @{ Subject = 'the package: New-ForgeConnectPackage, Test-ForgeConnectPackage, Revoke-ForgeConnectToken'; Source = @('src/scripts/dr-pipeline/lib/ConnectPackage.psm1'); Test = @('ConnectPackage.Tests.ps1') }
    ) {
        foreach ($relative in $Source) { Test-Path -LiteralPath (Join-Path $script:RepoRoot $relative.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)) -PathType Leaf | Should -BeTrue -Because "$relative is a subject of the group" }
        foreach ($name in $Test) {
            $file = Join-Path $script:UnitDir $name
            Test-Path -LiteralPath $file -PathType Leaf | Should -BeTrue -Because "$name holds the canary tests"
            $problem = Get-CoherenceCanaryProblem -Text ([System.IO.File]::ReadAllText($file))
            $problem | Should -BeNullOrEmpty -Because "$name : $($problem -join '; ')"
        }
    }

    It 'refuses <Case> and says <Expect>' -ForEach @(
        @{ Case = 'a test file with no canary'; Text = "Describe 'x' { It 'y' { 1 | Should -Be 1 } }"; Expect = 'plants no canary built at run time' }
        @{ Case = 'a test file that holds the word canary only in a string that is not a canary'; Text = "Describe 'the canary tests' { It 'a canary' { `$c = 'canary' } }"; Expect = 'plants no canary built at run time' }
        @{ Case = 'a test file that does not parse'; Text = 'Describe {'; Expect = 'does not parse' }
        @{ Case = 'an empty test file'; Text = ''; Expect = 'plants no canary built at run time' }
    ) {
        (Get-CoherenceCanaryProblem -Text $Text) -join ';' | Should -Match ([regex]::Escape($Expect))
    }

    It 'accepts a file that calls New-ConnectCanary, one that builds a literal that starts with CANARY- and one that interpolates it' {
        (Get-CoherenceCanaryProblem -Text "`$c = New-ConnectCanary -Kind jwt") | Should -BeNullOrEmpty
        (Get-CoherenceCanaryProblem -Text "`$script:Canary = 'CANARY-' + [guid]::NewGuid().ToString('N')") | Should -BeNullOrEmpty
        (Get-CoherenceCanaryProblem -Text "`$c = `"CANARY-`$(Get-Random)`"") | Should -BeNullOrEmpty
    }
}

Describe 'canary form A: the modules of the protect stage that the group adds, run with a canary in their mocked inputs, leak it nowhere' {

    BeforeAll {
        $script:NoAzure = Enter-NoAzureGuard -Root $TestDrive
        $libDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
        foreach ($module in 'ScanEngine.Common', 'StageModule.Common', 'IngestPath', 'StageOrchestrator', 'ConnectRecommend', 'EgressCostModel') { Import-Module (Join-Path $libDir "$module.psm1") -ErrorAction Stop }
        $script:ProtectDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect'
        $script:ReportFixture = Join-Path $script:RepoRoot 'tests' 'hybrid-connect' 'fixtures' 'chain' 'report.json'
        $script:ClockNow = [datetime]::new(2026, 11, 10, 12, 0, 0, [System.DateTimeKind]::Utc)

        # One run of a stage script as the orchestrator calls it (-Context, -Options and, for a pre-flight, -Preflight), with every stream on and the files under the artifacts folder kept.
        function Invoke-StageObserved {
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][hashtable]$Option, [Parameter(Mandatory)][string]$Folder, [switch]$Preflight)
            $null = New-Item -ItemType Directory -Path $Folder -Force
            $stageScript = Join-Path $script:ProtectDir "$Name.ps1"
            $stageContext = New-CoherenceIngestContext -ArtifactsDir $Folder
            $stageOption = $Option
            $isIngest = $Name.EndsWith('-ingest', [System.StringComparison]::Ordinal)
            $isPreflight = $Preflight.IsPresent
            Invoke-CoherenceObserved -Folder @($Folder) -Script {
                $argument = @{ Context = $stageContext; Options = $stageOption }
                if ($isPreflight) { $argument['Preflight'] = $true }
                if ($isIngest) { $argument['Now'] = $script:ClockNow }
                & $stageScript @argument
            }
        }

        # A discovery report file under the given folder: the fixture as it is, or with the canary as two extra members of the report (a secret-shaped value in a report is refused).
        function Write-ReportFile {
            param([Parameter(Mandatory)][string]$Folder, [string]$Canary = '')
            $null = New-Item -ItemType Directory -Path $Folder -Force
            $path = Join-Path $Folder 'report.json'
            $report = Read-CoherenceJson -Path $script:ReportFixture
            if ($Canary.Length -gt 0) { $report['canaryNote'] = $Canary; $report['password'] = $Canary }
            [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $report -Depth 32), [System.Text.UTF8Encoding]::new($false))
            $path
        }
    }

    AfterAll {
        Exit-NoAzureGuard -Saved $script:NoAzure
    }

    It 'leaks nothing: <Subject> with a canary in <Where>' -ForEach @(
        @{ Subject = 'storage-mover-ingest'; Where = 'every answer of the service'; Kind = 'jwt'; Tree = 'storage-mover'; InAnswer = $true; Preflight = $false; Report = 'none'; Given = @{ rpoTarget = '1d' } }
        @{ Subject = 'storage-mover-ingest'; Where = 'the options of a run'; Kind = 'sas'; Tree = 'storage-mover'; InAnswer = $false; Preflight = $false; Report = 'none'; Given = @{ rpoTarget = '{canary}'; storageMoverId = '{canary}' } }
        @{ Subject = 'storage-mover-ingest'; Where = 'the options of a pre-flight'; Kind = 'account-key'; Tree = 'storage-mover'; InAnswer = $false; Preflight = $true; Report = 'none'; Given = @{ rpoTarget = '{canary}'; storageMoverId = '{canary}' } }
        @{ Subject = 'file-sync-ingest'; Where = 'every answer of the service'; Kind = 'jwt'; Tree = 'file-sync'; InAnswer = $true; Preflight = $false; Report = 'none'; Given = @{ rpoTarget = '1h' } }
        @{ Subject = 'file-sync-ingest'; Where = 'the options of a run'; Kind = 'sas'; Tree = 'file-sync'; InAnswer = $false; Preflight = $false; Report = 'none'; Given = @{ rpoTarget = '{canary}'; storageSyncServiceId = '{canary}' } }
        @{ Subject = 'file-sync-ingest'; Where = 'the options of a pre-flight'; Kind = 'account-key'; Tree = 'file-sync'; InAnswer = $false; Preflight = $true; Report = 'none'; Given = @{ rpoTarget = '{canary}'; storageSyncServiceId = '{canary}' } }
        @{ Subject = 'connect-recommend'; Where = 'the discovery report that it reads (a token)'; Kind = 'jwt'; Tree = ''; InAnswer = $false; Preflight = $false; Report = 'planted'; Given = @{ reportPath = '{report}' } }
        @{ Subject = 'connect-recommend'; Where = 'the discovery report that it reads (a private key)'; Kind = 'private-key'; Tree = ''; InAnswer = $false; Preflight = $false; Report = 'planted'; Given = @{ reportPath = '{report}' } }
        @{ Subject = 'connect-recommend'; Where = 'the discovery report that it reads in a pre-flight'; Kind = 'sas'; Tree = ''; InAnswer = $false; Preflight = $true; Report = 'planted'; Given = @{ reportPath = '{report}' } }
        @{ Subject = 'connect-recommend'; Where = 'the options of a run'; Kind = 'sas'; Tree = ''; InAnswer = $false; Preflight = $false; Report = 'plain'; Given = @{ reportPath = '{report}'; allowPreviewSources = '{canary}'; preferGateway = '{canary}' } }
        @{ Subject = 'connect-recommend'; Where = 'the path of the report'; Kind = 'account-key'; Tree = ''; InAnswer = $false; Preflight = $false; Report = 'none'; Given = @{ reportPath = '{named}' } }
        @{ Subject = 'connect-recommend'; Where = 'the path of the report in a pre-flight'; Kind = 'jwt'; Tree = ''; InAnswer = $false; Preflight = $true; Report = 'none'; Given = @{ reportPath = '{named}' } }
        @{ Subject = 'egress-cost-model'; Where = 'the source cloud'; Kind = 'jwt'; Tree = ''; InAnswer = $false; Preflight = $false; Report = 'none'; Given = @{ dataGb = 100; sourceCloud = '{canary}' } }
        @{ Subject = 'egress-cost-model'; Where = 'the volume'; Kind = 'sas'; Tree = ''; InAnswer = $false; Preflight = $false; Report = 'none'; Given = @{ dataGb = '{canary}' } }
        @{ Subject = 'egress-cost-model'; Where = 'the source text of the rates of a customer'; Kind = 'account-key'; Tree = ''; InAnswer = $false; Preflight = $false; Report = 'none'; Given = @{ dataGb = 100; sourceCloud = 'aws'; customerRates = @{ rateUsdPerGb = 0.05; asOf = '2026-11-01'; source = 'a price list {canary}' } } }
        @{ Subject = 'egress-cost-model'; Where = 'the source cloud and the direction of a pre-flight'; Kind = 'jwt'; Tree = ''; InAnswer = $false; Preflight = $true; Report = 'none'; Given = @{ dataGb = 100; sourceCloud = '{canary}'; direction = '{canary}' } }
    ) {
        # A row is data only (a script block of a row would read variables that only this It assigns, which the discovery rule of tests/unit/meta refuses): the text {canary} is the canary, {report} the
        # discovery report that the row writes (with the canary in it when Report is planted) and {named} a path in the input folder that the canary names.
        $canary = New-ConnectCanary -Kind $Kind
        $workDir = Join-Path $TestDrive ('canary-' + [guid]::NewGuid().ToString('N'))
        $outDir = Join-Path $workDir 'out'
        $inDir = Join-Path $workDir 'in'
        $null = New-Item -ItemType Directory -Path $outDir, $inDir -Force
        $mock = New-ConnectMock
        if ($Tree.Length -gt 0) {
            Add-CoherenceIngestTree -Mock $mock -Module $Tree -Tree (Get-CoherenceIngestTree -Name $Tree)
            if ($InAnswer) { Add-CoherenceCanaryRoute -Mock $mock -Canary $canary }
        }
        $replace = @{ '{canary}' = $canary; '{named}' = (Join-Path $inDir ($canary + '.json')) }
        if ($Report -cne 'none') { $replace['{report}'] = Write-ReportFile -Folder $inDir -Canary $(if ($Report -ceq 'planted') { $canary } else { '' }) }
        $option = Expand-CoherenceToken -Value $Given -Map $replace
        $inputText = @(ConvertTo-Json -InputObject @($option, $mock.Routes) -Depth 20 -Compress) + @(Get-ChildItem -LiteralPath $inDir -Recurse -File | ForEach-Object { $_.FullName; [System.IO.File]::ReadAllText($_.FullName) })
        $inputText -join "`n" | Should -Match ([regex]::Escape([regex]::Match($canary, '[0-9a-f]{14,}').Value)) -Because 'a row that planted nothing would pass without looking'
        $observed = Invoke-StageObserved -Name $Subject -Option $option -Folder $outDir -Preflight:$Preflight
        $observed.Error | Should -BeNullOrEmpty -Because 'a stage module answers with a result and does not throw'
        @($observed.Output).Count | Should -BeGreaterThan 0 -Because 'a subject that answered nothing would make the scan vacuous'
        if ($InAnswer) { @($mock.Calls).Count | Should -BeGreaterThan 0 -Because 'the answers that hold the canary were read' }
        $leak = @(Get-CoherenceCanaryLeak -Canary @($canary) -Observation $observed)
        $leak | Should -BeNullOrEmpty -Because ($leak -join '; ')
    }
}

Describe 'the scan of form A finds a canary wherever a subject puts it (proof of Get-CoherenceCanaryLeak and Invoke-CoherenceObserved)' {

    BeforeAll {
        function New-Observation {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([object[]]$Output = @(), [string[]]$ErrorText = @(), [string[]]$StreamText = @(), [string[]]$FilePath = @())
            [pscustomobject]@{ Output = $Output; Error = $ErrorText; Stream = $StreamText; File = $FilePath }
        }
        # The three runs of hex digits of a token canary, taken from its three parts and not found by the regular expression of the rule.
        function Get-TokenRun {
            param([Parameter(Mandatory)][string]$Token)
            $part = $Token.Split('.')
            @($part[0].Substring(3), $part[1].Substring(3), $part[2])
        }
        # A module with nothing in it: a script block run in its scope behaves as the function of a module does, which reads its preferences in the global scope.
        $script:ProofModule = New-Module -Name 'CanaryProofModule' -ScriptBlock { }
    }

    AfterAll {
        Remove-Module -Name 'CanaryProofModule' -Force -ErrorAction SilentlyContinue
    }

    It 'reports a token that is <Case>, once for each of its three runs of hex digits and only in <Place>' -ForEach @(
        @{ Case = 'a returned string'; Place = 'a returned object'; Via = 'string' }
        @{ Case = 'a member deep in a returned object'; Place = 'a returned object'; Via = 'nested' }
        @{ Case = 'the text of an error'; Place = 'an error'; Via = 'error' }
        @{ Case = 'the text of a stream'; Place = 'a stream'; Via = 'stream' }
        @{ Case = 'the content of a file'; Place = 'a file'; Via = 'file' }
    ) {
        $canary = New-ConnectCanary -Kind jwt
        $dir = Join-Path $TestDrive ('proof-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $dir -Force
        $observation = switch ($Via) {
            'string' { New-Observation -Output @("done $canary") }
            'nested' { New-Observation -Output @([pscustomobject]@{ findings = @(@{ id = 'x'; detail = @{ text = "a $canary b" } }) }) }
            'error' { New-Observation -ErrorText @("It failed: $canary") }
            'stream' { New-Observation -StreamText @("Verbose: $canary") }
            'file' { $path = Join-Path $dir 'note.txt'; [System.IO.File]::WriteAllText($path, "a note $canary"); New-Observation -FilePath @($path) }
        }
        $leak = @(Get-CoherenceCanaryLeak -Canary @($canary) -Observation $observation)
        $leak | Should -HaveCount 3
        foreach ($run in (Get-TokenRun -Token $canary)) { $leak | Should -Contain "the canary $run reached $Place" }
    }

    It 'reports a token in the name of a file, and only the run that the name holds' {
        $canary = New-ConnectCanary -Kind jwt
        $path = Join-Path $TestDrive ($canary.Split('.')[0] + '.txt')
        $leak = @(Get-CoherenceCanaryLeak -Canary @($canary) -Observation (New-Observation -FilePath @($path)))
        $leak | Should -HaveCount 1
        $leak[0] | Should -BeExactly ('the canary ' + (Get-TokenRun -Token $canary)[0] + ' reached a file name')
    }

    It 'reports one part of a token that is copied alone: a leak of the middle part counts' {
        $canary = New-ConnectCanary -Kind jwt
        $leak = @(Get-CoherenceCanaryLeak -Canary @($canary) -Observation (New-Observation -Output @('part ' + $canary.Split('.')[1])))
        $leak | Should -HaveCount 1
        $leak[0] | Should -BeExactly ('the canary ' + (Get-TokenRun -Token $canary)[1] + ' reached a returned object')
    }

    It 'reports a canary of another kind (a sas token, an account key, a private key) by its one run of hex digits' -ForEach @(
        @{ Kind = 'sas' }
        @{ Kind = 'account-key' }
        @{ Kind = 'private-key' }
    ) {
        $canary = New-ConnectCanary -Kind $Kind
        $leak = @(Get-CoherenceCanaryLeak -Canary @($canary) -Observation (New-Observation -StreamText @($canary)))
        $leak | Should -Not -BeNullOrEmpty
        @($leak | Where-Object { $_ -notmatch 'reached a stream$' }) | Should -BeNullOrEmpty
    }

    It 'names the canary that leaked and not the one that did not, when it looks for two' {
        $first = New-ConnectCanary -Kind jwt
        $second = New-ConnectCanary -Kind sas
        $leak = @(Get-CoherenceCanaryLeak -Canary @($first, $second) -Observation (New-Observation -Output @("only $second")))
        $leak | Should -HaveCount 1
        $leak[0] | Should -Match 'reached a returned object$'
        ($leak -join ';') | Should -Not -Match ([regex]::Escape((Get-TokenRun -Token $first)[0]))
    }

    It 'looks for a canary that holds no run of hex digits by its whole text' {
        @(Get-CoherenceCanaryLeak -Canary @('CANARY-marker') -Observation (New-Observation -Output @('x CANARY-marker y'))) | Should -Be @('the canary CANARY-marker reached a returned object')
        @(Get-CoherenceCanaryLeak -Canary @('CANARY-marker') -Observation (New-Observation -Output @('x another marker y'))) | Should -BeNullOrEmpty
    }

    It 'accepts <Case>' -ForEach @(
        @{ Case = 'an observation with no canary in it'; Via = 'plain' }
        @{ Case = 'an observation of nothing'; Via = 'nothing' }
        @{ Case = 'an observation of another canary than the one it looks for'; Via = 'other' }
    ) {
        $canary = New-ConnectCanary -Kind jwt
        $dir = Join-Path $TestDrive ('proof-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $dir -Force
        $observation = switch ($Via) {
            'plain' { New-Observation -Output @('a result', [pscustomobject]@{ title = 'a finding' }) -ErrorText @('an error') -StreamText @('a stream') -FilePath @((Join-Path $dir 'plain.txt')) }
            'nothing' { New-Observation }
            'other' { New-Observation -Output @("another $(New-ConnectCanary -Kind jwt)") -StreamText @(New-ConnectCanary -Kind sas) }
        }
        @(Get-CoherenceCanaryLeak -Canary @($canary) -Observation $observation) | Should -BeNullOrEmpty
    }

    It 'sees a canary that a script <Case>, in <Place> and nowhere else' -ForEach @(
        @{ Case = 'returns'; Place = 'a returned object'; Via = 'return' }
        @{ Case = 'returns in a member of an object'; Place = 'a returned object'; Via = 'member' }
        @{ Case = 'writes as an error'; Place = 'an error'; Via = 'write-error' }
        @{ Case = 'throws'; Place = 'an error'; Via = 'throw' }
        @{ Case = 'writes as a warning'; Place = 'a stream'; Via = 'warning' }
        @{ Case = 'writes to the verbose stream'; Place = 'a stream'; Via = 'verbose' }
        @{ Case = 'writes to the debug stream'; Place = 'a stream'; Via = 'debug' }
        @{ Case = 'writes to the information stream'; Place = 'a stream'; Via = 'information' }
        @{ Case = 'writes to the host'; Place = 'a stream'; Via = 'host' }
        @{ Case = 'writes to the verbose stream in the scope of a module'; Place = 'a stream'; Via = 'module-verbose' }
        @{ Case = 'writes to the debug stream in the scope of a module'; Place = 'a stream'; Via = 'module-debug' }
        @{ Case = 'writes to the information stream in the scope of a module'; Place = 'a stream'; Via = 'module-information' }
        @{ Case = 'writes into a file under the watched folder'; Place = 'a file'; Via = 'file' }
        @{ Case = 'writes into a file in a folder below the watched folder'; Place = 'a file'; Via = 'file-below' }
        @{ Case = 'names a file under the watched folder'; Place = 'a file name'; Via = 'file-name' }
    ) {
        $planted = New-ConnectCanary -Kind jwt
        $watched = Join-Path $TestDrive ('watched-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $watched -Force
        $script = switch ($Via) {
            'return' { { $planted } }
            'member' { { [pscustomobject]@{ title = "x $planted" } } }
            'write-error' { { Write-Error -Message $planted -ErrorAction Continue } }
            'throw' { { throw $planted } }
            'warning' { { Write-Warning -Message $planted } }
            'verbose' { { Write-Verbose -Message $planted } }
            'debug' { { Write-Debug -Message $planted } }
            'information' { { Write-Information -MessageData $planted } }
            'host' { { Write-Information -MessageData $planted -InformationAction Continue } }
            'module-verbose' { { & $script:ProofModule { param($text) Write-Verbose -Message $text } $planted } }
            'module-debug' { { & $script:ProofModule { param($text) Write-Debug -Message $text } $planted } }
            'module-information' { { & $script:ProofModule { param($text) Write-Information -MessageData $text } $planted } }
            'file' { { [System.IO.File]::WriteAllText((Join-Path $watched 'note.txt'), "a note $planted") } }
            'file-below' { { $below = Join-Path $watched 'one' 'two'; $null = New-Item -ItemType Directory -Path $below -Force; [System.IO.File]::WriteAllText((Join-Path $below 'note.txt'), "a note $planted") } }
            'file-name' { { $null = New-Item -ItemType File -Path (Join-Path $watched ($planted.Split('.')[0] + '.txt')) } }
        }
        $observed = Invoke-CoherenceObserved -Script $script -Folder @($watched)
        $leak = @(Get-CoherenceCanaryLeak -Canary @($planted) -Observation $observed)
        $leak | Should -Not -BeNullOrEmpty -Because "the canary that a script $Case was not seen"
        @($leak | Where-Object { $_ -notmatch ('reached ' + [regex]::Escape($Place) + '$') }) | Should -BeNullOrEmpty -Because ($leak -join '; ')
    }

    It 'sees no leak in a script that writes everything but the canary' {
        $planted = New-ConnectCanary -Kind jwt
        $watched = Join-Path $TestDrive ('watched-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $watched -Force
        $observed = Invoke-CoherenceObserved -Folder @($watched) -Script {
            'a result'
            Write-Warning -Message 'a warning'
            Write-Verbose -Message 'a verbose line'
            Write-Information -MessageData 'an information line'
            [System.IO.File]::WriteAllText((Join-Path $watched 'plain.txt'), 'plain')
        }
        @($observed.Output) | Should -Be @('a result')
        @($observed.Stream) | Should -HaveCount 3
        @($observed.File) | Should -HaveCount 1
        @(Get-CoherenceCanaryLeak -Canary @($planted) -Observation $observed) | Should -BeNullOrEmpty
    }

    It 'puts the verbose, debug and information preferences back, also when the script throws' {
        # The tests before this one have run the function too: the preferences are set to a value that it never sets before the runs, so that a function that leaves them as it set them is seen.
        $preference = 'VerbosePreference', 'DebugPreference', 'InformationPreference'
        $saved = @{}
        foreach ($entry in $preference) { $saved[$entry] = Get-Variable -Scope Global -Name $entry -ValueOnly; Set-Variable -Scope Global -Name $entry -Value 'SilentlyContinue' }
        try {
            $null = Invoke-CoherenceObserved -Script { throw 'it failed' }
            $afterThrow = @($preference | ForEach-Object { Get-Variable -Scope Global -Name $_ -ValueOnly })
            $null = Invoke-CoherenceObserved -Script { 'it worked' }
            $afterReturn = @($preference | ForEach-Object { Get-Variable -Scope Global -Name $_ -ValueOnly })
        }
        finally { foreach ($entry in $preference) { Set-Variable -Scope Global -Name $entry -Value $saved[$entry] } }
        $afterThrow | Should -Be @('SilentlyContinue', 'SilentlyContinue', 'SilentlyContinue')
        $afterReturn | Should -Be @('SilentlyContinue', 'SilentlyContinue', 'SilentlyContinue')
    }
}

Describe 'the plant of form A puts the canary into every object of a mocked answer (proof of Add-CoherenceCanaryMember and Add-CoherenceCanaryRoute)' {

    It 'adds canaryNote and password to every dictionary of a tree, at any depth and inside lists, and changes nothing else' {
        $canary = New-ConnectCanary -Kind sas
        $tree = @{ value = @(@{ id = 'a'; properties = @{ list = @(@{ n = 1 }, @{ n = 2 }) } }); top = 'text' }
        Add-CoherenceCanaryMember -Node $tree -Canary $canary
        foreach ($node in @($tree, $tree.value[0], $tree.value[0].properties, $tree.value[0].properties.list[0], $tree.value[0].properties.list[1])) {
            $node['canaryNote'] | Should -BeExactly $canary
            $node['password'] | Should -BeExactly $canary
        }
        $tree['top'] | Should -BeExactly 'text'
        $tree.value[0]['id'] | Should -BeExactly 'a'
        $tree.value[0].properties.list[1]['n'] | Should -Be 2
    }

    It 'plants the canary in the body of a route that answers with a body, and in no route that answers with text or with a failure' {
        $canary = New-ConnectCanary -Kind jwt
        $state = [pscustomobject]@{ Routes = [System.Collections.Generic.List[hashtable]]::new() }
        Add-ConnectMockRoute -Mock $state -PathPattern 'a' -Body @{ value = @(@{ id = 'one' }) }
        Add-ConnectMockRoute -Mock $state -PathPattern 'b' -Json '{"id":"two"}'
        Add-ConnectMockRoute -Mock $state -PathPattern 'c' -Status 404 -Code 'NotFound'
        Add-CoherenceCanaryRoute -Mock $state -Canary $canary
        $state.Routes[0].Body['canaryNote'] | Should -BeExactly $canary
        $state.Routes[0].Body.value[0]['password'] | Should -BeExactly $canary
        $state.Routes[1].Json | Should -BeExactly '{"id":"two"}'
        $state.Routes[2].Body | Should -BeNullOrEmpty
        (ConvertTo-Json -InputObject @($state.Routes[1], $state.Routes[2]) -Depth 5 -Compress) | Should -Not -Match 'canaryNote|password'
    }
}
