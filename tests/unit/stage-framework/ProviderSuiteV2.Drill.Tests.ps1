#Requires -Version 7.4
#Requires -Modules Pester

# The generic restore-provider suite v2.4, part 4: the end of the drill. What it guards: Invoke-SuiteEndOfDrill, the helper that does what the driver does when a drill ends (the real
# executor over the cleanup refs that the provider handed over), passes -Confirm:$false to Invoke-RestoreCleanup, as the real driver does (RestoreProvider.psm1 and the drill driver). The handlers
# of the data-service-restore group go through Invoke-DataRestoreArmDelete, which is of impact High and reads the preference of its caller, so without the switch a handler of that kind PROMPTS and reads standard input: in a process
# that nobody can answer the question (a child of a harness, CI) it fails inside ShouldProcess and the executor reports handler-error, so the check "hands over refs that the executor removes at the end of the
# drill" is red for a provider that is green. The proof here uses no provider of the data-service-restore group: a throwaway handler of impact High, in its own module as the real one is, and an empty standard input in a child process.
# Nothing is written outside $TestDrive and az is never reached (the handler calls nothing).

Describe 'the end of the drill of the suite' {

    BeforeAll {
        $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
        $script:SuiteDir = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'provider-suite'
        $script:LibDir = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
        $script:Pwsh = (Get-Process -Id $PID).Path
        . (Join-Path $script:SuiteDir 'FakeArm.ps1')
        . (Join-Path $script:SuiteDir 'SuiteSupport.ps1')
        # CI runs every file of tests/unit in one Pester process: what this file loads is given back in AfterAll (the lib modules that other files loaded stay).
        $script:LibStateBefore = Get-FakeArmLibState
        Import-Module (Join-Path $script:LibDir 'ForgeRunTag.psm1') -Force -ErrorAction Stop
        Import-Module (Join-Path $script:LibDir 'RestoreProvider.psm1') -Force -ErrorAction Stop
        Import-Module (Join-Path $script:LibDir 'ScanEngine.Common.psm1') -ErrorAction Stop

        $script:RunId = 'dr-20261116-0a1b2c3d'
        $script:Subscription = '00000000-0000-0000-0000-000000000003'
        $script:RefId = "/subscriptions/$script:Subscription/resourceGroups/rg-twin/providers/Microsoft.Foo/things/t1"

        # The throwaway handler of impact High: the module holds the function of impact High that reads the preference of its caller, as Invoke-DataRestoreArmDelete does, and the handler file
        # (the shape of the handler of a data service of the data-service-restore group) imports it in its own body and calls it.
        $script:DrillDir = Join-Path $TestDrive 'drill'
        $script:HandlerDir = Join-Path $script:DrillDir 'handlers'
        $null = New-Item -ItemType Directory -Path $script:HandlerDir -Force
        $moduleLines = @(
            'function Invoke-DrillHighRemove {'
            '    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = ''High'')]'
            '    param([Parameter(Mandatory)][string]$ResourceId)'
            '    if (-not $PSBoundParameters.ContainsKey(''Confirm'')) { $ConfirmPreference = $PSCmdlet.SessionState.PSVariable.GetValue(''ConfirmPreference'') }'
            '    if (-not $PSCmdlet.ShouldProcess($ResourceId, ''Remove the thing that this run created'')) { return }'
            '    [pscustomobject]@{ state = ''removed''; reason = ''removed'' }'
            '}'
            'Export-ModuleMember -Function Invoke-DrillHighRemove'
        )
        [System.IO.File]::WriteAllLines((Join-Path $script:HandlerDir 'DrillHigh.psm1'), $moduleLines)
        $handlerLines = @(
            'function Test-DrillHighProvenance {'
            '    [CmdletBinding()]'
            '    param([Parameter(Mandatory)][pscustomobject]$Ref, [Parameter(Mandatory)][pscustomobject]$Context)'
            '    [pscustomobject]@{ exists = $true; proven = $true; reason = $null }'
            '}'
            'function Remove-DrillHighResource {'
            '    [CmdletBinding(SupportsShouldProcess)]'
            '    param([Parameter(Mandatory)][pscustomobject]$Ref, [Parameter(Mandatory)][pscustomobject]$Context)'
            '    Import-Module -Name (Join-Path $PSScriptRoot ''DrillHigh.psm1'') -Force -ErrorAction Stop'
            '    Invoke-DrillHighRemove -ResourceId ([string]$Ref.resourceId) -WhatIf:$WhatIfPreference'
            '}'
        )
        [System.IO.File]::WriteAllLines((Join-Path $script:HandlerDir 'drill-high.ps1'), $handlerLines)

        # What a fixture of the suite holds for the end of the drill: the context of the run and, optionally, the folder of its handlers (relative to the folder of the fixture).
        function New-DrillFixture {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([switch]$WithHandlerRoot)
            $cleanup = $(if ($WithHandlerRoot) { ', "cleanup": { "handlerRoot": "handlers" }' } else { '' })
            $text = '{ "context": { "runId": "' + $script:RunId + '", "subscriptionId": "' + $script:Subscription + '", "region": "westus", "sourceCellRg": "rg-source", "twinRg": "rg-twin" }' + $cleanup + ' }'
            [pscustomobject]@{ Dir = $script:DrillDir; Scenario = (ConvertFrom-Json -InputObject $text); Faults = @{}; Responses = @(); Problems = @() }
        }
        function New-DrillRun {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([Parameter(Mandatory)][pscustomobject]$Fixture, [object[]]$CleanupRef = @(), [object[]]$RestoredRef = @())
            [pscustomobject]@{ Context = (New-SuiteContext -Fixture $Fixture); Result = [pscustomobject]@{ restoredRefs = @($RestoredRef); cleanupRefs = @($CleanupRef) } }
        }

        # The child: it builds the same fixture and run and ends the drill in the way that the mode says, with a standard input that is closed at once (an empty file), and writes what the executor answered.
        $script:Child = Join-Path $script:DrillDir 'end-of-drill.ps1'
        $childLines = @(
            'param([string]$RepoRoot, [string]$DrillDir, [string]$Mode, [string]$Out)'
            '$ErrorActionPreference = ''Stop'''
            '$suiteDir = Join-Path $RepoRoot ''tests/stage-framework/provider-suite'''
            '$libDir = Join-Path $RepoRoot ''src/scripts/dr-pipeline/lib'''
            '. (Join-Path $suiteDir ''FakeArm.ps1'')'
            '. (Join-Path $suiteDir ''SuiteSupport.ps1'')'
            'Import-Module (Join-Path $libDir ''ForgeRunTag.psm1'') -Force'
            'Import-Module (Join-Path $libDir ''RestoreProvider.psm1'') -Force'
            'Import-Module (Join-Path $libDir ''ScanEngine.Common.psm1'')'
            '$text = ''{ "context": { "runId": "dr-20261116-0a1b2c3d", "subscriptionId": "00000000-0000-0000-0000-000000000003", "region": "westus", "sourceCellRg": "rg-source", "twinRg": "rg-twin" }, "cleanup": { "handlerRoot": "handlers" } }'''
            '$fixture = [pscustomobject]@{ Dir = $DrillDir; Scenario = (ConvertFrom-Json -InputObject $text); Faults = @{}; Responses = @(); Problems = @() }'
            '$ref = [pscustomobject]@{ kind = ''drill-high''; resourceId = ''/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Foo/things/t1''; createdByRunId = ''dr-20261116-0a1b2c3d'' }'
            '$run = [pscustomobject]@{ Context = (New-SuiteContext -Fixture $fixture); Result = [pscustomobject]@{ restoredRefs = @(); cleanupRefs = @($ref) } }'
            '$answer = $null'
            '$problem = '''''
            'try {'
            '    if ($Mode -ceq ''helper'') { $answer = Invoke-SuiteEndOfDrill -Fixture $fixture -Run $run }'
            '    elseif ($Mode -ceq ''direct'') { $answer = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $run.Context -HandlerRoot (Join-Path $DrillDir ''handlers'') }'
            '    elseif ($Mode -ceq ''direct-none'') { $ConfirmPreference = ''None''; $answer = Invoke-RestoreCleanup -CleanupRefs @($ref) -Context $run.Context -HandlerRoot (Join-Path $DrillDir ''handlers'') }'
            '}'
            'catch { $problem = [string]$_.Exception.Message }'
            '$summary = [pscustomobject]@{ removed = @($answer.removed | ForEach-Object { [string]$_.reason }); failed = @($answer.failed | ForEach-Object { [string]$_.reason }); skipped = @($answer.skipped | ForEach-Object { [string]$_.reason }); problem = $problem }'
            '[System.IO.File]::WriteAllText($Out, (ConvertTo-Json -InputObject $summary -Depth 4), [System.Text.UTF8Encoding]::new($false))'
        )
        [System.IO.File]::WriteAllLines($script:Child, $childLines)

        # Runs the child in its own pwsh with an empty standard input (closed at once) and returns what it wrote. A child that does not end in 180 seconds is killed and is an error.
        function Invoke-DrillChild {
            param([Parameter(Mandatory)][ValidateSet('helper', 'direct', 'direct-none')][string]$Mode)
            $out = Join-Path $script:DrillDir ('out-{0}.json' -f [guid]::NewGuid().ToString('N'))
            $info = [System.Diagnostics.ProcessStartInfo]::new($script:Pwsh)
            foreach ($argument in @('-NoProfile', '-File', $script:Child, '-RepoRoot', $script:RepoRoot, '-DrillDir', $script:DrillDir, '-Mode', $Mode, '-Out', $out)) { $info.ArgumentList.Add($argument) }
            $info.RedirectStandardInput = $true
            $info.RedirectStandardOutput = $true
            $info.RedirectStandardError = $true
            $info.UseShellExecute = $false
            $info.CreateNoWindow = $true
            $process = [System.Diagnostics.Process]::Start($info)
            $stdout = $process.StandardOutput.ReadToEndAsync()
            $stderr = $process.StandardError.ReadToEndAsync()
            $process.StandardInput.Close()
            if (-not $process.WaitForExit(180000)) { Stop-Process -Id $process.Id -Force; throw 'the child of the end of the drill did not end in 180 seconds' }
            $process.WaitForExit()
            if (-not [System.IO.File]::Exists($out)) { throw ('the child wrote no result (exit code {0}): {1}' -f $process.ExitCode, (($stdout.Result + ' ' + $stderr.Result).Trim())) }
            ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($out))
        }
    }

    AfterAll {
        Remove-FakeArmOwnModule -State $script:LibStateBefore
    }

    Context 'in a process that nobody can answer: a handler of impact High and an empty standard input' {

        It 'removes the ref that the throwaway handler proves, through the helper of the suite, and nothing fails' {
            $answer = Invoke-DrillChild -Mode 'helper'
            $answer.problem | Should -BeNullOrEmpty
            @($answer.failed) | Should -BeNullOrEmpty -Because ('the executor failed the ref with: ' + (@($answer.failed) -join ', ') + ' (without -Confirm:$false the handler prompts and reads standard input)')
            @($answer.removed) | Should -Be @('removed')
            @($answer.skipped) | Should -BeNullOrEmpty
        }

        It 'control: the executor called with no switch fails the same handler in the same process with handler-error, which is the failure that the helper of the suite had for the handlers of the data-service-restore group' {
            $answer = Invoke-DrillChild -Mode 'direct'
            $answer.problem | Should -BeNullOrEmpty
            @($answer.failed) | Should -Be @('handler-error') -Because 'a handler of impact High prompts below the default preference and the prompt cannot be answered'
            @($answer.removed) | Should -BeNullOrEmpty
        }

        It 'control: the same handler removes the ref when nothing prompts, so the failure above is the prompt and nothing of the handler' {
            $answer = Invoke-DrillChild -Mode 'direct-none'
            $answer.problem | Should -BeNullOrEmpty
            @($answer.failed) | Should -BeNullOrEmpty
            @($answer.removed) | Should -Be @('removed')
        }
    }

    Context 'what the helper hands to the executor' {

        BeforeEach {
            $script:Seen = $null
            Mock Invoke-RestoreCleanup {
                # The body of a mock sees the parameters of the call in $PesterBoundParameters (a $PSBoundParameters there is empty).
                $script:Seen = [pscustomobject]@{
                    Bound        = [string[]]@($PesterBoundParameters.Keys)
                    ConfirmBound = $PesterBoundParameters.ContainsKey('Confirm')
                    Confirm      = $(if ($PesterBoundParameters.ContainsKey('Confirm')) { $PesterBoundParameters['Confirm'].IsPresent } else { $null })
                    WhatIfBound  = $PesterBoundParameters.ContainsKey('WhatIf')
                    Refs         = @($CleanupRefs)
                    Context      = $Context
                    HandlerRoot  = $HandlerRoot
                }
                [pscustomobject]@{ removed = @(); failed = @(); skipped = @(); wouldRemove = @() }
            }
        }

        It 'passes -Confirm:$false, with a handler root of the fixture and without one' {
            foreach ($withRoot in @($true, $false)) {
                $script:Seen = $null
                $fixture = $(if ($withRoot) { New-DrillFixture -WithHandlerRoot } else { New-DrillFixture })
                $null = Invoke-SuiteEndOfDrill -Fixture $fixture -Run (New-DrillRun -Fixture $fixture)
                $script:Seen | Should -Not -BeNullOrEmpty -Because 'the helper calls the executor'
                $script:Seen.ConfirmBound | Should -BeTrue -Because "the real driver says -Confirm:`$false (withRoot $withRoot)"
                $script:Seen.Confirm | Should -BeFalse -Because "the switch is -Confirm:`$false and not -Confirm (withRoot $withRoot)"
            }
        }

        It 'does not pass -WhatIf: the end of the drill removes' {
            $fixture = New-DrillFixture -WithHandlerRoot
            $null = Invoke-SuiteEndOfDrill -Fixture $fixture -Run (New-DrillRun -Fixture $fixture)
            $script:Seen.WhatIfBound | Should -BeFalse
        }

        It 'passes the refs that the result handed over, the context of the run with the restored refs in it, and the folder of the handlers of the fixture, as before' {
            $cleanup = [pscustomobject]@{ kind = 'drill-high'; resourceId = $script:RefId; createdByRunId = $script:RunId }
            $restored = [pscustomobject]@{ kind = 'vm'; resourceId = "$script:RefId-r"; createdByRunId = $script:RunId }
            $fixture = New-DrillFixture -WithHandlerRoot
            $run = New-DrillRun -Fixture $fixture -CleanupRef @($cleanup) -RestoredRef @($restored)
            $null = Invoke-SuiteEndOfDrill -Fixture $fixture -Run $run
            @($script:Seen.Refs).Count | Should -Be 1
            $script:Seen.Refs[0].resourceId | Should -BeExactly $script:RefId
            [object]::ReferenceEquals($script:Seen.Context, $run.Context) | Should -BeTrue
            @($script:Seen.Context.Restore.RestoredRefs).Count | Should -Be 1
            $script:Seen.Context.Restore.RestoredRefs[0].resourceId | Should -BeExactly "$script:RefId-r"
            $script:Seen.HandlerRoot | Should -BeExactly (Join-Path $script:DrillDir 'handlers')
        }

        It 'names no handler root when the fixture names none, so that the executor reads the core handlers' {
            $fixture = New-DrillFixture
            $null = Invoke-SuiteEndOfDrill -Fixture $fixture -Run (New-DrillRun -Fixture $fixture)
            $script:Seen.Bound | Should -Not -Contain 'HandlerRoot'
            $script:Seen.Bound | Should -Contain 'CleanupRefs'
            $script:Seen.Bound | Should -Contain 'Context'
        }

        It 'hands the result of the executor back unchanged' {
            $fixture = New-DrillFixture
            $answer = Invoke-SuiteEndOfDrill -Fixture $fixture -Run (New-DrillRun -Fixture $fixture)
            @($answer.PSObject.Properties.Name | Sort-Object) | Should -Be @('failed', 'removed', 'skipped', 'wouldRemove')
        }
    }
}
