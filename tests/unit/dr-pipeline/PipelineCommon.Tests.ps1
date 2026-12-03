#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    The evidence labels, the drill verdict and the what-if scope guard of DrPipeline.Common.

.DESCRIPTION
    The first live drill (2026-10-22) ran stages 2 to 5 on the mock plug-in, nothing said so, and the run ended with a bare
    "DR Drill PASSED". These tests hold the pieces that make a mock-backed score recognisable and a failed or skipped
    run impossible to read as a pass: the evidence label on a stage result, the one rule that derives it, the verdict the
    driver prints, the guard that stage 1 applies to the what-if before it creates anything, and the checks that stop a
    plug-in result with a missing optional field from passing (or failing for the wrong reason).
#>

BeforeDiscovery {
    $script:EvidenceValues = @('mock', 'plugin', 'live', 'mixed')
}

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'DrPipeline.Common.psm1'
    $script:MockDispatcher = Join-Path $script:RepoRoot 'tests' 'drill-pipeline' 'mock-plugin' 'Invoke-MockPlugin.ps1'
    Import-Module $script:ModulePath -Force

    $script:Sub = '00000000-0000-0000-0000-000000000000'

    function New-WhatIfJson {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string[]]$Id, [string]$ArrayName = 'changes')
        $entries = @($Id | ForEach-Object { [ordered]@{ changeType = 'Create'; resourceId = $_; before = $null; after = @{ name = 'x' } } })
        [ordered]@{ status = 'Succeeded'; error = $null; $ArrayName = $entries } | ConvertTo-Json -Depth 8
    }

    function New-Run {
        # Six stage results, for the verdict: statuses by stage number, evidence for stages 2 to 6.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        param([string[]]$Status = @('Pass', 'Pass', 'Pass', 'Pass', 'Pass', 'Pass'), [string[]]$Evidence = @('', 'mock', 'mock', 'mock', 'mock', 'mock'))
        foreach ($number in 1..6) {
            New-StageResult -StageName "stage$number" -StageNumber $number -Status $Status[$number - 1] -Evidence $Evidence[$number - 1]
        }
    }
}

Describe 'New-StageResult - evidence' {

    It 'has an Evidence property that is empty unless the stage gives one' {
        $result = New-StageResult -StageName 'deploy' -StageNumber 1 -Status 'Pass'

        $result.PSObject.Properties.Name | Should -Contain 'Evidence'
        $result.Evidence | Should -Be ''
    }

    It 'stores the evidence label <_>' -ForEach $script:EvidenceValues {
        (New-StageResult -StageName 'restore' -StageNumber 2 -Status 'Pass' -Evidence $_).Evidence | Should -Be $_
    }

    It 'rejects a label it does not know' {
        { New-StageResult -StageName 'restore' -StageNumber 2 -Status 'Pass' -Evidence 'verified' } | Should -Throw
    }

    It 'still takes stages 1 to 6 and the statuses Pass, Fail and Skip, which the stage-module framework builds on' {
        foreach ($number in 1..6) {
            foreach ($status in 'Pass', 'Fail', 'Skip') {
                (New-StageResult -StageName 'x' -StageNumber $number -Status $status).Status | Should -Be $status
            }
        }
        { New-StageResult -StageName 'x' -StageNumber 7 -Status 'Pass' } | Should -Throw
        { New-StageResult -StageName 'x' -StageNumber 1 -Status 'Partial' } | Should -Throw
    }
}

Describe 'Write-StageResult - what the operator reads' {

    It 'prints the evidence label and the details of a result' {
        $result = New-StageResult -StageName 'restore' -StageNumber 2 -Status 'Pass' -DurationMs 5 -Evidence 'mock' -Details 'Restored 7 items into rg-x (0 failed)'

        $line = $result | Write-StageResult

        $line | Should -Match 'Stage 2 \(restore\)'
        $line | Should -Match 'evidence: mock'
        $line | Should -Match 'Restored 7 items into rg-x \(0 failed\)'
    }

    It 'prints the error message of a failed result' {
        $result = New-StageResult -StageName 'restore' -StageNumber 2 -Status 'Fail' -ErrorMessage 'Connection lost'

        ($result | Write-StageResult) | Should -Match 'Error: Connection lost'
    }

    It 'prints no evidence label when the result has none' {
        $result = New-StageResult -StageName 'deploy' -StageNumber 1 -Status 'Pass' -Details 'Deployed'

        ($result | Write-StageResult) | Should -Not -Match 'evidence'
    }

    It 'prints a hand-built result that has no Details or Evidence property' {
        $bare = [pscustomobject]@{ StageName = 'x'; StageNumber = 2; Status = 'Pass'; DurationMs = 1 }

        { $bare | Write-StageResult } | Should -Not -Throw
    }
}

