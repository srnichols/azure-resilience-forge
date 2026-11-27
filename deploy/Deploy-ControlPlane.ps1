#Requires -Version 7.4

<#
.SYNOPSIS
Previews and optionally deploys a clean Forge control-plane evaluation environment.

.DESCRIPTION
Deploys src/control-plane/infra/control-plane.bicep from a public clone. The command
never embeds a subscription, tenant, client, registry, host name, or IP address.

The Demo profile keeps state in memory, signs demo callers in as administrators, and
leaves ingress sealed unless DemoAllowedIpRanges is explicitly supplied. The Private
profile selects the zone-resilient Cosmos tier and requires the caller to supply its
own Entra application and tenant identifiers; it does not create an Entra application.

Without -Apply, the command runs validation and what-if only. -Apply creates the empty
resource group when necessary, deploys the placeholder image, builds and pushes the
control plane from this clone, previews the real image, and redeploys with that tag.

.PARAMETER SubscriptionId
Azure subscription that will contain the resource group.

.PARAMETER ResourceGroupName
New or existing resource group dedicated to this Forge deployment.

.PARAMETER DeploymentProfile
Demo for a sealed, in-memory evaluation, or Private for a non-demo control plane with
Cosmos persistence and configured Entra IDs.

.PARAMETER ScanResultsWorkspaceResourceId
Optional external Log Analytics workspace resource ID for recorded drill results. This
setting is valid only with the Private profile and grants table-limited read access.

.PARAMETER Apply
Allow resource-group, ACR, Bicep, and role-assignment mutations. Omit for preview only.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')]
    [string]$SubscriptionId,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$ResourceGroupName,

    [ValidateSet('dev', 'test', 'stg', 'prod')]
    [string]$EnvironmentName = 'dev',

    [ValidateNotNullOrEmpty()]
    [string]$Location = 'eastus2',

    [ValidateSet('Demo', 'Private')]
    [string]$DeploymentProfile = 'Demo',

    [string]$EntraClientId = '',

    [string]$EntraTenantId = '',

    [string]$EntraTenantDomain = '',

    [string]$VnetAddressPrefix = '10.40.0.0/24',

    [ValidatePattern('^(|/subscriptions/[0-9a-fA-F-]{36}/resourceGroups/[^/]+/providers/Microsoft\.OperationalInsights/workspaces/[^/]+)$')]
    [string]$ScanResultsWorkspaceResourceId = '',

    [string[]]$DemoAllowedIpRanges = @(),

    [ValidateNotNullOrEmpty()]
    [string]$Owner = 'forge-operator',

    [ValidateNotNullOrEmpty()]
    [string]$CostCenter = 'forge-platform',

    [ValidateSet('us', 'eu', 'uk', 'apac', 'au')]
    [string]$DataResidency = 'us',

    [ValidateSet('internal', 'confidential', 'restricted')]
    [string]$ClassificationLevel = 'confidential',

    [ValidateNotNullOrEmpty()]
    [string]$ImageRepository = 'forge-control-plane',

    [string]$ImageTag = '',

    [switch]$Apply
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-CommandAvailable {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$Name)

    if (-not (Get-Command -Name $Name -ErrorAction SilentlyContinue)) {
        throw "Required command '$Name' is not available on PATH."
    }
}

function New-TemporaryParameterFile {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$ContainerImage,
        [Parameter(Mandatory)][hashtable]$DeploymentOptions
    )

    $document = [ordered]@{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = [ordered]@{
            environmentName = @{ value = $DeploymentOptions.EnvironmentName }
            location = @{ value = $DeploymentOptions.Location }
            resilienceTier = @{ value = $DeploymentOptions.ResilienceTier }
            demoMode = @{ value = $DeploymentOptions.DemoMode }
            platformSignIn = @{ value = $false }
            containerImage = @{ value = $ContainerImage }
            entraTenantDomain = @{ value = $DeploymentOptions.EntraTenantDomain }
            entraClientId = @{ value = $DeploymentOptions.EntraClientId }
            entraTenantId = @{ value = $DeploymentOptions.EntraTenantId }
            vnetAddressPrefix = @{ value = $DeploymentOptions.VnetAddressPrefix }
            demoAllowedIpRanges = @{ value = @($DeploymentOptions.DemoAllowedIpRanges) }
            persistDataProtectionKeys = @{ value = $DeploymentOptions.PersistDataProtectionKeys }
            scanResultsWorkspaceResourceId = @{ value = $DeploymentOptions.ScanResultsWorkspaceResourceId }
            tags = @{ value = [ordered]@{
                Owner = $DeploymentOptions.Owner
                CostCenter = $DeploymentOptions.CostCenter
                DataResidency = $DeploymentOptions.DataResidency
                ClassificationLevel = $DeploymentOptions.ClassificationLevel
            } }
        }
    }

    $path = Join-Path ([System.IO.Path]::GetTempPath()) ("forge-control-plane-{0}.parameters.json" -f [guid]::NewGuid().ToString('N'))
    if ($PSCmdlet.ShouldProcess($path, 'Write temporary deployment parameters')) {
        $document | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $path -Encoding utf8NoBOM
        return $path
    }

    throw 'Temporary parameter-file creation was declined.'
}

