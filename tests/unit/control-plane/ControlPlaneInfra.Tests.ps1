#requires -Version 7
# Control Plane infrastructure Bicep tests
# Validates: Bicep compiles, Cosmos containers match CosmosContainerFactory, ACA scaling (0|1)-5,
#            MI role assignments, no hardcoded secrets, Forge naming

BeforeAll {
    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
    $script:BicepPath = Join-Path $script:RepoRoot 'src/control-plane/infra/control-plane.bicep'

    # ── Build helper (same pattern as cell-core Common.ps1) ──
    function Build-BicepToArm {
        param([Parameter(Mandatory)][string]$Path)
        if (-not (Test-Path $Path)) { throw "Bicep file not found: $Path" }
        $tmp = [IO.Path]::ChangeExtension([IO.Path]::GetTempFileName(), '.json')
        try {
            $null = az bicep build --file $Path --outfile $tmp 2>&1
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path $tmp)) {
                throw "az bicep build failed for $Path"
            }
            return (Get-Content $tmp -Raw | ConvertFrom-Json -Depth 100)
        } finally {
            if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
        }
    }

    function Get-ArmResources {
        param([Parameter(Mandatory)]$Arm)
        if ($null -eq $Arm.resources) { return @() }
        if ($Arm.resources -is [System.Array]) { return @($Arm.resources) }
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($prop in $Arm.resources.PSObject.Properties) {
            $res = $prop.Value
            $res | Add-Member -NotePropertyName __symbolicName -NotePropertyValue $prop.Name -Force
            $list.Add($res)
        }
        return $list.ToArray()
    }

    function Get-ArmResourcesByType {
        param([Parameter(Mandatory)]$Arm, [Parameter(Mandatory)][string]$Type)
        $all = Get-ArmResources -Arm $Arm
        return @($all | Where-Object { $_.type -eq $Type })
    }

    function Get-ArmParameter {
        param([Parameter(Mandatory)]$Arm, [Parameter(Mandatory)][string]$Name)
        if ($null -eq $Arm.parameters) { return $null }
        return $Arm.parameters.PSObject.Properties[$Name]?.Value
    }

    # The container's env settings as name/value pairs. A list with conditional entries
    # (`...(condition ? [...] : [])`) compiles to one flatten(createArray(...)) expression instead of an
    # array, so split that expression per entry. Each value then starts with its entry's value expression.
    function Get-ContainerEnv {
        param([Parameter(Mandatory)]$App)
        $containerEnv = $App.properties.template.containers[0].env
        if ($containerEnv -isnot [string]) { return @($containerEnv) }
        return @(
            foreach ($entry in ($containerEnv -split "createObject\('name', " | Select-Object -Skip 1)) {
                if ($entry -match "^'(?<name>[^']+)', 'value', (?<value>.*)$") {
                    [pscustomobject]@{ name = $Matches['name']; value = $Matches['value'] }
                }
            }
        )
    }

    # Compile the Bicep file once
    $script:Arm = Build-BicepToArm -Path $script:BicepPath
    $script:Src = Get-Content -LiteralPath $script:BicepPath -Raw
}

Describe 'control-plane.bicep — Compilation' {

    It 'compiles to valid ARM JSON' {
        $Arm | Should -Not -BeNullOrEmpty
        $Arm.'$schema' | Should -Match 'deploymentTemplate'
    }
}

Describe 'control-plane.bicep — Cosmos DB' {

    It 'deploys a Cosmos DB account (serverless)' {
        $cosmos = Get-ArmResourcesByType -Arm $Arm -Type 'Microsoft.DocumentDB/databaseAccounts'
        $cosmos.Count | Should -BeGreaterOrEqual 1
    }

    It 'deploys the containers CosmosContainerFactory expects, with the same partition keys' {
        # Signed in with Entra ID the app can't create a missing container, and a partition key can't change.
        $factorySource = Get-Content -LiteralPath (Join-Path $RepoRoot 'src/control-plane/src/Forge.ControlPlane/Data/CosmosContainerFactory.cs') -Raw
        $expected = @([regex]::Matches($factorySource, '\["(?<name>[^"]+)"\]\s*=\s*"(?<key>/[^"]+)"') |
            ForEach-Object { '{0} {1}' -f $_.Groups['name'].Value, $_.Groups['key'].Value } | Sort-Object)
        $deployed = @($Arm.variables.cosmosContainers | ForEach-Object { '{0} {1}' -f $_.name, $_.partitionKey } | Sort-Object)

        $expected.Count | Should -BeGreaterThan 0
        ($deployed -join '; ') | Should -Be ($expected -join '; ')
        $containers = Get-ArmResourcesByType -Arm $Arm -Type 'Microsoft.DocumentDB/databaseAccounts/sqlDatabases/containers'
        $containers.Count | Should -BeGreaterOrEqual 1
    }

    It 'Cosmos source references EnableServerless capability' {
        $Src | Should -Match 'EnableServerless'
    }

    It 'enforces TLS 1.2 minimum' {
        $Src | Should -Match "minimalTlsVersion.*Tls12"
    }
}

