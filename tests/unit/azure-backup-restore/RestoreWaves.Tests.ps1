#Requires -Version 7.4
#Requires -Modules Pester

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'The blocks that the tests hand to Invoke-RestoreWaves take the two arguments that it passes, and most of them need one of them or none.')]
param()

# src/scripts/dr-pipeline/lib/RestoreWaves.psm1, bulk restore in waves with back-off.
# What it guards: Invoke-RestoreWaves runs the items in waves of -WaveSize in the order given, a few at a
# time, with Forge's own defaults (5, 5, 5 attempts, a back-off of 30, 60, 120, 240 and 480 seconds); an error whose FullyQualifiedErrorId is exactly
# AzureBackupThrottled waits and tries again within the bounds, every wait is recorded {itemId, attempt, reason, waitSeconds}, and no other error is retried;
# a failing item does not fail the others and the batch is partial; T0 is the start of the batch for every item; an item that has not been started at the
# deadline is unavailable(timeout) and nothing is cancelled; a door's refusal is never swallowed; the batch names are unique; and the report
# restore-waves.json goes to ArtifactsDir, bounded and without a body, url, token, message or result. The clock and the sleep are injected, so no test waits
# (except the few of the Threads scheduler, which prove real overlap with a barrier). Every test writes only under $TestDrive and never reaches az.

BeforeDiscovery {
    $fixturePath = Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' 'fixtures' 'waves' 'scenarios.json'
    $script:ScenarioCase = @((Get-Content -Raw -LiteralPath $fixturePath | ConvertFrom-Json).scenarios | ForEach-Object { @{ Title = $_.name; Scenario = $_ } })
    $script:RefusalIdCase = @(@{ ErrorId = 'AzureBackupWriteRefused' }, @{ ErrorId = 'TwinWriteRefused' })
    # The error ids that are not the one id that the typed error names: a different letter case, an invisible character, a suffix, a prefix, a plain throw.
    $script:NotThrottleCase = @(
        @{ Name = 'the id in lower case'; ErrorId = 'azurebackupthrottled' }
        @{ Name = 'the id in capitals'; ErrorId = 'AZUREBACKUPTHROTTLED' }
        @{ Name = 'the id with a zero-width space in it'; ErrorId = ('AzureBackup' + [char]0x200B + 'Throttled') }
        @{ Name = 'the id with a soft hyphen in it'; ErrorId = ('Azure' + [char]0x00AD + 'BackupThrottled') }
        @{ Name = 'the id with a suffix'; ErrorId = 'AzureBackupThrottled2' }
        @{ Name = 'the id with a prefix'; ErrorId = 'XAzureBackupThrottled' }
        @{ Name = 'another id that says throttled in its words'; ErrorId = 'RequestThrottled' }
    )
    $script:BadWaveSizeCase = @(@{ Value = 0 }, @{ Value = -1 }, @{ Value = 101 })
    $script:GoodWaveSizeCase = @(@{ Value = 1 }, @{ Value = 100 })
    $script:BadMaxParallelCase = @(@{ Value = 0 }, @{ Value = -1 }, @{ Value = 51 })
    $script:GoodMaxParallelCase = @(@{ Value = 1 }, @{ Value = 50 })
    $script:BadMaxAttemptsCase = @(@{ Value = 0 }, @{ Value = -1 }, @{ Value = 21 })
    $script:GoodMaxAttemptsCase = @(@{ Value = 1 }, @{ Value = 20 })
    $script:BadBackoffCase = @(
        @{ Name = 'an empty schedule'; Value = [double[]]@() }
        @{ Name = 'a zero'; Value = [double[]]@(30, 0) }
        @{ Name = 'a negative number'; Value = [double[]]@(-1) }
        @{ Name = 'not a number'; Value = [double[]]@([double]::NaN) }
        @{ Name = 'infinity'; Value = [double[]]@([double]::PositiveInfinity) }
        @{ Name = 'more than 3600 seconds'; Value = [double[]]@(3600.5) }
        @{ Name = 'fifty-one values'; Value = [double[]](1..51 | ForEach-Object { [double]$_ }) }
    )
    $script:GoodBackoffCase = @(
        @{ Name = 'a fraction of a second'; Value = [double[]]@(0.001) }
        @{ Name = '3600 seconds'; Value = [double[]]@(3600) }
        @{ Name = 'fifty values'; Value = [double[]](1..50 | ForEach-Object { [double]$_ }) }
    )
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'azure-backup-restore' '_common.ps1')
    $script:RepoRoot = Get-RestoreTestRepoRoot
    $script:ModulesBefore = @(Get-Module -All | ForEach-Object { $_.Name })
    $script:ExitCodeBefore = Get-TestExitCodeState
    $lib = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib'
    $script:ModulePath = Join-Path $lib 'RestoreWaves.psm1'
    Import-Module (Join-Path $lib 'ScanEngine.Common.psm1') -ErrorAction Stop
    Import-Module (Join-Path $lib 'AzureBackupRest.psm1') -ErrorAction Stop
    Import-Module $script:ModulePath -ErrorAction Stop

    $script:ClockStart = [datetime]::new(2026, 11, 10, 20, 0, 0, [System.DateTimeKind]::Utc)
    $script:Clock = $null
    $script:Behavior = @{}
    $script:Work = @{}
    $script:Calls = [System.Collections.Generic.List[string]]::new()
    $script:Infos = [System.Collections.Generic.List[object]]::new()
    $script:Refusal = $null

    # The injected clock counts its reads and throws past a bound, so that a loop that does not end fails in milliseconds and names the clock.
    $script:NowBlock = {
        $script:Clock.Reads = $script:Clock.Reads + 1
        if ($script:Clock.Reads -gt 20000) { throw 'The injected clock was read more than 20000 times: the batch does not end.' }
        $script:Clock.Now
    }
    $script:SleepBlock = {
        param([double]$Seconds)
        $script:Clock.Sleeps.Add($Seconds)
        $script:Clock.Now = $script:Clock.Now.AddSeconds($Seconds)
    }

    function Reset-WaveTest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param()
        $script:Clock = [pscustomobject]@{ Now = $script:ClockStart; Sleeps = [System.Collections.Generic.List[double]]::new(); Reads = 0 }
        $script:Behavior = @{}
        $script:Work = @{}
        $script:Calls = [System.Collections.Generic.List[string]]::new()
        $script:Infos = [System.Collections.Generic.List[object]]::new()
        $script:Refusal = $null
    }

    function New-WaveTestRecord {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
        param([Parameter(Mandatory)][string]$Id, [string]$Reason = '', [switch]$NoReason)
        $exception = $(if ($NoReason) { [System.InvalidOperationException]::new('the service throttled the request') } else { [AzureBackupThrottled]::new($Reason, 429, $null, 'The service throttled the request; try again later.') })
        [System.Management.Automation.ErrorRecord]::new($exception, $Id, [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null)
    }

    # What an item does on each of its attempts: the token of its script, and the last one repeats.
    $script:ScriptedBlock = {
        param($Item, $Info)
        $id = $Info.ItemId
        $script:Calls.Add("$id#$($Info.Attempt)")
        $script:Infos.Add($Info)
        if ($script:Work.ContainsKey($id) -and $script:Work[$id] -gt 0) { $script:Clock.Now = $script:Clock.Now.AddSeconds([double]$script:Work[$id]) }
        $tokens = @($script:Behavior[$id])
        $token = $tokens[[Math]::Min($Info.Attempt - 1, $tokens.Count - 1)]
        switch -CaseSensitive ($token) {
            'ok' { return "result:$id" }
            'throttled' { throw (New-WaveTestRecord -Id 'AzureBackupThrottled' -Reason 'throttled') }
            'in-progress' { throw (New-WaveTestRecord -Id 'AzureBackupThrottled' -Reason 'operation-in-progress') }
            'throttled-no-reason' { throw (New-WaveTestRecord -Id 'AzureBackupThrottled' -NoReason) }
            'error' { throw (New-WaveTestRecord -Id 'RestoreItemFailed' -NoReason) }
            default { throw "the test names no behaviour '$token'" }
        }
    }

    function New-WaveTestContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'It builds an object in memory.')]
        param()
        New-RestoreTestContext -ArtifactsDir (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))
    }

    function Set-WaveBehavior {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'A helper of a test.')]
        param([Parameter(Mandatory)][object[]]$Entry)
        foreach ($one in $Entry) {
            $script:Behavior[$one.id] = @($one.script)
            if ($one.PSObject.Properties['workSeconds']) { $script:Work[$one.id] = [double]$one.workSeconds }
        }
    }

    # Runs a batch on the scripted items with the injected clock and sleep; -Parameter carries the other parameters of Invoke-RestoreWaves.
    function Invoke-WaveTestBatch {
        param([Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Item, [hashtable]$Parameter = @{}, [object]$Context = $null, [scriptblock]$Block = $null)
        if ($null -eq $Context) { $Context = New-WaveTestContext }
        if ($null -eq $Block) { $Block = $script:ScriptedBlock }
        Invoke-RestoreWaves -Context $Context -Items $Item -InvokeItem $Block -NowScript $script:NowBlock -SleepScript $script:SleepBlock @Parameter
    }

    function Get-WaveTestError {
        param([Parameter(Mandatory)][scriptblock]$Script)
        try { & $Script }
        catch { return $_ }
        $null
    }

    function Get-WaveTestReport {
        param([Parameter(Mandatory)][pscustomobject]$Result)
        Get-Content -Raw -LiteralPath $Result.ReportPath | ConvertFrom-Json
    }

    function Get-WaveFunctionDefault {
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        $function = $tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -ceq 'Invoke-RestoreWaves' }, $true) | Select-Object -First 1
        $default = @{}
        foreach ($parameter in $function.Body.ParamBlock.Parameters) {
            if ($null -ne $parameter.DefaultValue) { $default[$parameter.Name.VariablePath.UserPath] = $parameter.DefaultValue.Extent.Text }
        }
        $default
    }
}