Describe 'Test-MockPluginPath' {

    It 'recognises the dispatcher in the repository' {
        Test-MockPluginPath -PluginPath $script:MockDispatcher | Should -BeTrue
    }

    It 'recognises a copy of the dispatcher by its file name, wherever it is and however it is cased' {
        Test-MockPluginPath -PluginPath (Join-Path $TestDrive 'elsewhere' 'invoke-mockplugin.PS1') | Should -BeTrue
    }

    It 'recognises any script that sits in the mock plug-in folder' {
        Test-MockPluginPath -PluginPath (Join-Path (Split-Path $script:MockDispatcher) 'Another.ps1') | Should -BeTrue
    }

    It 'does not take another dispatcher for the mock' {
        Test-MockPluginPath -PluginPath (Join-Path $TestDrive 'real-plugin.ps1') | Should -BeFalse
    }

    It 'does not take an empty path for the mock' {
        Test-MockPluginPath -PluginPath '' | Should -BeFalse
    }

    It 'sees through a link, under another name, that points at the mock' {
        $link = Join-Path $TestDrive 'looks-real.ps1'
        try {
            $null = New-Item -ItemType SymbolicLink -Path $link -Target $script:MockDispatcher -ErrorAction Stop
        }
        catch {
            Set-ItResult -Skipped -Because "a symbolic link cannot be created here: $($_.Exception.Message)"
            return
        }

        Test-MockPluginPath -PluginPath $link | Should -BeTrue
    }
}

Describe 'Get-StageEvidence' {

    BeforeAll {
        $script:RealPlugin = Join-Path $TestDrive 'real-plugin.ps1'
    }

    It 'labels the mock dispatcher mock, whatever its result claims' {
        $claimsLive = [pscustomobject]@{ evidence = 'live' }

        Get-StageEvidence -PluginPath $script:MockDispatcher -PluginResult $claimsLive | Should -Be 'mock'
    }

    It 'labels another dispatcher plugin when its result makes no claim' {
        Get-StageEvidence -PluginPath $script:RealPlugin -PluginResult ([pscustomobject]@{ status = 'success' }) | Should -Be 'plugin'
    }

    It 'labels another dispatcher live only when its own result says so' {
        Get-StageEvidence -PluginPath $script:RealPlugin -PluginResult ([pscustomobject]@{ evidence = 'live' }) | Should -Be 'live'
    }

    It 'believes a plug-in that says its own data is mock' {
        Get-StageEvidence -PluginPath $script:RealPlugin -PluginResult ([pscustomobject]@{ evidence = 'mock' }) | Should -Be 'mock'
    }

    It 'does not take a claim it does not know for live' {
        Get-StageEvidence -PluginPath $script:RealPlugin -PluginResult ([pscustomobject]@{ evidence = 'verified' }) | Should -Be 'plugin'
    }

    It 'copes with a result that is null' {
        Get-StageEvidence -PluginPath $script:RealPlugin -PluginResult $null | Should -Be 'plugin'
    }
}

Describe 'Get-EvidenceAssessment' {

    It 'for <Labels> says <Summary>, quotable <Quotable>, grade <Grade>' -ForEach @(
        @{ Labels = @('live', 'live', 'live', 'live'); Summary = 'live'; Quotable = $true; Grade = '' }
        @{ Labels = @('mock', 'mock'); Summary = 'mock'; Quotable = $false; Grade = 'Simulated' }
        @{ Labels = @('plugin', 'plugin'); Summary = 'plugin'; Quotable = $false; Grade = 'Unverified' }
        @{ Labels = @('live', 'mock'); Summary = 'mixed'; Quotable = $false; Grade = 'Simulated' }
        @{ Labels = @('live', 'plugin'); Summary = 'mixed'; Quotable = $false; Grade = 'Unverified' }
        @{ Labels = @('mock', 'plugin'); Summary = 'mixed'; Quotable = $false; Grade = 'Simulated' }
        @{ Labels = @('mixed'); Summary = 'mixed'; Quotable = $false; Grade = 'Unverified' }
        @{ Labels = @('live', ''); Summary = 'mixed'; Quotable = $false; Grade = 'Unverified' }
        @{ Labels = @(''); Summary = 'unlabelled'; Quotable = $false; Grade = 'Unverified' }
        @{ Labels = @(); Summary = ''; Quotable = $false; Grade = 'Unverified' }
    ) {
        $assessment = Get-EvidenceAssessment -Evidence $Labels

        $assessment.Summary | Should -Be $Summary
        $assessment.Quotable | Should -Be $Quotable
        $assessment.Grade | Should -Be $Grade
    }
}

