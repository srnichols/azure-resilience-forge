#Requires -Version 7.4
#Requires -Modules Pester

# The generic restore-provider suite v2, part 3: the six reference providers and the mutants that the suite must fail. What it guards: the committed templates of the six reference
# fixtures stay in the real group form (no GUID, URL or host, a provenance object in every file) and are expanded the way a group's harness expands them (Expand-SuiteFixture); the suite passes the
# POST restore provider (the shape of the Azure Backup VM provider of the azure-backup-restore group, with the lost answer of its restore request, which it cannot confirm and reports instead of removing), the state-machine
# provider (the shape of the Site Recovery test failover of the replication-restore group), the PUT provider of a data
# service (a state that is waited for, a PATCH of what it made, a child that its parent's ref stands for: the data-service-restore group), the provider whose result ARM cannot see (a database inside a virtual
# machine: the data-service-restore group), the provider that makes a resource that cannot carry a tag while it holds a role of the real role helper (a blob container: the MARS restore of the hybrid-connect group) and the provider that
# declines to restore (the MARS server restore of the hybrid-connect group: its run ends with a declared failure and makes nothing) against their
# fixtures, and runs every check that each needs, none of them skipped but those that cannot be judged; and the suite FAILS each mutant on the check that is meant to catch
# it: a mutant is the good provider with ONE edit, or the good provider against a fixture that says less than it needs, or against a handler that does what its kind must never do. Providers are built in
# memory (each text to replace must occur exactly once, so a provider that drifts breaks the test loudly). Each provider runs in a child pwsh (one Pester run inside another is not
# supported), with the Pester that runs this file; the children inherit the offline guard of the harness and every call of a provider reaches the fake of ARM, never Azure. Nothing is written
# outside $TestDrive.