AfterAll {
    Remove-TestModuleSince -Before $script:ModulesBefore -RepoRoot $script:RepoRoot
    Restore-TestExitCodeState -State $script:ExitCodeBefore
}

Describe 'Invoke-RestoreWaves, scripted batches.' {
    BeforeEach { Reset-WaveTest }

    Context 'the scenario <Title>' -ForEach $script:ScenarioCase {
        BeforeEach {
            Set-WaveBehavior -Entry $Scenario.items
            $script:Result = Invoke-WaveTestBatch -Item @($Scenario.items | ForEach-Object { $_.id }) -Parameter @{ WaveSize = [int]$Scenario.waveSize; MaxParallel = [int]$Scenario.maxParallel }
        }

        It 'ends in the state of the batch' {
            $script:Result.State | Should -BeExactly $Scenario.expect.state
        }

        It 'calls the items in the order of the waves and the rounds' {
            ($script:Calls.ToArray() -join ',') | Should -BeExactly (@($Scenario.expect.order) -join ',')
        }

        It 'sleeps the back-off of each round once' {
            (@($script:Clock.Sleeps | ForEach-Object { $_.ToString([cultureinfo]::InvariantCulture) }) -join ',') | Should -BeExactly (@($Scenario.expect.sleeps | ForEach-Object { ([double]$_).ToString([cultureinfo]::InvariantCulture) }) -join ',')
        }

        It 'records every wait as itemId, attempt, reason and waitSeconds' {
            $wait = @($script:Result.Waits)
            $wait.Count | Should -Be @($Scenario.expect.waits).Count
            for ($at = 0; $at -lt $wait.Count; $at++) {
                $expected = @($Scenario.expect.waits)[$at]
                $wait[$at].itemId | Should -BeExactly $expected.itemId
                $wait[$at].attempt | Should -Be $expected.attempt
                $wait[$at].reason | Should -BeExactly $expected.reason
                $wait[$at].waitSeconds | Should -Be $expected.waitSeconds
            }
        }

        It 'ends each item in its state with its reason, attempts and wave' {
            $row = @($script:Result.Items)
            $row.Count | Should -Be @($Scenario.expect.items).Count
            for ($at = 0; $at -lt $row.Count; $at++) {
                $expected = @($Scenario.expect.items)[$at]
                $row[$at].ItemId | Should -BeExactly $expected.id
                $row[$at].State | Should -BeExactly $expected.state
                $row[$at].Attempts | Should -Be $expected.attempts
                $row[$at].Wave | Should -Be $expected.wave
                if ($expected.PSObject.Properties['reason']) { $row[$at].Reason | Should -BeExactly $expected.reason }
                else { $row[$at].Reason | Should -BeNullOrEmpty }
            }
        }

        It 'measures every item from the start of the batch when the scenario has times' {
            $row = @($script:Result.Items)
            for ($at = 0; $at -lt $row.Count; $at++) {
                $expected = @($Scenario.expect.items)[$at]
                if (-not $expected.PSObject.Properties['queueSeconds']) { continue }
                $row[$at].QueueSeconds | Should -Be $expected.queueSeconds
                $row[$at].ElapsedSeconds | Should -Be $expected.elapsedSeconds
            }
        }
    }
}

Describe 'Invoke-RestoreWaves, the defaults of Forge.' {
    It 'takes 5 items to a wave, 5 at a time, 5 attempts and the back-off 30, 60, 120, 240 and 480' {
        $default = Get-WaveFunctionDefault
        $default['WaveSize'] | Should -BeExactly '5'
        $default['MaxParallel'] | Should -BeExactly '5'
        $default['MaxAttempts'] | Should -BeExactly '5'
        ($default['BackoffSeconds'] -replace '\s', '') | Should -BeExactly '@(30,60,120,240,480)'
        $default['Scheduler'] | Should -BeExactly "'InProcess'"
        $default['NamePrefix'] | Should -BeExactly "'rst'"
    }

    It 'applies them when no parameter is given: seven items make two waves of five and two' {
        Reset-WaveTest
        Set-WaveBehavior -Entry @(1..7 | ForEach-Object { [pscustomobject]@{ id = "item-$_"; script = @('ok') } })
        $result = Invoke-WaveTestBatch -Item @(1..7 | ForEach-Object { "item-$_" })
        (@($result.Items | ForEach-Object { $_.Wave }) -join ',') | Should -BeExactly '1,1,1,1,1,2,2'
        $report = Get-WaveTestReport -Result $result
        $report.settings.waveSize | Should -Be 5
        $report.settings.maxParallel | Should -Be 5
        $report.settings.maxAttempts | Should -Be 5
        (@($report.settings.backoffSeconds) -join ',') | Should -BeExactly '30,60,120,240,480'
        $report.settings.scheduler | Should -BeExactly 'InProcess'
    }

    It 'uses the fifth value, 480 seconds, when an item is given a sixth attempt' {
        Reset-WaveTest
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('throttled') })
        $result = Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ MaxAttempts = 6 }
        (@($script:Clock.Sleeps | ForEach-Object { $_.ToString([cultureinfo]::InvariantCulture) }) -join ',') | Should -BeExactly '30,60,120,240,480'
        $result.Items[0].Attempts | Should -Be 6
    }

    It 'repeats the last value of a schedule that is shorter than the attempts' {
        Reset-WaveTest
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('throttled') })
        [void](Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ BackoffSeconds = [double[]]@(1, 2); MaxAttempts = 5 })
        (@($script:Clock.Sleeps | ForEach-Object { $_.ToString([cultureinfo]::InvariantCulture) }) -join ',') | Should -BeExactly '1,2,2,2'
    }

    It 'gives an item one attempt and no wait when MaxAttempts is 1' {
        Reset-WaveTest
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('throttled') })
        $result = Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ MaxAttempts = 1 }
        $script:Calls.Count | Should -Be 1
        $script:Clock.Sleeps.Count | Should -Be 0
        $result.Items[0].State | Should -BeExactly 'failed'
        $result.Items[0].Reason | Should -BeExactly 'throttled'
    }

    It 'passes a fraction of a second to the sleep as it is, and not rounded to a whole second' {
        Reset-WaveTest
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('throttled', 'ok') })
        [void](Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ BackoffSeconds = [double[]]@(0.64) })
        $script:Clock.Sleeps.Count | Should -Be 1
        $script:Clock.Sleeps[0] | Should -Be 0.64
        $script:Clock.Sleeps[0] | Should -BeOfType ([double])
    }
}