Describe 'control-plane.bicep — Container App Scaling' {

    It 'parameterizes minReplicas by resilience tier and environment' {
        $p = Get-ArmParameter -Arm $Arm -Name 'minReplicas'
        $p | Should -Not -BeNullOrEmpty
        $Src | Should -Match "param minReplicas int = resilienceTier == 'zone' \? 2 : \(environmentName == 'prod' \? 1 : 0\)"
        $Src | Should -Match 'minReplicas:\s*minReplicas'
    }

    It 'sets maxReplicas to 5' {
        $Src | Should -Match 'maxReplicas:\s*5'
    }

    It 'uses HTTP concurrent requests scaling rule' {
        $Src | Should -Match "concurrentRequests.*'50'"
    }
}

Describe 'control-plane.bicep — Container App Resources' {

    It 'allocates 0.5 CPU per container' {
        $Src | Should -Match "cpu.*0\.5"
    }

    It 'allocates 1Gi memory per container' {
        $Src | Should -Match "memory.*1Gi"
    }

    It 'probes liveness on /health/live and readiness on /health/ready' {
        $app = Get-ArmResourcesByType -Arm $Arm -Type 'Microsoft.App/containerApps'
        $probes = @($app[0].properties.template.containers[0].probes)
        ($probes | Where-Object type -EQ 'Liveness').httpGet.path | Should -Be '/health/live'
        ($probes | Where-Object type -EQ 'Readiness').httpGet.path | Should -Be '/health/ready'
    }

    It 'can provision the Private support infrastructure before the first Container App image' {
        $parameter = Get-ArmParameter -Arm $Arm -Name 'deployContainerApp'
        $parameter.type | Should -Be 'bool'
        $parameter.defaultValue | Should -BeTrue
        $app = Get-ArmResourcesByType -Arm $Arm -Type 'Microsoft.App/containerApps'
        $app[0].condition | Should -Match "parameters\('deployContainerApp'\)"
        $Arm.outputs.containerAppFqdn.value | Should -Match "parameters\('deployContainerApp'\)"
        $Arm.outputs.containerAppUrl.value | Should -Match "parameters\('deployContainerApp'\)"
    }
}

Describe 'control-plane.bicep — Seal Storage' {

    It 'preserves explicit retention and account-encryption defaults during redeploy' {
        $blobServices = Get-ArmResourcesByType -Arm $Arm -Type 'Microsoft.Storage/storageAccounts/blobServices'
        $manifestContainer = @(Get-ArmResourcesByType -Arm $Arm -Type 'Microsoft.Storage/storageAccounts/blobServices/containers' |
                Where-Object { $_.__symbolicName -eq 'manifestSealsContainer' })[0]

        $blobServices[0].properties.deleteRetentionPolicy.allowPermanentDelete | Should -BeFalse
        $manifestContainer.properties.defaultEncryptionScope | Should -BeExactly '$account-encryption-key'
        $manifestContainer.properties.denyEncryptionScopeOverride | Should -BeFalse
    }
}

Describe 'control-plane.bicep — Managed Identity & RBAC' {

    It 'deploys a user-assigned managed identity' {
        $mi = Get-ArmResourcesByType -Arm $Arm -Type 'Microsoft.ManagedIdentity/userAssignedIdentities'
        $mi.Count | Should -Be 1
    }

    It 'assigns Reader role (subscription scope)' {
        # Reader role GUID
        $Src | Should -Match 'acdd72a7-3385-48ef-bd42-f606fba81ae7'
    }

    It 'assigns Log Analytics Reader role' {
        $Src | Should -Match '73c42c96-874c-492b-b04d-ab87d138a893'
    }

    It 'assigns Cosmos DB Account Reader Role' {
        $Src | Should -Match 'fbdf93bf-df7d-467e-a4d2-9458aa1360c8'
    }

    It 'grants no Key Vault Secrets User: the app reads no secrets' {
        # It used to hold Secrets User on the whole resource group, which let it read every vault's secrets there.
        $Src | Should -Not -Match '4633458b-17de-408a-b874-0445c86b69e6'
    }

    It 'assigns every required role to the control-plane identity' -ForEach @(
        @{ Role = 'Key Vault Crypto User (manifest signing)';  Id = '12338af0-0e69-4776-bea7-57ae8d297424' }
        @{ Role = 'Storage Blob Data Owner (WORM seals)';      Id = 'b7e6dc6d-f1e8-4753-8033-0f276bb0955b' }
        @{ Role = 'AcrPull (image pulls)';                     Id = '7f951dda-4ed3-4680-a7ca-43fe172d538d' }
    ) {
        $Src | Should -Match $Id -Because "$Role must be granted"
    }

    It 'grants registry Contributor (scope-map admin) only for Premium ACR' {
        $Src | Should -Match "resource acrScopeMapAdminRole [^\n]+= if \(acrSku == 'Premium'\)"
    }
}