Describe 'Get-DrillVerdict' {

    It 'says NOT RUN, and exits clean, for a WhatIf run that skipped every stage' {
        $skipped = foreach ($number in 1..6) { New-StageResult -StageName "stage$number" -StageNumber $number -Status 'Skip' }

        $verdict = Get-DrillVerdict -Result $skipped -WasWhatIf

        $verdict.Outcome | Should -Be 'NotRun'
        $verdict.Banner | Should -Be 'DR Drill NOT RUN (WhatIf)'
        $verdict.ExitCode | Should -Be 0
    }

    It 'says SIMULATED, never PASSED, when stages 2 to 5 ran on the mock plug-in' {
        $verdict = Get-DrillVerdict -Result (New-Run)

        $verdict.Outcome | Should -Be 'Simulated'
        $verdict.Banner | Should -Be 'DR Drill COMPLETED - SIMULATED (mock plug-in): this score is not a recovery result'
        $verdict.Banner | Should -Not -Match 'PASSED'
        $verdict.ExitCode | Should -Be 0
    }

    It 'says UNVERIFIED, never PASSED, when a plug-in other than the mock did not mark its evidence live' {
        $verdict = Get-DrillVerdict -Result (New-Run -Evidence @('', 'plugin', 'plugin', 'plugin', 'plugin', 'plugin'))

        $verdict.Outcome | Should -Be 'Unverified'
        $verdict.Banner | Should -Match '^DR Drill COMPLETED - UNVERIFIED'
        $verdict.Banner | Should -Match 'not a recovery result'
        $verdict.ExitCode | Should -Be 0
    }

    It 'says UNVERIFIED when one stage carries no evidence label at all' {
        $verdict = Get-DrillVerdict -Result (New-Run -Evidence @('', 'live', '', 'live', 'live', 'live'))

        $verdict.Outcome | Should -Be 'Unverified'
    }

    It 'says SIMULATED when the mock is among live stages' {
        $verdict = Get-DrillVerdict -Result (New-Run -Evidence @('', 'live', 'live', 'mock', 'live', 'mixed'))

        $verdict.Outcome | Should -Be 'Simulated'
    }

    It 'says PASSED only when every stage that feeds the score is live' {
        $verdict = Get-DrillVerdict -Result (New-Run -Evidence @('', 'live', 'live', 'live', 'live', 'live'))

        $verdict.Outcome | Should -Be 'Passed'
        $verdict.Banner | Should -Match '^DR Drill PASSED'
        $verdict.ExitCode | Should -Be 0
    }

    It 'never says PASSED when Stage 6 itself is <Label>, although stages 2 to 5 are live' -ForEach @(
        @{ Label = 'mock'; Stage6 = 'mock'; Outcome = 'Simulated' }
        @{ Label = 'plugin'; Stage6 = 'plugin'; Outcome = 'Unverified' }
        @{ Label = 'mixed'; Stage6 = 'mixed'; Outcome = 'Unverified' }
        @{ Label = 'unlabelled'; Stage6 = ''; Outcome = 'Unverified' }
    ) {
        $verdict = Get-DrillVerdict -Result (New-Run -Evidence @('', 'live', 'live', 'live', 'live', $Stage6))

        $verdict.Outcome | Should -Be $Outcome
        $verdict.Banner | Should -Not -Match 'PASSED'
        $verdict.ExitCode | Should -Be 0
    }

    It 'says FAILED, exits non-zero, and counts the skipped stages when stage 1 failed' {
        $verdict = Get-DrillVerdict -Result (New-Run -Status @('Fail', 'Skip', 'Skip', 'Skip', 'Skip', 'Skip') -Evidence @('', '', '', '', '', ''))

        $verdict.Outcome | Should -Be 'Failed'
        $verdict.Banner | Should -Match '^DR Drill FAILED'
        $verdict.Banner | Should -Match '1 stage\(s\) reported failures'
        $verdict.Banner | Should -Match '5 stage\(s\) were skipped'
        $verdict.ExitCode | Should -Not -Be 0
    }

    It 'says FAILED, not SIMULATED, when any stage failed on mock evidence' {
        $verdict = Get-DrillVerdict -Result (New-Run -Status @('Pass', 'Pass', 'Fail', 'Pass', 'Pass', 'Fail'))

        $verdict.Outcome | Should -Be 'Failed'
        $verdict.ExitCode | Should -Not -Be 0
    }

    It 'says INCOMPLETE, and exits non-zero, when a real run skipped a stage' {
        $verdict = Get-DrillVerdict -Result (New-Run -Status @('Pass', 'Pass', 'Skip', 'Pass', 'Skip', 'Pass'))

        $verdict.Outcome | Should -Be 'Incomplete'
        $verdict.Banner | Should -Be 'DR Drill INCOMPLETE - 2 stage(s) skipped'
        $verdict.ExitCode | Should -Not -Be 0
    }

    It 'counts the stages by status' {
        $verdict = Get-DrillVerdict -Result (New-Run -Status @('Pass', 'Pass', 'Fail', 'Skip', 'Skip', 'Skip'))

        $verdict.Passed | Should -Be 2
        $verdict.Failed | Should -Be 1
        $verdict.Skipped | Should -Be 3
    }

    It 'counts a status it does not know as a failure, never as a pass' {
        $odd = [pscustomobject]@{ StageName = 'x'; StageNumber = 2; Status = 'Partial'; Evidence = 'live' }

        $verdict = Get-DrillVerdict -Result @($odd)

        $verdict.Outcome | Should -Be 'Failed'
        $verdict.Failed | Should -Be 1
    }

    Context 'a real run has exactly one result for each of stages 1 to 6' {

        It 'says INCOMPLETE, exits non-zero and names stage 6 when there are results for stages 1 to 5 only, even on live evidence' {
            $five = @(New-Run -Evidence @('', 'live', 'live', 'live', 'live', 'live') | Where-Object { $_.StageNumber -le 5 })

            $verdict = Get-DrillVerdict -Result $five

            $verdict.Outcome | Should -Be 'Incomplete'
            $verdict.ExitCode | Should -Not -Be 0
            $verdict.Banner | Should -Be 'DR Drill INCOMPLETE - no result for stage(s) 6'
        }

        It 'names every stage that has no result' {
            $ends = @(New-Run -Evidence @('', 'live', 'live', 'live', 'live', 'live') | Where-Object { $_.StageNumber -in 1, 6 })

            $verdict = Get-DrillVerdict -Result $ends

            $verdict.Outcome | Should -Be 'Incomplete'
            $verdict.Banner | Should -Be 'DR Drill INCOMPLETE - no result for stage(s) 2, 3, 4, 5'
        }

        It 'says INCOMPLETE and names the stage when a stage has more than one result' {
            $twice = @(New-Run -Evidence @('', 'live', 'live', 'live', 'live', 'live')) + @(New-StageResult -StageName 'restore' -StageNumber 2 -Status 'Pass' -Evidence 'live')

            $verdict = Get-DrillVerdict -Result $twice

            $verdict.Outcome | Should -Be 'Incomplete'
            $verdict.ExitCode | Should -Not -Be 0
            $verdict.Banner | Should -Be 'DR Drill INCOMPLETE - more than one result for stage(s) 2'
        }

        It 'says everything that is wrong with the set of results in one banner: skipped, missing and repeated stages' {
            $run = @(New-Run -Status @('Pass', 'Pass', 'Skip', 'Pass', 'Pass', 'Pass') | Where-Object { $_.StageNumber -ne 5 }) +
                @(New-StageResult -StageName 'restore' -StageNumber 2 -Status 'Pass')

            $verdict = Get-DrillVerdict -Result $run

            $verdict.Outcome | Should -Be 'Incomplete'
            $verdict.Banner | Should -Be 'DR Drill INCOMPLETE - 1 stage(s) skipped; no result for stage(s) 5; more than one result for stage(s) 2'
        }

        It 'says INCOMPLETE, never PASSED, when there is no result at all' {
            $verdict = Get-DrillVerdict -Result @()

            $verdict.Outcome | Should -Be 'Incomplete'
            $verdict.Banner | Should -Be 'DR Drill INCOMPLETE - no stage ran'
            $verdict.ExitCode | Should -Not -Be 0
        }

        It 'does not ask a WhatIf run for results: it says NOT RUN whatever there is' {
            (Get-DrillVerdict -Result @() -WasWhatIf).Outcome | Should -Be 'NotRun'
        }

        It 'still says FAILED, not INCOMPLETE, when a stage that is there failed' {
            $verdict = Get-DrillVerdict -Result @(New-StageResult -StageName 'deploy' -StageNumber 1 -Status 'Fail')

            $verdict.Outcome | Should -Be 'Failed'
            $verdict.ExitCode | Should -Not -Be 0
        }
    }

    Context 'an element that is not a stage result' {

        It 'counts a $null element as a failed result, instead of a binding error' {
            $run = @(New-Run -Evidence @('', 'live', 'live', 'live', 'live', 'live')) + @($null)

            $verdict = Get-DrillVerdict -Result $run

            $verdict.Outcome | Should -Be 'Failed'
            $verdict.Failed | Should -Be 1
            $verdict.ExitCode | Should -Not -Be 0
        }

        It 'counts a $null that is the only result as a failed result' {
            $verdict = Get-DrillVerdict -Result $null

            $verdict.Outcome | Should -Be 'Failed'
            $verdict.Failed | Should -Be 1
        }

        It 'counts <Kind> as a failed result, instead of a property error' -ForEach @(
            @{ Kind = 'a string'; Element = 'Pass' }
            @{ Kind = 'a number'; Element = 42 }
            @{ Kind = 'a hashtable that looks like a result'; Element = @{ Status = 'Pass'; StageNumber = 2 } }
        ) {
            $run = @(New-Run -Evidence @('', 'live', 'live', 'live', 'live', 'live')) + @($Element)

            $verdict = Get-DrillVerdict -Result $run

            $verdict.Outcome | Should -Be 'Failed'
            $verdict.Failed | Should -Be 1
            $verdict.ExitCode | Should -Not -Be 0
        }

        It 'counts a passing result with <Kind> as a failed result: a result that cannot be placed is never a pass' -ForEach @(
            @{ Kind = 'a stage number out of range'; Element = [pscustomobject]@{ StageName = 'x'; StageNumber = 7; Status = 'Pass'; Evidence = 'live' } }
            @{ Kind = 'no stage number'; Element = [pscustomobject]@{ StageName = 'x'; Status = 'Pass'; Evidence = 'live' } }
        ) {
            $run = @(New-Run -Evidence @('', 'live', 'live', 'live', 'live', 'live')) + @($Element)

            $verdict = Get-DrillVerdict -Result $run

            $verdict.Outcome | Should -Be 'Failed'
            $verdict.Failed | Should -Be 1
        }
    }
}

