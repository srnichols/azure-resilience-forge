#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    The output of Get-ScoreV2Input goes through the real Get-ScoreV2 (the Inputs pairs at the level of the builder).

.DESCRIPTION
    Each pair differs in one input and carries its expected result derived by hand from the score definition, never read from the engine: a descriptor weight (malware 3, posture 2) gives securityHealth
    (3 x 0.6 + 2 x 1) / 5 = 0.76 where equal weights give (0.6 + 1) / 2 = 0.8; a recommended module that did not run, or that is recorded as unavailable, gives 3 x 0.6 / 5 = 0.36 where a module
    that nobody recommends gives 0.6; a failed gate of the protect record gives overallResult fail and the reason stage-gate-failed:protect; a module of class restore-provider is never
    listed; a scores object changes no number. Stage 6 repeats the pairs through its own flow (Stage6ScoreV2.Inputs.Tests.ps1).
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'ScoreInputTestSupport.ps1')
    . (Join-Path $PSScriptRoot 'ScoreV2TestSupport.ps1')
    $script:Import = Import-ScoreInputModule
    $script:EngineImport = Import-ScoreV2Module

    function Get-EngineScore {
        # Get-ScoreV2 on the output of the builder, with no measurements and no target.
        param([Parameter(Mandatory)][pscustomobject]$Built, [object]$Measurement = $null)
        Get-ScoreV2 -StageResults $Built.StageResults -Measurements $Measurement -Targets @() -Recommended $Built.Recommended -Weights $Built.Weights -Gates $Built.Gates
    }
    function Get-Built {
        param([object[]]$Record = @(), [object[]]$Descriptor = @(), [object[]]$Row = @(), [AllowNull()][object]$Pool = $null)
        Get-ScoreV2Input -Records $Record -PoolResult $Pool -Profile $Row -Catalog $Descriptor -CellType 'validation-twin'
    }
    function Get-ScanCatalog {
        param([double]$Malware = 3, [double]$Posture = 2, [switch]$PostureNotRecommended)
        @(
            (Get-ScoreInputDescriptor -Id 'defender-storage-scan' -Stage 'scan' -Class 'malware' -Weight $Malware -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'defender-posture' -Stage 'scan' -Class 'posture' -Weight $Posture -RecommendedFor $(if ($PostureNotRecommended) { @() } else { @('validation-twin') }))
        )
    }
}

AfterAll {
    Remove-ScoreV2Module -State $script:EngineImport
    Remove-ScoreInputModule -State $script:Import
}

Describe 'the output of the builder feeds the engine: a descriptor weight' {
    It 'gives securityHealth 0.76 for the weights 3 and 2 and 0.8 for the weights 1 and 1, with a medium finding in the heavier module' {
        $record = @(Get-ScoreInputRecordEntry -Stage 'scan' -Engine @(
                (Get-ScoreInputResult -Id 'defender-storage-scan' -Engine -Severity @('medium'))
                (Get-ScoreInputResult -Id 'defender-posture' -Engine)
            ))

        (Get-EngineScore -Built (Get-Built -Record $record -Descriptor (Get-ScanCatalog -Malware 3 -Posture 2))).securityHealth | Should -Be 0.76
        (Get-EngineScore -Built (Get-Built -Record $record -Descriptor (Get-ScanCatalog -Malware 1 -Posture 1))).securityHealth | Should -Be 0.8
    }

    It 'changes the result when only the weight changes, and the weights reach the engine as the weights of the descriptors' {
        $record = @(Get-ScoreInputRecordEntry -Stage 'scan' -Engine @(
                (Get-ScoreInputResult -Id 'defender-storage-scan' -Engine -Severity @('high'))
                (Get-ScoreInputResult -Id 'defender-posture' -Engine)
            ))
        $heavy = (Get-EngineScore -Built (Get-Built -Record $record -Descriptor (Get-ScanCatalog -Malware 3 -Posture 1))).securityHealth
        $light = (Get-EngineScore -Built (Get-Built -Record $record -Descriptor (Get-ScanCatalog -Malware 1 -Posture 3))).securityHealth
        $heavy | Should -Be 0.4375
        $light | Should -Be 0.8125
    }
}