Describe 'Invoke-RestoreWaves, what is a throttle and what is not.' {
    BeforeEach { Reset-WaveTest }

    It 'retries nothing that is not the one id AzureBackupThrottled: <Name>' -ForEach $script:NotThrottleCase {
        $script:Behavior['item-a'] = @('ok')
        $block = {
            param($Item, $Info)
            $script:Calls.Add("$($Info.ItemId)#$($Info.Attempt)")
            throw (New-WaveTestRecord -Id $script:WrongId -Reason 'throttled')
        }
        $script:WrongId = $ErrorId
        $result = Invoke-WaveTestBatch -Item @('item-a') -Block $block
        $script:Calls.Count | Should -Be 1
        $script:Clock.Sleeps.Count | Should -Be 0
        $result.Items[0].State | Should -BeExactly 'failed'
        $result.Items[0].Reason | Should -BeExactly 'engine-error'
        $result.Items[0].Attempts | Should -Be 1
    }

    It 'never reads the message: the word throttled in the message of another error retries nothing' {
        $block = {
            param($Item, $Info)
            $script:Calls.Add("$($Info.ItemId)#$($Info.Attempt)")
            throw 'AzureBackupThrottled: too many requests (429)'
        }
        $result = Invoke-WaveTestBatch -Item @('item-a') -Block $block
        $script:Calls.Count | Should -Be 1
        $result.Items[0].Reason | Should -BeExactly 'engine-error'
    }

    It 'never reads the status of an error either: a 429 under another id is not retried' {
        $block = {
            param($Item, $Info)
            $script:Calls.Add("$($Info.ItemId)#$($Info.Attempt)")
            $exception = [ScanAzRestFailed]::new(1, 429, 'TooManyRequests', [string[]]@(), 'x')
            throw [System.Management.Automation.ErrorRecord]::new($exception, 'ScanAzRestFailed', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null)
        }
        $result = Invoke-WaveTestBatch -Item @('item-a') -Block $block
        $script:Calls.Count | Should -Be 1
        $result.Items[0].State | Should -BeExactly 'failed'
    }

    It 'records the reason of the error when it is a token, and throttled when it is not: <Reason>' -ForEach @(
        @{ Reason = 'operation-in-progress'; Expected = 'operation-in-progress' }
        @{ Reason = 'throttled'; Expected = 'throttled' }
        @{ Reason = 'Throttled'; Expected = 'throttled' }
        @{ Reason = 'operation in progress'; Expected = 'throttled' }
        @{ Reason = ''; Expected = 'throttled' }
        @{ Reason = ('a' * 65); Expected = 'throttled' }
        @{ Reason = ('a' * 64); Expected = ('a' * 64) }
    ) {
        $script:Reason = $Reason
        $block = {
            param($Item, $Info)
            if ($Info.Attempt -eq 1) { throw (New-WaveTestRecord -Id 'AzureBackupThrottled' -Reason $script:Reason) }
            'done'
        }
        $result = Invoke-WaveTestBatch -Item @('item-a') -Block $block
        @($result.Waits).Count | Should -Be 1
        $result.Waits[0].reason | Should -BeExactly $Expected
    }

    It 'ends the item with the reason of its last throttle when the attempts are used up' {
        $script:Behavior['item-a'] = @('in-progress')
        $result = Invoke-WaveTestBatch -Item @('item-a')
        $result.Items[0].State | Should -BeExactly 'failed'
        $result.Items[0].Reason | Should -BeExactly 'operation-in-progress'
        $result.Items[0].Attempts | Should -Be 5
    }

    It 'names the type of the exception of a failed item, and neither its id nor its message' {
        $block = {
            param($Item, $Info)
            $exception = [System.IO.InvalidDataException]::new('the secret message of the failure')
            throw [System.Management.Automation.ErrorRecord]::new($exception, 'The secret id of the failure', [System.Management.Automation.ErrorCategory]::InvalidData, $null)
        }
        $result = Invoke-WaveTestBatch -Item @('item-a') -Block $block
        $result.Items[0].Detail | Should -BeExactly 'The item failed with the error InvalidDataException.'
    }

    It 'never keeps a message even when the id of the error is the message: a thrown exception object has its message for its id' {
        $block = { param($Item, $Info) throw [System.InvalidOperationException]::new('the request to https://management.azure.com/x failed') }
        $result = Invoke-WaveTestBatch -Item @('item-a') -Block $block
        $result.Items[0].Detail | Should -BeExactly 'The item failed with the error InvalidOperationException.'
        $result.Items[0].Reason | Should -BeExactly 'engine-error'
    }

    It 'says RuntimeException for a text that an item threw' {
        $block = { param($Item, $Info) throw 'some text' }
        $result = Invoke-WaveTestBatch -Item @('item-a') -Block $block
        $result.Items[0].Detail | Should -BeExactly 'The item failed with the error RuntimeException.'
    }
}

Describe 'Invoke-RestoreWaves, a refusal of a door.' {
    BeforeEach { Reset-WaveTest }

    It 'is never swallowed or retried: <ErrorId> reaches the caller with its own exception, and the batch stops' -ForEach $script:RefusalIdCase {
        $script:Refusal = New-WaveTestRecord -Id $ErrorId -NoReason
        $block = {
            param($Item, $Info)
            $script:Calls.Add("$($Info.ItemId)#$($Info.Attempt)")
            if ($Info.ItemId -ceq 'item-b') { throw $script:Refusal }
            'done'
        }
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-a', 'item-b', 'item-c', 'item-d') -Block $block }
        $caught | Should -Not -BeNullOrEmpty
        $caught.FullyQualifiedErrorId | Should -BeExactly $ErrorId
        [object]::ReferenceEquals($caught.Exception, $script:Refusal.Exception) | Should -BeTrue
        ($script:Calls.ToArray() -join ',') | Should -BeExactly 'item-a#1,item-b#1'
        $script:Clock.Sleeps.Count | Should -Be 0
    }

    It 'leaves a report that says aborted, the refused item failed and the others never tried: <ErrorId>' -ForEach $script:RefusalIdCase {
        $script:Refusal = New-WaveTestRecord -Id $ErrorId -NoReason
        $context = New-WaveTestContext
        $block = {
            param($Item, $Info)
            if ($Info.ItemId -ceq 'item-b') { throw $script:Refusal }
            'done'
        }
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-a', 'item-b', 'item-c') -Block $block -Context $context }
        $caught | Should -Not -BeNullOrEmpty
        $path = Join-Path $context.ArtifactsDir 'restore-waves.json'
        Test-Path -LiteralPath $path -PathType Leaf | Should -BeTrue
        $report = Get-Content -Raw -LiteralPath $path | ConvertFrom-Json
        $report.state | Should -BeExactly 'aborted'
        (@($report.items | ForEach-Object { $_.state }) -join ',') | Should -BeExactly 'completed,failed,unavailable'
        $report.items[1].reason | Should -BeExactly 'refused'
        $report.items[2].reason | Should -BeExactly 'aborted'
    }

    It 'stops the items of a later wave too: nothing of wave 2 starts after a refusal in wave 1' {
        $script:Refusal = New-WaveTestRecord -Id 'TwinWriteRefused' -NoReason
        $block = {
            param($Item, $Info)
            $script:Calls.Add("$($Info.ItemId)#$($Info.Attempt)")
            if ($Info.ItemId -ceq 'item-a') { throw $script:Refusal }
            'done'
        }
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-a', 'item-b', 'item-c') -Parameter @{ WaveSize = 1; MaxParallel = 1 } -Block $block }
        $caught | Should -Not -BeNullOrEmpty
        ($script:Calls.ToArray() -join ',') | Should -BeExactly 'item-a#1'
    }
}

