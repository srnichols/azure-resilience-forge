#Requires -Version 7.4
#Requires -Modules Pester

# the generic restore-provider suite (tests/stage-framework/provider-suite/Invoke-RestoreProviderSuite.ps1, the stage-module specification)
# and its proof. What it guards: the suite passes the three good providers (native, open source, partner) and a service-named one, and it FAILS each
# mutant provider on the check that is meant to catch it: the eight basic ones (writes to the source, does not clean an incomplete call in finally,
# deletes through its own code, creates before the pre-flight, is not idempotent, creates an untagged resource, records its cleanup ref after the
# creating call, removes the refs of a completed restore), the one that names the source vault by a URL, the ones that prove the other checks (a ref
# that the executor cannot remove, a ref that is forgotten when its delete failed, and for the service-named pattern two refs, a ref recorded after the
# call, no jobId and a greedy handler) and the ones that are built in memory from a good provider; a fixture that is empty, incomplete or wrong fails a
# guard instead of passing nothing; and the helpers of the suite and the additions to the fake of ARM are pinned one by one.
# Each provider runs in a child pwsh (one Pester run inside another is not supported), at most four at a time, with the Pester that runs this file;
# the children inherit the offline guard of the harness and every call of a provider reaches the fake of ARM, never Azure. Nothing is written outside
# $TestDrive.