Describe 'Assert-WhatIfWithinTwin' {

    BeforeAll {
        $script:Twin = "/subscriptions/$($script:Sub)/resourceGroups/rg-twin"
        $script:Source = "/subscriptions/$($script:Sub)/resourceGroups/rg-source"
        function Test-WhatIfScope {
            param([string]$Json)
            Assert-WhatIfWithinTwin -WhatIfJson $Json -SubscriptionId $script:Sub -TwinRg 'rg-twin' -SourceCellRg 'rg-source'
        }
    }

    It 'accepts a what-if that touches only the twin group, and returns how many changes it checked' {
        $json = New-WhatIfJson -Id @($script:Twin, "$($script:Twin)/providers/Microsoft.Network/virtualNetworks/vnet", "$($script:Twin)/providers/Microsoft.KeyVault/vaults/kv/providers/Microsoft.Insights/diagnosticSettings/d")

        Test-WhatIfScope -Json $json | Should -Be 3
    }

    It 'matches the group name and the path without regard to case' {
        $json = New-WhatIfJson -Id @("/SUBSCRIPTIONS/$($script:Sub)/RESOURCEGROUPS/RG-TWIN/providers/Microsoft.Network/virtualNetworks/vnet")

        { Test-WhatIfScope -Json $json } | Should -Not -Throw
    }

    It 'refuses a change in the source CELL group, and names it' {
        $json = New-WhatIfJson -Id @($script:Twin, "$($script:Source)/providers/Microsoft.Network/virtualNetworks/vnet")

        { Test-WhatIfScope -Json $json } | Should -Throw '*SAFETY GUARD*source CELL resource group*rg-source*'
    }

    It 'refuses a change in another resource group' {
        $json = New-WhatIfJson -Id @($script:Twin, "/subscriptions/$($script:Sub)/resourceGroups/rg-elsewhere/providers/Microsoft.Network/virtualNetworks/vnet")

        { Test-WhatIfScope -Json $json } | Should -Throw '*outside the twin resource group*rg-elsewhere*'
    }

    It 'refuses a change at subscription scope' {
        $json = New-WhatIfJson -Id @($script:Twin, "/subscriptions/$($script:Sub)/providers/Microsoft.Authorization/roleAssignments/abc")

        { Test-WhatIfScope -Json $json } | Should -Throw '*outside the twin resource group*'
    }

    It 'refuses a group whose name only starts with the twin group name' {
        $json = New-WhatIfJson -Id @("$($script:Twin)-2/providers/Microsoft.Network/virtualNetworks/vnet")

        { Test-WhatIfScope -Json $json } | Should -Throw '*outside the twin resource group*'
    }

    It 'refuses a group of the same name in another subscription' {
        $json = New-WhatIfJson -Id @('/subscriptions/00000000-0000-0000-0000-000000000003/resourceGroups/rg-twin/providers/Microsoft.Network/virtualNetworks/vnet')

        { Test-WhatIfScope -Json $json } | Should -Throw '*outside the twin resource group*'
    }

    It 'checks the potential changes as well' {
        $json = New-WhatIfJson -Id @("$($script:Source)/providers/Microsoft.Network/virtualNetworks/vnet") -ArrayName 'potentialChanges'
        $document = $json | ConvertFrom-Json
        $document | Add-Member -NotePropertyName changes -NotePropertyValue @([pscustomobject]@{ changeType = 'Create'; resourceId = $script:Twin })

        { Test-WhatIfScope -Json ($document | ConvertTo-Json -Depth 8) } | Should -Throw '*potentialChanges*'
    }

    It 'fails closed on a what-if that lists no changes' {
        { Test-WhatIfScope -Json (New-WhatIfJson -Id @()) } | Should -Throw '*lists no changes*'
        { Test-WhatIfScope -Json '{}' } | Should -Throw '*lists no changes*'
    }

    It 'fails closed on text that is not JSON' {
        { Test-WhatIfScope -Json 'Resource and property changes are indicated with these symbols' } | Should -Throw '*could not parse*'
        { Test-WhatIfScope -Json '' } | Should -Throw '*could not parse*'
    }

    It 'fails closed on a change that has no resource id' {
        $json = '{ "changes": [ { "changeType": "Create" } ] }'

        { Test-WhatIfScope -Json $json } | Should -Throw '*no resource id*'
    }

    It 'reads the JSON after a line of text in front of it' {
        $json = "WARNING: something az printed`n" + (New-WhatIfJson -Id @($script:Twin))

        Test-WhatIfScope -Json $json | Should -Be 1
    }
}

