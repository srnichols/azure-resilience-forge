#Requires -Version 7.4

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:CaptureScript = Join-Path $script:RepoRoot 'tests' 'stage-surfaces' 'Get-ResiliencyCapture.ps1'
    $script:CaptureSchema = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'resiliency-capture.schema.json'
    $script:CommittedCapture = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'resiliency-posture.capture.json'
    . (Join-Path $script:RepoRoot 'tests' 'core-security' '_common.ps1')
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanEngine.Common.psm1')
}

Describe 'Get-ResiliencyCapture owner script' {
    BeforeEach {
        Mock Invoke-ScanAzRest -MockWith {
            throw 'An unfiltered Azure read is forbidden in the capture tests.'
        }
    }

    It 'uses the pinned repository schema id' {
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:CaptureSchema)) -Depth 30
        $schema.'$id' | Should -BeExactly 'https://raw.githubusercontent.com/srnichols/azure-resilience-forge/main/src/scripts/dr-pipeline/schema/resiliency-capture.schema.json'
    }

    It 'supports ShouldProcess and lists the exact GET patterns under WhatIf without a call or write' {
        $command = Get-Command -Name $script:CaptureScript -ErrorAction Stop
        $command.Parameters.Keys | Should -Contain 'WhatIf'
        $output = Join-Path $TestDrive 'capture-whatif.json'

        $listed = @(& $script:CaptureScript -OutFile $output -WhatIf 6>&1 | ForEach-Object { "$_" })

        ($listed -join "`n") | Should -Match 'GET /providers/Microsoft\.AzureResilienceManagement/goalAssignments\?api-version=2026-08-31-preview'
        ($listed -join "`n") | Should -Match 'GET /providers/Microsoft\.AzureResilienceManagement/goalAssignments/\{goalAssignmentName\}/goalResources\?api-version=2026-08-31-preview'
        $output | Should -Not -Exist
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly
    }

    It 'writes only a bounded schema-valid leak-clean summary from mocked GET reads' {
        $output = Join-Path $TestDrive 'capture.json'
        Mock Invoke-ScanAzRest -MockWith {
            [pscustomobject]@{
                value = @(
                    [pscustomobject]@{
                        id = '/providers/Microsoft.AzureResilienceManagement/goalAssignments/assignment-one'
                        name = 'assignment-one'
                        properties = [pscustomobject]@{
                            scope = '/providers/Microsoft.Management/managementGroups/example'
                            goalDefinitionIds = @('goal-one')
                        }
                    }
                )
            }
        } -ParameterFilter {
            $Method -ceq 'GET' -and
            $Uri -ceq '/providers/Microsoft.AzureResilienceManagement/goalAssignments?api-version=2026-08-31-preview'
        }
        Mock Invoke-ScanAzRest -MockWith {
            [pscustomobject]@{
                value = @(
                    [pscustomobject]@{
                        id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-forge-demo/providers/Microsoft.Compute/virtualMachines/forged-vm/providers/Microsoft.AzureResilienceManagement/goalAssignments/assignment-one/goalResources/resource-one'
                        name = 'resource-one'
                        properties = [pscustomobject]@{
                            provisioningState = 'Succeeded'
                            zonalResiliency = 'Enabled'
                            highAvailability = 'Enabled'
                            disasterRecovery = 'Disabled'
                            attestation = 'Confirmed'
                            AcmeConfidentialVm = 'Enabled'
                        }
                    }
                    [pscustomobject]@{
                        id = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-customer/providers/Microsoft.Compute/virtualMachines/customer-vm/providers/Microsoft.AzureResilienceManagement/goalAssignments/assignment-one/goalResources/resource-two'
                        name = 'resource-two'
                        properties = [pscustomobject]@{
                            provisioningState = 'Succeeded'
                            zonalResiliency = 'Enabled'
                            highAvailability = 'Enabled'
                            disasterRecovery = 'Enabled'
                            attestation = 'NotStarted'
                        }
                    }
                )
            }
        } -ParameterFilter {
            $Method -ceq 'GET' -and
            $Uri -ceq '/providers/Microsoft.AzureResilienceManagement/goalAssignments/assignment-one/goalResources?api-version=2026-08-31-preview'
        }

        $null = & $script:CaptureScript -OutFile $output -MaxAssignments 5

        $output | Should -Exist
        $text = [System.IO.File]::ReadAllText($output)
        Test-Json -Json $text -Schema ([System.IO.File]::ReadAllText($script:CaptureSchema)) | Should -BeTrue
        @(Get-FixtureLeak -Text $text) | Should -HaveCount 0
        $text | Should -Not -Match 'assignment-one|resource-one|resource-two|rg-forge-demo|rg-customer|forged-vm|customer-vm|AcmeConfidentialVm'
        $capture = ConvertFrom-Json -InputObject $text -Depth 20
        $capture.goalAssignment.count | Should -Be 1
        $capture.goalResource.count | Should -Be 2
        $capture.goalResource.devOwnedCount | Should -Be 1
        $capture.goalResource.properties | Should -Contain 'provisioningState'
        $capture.goalResource.properties | Should -Contain 'zonalResiliency'
        $capture.goalResource.properties | Should -Contain 'highAvailability'
        $capture.goalResource.properties | Should -Contain 'disasterRecovery'
        $capture.goalResource.properties | Should -Contain 'attestation'
        $capture.statusClasses.ok | Should -Be 2
        Should -Invoke Invoke-ScanAzRest -Times 2 -Exactly
        Should -Invoke Invoke-ScanAzRest -Times 2 -Exactly -ParameterFilter { $Method -ceq 'GET' }
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly -ParameterFilter { $Uri -cmatch '/(?:refresh|update|recommend-capacity)/?$' }
    }

    It 'contains no write verb or action request in the script' {
        $text = [System.IO.File]::ReadAllText($script:CaptureScript)
        $text | Should -Not -Match '\bPUT\b|\bPOST\b|\bPATCH\b|\bDELETE\b'
        $text | Should -Not -Match '\baz\s+(?:create|update|delete|post|patch|put)\b'
        $text | Should -Not -Match '/(?:refresh|update|recommend-capacity)(?:[/?]|$)'
    }

    It 'does not overwrite an existing output without Force or make a call' {
        $output = Join-Path $TestDrive 'existing.json'
        [System.IO.File]::WriteAllText($output, 'existing', [System.Text.UTF8Encoding]::new($false))

        { & $script:CaptureScript -OutFile $output -MaxAssignments 5 } | Should -Throw

        [System.IO.File]::ReadAllText($output) | Should -BeExactly 'existing'
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly
    }

    It 'refuses more than twenty assignments before any read' {
        $output = Join-Path $TestDrive 'too-many.json'

        { & $script:CaptureScript -OutFile $output -MaxAssignments 21 } | Should -Throw

        $output | Should -Not -Exist
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly
    }

    It 'uses one hundred per resource page and preserves only the aggregate count' {
        $output = Join-Path $TestDrive 'paged.json'
        Mock Invoke-ScanAzRest -MockWith {
            [pscustomobject]@{ value = @([pscustomobject]@{ name = 'assignment-fixture'; properties = [pscustomobject]@{} }) }
        } -ParameterFilter {
            $Method -ceq 'GET' -and $Uri -like '*/goalAssignments?api-version=*'
        }
        $firstPage = [System.Collections.Generic.List[object]]::new()
        for ($index = 0; $index -lt 100; $index++) {
            $firstPage.Add([pscustomobject]@{
                    properties = [pscustomobject]@{
                        provisioningState = 'Succeeded'
                        zonalResiliency = 'Enabled'
                        highAvailability = 'Enabled'
                        disasterRecovery = 'Enabled'
                        attestation = 'Confirmed'
                    }
                })
        }
        Mock Invoke-ScanAzRest -MockWith ({
                [pscustomobject]@{
                    value = $firstPage
                    nextLink = 'https://management.azure.com/providers/Microsoft.AzureResilienceManagement/goalAssignments/assignment-fixture/goalResources?api-version=2026-08-31-preview&$skipToken=fixture-page-two'
                }
            }.GetNewClosure()) -ParameterFilter {
            $Method -ceq 'GET' -and $Uri -like '*/goalResources?api-version=*' -and -not $UriParameter.ContainsKey('$skipToken')
        }
        Mock Invoke-ScanAzRest -MockWith {
            [pscustomobject]@{
                value = @([pscustomobject]@{
                        properties = [pscustomobject]@{
                            provisioningState = 'Succeeded'
                            zonalResiliency = 'Enabled'
                            highAvailability = 'Enabled'
                            disasterRecovery = 'Enabled'
                            attestation = 'Confirmed'
                        }
                    })
            }
        } -ParameterFilter {
            $Method -ceq 'GET' -and $Uri -like '*/goalResources?api-version=*' -and $UriParameter.ContainsKey('$skipToken')
        }

        $null = & $script:CaptureScript -OutFile $output -MaxAssignments 1

        $capture = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($output)) -Depth 20
        $capture.goalResource.count | Should -Be 101
        $capture.statusClasses.ok | Should -Be 3
        Test-Json -Json ([System.IO.File]::ReadAllText($output)) -Schema ([System.IO.File]::ReadAllText($script:CaptureSchema)) | Should -BeTrue
        @(Get-FixtureLeak -Text ([System.IO.File]::ReadAllText($output))) | Should -HaveCount 0
        Should -Invoke Invoke-ScanAzRest -Times 3 -Exactly
        Should -Invoke Invoke-ScanAzRest -Times 2 -Exactly -ParameterFilter {
            $Method -ceq 'GET' -and $Uri -like '*/goalResources?api-version=*' -and $UriParameter['$top'] -ceq '100'
        }
    }

    It 'bounds empty continuation pages instead of walking them until the deadline' {
        $output = Join-Path $TestDrive 'empty-pages.json'
        Mock Invoke-ScanAzRest -MockWith {
            [pscustomobject]@{ value = @([pscustomobject]@{ name = 'assignment-fixture'; properties = [pscustomobject]@{} }) }
        } -ParameterFilter { $Method -ceq 'GET' -and $Uri -like '*/goalAssignments?api-version=*' }
        $pageState = [pscustomobject]@{ Count = 0 }
        Mock Invoke-ScanAzRest -MockWith ({
                $pageState.Count++
                if ($pageState.Count -gt 10) { throw 'The continuation page bound was exceeded.' }
                [pscustomobject]@{
                    value = @()
                    nextLink = 'https://management.azure.com/continuation?$skipToken=fixture-{0}' -f $pageState.Count
                }
            }.GetNewClosure()) -ParameterFilter { $Method -ceq 'GET' -and $Uri -like '*/goalResources?api-version=*' }

        $null = & $script:CaptureScript -OutFile $output -MaxAssignments 1

        $capture = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($output)) -Depth 20
        $capture.goalResource.count | Should -Be 0
        Should -Invoke Invoke-ScanAzRest -Times 10 -Exactly -ParameterFilter { $Uri -like '*/goalResources?api-version=*' }
    }

    It 'checks a committed sanitized capture when the owner has provided one' {
        if (-not (Test-Path -LiteralPath $script:CommittedCapture -PathType Leaf)) {
            Set-ItResult -Skipped -Because 'no capture committed'
            return
        }
        $text = [System.IO.File]::ReadAllText($script:CommittedCapture)
        Test-Json -Json $text -Schema ([System.IO.File]::ReadAllText($script:CaptureSchema)) | Should -BeTrue
        @(Get-FixtureLeak -Text $text) | Should -HaveCount 0
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly
    }
}