Assert-CommandAvailable -Name 'az'
Assert-CommandAvailable -Name 'docker'
Assert-CommandAvailable -Name 'git'

if ($SubscriptionId -eq '00000000-0000-0000-0000-000000000000') {
    throw 'SubscriptionId must be your real subscription ID; the all-zero placeholder is not deployable.'
}

$demoMode = $DeploymentProfile -eq 'Demo'
$scanResultsConfigured = -not [string]::IsNullOrWhiteSpace($ScanResultsWorkspaceResourceId)
if ($demoMode -and $scanResultsConfigured) {
    throw 'Recorded drill results require a Private deployment profile.'
}

if (-not $demoMode) {
    $zeroGuid = '00000000-0000-0000-0000-000000000000'
    if ([string]::IsNullOrWhiteSpace($EntraClientId) -or $EntraClientId -eq $zeroGuid) {
        throw 'Private deployments require a real EntraClientId supplied by the caller.'
    }
    if ([string]::IsNullOrWhiteSpace($EntraTenantId) -or $EntraTenantId -eq $zeroGuid) {
        throw 'Private deployments require a real EntraTenantId supplied by the caller.'
    }
    if ([string]::IsNullOrWhiteSpace($VnetAddressPrefix)) {
        throw 'Private deployments require VnetAddressPrefix.'
    }
}

