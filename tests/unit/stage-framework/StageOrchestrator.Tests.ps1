#Requires -Version 7.4
#Requires -Modules Pester

# StageOrchestrator.psm1, the stage orchestrator of the stage-module specification.
# This file covers the run of the modules: Invoke-StageModules (the arguments, the mock modules of the repository, the order of the runs and the ai-triage rule,
# disabled rows, missing scripts and the preflight, recommended and weight, what a module can do wrong, the artifacts), Get-StageGateOutcome and the
# module file. Everything is offline: Resolve-TwinContext is mocked where a context is built, and a fail-closed stand-in stops any call that reaches az.
# R54: one test file of 3,164 lines became this file, StageOrchestratorContext.Tests.ps1 (New-StageContext, Resolve-TwinContext and the scan for a context that
# is built by hand) and StageOrchestratorPlan.Tests.ps1 (Get-StagePlan.ps1), as a pure move. The set-up that the three share is
# tests/stage-framework/mock-modules/lib/StageOrchestratorTestSetup.ps1; this file asks it for the part Run.

BeforeDiscovery {
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'mock-modules' 'lib' 'StageOrchestratorTestSetup.ps1') -SetupPhase Discovery -SetupPart Run
}

BeforeAll {
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'mock-modules' 'lib' 'StageOrchestratorTestSetup.ps1') -SetupPhase Run -SetupPart Run
}

AfterAll {
    . (Join-Path $PSScriptRoot '..' '..' 'stage-framework' 'mock-modules' 'lib' 'StageOrchestratorTestSetup.ps1') -SetupPhase Teardown -SetupPart Run
}

Describe 'Invoke-StageModules: the arguments' {
    BeforeEach {
        Reset-Work
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ VnetId = '/v' } }
        $script:Root = New-ModuleDir
        $script:Marker = Join-Path $script:Work 'good-ran.txt'
        Set-ModuleScript -Root $script:Root -Id 'a-good' -Body ("[System.IO.File]::WriteAllText('$script:Marker', 'ran')`n" + (Get-ResultBody -Id 'a-good'))
    }

    It 'refuses <Label>, names it and runs nothing' -ForEach $script:BadRowCase {
        $case = $_
        $table = [ordered]@{}
        foreach ($property in (New-Row -Id 'a-mod').PSObject.Properties) { $table[$property.Name] = $property.Value }
        foreach ($key in $case.Edit.Keys) {
            if ($case.Edit[$key] -is [string] -and $case.Edit[$key] -ceq '<remove>') { $table.Remove($key) } else { $table[$key] = $case.Edit[$key] }
        }
        $bad = if ($case.ContainsKey('Replace')) { $case.Replace } else { [pscustomobject]$table }
        $context = New-RunContext
        $failure = Get-Failure { Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @($bad, (New-Row -Id 'a-good')) -Context $context }
        $failure | Should -Not -BeNullOrEmpty -Because 'the row is invalid'
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageOrchestratorInvalid'
        $failure.Exception.ParamName | Should -BeExactly 'Profile'
        $failure.Exception.Message | Should -Match $case.Names
        Test-Path -LiteralPath $script:Marker | Should -BeFalse -Because 'a refused profile runs no module, not even the valid row'
        Test-Path -LiteralPath (Join-Path $script:Work 'run-artifacts') | Should -BeFalse
    }

    It 'refuses a profile that holds a null row, with a binding error, and runs nothing' {
        $context = New-RunContext
        $failure = Get-Failure { Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @($null, (New-Row -Id 'a-good')) -Context $context }
        $failure | Should -Not -BeNullOrEmpty
        $failure.Exception.Message | Should -Match 'Profile'
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
    }

    It 'refuses a module that is in the profile twice, naming it, and runs nothing' {
        $context = New-RunContext
        $failure = Get-Failure { Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-good'), (New-Row -Id 'b-mod'), (New-Row -Id 'a-good')) -Context $context }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageOrchestratorInvalid'
        $failure.Exception.Message | Should -Match "'a-good'"
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
    }

    It 'reads a row that is a hashtable, and a row with no stage, no source, no options and no class' {
        $context = New-RunContext
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @(@{ id = 'a-good'; enabled = $true; mode = 'advisory'; required = $false }) -Context $context
        @($run.results).Count | Should -Be 1
        $run.results[0].module.id | Should -BeExactly 'a-good'
        Test-Path -LiteralPath $script:Marker | Should -BeTrue
    }

    It 'checks the stage again, ordinally, because ValidateSet compares with the culture: <Label>' -ForEach @(
        @{ Label = 'a soft hyphen'; Value = ('protect' + [char]0x00AD) }
        @{ Label = 'a zero-width space'; Value = ('protect' + [char]0x200B) }
    ) {
        $letsThrough = $true
        $probe = [scriptblock]::Create("param([ValidateSet('protect', 'deploy', 'restore', 'integrity', 'scan', 'functional', 'score', 'respond', IgnoreCase = `$false)][string]`$Value) 'accepted'")
        try { $null = & $probe -Value $Value } catch { $letsThrough = $false }
        $context = New-RunContext
        $stage = $Value
        $failure = Get-Failure { Invoke-StageModules -Stage $stage -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-good')) -Context $context }
        $failure | Should -Not -BeNullOrEmpty
        if ($letsThrough) {
            $failure.FullyQualifiedErrorId | Should -BeExactly 'StageOrchestratorInvalid'
            $failure.Exception.ParamName | Should -BeExactly 'Stage'
        }
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
    }

    It 'refuses a stage that is not one of the eight and a module root of blanks' {
        $context = New-RunContext
        (Get-Failure { Invoke-StageModules -Stage recover -ModuleRoot $script:Root -Profile @() -Context $context }) | Should -Not -BeNullOrEmpty
        $failure = Get-Failure { Invoke-StageModules -Stage protect -ModuleRoot '   ' -Profile @() -Context $context }
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageOrchestratorInvalid'
        $failure.Exception.ParamName | Should -BeExactly 'ModuleRoot'
    }

    It 'refuses a context that is <Label>, naming -Context' -ForEach @(
        @{ Label = 'a hashtable'; Value = @{ ArtifactsDir = 'x' } }
        @{ Label = 'a string'; Value = 'context' }
        @{ Label = 'a number'; Value = 5 }
        @{ Label = 'an array'; Value = @(1, 2) }
    ) {
        $failure = Get-Failure { Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-good')) -Context $Value }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageOrchestratorInvalid'
        $failure.Exception.ParamName | Should -BeExactly 'Context'
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
    }

    It 'runs an empty profile: nothing is run, nothing is written, and the gate passes' {
        $context = New-RunContext
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @() -Context $context
        @($run.results).Count | Should -Be 0
        @($run.coverage.recommended).Count | Should -Be 0
        @($run.coverage.incomplete).Count | Should -Be 0
        @($run.coverage.requiredIncomplete).Count | Should -Be 0
        @($run.diagnostics).Count | Should -Be 0
        $run.gate.outcome | Should -BeExactly 'passed'
        @($run.gate.reasons).Count | Should -Be 0
        Test-Path -LiteralPath (Join-Path $script:Work 'run-artifacts') | Should -BeFalse
    }

    It 'accepts a minimal custom object as the context, and writes no artifact when it has no ArtifactsDir' {
        $minimal = [pscustomobject]@{ Stage = 'protect' }
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-good')) -Context $minimal
        $run.results[0].coverage.state | Should -BeExactly 'complete'
        @(Get-TreeListing -Path $script:Work | Where-Object { $_ -like '*stage-modules*' }) | Should -HaveCount 0
    }

    It 'returns the members of the pinned run object, the coverage and the gate' {
        $context = New-RunContext
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-good')) -Context $context
        ($run.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stageModulesRun.resultMembers) -join '|')
        ($run.coverage.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stageModulesRun.coverageMembers) -join '|')
        ($run.gate.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stageModulesRun.gateMembers) -join '|')
        , $run.results | Should -BeOfType ([object[]])
        , $run.coverage.recommended | Should -BeOfType ([string[]])
        , $run.coverage.incomplete | Should -BeOfType ([string[]])
        , $run.coverage.requiredIncomplete | Should -BeOfType ([string[]])
        , $run.gate.reasons | Should -BeOfType ([string[]])
        , $run.diagnostics | Should -BeOfType ([object[]])
    }
}