Describe 'Invoke-RestoreWaves, the deadline.' {
    BeforeEach { Reset-WaveTest }

    It 'starts nothing when the deadline is the start of the batch, and says unavailable(timeout) for every item' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('ok') }, [pscustomobject]@{ id = 'item-b'; script = @('ok') })
        $result = Invoke-WaveTestBatch -Item @('item-a', 'item-b') -Parameter @{ DeadlineUtc = $script:ClockStart }
        $script:Calls.Count | Should -Be 0
        (@($result.Items | ForEach-Object { $_.State }) -join ',') | Should -BeExactly 'unavailable,unavailable'
        (@($result.Items | ForEach-Object { $_.Reason }) -join ',') | Should -BeExactly 'timeout,timeout'
        $result.State | Should -BeExactly 'failed'
    }

    It 'starts an item one tick before the deadline' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('ok') })
        $result = Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ DeadlineUtc = $script:ClockStart.AddTicks(1) }
        $script:Calls.Count | Should -Be 1
        $result.Items[0].State | Should -BeExactly 'completed'
    }

    It 'starts no wave that begins at or after the deadline, and leaves the running wave alone' {
        Set-WaveBehavior -Entry @(1..4 | ForEach-Object { [pscustomobject]@{ id = "item-$_"; script = @('ok'); workSeconds = 10 } })
        $result = Invoke-WaveTestBatch -Item @(1..4 | ForEach-Object { "item-$_" }) -Parameter @{ WaveSize = 2; MaxParallel = 2; DeadlineUtc = $script:ClockStart.AddSeconds(15) }
        ($script:Calls.ToArray() -join ',') | Should -BeExactly 'item-1#1,item-2#1'
        (@($result.Items | ForEach-Object { $_.State }) -join ',') | Should -BeExactly 'completed,completed,unavailable,unavailable'
        (@($result.Items | ForEach-Object { $_.Reason }) -join ',') | Should -BeExactly ',,timeout,timeout'
        $result.State | Should -BeExactly 'partial'
    }

    It 'starts no item of a group after the deadline, although the group was started before it' {
        Set-WaveBehavior -Entry @(1..4 | ForEach-Object { [pscustomobject]@{ id = "item-$_"; script = @('ok'); workSeconds = 10 } })
        $result = Invoke-WaveTestBatch -Item @(1..4 | ForEach-Object { "item-$_" }) -Parameter @{ WaveSize = 4; MaxParallel = 4; DeadlineUtc = $script:ClockStart.AddSeconds(15) }
        ($script:Calls.ToArray() -join ',') | Should -BeExactly 'item-1#1,item-2#1'
        (@($result.Items | ForEach-Object { $_.State }) -join ',') | Should -BeExactly 'completed,completed,unavailable,unavailable'
    }

    It 'starts no item of a group at the very instant of the deadline: the first item ends exactly at it' {
        Set-WaveBehavior -Entry @(1..2 | ForEach-Object { [pscustomobject]@{ id = "item-$_"; script = @('ok'); workSeconds = 10 } })
        $result = Invoke-WaveTestBatch -Item @('item-1', 'item-2') -Parameter @{ WaveSize = 2; MaxParallel = 2; DeadlineUtc = $script:ClockStart.AddSeconds(10) }
        ($script:Calls.ToArray() -join ',') | Should -BeExactly 'item-1#1'
        (@($result.Items | ForEach-Object { $_.State }) -join ',') | Should -BeExactly 'completed,unavailable'
        (@($result.Items | ForEach-Object { $_.Reason }) -join ',') | Should -BeExactly ',timeout'
    }

    It 'does not wait for a retry that would start at the deadline, and says unavailable(timeout)' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('throttled', 'ok') })
        $result = Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ DeadlineUtc = $script:ClockStart.AddSeconds(30) }
        $script:Clock.Sleeps.Count | Should -Be 0
        $script:Calls.Count | Should -Be 1
        $result.Items[0].State | Should -BeExactly 'unavailable'
        $result.Items[0].Reason | Should -BeExactly 'timeout'
        @($result.Waits).Count | Should -Be 0
    }

    It 'waits for a retry that would start one tick before the deadline, and then tries again' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('throttled', 'ok') })
        $result = Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ DeadlineUtc = $script:ClockStart.AddSeconds(30).AddTicks(1) }
        $script:Clock.Sleeps.Count | Should -Be 1
        $script:Calls.Count | Should -Be 2
        $result.Items[0].State | Should -BeExactly 'completed'
    }

    It 'counts the time that the items took: a wait that ends at the deadline after 10 seconds of work is not waited' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('throttled', 'ok'); workSeconds = 10 })
        $result = Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ DeadlineUtc = $script:ClockStart.AddSeconds(40) }
        $script:Clock.Sleeps.Count | Should -Be 0
        $result.Items[0].State | Should -BeExactly 'unavailable'
    }

    It 'works with a deadline a hundred years away and a wait of 480 seconds' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('throttled', 'ok') })
        $far = [datetime]::new(2126, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
        $result = Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ DeadlineUtc = $far; BackoffSeconds = [double[]]@(480) }
        $script:Clock.Sleeps[0] | Should -Be 480
        $result.Items[0].State | Should -BeExactly 'completed'
        $result.DeadlineUtc | Should -Be $far
    }

    It 'takes the earlier of its own deadline and the deadline of the context' {
        Set-WaveBehavior -Entry @(1..2 | ForEach-Object { [pscustomobject]@{ id = "item-$_"; script = @('ok'); workSeconds = 10 } })
        $context = New-WaveTestContext
        $context.DeadlineUtc = $script:ClockStart.AddSeconds(5)
        $result = Invoke-WaveTestBatch -Item @('item-1', 'item-2') -Context $context -Parameter @{ WaveSize = 1; MaxParallel = 1; DeadlineUtc = $script:ClockStart.AddSeconds(500) }
        ($script:Calls.ToArray() -join ',') | Should -BeExactly 'item-1#1'
        $result.Items[1].State | Should -BeExactly 'unavailable'
        $result.DeadlineUtc | Should -Be $script:ClockStart.AddSeconds(5)
    }

    It 'takes its own deadline when it is earlier than the deadline of the context' {
        Set-WaveBehavior -Entry @(1..2 | ForEach-Object { [pscustomobject]@{ id = "item-$_"; script = @('ok'); workSeconds = 10 } })
        $context = New-WaveTestContext
        $context.DeadlineUtc = $script:ClockStart.AddSeconds(500)
        $result = Invoke-WaveTestBatch -Item @('item-1', 'item-2') -Context $context -Parameter @{ WaveSize = 1; MaxParallel = 1; DeadlineUtc = $script:ClockStart.AddSeconds(5) }
        ($script:Calls.ToArray() -join ',') | Should -BeExactly 'item-1#1'
        $result.DeadlineUtc | Should -Be $script:ClockStart.AddSeconds(5)
    }

    It 'has no deadline when neither is given, and says so in the result and the report' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('ok') })
        $result = Invoke-WaveTestBatch -Item @('item-a')
        $result.DeadlineUtc | Should -BeNullOrEmpty
        (Get-WaveTestReport -Result $result).deadline | Should -BeNullOrEmpty
    }

    It 'refuses a deadline of unspecified kind, which could be read an hour off' {
        $unspecified = [datetime]::SpecifyKind($script:ClockStart.AddHours(1), [System.DateTimeKind]::Unspecified)
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ DeadlineUtc = $unspecified } }
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'DeadlineUtc'
    }

    It 'refuses a clock that answers a time of unspecified kind' {
        $clock = { [datetime]::SpecifyKind([datetime]::new(2026, 11, 10, 20, 0, 0), [System.DateTimeKind]::Unspecified) }
        $caught = Get-WaveTestError { Invoke-RestoreWaves -Context (New-WaveTestContext) -Items @('item-a') -InvokeItem $script:ScriptedBlock -NowScript $clock -SleepScript $script:SleepBlock }
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'NowScript'
    }

    It 'turns a local clock into UTC' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('ok') })
        $local = $script:ClockStart.ToLocalTime()
        $clock = { $local }
        $result = Invoke-RestoreWaves -Context (New-WaveTestContext) -Items @('item-a') -InvokeItem $script:ScriptedBlock -NowScript $clock -SleepScript $script:SleepBlock
        $result.T0Utc.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $result.T0Utc | Should -Be $script:ClockStart
    }
}