Describe 'control-plane.bicep — No Hardcoded Secrets' {

    It 'does not contain plaintext passwords or connection strings' {
        $Src | Should -Not -Match 'password\s*[:=]\s*[''"][^$@]'
        $Src | Should -Not -Match 'AccountKey\s*='
    }

    It 'uses @secure() on any sensitive parameters' {
        # Verify no secret parameters exist without @secure
        # (there should be no secret params in this module — Cosmos uses MI)
        $Src | Should -Not -Match 'param\s+\w*(password|secret|key)\w*\s+string'
    }
}

Describe 'control-plane.bicep — Forge Naming Conventions' {

    It 'uses a resource-group-unique Cosmos name' {
        $Src | Should -Match "param cosmosAccountName string = take\('cosmos-forge-.*uniqueString\(resourceGroup\(\)\.id\)"
    }

    It 'follows ca-forge-cp-{env}-{region} pattern' {
        $Src | Should -Match "ca-forge-cp-"
    }

    It 'uses a resource-group-unique registry name without dashes' {
        $Src | Should -Match "param containerRegistryName string = take\('acrforge.*uniqueString\(resourceGroup\(\)\.id\)"
    }

    It 'follows appi-forge-{env}-{region} pattern' {
        $Src | Should -Match "appi-forge-"
    }
}

Describe 'control-plane.bicep — Parameters' {

    It 'has environmentName parameter with allowed values' {
        $p = Get-ArmParameter -Arm $Arm -Name 'environmentName'
        $p | Should -Not -BeNullOrEmpty
        $p.allowedValues | Should -Contain 'dev'
        $p.allowedValues | Should -Contain 'prod'
    }

    It 'has location parameter' {
        $p = Get-ArmParameter -Arm $Arm -Name 'location'
        $p | Should -Not -BeNullOrEmpty
    }

    It 'has cosmosAccountName parameter' {
        $p = Get-ArmParameter -Arm $Arm -Name 'cosmosAccountName'
        $p | Should -Not -BeNullOrEmpty
    }

    It 'has containerRegistryName parameter' {
        $p = Get-ArmParameter -Arm $Arm -Name 'containerRegistryName'
        $p | Should -Not -BeNullOrEmpty
    }

    It 'has appInsightsName parameter' {
        $p = Get-ArmParameter -Arm $Arm -Name 'appInsightsName'
        $p | Should -Not -BeNullOrEmpty
    }
}

Describe 'control-plane.bicep — Sign-in settings' {

    # Trusting the platform's identity header is safe only behind built-in authentication, so it is opt-in.
    It 'makes platform sign-in opt-in' {
        $p = Get-ArmParameter -Arm $Arm -Name 'platformSignIn'
        $p.type | Should -Be 'bool'
        $p.defaultValue | Should -BeFalse
    }

    It 'makes the account menu directory domain optional' {
        $p = Get-ArmParameter -Arm $Arm -Name 'entraTenantDomain'
        $p.type | Should -Be 'string'
        $p.defaultValue | Should -Be ''
    }

    It 'passes the sign-in settings to the app' -ForEach @(
        @{ Name = 'Forge__Auth__PlatformSignIn'; Parameter = 'platformSignIn' }
        @{ Name = 'AzureAd__Domain'; Parameter = 'entraTenantDomain' }
    ) {
        $app = Get-ArmResourcesByType -Arm $Arm -Type 'Microsoft.App/containerApps'
        $setting = @(Get-ContainerEnv -App $app[0] | Where-Object name -EQ $Name)
        $setting.Count | Should -Be 1
        $setting[0].value | Should -Match "^\[?(\w+\()*parameters\('$Parameter'\)"
    }

    It 'uses the user-assigned managed identity as the private OIDC client credential' {
        $app = Get-ArmResourcesByType -Arm $Arm -Type 'Microsoft.App/containerApps'
        $settings = @(Get-ContainerEnv -App $app[0])
        $source = @($settings | Where-Object name -EQ 'AzureAd__ClientCredentials__0__SourceType')
        $managedIdentity = @($settings | Where-Object name -EQ 'AzureAd__ClientCredentials__0__ManagedIdentityClientId')

        $source.Count | Should -Be 1
        $source[0].value | Should -Match 'SignedAssertionFromManagedIdentity'
        $managedIdentity.Count | Should -Be 1
        $managedIdentity[0].value | Should -Match 'managedIdentity'
        $Src | Should -Not -Match 'AzureAd__ClientSecret'
    }

    It 'returns the managed identity principal ID needed to federate the Entra app' {
        $Arm.outputs.managedIdentityPrincipalId | Should -Not -BeNullOrEmpty
    }
}

