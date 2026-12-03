#Requires -Version 7.4

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'stage-modules' 'score' 'grafana-rollup.ps1'
    $script:TemplatePath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'rollups' 'grafana' 'forge-recoverability.dashboard.json'
    $script:DescriptorPath = Join-Path $script:RepoRoot 'src' 'manifests' 'catalog' 'stage-modules' 'score' 'grafana-rollup.json'
    $script:DescriptorSchema = Join-Path $script:RepoRoot 'src' 'manifests' 'schema' 'stage-module-descriptor.schema.json'
    Import-Module (Join-Path $script:RepoRoot 'src' 'scripts' 'dr-pipeline' 'lib' 'StageModule.Common.psm1')

    function New-GrafanaContext {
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

Describe 'grafana-rollup offline renderer' {
    BeforeEach {
        Mock az { throw 'The Grafana roll-up must never call Azure CLI.' }
    }

    It 'renders the Forge dashboard offline with the workspace id and a valid stage-module result' {
        $output = Join-Path $TestDrive 'grafana-output'
        $workspace = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-forge-demo/providers/Microsoft.OperationalInsights/workspaces/forge-demo'

        $result = @(& $script:ModulePath -Context (New-GrafanaContext) -Options @{
                outputFolder = $output
                workspaceResourceId = $workspace
            })

        $result | Should -HaveCount 1
        $result[0].stage | Should -BeExactly 'score'
        $result[0].module.id | Should -BeExactly 'grafana-rollup'
        $result[0].module.class | Should -BeExactly 'evidence-exporter'
        $result[0].module.maturity | Should -BeExactly 'ga'
        $result[0].coverage.state | Should -BeExactly 'complete'
        $result[0].coverage.scope.unit | Should -BeExactly 'dashboard'
        $result[0].coverage.scope.total | Should -Be 1
        $result[0].coverage.scope.inspected | Should -Be 1
        @($result[0].findings | Where-Object { $_.severity -notin @('info', 'low') }) | Should -HaveCount 0
        ($result[0].findings.remediation -join "`n") | Should -Match 'forge-recoverability\.dashboard\.json'
        (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue

        $renderedPath = Join-Path $output 'forge-recoverability.dashboard.json'
        $renderedPath | Should -Exist
        (Get-Item -LiteralPath $renderedPath).Length | Should -BeLessThan 262144
        $template = [System.IO.File]::ReadAllText($script:TemplatePath)
        $rendered = [System.IO.File]::ReadAllText($renderedPath)
        $template | Should -Not -Match '00000000-0000-0000-0000-000000000001'
        $rendered | Should -Match ([regex]::Escape($workspace))
        Test-Json -Json $rendered | Should -BeTrue
        Should -Invoke az -Times 0 -Exactly
    }

    It 'uses only BCDRValidationResult_CL and guards every optional column with column_ifexists' {
        $output = Join-Path $TestDrive 'grafana-query-output'
        $workspace = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-forge-demo/providers/Microsoft.OperationalInsights/workspaces/forge-demo'
        $null = & $script:ModulePath -Context (New-GrafanaContext) -Options @{
            outputFolder = $output
            workspaceResourceId = $workspace
        }
        $dashboard = ConvertFrom-Json -InputObject ([System.IO.File]::ReadAllText((Join-Path $output 'forge-recoverability.dashboard.json'))) -Depth 40
        $query = @($dashboard.panels | ForEach-Object { $_.targets } | Where-Object { $null -ne $_.azureLogAnalytics } | ForEach-Object { [string]$_.azureLogAnalytics.query })

        $query | Should -HaveCount 4
        foreach ($text in $query) {
            $text | Should -Match '\bBCDRValidationResult_CL\b'
            $text | Should -Match 'TimeGenerated'
            $text | Should -Match '\$__timeFrom'
            $text | Should -Match '\$__timeTo'
            @([regex]::Matches($text, '\b[A-Za-z][A-Za-z0-9_]*_CL\b') | ForEach-Object { $_.Value } | Sort-Object -Unique) | Should -Be @('BCDRValidationResult_CL')
            foreach ($column in @('OverallResult', 'MeasuredRto', 'MeasuredRpo', 'ValidationId')) {
                if ($text -match $column) { $text | Should -Match "column_ifexists\(\s*'$column'" }
            }
        }
        $allQueries = $query -join "`n"
        $allQueries | Should -Match 'recoverability state'
        $allQueries | Should -Match 'measured RTO'
        $allQueries | Should -Match 'measured RPO'
        $allQueries | Should -Match 'drill results over time'
        $stateQuery = @($query | Where-Object { $_ -match 'recoverability state' })
        $stateQuery | Should -HaveCount 1
        $stateQuery[0] | Should -Match "Result.*'proven'"
        $stateQuery[0] | Should -Match "Result.*'failing'"
        $stateQuery[0] | Should -Match "Result.*'partial'"
        $stateQuery[0] | Should -Match "'missed'"
        $stateQuery[0] | Should -Match "'met'"
        $stateQuery[0] | Should -Match 'arg_max\(TimeGenerated'
        Should -Invoke az -Times 0 -Exactly
    }

    It 'fails closed on a missing or non-resource workspace id and writes nothing' {
        $output = Join-Path $TestDrive 'invalid-output'
        $result = @(& $script:ModulePath -Context (New-GrafanaContext) -Options @{
                outputFolder = $output
                workspaceResourceId = 'not-a-workspace-resource-id'
            })

        $result | Should -HaveCount 1
        $result[0].coverage.state | Should -BeExactly 'unavailable'
        $result[0].coverage.reason | Should -BeExactly 'customer-config'
        (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
        $output | Should -Not -Exist
        Should -Invoke az -Times 0 -Exactly
    }

    It 'returns a customer-config preflight row and writes nothing' {
        $output = Join-Path $TestDrive 'preflight-output'
        $workspace = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-forge-demo/providers/Microsoft.OperationalInsights/workspaces/forge-demo'
        $row = @(& $script:ModulePath -Context (New-GrafanaContext) -Options @{
                outputFolder = $output
                workspaceResourceId = $workspace
            } -Preflight)

        $row | Should -HaveCount 1
        $row[0].id | Should -BeExactly 'customer-config'
        $row[0].kind | Should -BeExactly 'customer-config'
        $row[0].ok | Should -BeTrue
        $output | Should -Not -Exist
        Should -Invoke az -Times 0 -Exactly
    }

    It 'honors WhatIf with a valid not-applicable stage-module result and no file' {
        $output = Join-Path $TestDrive 'whatif-output'
        $workspace = '/subscriptions/00000000-0000-0000-0000-000000000001/resourceGroups/rg-forge-demo/providers/Microsoft.OperationalInsights/workspaces/forge-demo'
        $result = @(& $script:ModulePath -Context (New-GrafanaContext) -Options @{
                outputFolder = $output
                workspaceResourceId = $workspace
            } -WhatIf)

        $result | Should -HaveCount 1
        $result[0].coverage.state | Should -BeExactly 'not-applicable'
        $result[0].coverage.reason | Should -BeExactly 'whatif'
        (Test-StageModuleResult -Result $result[0]).Valid | Should -BeTrue
        $output | Should -Not -Exist
        Should -Invoke az -Times 0 -Exactly
    }

    It 'contains no Azure command or scan REST door' {
        $text = [System.IO.File]::ReadAllText($script:ModulePath)
        $text | Should -Not -Match '\bInvoke-ScanAzRest\b'
        $text | Should -Not -Match '(^|[^A-Za-z0-9_])az\s'
        $text | Should -Not -Match '\baz grafana\b'
    }

    It 'has the available GA descriptor with off, advisory defaults and no identity role' {
        $script:DescriptorPath | Should -Exist
        $json = [System.IO.File]::ReadAllText($script:DescriptorPath)
        Test-Json -Json $json -Schema ([System.IO.File]::ReadAllText($script:DescriptorSchema)) | Should -BeTrue
        $descriptor = ConvertFrom-Json -InputObject $json -Depth 30

        $descriptor.stage | Should -BeExactly 'score'
        $descriptor.class | Should -BeExactly 'evidence-exporter'
        $descriptor.maturity | Should -BeExactly 'ga'
        $descriptor.status | Should -BeExactly 'available'
        $descriptor.native | Should -BeTrue
        $descriptor.identityRoles | Should -HaveCount 0
        @($descriptor.prerequisites | Where-Object { $_.kind -eq 'customer-config' }) | Should -HaveCount 1
        ($descriptor.prerequisites.description -join "`n") | Should -Match 'Standard-tier Azure Managed Grafana'
        ($descriptor.prerequisites.description -join "`n") | Should -Match 'Essential'
        ($descriptor.prerequisites.description -join "`n") | Should -Match 'customer-run Grafana'
        foreach ($cellType in @('validation-twin', 'recovery-twin-ephemeral', 'recovery-twin-persistent', 'forensic', 'analytics')) {
            $default = $descriptor.defaults.byCellType.$cellType
            $default.enabled | Should -BeFalse
            $default.mode | Should -BeExactly 'advisory'
            $default.required | Should -BeFalse
        }
    }
}