Describe 'Invoke-StageModules: the mock modules of the repository' {
    BeforeAll {
        $script:MockRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-modules'
        $script:FaultRoot = Join-Path $script:MockRoot 'faults'
        $script:MockCatalog = Join-Path $script:MockRoot 'catalog'
        Import-Module (Join-Path $script:LibRoot 'StageProfile.psm1')
    }

    BeforeEach {
        Reset-Work
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ VnetId = '/v' } }
        Mock az -ModuleName ScanEngine.Common -MockWith { $global:LASTEXITCODE = 99; throw 'az must not run in a mock module' }
    }

    It 'runs the four good scenarios in id order and stamps the mode and the required flag of the rows' {
        $context = New-RunContext
        $rows = @(
            (New-Row -Id 'mock-unavailable' -Mode advisory -Required $true)
            (New-Row -Id 'mock-partial' -Mode gate -Required $true)
            (New-Row -Id 'mock-high-finding' -Mode gate -Required $false)
            (New-Row -Id 'mock-complete' -Mode gate -Required $true)
        )
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:MockRoot -Profile $rows -Context $context
        (@($run.results | ForEach-Object { $_.module.id }) -join '|') | Should -BeExactly 'mock-complete|mock-high-finding|mock-partial|mock-unavailable'
        (@($run.results | ForEach-Object { $_.coverage.state }) -join '|') | Should -BeExactly 'complete|complete|partial|unavailable'
        (@($run.results | ForEach-Object { $_.mode }) -join '|') | Should -BeExactly 'gate|gate|gate|advisory'
        (@($run.results | ForEach-Object { $_.required }) -join '|') | Should -BeExactly 'True|False|True|True'
        foreach ($result in $run.results) {
            $check = Test-StageModuleResult -Result $result
            $check.Valid | Should -BeTrue -Because (($check.Errors -join '; '))
            $result.schemaVersion | Should -BeExactly '2.0'
            $result.stage | Should -BeExactly 'protect'
        }
        (@($run.coverage.recommended) -join '|') | Should -BeExactly 'mock-complete|mock-high-finding|mock-partial|mock-unavailable'
        (@($run.coverage.incomplete) -join '|') | Should -BeExactly 'mock-partial|mock-unavailable'
        (@($run.coverage.requiredIncomplete) -join '|') | Should -BeExactly 'mock-partial'
        $run.gate.outcome | Should -BeExactly 'failed'
        (@($run.gate.reasons) -join '|') | Should -BeExactly 'gate-finding:mock-high-finding|required-incomplete:mock-partial'
        @($run.diagnostics).Count | Should -Be 0
        Should -Invoke az -ModuleName ScanEngine.Common -Exactly 0 -Scope It
    }

    It 'passes the gate when every mock module is advisory' {
        $context = New-RunContext
        $rows = @('mock-complete', 'mock-high-finding', 'mock-partial', 'mock-unavailable') | ForEach-Object { New-Row -Id $_ -Mode advisory -Required $false }
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:MockRoot -Profile @($rows) -Context $context
        $run.gate.outcome | Should -BeExactly 'passed'
        @($run.gate.reasons).Count | Should -Be 0
    }

    It 'runs the rows that Resolve-StageProfile gives for the mock catalog: the four scripts that exist, and not-implemented for the two in faults/' {
        $context = New-RunContext
        $rows = @(Resolve-StageProfile -Manifest ([pscustomobject]@{}) -CellType validation-twin -Stage protect -CatalogRoot $script:MockCatalog)
        $rows.Count | Should -Be 6
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:MockRoot -Profile $rows -Context $context
        (@($run.results | ForEach-Object { $_.module.id }) -join '|') | Should -BeExactly 'mock-complete|mock-high-finding|mock-partial|mock-slow|mock-throws|mock-unavailable'
        (@($run.results | ForEach-Object { $_.coverage.state }) -join '|') | Should -BeExactly 'complete|complete|partial|unavailable|unavailable|unavailable'
        $notImplemented = @($run.results | Where-Object { $null -ne $_.coverage.PSObject.Properties['reason'] -and $_.coverage.reason -ceq 'not-implemented' })
        (@($notImplemented | ForEach-Object { $_.module.id }) -join '|') | Should -BeExactly 'mock-slow|mock-throws'
        (@($run.diagnostics | ForEach-Object { $_.id + ':' + $_.reason }) -join '|') | Should -BeExactly 'mock-slow:not-implemented|mock-throws:not-implemented'
        $run.gate.outcome | Should -BeExactly 'passed'
    }

    It 'runs the two fault scenarios: a throw is engine-error and a module past its deadline is timeout, without any az call' {
        $deadline = [datetime]::UtcNow.AddSeconds(3)
        $context = New-RunContext -DeadlineUtc $deadline
        $rows = @((New-Row -Id 'mock-throws' -Mode gate -Required $true), (New-Row -Id 'mock-slow' -Mode gate -Required $true))
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:FaultRoot -Profile $rows -Context $context
        $watch.Stop()
        (@($run.results | ForEach-Object { $_.module.id }) -join '|') | Should -BeExactly 'mock-slow|mock-throws'
        $run.results[0].coverage.state | Should -BeExactly 'unavailable'
        $run.results[0].coverage.reason | Should -BeExactly 'timeout'
        $run.results[1].coverage.state | Should -BeExactly 'unavailable'
        $run.results[1].coverage.reason | Should -BeExactly 'engine-error'
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 30
        (@($run.diagnostics | ForEach-Object { $_.id + ':' + $_.reason }) -join '|') | Should -BeExactly 'mock-slow:timeout|mock-throws:engine-error'
        ($run.diagnostics | Where-Object { $_.id -ceq 'mock-throws' }).message | Should -Match 'mock stage module failure'
        $run.gate.outcome | Should -BeExactly 'failed'
        (@($run.gate.reasons) -join '|') | Should -BeExactly 'required-incomplete:mock-slow|required-incomplete:mock-throws'
        Should -Invoke az -ModuleName ScanEngine.Common -Exactly 0 -Scope It
    }

    It 'has a script for each of the six ids and a descriptor for each, and the descriptors are the stage protect' {
        foreach ($id in @('mock-complete', 'mock-partial', 'mock-high-finding', 'mock-unavailable')) { Test-Path -LiteralPath (Join-Path $script:MockRoot "$id.ps1") -PathType Leaf | Should -BeTrue }
        foreach ($id in @('mock-throws', 'mock-slow')) { Test-Path -LiteralPath (Join-Path $script:FaultRoot "$id.ps1") -PathType Leaf | Should -BeTrue }
        $catalog = @(Get-StageModuleCatalog -CatalogRoot $script:MockCatalog -Stage protect)
        (@($catalog | ForEach-Object { $_.id } | Sort-Object -CaseSensitive) -join '|') | Should -BeExactly 'mock-complete|mock-high-finding|mock-partial|mock-slow|mock-throws|mock-unavailable'
    }
}