Describe 'Invoke-RestoreWaves, the parameters that a batch is refused for.' {
    BeforeEach {
        Reset-WaveTest
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('ok') })
    }

    It 'refuses WaveSize <Value>, before anything runs and before a file is written' -ForEach $script:BadWaveSizeCase {
        $context = New-WaveTestContext
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ WaveSize = $Value } -Context $context }
        $caught.Exception | Should -BeOfType ([System.ArgumentOutOfRangeException])
        $caught.Exception.ParamName | Should -BeExactly 'WaveSize'
        $script:Calls.Count | Should -Be 0
        Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse
    }

    It 'accepts WaveSize <Value>' -ForEach $script:GoodWaveSizeCase {
        $result = Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ WaveSize = $Value }
        $result.State | Should -BeExactly 'complete'
    }

    It 'refuses MaxParallel <Value>' -ForEach $script:BadMaxParallelCase {
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ MaxParallel = $Value } }
        $caught.Exception | Should -BeOfType ([System.ArgumentOutOfRangeException])
        $caught.Exception.ParamName | Should -BeExactly 'MaxParallel'
    }

    It 'accepts MaxParallel <Value>' -ForEach $script:GoodMaxParallelCase {
        (Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ MaxParallel = $Value }).State | Should -BeExactly 'complete'
    }

    It 'refuses MaxAttempts <Value>' -ForEach $script:BadMaxAttemptsCase {
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ MaxAttempts = $Value } }
        $caught.Exception | Should -BeOfType ([System.ArgumentOutOfRangeException])
        $caught.Exception.ParamName | Should -BeExactly 'MaxAttempts'
    }

    It 'accepts MaxAttempts <Value>' -ForEach $script:GoodMaxAttemptsCase {
        (Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ MaxAttempts = $Value }).State | Should -BeExactly 'complete'
    }

    It 'refuses a back-off schedule with <Name>' -ForEach $script:BadBackoffCase {
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ BackoffSeconds = $Value } }
        $caught | Should -Not -BeNullOrEmpty
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'BackoffSeconds'
    }

    It 'accepts a back-off schedule with <Name>' -ForEach $script:GoodBackoffCase {
        (Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ BackoffSeconds = $Value }).State | Should -BeExactly 'complete'
    }

    It 'refuses a scheduler that is not InProcess or Threads, in that letter case' {
        { Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ Scheduler = 'inprocess' } } | Should -Throw
        { Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ Scheduler = 'Parallel' } } | Should -Throw
    }

    It 'refuses a context with no ArtifactsDir, or one that is not a full path' {
        $context = New-WaveTestContext
        $context.ArtifactsDir = 'relative\folder'
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-a') -Context $context }
        $caught.Exception.ParamName | Should -BeExactly 'Context'
        $bare = [pscustomobject]@{ RunId = 'dr-20261110-0a1b2c3d' }
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-a') -Context $bare }
        $caught.Exception.ParamName | Should -BeExactly 'Context'
    }

    It 'refuses a context with no run id, and a run id that is not one' {
        $bare = [pscustomobject]@{ ArtifactsDir = (Join-Path $TestDrive 'x') }
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-a') -Context $bare }
        $caught.Exception.ParamName | Should -BeExactly 'Context'
        $wrong = [pscustomobject]@{ ArtifactsDir = (Join-Path $TestDrive 'x'); RunId = 'Not A Run Id' }
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-a') -Context $wrong }
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'RunId'
    }
}

Describe 'Invoke-RestoreWaves, the items of a batch.' {
    BeforeEach { Reset-WaveTest }

    It 'runs a batch of no item and reports it complete, with a report that holds no item' {
        $result = Invoke-WaveTestBatch -Item @()
        $result.State | Should -BeExactly 'complete'
        @($result.Items).Count | Should -Be 0
        @($result.Waits).Count | Should -Be 0
        $result.Counts.Items | Should -Be 0
        $report = Get-WaveTestReport -Result $result
        @($report.items).Count | Should -Be 0
        $report.counts.items | Should -Be 0
    }

    It 'runs a batch of one item that is a text' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'only'; script = @('ok') })
        $result = Invoke-WaveTestBatch -Item @('only')
        @($result.Items).Count | Should -Be 1
        $result.Items[0].ItemId | Should -BeExactly 'only'
        $result.Items[0].Item | Should -BeExactly 'only'
        $result.State | Should -BeExactly 'complete'
    }

    It 'takes the id of an object from its Id, and gives the item to the block as it was given' {
        $one = [pscustomobject]@{ Id = 'vm-one'; Size = 4 }
        $two = @{ Id = 'vm-two'; Size = 8 }
        $seen = [System.Collections.Generic.List[object]]::new()
        $script:Seen = $seen
        $block = { param($Item, $Info) $script:Seen.Add([pscustomobject]@{ Item = $Item; Id = $Info.ItemId }) }
        $result = Invoke-WaveTestBatch -Item @($one, $two) -Block $block
        $result.Items[0].ItemId | Should -BeExactly 'vm-one'
        $result.Items[1].ItemId | Should -BeExactly 'vm-two'
        [object]::ReferenceEquals($seen[0].Item, $one) | Should -BeTrue
        [object]::ReferenceEquals($seen[1].Item, $two) | Should -BeTrue
        [object]::ReferenceEquals($result.Items[0].Item, $one) | Should -BeTrue
    }

    It 'refuses an item with no usable id: <Name>' -ForEach @(
        @{ Name = 'null'; Value = $null }
        @{ Name = 'an empty text'; Value = '' }
        @{ Name = 'a blank text'; Value = '   ' }
        @{ Name = 'a text with a line feed'; Value = "item`n1" }
        @{ Name = 'a text with a tab'; Value = "item`t1" }
        @{ Name = 'a text of 513 characters'; Value = ('x' * 513) }
        @{ Name = 'an object with no Id'; Value = [pscustomobject]@{ Name = 'x' } }
        @{ Name = 'an object whose Id is a number'; Value = [pscustomobject]@{ Id = 7 } }
        @{ Name = 'a dictionary whose Id is a list'; Value = @{ Id = @('a', 'b') } }
    ) {
        $context = New-WaveTestContext
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-ok', $Value) -Context $context }
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'Items'
        $script:Calls.Count | Should -Be 0
        Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse
    }

    It 'accepts an id of 512 characters' {
        $result = Invoke-WaveTestBatch -Item @('x' * 512) -Block { param($Item, $Info) 'ok' }
        $result.State | Should -BeExactly 'complete'
    }

    It 'refuses two items with the same id, also when only the letter case differs' {
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('vm-one', 'VM-ONE') }
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'Items'
        $script:Calls.Count | Should -Be 0
    }

    It 'accepts 500 items and refuses 501' {
        $block = { param($Item, $Info) 'ok' }
        $result = Invoke-WaveTestBatch -Item @(1..500 | ForEach-Object { "item-$_" }) -Block $block -Parameter @{ WaveSize = 100 }
        @($result.Items).Count | Should -Be 500
        $result.State | Should -BeExactly 'complete'
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @(1..501 | ForEach-Object { "item-$_" }) -Block $block }
        $caught.Exception.ParamName | Should -BeExactly 'Items'
    }

    It 'hands the block Info with the item id, index, name, wave, attempt and T0, and nothing else' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('ok') }, [pscustomobject]@{ id = 'item-b'; script = @('throttled', 'ok'); workSeconds = 7 }, [pscustomobject]@{ id = 'item-c'; script = @('ok') })
        $result = Invoke-WaveTestBatch -Item @('item-a', 'item-b', 'item-c') -Parameter @{ WaveSize = 2; MaxParallel = 2 }
        (@($script:Infos[0].PSObject.Properties.Name) -join ',') | Should -BeExactly 'ItemId,Index,Name,Wave,Attempt,T0Utc'
        (@($script:Infos | ForEach-Object { "$($_.ItemId):$($_.Index):$($_.Wave):$($_.Attempt)" }) -join ',') | Should -BeExactly 'item-a:0:1:1,item-b:1:1:1,item-b:1:1:2,item-c:2:2:1'
        foreach ($info in $script:Infos) { $info.T0Utc | Should -Be $script:ClockStart }
        $result.T0Utc | Should -Be $script:ClockStart
    }

    It 'returns what an item wrote to the pipeline: nothing is null, one object is that object, several are an array, a list of one stays a list' {
        $result = Invoke-WaveTestBatch -Item @('a', 'b', 'c', 'd') -Block {
            param($Item, $Info)
            switch ($Info.ItemId) {
                'a' { }
                'b' { 'one' }
                'c' { 'first'; 'second' }
                'd' { , @(7) }
            }
        }
        $result.Items[0].Result | Should -BeNullOrEmpty
        $result.Items[1].Result | Should -BeExactly 'one'
        (@($result.Items[2].Result) -join ',') | Should -BeExactly 'first,second'
        ($result.Items[2].Result -is [System.Array]) | Should -BeTrue
        ($result.Items[3].Result -is [System.Array]) | Should -BeTrue
        $result.Items[3].Result.Count | Should -Be 1
        $result.Items[3].Result[0] | Should -Be 7
    }

    It 'returns the result, the report path and the counts of the batch, with the members that the provider reads' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('ok') }, [pscustomobject]@{ id = 'item-b'; script = @('error') }, [pscustomobject]@{ id = 'item-c'; script = @('throttled') })
        $result = Invoke-WaveTestBatch -Item @('item-a', 'item-b', 'item-c') -Parameter @{ MaxAttempts = 2 }
        (@($result.PSObject.Properties.Name) -join ',') | Should -BeExactly 'State,T0Utc,DeadlineUtc,Items,Waits,Counts,ReportPath'
        (@($result.Items[0].PSObject.Properties.Name) -join ',') | Should -BeExactly 'Index,ItemId,Item,Name,Wave,State,Reason,Detail,Attempts,StartedAtUtc,FinishedAtUtc,QueueSeconds,ElapsedSeconds,Result'
        (@($result.Counts.PSObject.Properties.Name) -join ',') | Should -BeExactly 'Items,Completed,Failed,Unavailable,Waits'
        $result.Counts.Items | Should -Be 3
        $result.Counts.Completed | Should -Be 1
        $result.Counts.Failed | Should -Be 2
        $result.Counts.Unavailable | Should -Be 0
        $result.Counts.Waits | Should -Be 1
        $result.State | Should -BeExactly 'partial'
    }

    It 'says unavailable for an item that the deadline stopped, and counts it as such' {
        Set-WaveBehavior -Entry @(1..3 | ForEach-Object { [pscustomobject]@{ id = "item-$_"; script = @('ok'); workSeconds = 10 } })
        $result = Invoke-WaveTestBatch -Item @('item-1', 'item-2', 'item-3') -Parameter @{ WaveSize = 1; MaxParallel = 1; DeadlineUtc = $script:ClockStart.AddSeconds(10) }
        $result.Counts.Completed | Should -Be 1
        $result.Counts.Unavailable | Should -Be 2
        $result.Items[1].Detail | Should -BeExactly 'The deadline came before the wave could be started.'
    }

    It 'turns every Write-Error of an item into a failure of that item and not into a silent success' {
        $block = { param($Item, $Info) Write-Error 'not a terminating error' }
        $result = Invoke-WaveTestBatch -Item @('item-a') -Block $block
        $result.Items[0].State | Should -BeExactly 'failed'
    }
}