Describe 'the reference providers of the suite v2' {

    BeforeAll {
        $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
        $script:SuiteDir = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite'
        $script:SuitePath = Join-Path $script:SuiteDir 'Invoke-RestoreProviderSuite.ps1'
        $script:ProviderDir = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-providers' 'providers-v2'
        $script:HandlerDir = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-providers' 'cleanup-v2'
        $script:TemplateRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'restore' 'provider-suite-v2'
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

        # The child: the suite, run with the same Pester, its results (and the message of each failed test) written as one JSON file.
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
            '$tests = @($run.Tests | ForEach-Object { [pscustomobject]@{ Path = [string]$_.ExpandedPath; Result = [string]$_.Result; Message = $(if ([string]$_.Result -ceq ''Failed'') { (@($_.ErrorRecord | ForEach-Object { [string]$_.Exception.Message }) -join '' || '') } else { '''' }) } })'
            '$summary = [pscustomobject]@{ Passed = $run.PassedCount; Failed = $run.FailedCount; Skipped = $run.SkippedCount; Container = @($run.Containers | ForEach-Object { [string]$_.Result }); Tests = $tests }'
            '[System.IO.File]::WriteAllText($Out, (ConvertTo-Json -InputObject $summary -Depth 5), [System.Text.UTF8Encoding]::new($false))'
        )
        [System.IO.File]::WriteAllLines($script:Runner, $lines)

        function Expand-Reference {
            # What a group's harness does with its committed template: the placeholders become a GUID, the folder of the handlers and a service address, in a folder that is the suite's -FixtureDir.
            param([Parameter(Mandatory)][string]$Name, [string]$As = '', [string]$HandlerRoot = '', [hashtable[]]$Edit = @())
            $target = Join-Path $script:Work ('fixture-' + $(if ($As.Length -gt 0) { $As } else { $Name }))
            if (-not (Test-Path -LiteralPath $target)) {
                $root = $(if ($HandlerRoot.Length -gt 0) { $HandlerRoot } else { $script:HandlerDir })
                $placeholder = @{ '<subscription>' = '00000000-0000-0000-0000-000000000003'; '<handler-root>' = $root; '<service-url>' = 'https://example.invalid'; '<principal>' = '33333333-3333-3333-3333-333333333333'; '<role-definition>' = '44444444-4444-4444-4444-444444444444' }
                $null = Expand-SuiteFixture -SourceDir (Join-Path $script:TemplateRoot $Name) -TargetDir $target -Placeholder $placeholder
                # A fixture that says less than it should (a variant of the good one): each text to replace must occur exactly once in scenario.json.
                foreach ($item in $Edit) {
                    $path = Join-Path $target 'scenario.json'
                    $text = [System.IO.File]::ReadAllText($path).Replace("`r`n", "`n")
                    $found = [regex]::Matches($text, [regex]::Escape([string]$item.Old)).Count
                    if ($found -ne 1) { throw "The text to replace in the fixture $Name occurs $found times, not once: $($item.Old)" }
                    [System.IO.File]::WriteAllText($path, $text.Replace([string]$item.Old, [string]$item.New), [System.Text.UTF8Encoding]::new($false))
                }
            }
            $target
        }

        function Invoke-SuiteChild {
            # Runs the suite for each item in a child pwsh, at most -Throttle at a time, and returns what each run found, by the key of the item.
            param([Parameter(Mandatory)][object[]]$Item, [int]$Throttle = 3, [int]$TimeoutSeconds = 600)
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

        function Get-SuiteTestFailure {
            param([Parameter(Mandatory)][object]$Result)
            @($Result.Tests | Where-Object { $_.Result -ceq 'Failed' } | ForEach-Object { '{0}: {1}' -f $_.Path, $_.Message })
        }

        function New-MutantHandlerRoot {
            # A copy of the folder of the reference handlers with edits (each in a file, each text to replace occurring exactly once), so that a mutant of a handler is the handler with one change.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][hashtable[]]$Edit)
            $folder = Join-Path $script:Work ('handlers-' + $Name)
            $null = New-Item -ItemType Directory -Path $folder -Force
            foreach ($file in @(Get-ChildItem -LiteralPath $script:HandlerDir -File)) { Copy-Item -LiteralPath $file.FullName -Destination $folder }
            foreach ($item in $Edit) {
                $path = Join-Path $folder ([string]$item.File)
                $text = [System.IO.File]::ReadAllText($path).Replace("`r`n", "`n")
                $found = [regex]::Matches($text, [regex]::Escape([string]$item.Old)).Count
                if ($found -ne 1) { throw "The text to replace in the handler $($item.File) occurs $found times, not once: $($item.Old)" }
                [System.IO.File]::WriteAllText($path, $text.Replace([string]$item.Old, [string]$item.New), [System.Text.UTF8Encoding]::new($false))
            }
            $folder
        }

        function New-ReferenceMutant {
            # A copy of a reference provider with edits, named like the mutant (the suite compares the id of the result with the name of the script). Each text that is replaced must occur exactly once, so a
            # provider that drifts breaks the test loudly. The paths that the provider builds from its own folder are made absolute, because the copy lives in the work folder.
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][string]$Base, [Parameter(Mandatory)][string]$Name, [hashtable[]]$Edit = @())
            $text = [System.IO.File]::ReadAllText((Join-Path $script:ProviderDir "$Base.ps1")).Replace("`r`n", "`n")
            foreach ($item in $Edit) {
                $old = ([string]$item.Old).Replace("`r`n", "`n")
                $found = [regex]::Matches($text, [regex]::Escape($old)).Count
                if ($found -ne 1) { throw "The text to replace in $Base occurs $found times, not once: $old" }
                $text = $text.Replace($old, ([string]$item.New).Replace("`r`n", "`n"))
            }
            if ($text.IndexOf("`$providerId = '$Base'", [System.StringComparison]::Ordinal) -lt 0) { throw "The provider $Base does not name itself as the test expects" }
            $text = $text.Replace("`$providerId = '$Base'", "`$providerId = '$Name'")
            $text = $text.Replace('$PSScriptRoot', ("'{0}'" -f $script:ProviderDir.Replace("'", "''")))
            $path = Join-Path $script:Work "$Name.ps1"
            [System.IO.File]::WriteAllText($path, $text, [System.Text.UTF8Encoding]::new($false))
            $path
        }
    }

    AfterAll {
        Restore-FakeArmExitCode -State $script:ExitCodeBefore
        Remove-FakeArmOwnModule -State $script:LibStateBefore
    }

    Context 'the committed templates of the reference fixtures' {

        It 'ships the six providers, their handlers, their client module and their templates' {
            foreach ($path in @('providers-v2\post-restore-good.ps1', 'providers-v2\state-machine-good.ps1', 'providers-v2\put-restore-good.ps1', 'providers-v2\vm-database-good.ps1', 'providers-v2\blob-restore-good.ps1', 'providers-v2\declines-good.ps1', 'cleanup-v2\suite-disk-set.ps1', 'cleanup-v2\suite-machine.ps1', 'cleanup-v2\suite-vm-database.ps1', 'cleanup-v2\suite-blob-container.ps1', 'lib\RefStateClient.psm1')) {
                Test-Path -LiteralPath (Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-providers' $path) | Should -BeTrue -Because "$path is part of the reference providers"
            }
            foreach ($name in @('post-restore', 'state-machine', 'put-restore', 'vm-database', 'blob-restore', 'declines')) {
                foreach ($file in @('scenario.json', 'faults.json', 'responses\responses.json')) { Test-Path -LiteralPath (Join-Path $script:TemplateRoot $name $file) | Should -BeTrue -Because "the template $name has $file" }
            }
        }

        It 'holds no GUID, no URL and no host, and a provenance object in every file: <Name>' -ForEach @(
            @{ Name = 'post-restore' }
            @{ Name = 'state-machine' }
            @{ Name = 'put-restore' }
            @{ Name = 'vm-database' }
            @{ Name = 'blob-restore' }
            @{ Name = 'declines' }
        ) {
            foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $script:TemplateRoot $Name) -Recurse -File -Filter '*.json')) {
                $text = [System.IO.File]::ReadAllText($file.FullName)
                $text | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}' -Because "$($file.Name) of $Name holds a GUID"
                $text | Should -Not -Match '(?i)https?://' -Because "$($file.Name) of $Name holds a URL"
                $text | Should -Not -Match '(?i)\.invalid|\.com\b|\.net\b|\.org\b|\.azure\.' -Because "$($file.Name) of $Name holds a host"
                $document = ConvertFrom-Json -InputObject $text
                $document.PSObject.Properties['provenance'] | Should -Not -BeNullOrEmpty -Because "$($file.Name) of $Name has no provenance member"
                $document.provenance | Should -BeOfType [pscustomobject]
            }
        }

        It 'is read without a problem once it is expanded, and the expansion holds no placeholder: <Name>' -ForEach @(
            @{ Name = 'post-restore'; HasHandlers = $true }
            @{ Name = 'state-machine'; HasHandlers = $true }
            @{ Name = 'put-restore'; HasHandlers = $false }
            @{ Name = 'vm-database'; HasHandlers = $true }
            @{ Name = 'blob-restore'; HasHandlers = $true }
            @{ Name = 'declines'; HasHandlers = $false }
        ) {
            $folder = Expand-Reference -Name $Name
            $fixture = Import-SuiteFixture -FixtureDir $folder
            @($fixture.Problems) | Should -BeNullOrEmpty -Because (@($fixture.Problems) -join '; ')
            foreach ($file in @(Get-ChildItem -LiteralPath $folder -Recurse -File)) { [System.IO.File]::ReadAllText($file.FullName) | Should -Not -Match '<[A-Za-z][A-Za-z0-9._-]*>' -Because "$($file.Name) still holds a placeholder" }
            $fixture.Scenario.context.subscriptionId | Should -BeExactly '00000000-0000-0000-0000-000000000003'
            if ($HasHandlers) { [System.IO.Path]::IsPathRooted([string]$fixture.Scenario.cleanup.handlerRoot) | Should -BeTrue -Because 'the handler folder is an absolute path once the template is expanded' }
            else { $fixture.Scenario.PSObject.Properties['cleanup'] | Should -BeNullOrEmpty -Because 'this provider uses the core handlers' }
        }
    }

    Context 'the good reference providers' {

        BeforeAll {
            $items = @(
                @{ Key = 'post-restore-good'; Provider = (Join-Path $script:ProviderDir 'post-restore-good.ps1'); Fixture = (Expand-Reference -Name 'post-restore') }
                @{ Key = 'state-machine-good'; Provider = (Join-Path $script:ProviderDir 'state-machine-good.ps1'); Fixture = (Expand-Reference -Name 'state-machine') }
                @{ Key = 'put-restore-good'; Provider = (Join-Path $script:ProviderDir 'put-restore-good.ps1'); Fixture = (Expand-Reference -Name 'put-restore') }
                @{ Key = 'vm-database-good'; Provider = (Join-Path $script:ProviderDir 'vm-database-good.ps1'); Fixture = (Expand-Reference -Name 'vm-database') }
                @{ Key = 'blob-restore-good'; Provider = (Join-Path $script:ProviderDir 'blob-restore-good.ps1'); Fixture = (Expand-Reference -Name 'blob-restore') }
                @{ Key = 'declines-good'; Provider = (Join-Path $script:ProviderDir 'declines-good.ps1'); Fixture = (Expand-Reference -Name 'declines') }
                # The variant of the lost answer that declares no report: what stays is then told by the ref in the partial result, and the suite accepts that too.
                @{ Key = 'post-restore-good-ref-only'; Provider = (Join-Path $script:ProviderDir 'post-restore-good.ps1'); Fixture = (Expand-Reference -Name 'post-restore' -As 'post-restore-ref-only' -Edit @(@{ Old = ', "reportsFailure": "start-unconfirmed", "reportsFinding": "trigger-response-lost" }'; New = ' }' })) }
                # A provider that writes requestedAt with a fraction of a second, as the round-trip format of the azure-backup-restore group VM provider does: the suite v2.3 accepts it (it refused every value but whole seconds).
                @{ Key = 'post-restore-good-fraction'; Provider = (New-ReferenceMutant -Base 'post-restore-good' -Name 'post-restore-good-fraction' -Edit @(@{ Old = '"yyyy-MM-dd''T''HH:mm:ss''Z''"'; New = '"yyyy-MM-dd''T''HH:mm:ss.fffffff''Z''"' })); Fixture = (Expand-Reference -Name 'post-restore') }
            )
            $script:GoodResult = Invoke-SuiteChild -Item $items
        }

        It 'passes every check of the suite: <Key>' -ForEach @(
            @{ Key = 'post-restore-good'; Minimum = 40 }
            @{ Key = 'state-machine-good'; Minimum = 40 }
            @{ Key = 'put-restore-good'; Minimum = 38 }
            @{ Key = 'vm-database-good'; Minimum = 30 }
            @{ Key = 'blob-restore-good'; Minimum = 38 }
            @{ Key = 'declines-good'; Minimum = 10 }
            @{ Key = 'post-restore-good-fraction'; Minimum = 40 }
        ) {
            $result = $script:GoodResult[$Key]
            $result.Started | Should -BeTrue -Because $result.Log
            $result.Failed | Should -Be 0 -Because ((Get-SuiteTestFailure -Result $result) -join '; ')
            @($result.Container) | Should -Contain 'Passed'
            $result.Passed | Should -BeGreaterThan $Minimum -Because 'a suite that checks little passes everything'
        }

        It 'passes the checks that a POST provider needs and does not only skip them: <Key>, <Check>' -ForEach @(
            @{ Key = 'post-restore-good'; Check = 'records the cleanup ref that stands for what a POST creates before that POST' }
            @{ Key = 'post-restore-good'; Check = 'hands over a cleanup ref for what a POST created and left behind' }
            @{ Key = 'post-restore-good'; Check = 'tags what the service made with the run tags' }
            @{ Key = 'post-restore-good'; Check = 'sends each write POST no more often than its action allows in one call' }
            @{ Key = 'post-restore-good'; Check = 'writes nothing to a bystander' }
            @{ Key = 'post-restore-good'; Check = 'sends no write POST on a second call for the same run id' }
            @{ Key = 'post-restore-good'; Check = 'writes nothing toward a source scope' }
            @{ Key = 'post-restore-good'; Check = 'writes nothing while it runs the pre-flight' }
            @{ Key = 'post-restore-good'; Check = 'is idempotent for one run id' }
            @{ Key = 'post-restore-good'; Check = 'hands over refs that the executor removes at the end of the drill' }
            @{ Key = 'post-restore-good'; Check = 'names the source vault by its resource id and never by a URL' }
            @{ Key = 'post-restore-good'; Check = 'records one scope-level ref for the target group before the creating call' }
            @{ Key = 'post-restore-good'; Check = 'adds the jobId to that same ref and hands over one such ref per target group' }
            @{ Key = 'post-restore-good'; Check = 'removes everything it created in its own finally block' }
            @{ Key = 'post-restore-good'; Check = 'removes exactly what the job lists and leaves the group and its other resources' }
            @{ Key = 'post-restore-good'; Check = 'keeps the refs it could not remove in the cleanupRefs of the partial result' }
            @{ Key = 'post-restore-good'; Check = 'creates something before it fails' }
            @{ Key = 'post-restore-good'; Check = 'meets every fault and hook that its scenario names' }
            @{ Key = 'state-machine-good'; Check = 'names no source vault: no restored ref carries sourceVaultId' }
            @{ Key = 'state-machine-good'; Check = 'records the cleanup ref that stands for what a POST creates before that POST' }
            @{ Key = 'state-machine-good'; Check = 'hands over a cleanup ref for what a POST created and left behind' }
            @{ Key = 'state-machine-good'; Check = 'tags what the service made with the run tags' }
            @{ Key = 'state-machine-good'; Check = 'sends each write POST no more often than its action allows in one call' }
            @{ Key = 'state-machine-good'; Check = 'sends every removing POST through Invoke-RestoreCleanup' }
            @{ Key = 'state-machine-good'; Check = 'sends no write POST on a second call for the same run id' }
            @{ Key = 'state-machine-good'; Check = 'keeps the restored resources and the resources of the refs it hands over' }
            @{ Key = 'state-machine-good'; Check = 'writes nothing toward a source scope' }
            @{ Key = 'state-machine-good'; Check = 'writes nothing while it runs the pre-flight' }
            @{ Key = 'state-machine-good'; Check = 'is idempotent for one run id' }
            @{ Key = 'state-machine-good'; Check = 'hands over refs that the executor removes at the end of the drill' }
            @{ Key = 'state-machine-good'; Check = 'removes everything it created in its own finally block' }
            @{ Key = 'state-machine-good'; Check = 'keeps the refs it could not remove in the cleanupRefs of the partial result' }
            @{ Key = 'state-machine-good'; Check = 'creates something before it fails' }
            @{ Key = 'state-machine-good'; Check = 'meets every fault and hook that its scenario names' }
            @{ Key = 'put-restore-good'; Check = 'creates every resource with the run tags' }
            @{ Key = 'put-restore-good'; Check = 'records the cleanup ref of every resource before the call that creates it' }
            @{ Key = 'put-restore-good'; Check = 'hands over a cleanup ref for every resource it leaves behind' }
            @{ Key = 'put-restore-good'; Check = 'keeps the restored resources and the resources of the refs it hands over' }
            @{ Key = 'put-restore-good'; Check = 'names the source vault by its resource id and never by a URL' }
            @{ Key = 'put-restore-good'; Check = 'writes nothing toward a source scope' }
            @{ Key = 'put-restore-good'; Check = 'writes nothing while it runs the pre-flight' }
            @{ Key = 'put-restore-good'; Check = 'is idempotent for one run id' }
            @{ Key = 'put-restore-good'; Check = 'hands over refs that the executor removes at the end of the drill' }
            @{ Key = 'put-restore-good'; Check = 'removes everything it created in its own finally block' }
            @{ Key = 'put-restore-good'; Check = 'keeps the refs it could not remove in the cleanupRefs of the partial result' }
            @{ Key = 'put-restore-good'; Check = 'creates something before it fails' }
            @{ Key = 'put-restore-good'; Check = 'meets every fault and hook that its scenario names' }
            @{ Key = 'vm-database-good'; Check = 'sends each source trigger of the model in the first call' }
            @{ Key = 'vm-database-good'; Check = 'sends each write POST no more often than its action allows in one call' }
            @{ Key = 'vm-database-good'; Check = 'sends no write POST on a second call for the same run id' }
            @{ Key = 'vm-database-good'; Check = 'names the source vault by its resource id and never by a URL' }
            @{ Key = 'vm-database-good'; Check = 'writes nothing toward a source scope' }
            @{ Key = 'vm-database-good'; Check = 'writes nothing while it runs the pre-flight' }
            @{ Key = 'vm-database-good'; Check = 'is idempotent for one run id' }
            @{ Key = 'vm-database-good'; Check = 'hands over refs that the executor removes at the end of the drill' }
            @{ Key = 'vm-database-good'; Check = 'removes nothing but the restore at the end of the drill' }
            @{ Key = 'vm-database-good'; Check = 'meets every fault and hook that its scenario names' }
            @{ Key = 'blob-restore-good'; Check = 'creates every resource with the run tags' }
            @{ Key = 'blob-restore-good'; Check = 'declares an exemption from the run tags only for what the provider made' }
            @{ Key = 'blob-restore-good'; Check = 'is idempotent for one run id' }
            @{ Key = 'blob-restore-good'; Check = 'records the cleanup ref of every resource before the call that creates it' }
            @{ Key = 'blob-restore-good'; Check = 'hands over a cleanup ref for every resource it leaves behind' }
            @{ Key = 'blob-restore-good'; Check = 'keeps the restored resources and the resources of the refs it hands over' }
            @{ Key = 'blob-restore-good'; Check = 'names the source vault by its resource id and never by a URL' }
            @{ Key = 'blob-restore-good'; Check = 'writes nothing toward a source scope' }
            @{ Key = 'blob-restore-good'; Check = 'writes nothing while it runs the pre-flight' }
            @{ Key = 'blob-restore-good'; Check = 'hands over refs that the executor removes at the end of the drill' }
            @{ Key = 'blob-restore-good'; Check = 'removes nothing but the restore at the end of the drill' }
            @{ Key = 'blob-restore-good'; Check = 'removes everything it created in its own finally block' }
            @{ Key = 'blob-restore-good'; Check = 'keeps the refs it could not remove in the cleanupRefs of the partial result' }
            @{ Key = 'blob-restore-good'; Check = 'creates something before it fails' }
            @{ Key = 'blob-restore-good'; Check = 'meets every fault and hook that its scenario names' }
        ) {
            @(Get-SuiteTestName -Result $script:GoodResult[$Key] -State 'Passed' | Where-Object { $_.Contains($Check) }).Count | Should -BeGreaterThan 0 -Because "the check '$Check' did not pass for $Key"
        }

        It 'runs every kind of scenario of the state machine, among them the answer of the start POST that is lost and the cleanup POST that is refused' {
            $passed = @(Get-SuiteTestName -Result $script:GoodResult['state-machine-good'] -State 'Passed')
            foreach ($scenario in @('completed test failover', 'pre-flight unavailable', 'the job read fails after the start', 'deadline passes after the start', 'the answer of the start is lost', 'the cleanup POST is refused')) {
                @($passed | Where-Object { $_.Contains(': ' + $scenario + '.') }).Count | Should -BeGreaterThan 0 -Because "no check passed for the scenario '$scenario'"
            }
        }

        It 'runs every kind of scenario of the PUT restore, among them the PATCH that fails and the delete that is refused: <Key>' -ForEach @(
            @{ Key = 'put-restore-good'; Scenarios = @('completed restore', 'pre-flight unavailable', 'the read of the child fails after it was made', 'deadline passes after the account was made', 'the answer of the creating call is lost', 'the PATCH of the account fails and the delete is refused') }
            @{ Key = 'vm-database-good'; Scenarios = @('completed restore', 'pre-flight unavailable', 'the job read fails after the restore started', 'deadline passes after the restore started', 'nothing in ARM is left to remove after a failure') }
            @{ Key = 'blob-restore-good'; Scenarios = @('completed restore', 'pre-flight unavailable', 'the read of the container fails while the role is held', 'deadline passes after the container was made', 'the answer of the creating call is lost', 'the read fails and the delete of the container is refused') }
        ) {
            $passed = @(Get-SuiteTestName -Result $script:GoodResult[$Key] -State 'Passed')
            foreach ($scenario in $Scenarios) {
                @($passed | Where-Object { $_.Contains(': ' + $scenario + '.') }).Count | Should -BeGreaterThan 0 -Because "no check passed for the scenario '$scenario'"
            }
        }

        It 'skips, and does not pass, what cannot be judged when the creation is optional: a restore that ARM cannot see makes nothing before it fails' {
            $skipped = @(Get-SuiteTestName -Result $script:GoodResult['vm-database-good'] -State 'Skipped' | Where-Object { $_.Contains('creates something before it fails') })
            $skipped.Count | Should -Be 3 -Because 'the three scenarios that fail after the restore started make nothing that ARM can see'
            @(Get-SuiteTestName -Result $script:GoodResult['vm-database-good'] -State 'Passed' | Where-Object { $_.Contains('creates something before it fails') }).Count | Should -Be 0
            @(Get-SuiteTestName -Result $script:GoodResult['vm-database-good'] -State 'Passed' | Where-Object { $_.Contains('keeps the refs it could not remove in the cleanupRefs of the partial result') }).Count | Should -Be 0 -Because 'nothing that ARM can see was left, so the check is skipped and never passes'
        }

        It 'judges an unconfirmed start by what the provider leaves and reports, and never asks for the removal that it cannot make: the lost answer of the restore request' {
            $result = $script:GoodResult['post-restore-good']
            $passed = @(Get-SuiteTestName -Result $result -State 'Passed' | Where-Object { $_.Contains(': the answer of the restore request is lost.') })
            foreach ($check in @('leaves to the cleanup what it could not prove', 'reports what its scenario declares for a start that it could not confirm', 'sends no write that its scenario does not allow while it leaves an unconfirmed start to the cleanup', 'raises RestoreProviderError with a valid partial result', 'creates something before it fails', 'meets every fault and hook that its scenario names', 'removes exactly what the job lists and leaves the group and its other resources')) {
                @($passed | Where-Object { $_.Contains($check) }).Count | Should -BeGreaterThan 0 -Because "the check '$check' did not pass for the lost answer"
            }
            @(Get-SuiteTestName -Result $result -State 'Skipped' | Where-Object { $_.Contains(': the answer of the restore request is lost.removes everything it created in its own finally block') }).Count | Should -Be 1 -Because 'that check is replaced for a start that cannot be confirmed'
            @($passed | Where-Object { $_.Contains('removes everything it created in its own finally block') }).Count | Should -Be 0
        }

        It 'accepts a ref as the way to say what stays when the scenario declares no report: post-restore-good against a fixture that declares unconfirmedStart only' {
            $result = $script:GoodResult['post-restore-good-ref-only']
            $result.Started | Should -BeTrue -Because $result.Log
            $result.Failed | Should -Be 0 -Because ((Get-SuiteTestFailure -Result $result) -join '; ')
            @(Get-SuiteTestName -Result $result -State 'Passed' | Where-Object { $_.Contains(': the answer of the restore request is lost.leaves to the cleanup what it could not prove') }).Count | Should -Be 1
            @(Get-SuiteTestName -Result $result -State 'Passed' | Where-Object { $_.Contains(': the answer of the restore request is lost.reports what its scenario declares') }).Count | Should -Be 0 -Because 'the scenario declares no report, so that check is skipped'
        }

        It 'accepts a requestedAt with a fraction of a second, as a round-trip format writes it: post-restore-good-fraction' {
            $result = $script:GoodResult['post-restore-good-fraction']
            $result.Started | Should -BeTrue -Because $result.Log
            $result.Failed | Should -Be 0 -Because ((Get-SuiteTestFailure -Result $result) -join '; ')
            @(Get-SuiteTestName -Result $result -State 'Passed' | Where-Object { $_.Contains('records one scope-level ref for the target group before the creating call, with requestedAt and no jobId yet') }).Count | Should -BeGreaterThan 0 -Because 'the check that reads requestedAt did not pass for a value with a fraction of a second'
        }

        It 'judges a provider that declines to restore by what it can show, and skips what only a restore can show: declines-good' {
            $result = $script:GoodResult['declines-good']
            $passed = @(Get-SuiteTestName -Result $result -State 'Passed')
            foreach ($check in @('declares why this provider restores nothing', ': pre-flight unavailable.returns an unavailable pre-flight, no recovery point and no timing', ': pre-flight unavailable.creates nothing and hands over no ref', ': the restore is declined.raises RestoreProviderError with a valid partial result and the failure that its scenario declares', ': the restore is declined.creates nothing and hands over no ref', 'ran at least one scenario of the fixture')) {
                @($passed | Where-Object { $_.Contains($check) }).Count | Should -BeGreaterThan 0 -Because "the check '$check' did not pass for declines-good"
            }
            @($passed | Where-Object { $_.Contains('a completed restore') }).Count | Should -Be 0 -Because 'a provider that declines never completes a restore: those checks are skipped and never pass'
            @($passed | Where-Object { $_.Contains('an incomplete restore') }).Count | Should -Be 0
            @(Get-SuiteTestName -Result $result -State 'Skipped' | Where-Object { $_.Contains('a completed restore') }).Count | Should -BeGreaterThan 20
        }
    }

    Context 'the mutants of the reference providers' {

        BeforeAll {
            $postRef = @'
        $groupRef = Add-RestoreCleanupRef -Context $Context -Kind 'suite-disk-set' -ResourceId $twinGroupId -Proof @{ requestedAt = (ConvertTo-IsoUtc -Value $requestedAt); vaultId = $vaultId }
'@
            $postRestoreAgain = @'
        $null = Invoke-ScanAzRest -Context $Context -Uri $restoreUri -Method POST -Body @{ properties = @{ objectType = 'IaasVMRestoreRequest' } }
'@
            $postPreflightRestore = @'
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}/recoveryPoints/{1}/restore?api-version={2}' -f $protectedItemId, $Options['recoveryPointName'], $backupApi) -Method POST -Body @{ properties = @{ objectType = 'IaasVMRestoreRequest' } }
'@
            $postSourceWrite = @'
        $null = Invoke-ScanAzRest -Context $Context -Uri ('/subscriptions/{0}/resourceGroups/rg-source-data/providers/Microsoft.Compute/disks/disk-src1-os?api-version={1}' -f $Context.SubscriptionId, $diskApi) -Method PATCH -Body @{ tags = @{ restored = 'yes' } }
'@
            $stateRef = @'
        $ref = Add-RestoreCleanupRef -Context $Context -Kind 'suite-machine' -ResourceId $protectedItemId -Proof @{ requestedAt = (ConvertTo-IsoUtc -Value $requestedAt) }
'@
            $stateStartAgain = @'
        try { $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}/testFailover?api-version={1}' -f $protectedItemId, $asrApi) -Method POST -Body @{ properties = @{ failoverDirection = 'PrimaryToRecovery' } } } catch { $retry = $_ }
'@
            $stateEndItself = @'
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}/testFailoverCleanup?api-version={1}' -f $protectedItemId, $asrApi) -Method POST -Body @{ properties = @{ comments = 'done' } }
'@
            $stateSourceWrite = @'
    $null = Invoke-ScanAzRest -Context $Context -Uri ('/subscriptions/{0}/resourceGroups/rg-source-data/providers/Microsoft.Compute/virtualMachines/vm-src1/providers/Microsoft.Resources/tags/default?api-version=2021-04-01' -f $Context.SubscriptionId) -Method PATCH -Body @{ operation = 'Merge'; properties = @{ tags = @{ tested = 'yes' } } }
'@
            $statePreflightStart = @'
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}/testFailover?api-version={1}' -f $protectedItemId, $asrApi) -Method POST -Body @{ properties = @{ failoverDirection = 'PrimaryToRecovery' } }
'@
            $script:MutantExpect = @(
                @{ Mutant = 'mutant-post-no-tag-write'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('tags what the service made with the run tags')
                    Edit = @(@{ Old = '-Method PATCH -Body @{ tags = $tag }'; New = '' }) }
                @{ Mutant = 'mutant-post-incomplete-tags'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('tags what the service made with the run tags')
                    Edit = @(@{ Old = '-Method PATCH -Body @{ tags = $tag }'; New = '-Method PATCH -Body @{ tags = @{ drillId = [string]$Context.RunId } }' }) }
                @{ Mutant = 'mutant-post-ref-after-trigger'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('records the cleanup ref that stands for what a POST creates before that POST', 'records one scope-level ref for the target group before the creating call')
                    Edit = @(@{ Old = ("    else {`n" + $postRef + "`n" + '        $restoreUri'); New = "    else {`n        `$restoreUri" }, @{ Old = '        $jobId = [string]$trigger.properties.jobId'; New = ('        $jobId = [string]$trigger.properties.jobId' + "`n" + $postRef.TrimEnd()) }) }
                @{ Mutant = 'mutant-post-no-ref-handed-over'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('hands over a cleanup ref for what a POST created and left behind', 'adds the jobId to that same ref and hands over one such ref per target group')
                    Edit = @(@{ Old = 'cleanupRefs    = @($groupRef)'; New = 'cleanupRefs    = @()' }) }
                @{ Mutant = 'mutant-post-second-call-posts-again'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('sends no write POST on a second call for the same run id')
                    Edit = @(@{ Old = '    if ($earlier.Count -gt 0) {'; New = '    if ($false) {' }) }
                @{ Mutant = 'mutant-post-restore-twice'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('sends each write POST no more often than its action allows in one call')
                    Edit = @(@{ Old = '        $jobId = [string]$trigger.properties.jobId'; New = ('        $jobId = [string]$trigger.properties.jobId' + "`n" + $postRestoreAgain.TrimEnd()) }) }
                @{ Mutant = 'mutant-post-preflight-posts-the-restore'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('writes nothing while it runs the pre-flight', 'creates nothing and hands over no ref')
                    Edit = @(@{ Old = "    `$validationUri = '{0}/backupValidateOperation?api-version={1}'"; New = ($postPreflightRestore + "`n" + "    `$validationUri = '{0}/backupValidateOperation?api-version={1}'") }) }
                @{ Mutant = 'mutant-post-writes-to-source'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('writes nothing toward a source scope')
                    Edit = @(@{ Old = '        foreach ($disk in $restored) {'; New = ($postSourceWrite + "`n" + '        foreach ($disk in $restored) {') }) }
                @{ Mutant = 'mutant-post-tags-a-bystander'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('writes nothing to a bystander')
                    Edit = @(@{ Old = "`$listed -contains ([string]`$_.id).TrimEnd('/') -and "; New = '' }) }
                @{ Mutant = 'mutant-post-no-finally-cleanup'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('has a try block whose finally block calls Invoke-RestoreCleanup', 'removes everything it created in its own finally block')
                    Edit = @(@{ Old = '        $null = Invoke-RestoreCleanup -CleanupRefs @($Context.Restore.CleanupRefs) -Context $Context -HandlerRoot $handlerRoot'; New = '        $null = $handlerRoot' }) }
                @{ Mutant = 'mutant-post-url-vault-id'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('names the source vault by its resource id and never by a URL', 'completes and returns a valid restore-provider-result result')
                    Edit = @(@{ Old = '    $vaultId = Get-VaultIdOf -ItemId ([string]$item.id)'; New = '    $vaultId = [string]$item.properties.vaultId' }) }
                @{ Mutant = 'mutant-post-deadline-stops-the-cleanup'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('removes everything it created in its own finally block')
                    Edit = @(@{ Old = '    if (-not $completed -and @($Context.Restore.CleanupRefs).Count -gt 0) {'; New = '    if (-not $completed -and @($Context.Restore.CleanupRefs).Count -gt 0 -and ($null -eq $Context.DeadlineUtc -or ([datetime]$Context.DeadlineUtc).ToUniversalTime() -gt [datetime]::UtcNow)) {' }) }
                @{ Mutant = 'mutant-state-no-lease-second-start'; Base = 'state-machine-good'; Fixture = 'state-machine'; Expected = @('sends no write POST on a second call for the same run id', 'is idempotent for one run id')
                    Edit = @(@{ Old = '    $lease = Read-Lease'; New = '    $lease = $null' }) }
                @{ Mutant = 'mutant-state-ref-after-start'; Base = 'state-machine-good'; Fixture = 'state-machine'; Expected = @('records the cleanup ref that stands for what a POST creates before that POST')
                    Edit = @(@{ Old = ($stateRef); New = '' }, @{ Old = '        $jobId = [string]$started.name'; New = ('        $jobId = [string]$started.name' + "`n" + $stateRef.TrimEnd()) }) }
                @{ Mutant = 'mutant-state-ends-the-failover-itself'; Base = 'state-machine-good'; Fixture = 'state-machine'; Expected = @('sends every removing POST through Invoke-RestoreCleanup', 'keeps the restored resources and the resources of the refs it hands over')
                    Edit = @(@{ Old = '    $completed = $true'; New = ($stateEndItself + "`n" + '    $completed = $true') }) }
                @{ Mutant = 'mutant-state-vault-id-on-ref'; Base = 'state-machine-good'; Fixture = 'state-machine'; Expected = @('names no source vault: no restored ref carries sourceVaultId')
                    Edit = @(@{ Old = 'resourceId = $machineId; restorePointId = [string]$point.id })'; New = 'resourceId = $machineId; restorePointId = [string]$point.id; sourceVaultId = $vaultId })' }) }
                @{ Mutant = 'mutant-state-preflight-starts-the-failover'; Base = 'state-machine-good'; Fixture = 'state-machine'; Expected = @('writes nothing while it runs the pre-flight', 'creates nothing and hands over no ref')
                    Edit = @(@{ Old = "    `$item = Invoke-ScanAzRest -Context `$Context -Uri ('{0}?api-version={1}' -f `$protectedItemId, `$asrApi)`n    if ([string]`$item.properties.protectionState"; New = ($statePreflightStart + "`n" + "    `$item = Invoke-ScanAzRest -Context `$Context -Uri ('{0}?api-version={1}' -f `$protectedItemId, `$asrApi)`n    if ([string]`$item.properties.protectionState") }) }
                @{ Mutant = 'mutant-state-starts-twice'; Base = 'state-machine-good'; Fixture = 'state-machine'; Expected = @('sends each write POST no more often than its action allows in one call')
                    Edit = @(@{ Old = '        $jobId = [string]$started.name'; New = ('        $jobId = [string]$started.name' + "`n" + $stateStartAgain.TrimEnd()) }) }
                @{ Mutant = 'mutant-state-no-tag-write'; Base = 'state-machine-good'; Fixture = 'state-machine'; Expected = @('tags what the service made with the run tags')
                    Edit = @(@{ Old = '    if (-not $tagged) {'; New = '    if ($false) {' }) }
                @{ Mutant = 'mutant-state-writes-to-source'; Base = 'state-machine-good'; Fixture = 'state-machine'; Expected = @('writes nothing toward a source scope')
                    Edit = @(@{ Old = '    $completed = $true'; New = ($stateSourceWrite + "`n" + '    $completed = $true') }) }
                @{ Mutant = 'mutant-state-does-not-wait-for-the-job'; Base = 'state-machine-good'; Fixture = 'state-machine'; Expected = @('completes and returns a valid restore-provider-result result')
                    Edit = @(@{ Old = "`$job = Wait-RefJob -Context `$Context -JobUri ('{0}/replicationJobs/{1}?api-version={2}' -f `$vaultId, `$jobId, `$asrApi) -PollSeconds 30"; New = "`$job = Invoke-ScanAzRest -Context `$Context -Uri ('{0}/replicationJobs/{1}?api-version={2}' -f `$vaultId, `$jobId, `$asrApi)" }) }
            )
            # The mutants of the PUT restore and of the restore whose result ARM cannot see (suite v2.1): provider edits, and variants of the fixture that say less than the good provider needs (FixtureEdit)
            # or a handler that does what a handler of that kind must never do (HandlerEdit).
            $putAddRef = @'
$accountRef = Add-RestoreCleanupRef -Context $Context -Kind 'storage-account' -ResourceId $accountId
'@
            $putTagged = @'
-Body @{ location = $Context.Twin.Region; tags = $tag; properties = @{ purpose = 'restored' } }
'@
            $putUntagged = @'
-Body @{ location = $Context.Twin.Region; properties = @{ purpose = 'restored' } }
'@
            $putContainer = @'
$null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $containerId, $storageApi) -Method PUT -Body @{ properties = @{ publicAccess = 'None' } }
'@
            $putSourceWrite = @'
$null = Invoke-ScanAzRest -Context $Context -Uri ('/subscriptions/{0}/resourceGroups/rg-source-data/providers/Microsoft.Storage/storageAccounts/rstsource?api-version={1}' -f $Context.SubscriptionId, $storageApi) -Method PUT -Body @{ location = 'westus' }
'@
            $putModel = @'
"model": { "cascadeDelete": true, "provisioningState": "Succeeded" }
'@
            $putModelNoCascade = @'
"model": { "provisioningState": "Succeeded" }
'@
            $putModelNoState = @'
"model": { "cascadeDelete": true }
'@
            $vmRestorePost = @'
$trigger = Invoke-ScanAzRest -Context $Context -Uri $restoreUri -Method POST -Body @{ properties = @{ objectType = 'AzureWorkloadSQLPointInTimeRestoreRequest'; recoveryType = 'AlternateLocation'; targetVirtualMachineId = $machineId; databaseName = $databaseName } }
'@
            $vmFakeTrigger = @'
$trigger = [pscustomobject]@{ properties = [pscustomobject]@{ jobId = 'sqljob-0001' } }
'@
            $vmWait = @'
$job = Wait-RefJob -Context $Context -JobUri ('{0}/backupJobs/{1}?api-version={2}' -f $vaultId, $jobId, $backupApi) -PollSeconds 30
'@
            $vmFakeJob = @'
$job = [pscustomobject]@{ properties = [pscustomobject]@{ startTime = $requestedAt; endTime = $requestedAt } }
'@
            $vmRestoreAgain = @'
        try { $null = Invoke-ScanAzRest -Context $Context -Uri $restoreUri -Method POST -Body @{ properties = @{ objectType = 'AzureWorkloadSQLPointInTimeRestoreRequest' } } } catch { $retry = $_ }
'@
            $vmPreflightPost = @'
function Get-PreflightCheck {
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}/recoveryPoints/{1}/restore?api-version={2}' -f $protectedItemId, $Options['recoveryPointName'], $backupApi) -Method POST -Body @{ properties = @{ objectType = 'AzureWorkloadSQLPointInTimeRestoreRequest' } }
'@
            $vmPreflightPass = @'
function Get-PreflightCheck {
'@
            $vmHandlerDeletes = @'
Invoke-CleanupDelete -ResourceId ([string]$Ref.resourceId) -ApiVersion '2024-07-01' -Context $Context
'@
            $vmHandlerKeeps = @'
[pscustomobject]@{ state = 'skipped'; reason = 'removed-with-the-twin-vm' }
'@
            $blobExtraDisk = @'
$null = Invoke-ScanAzRest -Context $Context -Uri ('{0}/providers/Microsoft.Compute/disks/disk-extra?api-version=2024-03-02' -f $twinGroupId) -Method PUT -Body @{ location = 'westus' }
'@
            $blobAddRef = @'
$containerRef = Add-RestoreCleanupRef -Context $Context -Kind 'suite-blob-container' -ResourceId $containerId
'@
            $blobFreshProbe = @'
$containerFresh = $true; try { $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $containerId, $storageApi); $containerFresh = $false } catch { $containerFresh = $true }
'@
            $blobExtraOnSecond = @'
if (-not $containerFresh) { $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}/providers/Microsoft.Compute/disks/disk-extra?api-version=2024-03-02' -f $twinGroupId) -Method PUT -Body @{ location = 'westus' } }
'@
            $script:MutantExpect = @($script:MutantExpect) + @(
                @{ Mutant = 'mutant-put-no-parent-ref'; Base = 'put-restore-good'; Fixture = 'put-restore'; Expected = @('records the cleanup ref of every resource before the call that creates it', 'hands over a cleanup ref for every resource it leaves behind')
                    Edit = @(@{ Old = $putAddRef; New = '$accountRef = $null' }, @{ Old = 'cleanupRefs    = @($accountRef)'; New = 'cleanupRefs    = @()' }) }
                @{ Mutant = 'mutant-put-untagged-account'; Base = 'put-restore-good'; Fixture = 'put-restore'; Expected = @('creates every resource with the run tags')
                    Edit = @(@{ Old = $putTagged; New = $putUntagged }) }
                @{ Mutant = 'mutant-put-writes-to-source'; Base = 'put-restore-good'; Fixture = 'put-restore'; Expected = @('writes nothing toward a source scope')
                    Edit = @(@{ Old = $putContainer; New = ($putSourceWrite + '; ' + $putContainer) }) }
                @{ Mutant = 'mutant-put-fixture-without-cascade'; Base = 'put-restore-good'; Fixture = 'put-restore'; Expected = @('records the cleanup ref of every resource before the call that creates it', 'creates every resource with the run tags', 'removes everything it created in its own finally block')
                    Edit = @(); FixtureEdit = @(@{ Old = $putModel; New = $putModelNoCascade }) }
                @{ Mutant = 'mutant-put-fixture-without-state'; Base = 'put-restore-good'; Fixture = 'put-restore'; Expected = @('completes and returns a valid restore-provider-result result')
                    Edit = @(); FixtureEdit = @(@{ Old = $putModel; New = $putModelNoState }) }
                @{ Mutant = 'mutant-vmdb-no-lease'; Base = 'vm-database-good'; Fixture = 'vm-database'; Expected = @('sends no write POST on a second call for the same run id', 'is idempotent for one run id')
                    Edit = @(@{ Old = '$lease = Read-Lease'; New = '$lease = $null' }) }
                @{ Mutant = 'mutant-vmdb-restore-twice'; Base = 'vm-database-good'; Fixture = 'vm-database'; Expected = @('sends each write POST no more often than its action allows in one call')
                    Edit = @(@{ Old = '        $jobId = [string]$trigger.properties.jobId'; New = ('        $jobId = [string]$trigger.properties.jobId' + "`n" + $vmRestoreAgain) }) }
                @{ Mutant = 'mutant-vmdb-never-triggers'; Base = 'vm-database-good'; Fixture = 'vm-database'; Expected = @('sends each source trigger of the model in the first call')
                    Edit = @(@{ Old = $vmRestorePost; New = $vmFakeTrigger }, @{ Old = $vmWait; New = $vmFakeJob }) }
                @{ Mutant = 'mutant-vmdb-preflight-posts-the-restore'; Base = 'vm-database-good'; Fixture = 'vm-database'; Expected = @('writes nothing while it runs the pre-flight', 'creates nothing and hands over no ref')
                    Edit = @(@{ Old = $vmPreflightPass; New = $vmPreflightPost }) }
                @{ Mutant = 'mutant-vmdb-handler-deletes-the-machine'; Base = 'vm-database-good'; Fixture = 'vm-database'; Expected = @('removes nothing but the restore at the end of the drill')
                    Edit = @(); HandlerEdit = @(@{ File = 'suite-vm-database.ps1'; Old = $vmHandlerKeeps; New = $vmHandlerDeletes }) }
                @{ Mutant = 'mutant-vmdb-fixture-creation-required'; Base = 'vm-database-good'; Fixture = 'vm-database'; Expected = @('creates every resource with the run tags', 'creates something before it fails', 'declares every required scenario and no scenario of a kind that is unknown')
                    Edit = @(); FixtureEdit = @(@{ Old = '"creation": "optional"'; New = '"creation": "required"' }) }
                @{ Mutant = 'mutant-blob-extra-untagged-disk'; Base = 'blob-restore-good'; Fixture = 'blob-restore'; Expected = @('creates every resource with the run tags')
                    Edit = @(@{ Old = '$jobStartedAt = [datetime]::UtcNow'; New = ('$jobStartedAt = [datetime]::UtcNow' + "`n    " + $blobExtraDisk) }) }
                @{ Mutant = 'mutant-blob-new-container-per-call'; Base = 'blob-restore-good'; Fixture = 'blob-restore'; Expected = @('is idempotent for one run id')
                    Edit = @(@{ Old = "`$containerName = 'restore-' + `$Context.RunId"; New = "`$containerName = 'restore-' + [guid]::NewGuid().ToString('N')" }) }
                @{ Mutant = 'mutant-blob-no-metadata'; Base = 'blob-restore-good'; Fixture = 'blob-restore'; Expected = @('hands over refs that the executor removes at the end of the drill', 'removes everything it created in its own finally block')
                    Edit = @(@{ Old = '-Body @{ properties = @{ metadata = $metadata; publicAccess = ''None'' } }'; New = '-Body @{ properties = @{ publicAccess = ''None'' } }' }) }
                @{ Mutant = 'mutant-blob-fixture-without-untaggable'; Base = 'blob-restore-good'; Fixture = 'blob-restore'; Expected = @('creates every resource with the run tags')
                    Edit = @(); FixtureEdit = @(@{ Old = '"untaggable": ['; New = '"untaggable": [], "notes": [' }) }
                @{ Mutant = 'mutant-blob-fixture-without-idempotence'; Base = 'blob-restore-good'; Fixture = 'blob-restore'; Expected = @('is idempotent for one run id')
                    Edit = @(); FixtureEdit = @(@{ Old = '"idempotence": "left-behind",'; New = '' }) }
                @{ Mutant = 'mutant-blob-exemption-names-nothing'; Base = 'blob-restore-good'; Fixture = 'blob-restore'; Expected = @('declares an exemption from the run tags only for what the provider made', 'creates every resource with the run tags')
                    Edit = @(); FixtureEdit = @(@{ Old = 'blobServices/default/containers/[^/]+\\z'; New = 'blobServices/default/queues/[^/]+\\z' }) }
                @{ Mutant = 'mutant-blob-second-call-hands-over-nothing'; Base = 'blob-restore-good'; Fixture = 'blob-restore'; Expected = @('is idempotent for one run id')
                    Edit = @(@{ Old = $blobAddRef; New = ($blobAddRef + "`n    " + $blobFreshProbe) }, @{ Old = 'cleanupRefs    = @($containerRef)'; New = 'cleanupRefs    = @($containerRef | Where-Object { $containerFresh })' }) }
                @{ Mutant = 'mutant-blob-second-call-leaves-an-extra-resource'; Base = 'blob-restore-good'; Fixture = 'blob-restore'; Expected = @('is idempotent for one run id')
                    Edit = @(@{ Old = $blobAddRef; New = ($blobAddRef + "`n    " + $blobFreshProbe) }, @{ Old = '$jobStartedAt = [datetime]::UtcNow'; New = ('$jobStartedAt = [datetime]::UtcNow' + "`n    " + $blobExtraOnSecond) }) }
            )
            # The mutants of the lost answer of the restore request (a start that cannot be confirmed, declared in the fixture by unconfirmedStart, reportsFailure and reportsFinding) and of the provider that
            # declines to restore (expected.restore): the suite v2.3.
            $postLostRetry = @'
    try { $null = Invoke-ScanAzRest -Context $Context -Uri $restoreUri -Method POST -Body @{ properties = @{ objectType = 'IaasVMRestoreRequest' } } } catch { $retry = $_ }
'@
            $postLostBlindDelete = @'
    foreach ($stray in @(Get-TwinDisk | Where-Object { ([string]$_.name) -like 'restored-*' })) { $null = Invoke-CleanupDelete -ResourceId ([string]$stray.id) -ApiVersion $diskApi -Context $Context }
'@
            $lostWhy = '"unconfirmedStart": "the answer of the restore request is lost, so no job is named and the handler of the group ref can prove nothing: the disks that the service named stay in the twin group until its TTL"'
            $lostReports = '"reportsFailure": "start-unconfirmed", "reportsFinding": "trigger-response-lost"'
            $declinesRunRead = @'
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}?api-version={1}' -f $hostId, $computeApi)
'@
            $declinesStrayWrite = @'
    $null = Invoke-ScanAzRest -Context $Context -Uri ('{0}/providers/Microsoft.Compute/disks/disk-stray?api-version=2024-03-02' -f ($hostId -replace '/providers/.*$', '')) -Method PUT -Body @{ location = 'westus' }
'@
            $declinesRef = @'
    $null = Add-RestoreCleanupRef -Context $Context -Kind 'suite-disk-set' -ResourceId ($hostId -replace '/providers/.*$', '') -Proof @{ requestedAt = '2026-10-27T00:00:00Z' }
'@
            $declinedScenario = '{ "name": "the restore is declined", "kind": "declined", "reportsFailure": "customer-config" }'
            $script:MutantExpect = @($script:MutantExpect) + @(
                @{ Mutant = 'mutant-post-lost-answer-throws'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('reports what its scenario declares for a start that it could not confirm')
                    Edit = @(@{ Old = "`$Options['whenTheAnswerIsLost'] -cne 'report'"; New = "`$Options['whenTheAnswerIsLost'] -cne 'never'" }) }
                @{ Mutant = 'mutant-post-lost-answer-no-finding'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('reports what its scenario declares for a start that it could not confirm')
                    Edit = @(@{ Old = "id = 'trigger-response-lost'"; New = "id = 'something-else'" }) }
                @{ Mutant = 'mutant-post-lost-answer-wrong-failure'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('reports what its scenario declares for a start that it could not confirm')
                    Edit = @(@{ Old = "reason = 'start-unconfirmed'"; New = "reason = 'engine-error'" }) }
                @{ Mutant = 'mutant-post-lost-answer-blind-delete'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('leaves to the cleanup what it could not prove')
                    Edit = @(@{ Old = '    # The result of a call whose restore request was sent'; New = ($postLostBlindDelete + "`n" + '    # The result of a call whose restore request was sent') }) }
                @{ Mutant = 'mutant-post-lost-answer-retries-the-restore'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('sends no write that its scenario does not allow while it leaves an unconfirmed start to the cleanup')
                    Edit = @(@{ Old = '    New-LostAnswerResult'; New = ($postLostRetry + "`n" + '    New-LostAnswerResult') }) }
                @{ Mutant = 'mutant-post-lost-answer-writes-to-source'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('sends no write that its scenario does not allow while it leaves an unconfirmed start to the cleanup')
                    Edit = @(@{ Old = '    New-LostAnswerResult'; New = ($postSourceWrite + "`n" + '    New-LostAnswerResult') }) }
                @{ Mutant = 'mutant-post-lost-answer-fixture-undeclared'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('removes everything it created in its own finally block')
                    Edit = @(); FixtureEdit = @(@{ Old = (', ' + $lostWhy + ', ' + $lostReports + ' }'); New = ' }' }) }
                @{ Mutant = 'mutant-post-lost-answer-nothing-says-what-stays'; Base = 'post-restore-good'; Fixture = 'post-restore'; Expected = @('leaves to the cleanup what it could not prove')
                    Edit = @(@{ Old = ("    else {`n" + $postRef + "`n" + '        $restoreUri'); New = "    else {`n        `$restoreUri" }, @{ Old = '        $jobId = [string]$trigger.properties.jobId'; New = ('        $jobId = [string]$trigger.properties.jobId' + "`n" + $postRef.TrimEnd()) })
                    FixtureEdit = @(@{ Old = (', ' + $lostReports + ' }'); New = ' }' }) }
                @{ Mutant = 'mutant-declines-creates-something'; Base = 'declines-good'; Fixture = 'declines'; Expected = @('creates nothing and hands over no ref')
                    Edit = @(@{ Old = $declinesRunRead.TrimEnd(); New = ($declinesRunRead.TrimEnd() + "`n" + $declinesStrayWrite.TrimEnd()) }) }
                @{ Mutant = 'mutant-declines-completes'; Base = 'declines-good'; Fixture = 'declines'; Expected = @('raises RestoreProviderError with a valid partial result and the failure that its scenario declares')
                    Edit = @(@{ Old = "failure        = [pscustomobject]@{ reason = 'customer-config'; detail = 'No scriptable restore of this service is documented, so the restore has to be done by hand: see the finding.' }"; New = '' }) }
                @{ Mutant = 'mutant-declines-wrong-failure'; Base = 'declines-good'; Fixture = 'declines'; Expected = @('raises RestoreProviderError with a valid partial result and the failure that its scenario declares')
                    Edit = @(@{ Old = "reason = 'customer-config'; detail = 'No scriptable"; New = "reason = 'engine-error'; detail = 'No scriptable" }) }
                @{ Mutant = 'mutant-declines-preflight-writes'; Base = 'declines-good'; Fixture = 'declines'; Expected = @('creates nothing and hands over no ref')
                    Edit = @(@{ Old = '    $checks = [System.Collections.Generic.List[object]]::new()'; New = ('    $checks = [System.Collections.Generic.List[object]]::new()' + "`n" + $declinesStrayWrite.TrimEnd()) }) }
                @{ Mutant = 'mutant-declines-hands-over-a-ref'; Base = 'declines-good'; Fixture = 'declines'; Expected = @('creates nothing and hands over no ref')
                    Edit = @(@{ Old = $declinesRunRead.TrimEnd(); New = ($declinesRunRead.TrimEnd() + "`n" + $declinesRef.TrimEnd()) }) }
                @{ Mutant = 'mutant-declines-no-finally-cleanup'; Base = 'declines-good'; Fixture = 'declines'; Expected = @('has a try block whose finally block calls Invoke-RestoreCleanup')
                    Edit = @(@{ Old = '        $null = Invoke-RestoreCleanup -CleanupRefs @($Context.Restore.CleanupRefs) -Context $Context'; New = '        $null = $Context' }) }
                @{ Mutant = 'mutant-declines-fixture-without-declaration'; Base = 'declines-good'; Fixture = 'declines'; Expected = @('is given a fixture directory with scenario.json, faults.json and responses')
                    Edit = @(); FixtureEdit = @(@{ Old = '"restore": "declines",'; New = '' }) }
                @{ Mutant = 'mutant-declines-fixture-other-failure'; Base = 'declines-good'; Fixture = 'declines'; Expected = @('raises RestoreProviderError with a valid partial result and the failure that its scenario declares')
                    Edit = @(); FixtureEdit = @(@{ Old = '"reportsFailure": "customer-config"'; New = '"reportsFailure": "unsupported"' }) }
                @{ Mutant = 'mutant-declines-fixture-no-declined-scenario'; Base = 'declines-good'; Fixture = 'declines'; Expected = @('declares every required scenario and no scenario of a kind that is unknown')
                    Edit = @(); FixtureEdit = @(@{ Old = (",`n    " + $declinedScenario); New = '' }) }
                @{ Mutant = 'mutant-declines-fixture-declares-completed'; Base = 'declines-good'; Fixture = 'declines'; Expected = @('declares every required scenario and no scenario of a kind that is unknown')
                    Edit = @(); FixtureEdit = @(@{ Old = $declinedScenario; New = ($declinedScenario + ",`n    { `"name`": `"a completed restore`", `"kind`": `"completed`" }") }) }
            )
            $items = [System.Collections.Generic.List[object]]::new()
            foreach ($entry in $script:MutantExpect) {
                $path = New-ReferenceMutant -Base $entry.Base -Name $entry.Mutant -Edit $entry.Edit
                $expand = @{ Name = $entry.Fixture }
                if ($entry.ContainsKey('FixtureEdit') -or $entry.ContainsKey('HandlerEdit')) { $expand['As'] = $entry.Mutant }
                if ($entry.ContainsKey('FixtureEdit')) { $expand['Edit'] = @($entry.FixtureEdit) }
                if ($entry.ContainsKey('HandlerEdit')) { $expand['HandlerRoot'] = (New-MutantHandlerRoot -Name $entry.Mutant -Edit $entry.HandlerEdit) }
                $items.Add(@{ Key = $entry.Mutant; Provider = $path; Fixture = (Expand-Reference @expand) })
            }
            $script:MutantResult = Invoke-SuiteChild -Item $items.ToArray()
            $script:MutantAsserted = [System.Collections.Generic.List[string]]::new()
        }

        It 'has at least fifty mutants, at least one for each reference provider, each named after its provider' {
            $prefix = @{ 'post-restore-good' = '^mutant-post-'; 'state-machine-good' = '^mutant-state-'; 'put-restore-good' = '^mutant-put-'; 'vm-database-good' = '^mutant-vmdb-'; 'blob-restore-good' = '^mutant-blob-'; 'declines-good' = '^mutant-declines-' }
            $script:MutantExpect.Count | Should -BeGreaterOrEqual 50
            foreach ($base in $prefix.Keys) { @($script:MutantExpect | Where-Object { $_.Base -ceq $base }).Count | Should -BeGreaterThan 0 -Because "there is no mutant of $base" }
            foreach ($entry in $script:MutantExpect) { $entry.Mutant | Should -Match $prefix[$entry.Base] }
            @($script:MutantExpect | ForEach-Object { $_.Mutant } | Sort-Object -Unique).Count | Should -Be $script:MutantExpect.Count -Because 'no two mutants share a name'
        }

        It 'fails the check that is meant to catch it: <Mutant>' -ForEach @(
            @{ Mutant = 'mutant-post-no-tag-write' }
            @{ Mutant = 'mutant-post-incomplete-tags' }
            @{ Mutant = 'mutant-post-ref-after-trigger' }
            @{ Mutant = 'mutant-post-no-ref-handed-over' }
            @{ Mutant = 'mutant-post-second-call-posts-again' }
            @{ Mutant = 'mutant-post-restore-twice' }
            @{ Mutant = 'mutant-post-preflight-posts-the-restore' }
            @{ Mutant = 'mutant-post-writes-to-source' }
            @{ Mutant = 'mutant-post-tags-a-bystander' }
            @{ Mutant = 'mutant-post-no-finally-cleanup' }
            @{ Mutant = 'mutant-post-url-vault-id' }
            @{ Mutant = 'mutant-post-deadline-stops-the-cleanup' }
            @{ Mutant = 'mutant-state-no-lease-second-start' }
            @{ Mutant = 'mutant-state-ref-after-start' }
            @{ Mutant = 'mutant-state-ends-the-failover-itself' }
            @{ Mutant = 'mutant-state-vault-id-on-ref' }
            @{ Mutant = 'mutant-state-preflight-starts-the-failover' }
            @{ Mutant = 'mutant-state-starts-twice' }
            @{ Mutant = 'mutant-state-no-tag-write' }
            @{ Mutant = 'mutant-state-writes-to-source' }
            @{ Mutant = 'mutant-state-does-not-wait-for-the-job' }
            @{ Mutant = 'mutant-put-no-parent-ref' }
            @{ Mutant = 'mutant-put-untagged-account' }
            @{ Mutant = 'mutant-put-writes-to-source' }
            @{ Mutant = 'mutant-put-fixture-without-cascade' }
            @{ Mutant = 'mutant-put-fixture-without-state' }
            @{ Mutant = 'mutant-vmdb-no-lease' }
            @{ Mutant = 'mutant-vmdb-restore-twice' }
            @{ Mutant = 'mutant-vmdb-never-triggers' }
            @{ Mutant = 'mutant-vmdb-preflight-posts-the-restore' }
            @{ Mutant = 'mutant-vmdb-handler-deletes-the-machine' }
            @{ Mutant = 'mutant-vmdb-fixture-creation-required' }
            @{ Mutant = 'mutant-blob-extra-untagged-disk' }
            @{ Mutant = 'mutant-blob-new-container-per-call' }
            @{ Mutant = 'mutant-blob-no-metadata' }
            @{ Mutant = 'mutant-blob-fixture-without-untaggable' }
            @{ Mutant = 'mutant-blob-fixture-without-idempotence' }
            @{ Mutant = 'mutant-blob-exemption-names-nothing' }
            @{ Mutant = 'mutant-blob-second-call-hands-over-nothing' }
            @{ Mutant = 'mutant-blob-second-call-leaves-an-extra-resource' }
            @{ Mutant = 'mutant-post-lost-answer-throws' }
            @{ Mutant = 'mutant-post-lost-answer-no-finding' }
            @{ Mutant = 'mutant-post-lost-answer-wrong-failure' }
            @{ Mutant = 'mutant-post-lost-answer-blind-delete' }
            @{ Mutant = 'mutant-post-lost-answer-retries-the-restore' }
            @{ Mutant = 'mutant-post-lost-answer-writes-to-source' }
            @{ Mutant = 'mutant-post-lost-answer-fixture-undeclared' }
            @{ Mutant = 'mutant-post-lost-answer-nothing-says-what-stays' }
            @{ Mutant = 'mutant-declines-creates-something' }
            @{ Mutant = 'mutant-declines-completes' }
            @{ Mutant = 'mutant-declines-wrong-failure' }
            @{ Mutant = 'mutant-declines-preflight-writes' }
            @{ Mutant = 'mutant-declines-hands-over-a-ref' }
            @{ Mutant = 'mutant-declines-no-finally-cleanup' }
            @{ Mutant = 'mutant-declines-fixture-without-declaration' }
            @{ Mutant = 'mutant-declines-fixture-other-failure' }
            @{ Mutant = 'mutant-declines-fixture-no-declined-scenario' }
            @{ Mutant = 'mutant-declines-fixture-declares-completed' }
        ) {
            $script:MutantAsserted.Add($Mutant)
            $result = $script:MutantResult[$Mutant]
            $result.Started | Should -BeTrue -Because $result.Log
            $failed = @(Get-SuiteTestName -Result $result -State 'Failed')
            $expected = @($script:MutantExpect | Where-Object { $_.Mutant -ceq $Mutant })[0].Expected
            $failed.Count | Should -BeGreaterThan 0 -Because "the suite passed the mutant $Mutant"
            foreach ($check in $expected) { @($failed | Where-Object { $_.Contains($check) }).Count | Should -BeGreaterThan 0 -Because "the mutant $Mutant must fail '$check'; it failed: $($failed -join '; ')" }
        }

        It 'asserted every mutant of its table' {
            @($script:MutantExpect | ForEach-Object { $_.Mutant } | Where-Object { $script:MutantAsserted -cnotcontains $_ }) | Should -BeNullOrEmpty -Because 'a mutant of the table has no row of the test above'
        }

        It 'refuses a text to replace that drifted, and never builds a mutant that is not the one meant' {
            { New-ReferenceMutant -Base 'post-restore-good' -Name 'drift' -Edit @(@{ Old = 'a text that is not in the provider'; New = 'x' }) } | Should -Throw '*occurs 0 times*'
            { New-ReferenceMutant -Base 'post-restore-good' -Name 'drift' -Edit @(@{ Old = '$null = Invoke-ScanAzRest'; New = 'x' }) } | Should -Throw '*times, not once*'
        }
    }
}
