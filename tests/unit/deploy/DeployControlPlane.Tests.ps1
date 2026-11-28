#Requires -Version 7.4

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..' '..' '..')).Path
    $script:ScriptPath = Join-Path $script:RepoRoot 'deploy' 'Deploy-ControlPlane.ps1'
    $script:TemplatePath = Join-Path $script:RepoRoot 'src' 'control-plane' 'infra' 'control-plane.bicep'
    $script:ExamplePath = Join-Path $script:RepoRoot 'deploy' 'control-plane.demo.parameters.example.json'
}

Describe 'Deploy-ControlPlane.ps1' {
    It 'exists with the template and clean demo parameter example' {
        $script:ScriptPath | Should -Exist
        $script:TemplatePath | Should -Exist
        $script:ExamplePath | Should -Exist
    }

    It 'requires environment inputs and never contains a real deployment identifier' {
        $content = Get-Content -LiteralPath $script:ScriptPath -Raw

        $content | Should -Match '\[Parameter\(Mandatory\)\][\s\S]*\$SubscriptionId'
        $content | Should -Match '\[Parameter\(Mandatory\)\][\s\S]*\$ResourceGroupName'
        $content | Should -Not -Match '/subscriptions/[0-9a-f]{8}-'
        $content | Should -Not -Match 'packagefeedproxy\.microsoft\.io'
        $content | Should -Not -Match '@microsoft\.com'
        $forbiddenPrivateNames = @('M' + 'CAPS', 'REQ-' + '101203', 'BCDR-' + 'Digital-' + 'Twin')
        foreach ($forbiddenPrivateName in $forbiddenPrivateNames) {
            $content | Should -Not -Match ('\b' + [regex]::Escape($forbiddenPrivateName) + '\b')
        }
    }

    It 'previews before the first apply and builds the image from this repository' {
        $content = Get-Content -LiteralPath $script:ScriptPath -Raw
        $whatIf = $content.IndexOf('deployment group what-if')
        $apply = $content.IndexOf('deployment group create')

        $whatIf | Should -BeGreaterOrEqual 0
        $apply | Should -BeGreaterThan $whatIf
        $content | Should -Match ([regex]::Escape("Join-Path `$repoRoot 'src' 'control-plane' 'Dockerfile'"))
        $content | Should -Match ([regex]::Escape("Join-Path `$repoRoot 'src' 'control-plane'"))
        $content | Should -Match 'api\.nuget\.org/v3/index\.json'
    }

    It 'offers an explicit passwordless Private identity bootstrap' {
        $content = Get-Content -LiteralPath $script:ScriptPath -Raw

        $content | Should -Match '\[switch\]\$BootstrapPrivateIdentity'
        $content | Should -Match 'Initialize-ForgePrivateIdentity'
        $content | Should -Not -Match 'az ad app credential reset'
        $content | Should -Not -Match 'ClientSecret'
    }

    It 'keeps the demo sealed unless the caller provides an IP range' {
        $example = Get-Content -LiteralPath $script:ExamplePath -Raw | ConvertFrom-Json

        $example.parameters.demoMode.value | Should -BeTrue
        $example.parameters.platformSignIn.value | Should -BeFalse
        $example.parameters.demoAllowedIpRanges.value | Should -BeNullOrEmpty
        $example.parameters.resilienceTier.value | Should -Be 'none'
        $example.parameters.scanResultsWorkspaceResourceId.value | Should -BeExactly ''
    }

    It 'uses no real tenant or client identifiers in the example parameters' {
        $content = Get-Content -LiteralPath $script:ExamplePath -Raw

        $content | Should -Not -Match '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
        $content | Should -Not -Match '([A-Za-z0-9._%+-]+)@microsoft\.com'
    }
}