Describe 'control-plane.bicep — Demo ingress gate' {

    # Demo mode signs every caller in as an administrator. Without built-in authentication the ingress is the
    # gate, and Container Apps lets everyone in when there are no rules, so the template seals it by default.
    BeforeAll {
        $script:GatedApp = (Get-ArmResourcesByType -Arm $Arm -Type 'Microsoft.App/containerApps')[0]
        $script:IpRuleLoops = @($Arm.variables.copy | Where-Object name -EQ 'ingressIpRules')
    }

    It 'takes the allow-list as an optional array of strings that defaults to empty' {
        $p = Get-ArmParameter -Arm $Arm -Name 'demoAllowedIpRanges'
        $p.type | Should -Be 'array'
        $p.items.type | Should -Be 'string'
        @($p.defaultValue).Count | Should -Be 0
    }

    It 'gates the ingress by IP only for demo mode without platform sign-in' {
        $Arm.variables.ingressGatedByIp | Should -Match "and\(variables\('demoModeEnabled'\),\s*not\(parameters\('platformSignIn'\)\)\)"
    }

    It 'seals the ingress when no allow-list is given' {
        $Arm.variables.ingressAllowedIpRanges | Should -Match "empty\(parameters\('demoAllowedIpRanges'\)\),\s*createArray\(variables\('sealedIpRange'\)\)"
    }

    It 'seals with an address that is never a source (TEST-NET-1, RFC 5737)' {
        $Arm.variables.sealedIpRange | Should -Be '192.0.2.1/32'
    }

    It 'writes every rule as an Allow rule, one per allowed range' {
        $IpRuleLoops.Count | Should -Be 1
        $IpRuleLoops[0].input.action | Should -Be 'Allow'
        $IpRuleLoops[0].count | Should -Match "length\(variables\('ingressAllowedIpRanges'\)\)"
    }

    It 'applies the rules to the ingress only when it is gated by IP' {
        $GatedApp.properties.configuration.ingress.ipSecurityRestrictions |
            Should -Match "if\(variables\('ingressGatedByIp'\),\s*variables\('ingressIpRules'\),\s*null\(\)\)"
    }
}

Describe 'control-plane.bicep — Data Protection keys' {

    # Keys stay with each container unless asked: the shared key ring needs storage and Key Vault the app can reach.
    It 'makes the shared key ring opt-in' {
        $p = Get-ArmParameter -Arm $Arm -Name 'persistDataProtectionKeys'
        $p.type | Should -Be 'bool'
        $p.defaultValue | Should -BeFalse
    }

    It 'passes the key ring settings only when persistDataProtectionKeys is set' {
        $app = Get-ArmResourcesByType -Arm $Arm -Type 'Microsoft.App/containerApps'
        $names = @(Get-ContainerEnv -App $app[0] | ForEach-Object name)
        $names | Should -Contain 'DataProtection__BlobUri'
        $names | Should -Contain 'DataProtection__KeyUri'
        "$($app[0].properties.template.containers[0].env)" |
            Should -Match "if\(parameters\('persistDataProtectionKeys'\), createArray\(createObject\('name', 'DataProtection__BlobUri'.*createObject\('name', 'DataProtection__KeyUri'"
    }
}

Describe 'control-plane.bicep — Ingress' {

    It 'configures external ingress' {
        $Src | Should -Match 'external:\s*true'
    }

    It 'targets port 8080' {
        $Src | Should -Match 'targetPort:\s*8080'
    }

    It 'disables insecure connections' {
        $Src | Should -Match 'allowInsecure:\s*false'
    }

    # The resource provider rejects sticky sessions unless the request body itself says
    # single revision mode; what-if and preflight validation do not catch it.
    It 'pairs sticky sessions with an explicit single revision mode' {
        $app = Get-ArmResourcesByType -Arm $Arm -Type 'Microsoft.App/containerApps'
        $configuration = $app[0].properties.configuration
        $configuration.ingress.stickySessions.affinity | Should -Be 'sticky'
        $configuration.activeRevisionsMode | Should -Be 'Single'
    }
}