Describe 'Invoke-RestoreWaves, the names of a batch.' {
    BeforeEach { Reset-WaveTest }

    It 'names each item with New-RestoreResourceName from the run id and its index in the batch' {
        $context = New-WaveTestContext
        $result = Invoke-WaveTestBatch -Item @('a', 'b', 'c', 'd', 'e', 'f', 'g') -Context $context -Parameter @{ WaveSize = 3 } -Block { param($Item, $Info) 'ok' }
        for ($at = 0; $at -lt 7; $at++) {
            $result.Items[$at].Name | Should -BeExactly (New-RestoreResourceName -RunId $context.RunId -Index $at)
        }
    }

    It 'names the items of a batch of 500 differently, and differently in their first 30 characters' {
        $context = New-RestoreTestContext -RunId ('r' + ('0123456789' * 3) + 'abcdefghi') -ArtifactsDir (Join-Path $TestDrive 'five-hundred')
        $result = Invoke-WaveTestBatch -Item @(1..500 | ForEach-Object { "item-$_" }) -Context $context -Parameter @{ WaveSize = 100 } -Block { param($Item, $Info) 'ok' }
        $name = @($result.Items | ForEach-Object { $_.Name })
        @($name | Sort-Object -Unique).Count | Should -Be 500
        foreach ($one in $name) { $one.Length | Should -BeGreaterThan 30 }
        @($name | ForEach-Object { $_.Substring(0, 30) } | Sort-Object -Unique).Count | Should -Be 500
    }

    It 'keeps the names apart for the longest run id, 40 characters' {
        $context = New-RestoreTestContext -RunId ('r' + ('0123456789' * 3) + 'abcdefghi') -ArtifactsDir (Join-Path $TestDrive 'long')
        $context.RunId.Length | Should -Be 40
        $result = Invoke-WaveTestBatch -Item @('a', 'b', 'c') -Context $context -Block { param($Item, $Info) 'ok' }
        @($result.Items | ForEach-Object { $_.Name } | Sort-Object -Unique).Count | Should -Be 3
        foreach ($one in $result.Items) { $one.Name.Length | Should -BeLessOrEqual 63 }
    }

    It 'takes the prefix of the names from NamePrefix' {
        $result = Invoke-WaveTestBatch -Item @('a', 'b') -Parameter @{ NamePrefix = 'bulk' } -Block { param($Item, $Info) 'ok' }
        foreach ($one in $result.Items) { $one.Name | Should -BeLike 'bulk-*' }
    }

    It 'hands the block the same name as the result holds' {
        $script:Seen = [System.Collections.Generic.List[string]]::new()
        $result = Invoke-WaveTestBatch -Item @('a', 'b') -Block { param($Item, $Info) $script:Seen.Add($Info.Name) }
        $script:Seen[0] | Should -BeExactly $result.Items[0].Name
        $script:Seen[1] | Should -BeExactly $result.Items[1].Name
    }

    It 'refuses a batch whose names would collide, before anything runs and before a file is written' {
        Mock New-RestoreResourceName -ModuleName RestoreWaves -MockWith { 'rst-0000-same' }
        $context = New-WaveTestContext
        $script:Calls.Clear()
        $block = { param($Item, $Info) $script:Calls.Add($Info.ItemId) }
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('a', 'b') -Context $context -Block $block }
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
        $caught.Exception.ParamName | Should -BeExactly 'Items'
        $script:Calls.Count | Should -Be 0
        Test-Path -LiteralPath $context.ArtifactsDir | Should -BeFalse
    }

    It 'compares names without regard to the letter case, as Azure does' {
        $script:NameCall = 0
        Mock New-RestoreResourceName -ModuleName RestoreWaves -MockWith { $script:NameCall = $script:NameCall + 1; if ($script:NameCall -eq 1) { 'rst-0000-abc' } else { 'RST-0000-ABC' } }
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('a', 'b') -Block { param($Item, $Info) 'ok' } }
        $caught.Exception | Should -BeOfType ([System.ArgumentException])
    }
}

