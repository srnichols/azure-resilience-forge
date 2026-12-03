#Requires -Version 7.4

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'resiliency-posture.ps1'
    $script:SchemaPath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'schema' 'resiliency-capture.schema.json'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'protect' 'resiliency-posture.json'
    $script:DescriptorSchema = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    $script:DefaultCapturePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'protect' 'resiliency-posture.capture.json'
    $script:FixtureRoot = Join-Path $script:RepoRoot 'tests' 'stage-surfaces' 'fixtures' 'resiliency'
    . (Join-Path $script:RepoRoot 'tests' 'core-security' '_common.ps1')
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'ScanEngine.Common.psm1')
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'StageModule.Common.psm1')

    function New-ResiliencyContext {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
        [CmdletBinding()]
        [OutputType([pscustomobject])]
        param()

        [pscustomobject]@{
            RunId = 'dr-test'
            SubscriptionId = '00000000-0000-0000-0000-000000000001'
            Manifest = [pscustomobject]@{}
            DeadlineUtc = [datetime]::UtcNow.AddMinutes(5)
        }
    }
}

Describe 'resiliency-posture shape gate' {
    BeforeEach {
        Mock Invoke-ScanAzRest -MockWith {
            throw 'The shape gate must fail before any Azure read.'
        }
    }

    It 'has the entrypoint and closed capture schema' {
        $script:ModulePath | Should -Exist
        $script:SchemaPath | Should -Exist
        $schema = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText($script:SchemaPath)) -Depth 30
        $schema.additionalProperties | Should -BeFalse
    }

    It 'has only valid, leak-clean documentation fixtures' {
        $fixture = @(Get-ChildItem -LiteralPath $script:FixtureRoot -File -Filter '*.json')
        $fixture.Count | Should -BeGreaterOrEqual 3
        foreach ($file in $fixture) {
            $text = [System.IO.File]::ReadAllText($file.FullName)
            Test-Json -Json $text | Should -BeTrue
            @(Get-FixtureLeak -Text $text) | Should -HaveCount 0
        }
    }

    It 'returns unavailable(shape-unconfirmed) before any read when the capture is missing' {
        $missing = Join-Path $TestDrive 'missing.json'
        $result = @(& $script:ModulePath -Context (New-ResiliencyContext) -Options @{ capturePath = $missing })

        $result | Should -HaveCount 1
        $result[0].stage | Should -BeExactly 'protect'
        $result[0].module.id | Should -BeExactly 'resiliency-posture'
        $result[0].coverage.state | Should -BeExactly 'unavailable'
        $result[0].coverage.reason | Should -BeExactly 'shape-unconfirmed'
        $validation = Test-StageModuleResult -Result $result[0]
        $validation.Valid | Should -BeTrue
        @($validation.Warnings) | Should -HaveCount 0
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly
    }

    It 'returns a shape-unconfirmed preflight row and still makes no read' {
        $missing = Join-Path $TestDrive 'missing.json'
        $row = @(& $script:ModulePath -Context (New-ResiliencyContext) -Options @{ capturePath = $missing } -Preflight)

        $row | Should -HaveCount 1
        $row[0].id | Should -BeExactly 'shape-unconfirmed'
        $row[0].kind | Should -BeExactly 'customer-config'
        $row[0].ok | Should -BeFalse
        $row[0].message | Should -Match 'shape'
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly
    }

    It 'reads a valid capture as GET and returns counts and resource types only' {
        $capture = Join-Path $script:RepoRoot 'tests' 'stage-surfaces' 'fixtures' 'resiliency' 'capture.valid.json'
        Mock Invoke-ScanAzRest -MockWith {
            [pscustomobject]@{
                value = @([pscustomobject]@{ name = 'assignment-one'; properties = [pscustomobject]@{} })
            }
        } -ParameterFilter {
            $Method -ceq 'GET' -and
            $Uri -ceq '/providers/Microsoft.AzureResilienceManagement/goalAssignments?api-version=2026-08-31-preview'
        }
        Mock Invoke-ScanAzRest -MockWith {
            [pscustomobject]@{
                value = @(
                    [pscustomobject]@{
                        type = 'Microsoft.Compute/virtualMachines'
                        properties = [pscustomobject]@{
                            provisioningState = 'Succeeded'
                            zonalResiliency = 'Enabled'
                            highAvailability = 'Enabled'
                            disasterRecovery = 'Enabled'
                            attestation = 'Confirmed'
                        }
                    }
                    [pscustomobject]@{
                        type = 'Microsoft.Storage/storageAccounts'
                        properties = [pscustomobject]@{
                            provisioningState = 'Succeeded'
                            zonalResiliency = 'NotApplicable'
                            highAvailability = 'Enabled'
                            disasterRecovery = 'Disabled'
                            attestation = 'Confirmed'
                        }
                    }
                )
            }
        } -ParameterFilter {
            $Method -ceq 'GET' -and
            $Uri -ceq '/providers/Microsoft.AzureResilienceManagement/goalAssignments/assignment-one/goalResources?api-version=2026-08-31-preview'
        }

        $result = @(& $script:ModulePath -Context (New-ResiliencyContext) -Options @{ capturePath = $capture })

        $result | Should -HaveCount 1
        $result[0].coverage.state | Should -BeExactly 'complete'
        $result[0].coverage.scope.total | Should -Be 2
        $result[0].coverage.scope.inspected | Should -Be 2
        $result[0].findings.resourceRef | Should -Contain 'Microsoft.Compute/virtualMachines'
        $result[0].findings.resourceRef | Should -Contain 'Microsoft.Storage/storageAccounts'
        @($result[0].findings | Where-Object { $_.severity -notin @('low', 'info') }) | Should -HaveCount 0
        (ConvertTo-Json -InputObject $result[0] -Depth 20 -Compress) | Should -Not -Match 'assignment-one'
        $validation = Test-StageModuleResult -Result $result[0]
        $validation.Valid | Should -BeTrue
        @($validation.Warnings) | Should -HaveCount 0
        Should -Invoke Invoke-ScanAzRest -Times 2 -Exactly
        Should -Invoke Invoke-ScanAzRest -Times 2 -Exactly -ParameterFilter { $Method -ceq 'GET' }
        Should -Invoke Invoke-ScanAzRest -Times 1 -Exactly -ParameterFilter {
            $Uri -ceq '/providers/Microsoft.AzureResilienceManagement/goalAssignments?api-version=2026-08-31-preview' -and
            $UriParameter['$top'] -ceq '5'
        }
        Should -Invoke Invoke-ScanAzRest -Times 1 -Exactly -ParameterFilter {
            $Uri -ceq '/providers/Microsoft.AzureResilienceManagement/goalAssignments/assignment-one/goalResources?api-version=2026-08-31-preview' -and
            $UriParameter['$top'] -ceq '100'
        }
    }

    It 'rejects schema, property and identifier problems at the shape gate with no call or leaked value' {
        $base = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $script:FixtureRoot 'capture.valid.json'))) -Depth 30
        $cases = @(
            @{ Problem = 'invalid-capture'; Apply = { param($Capture) $Capture | Add-Member -NotePropertyName 'rawResponse' -NotePropertyValue 'customer-private-name' } }
            @{ Problem = 'missing-read-properties'; Apply = { param($Capture) $Capture.goalResource.properties = @($Capture.goalResource.properties | Where-Object { $_ -cne 'attestation' }) } }
            @{ Problem = 'missing-read-properties'; Apply = { param($Capture) $Capture.goalResource.properties = @($Capture.goalResource.properties | Where-Object { $_ -cne 'type' }) } }
            @{ Problem = 'missing-assignment-properties'; Apply = { param($Capture) $Capture.goalAssignment.properties = @('properties') } }
            @{ Problem = 'identifier-leak'; Apply = { param($Capture) $Capture.resourcePath = '/providers/Microsoft.AzureResilienceManagement/goalAssignments/00000000-0000-0000-0000-000000000001/goalResources' } }
            @{ Problem = 'resource-name-leak'; Apply = { param($Capture) $Capture.resourcePath = '/providers/Microsoft.AzureResilienceManagement/goalAssignments/customer-assignment/goalResources' } }
            @{ Problem = 'action-path'; Apply = { param($Capture) $Capture.resourcePath = '/providers/Microsoft.AzureResilienceManagement/goalAssignments/{goalAssignmentName}/refresh' } }
        )

        $index = 0
        foreach ($case in $cases) {
            $index++
            $capture = ConvertFrom-Json -InputObject (ConvertTo-Json -InputObject $base -Depth 30) -Depth 30
            & $case.Apply $capture
            $path = Join-Path $TestDrive "capture-$index.json"
            [System.IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $capture -Depth 30), [System.Text.UTF8Encoding]::new($false))

            $result = @(& $script:ModulePath -Context (New-ResiliencyContext) -Options @{ capturePath = $path })

            $result | Should -HaveCount 1
            $result[0].coverage.state | Should -BeExactly 'unavailable'
            $result[0].coverage.reason | Should -BeExactly 'shape-unconfirmed'
            ($result[0].findings.title -join "`n") | Should -Match $case.Problem
            (ConvertTo-Json -InputObject $result[0] -Depth 20 -Compress) | Should -Not -Match '00000000-0000-0000-0000-000000000001|customer-assignment|customer-private-name'
            (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
        }
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly
    }

    It 'lists a confirmed shape preflight without reading assignments or resources' {
        $capture = Join-Path $script:FixtureRoot 'capture.valid.json'
        $row = @(& $script:ModulePath -Context (New-ResiliencyContext) -Options @{ capturePath = $capture } -Preflight)

        $row | Should -HaveCount 1
        $row[0].id | Should -BeExactly 'shape-unconfirmed'
        $row[0].ok | Should -BeTrue
        $row[0].kind | Should -BeExactly 'customer-config'
        Should -Invoke Invoke-ScanAzRest -Times 0 -Exactly
    }

    It 'returns unavailable(customer-config) when the confirmed provider lists no assignment' {
        $capture = Join-Path $script:FixtureRoot 'capture.valid.json'
        Mock Invoke-ScanAzRest -MockWith { [pscustomobject]@{ value = @() } } -ParameterFilter {
            $Method -ceq 'GET' -and $Uri -ceq '/providers/Microsoft.AzureResilienceManagement/goalAssignments?api-version=2026-08-31-preview'
        }

        $result = @(& $script:ModulePath -Context (New-ResiliencyContext) -Options @{ capturePath = $capture })

        $result | Should -HaveCount 1
        $result[0].coverage.state | Should -BeExactly 'unavailable'
        $result[0].coverage.reason | Should -BeExactly 'customer-config'
        (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
        Should -Invoke Invoke-ScanAzRest -Times 1 -Exactly
    }

    It 'maps an HTTP 403 to unavailable(role) without echoing the service answer' {
        $capture = Join-Path $script:FixtureRoot 'capture.valid.json'
        $record = [System.Management.Automation.ErrorRecord]::new(
            [ScanAzRestFailed]::new(1, 403, 'AuthorizationFailed', [string[]]@(), 'private service answer'),
            'ScanAzRestFailed',
            [System.Management.Automation.ErrorCategory]::PermissionDenied,
            $null)
        Mock Invoke-ScanAzRest -MockWith ({ throw $record }.GetNewClosure())

        $result = @(& $script:ModulePath -Context (New-ResiliencyContext) -Options @{ capturePath = $capture })

        $result[0].coverage.state | Should -BeExactly 'unavailable'
        $result[0].coverage.reason | Should -BeExactly 'role'
        (ConvertTo-Json -InputObject $result[0] -Depth 20 -Compress) | Should -Not -Match 'private service answer|AuthorizationFailed'
        (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
        Should -Invoke Invoke-ScanAzRest -Times 1 -Exactly
    }

    It 'maps an unregistered provider to not-applicable' {
        $capture = Join-Path $script:FixtureRoot 'capture.valid.json'
        $record = [System.Management.Automation.ErrorRecord]::new(
            [ScanAzRestFailed]::new(1, 409, 'MissingSubscriptionRegistration', [string[]]@(), 'private provider answer'),
            'ScanAzRestFailed',
            [System.Management.Automation.ErrorCategory]::InvalidOperation,
            $null)
        Mock Invoke-ScanAzRest -MockWith ({ throw $record }.GetNewClosure())

        $result = @(& $script:ModulePath -Context (New-ResiliencyContext) -Options @{ capturePath = $capture })

        $result[0].coverage.state | Should -BeExactly 'not-applicable'
        $result[0].coverage.reason | Should -BeExactly 'customer-config'
        (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
        Should -Invoke Invoke-ScanAzRest -Times 1 -Exactly
    }

    It 'bounds assignments and resources and reports partial when either cap truncates the read' {
        $capture = Join-Path $script:FixtureRoot 'capture.valid.json'
        Mock Invoke-ScanAzRest -MockWith {
            [pscustomobject]@{ value = @([pscustomobject]@{ name = 'assignment-one' }, [pscustomobject]@{ name = 'assignment-two' }) }
        } -ParameterFilter { $Method -ceq 'GET' -and $Uri -like '*/goalAssignments?api-version=*' }
        Mock Invoke-ScanAzRest -MockWith {
            [pscustomobject]@{
                value = @(
                    [pscustomobject]@{
                        type = 'Microsoft.Compute/virtualMachines'
                        properties = [pscustomobject]@{ provisioningState = 'Succeeded'; zonalResiliency = 'Enabled'; highAvailability = 'Enabled'; disasterRecovery = 'Enabled'; attestation = 'Confirmed' }
                    }
                    [pscustomobject]@{
                        type = 'Microsoft.Storage/storageAccounts'
                        properties = [pscustomobject]@{ provisioningState = 'Succeeded'; zonalResiliency = 'Enabled'; highAvailability = 'Enabled'; disasterRecovery = 'Enabled'; attestation = 'Confirmed' }
                    }
                )
            }
        } -ParameterFilter { $Method -ceq 'GET' -and $Uri -like '*/goalAssignments/assignment-one/goalResources?api-version=*' }

        $result = @(& $script:ModulePath -Context (New-ResiliencyContext) -Options @{
                capturePath = $capture
                maxAssignments = 1
                maxResources = 1
            })

        $result[0].coverage.state | Should -BeExactly 'partial'
        $result[0].coverage.scope.unit | Should -BeExactly 'resiliency-item'
        $result[0].coverage.scope.total | Should -Be 2
        $result[0].coverage.scope.inspected | Should -Be 1
        $result[0].coverage.scope.skipped | Should -Be 1
        (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
        Should -Invoke Invoke-ScanAzRest -Times 2 -Exactly
        Should -Invoke Invoke-ScanAzRest -Times 1 -Exactly -ParameterFilter { $UriParameter['$top'] -ceq '1' -and $Uri -like '*/goalAssignments?api-version=*' }
        Should -Invoke Invoke-ScanAzRest -Times 1 -Exactly -ParameterFilter { $UriParameter['$top'] -ceq '1' -and $Uri -like '*/goalResources?api-version=*' }
    }

    It 'counts a malformed resource exactly once in the partial scope' {
        $capture = Join-Path $script:FixtureRoot 'capture.valid.json'
        Mock Invoke-ScanAzRest -MockWith {
            [pscustomobject]@{ value = @([pscustomobject]@{ name = 'assignment-one' }) }
        } -ParameterFilter { $Method -ceq 'GET' -and $Uri -like '*/goalAssignments?api-version=*' }
        Mock Invoke-ScanAzRest -MockWith {
            [pscustomobject]@{ value = @([pscustomobject]@{ type = ''; properties = [pscustomobject]@{} }) }
        } -ParameterFilter { $Method -ceq 'GET' -and $Uri -like '*/goalResources?api-version=*' }

        $result = @(& $script:ModulePath -Context (New-ResiliencyContext) -Options @{ capturePath = $capture })

        $result[0].coverage.state | Should -BeExactly 'partial'
        $result[0].coverage.scope.total | Should -Be 1
        $result[0].coverage.scope.inspected | Should -Be 0
        $result[0].coverage.scope.failed | Should -Be 1
        $result[0].coverage.scope.total | Should -Be ($result[0].coverage.scope.inspected + $result[0].coverage.scope.skipped + $result[0].coverage.scope.timedOut + $result[0].coverage.scope.failed)
    }

    It 'reports incomplete coverage when a continuation remains unobserved' {
        $capture = Join-Path $script:FixtureRoot 'capture.valid.json'
        Mock Invoke-ScanAzRest -MockWith {
            [pscustomobject]@{ value = @([pscustomobject]@{ name = 'assignment-one' }) }
        } -ParameterFilter { $Method -ceq 'GET' -and $Uri -like '*/goalAssignments?api-version=*' }
        Mock Invoke-ScanAzRest -MockWith {
            [pscustomobject]@{
                value = @([pscustomobject]@{
                    type = 'Microsoft.Compute/virtualMachines'
                    properties = [pscustomobject]@{
                        provisioningState = 'Succeeded'
                        zonalResiliency = 'Enabled'
                        highAvailability = 'Enabled'
                        disasterRecovery = 'Enabled'
                        attestation = 'Confirmed'
                    }
                })
                nextLink = 'https://management.azure.com/continuation?token=fixture'
            }
        } -ParameterFilter { $Method -ceq 'GET' -and $Uri -like '*/goalResources?api-version=*' }

        $result = @(& $script:ModulePath -Context (New-ResiliencyContext) -Options @{ capturePath = $capture })

        $result[0].coverage.state | Should -BeExactly 'partial'
        $result[0].coverage.scope.total | Should -BeGreaterThan $result[0].coverage.scope.inspected
        $result[0].coverage.scope.skipped | Should -BeGreaterOrEqual 1
        $result[0].coverage.fraction | Should -BeLessThan 1.0
    }

    It 'contains no Advisor dependency, write verb or action-segment request' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Not -Match 'Advisor|advisor-signal|Invoke-AdvisorSignal'
        $text | Should -Not -Match '\bPUT\b|\bPOST\b|\bPATCH\b|\bDELETE\b'
        $text | Should -Not -Match '/(?:refresh|update|recommend-capacity)(?:[/?]|$)'
    }

    It 'has the planned, in-development, opt-in descriptor while no default capture is committed' {
        $script:DescriptorPath | Should -Exist
        $json = [System.IO.File]::ReadAllText($script:DescriptorPath)
        Test-Json -Json $json -Schema ([System.IO.File]::ReadAllText($script:DescriptorSchema)) | Should -BeTrue
        $descriptor = ConvertFrom-Json -InputObject $json -Depth 30

        $descriptor.stage | Should -BeExactly 'protect'
        $descriptor.class | Should -BeExactly 'protection-posture'
        $descriptor.displayName | Should -BeExactly 'Resiliency in Azure posture (preview)'
        $descriptor.maturity | Should -BeExactly 'planned'
        $descriptor.status | Should -BeExactly 'in-development'
        $descriptor.native | Should -BeTrue
        $descriptor.billing.model | Should -BeExactly 'none'
        $descriptor.prerequisites.id | Should -Contain 'shape-unconfirmed'
        @($descriptor.PSObject.Properties.Name) | Should -Not -Contain 'implementation'
        $descriptor.identityRoles.name | Should -Contain 'Reader'
        $descriptor.identityRoles.name | Should -Contain 'Service Group Reader'
        $script:DefaultCapturePath | Should -Not -Exist
        foreach ($cellType in @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')) {
            $default = $descriptor.defaults.byCellType.$cellType
            $default.enabled | Should -BeFalse
            $default.mode | Should -BeExactly 'advisory'
            $default.required | Should -BeFalse
        }
    }
}