Describe 'Invoke-StageModules: the order of the runs, the ai-triage rule and the context of each module' {
    BeforeEach {
        Reset-Work
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ VnetId = '/v' } }
        $script:Root = New-ModuleDir
        $script:Log = [System.Collections.Generic.List[string]]::new()
        # A module records its id and the ids of the results that it was given, then returns a complete result.
        $script:LogBody = '$Options[''log''].Add(''@@ID@@|'' + ((@($Context.PriorResults | ForEach-Object { $_.module.id })) -join '',''))'
    }

    It 'runs the modules in id order (ordinal, not the order of the culture), whatever the order of the profile, and returns them in that order' {
        # With the hyphen ignored, as a culture does, the order would be a1, ab, a-z; ordinally it is a-z, a1, ab.
        foreach ($id in @('a-z', 'a1', 'ab')) { Set-ModuleScript -Root $script:Root -Id $id -Body ($script:LogBody + "`n" + (Get-ResultBody -Id $id)) }
        $rows = @('ab', 'a-z', 'a1') | ForEach-Object { New-Row -Id $_ -Options ([ordered]@{ log = $script:Log }) }
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @($rows) -Context (New-RunContext)
        ($script:Log | ForEach-Object { $_.Split('|')[0] }) -join '|' | Should -BeExactly 'a-z|a1|ab'
        (@($run.results | ForEach-Object { $_.module.id }) -join '|') | Should -BeExactly 'a-z|a1|ab'
        (@($run.coverage.recommended) -join '|') | Should -BeExactly 'a-z|a1|ab'
    }

    It 'runs and returns the modules in ordinal id order also when the current culture sorts the ids another way: <Culture> puts <Note>' -ForEach @(
        @{ Culture = 'cs-CZ'; Note = 'ch after h'; Ids = @('d-a', 'ch-a'); Expected = 'ch-a|d-a' }
        @{ Culture = 'da-DK'; Note = 'aa after z'; Ids = @('b-a', 'aa-a'); Expected = 'aa-a|b-a' }
    ) {
        foreach ($id in $Ids) { Set-ModuleScript -Root $script:Root -Id $id -Body ($script:LogBody + "`n" + (Get-ResultBody -Id $id)) }
        $rows = @($Ids | ForEach-Object { New-Row -Id $_ -Options ([ordered]@{ log = $script:Log }) })
        $saved = [System.Globalization.CultureInfo]::CurrentCulture
        try {
            [System.Globalization.CultureInfo]::CurrentCulture = Get-TestCulture -Name $Culture
            $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile $rows -Context (New-RunContext)
        }
        finally { [System.Globalization.CultureInfo]::CurrentCulture = $saved }
        ($script:Log | ForEach-Object { $_.Split('|')[0] }) -join '|' | Should -BeExactly $Expected
        (@($run.results | ForEach-Object { $_.module.id }) -join '|') | Should -BeExactly $Expected
        (@($run.coverage.recommended) -join '|') | Should -BeExactly $Expected
    }

    It 'lists the diagnostics in id order, not in the order that the modules ran: an ai-triage module that fails runs last and is listed first' {
        Set-ModuleScript -Root $script:Root -Id 'a-triage' -Body 'throw ''the triage failed'''
        Set-ModuleScript -Root $script:Root -Id 'b-plain' -Body 'throw ''the module failed'''
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'b-plain'), (New-Row -Id 'a-triage' -Class 'ai-triage')) -Context (New-RunContext)
        (@($run.diagnostics | ForEach-Object { $_.id }) -join '|') | Should -BeExactly 'a-triage|b-plain'
        (@($run.results | ForEach-Object { $_.module.id }) -join '|') | Should -BeExactly 'a-triage|b-plain'
    }

    It 'lists the diagnostics in ordinal id order also when the current culture sorts the ids another way: <Culture> puts <Note>' -ForEach @(
        @{ Culture = 'cs-CZ'; Note = 'ch after h'; Ids = @('d-a', 'ch-a'); Expected = 'ch-a|d-a' }
        @{ Culture = 'da-DK'; Note = 'aa after z'; Ids = @('b-a', 'aa-a'); Expected = 'aa-a|b-a' }
    ) {
        foreach ($id in $Ids) { Set-ModuleScript -Root $script:Root -Id $id -Body 'throw ''the module failed''' }
        $rows = @($Ids | ForEach-Object { New-Row -Id $_ })
        $saved = [System.Globalization.CultureInfo]::CurrentCulture
        try {
            [System.Globalization.CultureInfo]::CurrentCulture = Get-TestCulture -Name $Culture
            $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile $rows -Context (New-RunContext)
        }
        finally { [System.Globalization.CultureInfo]::CurrentCulture = $saved }
        (@($run.diagnostics | ForEach-Object { $_.id }) -join '|') | Should -BeExactly $Expected
    }

    It 'does not count a not-applicable module as incomplete, and a required one that is not applicable does not block' {
        Set-ModuleScript -Root $script:Root -Id 'a-na' -Body (Get-ResultBody -Id 'a-na' -State 'not-applicable')
        Set-ModuleScript -Root $script:Root -Id 'b-ok' -Body (Get-ResultBody -Id 'b-ok')
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-na' -Mode gate -Required $true), (New-Row -Id 'b-ok')) -Context (New-RunContext)
        (@($run.coverage.recommended) -join '|') | Should -BeExactly 'a-na|b-ok'
        @($run.coverage.incomplete) | Should -HaveCount 0
        @($run.coverage.requiredIncomplete) | Should -HaveCount 0
        $run.gate.outcome | Should -BeExactly 'passed'
    }

    It 'runs the ai-triage modules last, in id order, and gives only them the results that ran; the results stay in id order' {
        foreach ($id in @('b-plain', 'm-plain', 'a-triage', 'z-triage')) { Set-ModuleScript -Root $script:Root -Id $id -Body ($script:LogBody + "`n" + (Get-ResultBody -Id $id)) }
        Set-ModuleScript -Root $script:Root -Id 'c-throws' -Body ($script:LogBody + "`nthrow 'a module that fails'")
        Set-ModuleScript -Root $script:Root -Id 'd-off' -Body ($script:LogBody + "`n" + (Get-ResultBody -Id 'd-off'))
        $options = [ordered]@{ log = $script:Log }
        $rows = @(
            (New-Row -Id 'z-triage' -Class 'ai-triage' -Options $options)
            (New-Row -Id 'm-plain' -Options $options)
            (New-Row -Id 'a-triage' -Class 'ai-triage' -Options $options)
            (New-Row -Id 'd-off' -Enabled $false -Recommended $true -Source 'manifest' -Options $options)
            (New-Row -Id 'c-throws' -Options $options)
            (New-Row -Id 'b-plain' -Options $options)
        )
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile $rows -Context (New-RunContext)
        @($script:Log) | Should -Be @('b-plain|', 'c-throws|', 'm-plain|', 'a-triage|b-plain,c-throws,m-plain', 'z-triage|b-plain,c-throws,m-plain,a-triage')
        (@($run.results | ForEach-Object { $_.module.id }) -join '|') | Should -BeExactly 'a-triage|b-plain|c-throws|d-off|m-plain|z-triage'
        $run.results[3].coverage.state | Should -BeExactly 'skipped'
    }

    It 'treats a row whose class is not ai-triage, or has no class, as an ordinary module (so it does not run last)' -ForEach @(
        @{ Class = '' }, @{ Class = 'protection-posture' }, @{ Class = 'AI-TRIAGE' }, @{ Class = 'ai-triage ' }
    ) {
        foreach ($id in @('a-first', 'b-second')) { Set-ModuleScript -Root $script:Root -Id $id -Body ($script:LogBody + "`n" + (Get-ResultBody -Id $id)) }
        $rows = @((New-Row -Id 'b-second' -Options ([ordered]@{ log = $script:Log })), (New-Row -Id 'a-first' -Class $Class -Options ([ordered]@{ log = $script:Log })))
        $null = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile $rows -Context (New-RunContext)
        @($script:Log) | Should -Be @('a-first|', 'b-second|')
    }

    It 'gives the modules a copy of the context: the caller''s context is unchanged, and a module''s change does not reach the next module' {
        Set-ModuleScript -Root $script:Root -Id 'a-mutates' -Body ('$Options[''log''].Add(''a-mutates|'' + $Context.Stage + ''|'' + ($null -ne $Context.PSObject.Properties[''Added'']))' + "`n" + '$Context.Stage = ''hacked''; $Context.PriorResults = @(''x''); $Context.DeadlineUtc = $null; Add-Member -InputObject $Context -NotePropertyName ''Added'' -NotePropertyValue 1' + "`n" + (Get-ResultBody -Id 'a-mutates'))
        Set-ModuleScript -Root $script:Root -Id 'b-sees' -Body ('$Options[''log''].Add(''b-sees|'' + $Context.Stage + ''|'' + ($null -ne $Context.PSObject.Properties[''Added'']) + ''|'' + @($Context.PriorResults).Count + ''|'' + ($null -ne $Context.DeadlineUtc))' + "`n" + (Get-ResultBody -Id 'b-sees'))
        $options = [ordered]@{ log = $script:Log }
        $context = New-RunContext
        $null = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mutates' -Options $options), (New-Row -Id 'b-sees' -Options $options)) -Context $context
        @($script:Log) | Should -Be @('a-mutates|protect|False', 'b-sees|protect|False|0|True')
        $context.Stage | Should -BeExactly 'protect'
        $context.DeadlineUtc | Should -BeNullOrEmpty
        @($context.PriorResults).Count | Should -Be 0
        $context.PSObject.Properties['Added'] | Should -BeNullOrEmpty
    }

    It 'hands every module its own deadline: the start of the module plus 15 minutes by default' {
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -Body ('$Options[''log''].Add($Context.DeadlineUtc.ToString(''o''))' + "`n" + (Get-ResultBody -Id 'a-mod'))
        $before = [datetime]::UtcNow
        $null = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mod' -Options ([ordered]@{ log = $script:Log }))) -Context (New-RunContext)
        $after = [datetime]::UtcNow
        $seen = [datetime]::Parse($script:Log[0], [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        $seen.Kind | Should -Be ([System.DateTimeKind]::Utc)
        $seen | Should -BeGreaterOrEqual $before.AddMinutes(15)
        $seen | Should -BeLessOrEqual $after.AddMinutes(15)
    }

    It 'hands a module a deadline of its own timeoutMinutes: <Minutes>' -ForEach @(
        @{ Minutes = 1 }, @{ Minutes = 2 }, @{ Minutes = 240 }, @{ Minutes = 1440 }, @{ Minutes = 2.5 }
    ) {
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -Body ('$Options[''log''].Add($Context.DeadlineUtc.ToString(''o''))' + "`n" + (Get-ResultBody -Id 'a-mod'))
        $before = [datetime]::UtcNow
        $null = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mod' -Options ([ordered]@{ log = $script:Log; timeoutMinutes = $Minutes }))) -Context (New-RunContext)
        $after = [datetime]::UtcNow
        $seen = [datetime]::Parse($script:Log[0], [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        $seen | Should -BeGreaterOrEqual $before.AddMinutes($Minutes)
        $seen | Should -BeLessOrEqual $after.AddMinutes($Minutes)
    }

    It 'keeps the 15 minutes when timeoutMinutes is <Label>' -ForEach $script:TimeoutFallbackCase {
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -Body ('$Options[''log''].Add($Context.DeadlineUtc.ToString(''o''))' + "`n" + (Get-ResultBody -Id 'a-mod'))
        $before = [datetime]::UtcNow
        $null = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mod' -Options ([ordered]@{ log = $script:Log; timeoutMinutes = $Value }))) -Context (New-RunContext)
        $after = [datetime]::UtcNow
        $seen = [datetime]::Parse($script:Log[0], [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        $seen | Should -BeGreaterOrEqual $before.AddMinutes(15)
        $seen | Should -BeLessOrEqual $after.AddMinutes(15)
    }

    It 'hands a module the deadline of the context when that is earlier, and its own when the context''s is later' {
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -Body ('$Options[''log''].Add($Context.DeadlineUtc.ToString(''o''))' + "`n" + (Get-ResultBody -Id 'a-mod'))
        $earlier = [datetime]::UtcNow.AddMinutes(3)
        $null = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mod' -Options ([ordered]@{ log = $script:Log }))) -Context (New-RunContext -DeadlineUtc $earlier)
        [datetime]::Parse($script:Log[0], [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind) | Should -Be $earlier
        $script:Log.Clear()
        $later = [datetime]::UtcNow.AddHours(3)
        $before = [datetime]::UtcNow
        $null = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mod' -Options ([ordered]@{ log = $script:Log }))) -Context (New-RunContext -DeadlineUtc $later)
        $seen = [datetime]::Parse($script:Log[0], [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        $seen | Should -BeLessOrEqual ([datetime]::UtcNow.AddMinutes(15))
        $seen | Should -BeGreaterOrEqual $before.AddMinutes(15)
    }

    It 'gives each module the deadline of its own start, so a later module gets a later deadline' {
        foreach ($id in @('a-first', 'b-second')) { Set-ModuleScript -Root $script:Root -Id $id -Body ('Start-Sleep -Milliseconds 300' + "`n" + '$Options[''log''].Add($Context.DeadlineUtc.ToString(''o''))' + "`n" + (Get-ResultBody -Id $id)) }
        $options = [ordered]@{ log = $script:Log }
        $null = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-first' -Options $options), (New-Row -Id 'b-second' -Options $options)) -Context (New-RunContext)
        $first = [datetime]::Parse($script:Log[0], [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        $second = [datetime]::Parse($script:Log[1], [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
        ($second - $first).TotalMilliseconds | Should -BeGreaterOrEqual 250
    }

    It 'keeps a result that comes back after the deadline: the deadline is cooperative and the time is not checked when a module returns' {
        Set-ModuleScript -Root $script:Root -Id 'a-late' -Body ('Start-Sleep -Seconds 2' + "`n" + (Get-ResultBody -Id 'a-late'))
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-late')) -Context (New-RunContext -DeadlineUtc ([datetime]::UtcNow.AddSeconds(1)))
        $run.results[0].coverage.state | Should -BeExactly 'complete'
        @($run.diagnostics).Count | Should -Be 0
    }
}

Describe 'Invoke-StageModules: disabled rows, missing scripts and the preflight' {
    BeforeEach {
        Reset-Work
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ VnetId = '/v' } }
        $script:Root = New-ModuleDir
        $script:Marker = Join-Path $script:Work 'ran.txt'
        $script:MarkerBody = "[System.IO.File]::WriteAllText('$script:Marker', 'ran')"
    }

    It 'does not run a disabled module and gives it no result when the descriptor does not recommend it, whatever the source: <Source>' -ForEach @(
        @{ Source = 'default' }, @{ Source = 'manifest' }, @{ Source = 'profile' }, @{ Source = 'blueprint' }
    ) {
        Set-ModuleScript -Root $script:Root -Id 'a-off' -Body ($script:MarkerBody + "`n" + (Get-ResultBody -Id 'a-off'))
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-off' -Enabled $false -Recommended $false -Mode gate -Required $true -Source $Source)) -Context (New-RunContext)
        @($run.results).Count | Should -Be 0
        @($run.coverage.recommended).Count | Should -Be 0
        @($run.coverage.incomplete).Count | Should -Be 0
        @($run.coverage.requiredIncomplete).Count | Should -Be 0
        $run.gate.outcome | Should -BeExactly 'passed'
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
        @(Get-TreeListing -Path (Join-Path $script:Work 'run-artifacts')) | Should -HaveCount 0
    }

    It 'gives a skipped result for the reason disabled to a module that is recommended and switched off, whatever the source: <Source>, and does not run it' -ForEach @(
        @{ Source = 'default' }, @{ Source = 'manifest' }, @{ Source = 'profile' }, @{ Source = 'blueprint' }
    ) {
        Set-ModuleScript -Root $script:Root -Id 'a-off' -Body ($script:MarkerBody + "`n" + (Get-ResultBody -Id 'a-off'))
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-off' -Enabled $false -Recommended $true -Mode gate -Required $true -Source $Source)) -Context (New-RunContext)
        @($run.results).Count | Should -Be 1
        $run.results[0].coverage.state | Should -BeExactly 'skipped'
        $run.results[0].coverage.reason | Should -BeExactly 'disabled'
        $run.results[0].mode | Should -BeExactly 'gate'
        $run.results[0].required | Should -BeTrue
        (Test-StageModuleResult -Result $run.results[0]).Valid | Should -BeTrue
        (@($run.coverage.recommended) -join '|') | Should -BeExactly 'a-off'
        (@($run.coverage.incomplete) -join '|') | Should -BeExactly 'a-off'
        (@($run.coverage.requiredIncomplete) -join '|') | Should -BeExactly 'a-off'
        $run.gate.outcome | Should -BeExactly 'failed'
        (@($run.gate.reasons) -join '|') | Should -BeExactly 'required-incomplete:a-off'
        @($run.diagnostics).Count | Should -Be 0
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
    }

    It 'does not let a switched-off module that is advisory fail the gate, and still counts it as incomplete' {
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-off' -Enabled $false -Recommended $true -Mode advisory -Required $false -Source 'manifest')) -Context (New-RunContext)
        $run.gate.outcome | Should -BeExactly 'passed'
        (@($run.coverage.incomplete) -join '|') | Should -BeExactly 'a-off'
        @($run.coverage.requiredIncomplete).Count | Should -Be 0
    }

    It 'treats a missing script as unavailable(not-implemented) with a diagnostic, and the other modules still run' {
        Set-ModuleScript -Root $script:Root -Id 'b-here' -Body (Get-ResultBody -Id 'b-here')
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-missing' -Mode gate -Required $true), (New-Row -Id 'b-here')) -Context (New-RunContext)
        $run.results[0].module.id | Should -BeExactly 'a-missing'
        $run.results[0].coverage.state | Should -BeExactly 'unavailable'
        $run.results[0].coverage.reason | Should -BeExactly 'not-implemented'
        $run.results[1].coverage.state | Should -BeExactly 'complete'
        @($run.diagnostics).Count | Should -Be 1
        $run.diagnostics[0].id | Should -BeExactly 'a-missing'
        $run.diagnostics[0].reason | Should -BeExactly 'not-implemented'
        $run.gate.outcome | Should -BeExactly 'failed'
        (@($run.gate.reasons) -join '|') | Should -BeExactly 'required-incomplete:a-missing'
    }

    It 'treats a module root that does not exist, and a script that is a folder, as not implemented' {
        $missing = Join-Path $TestDrive 'no-such-folder'
        $run = Invoke-StageModules -Stage protect -ModuleRoot $missing -Profile @((New-Row -Id 'a-mod')) -Context (New-RunContext)
        $run.results[0].coverage.reason | Should -BeExactly 'not-implemented'
        $null = New-Item -ItemType Directory -Path (Join-Path $script:Root 'b-folder.ps1') -Force
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'b-folder')) -Context (New-RunContext)
        $run.results[0].coverage.reason | Should -BeExactly 'not-implemented'
    }

    It 'resolves a relative module root against the current location' {
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -Body (Get-ResultBody -Id 'a-mod')
        Push-Location -LiteralPath $script:Work
        try { $run = Invoke-StageModules -Stage protect -ModuleRoot (Split-Path -Leaf $script:Root) -Profile @((New-Row -Id 'a-mod')) -Context (New-RunContext) }
        finally { Pop-Location }
        $run.results[0].coverage.state | Should -BeExactly 'complete'
    }

    It 'turns a failed preflight into an unavailable result whose reason is the id of the first row that is not ok, and never runs the body' {
        $preflight = 'return @([pscustomobject]@{ id = ''prereq-a''; ok = $true; kind = ''tool''; message = ''ready'' }, [pscustomobject]@{ id = ''target-vnet''; ok = $false; kind = ''customer-config''; message = ''no network'' }, [pscustomobject]@{ id = ''later-check''; ok = $false; kind = ''tool''; message = ''x'' })'
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -PreflightBody $preflight -Body ($script:MarkerBody + "`n" + (Get-ResultBody -Id 'a-mod'))
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mod' -Mode gate -Required $true)) -Context (New-RunContext)
        $run.results[0].coverage.state | Should -BeExactly 'unavailable'
        $run.results[0].coverage.reason | Should -BeExactly 'target-vnet'
        (Test-StageModuleResult -Result $run.results[0]).Valid | Should -BeTrue
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
        @($run.diagnostics).Count | Should -Be 0
        $run.gate.outcome | Should -BeExactly 'failed'
    }

    It 'runs the body when every preflight row is ok, and when the preflight returns no row' -ForEach @(
        @{ Preflight = 'return @([pscustomobject]@{ id = ''a-check''; ok = $true; kind = ''tool''; message = ''ready'' }, [pscustomobject]@{ id = ''b-check''; ok = $true; kind = ''tool''; message = ''ready'' })' }
        @{ Preflight = 'return @()' }
    ) {
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -PreflightBody $Preflight -Body ($script:MarkerBody + "`n" + (Get-ResultBody -Id 'a-mod'))
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mod')) -Context (New-RunContext)
        $run.results[0].coverage.state | Should -BeExactly 'complete'
        Test-Path -LiteralPath $script:Marker | Should -BeTrue
    }

    It 'turns a preflight row that is no row into unavailable(engine-error): <Label>' -ForEach @(
        @{ Label = 'ok as text'; Preflight = 'return @([pscustomobject]@{ id = ''a-check''; ok = ''true''; kind = ''tool''; message = ''x'' })' }
        @{ Label = 'a failing row with no id'; Preflight = 'return @([pscustomobject]@{ ok = $false; kind = ''tool''; message = ''x'' })' }
        @{ Label = 'a failing row whose id is no token'; Preflight = 'return @([pscustomobject]@{ id = ''Not A Token''; ok = $false; kind = ''tool''; message = ''x'' })' }
        @{ Label = 'a failing row whose id is a number'; Preflight = 'return @([pscustomobject]@{ id = 5; ok = $false; kind = ''tool''; message = ''x'' })' }
        @{ Label = 'a row with no ok member'; Preflight = 'return @([pscustomobject]@{ id = ''a-check''; kind = ''tool''; message = ''x'' })' }
        @{ Label = 'a string'; Preflight = 'return @(''ready'')' }
        @{ Label = 'null'; Preflight = 'return $null' }
    ) {
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -PreflightBody $Preflight -Body ($script:MarkerBody + "`n" + (Get-ResultBody -Id 'a-mod'))
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mod')) -Context (New-RunContext)
        $run.results[0].coverage.reason | Should -BeExactly 'engine-error'
        $run.diagnostics[0].message | Should -Match 'preflight'
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
    }

    It 'turns a throw in the preflight into unavailable(engine-error) and a ScanDeadlineExceeded into unavailable(timeout)' {
        Set-ModuleScript -Root $script:Root -Id 'a-throws' -PreflightBody 'throw ''the preflight failed''' -Body ($script:MarkerBody + "`n" + (Get-ResultBody -Id 'a-throws'))
        Set-ModuleScript -Root $script:Root -Id 'b-late' -PreflightBody 'throw [ScanDeadlineExceeded]::new(''late'')' -Body ($script:MarkerBody + "`n" + (Get-ResultBody -Id 'b-late'))
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-throws'), (New-Row -Id 'b-late')) -Context (New-RunContext)
        $run.results[0].coverage.reason | Should -BeExactly 'engine-error'
        $run.results[1].coverage.reason | Should -BeExactly 'timeout'
        $run.diagnostics[0].message | Should -Match 'the preflight failed'
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
    }

    It 'calls the preflight once and the body once, in that order, with the context copy and the options as a hashtable' {
        $log = [System.Collections.Generic.List[string]]::new()
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -PreflightBody ('$Options[''log''].Add(''preflight|'' + $Options.GetType().Name + ''|'' + @($Context.PriorResults).Count)' + "`n" + 'return @([pscustomobject]@{ id = ''p''; ok = $true; kind = ''tool''; message = ''x'' })') -Body ('$Options[''log''].Add(''body|'' + $Options.GetType().Name)' + "`n" + (Get-ResultBody -Id 'a-mod'))
        $null = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mod' -Options ([ordered]@{ log = $log }))) -Context (New-RunContext)
        @($log) | Should -Be @('preflight|Hashtable|0', 'body|Hashtable')
    }
}

Describe 'Invoke-StageModules: recommended and weight, read as the scan foundation reads them' {
    BeforeAll {
        Import-Module (Join-Path $script:LibRoot 'StageProfile.psm1')
        $script:MockCatalogRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-modules' 'catalog'
        $script:MockModuleRoot = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'mock-modules'
        $script:ProfileFixtureCatalog = Join-Path $script:RepoRoot 'tests' 'stage-framework' 'fixtures' 'stage-profile' 'catalog'
    }

    BeforeEach {
        Reset-Work
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ VnetId = '/v' } }
        $script:Root = New-ModuleDir
        $script:Marker = Join-Path $script:Work 'ran.txt'
    }

    It 'reads a row that names neither recommended nor weight as not recommended with weight 1: <Form>' -ForEach @(@{ Form = 'a hashtable' }, @{ Form = 'an object' }) {
        Set-ModuleScript -Root $script:Root -Id 'a-partial' -Body (Get-ResultBody -Id 'a-partial' -State partial)
        Set-ModuleScript -Root $script:Root -Id 'b-off' -Body ("[System.IO.File]::WriteAllText('$script:Marker', 'ran')`n" + (Get-ResultBody -Id 'b-off'))
        $rows = if ($Form -ceq 'a hashtable') {
            @(@{ id = 'a-partial'; enabled = $true; mode = 'gate'; required = $true }, @{ id = 'b-off'; enabled = $false; mode = 'gate'; required = $true })
        }
        else {
            @([pscustomobject]@{ id = 'a-partial'; enabled = $true; mode = 'gate'; required = $true }, [pscustomobject]@{ id = 'b-off'; enabled = $false; mode = 'gate'; required = $true })
        }
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile $rows -Context (New-RunContext)
        (@($run.results | ForEach-Object { $_.module.id }) -join '|') | Should -BeExactly 'a-partial' -Because 'a switched-off row that names no recommended member is not recommended, so it has no result'
        @($run.coverage.recommended) | Should -HaveCount 0
        (@($run.coverage.incomplete) -join '|') | Should -BeExactly 'a-partial' -Because 'the row is enabled and counts with the weight 1'
        (@($run.coverage.requiredIncomplete) -join '|') | Should -BeExactly 'a-partial'
        $run.gate.outcome | Should -BeExactly 'failed'
        (@($run.gate.reasons) -join '|') | Should -BeExactly 'required-incomplete:a-partial'
        Test-Path -LiteralPath $script:Marker | Should -BeFalse
    }

    It 'puts a module in coverage.incomplete only when it has a result, is recommended or enabled, has a weight above 0 and is neither complete nor not-applicable: <Label>' -ForEach $script:IncompleteCase {
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -Body (Get-ResultBody -Id 'a-mod' -State $State)
        $row = New-Row -Id 'a-mod' -Enabled $Enabled -Recommended $Recommended
        if ($HasWeight) { $row.weight = $Weight } else { $row.PSObject.Properties.Remove('weight') }
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @($row) -Context (New-RunContext)
        @($run.results) | Should -HaveCount 1
        (@($run.coverage.incomplete) -join '|') | Should -BeExactly $(if ($Listed) { 'a-mod' } else { '' })
        (@($run.coverage.recommended) -join '|') | Should -BeExactly $(if ($Recommended) { 'a-mod' } else { '' })
    }

    It 'lists in coverage.recommended every row that is recommended, whether it ran or not, and no other, in id order' {
        foreach ($id in @('b-on-rec', 'd-on-plain')) { Set-ModuleScript -Root $script:Root -Id $id -Body (Get-ResultBody -Id $id) }
        $rows = @(
            (New-Row -Id 'e-off-rec' -Enabled $false -Recommended $true)
            (New-Row -Id 'd-on-plain' -Enabled $true -Recommended $false)
            (New-Row -Id 'a-off-plain' -Enabled $false -Recommended $false)
            (New-Row -Id 'b-on-rec' -Enabled $true -Recommended $true)
        )
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile $rows -Context (New-RunContext)
        (@($run.coverage.recommended) -join '|') | Should -BeExactly 'b-on-rec|e-off-rec'
        (@($run.results | ForEach-Object { $_.module.id + ':' + $_.coverage.state }) -join '|') | Should -BeExactly 'b-on-rec:complete|d-on-plain:complete|e-off-rec:skipped' -Because 'the switched-off module that is not recommended has no result'
    }

    It 'never lets the weight decide blocking: a required gate module of weight 0 blocks as one of weight 3, and a not-applicable one of weight 0 does not' {
        Set-ModuleScript -Root $script:Root -Id 'a-w3' -Body (Get-ResultBody -Id 'a-w3' -State partial)
        Set-ModuleScript -Root $script:Root -Id 'b-w0' -Body (Get-ResultBody -Id 'b-w0' -State unavailable)
        Set-ModuleScript -Root $script:Root -Id 'c-w0-na' -Body (Get-ResultBody -Id 'c-w0-na' -State not-applicable)
        Set-ModuleScript -Root $script:Root -Id 'd-w0-ok' -Body (Get-ResultBody -Id 'd-w0-ok')
        $rows = @(
            (New-Row -Id 'a-w3' -Mode gate -Required $true -Weight 3)
            (New-Row -Id 'b-w0' -Mode gate -Required $true -Weight 0)
            (New-Row -Id 'c-w0-na' -Mode gate -Required $true -Weight 0)
            (New-Row -Id 'd-w0-ok' -Mode gate -Required $true -Weight 0)
        )
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile $rows -Context (New-RunContext)
        $run.gate.outcome | Should -BeExactly 'failed'
        (@($run.gate.reasons) -join '|') | Should -BeExactly 'required-incomplete:a-w3|required-incomplete:b-w0'
        (@($run.coverage.requiredIncomplete) -join '|') | Should -BeExactly 'a-w3|b-w0' -Because 'requiredIncomplete holds the ids of the reasons, so it can name a module that is outside the denominator of the score'
        (@($run.coverage.incomplete) -join '|') | Should -BeExactly 'a-w3' -Because 'a module of weight 0 is never in incomplete'
    }

    It 'lists every id list of the coverage in id order whatever the run order is: an ai-triage module that sorts first runs last' {
        foreach ($id in @('a-triage', 'b-off', 'c-plain')) { Set-ModuleScript -Root $script:Root -Id $id -Body (Get-ResultBody -Id $id -State partial) }
        $rows = @(
            (New-Row -Id 'c-plain')
            (New-Row -Id 'a-triage' -Class 'ai-triage')
            (New-Row -Id 'b-off' -Enabled $false -Recommended $true)
        )
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile $rows -Context (New-RunContext)
        (@($run.coverage.recommended) -join '|') | Should -BeExactly 'a-triage|b-off|c-plain'
        (@($run.coverage.incomplete) -join '|') | Should -BeExactly 'a-triage|b-off|c-plain'
    }

    It 'reads the two members from the rows of Resolve-StageProfile: a manifest that switches off a recommended module leaves a skipped result, and a weight of 0 keeps the modules out of incomplete' {
        $manifest = [pscustomobject]@{ spec = [pscustomobject]@{ modules = [pscustomobject]@{ 'mock-partial' = [pscustomobject]@{ enabled = $false } } } }
        $rows = @(Resolve-StageProfile -Manifest $manifest -CellType validation-twin -Stage protect -CatalogRoot $script:MockCatalogRoot)
        $partial = $rows | Where-Object { $_.id -ceq 'mock-partial' }
        $partial.enabled | Should -BeFalse
        $partial.recommended | Should -BeTrue
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:MockModuleRoot -Profile $rows -Context (New-RunContext)
        (@($run.results | ForEach-Object { $_.module.id + ':' + $_.coverage.state }) -join '|') | Should -BeExactly 'mock-complete:complete|mock-high-finding:complete|mock-partial:skipped|mock-slow:unavailable|mock-throws:unavailable|mock-unavailable:unavailable'
        ($run.results | Where-Object { $_.module.id -ceq 'mock-partial' }).coverage.reason | Should -BeExactly 'disabled'
        (@($run.coverage.recommended) -join '|') | Should -BeExactly 'mock-complete|mock-high-finding|mock-partial|mock-slow|mock-throws|mock-unavailable'
        @($run.coverage.incomplete) | Should -HaveCount 0 -Because 'the mock descriptors have the weight 0'
    }

    It 'reads recommended false from the rows of Resolve-StageProfile for a module that the descriptor leaves off for the CELL type and a manifest switches on' {
        Set-ModuleScript -Root $script:Root -Id 'example-integrity-check' -Body (Get-ResultBody -Id 'example-integrity-check' -State partial)
        $plain = @(Resolve-StageProfile -Manifest ([pscustomobject]@{}) -CellType forensic -Stage integrity -CatalogRoot $script:ProfileFixtureCatalog)
        $off = Invoke-StageModules -Stage integrity -ModuleRoot $script:Root -Profile $plain -Context (New-RunContext -Stage integrity)
        @($off.results) | Should -HaveCount 0
        @($off.coverage.recommended) | Should -HaveCount 0
        $manifest = [pscustomobject]@{ spec = [pscustomobject]@{ modules = [pscustomobject]@{ 'example-integrity-check' = [pscustomobject]@{ enabled = $true } } } }
        $rows = @(Resolve-StageProfile -Manifest $manifest -CellType forensic -Stage integrity -CatalogRoot $script:ProfileFixtureCatalog)
        $rows[0].enabled | Should -BeTrue
        $rows[0].recommended | Should -BeFalse
        $on = Invoke-StageModules -Stage integrity -ModuleRoot $script:Root -Profile $rows -Context (New-RunContext -Stage integrity)
        (@($on.results | ForEach-Object { $_.coverage.state }) -join '|') | Should -BeExactly 'partial'
        @($on.coverage.recommended) | Should -HaveCount 0
        (@($on.coverage.incomplete) -join '|') | Should -BeExactly 'example-integrity-check' -Because 'the module is enabled and its weight is 2'
    }
}

Describe 'Invoke-StageModules: what a module can do wrong' {
    BeforeEach {
        Reset-Work
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ VnetId = '/v' } }
        $script:Root = New-ModuleDir
    }

    It 'writes a date that a module left in its result as a datetime in UTC text, whatever the zone of the datetime' {
        $body = (Get-ResultBody -Id 'a-dates').Replace('New-StageModuleResult', '$result = New-StageModuleResult') + "`n" + '$result.startedAt = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Local)' + "`n" + '$result'
        Set-ModuleScript -Root $script:Root -Id 'a-dates' -Body $body
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-dates')) -Context (New-RunContext)
        $local = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Local)
        $run.results[0].startedAt | Should -BeExactly $local.ToUniversalTime().ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
        $run.results[0].startedAt | Should -Match 'Z\z'
    }

    It 'turns a throw into unavailable(engine-error) with a diagnostic, and the other modules still run' {
        Set-ModuleScript -Root $script:Root -Id 'a-throws' -Body 'throw ''the module failed'''
        Set-ModuleScript -Root $script:Root -Id 'b-ok' -Body (Get-ResultBody -Id 'b-ok')
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'b-ok'), (New-Row -Id 'a-throws' -Mode gate -Required $true)) -Context (New-RunContext)
        $run.results[0].module.id | Should -BeExactly 'a-throws'
        $run.results[0].coverage.state | Should -BeExactly 'unavailable'
        $run.results[0].coverage.reason | Should -BeExactly 'engine-error'
        $run.results[0].module.version | Should -BeExactly '0.0.0'
        (Test-StageModuleResult -Result $run.results[0]).Valid | Should -BeTrue
        $run.results[1].coverage.state | Should -BeExactly 'complete'
        @($run.diagnostics).Count | Should -Be 1
        $run.diagnostics[0].id | Should -BeExactly 'a-throws'
        $run.diagnostics[0].reason | Should -BeExactly 'engine-error'
        $run.diagnostics[0].message | Should -Match 'the module failed'
        ($run.diagnostics[0].PSObject.Properties.Name -join '|') | Should -BeExactly 'id|reason|message'
        $run.gate.outcome | Should -BeExactly 'failed'
    }

    It 'turns a ScanDeadlineExceeded of the body into unavailable(timeout)' {
        Set-ModuleScript -Root $script:Root -Id 'a-late' -Body 'throw [ScanDeadlineExceeded]::new(''the deadline passed'')'
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-late')) -Context (New-RunContext)
        $run.results[0].coverage.reason | Should -BeExactly 'timeout'
        $run.diagnostics[0].reason | Should -BeExactly 'timeout'
    }

    It 'replaces <Label> with unavailable(engine-error) and says so in the diagnostic' -ForEach $script:BadOutputCase {
        $case = $_
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -Body $case.Body
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mod' -Mode gate -Required $true)) -Context (New-RunContext)
        $run.results[0].module.id | Should -BeExactly 'a-mod'
        $run.results[0].coverage.state | Should -BeExactly 'unavailable'
        $run.results[0].coverage.reason | Should -BeExactly 'engine-error'
        $run.diagnostics[0].reason | Should -BeExactly 'engine-error'
        $run.diagnostics[0].message | Should -Match ([regex]::Escape($case.Says))
        $run.gate.outcome | Should -BeExactly 'failed'
    }

    It 'refuses a finding above info from an ai-triage module, and keeps the info finding' {
        Set-ModuleScript -Root $script:Root -Id 'a-bad-triage' -Body (Get-ResultBody -Id 'a-bad-triage' -Finding 'high')
        Set-ModuleScript -Root $script:Root -Id 'b-good-triage' -Body 'New-StageModuleResult -Stage $Context.Stage -ModuleId ''@@ID@@'' -CoverageState complete -Scope @{ unit = ''restored-ref''; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } -Finding @(@{ id = ''f1''; severity = ''info''; category = ''advisory''; title = ''t'' })'
        $rows = @((New-Row -Id 'a-bad-triage' -Class 'ai-triage'), (New-Row -Id 'b-good-triage' -Class 'ai-triage'))
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile $rows -Context (New-RunContext)
        $run.results[0].coverage.reason | Should -BeExactly 'engine-error'
        $run.diagnostics[0].message | Should -Match 'ai-triage module never reports a finding above info'
        $run.results[1].coverage.state | Should -BeExactly 'complete'
        $run.results[1].findings[0].category | Should -BeExactly 'advisory'
    }

    It 'stamps mode and required from the row, not from the module' -ForEach @(
        @{ Mode = 'gate'; Required = $true }, @{ Mode = 'gate'; Required = $false }, @{ Mode = 'advisory'; Required = $true }, @{ Mode = 'advisory'; Required = $false }
    ) {
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -Body ((Get-ResultBody -Id 'a-mod').Replace('-ModuleId', '-Mode ' + $(if ($Mode -ceq 'gate') { 'advisory' } else { 'gate' }) + ' -Required $' + $(if ($Required) { 'false' } else { 'true' }) + ' -ModuleId'))
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mod' -Mode $Mode -Required $Required)) -Context (New-RunContext)
        $run.results[0].mode | Should -BeExactly $Mode
        $run.results[0].required | Should -Be $Required
        (Test-StageModuleResult -Result $run.results[0]).Valid | Should -BeTrue
    }

    It 'keeps a result whose times are dates as text in UTC with seven fractional digits' {
        $body = '$r = ' + (Get-ResultBody -Id 'a-mod') + "`n" + '$r.startedAt = [datetime]::new(2026, 11, 4, 10, 0, 0, [System.DateTimeKind]::Utc); $r.completedAt = [datetimeoffset]::new(2026, 11, 4, 12, 0, 5, [timespan]::FromHours(1)); $r.durationMs = 3605000' + "`n" + '$r'
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -Body $body
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mod')) -Context (New-RunContext)
        $run.results[0].coverage.state | Should -BeExactly 'complete'
        $run.results[0].startedAt | Should -BeExactly '2026-11-04T10:00:00.0000000Z'
        $run.results[0].completedAt | Should -BeExactly '2026-11-04T11:00:05.0000000Z'
    }

    It 'redacts the text of an exception in the diagnostic and keeps it out of the result' {
        $secret = 'Authorization: Bearer abcdef.ghijkl.mnopqr and password=hunter2 and sig=SECRETSIG'
        Set-ModuleScript -Root $script:Root -Id 'a-leaks' -Body "throw '$secret'"
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-leaks')) -Context (New-RunContext)
        $run.diagnostics[0].message | Should -Not -Match 'hunter2'
        $run.diagnostics[0].message | Should -Not -Match 'SECRETSIG'
        $run.diagnostics[0].message | Should -Not -Match 'abcdef\.ghijkl'
        $run.diagnostics[0].message | Should -Match '<redacted>'
        (ConvertTo-Json -InputObject $run.results -Depth 20) | Should -Not -Match 'hunter2|SECRETSIG|abcdef'
        (Get-ChildItem -LiteralPath (Join-Path $script:Work 'run-artifacts') -Recurse -File | ForEach-Object { Get-Content -LiteralPath $_.FullName -Raw }) -join '' | Should -Not -Match 'hunter2|SECRETSIG|abcdef'
    }

    It 'does not let a module that returns a result of its own module id twice or a result for a later module through' {
        Set-ModuleScript -Root $script:Root -Id 'a-mod' -Body (Get-ResultBody -Id 'b-other')
        Set-ModuleScript -Root $script:Root -Id 'b-other' -Body (Get-ResultBody -Id 'b-other')
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-mod'), (New-Row -Id 'b-other')) -Context (New-RunContext)
        $run.results[0].coverage.reason | Should -BeExactly 'engine-error'
        $run.results[1].coverage.state | Should -BeExactly 'complete'
    }

    It 'takes a scan result of schemaVersion 1.0 for the stage scan, as a native result of that stage, and refuses a native one of another stage' {
        $legacy = 'New-ScanEngineResult -EngineId ''@@ID@@'' -EngineVersion ''1'' -Mode advisory -Required $false -StartedAt ([datetime]::UtcNow) -CompletedAt ([datetime]::UtcNow) -CoverageState complete -Scope @{ unit = ''files''; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 } -Finding @((New-ScanFinding -Id ''f1'' -Severity high -Category malware -Title ''t''))'
        Set-ModuleScript -Root $script:Root -Id 'a-legacy' -Body $legacy
        Set-ModuleScript -Root $script:Root -Id 'b-native' -Body 'New-StageModuleResult -Stage $Context.Stage -ModuleId ''@@ID@@'' -CoverageState complete -Scope @{ unit = ''files''; total = 1; inspected = 1; skipped = 0; timedOut = 0; failed = 0 }'
        $context = New-RunContext -Stage scan
        $run = Invoke-StageModules -Stage scan -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-legacy' -Stage scan -Mode gate -Required $true), (New-Row -Id 'b-native' -Stage scan)) -Context $context
        $run.results[0].schemaVersion | Should -BeExactly '2.0'
        $run.results[0].stage | Should -BeExactly 'scan'
        $run.results[0].module.id | Should -BeExactly 'a-legacy'
        $run.results[0].coverage.state | Should -BeExactly 'complete'
        $run.results[0].findings[0].severity | Should -BeExactly 'high'
        (Test-StageModuleResult -Result $run.results[0]).Valid | Should -BeTrue
        $run.results[1].schemaVersion | Should -BeExactly '2.0'
        $run.gate.outcome | Should -BeExactly 'failed'
        (@($run.gate.reasons) -join '|') | Should -BeExactly 'gate-finding:a-legacy'
    }
}

Describe 'Invoke-StageModules: the artifacts' {
    BeforeEach {
        Reset-Work
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ VnetId = '/v' } }
        $script:Root = New-ModuleDir
        $script:Artifacts = Join-Path $script:Work 'art'
    }

    It 'writes each result to stage-modules/protect/the id of the module.json under the artifacts folder and nothing anywhere else' {
        Set-ModuleScript -Root $script:Root -Id 'a-ok' -Body (Get-ResultBody -Id 'a-ok')
        Set-ModuleScript -Root $script:Root -Id 'b-throws' -Body 'throw ''x'''
        $rows = @((New-Row -Id 'a-ok'), (New-Row -Id 'b-throws'), (New-Row -Id 'c-off' -Enabled $false -Recommended $true -Source 'manifest'), (New-Row -Id 'd-default-off' -Enabled $false -Recommended $false), (New-Row -Id 'e-missing'))
        $before = @(Get-TreeListing -Path $script:Work)
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile $rows -Context (New-RunContext -ArtifactsDir $script:Artifacts)
        $folder = Join-Path $script:Artifacts 'stage-modules' 'protect'
        (@(Get-ChildItem -LiteralPath $folder -File | ForEach-Object { $_.Name } | Sort-Object) -join '|') | Should -BeExactly 'a-ok.json|b-throws.json|c-off.json|e-missing.json'
        $new = @(Get-TreeListing -Path $script:Work | Where-Object { $_ -notin $before })
        @($new | Where-Object { -not $_.StartsWith($script:Artifacts, [System.StringComparison]::Ordinal) }) | Should -HaveCount 0 -Because 'nothing is written outside the artifacts folder'
        foreach ($result in $run.results) {
            $written = Get-Content -LiteralPath (Join-Path $folder "$($result.module.id).json") -Raw | ConvertFrom-Json
            $written.module.id | Should -BeExactly $result.module.id
            $written.coverage.state | Should -BeExactly $result.coverage.state
            $written.schemaVersion | Should -BeExactly '2.0'
        }
        $bytes = [System.IO.File]::ReadAllBytes((Join-Path $folder 'a-ok.json'))
        ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse -Because 'the file is UTF-8 without a byte order mark'
    }

    It 'writes the artifacts of the stage that was run' {
        Set-ModuleScript -Root $script:Root -Id 'a-ok' -Body (Get-ResultBody -Id 'a-ok')
        $context = New-RunContext -Stage score -ArtifactsDir $script:Artifacts
        $null = Invoke-StageModules -Stage score -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-ok' -Stage score)) -Context $context
        Test-Path -LiteralPath (Join-Path $script:Artifacts 'stage-modules' 'score' 'a-ok.json') | Should -BeTrue
    }

    It 'still returns the results, with a diagnostic for each file, when the artifacts folder cannot be written' {
        Set-ModuleScript -Root $script:Root -Id 'a-ok' -Body (Get-ResultBody -Id 'a-ok')
        Set-ModuleScript -Root $script:Root -Id 'b-ok' -Body (Get-ResultBody -Id 'b-ok')
        $blocker = Join-Path $script:Work 'a-file-in-the-way'
        [System.IO.File]::WriteAllText($blocker, 'x')
        $context = New-RunContext -ArtifactsDir (Join-Path $blocker 'art')
        $run = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-ok'), (New-Row -Id 'b-ok')) -Context $context
        @($run.results).Count | Should -Be 2
        $run.results[0].coverage.state | Should -BeExactly 'complete'
        (@($run.diagnostics | ForEach-Object { $_.id + ':' + $_.reason }) -join '|') | Should -BeExactly 'a-ok:artifact-not-written|b-ok:artifact-not-written'
        $run.gate.outcome | Should -BeExactly 'passed'
    }

    It 'writes no artifact when the context has an ArtifactsDir that is empty' {
        Set-ModuleScript -Root $script:Root -Id 'a-ok' -Body (Get-ResultBody -Id 'a-ok')
        $context = New-RunContext
        $context.ArtifactsDir = ''
        $null = Invoke-StageModules -Stage protect -ModuleRoot $script:Root -Profile @((New-Row -Id 'a-ok')) -Context $context
        @(Get-TreeListing -Path $script:Work | Where-Object { $_ -like '*stage-modules*' }) | Should -HaveCount 0
    }
}