Describe 'Get-DeploymentOutputValue' {

    It 'reads an output of a deployment' {
        $json = '{ "name": "d", "properties": { "provisioningState": "Succeeded", "outputs": { "resourceGroupName": { "type": "String", "value": "rg-twin" }, "ttlMinutes": { "type": "Int", "value": 90 } } } }'

        Get-DeploymentOutputValue -DeploymentJson $json -Name 'resourceGroupName' | Should -Be 'rg-twin'
        Get-DeploymentOutputValue -DeploymentJson $json -Name 'ttlMinutes' | Should -Be 90
    }

    It 'matches the output name without regard to case' {
        $json = '{ "properties": { "outputs": { "ResourceGroupName": { "type": "String", "value": "rg-twin" } } } }'

        Get-DeploymentOutputValue -DeploymentJson $json -Name 'resourceGroupName' | Should -Be 'rg-twin'
    }

    It 'gives null for an output the deployment does not have, a deployment without outputs, and text that is not JSON' {
        Get-DeploymentOutputValue -DeploymentJson '{ "properties": { "outputs": { "a": { "value": 1 } } } }' -Name 'b' | Should -BeNullOrEmpty
        Get-DeploymentOutputValue -DeploymentJson '{ "properties": { } }' -Name 'b' | Should -BeNullOrEmpty
        Get-DeploymentOutputValue -DeploymentJson '{}' -Name 'b' | Should -BeNullOrEmpty
        Get-DeploymentOutputValue -DeploymentJson 'not json' -Name 'b' | Should -BeNullOrEmpty
    }
}