Describe 'Invoke-RestoreWaves, the report restore-waves.json.' {
    BeforeEach { Reset-WaveTest }

    It 'is written to ArtifactsDir, made when it is not there, and is the only file that the batch leaves' {
        $context = New-WaveTestContext
        $context.ArtifactsDir | Should -Not -Exist
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('ok') })
        $before = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File | ForEach-Object { $_.FullName })
        $result = Invoke-WaveTestBatch -Item @('item-a') -Context $context
        $expected = Join-Path $context.ArtifactsDir 'restore-waves.json'
        $result.ReportPath | Should -BeExactly $expected
        $after = @(Get-ChildItem -LiteralPath $TestDrive -Recurse -File | ForEach-Object { $_.FullName })
        $new = @($after | Where-Object { $_ -notin $before })
        $new.Count | Should -Be 1
        $new[0] | Should -BeExactly $expected
    }

    It 'goes to a folder under ArtifactsDir that does not exist yet' {
        $context = New-RestoreTestContext -ArtifactsDir (Join-Path (Join-Path $TestDrive 'deep') (Join-Path 'one' 'two'))
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('ok') })
        $result = Invoke-WaveTestBatch -Item @('item-a') -Context $context
        Test-Path -LiteralPath $result.ReportPath -PathType Leaf | Should -BeTrue
    }

    It 'replaces the report of an earlier batch of the same folder' {
        $context = New-WaveTestContext
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('ok') }, [pscustomobject]@{ id = 'item-b'; script = @('ok') })
        [void](Invoke-WaveTestBatch -Item @('item-a', 'item-b') -Context $context)
        $second = Invoke-WaveTestBatch -Item @('item-a') -Context $context
        @((Get-WaveTestReport -Result $second).items).Count | Should -Be 1
    }

    It 'holds the settings, the counts, one row per item, one row per wait and the time basis' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('ok') }, [pscustomobject]@{ id = 'item-b'; script = @('throttled', 'ok') }, [pscustomobject]@{ id = 'item-c'; script = @('error') })
        $result = Invoke-WaveTestBatch -Item @('item-a', 'item-b', 'item-c') -Parameter @{ WaveSize = 2; MaxParallel = 2 }
        $report = Get-WaveTestReport -Result $result
        (@($report.PSObject.Properties.Name) -join ',') | Should -BeExactly 'version,state,t0Utc,endedUtc,deadline,timeBasis,settings,counts,items,waits'
        $report.version | Should -Be 1
        $report.state | Should -BeExactly 'partial'
        $report.timeBasis | Should -BeLike '*T0*start of the batch*every item*queue*'
        (@($report.settings.PSObject.Properties.Name) -join ',') | Should -BeExactly 'waveSize,maxParallel,maxAttempts,backoffSeconds,scheduler'
        $report.settings.waveSize | Should -Be 2
        $report.settings.maxParallel | Should -Be 2
        (@($report.counts.PSObject.Properties.Name) -join ',') | Should -BeExactly 'items,completed,failed,unavailable,waits'
        $report.counts.items | Should -Be 3
        $report.counts.completed | Should -Be 2
        $report.counts.failed | Should -Be 1
        $report.counts.waits | Should -Be 1
        @($report.items).Count | Should -Be 3
        (@($report.items[0].PSObject.Properties.Name) -join ',') | Should -BeExactly 'index,itemId,name,wave,state,reason,detail,attempts,queueSeconds,elapsedSeconds'
        @($report.waits).Count | Should -Be 1
        (@($report.waits[0].PSObject.Properties.Name) -join ',') | Should -BeExactly 'itemId,attempt,reason,waitSeconds'
    }

    It 'writes the instants as UTC text with seven fractional digits and the letter Z' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('ok') })
        $result = Invoke-WaveTestBatch -Item @('item-a') -Parameter @{ DeadlineUtc = $script:ClockStart.AddHours(2) }
        $text = Get-Content -Raw -LiteralPath $result.ReportPath
        $text | Should -Match '"t0Utc":\s*"2026-11-10T20:00:00\.0000000Z"'
        $text | Should -Match '"deadline":\s*"2026-11-10T22:00:00\.0000000Z"'
        $text | Should -Match '"endedUtc":\s*"2026-11-10T20:00:00\.0000000Z"'
    }

    It 'measures every item from T0 in the report as it does in the result' {
        Set-WaveBehavior -Entry @(1..4 | ForEach-Object { [pscustomobject]@{ id = "item-$_"; script = @('ok'); workSeconds = 10 } })
        $result = Invoke-WaveTestBatch -Item @(1..4 | ForEach-Object { "item-$_" }) -Parameter @{ WaveSize = 2; MaxParallel = 2 }
        $report = Get-WaveTestReport -Result $result
        (@($report.items | ForEach-Object { $_.queueSeconds }) -join ',') | Should -BeExactly '0,10,20,30'
        (@($report.items | ForEach-Object { $_.elapsedSeconds }) -join ',') | Should -BeExactly '10,20,30,40'
        (@($report.items | ForEach-Object { $_.wave }) -join ',') | Should -BeExactly '1,1,2,2'
    }

    It 'rounds a time to the millisecond, half away from zero' {
        Set-WaveBehavior -Entry @([pscustomobject]@{ id = 'item-a'; script = @('ok'); workSeconds = 0.0125 })
        $result = Invoke-WaveTestBatch -Item @('item-a')
        (Get-WaveTestReport -Result $result).items[0].elapsedSeconds | Should -Be 0.013
    }

    It 'holds no body, url, token, error message or result: not a secret that an item threw and not one that it returned' {
        $secret = (@('eyJhbGciOiJIUzI1NiJ9', 'eyJzdWIiOiIxMjM0NTY3ODkwIn0', 'c2lnbmF0dXJl') -join '.')
        $script:Secret = $secret
        $script:ErrorMessageSecret = "Bearer $secret"
        $failing = {
            param($Item, $Info)
            if ($Info.ItemId -ceq 'item-a') { throw [System.InvalidOperationException]::new("the request to https://management.azure.com/x failed with $script:ErrorMessageSecret") }
            [pscustomobject]@{ Token = $script:Secret }
        }
        $result = Invoke-WaveTestBatch -Item @('item-a', 'item-b') -Block $failing
        $text = Get-Content -Raw -LiteralPath $result.ReportPath
        $text.Contains($secret) | Should -BeFalse
        $text.Contains('Bearer') | Should -BeFalse
        $text.Contains('management.azure.com') | Should -BeFalse
        $text.Contains('sig=') | Should -BeFalse
        $text | Should -Not -Match '"[Rr]esult"'
        $result.Items[1].Result.Token | Should -BeExactly $secret
        $result.Items[0].Detail | Should -Not -BeLike '*Bearer*'
    }

    It 'holds the ids that it was given and nothing that names a resource beyond them' {
        $given = '/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-src/providers/Microsoft.Compute/virtualMachines/vm-src-1'
        $result = Invoke-WaveTestBatch -Item @($given) -Block { param($Item, $Info) 'ok' }
        $text = Get-Content -Raw -LiteralPath $result.ReportPath
        $report = $text | ConvertFrom-Json
        $report.items[0].itemId | Should -BeExactly $given
        $report.items[0].name | Should -BeExactly $result.Items[0].Name
    }

    It 'stays small: 500 items with a wait each make less than 400 KB' {
        $block = { param($Item, $Info) if ($Info.Attempt -eq 1) { throw (New-WaveTestRecord -Id 'AzureBackupThrottled' -Reason 'throttled') } 'ok' }
        $result = Invoke-WaveTestBatch -Item @(1..500 | ForEach-Object { "item-$_" }) -Parameter @{ WaveSize = 100 } -Block $block
        $size = (Get-Item -LiteralPath $result.ReportPath).Length
        $size | Should -BeLessThan 400000
        @((Get-WaveTestReport -Result $result).waits).Count | Should -Be 500
    }

    It 'is written as UTF-8 without a byte order mark' {
        $result = Invoke-WaveTestBatch -Item @('item-a') -Block { param($Item, $Info) 'ok' }
        $bytes = [System.IO.File]::ReadAllBytes($result.ReportPath)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB) | Should -BeFalse
        $bytes[0] | Should -Be ([byte][char]'{')
    }
}