Describe 'Get-StageGateOutcome' {
    BeforeEach {
        Reset-Work
    }

    BeforeAll {
        function New-GateResult {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([string]$Id = 'm', [string]$Mode, [bool]$Required, [string]$State, [string[]]$Severity = @(), [switch]$Legacy)
            $findings = @($Severity | ForEach-Object { [pscustomobject]@{ id = 'f'; severity = $_; category = 'posture'; title = 't' } })
            $identity = [pscustomobject]@{ id = $Id }
            $result = [ordered]@{}
            if ($Legacy) { $result['engine'] = $identity } else { $result['module'] = $identity }
            $result['mode'] = $Mode
            $result['required'] = $Required
            $result['coverage'] = [pscustomobject]@{ state = $State }
            $result['findings'] = $findings
            [pscustomobject]$result
        }
    }

    It 'gives the verdict of the truth table: <Mode>, required <Required>, <State>, findings <Severities>' -ForEach $script:GateCase {
        $gate = Get-StageGateOutcome -Result @((New-GateResult -Mode $Mode -Required $Required -State $State -Severity $Severities))
        $gate.outcome | Should -BeExactly $Outcome
        (@($gate.reasons) -join '|') | Should -BeExactly ($Reasons -join '|')
    }

    It 'gives the same verdict for a scan result that names its module as an engine: <Mode>, required <Required>, <State>, findings <Severities>' -ForEach $script:GateCase {
        $gate = Get-StageGateOutcome -Result @((New-GateResult -Mode $Mode -Required $Required -State $State -Severity $Severities -Legacy))
        $gate.outcome | Should -BeExactly $Outcome
        (@($gate.reasons) -join '|') | Should -BeExactly ($Reasons -join '|')
    }

    It 'passes an empty list and null, and returns the two members with a string array of reasons: <Label>' -ForEach $script:EmptyGateInputCase {
        $gate = Get-StageGateOutcome -Result $Empty
        $gate.outcome | Should -BeExactly 'passed'
        , $gate.reasons | Should -BeOfType ([string[]])
        @($gate.reasons).Count | Should -Be 0
        ($gate.PSObject.Properties.Name -join '|') | Should -BeExactly (@($script:Fixture.vocabularies.stageModulesRun.gateMembers) -join '|')
    }

    It 'lists the reasons in id order (ordinal), gate-finding before required-incomplete for a module that fails both ways, whatever the order of the input' {
        $results = @(
            (New-GateResult -Id 'z-mod' -Mode gate -Required $true -State partial)
            (New-GateResult -Id 'a-z' -Mode gate -Required $false -State complete -Severity high)
            (New-GateResult -Id 'ab' -Mode gate -Required $true -State unavailable -Severity critical)
            (New-GateResult -Id 'a1' -Mode advisory -Required $true -State unavailable -Severity high)
            (New-GateResult -Id 'm-ok' -Mode gate -Required $true -State complete)
        )
        $gate = Get-StageGateOutcome -Result $results
        $gate.outcome | Should -BeExactly 'failed'
        (@($gate.reasons) -join '|') | Should -BeExactly 'gate-finding:a-z|gate-finding:ab|required-incomplete:ab|required-incomplete:z-mod'
        $reversed = Get-StageGateOutcome -Result @($results[4], $results[3], $results[2], $results[1], $results[0])
        (@($reversed.reasons) -join '|') | Should -BeExactly (@($gate.reasons) -join '|')
    }

    It 'lists the reasons in ordinal id order also when the current culture sorts the ids another way: <Culture> puts <Note>' -ForEach @(
        @{ Culture = 'cs-CZ'; Note = 'ch after h'; Ids = @('d-a', 'ch-a'); Expected = 'gate-finding:ch-a|gate-finding:d-a' }
        @{ Culture = 'da-DK'; Note = 'aa after z'; Ids = @('b-a', 'aa-a'); Expected = 'gate-finding:aa-a|gate-finding:b-a' }
    ) {
        $results = @($Ids | ForEach-Object { New-GateResult -Id $_ -Mode gate -Required $false -State complete -Severity high })
        $saved = [System.Globalization.CultureInfo]::CurrentCulture
        try {
            [System.Globalization.CultureInfo]::CurrentCulture = Get-TestCulture -Name $Culture
            $gate = Get-StageGateOutcome -Result $results
        }
        finally { [System.Globalization.CultureInfo]::CurrentCulture = $saved }
        (@($gate.reasons) -join '|') | Should -BeExactly $Expected
    }

    It 'skips a null item' {
        $gate = Get-StageGateOutcome -Result @($null, (New-GateResult -Mode gate -Required $true -State partial), $null)
        (@($gate.reasons) -join '|') | Should -BeExactly 'required-incomplete:m'
    }

    It 'reads one result that is not in a list' {
        $gate = Get-StageGateOutcome -Result (New-GateResult -Mode gate -Required $true -State partial)
        (@($gate.reasons) -join '|') | Should -BeExactly 'required-incomplete:m'
    }

    It 'refuses <Label> with StageGateInputInvalid' -ForEach $script:BadGateInput {
        $item = $_.Item
        $failure = Get-Failure { Get-StageGateOutcome -Result @($item) }
        $failure | Should -Not -BeNullOrEmpty
        $failure.FullyQualifiedErrorId | Should -BeExactly 'StageGateInputInvalid'
    }

    It 'names the module of a result that it refuses only when its id is a token, and never repeats the severity' {
        $bad = [pscustomobject]@{ module = [pscustomobject]@{ id = 'a-mod' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ severity = 'SECRET-SEVERITY' }) }
        $failure = Get-Failure { Get-StageGateOutcome -Result @($bad) }
        $failure.Exception.Message | Should -Match "'a-mod'"
        $failure.Exception.Message | Should -Not -Match 'SECRET'
        $odd = [pscustomobject]@{ module = [pscustomobject]@{ id = 'SECRET ID!' }; mode = 'gate'; required = $true; coverage = [pscustomobject]@{ state = 'complete' }; findings = @([pscustomobject]@{ severity = 'urgent' }) }
        (Get-Failure { Get-StageGateOutcome -Result @($odd) }).Exception.Message | Should -Not -Match 'SECRET'
    }

    It 'gives for the results of a run the same gate as the run itself' {
        Mock Resolve-TwinContext -ModuleName StageOrchestrator -MockWith { [pscustomobject]@{ VnetId = '/v' } }
        $root = New-ModuleDir
        Set-ModuleScript -Root $root -Id 'a-high' -Body (Get-ResultBody -Id 'a-high' -Finding 'high')
        Set-ModuleScript -Root $root -Id 'b-partial' -Body (Get-ResultBody -Id 'b-partial' -State partial)
        $run = Invoke-StageModules -Stage protect -ModuleRoot $root -Profile @((New-Row -Id 'b-partial' -Mode gate -Required $true), (New-Row -Id 'a-high' -Mode gate)) -Context (New-RunContext)
        $again = Get-StageGateOutcome -Result $run.results
        $again.outcome | Should -BeExactly $run.gate.outcome
        (@($again.reasons) -join '|') | Should -BeExactly (@($run.gate.reasons) -join '|')
        (@($run.gate.reasons) -join '|') | Should -BeExactly 'gate-finding:a-high|required-incomplete:b-partial'
    }
}

