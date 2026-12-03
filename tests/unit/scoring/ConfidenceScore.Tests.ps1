#Requires -Version 7.4
#Requires -Modules Pester

<#
.SYNOPSIS
    Pester 5 unit tests for ConfidenceScore.psm1: the Get-ConfidenceScore pure function.
#>

BeforeAll {
    $modulePath = Join-Path $PSScriptRoot '..' '..' '..' 'src' 'scripts' 'dr-pipeline' 'lib' 'ConfidenceScore.psm1'
    Import-Module $modulePath -Force
}

Describe 'Get-ConfidenceScore' {

    Context 'with all-perfect scores' {
        It 'returns overall = 100' {
            $result = Get-ConfidenceScore -Dimensions @{
                dataHealth     = 1.0
                infraHealth    = 1.0
                recoveryHealth = 1.0
                securityHealth = 1.0
            }
            $result.overall | Should -Be 100.0
            $result.pass | Should -BeTrue
            $result.grade | Should -Be 'Excellent'
        }
    }

    Context 'with all-zero scores' {
        It 'returns overall = 0' {
            $result = Get-ConfidenceScore -Dimensions @{
                dataHealth     = 0.0
                infraHealth    = 0.0
                recoveryHealth = 0.0
                securityHealth = 0.0
            }
            $result.overall | Should -Be 0.0
            $result.pass | Should -BeFalse
            $result.grade | Should -Be 'Poor'
        }
    }

    Context 'with fixture-like scores (above 70 threshold)' {
        It 'passes with grade Good or Excellent' {
            # Based on functional-pass fixture: data=0.90, infra=0.92, recovery=0.88, security=0.85
            $result = Get-ConfidenceScore -Dimensions @{
                dataHealth     = 0.90
                infraHealth    = 0.92
                recoveryHealth = 0.88
                securityHealth = 0.85
            }
            $result.overall | Should -BeGreaterOrEqual 70
            $result.pass | Should -BeTrue
            $result.grade | Should -BeIn @('Good', 'Excellent')
        }
    }

    Context 'with mixed scores just above threshold' {
        It 'passes with overall >= 70' {
            $result = Get-ConfidenceScore -Dimensions @{
                dataHealth     = 0.70
                infraHealth    = 0.70
                recoveryHealth = 0.70
                securityHealth = 0.70
            }
            $result.overall | Should -Be 70.0
            $result.pass | Should -BeTrue
            $result.grade | Should -Be 'Good'
        }
    }

    Context 'with mixed scores just below threshold' {
        It 'fails with overall < 70' {
            $result = Get-ConfidenceScore -Dimensions @{
                dataHealth     = 0.69
                infraHealth    = 0.69
                recoveryHealth = 0.69
                securityHealth = 0.69
            }
            $result.overall | Should -BeLessThan 70
            $result.pass | Should -BeFalse
        }
    }

    Context 'with weighted dimensions' {
        It 'applies default weights correctly (data=0.30, infra=0.20, recovery=0.30, security=0.20)' {
            $result = Get-ConfidenceScore -Dimensions @{
                dataHealth     = 1.0
                infraHealth    = 0.0
                recoveryHealth = 1.0
                securityHealth = 0.0
            }
            # 1.0*0.30 + 0.0*0.20 + 1.0*0.30 + 0.0*0.20 = 0.60, which is 60.0
            $result.overall | Should -Be 60.0
            $result.pass | Should -BeFalse
            $result.grade | Should -Be 'Fair'
        }
    }

    Context 'with custom weights' {
        It 'uses custom weights when provided' {
            $result = Get-ConfidenceScore -Dimensions @{
                dataHealth     = 1.0
                infraHealth    = 0.0
                recoveryHealth = 0.0
                securityHealth = 0.0
            } -Weights @{
                dataHealth     = 1.0
                infraHealth    = 0.0
                recoveryHealth = 0.0
                securityHealth = 0.0
            }
            $result.overall | Should -Be 100.0
        }
    }

    Context 'with PSCustomObject input (from ConvertFrom-Json)' {
        It 'accepts PSCustomObject dimensions' {
            $dims = [PSCustomObject]@{
                dataHealth     = 0.95
                infraHealth    = 0.80
                recoveryHealth = 0.90
                securityHealth = 0.75
            }
            $result = Get-ConfidenceScore -Dimensions $dims
            $result.overall | Should -BeGreaterThan 0
            $result.pass | Should -BeTrue
        }
    }

    Context 'grade boundaries' {
        It 'returns Excellent at 85' {
            $result = Get-ConfidenceScore -Dimensions @{
                dataHealth     = 0.85
                infraHealth    = 0.85
                recoveryHealth = 0.85
                securityHealth = 0.85
            }
            $result.overall | Should -Be 85.0
            $result.grade | Should -Be 'Excellent'
        }

        It 'returns Fair between 50 and 69.9' {
            $result = Get-ConfidenceScore -Dimensions @{
                dataHealth     = 0.55
                infraHealth    = 0.55
                recoveryHealth = 0.55
                securityHealth = 0.55
            }
            $result.overall | Should -Be 55.0
            $result.grade | Should -Be 'Fair'
        }
    }

    Context 'fail-closed on missing dimension' {
        It 'throws when dataHealth is missing' {
            { Get-ConfidenceScore -Dimensions @{
                infraHealth    = 0.90
                recoveryHealth = 0.90
                securityHealth = 0.90
            } } | Should -Throw '*Missing dimension*dataHealth*'
        }

        It 'throws when recoveryHealth is missing' {
            { Get-ConfidenceScore -Dimensions @{
                dataHealth     = 0.90
                infraHealth    = 0.90
                securityHealth = 0.90
            } } | Should -Throw '*Missing dimension*recoveryHealth*'
        }
    }

    Context 'fail-closed on null dimension' {
        It 'throws when a dimension is null' {
            { Get-ConfidenceScore -Dimensions @{
                dataHealth     = $null
                infraHealth    = 0.90
                recoveryHealth = 0.90
                securityHealth = 0.90
            } } | Should -Throw '*null*'
        }
    }

    Context 'fail-closed on out-of-range dimension' {
        It 'throws when a dimension exceeds 1.0' {
            { Get-ConfidenceScore -Dimensions @{
                dataHealth     = 1.5
                infraHealth    = 0.90
                recoveryHealth = 0.90
                securityHealth = 0.90
            } } | Should -Throw '*out of range*'
        }

        It 'throws when a dimension is negative' {
            { Get-ConfidenceScore -Dimensions @{
                dataHealth     = -0.1
                infraHealth    = 0.90
                recoveryHealth = 0.90
                securityHealth = 0.90
            } } | Should -Throw '*out of range*'
        }
    }

    Context 'fail-closed on invalid weights' {
        It 'throws when weights do not sum to 1.0' {
            { Get-ConfidenceScore -Dimensions @{
                dataHealth     = 0.90
                infraHealth    = 0.90
                recoveryHealth = 0.90
                securityHealth = 0.90
            } -Weights @{
                dataHealth     = 0.50
                infraHealth    = 0.50
                recoveryHealth = 0.50
                securityHealth = 0.50
            } } | Should -Throw '*sum to 1.0*'
        }
    }

    Context 'output structure' {
        It 'returns all expected properties' {
            $result = Get-ConfidenceScore -Dimensions @{
                dataHealth     = 0.80
                infraHealth    = 0.80
                recoveryHealth = 0.80
                securityHealth = 0.80
            }
            $result.PSObject.Properties.Name | Should -Contain 'dataHealth'
            $result.PSObject.Properties.Name | Should -Contain 'infraHealth'
            $result.PSObject.Properties.Name | Should -Contain 'recoveryHealth'
            $result.PSObject.Properties.Name | Should -Contain 'securityHealth'
            $result.PSObject.Properties.Name | Should -Contain 'overall'
            $result.PSObject.Properties.Name | Should -Contain 'grade'
            $result.PSObject.Properties.Name | Should -Contain 'pass'
        }
    }

    Context 'determinism' {
        It 'returns identical results for identical inputs' {
            $dims = @{
                dataHealth     = 0.88
                infraHealth    = 0.92
                recoveryHealth = 0.75
                securityHealth = 0.81
            }
            $r1 = Get-ConfidenceScore -Dimensions $dims
            $r2 = Get-ConfidenceScore -Dimensions $dims
            $r1.overall | Should -Be $r2.overall
            $r1.grade | Should -Be $r2.grade
            $r1.pass | Should -Be $r2.pass
        }
    }
}