Describe 'Invoke-RestoreWaves, no cancel and no call of its own.' {
    BeforeEach { Reset-WaveTest }

    It 'calls no REST function and no az: its items do, through the doors, and a running job is left running' {
        $state = New-AzRestState
        [void](Set-AzRestRoutes -State $state -Route @(@{ Pattern = '.'; Body = @{} }))
        Disable-LiveAzureCalls -ModuleName RestoreWaves, ScanEngine.Common
        Set-WaveBehavior -Entry @(1..4 | ForEach-Object { [pscustomobject]@{ id = "item-$_"; script = @('ok'); workSeconds = 10 } })
        $result = Invoke-WaveTestBatch -Item @(1..4 | ForEach-Object { "item-$_" }) -Parameter @{ WaveSize = 2; MaxParallel = 2; DeadlineUtc = $script:ClockStart.AddSeconds(15) }
        $result.Counts.Unavailable | Should -Be 2
        $state.Calls.Count | Should -Be 0
        $state.Violations.Count | Should -Be 0
        (Get-AzureBackupCallLog).Entries | Should -BeNullOrEmpty
    }

    It 'names no REST function, no az, no removal, no stop and no cancel in its code, and no cancel or delete word in a text' {
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        $command = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ })
        $command.Count | Should -BeGreaterThan 20
        @($command | Where-Object { $_ -match '^(Invoke-(AzureBackupRest|TwinResourceRest|ScanAzRest|RestMethod|WebRequest|Expression)|az|Stop-.*|Remove-.*|Cancel-.*)$' }) | Should -BeNullOrEmpty
        $text = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] }, $true) | ForEach-Object { $_.Value })
        $text.Count | Should -BeGreaterThan 20
        @($text | Where-Object { $_ -match '(?i)cancel|delete|\bDELETE\b' }) | Should -BeNullOrEmpty
    }

    It 'uses one function of AzureBackupRest, New-RestoreResourceName, and nothing else of it' {
        $tokens = $null
        $errors = $null
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$tokens, [ref]$errors)
        $own = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        $exported = @((Get-Command -Module AzureBackupRest | ForEach-Object { $_.Name }))
        $used = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $null -ne $_ -and $_ -in $exported -and $_ -notin $own } | Sort-Object -Unique)
        ($used -join ',') | Should -BeExactly 'New-RestoreResourceName'
    }

    It 'exports Invoke-RestoreWaves and nothing else' {
        $module = Get-Module -Name RestoreWaves
        (@($module.ExportedFunctions.Keys) -join ',') | Should -BeExactly 'Invoke-RestoreWaves'
    }
}

Describe 'Invoke-RestoreWaves, the Threads scheduler.' {
    BeforeEach { Reset-WaveTest }

    It 'runs the attempts of a group at the same time: four attempts meet at a barrier that waits for all four' {
        $barrier = [System.Threading.Barrier]::new(4)
        try {
            $item = @(1..4 | ForEach-Object { [pscustomobject]@{ Id = "p-$_"; Barrier = $barrier } })
            $block = {
                param($Item, $Info)
                if (-not $Item.Barrier.SignalAndWait([timespan]::FromSeconds(30))) { throw 'the other attempts of the group never ran at the same time' }
                [runspace]::DefaultRunspace.Id
            }
            $result = Invoke-WaveTestBatch -Item $item -Block $block -Parameter @{ Scheduler = 'Threads'; WaveSize = 4; MaxParallel = 4 }
            $result.State | Should -BeExactly 'complete'
            @($result.Items | ForEach-Object { $_.Result } | Sort-Object -Unique).Count | Should -Be 4
            foreach ($one in $result.Items) { $one.Result | Should -Not -Be ([runspace]::DefaultRunspace.Id) }
        }
        finally { $barrier.Dispose() }
    }

    It 'never runs more than MaxParallel at once: two at a time over four items, two at the barrier' {
        $barrier = [System.Threading.Barrier]::new(2)
        $stat = [pscustomobject]@{ Current = 0; Max = 0 }
        try {
            $item = @(1..4 | ForEach-Object { [pscustomobject]@{ Id = "p-$_"; Barrier = $barrier; Stat = $stat } })
            $block = {
                param($Item, $Info)
                [System.Threading.Monitor]::Enter($Item.Stat)
                try { $Item.Stat.Current = $Item.Stat.Current + 1; if ($Item.Stat.Current -gt $Item.Stat.Max) { $Item.Stat.Max = $Item.Stat.Current } }
                finally { [System.Threading.Monitor]::Exit($Item.Stat) }
                if (-not $Item.Barrier.SignalAndWait([timespan]::FromSeconds(30))) { throw 'the pair never met' }
                Start-Sleep -Milliseconds 100
                [System.Threading.Monitor]::Enter($Item.Stat)
                try { $Item.Stat.Current = $Item.Stat.Current - 1 }
                finally { [System.Threading.Monitor]::Exit($Item.Stat) }
                'ok'
            }
            $result = Invoke-WaveTestBatch -Item $item -Block $block -Parameter @{ Scheduler = 'Threads'; WaveSize = 4; MaxParallel = 2 }
            $result.State | Should -BeExactly 'complete'
            $stat.Max | Should -Be 2
        }
        finally { $barrier.Dispose() }
    }

    It 'reads the typed throttle of a worker by its id and its Reason, waits with the injected sleep and tries again' {
        $block = {
            param($Item, $Info)
            if ($Info.Attempt -eq 1) {
                $exception = [AzureBackupThrottled]::new('operation-in-progress', 409, $null, 'x')
                throw [System.Management.Automation.ErrorRecord]::new($exception, 'AzureBackupThrottled', [System.Management.Automation.ErrorCategory]::LimitsExceeded, $null)
            }
            'done'
        }
        $result = Invoke-WaveTestBatch -Item @('item-a') -Block $block -Parameter @{ Scheduler = 'Threads' }
        $result.Items[0].State | Should -BeExactly 'completed'
        $result.Items[0].Attempts | Should -Be 2
        $result.Waits[0].reason | Should -BeExactly 'operation-in-progress'
        $script:Clock.Sleeps[0] | Should -Be 30
    }

    It 'turns the error of one worker into the failure of its item only' {
        $block = {
            param($Item, $Info)
            if ($Info.ItemId -ceq 'item-b') { throw 'a worker failed' }
            'ok'
        }
        $result = Invoke-WaveTestBatch -Item @('item-a', 'item-b', 'item-c') -Block $block -Parameter @{ Scheduler = 'Threads' }
        (@($result.Items | ForEach-Object { $_.State }) -join ',') | Should -BeExactly 'completed,failed,completed'
        $result.State | Should -BeExactly 'partial'
    }

    It 'lets the refusal of a door of a worker reach the caller with its id' {
        $block = {
            param($Item, $Info)
            $exception = [System.InvalidOperationException]::new('refused')
            throw [System.Management.Automation.ErrorRecord]::new($exception, 'TwinWriteRefused', [System.Management.Automation.ErrorCategory]::PermissionDenied, $null)
        }
        $caught = Get-WaveTestError { Invoke-WaveTestBatch -Item @('item-a', 'item-b') -Block $block -Parameter @{ Scheduler = 'Threads' } }
        $caught | Should -Not -BeNullOrEmpty
        $caught.FullyQualifiedErrorId | Should -BeExactly 'TwinWriteRefused'
    }

    It 'times a group as a whole and says Threads in the report' {
        $block = { param($Item, $Info) 'ok' }
        $result = Invoke-WaveTestBatch -Item @('item-a', 'item-b') -Block $block -Parameter @{ Scheduler = 'Threads' }
        (Get-WaveTestReport -Result $result).settings.scheduler | Should -BeExactly 'Threads'
        $result.Items[0].StartedAtUtc | Should -Be $result.Items[1].StartedAtUtc
    }
}