Describe 'the output of the builder feeds the engine: a recommended module that did not run' {
    BeforeAll {
        $script:OnlyMalware = @(Get-ScoreInputRecordEntry -Stage 'scan' -Engine @((Get-ScoreInputResult -Id 'defender-storage-scan' -Engine -Severity @('medium'))))
    }

    It 'gives securityHealth 0.36 when the descriptors recommend defender-posture and the record holds no result for it' {
        $built = Get-Built -Record $script:OnlyMalware -Descriptor (Get-ScanCatalog)
        @($built.Recommended | ForEach-Object { $_.module }) | Should -Be @('defender-posture')
        $score = Get-EngineScore -Built $built
        $score.securityHealth | Should -Be 0.36
        $score.reasons | Should -Contain 'recommended-not-run:defender-posture'
    }

    It 'gives securityHealth 0.6 when nobody recommends it' {
        $built = Get-Built -Record $script:OnlyMalware -Descriptor (Get-ScanCatalog -PostureNotRecommended)
        $built.Recommended.Count | Should -Be 0
        (Get-EngineScore -Built $built).securityHealth | Should -Be 0.6
    }

    It 'gives the same 0.36 when the record holds the module as unavailable (a result at coverage 0 is never listed twice)' {
        $record = @(Get-ScoreInputRecordEntry -Stage 'scan' -Engine @(
                (Get-ScoreInputResult -Id 'defender-storage-scan' -Engine -Severity @('medium'))
                (Get-ScoreInputResult -Id 'defender-posture' -Engine -State 'unavailable')
            ))
        $built = Get-Built -Record $record -Descriptor (Get-ScanCatalog)
        $built.Recommended.Count | Should -Be 0
        $score = Get-EngineScore -Built $built
        $score.securityHealth | Should -Be 0.36
        $score.reasons | Should -Not -Contain 'recommended-not-run:defender-posture'
    }

    It 'gives 0.36 too when the profile switches the module off: switching a module off never raises the score' {
        $built = Get-Built -Record $script:OnlyMalware -Descriptor (Get-ScanCatalog) -Row @((Get-ScoreInputRow -Id 'defender-posture' -Stage 'scan' -Enabled $false -Recommended $true))
        (Get-EngineScore -Built $built).securityHealth | Should -Be 0.36
    }

    It 'never lists a provider: the reason recommended-not-run is not written for it and no dimension is lowered by it' {
        $catalog = @(
            (Get-ScoreInputDescriptor -Id 'vm-provider' -Stage 'restore' -Class 'restore-provider' -Weight 1 -RecommendedFor @('validation-twin'))
            (Get-ScoreInputDescriptor -Id 'restore-verify' -Stage 'restore' -Class 'restore-verify' -Weight 1 -RecommendedFor @('validation-twin'))
        )
        $record = @(Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @((Get-ScoreInputResult -Stage 'restore' -Id 'restore-verify')))
        $built = Get-Built -Record $record -Descriptor $catalog -Row @((Get-ScoreInputRow -Id 'vm-provider' -Stage 'restore' -Enabled $true -Class 'restore-provider'))
        $built.Recommended.Count | Should -Be 0
        $score = Get-EngineScore -Built $built
        $score.dataHealth | Should -Be 1
        @($score.reasons | Where-Object { $_ -like 'recommended-not-run:*' }).Count | Should -Be 0
    }
}

Describe 'the output of the builder feeds the engine: a failed gate of a prior stage' {
    It 'gives overallResult fail and the reason stage-gate-failed:protect for a failed gate, and not for a passed one' {
        foreach ($case in @(@{ Outcome = 'failed'; Fail = $true }, @{ Outcome = 'passed'; Fail = $false }, @{ Outcome = 'FAILED'; Fail = $true })) {
            $record = @(
                (Get-ScoreInputRecordEntry -Stage 'protect' -ModuleResult @((Get-ScoreInputResult -Stage 'protect' -Id 'protection-posture')) -GateOutcome $case.Outcome)
                (Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @((Get-ScoreInputResult -Stage 'restore' -Id 'restore-verify')))
                (Get-ScoreInputRecordEntry -Stage 'integrity' -ModuleResult @((Get-ScoreInputResult -Stage 'integrity' -Id 'integrity-check')))
                (Get-ScoreInputRecordEntry -Stage 'scan' -Engine @((Get-ScoreInputResult -Id 'defender-storage-scan' -Engine)))
                (Get-ScoreInputRecordEntry -Stage 'functional' -ModuleResult @((Get-ScoreInputResult -Stage 'functional' -Id 'functional-probes')))
            )
            $score = Get-EngineScore -Built (Get-Built -Record $record -Descriptor @())
            if ($case.Fail) {
                $score.overallResult | Should -BeExactly 'fail'
                $score.reasons | Should -Contain 'stage-gate-failed:protect'
            }
            else {
                $score.reasons | Should -Not -Contain 'stage-gate-failed:protect'
                $score.overallResult | Should -Not -BeExactly 'fail'
            }
        }
    }

    It 'gives the reason stage-gate-failed:score for a failed gate of the pool call' {
        $record = @(Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @((Get-ScoreInputResult -Stage 'restore' -Id 'restore-verify')))
        $built = Get-Built -Record $record -Pool (Get-ScoreInputPool -GateOutcome 'failed')
        (Get-EngineScore -Built $built).reasons | Should -Contain 'stage-gate-failed:score'
    }
}

Describe 'the output of the builder feeds the engine: self-reported scores' {
    It 'changes no number when a record carries a scores object, and lists it as ignored' {
        $scores = @{ dataHealth = 0.1; infraHealth = 0.1; recoveryHealth = 0.1; securityHealth = 0.1 }
        $with = Get-Built -Record @(
            (Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @((Get-ScoreInputResult -Stage 'restore' -Id 'restore-verify')) -Scores $scores)
            (Get-ScoreInputRecordEntry -Stage 'integrity' -Scores $scores)
        )
        $without = Get-Built -Record @((Get-ScoreInputRecordEntry -Stage 'restore' -ModuleResult @((Get-ScoreInputResult -Stage 'restore' -Id 'restore-verify'))))
        $scoreWith = Get-EngineScore -Built $with
        $scoreWithout = Get-EngineScore -Built $without
        foreach ($name in 'dataHealth', 'infraHealth', 'recoveryHealth', 'securityHealth', 'overall') { $scoreWith.$name | Should -Be $scoreWithout.$name -Because $name }
        $scoreWith.reasons | Should -Contain 'ignored:self-reported-scores:integrity'
        $scoreWithout.reasons | Should -Not -Contain 'ignored:self-reported-scores:integrity'
    }
}