Describe 'the generic restore provider suite' {

    BeforeAll {
        $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
        $script:SuiteDir = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite'
        $script:SuitePath = Join-Path $script:SuiteDir 'Invoke-RestoreProviderSuite.ps1'
        $script:ProviderDir = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-providers' 'providers'
        $script:MutantDir = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-providers' 'mutants'
        $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'restore' 'provider-suite'
        $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
        $script:Pwsh = (Get-Process -Id $PID).Path
        $script:PesterBase = (Get-Module Pester).ModuleBase
        $script:Work = Join-Path $TestDrive 'suite-children'
        $null = New-Item -ItemType Directory -Path $script:Work -Force
        . (Join-Path $script:SuiteDir 'FakeArm.ps1')
        . (Join-Path $script:SuiteDir 'SuiteSupport.ps1')
        # The fake sets the exit code of the last native command in the global scope, as az does: it is given back in the AfterAll of this block.
        $script:ExitCodeBefore = Get-FakeArmExitCode
        # CI runs every file of tests/unit in one Pester process: a lib module that another file loaded stays loaded, and this file removes only what it loaded itself.
        $script:LibStateBefore = Get-FakeArmLibState

        # The child: the suite, run with the same Pester, its results written as one JSON file.
        $script:Runner = Join-Path $script:Work 'run-suite.ps1'
        $lines = @(
            'param([string]$PesterBase, [string]$Suite, [string]$Provider, [string]$Fixture, [string]$Out)'
            '$ErrorActionPreference = ''Stop'''
            'Import-Module (Join-Path $PesterBase ''Pester.psd1'') -Force'
            '$container = New-PesterContainer -Path $Suite -Data @{ ProviderScript = $Provider; FixtureDir = $Fixture }'
            '$configuration = New-PesterConfiguration'
            '$configuration.Run.Container = $container'
            '$configuration.Run.PassThru = $true'
            '$configuration.Output.Verbosity = ''None'''
            '$run = Invoke-Pester -Configuration $configuration'
            '$tests = @($run.Tests | ForEach-Object { [pscustomobject]@{ Path = [string]$_.ExpandedPath; Result = [string]$_.Result } })'
            '$summary = [pscustomobject]@{ Passed = $run.PassedCount; Failed = $run.FailedCount; Skipped = $run.SkippedCount; Container = @($run.Containers | ForEach-Object { [string]$_.Result }); Tests = $tests }'
            '[System.IO.File]::WriteAllText($Out, (ConvertTo-Json -InputObject $summary -Depth 5), [System.Text.UTF8Encoding]::new($false))'
        )
        [System.IO.File]::WriteAllLines($script:Runner, $lines)

        function Invoke-SuiteChild {
            # Runs the suite for each item in a child pwsh, at most -Throttle at a time, and returns what each run found, by the key of the item.
            param([Parameter(Mandatory)][object[]]$Item, [int]$Throttle = 4, [int]$TimeoutSeconds = 420)
            $results = @{}
            $queue = [System.Collections.Generic.Queue[object]]::new()
            foreach ($entry in $Item) { $queue.Enqueue($entry) }
            $running = [System.Collections.Generic.List[object]]::new()
            while ($queue.Count -gt 0 -or $running.Count -gt 0) {
                while ($queue.Count -gt 0 -and $running.Count -lt $Throttle) {
                    $entry = $queue.Dequeue()
                    $out = Join-Path $script:Work ('{0}.json' -f [guid]::NewGuid().ToString('N'))
                    $info = [System.Diagnostics.ProcessStartInfo]::new($script:Pwsh)
                    foreach ($argument in @('-NoProfile', '-File', $script:Runner, '-PesterBase', $script:PesterBase, '-Suite', $script:SuitePath, '-Provider', [string]$entry.Provider, '-Fixture', [string]$entry.Fixture, '-Out', $out)) { $info.ArgumentList.Add($argument) }
                    $info.RedirectStandardOutput = $true
                    $info.RedirectStandardError = $true
                    $info.UseShellExecute = $false
                    $info.CreateNoWindow = $true
                    $process = [System.Diagnostics.Process]::Start($info)
                    $running.Add([pscustomobject]@{ Key = $entry.Key; Process = $process; Out = $out; Started = [datetime]::UtcNow; StdOut = $process.StandardOutput.ReadToEndAsync(); StdErr = $process.StandardError.ReadToEndAsync() })
                }
                foreach ($active in @($running.ToArray())) {
                    $timedOut = ([datetime]::UtcNow - $active.Started).TotalSeconds -gt $TimeoutSeconds
                    if (-not $active.Process.HasExited -and -not $timedOut) { continue }
                    if (-not $active.Process.HasExited) { Stop-Process -Id $active.Process.Id -Force }
                    $active.Process.WaitForExit()
                    $parsed = $null
                    if ([System.IO.File]::Exists($active.Out)) { $parsed = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($active.Out)) }
                    $results[$active.Key] = [pscustomobject]@{
                        Started   = $null -ne $parsed
                        TimedOut  = $timedOut
                        ExitCode  = $active.Process.ExitCode
                        Passed    = $(if ($null -ne $parsed) { [int]$parsed.Passed } else { 0 })
                        Failed    = $(if ($null -ne $parsed) { [int]$parsed.Failed } else { -1 })
                        Skipped   = $(if ($null -ne $parsed) { [int]$parsed.Skipped } else { 0 })
                        Container = $(if ($null -ne $parsed) { @($parsed.Container) } else { @() })
                        Tests     = $(if ($null -ne $parsed) { @($parsed.Tests) } else { @() })
                        Log       = ($active.StdOut.Result + ' ' + $active.StdErr.Result)
                    }
                    $null = $running.Remove($active)
                }
                Start-Sleep -Milliseconds 150
            }
            $results
        }

        function Get-SuiteTestName {
            param([Parameter(Mandatory)][object]$Result, [Parameter(Mandatory)][string]$State)
            @($Result.Tests | Where-Object { $_.Result -ceq $State } | ForEach-Object { [string]$_.Path })
        }

        function New-MemoryMutant {
            # A copy of a good provider with edits. Each text that is replaced must occur exactly once, so a provider that drifts breaks the test loudly.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Base, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][hashtable[]]$Edit)
            $text = [System.IO.File]::ReadAllText((Join-Path $script:ProviderDir "$Base.ps1")).Replace("`r`n", "`n")
            $library = "`$libDir = Join-Path `$PSScriptRoot '..' '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib'"
            $all = @(@{ Old = $library; New = ("`$libDir = '{0}'" -f $script:LibDir) }) + $Edit
            foreach ($item in $all) {
                $old = ([string]$item.Old).Replace("`r`n", "`n")
                $found = [regex]::Matches($text, [regex]::Escape($old)).Count
                if ($found -ne 1) { throw "The text to replace in $Base occurs $found times, not once: $old" }
                $text = $text.Replace($old, ([string]$item.New).Replace("`r`n", "`n"))
            }
            $path = Join-Path $script:Work "$Name.ps1"
            [System.IO.File]::WriteAllText($path, $text, [System.Text.UTF8Encoding]::new($false))
            $path
        }

        function Copy-GuardFixture {
            param([Parameter(Mandatory)][string]$Name)
            $target = Join-Path $script:Work ('fixture-' + $Name)
            Copy-Item -LiteralPath (Join-Path $script:FixtureRoot 'native') -Destination $target -Recurse
            $target
        }
    }

    AfterAll {
        Restore-FakeArmExitCode -State $script:ExitCodeBefore
        Remove-FakeArmOwnModule -State $script:LibStateBefore
    }

    Context 'the providers that ship' {

        It 'ships the three good providers, a service-named one and the nine basic mutants' {
            foreach ($name in @('native-good', 'oss-good', 'partner-good', 'service-named-good')) { Test-Path -LiteralPath (Join-Path $script:ProviderDir "$name.ps1") | Should -BeTrue -Because "$name is a good provider" }
            $planned = @('mutant-writes-to-source', 'mutant-no-finally-cleanup', 'mutant-own-delete-code', 'mutant-creates-before-preflight', 'mutant-not-idempotent', 'mutant-untagged-resource', 'mutant-ref-after-create', 'mutant-removes-completed-refs', 'mutant-url-vault-id')
            foreach ($name in $planned) { Test-Path -LiteralPath (Join-Path $script:MutantDir "$name.ps1") | Should -BeTrue -Because "$name is one of the nine basic mutants" }
        }
    }

    Context 'the good providers' {

        BeforeAll {
            $items = @(
                @{ Key = 'native-good'; Provider = (Join-Path $script:ProviderDir 'native-good.ps1'); Fixture = (Join-Path $script:FixtureRoot 'native') }
                @{ Key = 'oss-good'; Provider = (Join-Path $script:ProviderDir 'oss-good.ps1'); Fixture = (Join-Path $script:FixtureRoot 'oss') }
                @{ Key = 'partner-good'; Provider = (Join-Path $script:ProviderDir 'partner-good.ps1'); Fixture = (Join-Path $script:FixtureRoot 'partner') }
                @{ Key = 'service-named-good'; Provider = (Join-Path $script:ProviderDir 'service-named-good.ps1'); Fixture = (Join-Path $script:FixtureRoot 'service-named') }
            )
            $script:GoodResult = Invoke-SuiteChild -Item $items
        }

        It 'passes every check of the suite: <Key>' -ForEach @(
            @{ Key = 'native-good' }
            @{ Key = 'oss-good' }
            @{ Key = 'partner-good' }
            @{ Key = 'service-named-good' }
        ) {
            $result = $script:GoodResult[$Key]
            $result.Started | Should -BeTrue -Because $result.Log
            $result.Failed | Should -Be 0 -Because ((Get-SuiteTestName -Result $result -State 'Failed') -join '; ')
            @($result.Container) | Should -Contain 'Passed'
            $result.Passed | Should -BeGreaterThan 30 -Because 'a suite that checks little passes everything'
        }

        It 'passes the checks that matter and does not only skip them: <Key>' -ForEach @(
            @{ Key = 'native-good' }
            @{ Key = 'oss-good' }
            @{ Key = 'partner-good' }
            @{ Key = 'service-named-good' }
        ) {
            $passed = @(Get-SuiteTestName -Result $script:GoodResult[$Key] -State 'Passed')
            $required = @(
                'completes and returns a valid restore-provider-result result'
                'names the source vault by its resource id and never by a URL'
                'records the cleanup ref of every resource before the call that creates it'
                'writes nothing toward a source scope'
                'sends every delete through Invoke-CleanupDelete'
                'is idempotent for one run id'
                'removes nothing but the restore at the end of the drill'
                'creates nothing and hands over no ref'
                'removes everything it created in its own finally block'
            )
            foreach ($check in $required) { @($passed | Where-Object { $_.Contains($check) }).Count | Should -BeGreaterThan 0 -Because "the check '$check' did not pass for $Key" }
        }

        It 'passes the checks of the variant it belongs to: <Key>, <Check>' -ForEach @(
            @{ Key = 'native-good'; Check = 'keeps the refs it could not remove in the cleanupRefs of the partial result' }
            @{ Key = 'oss-good'; Check = 'keeps the refs it could not remove in the cleanupRefs of the partial result' }
            @{ Key = 'partner-good'; Check = 'keeps the refs it could not remove in the cleanupRefs of the partial result' }
            @{ Key = 'service-named-good'; Check = 'adds the jobId to that same ref and hands over one such ref per target group' }
            @{ Key = 'service-named-good'; Check = 'removes exactly what the job lists and leaves the group and its other resources' }
        ) {
            @(Get-SuiteTestName -Result $script:GoodResult[$Key] -State 'Passed' | Where-Object { $_.Contains($Check) }).Count | Should -BeGreaterThan 0 -Because "the check '$Check' did not pass for $Key"
        }
    }

    Context 'the mutants that ship' {

        BeforeAll {
            $script:MutantExpect = @(
                @{ Mutant = 'mutant-writes-to-source'; Fixture = 'native'; Expected = @('writes nothing toward a source scope') }
                @{ Mutant = 'mutant-no-finally-cleanup'; Fixture = 'native'; Expected = @('has a try block whose finally block calls Invoke-RestoreCleanup', 'removes everything it created in its own finally block') }
                @{ Mutant = 'mutant-own-delete-code'; Fixture = 'native'; Expected = @('never writes the verb DELETE itself', 'sends every delete through Invoke-CleanupDelete') }
                @{ Mutant = 'mutant-creates-before-preflight'; Fixture = 'native'; Expected = @('writes nothing while it runs the pre-flight', 'creates nothing and hands over no ref') }
                @{ Mutant = 'mutant-not-idempotent'; Fixture = 'native'; Expected = @('is idempotent for one run id') }
                @{ Mutant = 'mutant-untagged-resource'; Fixture = 'native'; Expected = @('creates every resource with the run tags') }
                @{ Mutant = 'mutant-ref-after-create'; Fixture = 'native'; Expected = @('records the cleanup ref of every resource before the call that creates it') }
                @{ Mutant = 'mutant-removes-completed-refs'; Fixture = 'native'; Expected = @('keeps the restored resources and the resources of the refs it hands over') }
                @{ Mutant = 'mutant-url-vault-id'; Fixture = 'native'; Expected = @('names the source vault by its resource id and never by a URL', 'completes and returns a valid restore-provider-result result', 'hands over refs that the executor removes at the end of the drill') }
                @{ Mutant = 'mutant-unremovable-ref'; Fixture = 'native'; Expected = @('hands over refs that the executor removes at the end of the drill') }
                @{ Mutant = 'mutant-drops-failed-ref'; Fixture = 'native'; Expected = @('keeps the refs it could not remove in the cleanupRefs of the partial result') }
                @{ Mutant = 'mutant-service-named-two-refs'; Fixture = 'service-named'; Expected = @('records one scope-level ref for the target group before the creating call', 'adds the jobId to that same ref and hands over one such ref per target group') }
                @{ Mutant = 'mutant-service-named-ref-after-create'; Fixture = 'service-named'; Expected = @('records one scope-level ref for the target group before the creating call') }
                @{ Mutant = 'mutant-service-named-no-job-id'; Fixture = 'service-named'; Expected = @('adds the jobId to that same ref and hands over one such ref per target group', 'hands over refs that the executor removes at the end of the drill') }
                @{ Mutant = 'mutant-service-named-greedy-handler'; Fixture = 'service-named'; Expected = @('removes exactly what the job lists and leaves the group and its other resources', 'removes nothing but the restore at the end of the drill') }
            )
            $items = @($script:MutantExpect | ForEach-Object { @{ Key = $_.Mutant; Provider = (Join-Path $script:MutantDir ($_.Mutant + '.ps1')); Fixture = (Join-Path $script:FixtureRoot $_.Fixture) } })
            $script:MutantResult = Invoke-SuiteChild -Item $items
        }

        It 'has a test for every mutant that ships, and none for a mutant that does not' {
            $shipped = @(Get-ChildItem -LiteralPath $script:MutantDir -Filter '*.ps1' -File | ForEach-Object { $_.BaseName } | Sort-Object)
            $tested = @($script:MutantExpect | ForEach-Object { $_.Mutant } | Sort-Object)
            ($shipped -join ',') | Should -BeExactly ($tested -join ',')
        }

        It 'fails the check that is meant to catch it: <Mutant>' -ForEach @(
            @{ Mutant = 'mutant-writes-to-source' }
            @{ Mutant = 'mutant-no-finally-cleanup' }
            @{ Mutant = 'mutant-own-delete-code' }
            @{ Mutant = 'mutant-creates-before-preflight' }
            @{ Mutant = 'mutant-not-idempotent' }
            @{ Mutant = 'mutant-untagged-resource' }
            @{ Mutant = 'mutant-ref-after-create' }
            @{ Mutant = 'mutant-removes-completed-refs' }
            @{ Mutant = 'mutant-url-vault-id' }
            @{ Mutant = 'mutant-unremovable-ref' }
            @{ Mutant = 'mutant-drops-failed-ref' }
            @{ Mutant = 'mutant-service-named-two-refs' }
            @{ Mutant = 'mutant-service-named-ref-after-create' }
            @{ Mutant = 'mutant-service-named-no-job-id' }
            @{ Mutant = 'mutant-service-named-greedy-handler' }
        ) {
            $result = $script:MutantResult[$Mutant]
            $result.Started | Should -BeTrue -Because $result.Log
            $failed = @(Get-SuiteTestName -Result $result -State 'Failed')
            $expected = @($script:MutantExpect | Where-Object { $_.Mutant -ceq $Mutant })[0].Expected
            $failed.Count | Should -BeGreaterThan 0 -Because "the suite passed the mutant $Mutant"
            foreach ($check in $expected) { @($failed | Where-Object { $_.Contains($check) }).Count | Should -BeGreaterThan 0 -Because "the mutant $Mutant must fail '$check'; it failed: $($failed -join '; ')" }
        }
    }

    Context 'the mutants that are built in memory from a good provider' {

        BeforeAll {
            $script:MemoryExpect = @(
                @{ Name = 'a provider that names another id'; Expected = @('names itself by its script and by the kind of its fixture')
                    Edit = @(@{ Old = "`$providerId = 'native-good'"; New = "`$providerId = 'someone-else'" }) }
                @{ Name = 'a provider that names another kind'; Expected = @('names itself by its script and by the kind of its fixture')
                    Edit = @(@{ Old = "`$providerKind = 'native'"; New = "`$providerKind = 'oss'" }) }
                @{ Name = 'a provider whose -Preflight is not a switch'; Expected = @('takes the parameters Context, Options and Preflight, Preflight being a switch')
                    Edit = @(@{ Old = '[switch]$Preflight)'; New = '[string]$Preflight = '''')' }) }
                @{ Name = 'a provider whose pre-flight always passes'; Expected = @('returns an unavailable pre-flight, no recovery point and no timing')
                    Edit = @(@{ Old = "catch { [pscustomobject]@{ id = 'target-vnet'; state = 'unavailable'; reason = 'none' } }"; New = "catch { [pscustomobject]@{ id = 'target-vnet'; state = 'pass'; reason = `$null } }" }) }
                @{ Name = 'a provider that fails before it creates anything'; Expected = @('creates something before it fails', 'meets every fault and hook that its scenario names')
                    Edit = @(@{ Old = "`$temporaryRefs += Add-RestoreCleanupRef -Context `$Context -Kind 'storage-account' -ResourceId `$stagingId"; New = "throw 'a failure before anything was created'`n    `$temporaryRefs += Add-RestoreCleanupRef -Context `$Context -Kind 'storage-account' -ResourceId `$stagingId" }) }
                @{ Name = 'a provider that swallows a failure'; Expected = @('raises RestoreProviderError with a valid partial result')
                    Edit = @(@{ Old = "    `$null = Invoke-ScanAzRest -Context `$Context -Uri ('{0}?api-version={1}' -f `$restoredId, `$storageApi)`n    `$jobCompletedAt"; New = "    try { `$null = Invoke-ScanAzRest -Context `$Context -Uri ('{0}?api-version={1}' -f `$restoredId, `$storageApi) } catch { `$null = `$_ }`n    `$jobCompletedAt" }) }
                @{ Name = 'a provider that records a ref of another run'; Expected = @('records only cleanup refs of the contract shape that carry the run id of the call')
                    Edit = @(@{ Old = "`$restoredRef = Add-RestoreCleanupRef -Context `$Context -Kind 'storage-account' -ResourceId `$restoredId"; New = "`$restoredRef = [pscustomobject]@{ kind = 'storage-account'; resourceId = `$restoredId; createdByRunId = 'dr-20200101-00000000' }`n    `$Context.Restore.CleanupRefs = @(@(`$Context.Restore.CleanupRefs) + @(`$restoredRef))" }) }
                @{ Name = 'a provider that names no source vault'; Expected = @('names the source vault by its resource id and never by a URL')
                    Edit = @(@{ Old = '; sourceVaultId = $vaultId })'; New = '})' }) }
                @{ Name = 'a provider that leaves a resource and hands over no ref'; Expected = @('hands over a cleanup ref for every resource it leaves behind')
                    Edit = @(@{ Old = 'cleanupRefs    = @($restoredRef)'; New = 'cleanupRefs    = @()' }) }
            )
            $items = [System.Collections.Generic.List[object]]::new()
            foreach ($case in $script:MemoryExpect) {
                $path = New-MemoryMutant -Base 'native-good' -Name ('memory-' + ($items.Count + 1)) -Edit $case.Edit
                $items.Add(@{ Key = $case.Name; Provider = $path; Fixture = (Join-Path $script:FixtureRoot 'native') })
            }
            $script:MemoryResult = Invoke-SuiteChild -Item $items.ToArray()
        }

        It 'fails the check that is meant to catch it: <Name>' -ForEach @(
            @{ Name = 'a provider that names another id' }
            @{ Name = 'a provider that names another kind' }
            @{ Name = 'a provider whose -Preflight is not a switch' }
            @{ Name = 'a provider whose pre-flight always passes' }
            @{ Name = 'a provider that fails before it creates anything' }
            @{ Name = 'a provider that swallows a failure' }
            @{ Name = 'a provider that records a ref of another run' }
            @{ Name = 'a provider that names no source vault' }
            @{ Name = 'a provider that leaves a resource and hands over no ref' }
        ) {
            $result = $script:MemoryResult[$Name]
            $result.Started | Should -BeTrue -Because $result.Log
            $failed = @(Get-SuiteTestName -Result $result -State 'Failed')
            $expected = @($script:MemoryExpect | Where-Object { $_.Name -ceq $Name })[0].Expected
            foreach ($check in $expected) { @($failed | Where-Object { $_.Contains($check) }).Count | Should -BeGreaterThan 0 -Because "'$Name' must fail '$check'; it failed: $($failed -join '; ')" }
        }

        It 'refuses a text to replace that drifted, and never builds a mutant that is not the one meant' {
            { New-MemoryMutant -Base 'native-good' -Name 'drift' -Edit @(@{ Old = 'a text that is not in the provider'; New = 'x' }) } | Should -Throw '*occurs 0 times*'
            { New-MemoryMutant -Base 'native-good' -Name 'drift' -Edit @(@{ Old = '$null = Invoke-ScanAzRest'; New = 'x' }) } | Should -Throw '*times, not once*'
        }
    }

    Context 'a fixture that is empty, incomplete or wrong' {

        BeforeAll {
            $good = Join-Path $script:ProviderDir 'native-good.ps1'
            $native = Join-Path $script:FixtureRoot 'native'
            $script:GuardExpect = @(
                @{ Name = 'no provider script is given'; Provider = ''; Fixture = $native; Expected = @('is given a provider script that exists') }
                @{ Name = 'the provider script does not exist'; Provider = (Join-Path $script:Work 'there-is-no-such-provider.ps1'); Fixture = $native; Expected = @('is given a provider script that exists') }
                @{ Name = 'no fixture directory is given'; Provider = $good; Fixture = ''; Expected = @('is given a fixture directory with scenario.json, faults.json and responses', 'ran at least one scenario of the fixture') }
                @{ Name = 'the fixture directory does not exist'; Provider = $good; Fixture = (Join-Path $script:Work 'there-is-no-such-fixture'); Expected = @('is given a fixture directory with scenario.json, faults.json and responses') }
            )
            $edits = @(
                @{ Name = 'a fixture without a responses folder'; Expected = @('is given a fixture directory with scenario.json, faults.json and responses')
                    Change = { param($dir) Remove-Item -LiteralPath (Join-Path $dir 'responses') -Recurse -Force } }
                @{ Name = 'a fixture without the deadline scenario'; Expected = @('declares every required scenario and no scenario of a kind that is unknown')
                    Change = { param($dir) $path = Join-Path $dir 'scenario.json'; $json = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path)); $json.scenarios = @($json.scenarios | Where-Object { $_.kind -cne 'deadline-passes-after-creating' }); [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $json -Depth 20)) } }
                @{ Name = 'a fixture with a scenario of an unknown kind'; Expected = @('declares every required scenario and no scenario of a kind that is unknown')
                    Change = { param($dir) $path = Join-Path $dir 'scenario.json'; $json = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path)); $json.scenarios = @($json.scenarios) + @([pscustomobject]@{ name = 'mystery'; kind = 'mystery' }); [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $json -Depth 20)) } }
                @{ Name = 'a fixture with no scenario at all'; Expected = @('declares every required scenario and no scenario of a kind that is unknown', 'ran at least one scenario of the fixture')
                    Change = { param($dir) $path = Join-Path $dir 'scenario.json'; $json = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path)); $json.scenarios = @(); [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $json -Depth 20)) } }
                @{ Name = 'a scenario that names a fault that faults.json does not define'; Expected = @('names only faults that faults.json defines')
                    Change = { param($dir) $path = Join-Path $dir 'scenario.json'; $json = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path)); $json.scenarios[2].faults = @('a-fault-that-is-not-defined'); [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $json -Depth 20)) } }
                @{ Name = 'a fault that no call ever meets'; Expected = @('meets every fault and hook that its scenario names')
                    Change = { param($dir) $path = Join-Path $dir 'faults.json'; $json = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path)); $json.'restored-read-fails'.pattern = '/a-url-that-nothing-calls/'; [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $json -Depth 20)) } }
                @{ Name = 'a context extension that is not an object'; Expected = @('says in its fixture which kind of provider it is and gives a context that holds a run, a subscription and a source scope')
                    Change = { param($dir) $path = Join-Path $dir 'scenario.json'; $json = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path)); $json.context.extension = 'not an object'; [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $json -Depth 20)) } }
                @{ Name = 'a provider kind that is not native, oss or partner'; Expected = @('says in its fixture which kind of provider it is and gives a context that holds a run, a subscription and a source scope')
                    Change = { param($dir) $path = Join-Path $dir 'scenario.json'; $json = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path)); $json.provider.kind = 'homemade'; [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $json -Depth 20)) } }
                @{ Name = 'a context without a run id'; Expected = @('says in its fixture which kind of provider it is and gives a context that holds a run, a subscription and a source scope')
                    Change = { param($dir) $path = Join-Path $dir 'scenario.json'; $json = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path)); $json.context.runId = ''; [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $json -Depth 20)) } }
                @{ Name = 'a fixture that names no source scope'; Expected = @('says in its fixture which kind of provider it is and gives a context that holds a run, a subscription and a source scope')
                    Change = { param($dir) $path = Join-Path $dir 'scenario.json'; $json = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($path)); $json.sourceScopes = @(); [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $json -Depth 20)) } }
            )
            foreach ($edit in $edits) {
                $dir = Copy-GuardFixture -Name ([guid]::NewGuid().ToString('N'))
                & $edit.Change $dir
                $script:GuardExpect += @{ Name = $edit.Name; Provider = $good; Fixture = $dir; Expected = $edit.Expected }
            }
            $items = @($script:GuardExpect | ForEach-Object { @{ Key = $_.Name; Provider = $_.Provider; Fixture = $_.Fixture } })
            $script:GuardResult = Invoke-SuiteChild -Item $items
        }

        It 'fails the guard that is meant to catch it, and does not pass: <Name>' -ForEach @(
            @{ Name = 'no provider script is given' }
            @{ Name = 'the provider script does not exist' }
            @{ Name = 'no fixture directory is given' }
            @{ Name = 'the fixture directory does not exist' }
            @{ Name = 'a fixture without a responses folder' }
            @{ Name = 'a fixture without the deadline scenario' }
            @{ Name = 'a fixture with a scenario of an unknown kind' }
            @{ Name = 'a fixture with no scenario at all' }
            @{ Name = 'a scenario that names a fault that faults.json does not define' }
            @{ Name = 'a fault that no call ever meets' }
            @{ Name = 'a context extension that is not an object' }
            @{ Name = 'a provider kind that is not native, oss or partner' }
            @{ Name = 'a context without a run id' }
            @{ Name = 'a fixture that names no source scope' }
        ) {
            $result = $script:GuardResult[$Name]
            $result.Started | Should -BeTrue -Because $result.Log
            $failed = @(Get-SuiteTestName -Result $result -State 'Failed')
            $expected = @($script:GuardExpect | Where-Object { $_.Name -ceq $Name })[0].Expected
            foreach ($check in $expected) { @($failed | Where-Object { $_.Contains($check) }).Count | Should -BeGreaterThan 0 -Because "'$Name' must fail '$check'; it failed: $($failed -join '; ')" }
        }
    }

    Context 'the tags that the suite expects of a created resource' {

        BeforeAll {
            Import-Module (Join-Path $script:LibDir 'ForgeRunTag.psm1') -Force -ErrorAction Stop
            $script:CreatedAt = [datetime]::new(2026, 10, 22, 8, 0, 0, [System.DateTimeKind]::Utc)
            $script:TagRun = 'dr-20261022-0a1b2c3d'
            function New-GoodTag {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
                param()
                $tag = Get-ForgeRunTag -RunId $script:TagRun -TtlMinutes 480 -Now $script:CreatedAt
                $ordered = [ordered]@{}
                foreach ($name in @($tag.Keys | Sort-Object)) { $ordered[$name] = [string]$tag[$name] }
                $ordered
            }
        }

        It 'accepts the run tags of Get-ForgeRunTag, and an expiry that is 120 seconds early or late: <Name>' -ForEach @(
            @{ Name = 'exactly the tags'; Expiry = '2026-10-22T16:00:00Z' }
            @{ Name = '120 seconds late'; Expiry = '2026-10-22T16:02:00Z' }
            @{ Name = '120 seconds early'; Expiry = '2026-10-22T15:58:00Z' }
        ) {
            $tag = New-GoodTag
            $tag['forge-expires-utc'] = $Expiry
            @(Get-SuiteTagProblem -Tag $tag -RunId $script:TagRun -TtlMinutes 480 -CreatedAt $script:CreatedAt) | Should -BeNullOrEmpty
        }

        It 'refuses <Name>' -ForEach @(
            @{ Name = 'no tags at all'; Change = { 'none' }; Expect = 'has no tags' }
            @{ Name = 'an empty tag set'; Change = { [ordered]@{} }; Expect = 'has no tags' }
            @{ Name = 'a set without drillId'; Change = { param($t) $t.Remove('drillId'); $t }; Expect = 'the tag drillId is missing' }
            @{ Name = 'a set without forge-drill-id'; Change = { param($t) $t.Remove('forge-drill-id'); $t }; Expect = 'the tag forge-drill-id is missing' }
            @{ Name = 'a set without forge-ttl-minutes'; Change = { param($t) $t.Remove('forge-ttl-minutes'); $t }; Expect = 'the tag forge-ttl-minutes is missing' }
            @{ Name = 'a set without forge-expires-utc'; Change = { param($t) $t.Remove('forge-expires-utc'); $t }; Expect = 'the tag forge-expires-utc is missing' }
            @{ Name = 'a drillId of another run'; Change = { param($t) $t['drillId'] = 'dr-20261022-ffffffff'; $t }; Expect = 'the tag drillId has the wrong value' }
            @{ Name = 'a forge-drill-id of another run'; Change = { param($t) $t['forge-drill-id'] = 'dr-20261022-ffffffff'; $t }; Expect = 'the tag forge-drill-id has the wrong value' }
            @{ Name = 'a drillId in another letter case'; Change = { param($t) $t['drillId'] = 'DR-20261022-0A1B2C3D'; $t }; Expect = 'the tag drillId has the wrong value' }
            @{ Name = 'a TTL of another length'; Change = { param($t) $t['forge-ttl-minutes'] = '60'; $t }; Expect = 'the tag forge-ttl-minutes has the wrong value' }
            @{ Name = 'a tag name in another letter case'; Change = { param($t) $t.Remove('drillId'); $t['DrillId'] = 'dr-20261022-0a1b2c3d'; $t }; Expect = 'the tag drillId is missing' }
            @{ Name = 'an expiry that is not ISO 8601 UTC'; Change = { param($t) $t['forge-expires-utc'] = '2026-10-22 16:00:00'; $t }; Expect = 'is not yyyy-MM-ddTHH:mm:ssZ' }
            @{ Name = 'an expiry a day late'; Change = { param($t) $t['forge-expires-utc'] = '2026-10-23T16:00:00Z'; $t }; Expect = 'creation time plus the TTL' }
            @{ Name = 'an expiry 121 seconds late'; Change = { param($t) $t['forge-expires-utc'] = '2026-10-22T16:02:01Z'; $t }; Expect = 'creation time plus the TTL' }
            @{ Name = 'an expiry 121 seconds early'; Change = { param($t) $t['forge-expires-utc'] = '2026-10-22T15:57:59Z'; $t }; Expect = 'creation time plus the TTL' }
            @{ Name = 'a forge-role that is not well formed'; Change = { param($t) $t['forge-role'] = 'Bad Role'; $t }; Expect = 'Test-ForgeRunTag refuses the tags' }
        ) {
            $tag = & $Change (New-GoodTag)
            if ($tag -is [string]) { $tag = $null }
            $problems = @(Get-SuiteTagProblem -Tag $tag -RunId $script:TagRun -TtlMinutes 480 -CreatedAt $script:CreatedAt)
            $problems.Count | Should -BeGreaterThan 0
            ($problems -join '; ') | Should -BeLike "*$Expect*"
        }
    }

    Context 'the facts about a provider script' {

        BeforeAll {
            function Get-FactOf {
                param([Parameter(Mandatory)][string]$Text)
                $path = Join-Path $TestDrive ('fact-{0}.ps1' -f [guid]::NewGuid().ToString('N'))
                [System.IO.File]::WriteAllText($path, $Text, [System.Text.UTF8Encoding]::new($false))
                Get-SuiteScriptFact -Path $path
            }
            $script:Header = 'param([Parameter(Mandatory)][pscustomobject]$Context, [hashtable]$Options = @{}, [switch]$Preflight)'
        }

        It 'reads the parameters of the entrypoint and sees that -Preflight is a switch' {
            $fact = Get-FactOf -Text ($script:Header + "`nreturn 1")
            @($fact.Parameter) | Should -Be @('Context', 'Options', 'Preflight')
            $fact.PreflightIsSwitch | Should -BeTrue
            $fact.ParseErrorCount | Should -Be 0
        }

        It 'does not take -Preflight for a switch when it is a string, and sees no parameter without a param block' {
            (Get-FactOf -Text 'param([pscustomobject]$Context, [hashtable]$Options, [string]$Preflight)').PreflightIsSwitch | Should -BeFalse
            $none = Get-FactOf -Text 'return 1'
            @($none.Parameter) | Should -BeNullOrEmpty
            $none.PreflightIsSwitch | Should -BeFalse
        }

        It 'reports a script that does not parse' {
            (Get-FactOf -Text 'param(').ParseErrorCount | Should -BeGreaterThan 0
        }

        It 'sees a cleanup in a finally block: <Name>' -ForEach @(
            @{ Name = 'a finally block'; Text = 'try { 1 } finally { Invoke-RestoreCleanup -CleanupRefs @() -Context $Context }'; Expected = $true }
            @{ Name = 'a call nested in a finally block'; Text = 'try { 1 } finally { & { Invoke-RestoreCleanup -CleanupRefs @() -Context $Context } }'; Expected = $true }
            @{ Name = 'a finally block of an outer try'; Text = 'try { try { 1 } finally { Write-Output 1 } } finally { Invoke-RestoreCleanup -CleanupRefs @() -Context $Context }'; Expected = $true }
            @{ Name = 'a catch block that cleans and no finally'; Text = 'try { 1 } catch { Invoke-RestoreCleanup -CleanupRefs @() -Context $Context; throw }'; Expected = $false }
            @{ Name = 'a finally block that cleans nothing'; Text = 'try { 1 } finally { Write-Output 1 }'; Expected = $false }
            @{ Name = 'a cleanup after the try block'; Text = "try { 1 } finally { Write-Output 1 }`nInvoke-RestoreCleanup -CleanupRefs @() -Context `$Context"; Expected = $false }
            @{ Name = 'a cleanup in the try block'; Text = 'try { Invoke-RestoreCleanup -CleanupRefs @() -Context $Context } finally { Write-Output 1 }'; Expected = $false }
            @{ Name = 'no try block'; Text = 'Invoke-RestoreCleanup -CleanupRefs @() -Context $Context'; Expected = $false }
        ) {
            (Get-FactOf -Text $Text).CleanupInFinally | Should -Be $Expected
        }

        It 'counts the verb DELETE as a word, a string or in another letter case, and not as part of another name or a comment: <Name>' -ForEach @(
            @{ Name = 'a bareword'; Text = 'Invoke-ScanAzRest -Method DELETE -Uri $x'; Expected = 1 }
            @{ Name = 'a string'; Text = "Invoke-ScanAzRest -Method 'DELETE' -Uri `$x"; Expected = 1 }
            @{ Name = 'an expandable string in lower case'; Text = 'Invoke-ScanAzRest -Method "delete" -Uri $x'; Expected = 1 }
            @{ Name = 'a bareword in mixed case'; Text = 'Invoke-ScanAzRest -Method Delete -Uri $x'; Expected = 1 }
            @{ Name = 'two of them'; Text = "Invoke-ScanAzRest -Method DELETE -Uri `$x`nInvoke-ScanAzRest -Method 'delete' -Uri `$y"; Expected = 2 }
            @{ Name = 'the name of the cleanup path'; Text = 'Invoke-CleanupDelete -ResourceId $x'; Expected = 0 }
            @{ Name = 'a comment'; Text = '# DELETE the resource later'; Expected = 0 }
            @{ Name = 'another verb'; Text = 'Invoke-ScanAzRest -Method PUT -Uri $x'; Expected = 0 }
        ) {
            (Get-FactOf -Text $Text).DeleteVerbCount | Should -Be $Expected
        }
    }

    Context 'what the suite reads from the log of the fake' {

        BeforeDiscovery {
            $script:Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups'
        }

        BeforeAll {
            function Add-LoggedCall {
                param([Parameter(Mandatory)][pscustomobject]$Arm, [Parameter(Mandatory)][string]$Method, [Parameter(Mandatory)][string]$Path, [string]$Phase = 'run', [object[]]$Ref = @())
                $Arm.Log.Add([pscustomobject]@{ Method = $Method; Path = $Path; ApiVersion = ''; Url = $Path; Body = $null; Index = $Arm.Log.Count; Via = @(); Phase = $Phase; Refs = $Ref })
            }
            $script:Group = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups'
        }

        It 'lists only the calls that write, and not a read or a POST' {
            $arm = New-FakeArm
            foreach ($method in @('GET', 'PUT', 'PATCH', 'DELETE', 'POST')) { Add-LoggedCall -Arm $arm -Method $method -Path "$script:Group/rg-a/providers/A/x" }
            @(Get-SuiteWriteCall -Arm $arm | ForEach-Object { $_.Method }) | Should -Be @('PUT', 'PATCH', 'DELETE')
        }

        It 'lists the writes of one phase only' {
            $arm = New-FakeArm
            Add-LoggedCall -Arm $arm -Method PUT -Path "$script:Group/rg-a/providers/A/x" -Phase 'preflight'
            Add-LoggedCall -Arm $arm -Method PUT -Path "$script:Group/rg-a/providers/A/y" -Phase 'run'
            @(Get-SuiteWriteCall -Arm $arm -Phase 'preflight' | ForEach-Object { $_.Path }) | Should -Be @("$script:Group/rg-a/providers/A/x")
        }

        It 'lists the writes toward a prefix without regard to letter case, and not those toward a group whose name only starts the same' {
            $arm = New-FakeArm
            Add-LoggedCall -Arm $arm -Method PUT -Path "$script:Group/RG-Source-Data/providers/A/x"
            Add-LoggedCall -Arm $arm -Method PUT -Path "$script:Group/rg-source-data2/providers/A/y"
            Add-LoggedCall -Arm $arm -Method DELETE -Path "$script:Group/rg-twin/providers/A/z"
            @(Get-SuiteWriteCall -Arm $arm -PathPrefix @("$script:Group/rg-source-data/") | ForEach-Object { $_.Path }) | Should -Be @("$script:Group/RG-Source-Data/providers/A/x")
        }

        It 'builds the prefixes of the source scopes from names and from ids' {
            $fixture = [pscustomobject]@{ Scenario = [pscustomobject]@{ context = [pscustomobject]@{ subscriptionId = '00000000-0000-0000-0000-000000000003' }; sourceScopes = @('rg-a', '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-b/') } }
            @(Get-SuiteSourcePrefix -Fixture $fixture) | Should -Be @("$script:Group/rg-a/", '/subscriptions/00000000-0000-0000-0000-000000000002/resourceGroups/rg-b/')
        }

        It 'tells what the provider made from what the service made, and leaves out the exempt resources' {
            $arm = New-FakeArm
            $arm.Created.Add([pscustomobject]@{ Index = 0; Id = "$script:Group/rg-a/providers/A/one"; Tags = [ordered]@{}; HasTags = $false; Origin = 'provider'; Phase = 'run'; At = [datetime]::UtcNow })
            $arm.Created.Add([pscustomobject]@{ Index = 1; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/providers/Forge.Test/jobs/job1'; Tags = [ordered]@{}; HasTags = $false; Origin = 'provider'; Phase = 'run'; At = [datetime]::UtcNow })
            $arm.Created.Add([pscustomobject]@{ Index = 1; Id = "$script:Group/rg-a/providers/A/disk"; Tags = [ordered]@{}; HasTags = $false; Origin = 'service'; Phase = 'run'; At = [datetime]::UtcNow })
            $arm.Created.Add([pscustomobject]@{ Index = 1; Id = '/subscriptions/00000000-0000-0000-0000-000000000003/providers/Forge.Test/jobs/made-by-the-service'; Tags = [ordered]@{}; HasTags = $false; Origin = 'service'; Phase = 'run'; At = [datetime]::UtcNow })
            @(Get-SuiteProviderCreation -Arm $arm -ExemptPattern '/providers/Forge\.Test/jobs/' | ForEach-Object { $_.Id }) | Should -Be @("$script:Group/rg-a/providers/A/one")
            @(Get-SuiteProviderCreation -Arm $arm).Count | Should -Be 2
            @(Get-SuiteExpectedGone -Arm $arm -ExemptPattern '/providers/Forge\.Test/jobs/' | ForEach-Object { $_.Id }) | Should -Be @("$script:Group/rg-a/providers/A/one", "$script:Group/rg-a/providers/A/disk", '/subscriptions/00000000-0000-0000-0000-000000000003/providers/Forge.Test/jobs/made-by-the-service')
        }

        It 'says that a ref stands for the resource it names and, at group scope, for the resources of the group: <Name>' -ForEach @(
            @{ Name = 'the same id'; Ref = "$script:Group/rg-a/providers/A/x"; Id = "$script:Group/rg-a/providers/A/x"; Expected = $true }
            @{ Name = 'the same id in another letter case with a slash'; Ref = "$script:Group/RG-A/providers/A/X/"; Id = "$script:Group/rg-a/providers/a/x"; Expected = $true }
            @{ Name = 'a resource of the group of a scope-level ref'; Ref = "$script:Group/rg-a"; Id = "$script:Group/rg-a/providers/A/x"; Expected = $true }
            @{ Name = 'a resource of another group'; Ref = "$script:Group/rg-a"; Id = "$script:Group/rg-b/providers/A/x"; Expected = $false }
            @{ Name = 'a resource of a group whose name starts the same'; Ref = "$script:Group/rg-a"; Id = "$script:Group/rg-a2/providers/A/x"; Expected = $false }
            @{ Name = 'another resource, by a resource-level ref'; Ref = "$script:Group/rg-a/providers/A/y"; Id = "$script:Group/rg-a/providers/A/x"; Expected = $false }
        ) {
            Test-SuiteRefCover -Ref ([pscustomobject]@{ resourceId = $Ref }) -Id $Id | Should -Be $Expected
        }

        It 'finds the ref that must exist before a creating call: <Name>' -ForEach @(
            @{ Name = 'one for the resource, of the run'; Refs = @(@{ kind = 'storage-account'; resourceId = '/x/providers/A/b'; createdByRunId = 'r1' }); Problems = 0 }
            @{ Name = 'one for the resource in another letter case'; Refs = @(@{ kind = 'storage-account'; resourceId = '/X/providers/a/B/'; createdByRunId = 'r1' }); Problems = 0 }
            @{ Name = 'no ref at all'; Refs = @(); Problems = 1 }
            @{ Name = 'a ref of another resource'; Refs = @(@{ kind = 'storage-account'; resourceId = '/x/providers/A/c'; createdByRunId = 'r1' }); Problems = 1 }
            @{ Name = 'a ref of another run'; Refs = @(@{ kind = 'storage-account'; resourceId = '/x/providers/A/b'; createdByRunId = 'r2' }); Problems = 1 }
            @{ Name = 'a ref with no kind'; Refs = @(@{ kind = ''; resourceId = '/x/providers/A/b'; createdByRunId = 'r1' }); Problems = 1 }
        ) {
            $arm = New-FakeArm
            Add-LoggedCall -Arm $arm -Method PUT -Path '/x/providers/A/b' -Ref @($Refs | ForEach-Object { [pscustomobject]$_ })
            @(Get-SuiteRefProblem -Arm $arm -Creation ([pscustomobject]@{ Index = 0; Id = '/x/providers/A/b' }) -RunId 'r1').Count | Should -Be $Problems
        }

        It 'reads the refs of the creating call and not those of a later call: a ref that was recorded after the creation does not count' {
            $arm = New-FakeArm
            Add-LoggedCall -Arm $arm -Method PUT -Path '/x/providers/A/b'
            Add-LoggedCall -Arm $arm -Method GET -Path '/x/providers/A/b' -Ref @([pscustomobject]@{ kind = 'storage-account'; resourceId = '/x/providers/A/b'; createdByRunId = 'r1' })
            @(Get-SuiteRefProblem -Arm $arm -Creation ([pscustomobject]@{ Index = 0; Id = '/x/providers/A/b' }) -RunId 'r1').Count | Should -Be 1
        }

        It 'compares resource ids as lower-case texts without a trailing slash, once each and in order' {
            @(Get-SuiteIdSet -Id @('/B/x/', '/a/Y', '/b/X', $null)) | Should -Be @('/a/y', '/b/x')
            @(Get-SuiteIdSet -Id @()) | Should -BeNullOrEmpty
        }
    }

    Context 'reading a fixture directory' {

        BeforeAll {
            function New-FixtureDir {
                [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
                param([string]$Scenario = '{ "provider": { "kind": "native" } }', [string]$Faults = '{}', [hashtable]$Response = @{ 'a.json' = '[]' }, [switch]$NoResponses)
                $dir = Join-Path $TestDrive ('fx-{0}' -f [guid]::NewGuid().ToString('N'))
                $null = New-Item -ItemType Directory -Path $dir
                if ($Scenario.Length -gt 0) { [System.IO.File]::WriteAllText((Join-Path $dir 'scenario.json'), $Scenario) }
                if ($Faults.Length -gt 0) { [System.IO.File]::WriteAllText((Join-Path $dir 'faults.json'), $Faults) }
                if (-not $NoResponses) {
                    $null = New-Item -ItemType Directory -Path (Join-Path $dir 'responses')
                    foreach ($name in $Response.Keys) { [System.IO.File]::WriteAllText((Join-Path $dir 'responses' $name), $Response[$name]) }
                }
                $dir
            }
        }

        It 'reads a complete directory without a problem' {
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir)
            @($fixture.Problems) | Should -BeNullOrEmpty
            $fixture.Scenario.provider.kind | Should -BeExactly 'native'
        }

        It 'names what is wrong: <Name>' -ForEach @(
            @{ Name = 'no directory'; Dir = ''; Make = ''; Expect = 'the fixture directory is empty or does not exist' }
            @{ Name = 'a directory that does not exist'; Dir = 'there-is-no-such-directory'; Make = ''; Expect = 'the fixture directory is empty or does not exist' }
            @{ Name = 'no scenario.json'; Dir = ''; Make = { New-FixtureDir -Scenario '' }; Expect = 'scenario.json is missing' }
            @{ Name = 'a scenario.json that is not JSON'; Dir = ''; Make = { New-FixtureDir -Scenario '{ not json' }; Expect = 'scenario.json is not valid JSON' }
            @{ Name = 'no faults.json'; Dir = ''; Make = { New-FixtureDir -Faults '' }; Expect = 'faults.json is missing' }
            @{ Name = 'a faults.json that is not JSON'; Dir = ''; Make = { New-FixtureDir -Faults '{ not json' }; Expect = 'faults.json is not a JSON object' }
            @{ Name = 'no responses folder'; Dir = ''; Make = { New-FixtureDir -NoResponses }; Expect = 'the responses folder is missing' }
            @{ Name = 'a responses file that is not an array of entries'; Dir = ''; Make = { New-FixtureDir -Response @{ 'bad.json' = '[ { "method": "GET" } ]' } }; Expect = 'responses/bad.json is not an array of {method, pattern, body}' }
        ) {
            $dir = $(if ($Make -is [scriptblock]) { & $Make } else { $Dir })
            $fixture = Import-SuiteFixture -FixtureDir $dir
            @($fixture.Problems) | Should -Contain $Expect
        }

        It 'keeps the body of a canned answer as the text it was written, so that a date stays text' {
            $body = '{ "properties": { "recoveryPointTime": "2026-10-22T07:30:00Z" } }'
            $entry = '[ { "method": "GET", "pattern": "/p", "body": ' + $body + ' } ]'
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Response @{ 'a.json' = $entry })
            @($fixture.Problems) | Should -BeNullOrEmpty
            $fixture.Responses.Count | Should -Be 1
            $fixture.Responses[0].Method | Should -BeExactly 'GET'
            $fixture.Responses[0].Pattern | Should -BeExactly '/p'
            $fixture.Responses[0].Body | Should -BeExactly $body
        }

        It 'reads the response files in the order of their names' {
            $one = '[ { "method": "GET", "pattern": "/1", "body": {} } ]'
            $two = '[ { "method": "GET", "pattern": "/2", "body": {} } ]'
            $fixture = Import-SuiteFixture -FixtureDir (New-FixtureDir -Response @{ 'b.json' = $two; 'a.json' = $one })
            @($fixture.Responses | ForEach-Object { $_.Pattern }) | Should -Be @('/1', '/2')
        }
    }

    Context 'the fake of ARM that the suite builds on' {

        BeforeAll {
            # The function az that this block stands in front of the command is removed in its AfterAll, and one that was there before comes back.
            $script:AzFunctionBefore = Get-Command -Name az -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Definition
            function global:az { throw 'az was called by a test that must never call it' }
            Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -Force -ErrorAction Stop
            Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop
            $script:Sub = '/subscriptions/00000000-0000-0000-0000-000000000003'
        }

        AfterAll {
            Remove-Item -LiteralPath Function:\az -ErrorAction SilentlyContinue
            if ($null -ne $script:AzFunctionBefore) { . ([scriptblock]::Create("function global:az {`n$($script:AzFunctionBefore)`n}")) }
        }

        BeforeEach {
            $script:Arm = New-FakeArm
            Install-FakeArm -Arm $script:Arm
            $script:Ctx = [pscustomobject]@{ DeadlineUtc = $null }
        }

        It 'keeps a tag value that looks like a date as the text that was sent' {
            $id = "$script:Sub/resourceGroups/g/providers/Microsoft.Storage/storageAccounts/a1"
            $null = Invoke-ScanAzRest -Context $script:Ctx -Uri "${id}?api-version=2026-09-01" -Method PUT -Body @{ tags = @{ 'forge-expires-utc' = '2026-10-22T16:00:00Z'; drillId = 'r1' } }
            [string]$script:Arm.Resources[$id].Tags['forge-expires-utc'] | Should -BeExactly '2026-10-22T16:00:00Z'
            $script:Arm.Created.Count | Should -Be 1
            $script:Arm.Created[0].Origin | Should -BeExactly 'provider'
            $script:Arm.Created[0].HasTags | Should -BeTrue
        }

        It 'counts a PUT of an id that is already there as an update, not as a creation' {
            $id = "$script:Sub/resourceGroups/g/providers/Microsoft.Storage/storageAccounts/a1"
            $null = Invoke-ScanAzRest -Context $script:Ctx -Uri "${id}?api-version=2026-09-01" -Method PUT -Body @{ tags = @{ drillId = 'r1' } }
            $null = Invoke-ScanAzRest -Context $script:Ctx -Uri "${id}?api-version=2026-09-01" -Method PUT -Body @{ tags = @{ drillId = 'r1' } }
            $script:Arm.Created.Count | Should -Be 1
            @($script:Arm.Log | Where-Object { $_.Method -ceq 'PUT' }).Count | Should -Be 2
        }

        It 'answers a canned read when nothing of the fake answers first, and a missing resource with 404' {
            Add-FakeArmResponse -Arm $script:Arm -Method GET -Pattern '/virtualNetworks/v1\?' -Body '{ "name": "v1" }'
            (Invoke-ScanAzRest -Context $script:Ctx -Uri "$script:Sub/resourceGroups/g/providers/Microsoft.Network/virtualNetworks/v1?api-version=2026-01-01").name | Should -BeExactly 'v1'
            $thrown = try { Invoke-ScanAzRest -Context $script:Ctx -Uri "$script:Sub/resourceGroups/g/providers/Microsoft.Network/virtualNetworks/v2?api-version=2026-01-01"; $null } catch { $_ }
            $thrown.FullyQualifiedErrorId | Should -BeExactly 'ScanAzRestFailed'
            $thrown.Exception.StatusCode | Should -Be 404
        }

        It 'answers a canned POST and refuses a POST that nothing canned' {
            Add-FakeArmResponse -Arm $script:Arm -Method POST -Pattern '/restore\?' -Body '{ "jobId": "j1" }'
            (Invoke-ScanAzRest -Context $script:Ctx -Uri "$script:Sub/providers/A/b/c/restore?api-version=2026-10-01" -Method POST).jobId | Should -BeExactly 'j1'
            { Invoke-ScanAzRest -Context $script:Ctx -Uri "$script:Sub/providers/A/b/c/other?api-version=2026-10-01" -Method POST } | Should -Throw
            $script:Arm.Violations.Count | Should -Be 1
        }

        It 'makes the resources of the service on a PUT that matches, with no tags and made now, and lists them on the job' {
            Add-FakeArmEffect -Arm $script:Arm -Pattern '/providers/Forge\.Test/jobs/' -ResourceId @("$script:Sub/resourceGroups/g/providers/Microsoft.Compute/disks/d1")
            $job = Invoke-ScanAzRest -Context $script:Ctx -Uri "$script:Sub/providers/Forge.Test/jobs/j1?api-version=2024-01-01" -Method PUT -Body @{ properties = @{ target = 'g' } }
            @($job.properties.resources) | Should -Be @("$script:Sub/resourceGroups/g/providers/Microsoft.Compute/disks/d1")
            $service = @($script:Arm.Created | Where-Object { $_.Origin -ceq 'service' })
            $service.Count | Should -Be 1
            $service[0].HasTags | Should -BeFalse
            ([datetime]::UtcNow - $script:Arm.Resources["$script:Sub/resourceGroups/g/providers/Microsoft.Compute/disks/d1"].CreatedAt).TotalSeconds | Should -BeLessThan 30
        }

        It 'runs a hook after every PUT whose url matches, and counts it' {
            $script:Marker = [System.Collections.Generic.List[string]]::new()
            $marker = $script:Marker
            Add-FakeArmHook -Arm $script:Arm -Pattern '/storageAccounts/a1\?' -Action ({ $marker.Add('ran') }.GetNewClosure())
            foreach ($name in @('a1', 'a2', 'a1')) { $null = Invoke-ScanAzRest -Context $script:Ctx -Uri "$script:Sub/resourceGroups/g/providers/Microsoft.Storage/storageAccounts/${name}?api-version=2026-09-01" -Method PUT -Body @{ tags = @{ drillId = 'r1' } } }
            $script:Arm.Hooks[0].Fired | Should -Be 2
            $marker.Count | Should -Be 2
        }

        It 'makes the resource and then fails the call for a fault after the effect, and counts the fault as met' {
            $id = "$script:Sub/resourceGroups/g/providers/Microsoft.Storage/storageAccounts/a1"
            Add-FakeArmFault -Arm $script:Arm -Method PUT -Pattern '/storageAccounts/a1\?' -Status 0 -AfterEffect -Times 1
            { Invoke-ScanAzRest -Context $script:Ctx -Uri "${id}?api-version=2026-09-01" -Method PUT -Body @{ tags = @{ drillId = 'r1' } } } | Should -Throw
            Test-FakeArmResource -Arm $script:Arm -Id $id | Should -BeTrue
            $script:Arm.Faults[0].Remaining | Should -BeLessThan $script:Arm.Faults[0].Times
            $null = Invoke-ScanAzRest -Context $script:Ctx -Uri "${id}?api-version=2026-09-01" -Method PUT -Body @{ tags = @{ drillId = 'r1' } }
            $script:Arm.Created.Count | Should -Be 1
        }

        It 'tells a delete of the cleanup path from a delete of other code by the call stack' {
            $id = "$script:Sub/resourceGroups/g/providers/Microsoft.Storage/storageAccounts/a1"
            $other = "$script:Sub/resourceGroups/g/providers/Microsoft.Storage/storageAccounts/a2"
            foreach ($name in @($id, $other)) { $null = Add-FakeArmResource -Arm $script:Arm -Id $name -Tag @{ drillId = 'r1' } }
            $script:Arm.CaptureStack = $true
            $null = Invoke-CleanupDelete -ResourceId $id -ApiVersion '2026-09-01' -Context $script:Ctx
            $null = Invoke-ScanAzRest -Context $script:Ctx -Uri "${other}?api-version=2026-09-01" -Method DELETE
            $removed = @($script:Arm.Removed)
            $removed.Count | Should -Be 2
            ($removed[0].Via -contains 'Invoke-CleanupDelete') | Should -BeTrue
            ($removed[1].Via -contains 'Invoke-CleanupDelete') | Should -BeFalse
            $removed[1].Phase | Should -BeExactly 'none'
        }
    }
}