Describe 'the module file' {
    It 'passes the pattern scan of the harness' {
        { Assert-NoForbiddenPatterns -Path $script:ModulePath } | Should -Not -Throw
    }

    It 'holds only ASCII characters, so no invisible character can hide in a name or a pattern' {
        $bytes = [System.IO.File]::ReadAllBytes($script:ModulePath)
        @($bytes | Where-Object { $_ -gt 127 }) | Should -HaveCount 0
    }

    It 'runs nothing in parallel and starts no job, thread or process: the libraries are sequential and in-process' {
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$null)
        $commands = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true))
        $banned = @('Start-Job', 'Start-ThreadJob', 'Start-Process', 'Invoke-Expression', 'Invoke-Command', 'Register-ObjectEvent', 'Write-Host')
        foreach ($command in $commands) {
            $name = $command.GetCommandName()
            if ($null -ne $name) { $name | Should -Not -BeIn $banned }
            foreach ($element in @($command.CommandElements)) {
                if ($element -is [System.Management.Automation.Language.CommandParameterAst]) { $element.ParameterName | Should -Not -BeExactly 'Parallel' }
            }
        }
    }

    It 'requires PowerShell 7.4 and sets strict mode' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Match '(?m)^#Requires -Version 7\.4\s*$'
        $text | Should -Match '(?m)^Set-StrictMode -Version Latest\s*$'
    }

    It 'imports its libraries without -Force, so a mock in another module scope survives' {
        $tree = [System.Management.Automation.Language.Parser]::ParseFile($script:ModulePath, [ref]$null, [ref]$null)
        $imports = @($tree.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ieq 'Import-Module' }, $true))
        $imports.Count | Should -BeGreaterThan 2
        foreach ($import in $imports) {
            @($import.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ieq 'Force' }) | Should -HaveCount 0
        }
    }
}