Describe 'Get-NativeStdoutText' {

    It 'joins the lines a command printed' {
        Get-NativeStdoutText -Output @('{', '"a": 1', '}') | Should -Be "{`n`"a`": 1`n}"
    }

    It 'leaves out what the command wrote to stderr, which 2>&1 turns into error records' {
        $stderr = [System.Management.Automation.ErrorRecord]::new([System.Exception]::new('WARNING: a bicep warning'), 'stderr', [System.Management.Automation.ErrorCategory]::NotSpecified, $null)

        $text = Get-NativeStdoutText -Output @($stderr, '{"a":1}', $stderr)

        $text | Should -Be '{"a":1}'
        $text | Should -Not -Match 'WARNING'
    }

    It 'gives an empty string for no output at all' {
        Get-NativeStdoutText -Output $null | Should -Be ''
        Get-NativeStdoutText -Output @() | Should -Be ''
    }

    It 'turns each object into its text' {
        Get-NativeStdoutText -Output @(1, 'two') | Should -Be "1`ntwo"
    }
}

Describe 'Reading what a plug-in reports' {

    BeforeAll {
        function New-Reply {
            [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
            param([string]$Json)
            $Json | ConvertFrom-Json
        }
    }

    It 'reads a count' {
        $reply = New-Reply '{ "data": { "itemsFailed": 0, "itemsProcessed": 7 } }'

        Get-PluginDataCount -PluginResult $reply -Name 'itemsProcessed' | Should -Be 7
        Get-PluginDataCount -PluginResult $reply -Name 'itemsFailed' | Should -Be 0
    }

    It 'says which field is missing, instead of a strict-mode property error' {
        $reply = New-Reply '{ "data": { "itemsProcessed": 7 } }'

        { Get-PluginDataCount -PluginResult $reply -Name 'itemsFailed' } | Should -Throw '*field missing*data.itemsFailed*'
        { Get-PluginDataField -PluginResult $reply -Name 'findings' } | Should -Throw '*field missing*data.findings*'
    }

    It 'says the data object is missing when the whole payload is' {
        $reply = New-Reply '{ "status": "success" }'

        { Get-PluginDataCount -PluginResult $reply -Name 'itemsFailed' } | Should -Throw '*field missing*data.itemsFailed*'
    }

    It 'gives null for an optional field that is not there' {
        $reply = New-Reply '{ "data": { } }'

        Get-PluginDataCount -PluginResult $reply -Name 'itemsProcessed' -Optional | Should -BeNullOrEmpty
    }

    It 'refuses a count that is not a non-negative whole number: <Json>' -ForEach @(
        @{ Json = '{ "data": { "itemsFailed": "none" } }' }
        @{ Json = '{ "data": { "itemsFailed": 1.5 } }' }
        @{ Json = '{ "data": { "itemsFailed": -1 } }' }
    ) {
        { Get-PluginDataCount -PluginResult (New-Reply $Json) -Name 'itemsFailed' } | Should -Throw '*data.itemsFailed*whole number*'
    }

    It 'gives an empty list of findings as an empty list, not as null' {
        $reply = New-Reply '{ "data": { "findings": [] } }'

        $findings = Get-PluginDataField -PluginResult $reply -Name 'findings'

        $null -eq $findings | Should -BeFalse
        @($findings).Count | Should -Be 0
    }

    It 'passes a result that processed or checked something' {
        { Assert-PluginDidWork -ItemsProcessed 3 -ChecksRun 0 -StageLabel 'integrity' } | Should -Not -Throw
        { Assert-PluginDidWork -ItemsProcessed 0 -ChecksRun 5 -StageLabel 'integrity' } | Should -Not -Throw
    }

    It 'refuses a result that processed nothing and checked nothing' {
        { Assert-PluginDidWork -ItemsProcessed 0 -ChecksRun 0 -StageLabel 'integrity' } | Should -Throw '*integrity*no work*'
    }

    It 'passes when every check passed' {
        { Assert-ChecksPassed -ChecksRun 22 -ChecksPassed 22 -StageLabel 'Integrity check' } | Should -Not -Throw
    }

    It 'says how many checks failed, in the words the stages always used' {
        { Assert-ChecksPassed -ChecksRun 22 -ChecksPassed 20 -StageLabel 'Integrity check' } | Should -Throw 'Integrity check: 2 of 22 checks failed'
    }

    It 'refuses more checks passed than were run' {
        { Assert-ChecksPassed -ChecksRun 22 -ChecksPassed 25 -StageLabel 'Security scan' } | Should -Throw '*25 checks passed but only 22 run*'
    }
}

Describe 'ConvertTo-StageArtifact' {

    It 'stamps the run id and the evidence on a copy of the plug-in result and keeps everything else' {
        $reply = '{ "stage": "restore", "status": "success", "data": { "itemsProcessed": 7, "details": "x" }, "scores": { "dataHealth": 0.9 } }' | ConvertFrom-Json

        $artifact = ConvertTo-StageArtifact -PluginResult $reply -RunId 'dr-1' -Evidence 'mock'

        $artifact.runId | Should -Be 'dr-1'
        $artifact.evidence | Should -Be 'mock'
        $artifact.stage | Should -Be 'restore'
        $artifact.data.itemsProcessed | Should -Be 7
        $artifact.scores.dataHealth | Should -Be 0.9
        $reply.PSObject.Properties.Name | Should -Not -Contain 'runId'
    }

    It 'replaces a run id or an evidence label that the plug-in put on its own result' {
        $reply = '{ "runId": "someone-else", "evidence": "live", "status": "success" }' | ConvertFrom-Json

        $artifact = ConvertTo-StageArtifact -PluginResult $reply -RunId 'dr-1' -Evidence 'mock'

        $artifact.runId | Should -Be 'dr-1'
        $artifact.evidence | Should -Be 'mock'
        @($artifact.PSObject.Properties | Where-Object { $_.Name -ieq 'runId' }).Count | Should -Be 1
    }
}

Describe 'Remove-StageArtifact' {

    BeforeEach {
        $script:Dir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:Dir
        $script:File = Join-Path $script:Dir 'stage-3-result.json'
    }

    It 'removes the result an earlier attempt left' {
        Set-Content -LiteralPath $script:File -Value '{ "runId": "dr-1" }' -Encoding utf8

        Remove-StageArtifact -Path $script:File -Confirm:$false

        $script:File | Should -Not -Exist
    }

    It 'does nothing, and creates nothing, when there is no earlier result' {
        { Remove-StageArtifact -Path $script:File -Confirm:$false } | Should -Not -Throw

        $script:File | Should -Not -Exist
        @(Get-ChildItem -LiteralPath $script:Dir -Force).Count | Should -Be 0
    }

    It 'leaves a folder of that name alone: only a result file is ever removed' {
        $null = New-Item -ItemType Directory -Path $script:File
        Set-Content -LiteralPath (Join-Path $script:File 'keep.txt') -Value 'x' -Encoding utf8

        Remove-StageArtifact -Path $script:File -Confirm:$false

        Join-Path $script:File 'keep.txt' | Should -Exist
    }

    It 'removes nothing under -WhatIf' {
        Set-Content -LiteralPath $script:File -Value '{ "runId": "dr-1" }' -Encoding utf8

        Remove-StageArtifact -Path $script:File -WhatIf

        $script:File | Should -Exist
    }

    It 'stops with a message that names the file when it cannot be removed, rather than carry on with it in place' {
        Set-Content -LiteralPath $script:File -Value '{ "runId": "dr-1" }' -Encoding utf8
        Mock Remove-Item { throw 'Access to the path is denied' } -ModuleName DrPipeline.Common

        { Remove-StageArtifact -Path $script:File -Confirm:$false } | Should -Throw "*Could not remove the result of an earlier attempt*stage-3-result.json*denied*"

        $script:File | Should -Exist
    }

    It 'refuses an empty path' {
        { Remove-StageArtifact -Path '' } | Should -Throw
    }
}