Describe 'Deploy-ControlPlane.ps1 execution contract' {
    BeforeEach {
        $global:ForgeDeployCalls = @{
            Az = [System.Collections.Generic.List[object]]::new()
            Docker = [System.Collections.Generic.List[object]]::new()
            Git = [System.Collections.Generic.List[object]]::new()
            RestRequests = [System.Collections.Generic.List[string]]::new()
            ParameterDocuments = [System.Collections.Generic.List[object]]::new()
            ParameterPaths = [System.Collections.Generic.List[string]]::new()
            TenantId = [guid]::NewGuid().Guid
            FailDockerBuild = $false
            DirtyWorktree = $false
        }

        function az {
            $argumentList = [string[]]@($args)
            $global:ForgeDeployCalls.Az.Add($argumentList)
            $global:LASTEXITCODE = 0
            $commandLine = $argumentList -join ' '

            if ($argumentList[0] -eq 'account' -and $argumentList[1] -eq 'show') {
                $global:ForgeDeployCalls.TenantId
                return
            }

            if ($argumentList[0] -eq 'group' -and $argumentList[1] -eq 'exists') {
                'true'
                return
            }

            $parameterIndex = [array]::IndexOf($argumentList, '--parameters')
            if ($parameterIndex -ge 0) {
                $parameterToken = $argumentList[$parameterIndex + 1]
                $parameterPath = $parameterToken.StartsWith('@') ? $parameterToken.Substring(1) : $parameterToken
                $global:ForgeDeployCalls.ParameterPaths.Add($parameterPath)
                $global:ForgeDeployCalls.ParameterDocuments.Add((Get-Content -LiteralPath $parameterPath -Raw | ConvertFrom-Json))
            }

            if ($commandLine.Contains('containerRegistryLoginServer.value')) {
                'forge-test.azurecr.io'
                return
            }

            if ($commandLine.Contains('cosmosAccountName.value')) {
                'cosmos-forge-test'
                return
            }

            if ($commandLine.Contains('containerAppFqdn.value')) {
                'forge-test.example'
                return
            }

        }

        function docker {
            $argumentList = [string[]]@($args)
            $global:ForgeDeployCalls.Docker.Add($argumentList)
            $global:LASTEXITCODE = $global:ForgeDeployCalls.FailDockerBuild -and $argumentList[0] -eq 'build' ? 1 : 0
        }

        function git {
            $argumentList = [string[]]@($args)
            $global:ForgeDeployCalls.Git.Add($argumentList)
            $global:LASTEXITCODE = 0
            if ($argumentList -contains 'rev-parse') {
                'abcdef123456'
                return
            }
            if ($argumentList -contains 'status' -and $global:ForgeDeployCalls.DirtyWorktree) {
                ' M deploy/Deploy-ControlPlane.ps1'
            }
        }

        function Invoke-WebRequest {
            param([string]$Uri, [int]$TimeoutSec, [string]$Method, [switch]$UseBasicParsing)
            $global:ForgeDeployCalls.RestRequests.Add($Uri)
            [pscustomobject]@{ StatusCode = 200 }
        }
    }

    AfterEach {
        foreach ($parameterPath in $global:ForgeDeployCalls.ParameterPaths) {
            if (Test-Path -LiteralPath $parameterPath) {
                Remove-Item -LiteralPath $parameterPath -Force
            }
        }
        Remove-Item -Path Function:az -ErrorAction SilentlyContinue
        Remove-Item -Path Function:docker -ErrorAction SilentlyContinue
        Remove-Item -Path Function:git -ErrorAction SilentlyContinue
        Remove-Item -Path Function:Invoke-WebRequest -ErrorAction SilentlyContinue
        Remove-Variable -Name ForgeDeployCalls -Scope Global -ErrorAction SilentlyContinue
    }

    It 'generates the private profile with recorded results and previews only' {
        $subscriptionId = [guid]::NewGuid().Guid
        $clientId = [guid]::NewGuid().Guid
        $tenantId = $global:ForgeDeployCalls.TenantId
        $workspaceResourceId = "/subscriptions/$subscriptionId/resourceGroups/rg-forge-monitoring/providers/Microsoft.OperationalInsights/workspaces/forge-results"

        $output = & $script:ScriptPath `
            -SubscriptionId $subscriptionId `
            -ResourceGroupName 'rg-forge-test-private' `
            -EnvironmentName stg `
            -Location eastus2 `
            -DeploymentProfile Private `
            -VnetAddressPrefix '10.80.0.0/24' `
            -EntraClientId $clientId `
            -EntraTenantId $tenantId `
            -ScanResultsWorkspaceResourceId $workspaceResourceId `
            -Confirm:$false

        $output | Should -Match 'Preview completed'
        $global:ForgeDeployCalls.ParameterDocuments.Count | Should -Be 1
        $privateParameters = $global:ForgeDeployCalls.ParameterDocuments[0].parameters
        $privateParameters.resilienceTier.value | Should -Be 'zone'
        $privateParameters.persistDataProtectionKeys.value | Should -BeTrue
        $privateParameters.vnetAddressPrefix.value | Should -Be '10.80.0.0/24'
        $privateParameters.scanResultsWorkspaceResourceId.value | Should -BeExactly $workspaceResourceId
        $global:ForgeDeployCalls.Docker.Count | Should -Be 0
        @($global:ForgeDeployCalls.Az | ForEach-Object { $_ -join ' ' }) | Should -Not -Match 'deployment group create'
        $global:ForgeDeployCalls.ParameterPaths | ForEach-Object { Test-Path -LiteralPath $_ | Should -BeFalse }
    }

    It 'refuses malformed Entra IDs before any Azure command' {
        {
            & $script:ScriptPath `
                -SubscriptionId ([guid]::NewGuid().Guid) `
                -ResourceGroupName 'rg-forge-test-bad-client' `
                -DeploymentProfile Private `
                -EntraClientId 'not-a-guid' `
                -EntraTenantId ([guid]::NewGuid().Guid) `
                -Confirm:$false
        } | Should -Throw '*EntraClientId*'

        $global:ForgeDeployCalls.Az.Count | Should -Be 0
    }

    It 'refuses a Private tenant that differs from the selected subscription tenant' {
        $subscriptionId = [guid]::NewGuid().Guid
        $differentTenantId = [guid]::NewGuid().Guid

        {
            & $script:ScriptPath `
                -SubscriptionId $subscriptionId `
                -ResourceGroupName 'rg-forge-test-wrong-tenant' `
                -DeploymentProfile Private `
                -EntraClientId ([guid]::NewGuid().Guid) `
                -EntraTenantId $differentTenantId `
                -Confirm:$false
        } | Should -Throw '*selected subscription tenant*'

        @($global:ForgeDeployCalls.Az | ForEach-Object { $_ -join ' ' }) | Should -Not -Match 'deployment group (what-if|create)'
    }

    It 'previews a passwordless Private bootstrap without Entra identifiers or Graph mutations' {
        $subscriptionId = [guid]::NewGuid().Guid

        $output = & $script:ScriptPath `
            -SubscriptionId $subscriptionId `
            -ResourceGroupName 'rg-forge-test-bootstrap' `
            -EnvironmentName stg `
            -Location eastus2 `
            -DeploymentProfile Private `
            -BootstrapPrivateIdentity `
            -Confirm:$false

        $output | Should -Match 'Preview completed'
        $global:ForgeDeployCalls.ParameterDocuments.Count | Should -Be 1
        $privateParameters = $global:ForgeDeployCalls.ParameterDocuments[0].parameters
        $privateParameters.entraClientId.value | Should -Not -BeNullOrEmpty
        $privateParameters.entraTenantId.value | Should -Not -BeNullOrEmpty
        @($global:ForgeDeployCalls.Az | ForEach-Object { $_ -join ' ' }) | Should -Not -Match 'ad app|federated-credential|servicePrincipals|appRoleAssignments'
        $global:ForgeDeployCalls.Docker.Count | Should -Be 0
    }

    It 'refuses a recorded-results workspace in demo mode' {
        $subscriptionId = [guid]::NewGuid().Guid
        $workspaceResourceId = "/subscriptions/$subscriptionId/resourceGroups/rg-forge-monitoring/providers/Microsoft.OperationalInsights/workspaces/forge-results"

        {
            & $script:ScriptPath `
                -SubscriptionId $subscriptionId `
                -ResourceGroupName 'rg-forge-test-demo' `
                -ScanResultsWorkspaceResourceId $workspaceResourceId `
                -Confirm:$false
        } | Should -Throw '*Private deployment*'

        $global:ForgeDeployCalls.Az.Count | Should -Be 0
        $global:ForgeDeployCalls.Docker.Count | Should -Be 0
    }

    It 'builds the image before reconciling or validating Private identity' {
        $content = Get-Content -LiteralPath $script:ScriptPath -Raw
        $placeholder = $content.IndexOf("name 'forge-control-plane-bootstrap'")
        $imageBuild = $content.IndexOf('docker build --platform linux/amd64')
        $bootstrap = $content.IndexOf('Initialize-ForgePrivateIdentity')
        $validation = $content.IndexOf('Assert-ForgePrivateIdentityConfiguration')
        $realDeployment = $content.IndexOf("name 'forge-control-plane'")

        $placeholder | Should -BeGreaterOrEqual 0
        $imageBuild | Should -BeGreaterThan $placeholder
        $bootstrap | Should -BeGreaterThan $imageBuild
        $validation | Should -BeGreaterThan $imageBuild
        $realDeployment | Should -BeGreaterThan $validation
        $content | Should -Match 'DeployContainerApp = \$false[\s\S]+Infrastructure-only Private Bicep what-if failed'
        $content | Should -Match 'DeployContainerApp = \$true'
        $content | Should -Match 'Invoke-ForgePrivateIdentityRollback -Options'
        $content | Should -Match 'finally[\s\S]+Invoke-ForgePrivateIdentityRollback -Options'
    }

    It 'applies the placeholder, publishes the image, redeploys, and scopes teardown to the subscription' {
        $subscriptionId = [guid]::NewGuid().Guid

        $result = & $script:ScriptPath `
            -SubscriptionId $subscriptionId `
            -ResourceGroupName 'rg-forge-test-demo' `
            -Location eastus2 `
            -Apply `
            -Confirm:$false

        $azCalls = @($global:ForgeDeployCalls.Az | ForEach-Object { $_ -join ' ' })
        $dockerCalls = @($global:ForgeDeployCalls.Docker | ForEach-Object { $_ -join ' ' })
        $global:ForgeDeployCalls.ParameterDocuments.Count | Should -Be 4
        $global:ForgeDeployCalls.ParameterDocuments[0].parameters.containerImage.value | Should -Be 'mcr.microsoft.com/dotnet/samples:aspnetapp'
        $global:ForgeDeployCalls.ParameterDocuments[1].parameters.containerImage.value | Should -Be 'mcr.microsoft.com/dotnet/samples:aspnetapp'
        $global:ForgeDeployCalls.ParameterDocuments[2].parameters.containerImage.value | Should -Be 'forge-test.azurecr.io/forge-control-plane:abcdef123456'
        $global:ForgeDeployCalls.ParameterDocuments[3].parameters.containerImage.value | Should -Be 'forge-test.azurecr.io/forge-control-plane:abcdef123456'
        $global:ForgeDeployCalls.ParameterDocuments | ForEach-Object { $_.parameters.persistDataProtectionKeys.value | Should -BeFalse }
        ($azCalls -match 'deployment group what-if').Count | Should -Be 2
        ($azCalls -match 'deployment group create').Count | Should -Be 2
        ($dockerCalls -match '^build ').Count | Should -Be 1
        ($dockerCalls -match '^push ').Count | Should -Be 1
        ($dockerCalls -match '^logout ').Count | Should -Be 1
        $result.Teardown | Should -BeExactly "az group delete --subscription $subscriptionId --name rg-forge-test-demo --yes"
        $result.CosmosAccount | Should -BeExactly 'cosmos-forge-test'
        $result.Url | Should -BeExactly 'https://forge-test.example'
        $global:ForgeDeployCalls.RestRequests | Should -Contain 'https://forge-test.example/health/live'
        $global:ForgeDeployCalls.RestRequests | Should -Contain 'https://forge-test.example/health/ready'
        $result.Health | Should -BeExactly 'Ready'
        $global:ForgeDeployCalls.ParameterPaths | ForEach-Object { Test-Path -LiteralPath $_ | Should -BeFalse }
    }

    It 'uses a unique image tag for a dirty checkout' {
        $global:ForgeDeployCalls.DirtyWorktree = $true
        $subscriptionId = [guid]::NewGuid().Guid

        $result = & $script:ScriptPath `
            -SubscriptionId $subscriptionId `
            -ResourceGroupName 'rg-forge-test-dirty' `
            -Location eastus2 `
            -Apply `
            -Confirm:$false

        $result.Image | Should -Match '^forge-test\.azurecr\.io/forge-control-plane:abcdef123456-dirty-[0-9a-f]{12}$'
    }

    It 'removes the temporary registry login and parameters when the image build fails' {
        $global:ForgeDeployCalls.FailDockerBuild = $true
        $subscriptionId = [guid]::NewGuid().Guid

        {
            & $script:ScriptPath `
                -SubscriptionId $subscriptionId `
                -ResourceGroupName 'rg-forge-test-failure' `
                -Location eastus2 `
                -Apply `
                -Confirm:$false
        } | Should -Throw '*Container image build failed*'

        $dockerCalls = @($global:ForgeDeployCalls.Docker | ForEach-Object { $_ -join ' ' })
        ($dockerCalls -match '^logout forge-test.azurecr.io$').Count | Should -Be 1
        $global:ForgeDeployCalls.ParameterPaths | ForEach-Object { Test-Path -LiteralPath $_ | Should -BeFalse }
    }

    It 'stops after a declined placeholder deployment and performs no later stage' {
        $subscriptionId = [guid]::NewGuid().Guid

        $output = & $script:ScriptPath `
            -SubscriptionId $subscriptionId `
            -ResourceGroupName 'rg-forge-test-declined' `
            -Location eastus2 `
            -Apply `
            -WhatIf `
            -Confirm:$false

        $output | Should -Match 'Stopped before deploying the control-plane infrastructure bootstrap'
        $azCalls = @($global:ForgeDeployCalls.Az | ForEach-Object { $_ -join ' ' })
        $azCalls | Should -Not -Match 'deployment group create'
        $azCalls | Should -Not -Match 'deployment group show'
        $global:ForgeDeployCalls.Docker.Count | Should -Be 0
        $global:ForgeDeployCalls.ParameterPaths | ForEach-Object { Test-Path -LiteralPath $_ | Should -BeFalse }
    }
}
