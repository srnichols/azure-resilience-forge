#requires -Version 7
#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

BeforeAll {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ModulePath = Join-Path $script:RepoRoot 'src' 'control-plane' 'infra' 'scan-results-access.bicep'
    $script:ControlPath = Join-Path $script:RepoRoot 'src' 'control-plane' 'infra' 'control-plane.bicep'

    function Build-BicepToArm {
        param([Parameter(Mandatory)][string]$Path)

        $outputPath = Join-Path ([IO.Path]::GetTempPath()) ("bicep-$([guid]::NewGuid().ToString('N')).json")
        try {
            $output = @(& az bicep build --file $Path --outfile $outputPath 2>&1)
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $outputPath)) {
                throw "Bicep build failed: $($output -join ' | ')"
            }

            Get-Content -LiteralPath $outputPath -Raw | ConvertFrom-Json -Depth 100
        }
        finally {
            if (Test-Path -LiteralPath $outputPath) {
                Remove-Item -LiteralPath $outputPath -Force
            }
        }
    }

    function Get-ArmResource {
        param([Parameter(Mandatory)]$Arm)

        if ($Arm.resources -is [array]) {
            return @($Arm.resources)
        }

        @($Arm.resources.PSObject.Properties.Value)
    }

    $script:Module = Build-BicepToArm -Path $script:ModulePath
    $script:Control = Build-BicepToArm -Path $script:ControlPath
    $script:ModuleSource = Get-Content -LiteralPath $script:ModulePath -Raw
    $script:ControlSource = Get-Content -LiteralPath $script:ControlPath -Raw
}

Describe 'Recorded scan results access' {
    It 'grants the managed identity one table-limited Log Analytics Data Reader assignment' {
        $resources = @(Get-ArmResource -Arm $Module)
        $resources.Count | Should -Be 1

        $role = $resources[0]
        $role.type | Should -Be 'Microsoft.Authorization/roleAssignments'
        $role.apiVersion | Should -Be '2022-04-01'
        $role.properties.principalId | Should -Be "[parameters('principalId')]"
        $role.properties.principalType | Should -Be 'ServicePrincipal'
        $role.properties.roleDefinitionId |
            Should -Be "[subscriptionResourceId('Microsoft.Authorization/roleDefinitions', parameters('roleDefinitionGuid'))]"
        $role.properties.conditionVersion | Should -Be '2.0'
        $role.properties.condition | Should -Be "[variables('tableReadCondition')]"

        $Module.parameters.roleDefinitionGuid.allowedValues |
            Should -BeExactly @('3b03c2da-16b3-4a49-8834-0f8130efdd3b')
        $Module.parameters.tableName.defaultValue | Should -Be 'BCDRValidationResult_CL'
        $Module.outputs.PSObject.Properties.Name | Should -BeExactly @('workspaceCustomerId')
        $ModuleSource | Should -Not -Match '(?i)listKeys|sharedKey|connectionString|@secure'
    }

    It 'uses only the approved read condition for the validation-results table' {
        $expression = $Module.variables.tableReadCondition
        $expression | Should -Match "^\[format\('(?<text>.*)', parameters\('tableName'\)\)\]$"
        $null = $expression -match "^\[format\('(?<text>.*)', parameters\('tableName'\)\)\]$"
        $condition = $Matches.text -replace "''", "'" -replace '\{\{', '{' -replace '\}\}', '}' -replace '\{0\}', 'BCDRValidationResult_CL'

        $condition | Should -BeExactly "( ( !(ActionMatches{'Microsoft.OperationalInsights/workspaces/tables/data/read'}) ) OR ( @Resource[Microsoft.OperationalInsights/workspaces/tables:name] StringEquals 'BCDRValidationResult_CL' ) )"
    }

    It 'keeps recorded workspace results disabled until an external workspace is supplied' {
        $Control.parameters.scanResultsWorkspaceResourceId.defaultValue | Should -BeExactly ''
        $Control.variables.scanResultsEnabled |
            Should -BeExactly "[and(and(not(empty(parameters('scanResultsWorkspaceResourceId'))), not(variables('demoModeEnabled'))), not(variables('scanResultsInOwnScope')))]"
    }

    It 'deploys the module and two app settings under the same guard' {
        $deployments = @(Get-ArmResource -Arm $Control | Where-Object {
                $_.type -eq 'Microsoft.Resources/deployments' -and $_.name -eq 'scan-results-access'
            })
        $deployments.Count | Should -Be 1
        $deployments[0].condition | Should -Be "[variables('scanResultsEnabled')]"
        $deployments[0].properties.parameters.roleDefinitionGuid.value |
            Should -Be "[variables('logAnalyticsDataReaderRoleId')]"

        $apps = @(Get-ArmResource -Arm $Control | Where-Object type -eq 'Microsoft.App/containerApps')
        $apps.Count | Should -Be 1
        $environment = [string]$apps[0].properties.template.containers[0].env

        $environment | Should -Match "if\(variables\('scanResultsEnabled'\), createArray\(createObject\('name', 'ScanResults__Source', 'value', 'workspace'\), createObject\('name', 'ScanResults__WorkspaceId'"
        @([regex]::Matches($environment, [regex]::Escape('ScanResults__Source'))).Count | Should -Be 1
        @([regex]::Matches($environment, [regex]::Escape('ScanResults__WorkspaceId'))).Count | Should -Be 1
    }

    It 'defines the exact table-scoped role for the recorded-results module' {
        $ControlSource |
            Should -Match "(?m)^var logAnalyticsDataReaderRoleId = '3b03c2da-16b3-4a49-8834-0f8130efdd3b'"
        $Module.parameters.roleDefinitionGuid.allowedValues |
            Should -BeExactly @('3b03c2da-16b3-4a49-8834-0f8130efdd3b')
    }
}