$deploymentOptions = @{
    EnvironmentName = $EnvironmentName
    Location = $Location
    ResilienceTier = if ($demoMode) { 'none' } else { 'zone' }
    DemoMode = $demoMode
    EntraTenantDomain = $EntraTenantDomain
    EntraClientId = $EntraClientId
    EntraTenantId = $EntraTenantId
    VnetAddressPrefix = if ($demoMode) { '' } else { $VnetAddressPrefix }
    DemoAllowedIpRanges = @($DemoAllowedIpRanges)
    PersistDataProtectionKeys = -not $demoMode
    ScanResultsWorkspaceResourceId = $ScanResultsWorkspaceResourceId
    Owner = $Owner
    CostCenter = $CostCenter
    DataResidency = $DataResidency
    ClassificationLevel = $ClassificationLevel
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$templatePath = Join-Path $repoRoot 'src' 'control-plane' 'infra' 'control-plane.bicep'
$dockerfilePath = Join-Path $repoRoot 'src' 'control-plane' 'Dockerfile'
$dockerContext = Join-Path $repoRoot 'src' 'control-plane'

if (-not (Test-Path -LiteralPath $templatePath -PathType Leaf)) {
    throw "Control-plane template not found: $templatePath"
}
if (-not (Test-Path -LiteralPath $dockerfilePath -PathType Leaf)) {
    throw "Control-plane Dockerfile not found: $dockerfilePath"
}

az account set --subscription $SubscriptionId
if ($LASTEXITCODE -ne 0) {
    throw 'Could not select the requested Azure subscription. Run az login and verify access first.'
}

az bicep lint --file $templatePath
if ($LASTEXITCODE -ne 0) {
    throw 'Bicep lint failed.'
}

$resourceGroupExists = (az group exists --name $ResourceGroupName --subscription $SubscriptionId --output tsv).Trim() -eq 'true'
if (-not $resourceGroupExists -and -not $Apply) {
    throw "Resource group '$ResourceGroupName' does not exist. Preview mode does not create it; create it or rerun with -Apply."
}

$parameterPath = New-TemporaryParameterFile -ContainerImage 'mcr.microsoft.com/dotnet/samples:aspnetapp' -DeploymentOptions $deploymentOptions -Confirm:$false -WhatIf:$false
$registry = $null
$registryLoginPerformed = $false
try {
    if ($Apply -and -not $resourceGroupExists) {
        if (-not $PSCmdlet.ShouldProcess($ResourceGroupName, 'Create resource group')) {
            Write-Output 'Stopped before creating the resource group.'
            return
        }

        az group create --name $ResourceGroupName --location $Location --subscription $SubscriptionId --tags Owner=$Owner CostCenter=$CostCenter DataResidency=$DataResidency ClassificationLevel=$ClassificationLevel
        if ($LASTEXITCODE -ne 0) {
            throw 'Resource group creation failed.'
        }
    }

    az deployment group what-if --resource-group $ResourceGroupName --subscription $SubscriptionId --template-file $templatePath --parameters "@$parameterPath" --only-show-errors
    if ($LASTEXITCODE -ne 0) {
        throw 'Initial Bicep what-if failed.'
    }

    if (-not $Apply) {
        Write-Output "Preview completed. No Azure deployment or image push was performed. Re-run with -Apply after reviewing the what-if."
        return
    }

    if (-not $PSCmdlet.ShouldProcess($ResourceGroupName, 'Deploy control-plane placeholder')) {
        Write-Output 'Stopped before deploying the control-plane placeholder.'
        return
    }

    az deployment group create --resource-group $ResourceGroupName --subscription $SubscriptionId --name 'forge-control-plane-bootstrap' --template-file $templatePath --parameters "@$parameterPath" --only-show-errors
    if ($LASTEXITCODE -ne 0) {
        throw 'Placeholder deployment failed.'
    }

    $registry = (az deployment group show --resource-group $ResourceGroupName --subscription $SubscriptionId --name 'forge-control-plane-bootstrap' --query 'properties.outputs.containerRegistryLoginServer.value' --output tsv).Trim()
    if ([string]::IsNullOrWhiteSpace($registry)) {
        throw 'The deployment did not return a container registry login server.'
    }

    if ([string]::IsNullOrWhiteSpace($ImageTag)) {
        $ImageTag = (git -C $repoRoot rev-parse --short=12 HEAD).Trim()
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($ImageTag)) {
            $ImageTag = [DateTimeOffset]::UtcNow.ToString('yyyyMMdd-HHmmss')
        }
    }
    $fullImage = "$registry/$ImageRepository`:$ImageTag"

    if (-not $PSCmdlet.ShouldProcess($fullImage, 'Build and push control-plane image')) {
        Write-Output 'Stopped before building and pushing the control-plane image.'
        return
    }

    $registryName = $registry -replace '\.azurecr\.io$', ''
    az acr login --name $registryName --subscription $SubscriptionId
    if ($LASTEXITCODE -ne 0) {
        throw 'Azure Container Registry login failed.'
    }
    $registryLoginPerformed = $true

    docker build --platform linux/amd64 --build-arg NUGET_SOURCE=https://api.nuget.org/v3/index.json --tag $fullImage --file $dockerfilePath $dockerContext
    if ($LASTEXITCODE -ne 0) {
        throw 'Container image build failed.'
    }

    docker push $fullImage
    if ($LASTEXITCODE -ne 0) {
        throw 'Container image push failed.'
    }

    Remove-Item -LiteralPath $parameterPath -Force -Confirm:$false -WhatIf:$false
    $parameterPath = New-TemporaryParameterFile -ContainerImage $fullImage -DeploymentOptions $deploymentOptions -Confirm:$false -WhatIf:$false

    az deployment group what-if --resource-group $ResourceGroupName --subscription $SubscriptionId --template-file $templatePath --parameters "@$parameterPath" --only-show-errors
    if ($LASTEXITCODE -ne 0) {
        throw 'Real-image Bicep what-if failed.'
    }

    if (-not $PSCmdlet.ShouldProcess($ResourceGroupName, 'Deploy control-plane image')) {
        Write-Output 'Stopped before deploying the control-plane image.'
        return
    }

    az deployment group create --resource-group $ResourceGroupName --subscription $SubscriptionId --name 'forge-control-plane' --template-file $templatePath --parameters "@$parameterPath" --only-show-errors
    if ($LASTEXITCODE -ne 0) {
        throw 'Control-plane image deployment failed.'
    }

    $fqdn = (az deployment group show --resource-group $ResourceGroupName --subscription $SubscriptionId --name 'forge-control-plane' --query 'properties.outputs.containerAppFqdn.value' --output tsv).Trim()
    $cosmosAccount = (az deployment group show --resource-group $ResourceGroupName --subscription $SubscriptionId --name 'forge-control-plane' --query 'properties.outputs.cosmosAccountName.value' --output tsv).Trim()
    [pscustomobject]@{
        ResourceGroup = $ResourceGroupName
        Environment = $EnvironmentName
        Profile = $DeploymentProfile
        CosmosAccount = if ($cosmosAccount) { $cosmosAccount } else { $null }
        Image = $fullImage
        Url = if ($fqdn) { "https://$fqdn" } else { $null }
        Teardown = "az group delete --subscription $SubscriptionId --name $ResourceGroupName --yes"
    }
}
finally {
    if ($registryLoginPerformed -and $registry) {
        docker logout $registry | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Could not remove the temporary Docker login for '$registry'."
        }
    }
    if ($parameterPath -and (Test-Path -LiteralPath $parameterPath -PathType Leaf)) {
        Remove-Item -LiteralPath $parameterPath -Force -Confirm:$false -WhatIf:$false
    }
}
