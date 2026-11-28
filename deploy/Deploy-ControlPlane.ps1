#Requires -Version 7.4

<#
.SYNOPSIS
Previews and optionally deploys a clean Forge control-plane evaluation environment.

.DESCRIPTION
Deploys src/control-plane/infra/control-plane.bicep from a public clone. The command
never embeds a subscription, tenant, client, registry, host name, or IP address.

The Demo profile keeps state in memory, signs demo callers in as administrators, and
leaves ingress sealed unless DemoAllowedIpRanges is explicitly supplied. The Private
profile selects the zone-resilient Cosmos tier. Supply existing Entra application and
tenant identifiers, or use -BootstrapPrivateIdentity to create or reconcile one
passwordless app registration after the support infrastructure exists.

Without -Apply, the command runs validation and what-if only. -Apply creates the empty
resource group when necessary, deploys support infrastructure, builds and pushes the
control plane from this clone, optionally reconciles or validates the Private identity,
previews the real image, and redeploys with that tag.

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

.PARAMETER BootstrapPrivateIdentity
Create or reconcile the Entra app, app roles, managed-identity federation, operator assignment,
and Microsoft Graph read permission for a Private profile. Preview mode performs no identity
mutation.

.PARAMETER Apply
Allow resource-group, ACR, Bicep, Entra, and role-assignment mutations. Omit for preview only.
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

    [ValidatePattern('^$|^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')]
    [string]$EntraClientId = '',

    [ValidatePattern('^$|^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')]
    [string]$EntraTenantId = '',

    [string]$EntraTenantDomain = '',

    [switch]$BootstrapPrivateIdentity,

    [ValidateNotNullOrEmpty()]
    [string]$EntraApplicationName = '',

    [ValidatePattern('^$|^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$')]
    [string]$OperatorObjectId = '',

    [ValidateSet('platform.admin', 'operator')]
    [string]$OperatorRole = 'platform.admin',

    [switch]$SkipDirectoryPermissionGrant,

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

function Get-ForgeOwnershipMarker {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BootstrapSubscriptionId,
        [Parameter(Mandatory)][string]$BootstrapResourceGroupName
    )

    $source = "$($BootstrapSubscriptionId.ToLowerInvariant())/$($BootstrapResourceGroupName.ToLowerInvariant())"
    $hash = [Convert]::ToHexString(
        [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($source)))
    return "ForgeControlPlane-$($hash.Substring(0, 32).ToLowerInvariant())"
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
            deployContainerApp = @{ value = $DeploymentOptions.DeployContainerApp }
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

function Wait-ForgeControlPlaneHealth {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [int]$MaxAttempts = 18,
        [int]$DelaySeconds = 10,
        [int]$RequestTimeoutSeconds = 30
    )

    $baseUri = $BaseUrl.TrimEnd('/')
    $checks = @(
        "$baseUri/health/live",
        "$baseUri/health/ready"
    )
    $lastFailure = 'No health request completed.'

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        $allHealthy = $true
        foreach ($check in $checks) {
            try {
                $response = Invoke-WebRequest -Uri $check -Method Get -TimeoutSec $RequestTimeoutSeconds -UseBasicParsing
                if ($response.StatusCode -ne 200) {
                    $allHealthy = $false
                    $lastFailure = "$check returned HTTP $($response.StatusCode)."
                }
            }
            catch {
                $allHealthy = $false
                $lastFailure = "$check failed: $($_.Exception.Message)"
            }
        }

        if ($allHealthy) {
            return [pscustomobject]@{
                Status = 'Ready'
                Attempts = $attempt
                BaseUrl = $baseUri
            }
        }
        if ($attempt -lt $MaxAttempts -and $DelaySeconds -gt 0) {
            Start-Sleep -Seconds $DelaySeconds
        }
    }

    throw "Control plane health verification failed after $MaxAttempts attempts. $lastFailure"
}

function Invoke-ForgePrivateIdentityRollback {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Options)

    $identityResult = $Options.IdentityResult
    if (-not $identityResult) {
        return
    }

    if ([bool]$Options.CreatedByDeployment) {
        $removalScript = Join-Path $PSScriptRoot 'Remove-ForgePrivateIdentity.ps1'
        $removalOptions = @{
            TenantId = $identityResult.TenantId
            ApplicationClientId = $identityResult.ClientId
            OwnershipMarker = $Options.OwnershipMarker
            ManagedIdentityPrincipalId = $Options.ManagedIdentityPrincipalId
            Confirm = $false
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$Options.DirectoryReadAssignmentId)) {
            $removalOptions.DirectoryReadAssignmentId = $Options.DirectoryReadAssignmentId
        }
        else {
            $removalOptions.SkipDirectoryPermissionCleanup = $true
        }
        try {
            & $removalScript @removalOptions
            Write-Warning 'The newly created Private Forge identity was removed because the deployment did not complete.'
        }
        catch {
            Write-Warning "Automatic Private identity rollback failed: $($_.Exception.Message)"
        }
        return
    }

    $rollbackAssignments = @($Options.RollbackAssignments)
    $adminRestore = $Options.AdminRestore
    if (-not $adminRestore -and $rollbackAssignments.Count -eq 0) {
        return
    }

    $rollbackFailures = 0
    $preserveOperatorAssignment = $false
    if ($adminRestore) {
        try {
            Restore-ForgePrivateIdentityAssignment -Assignment $adminRestore -Confirm:$false | Out-Null
        }
        catch {
            $rollbackFailures++
            $preserveOperatorAssignment = $true
            Write-Warning "Could not restore the operator admin role after deployment rollback; the newly assigned operator role will be preserved. $($_.Exception.Message)"
        }
    }
    foreach ($assignment in $rollbackAssignments) {
        if ($preserveOperatorAssignment -and $assignment.PrincipalType -eq 'User') {
            continue
        }
        try {
            $null = Remove-ForgePrivateIdentityAssignment -Assignment $assignment -Confirm:$false
        }
        catch {
            $rollbackFailures++
            Write-Warning "Could not roll back a newly created Private identity role assignment '$($assignment.AssignmentId)': $($_.Exception.Message)"
        }
    }
    if ($rollbackFailures -eq 0) {
        Write-Warning 'New Private identity role assignments were rolled back because the deployment did not complete; the reused app remains available for convergence.'
    }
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
if ($demoMode -and $BootstrapPrivateIdentity) {
    throw 'BootstrapPrivateIdentity is valid only with the Private deployment profile.'
}

if (-not $demoMode) {
    $zeroGuid = '00000000-0000-0000-0000-000000000000'
    if (-not $BootstrapPrivateIdentity -and
        ([string]::IsNullOrWhiteSpace($EntraClientId) -or $EntraClientId -eq $zeroGuid)) {
        throw 'Private deployments require EntraClientId or -BootstrapPrivateIdentity.'
    }
    if (-not $BootstrapPrivateIdentity -and
        ([string]::IsNullOrWhiteSpace($EntraTenantId) -or $EntraTenantId -eq $zeroGuid)) {
        throw 'Private deployments require EntraTenantId or -BootstrapPrivateIdentity.'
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
    DeployContainerApp = $true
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
$privateIdentityModulePath = Join-Path $PSScriptRoot 'ForgePrivateIdentity.psm1'

if (-not $demoMode) {
    if (-not (Test-Path -LiteralPath $privateIdentityModulePath -PathType Leaf)) {
        throw "Private identity module not found: $privateIdentityModulePath"
    }
    Import-Module $privateIdentityModulePath -Force
}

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

if (-not $demoMode) {
    $tenantOutput = az account show --subscription $SubscriptionId --query tenantId --output tsv
    $selectedTenantId = [string]$tenantOutput
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($selectedTenantId)) {
        throw 'Could not resolve the Entra tenant from the selected Azure subscription.'
    }
    $selectedTenantId = $selectedTenantId.Trim()
    if (-not [string]::IsNullOrWhiteSpace($EntraTenantId) -and
        -not [string]::Equals($EntraTenantId, $selectedTenantId, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'EntraTenantId must match the selected subscription tenant.'
    }
    if ([string]::IsNullOrWhiteSpace($EntraTenantId)) {
        $EntraTenantId = $selectedTenantId
    }
    $deploymentOptions.EntraTenantId = $EntraTenantId
}

if ($BootstrapPrivateIdentity) {
    if ([string]::IsNullOrWhiteSpace($EntraClientId)) {
        $deploymentOptions.EntraClientId = '00000000-0000-0000-0000-000000000001'
    }
    if ([string]::IsNullOrWhiteSpace($EntraApplicationName)) {
        $EntraApplicationName = "Forge Control Plane - $ResourceGroupName"
    }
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
$privateIdentityResult = $null
$privateIdentityOwnershipMarker = $null
$privateIdentityCreatedByDeployment = $false
$privateIdentityDirectoryAssignmentId = $null
$privateIdentityAdminRestore = $null
$privateIdentityRollbackAssignments = [System.Collections.Generic.List[object]]::new()
$managedIdentityClientId = $null
$managedIdentityPrincipalId = $null
$identityOptions = $null
$deploymentCompleted = $false
$identityRollbackAttempted = $false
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

    if (-not $demoMode) {
        $deploymentOptions.DeployContainerApp = $false
        Remove-Item -LiteralPath $parameterPath -Force -Confirm:$false -WhatIf:$false
        $parameterPath = New-TemporaryParameterFile -ContainerImage 'mcr.microsoft.com/dotnet/samples:aspnetapp' -DeploymentOptions $deploymentOptions -Confirm:$false -WhatIf:$false
        az deployment group what-if --resource-group $ResourceGroupName --subscription $SubscriptionId --template-file $templatePath --parameters "@$parameterPath" --only-show-errors
        if ($LASTEXITCODE -ne 0) {
            throw 'Infrastructure-only Private Bicep what-if failed.'
        }
    }

    if (-not $PSCmdlet.ShouldProcess($ResourceGroupName, 'Deploy control-plane infrastructure bootstrap')) {
        Write-Output 'Stopped before deploying the control-plane infrastructure bootstrap.'
        return
    }

    az deployment group create --resource-group $ResourceGroupName --subscription $SubscriptionId --name 'forge-control-plane-bootstrap' --template-file $templatePath --parameters "@$parameterPath" --only-show-errors
    if ($LASTEXITCODE -ne 0) {
        throw 'Control-plane infrastructure bootstrap deployment failed.'
    }

    $registry = (az deployment group show --resource-group $ResourceGroupName --subscription $SubscriptionId --name 'forge-control-plane-bootstrap' --query 'properties.outputs.containerRegistryLoginServer.value' --output tsv).Trim()
    if ([string]::IsNullOrWhiteSpace($registry)) {
        throw 'The deployment did not return a container registry login server.'
    }

    if (-not $demoMode) {
        $managedIdentityClientId = (az deployment group show --resource-group $ResourceGroupName --subscription $SubscriptionId --name 'forge-control-plane-bootstrap' --query 'properties.outputs.managedIdentityClientId.value' --output tsv).Trim()
        $managedIdentityPrincipalId = (az deployment group show --resource-group $ResourceGroupName --subscription $SubscriptionId --name 'forge-control-plane-bootstrap' --query 'properties.outputs.managedIdentityPrincipalId.value' --output tsv).Trim()
        if ([string]::IsNullOrWhiteSpace($managedIdentityClientId) -or
            [string]::IsNullOrWhiteSpace($managedIdentityPrincipalId)) {
            throw 'The infrastructure deployment did not return the managed identity IDs needed for the Private profile.'
        }
        $privateIdentityOwnershipMarker = Get-ForgeOwnershipMarker -BootstrapSubscriptionId $SubscriptionId -BootstrapResourceGroupName $ResourceGroupName
    }

    if ([string]::IsNullOrWhiteSpace($ImageTag)) {
        $ImageTag = (git -C $repoRoot rev-parse --short=12 HEAD)
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($ImageTag)) {
            $ImageTag = [DateTimeOffset]::UtcNow.ToString('yyyyMMdd-HHmmss')
        }
        else {
            $ImageTag = ([string]$ImageTag).Trim()
            $worktreeChanges = git -C $repoRoot status --porcelain --untracked-files=all
            if ($LASTEXITCODE -ne 0) {
                throw 'Could not determine whether the deployment checkout is clean.'
            }
            if ($worktreeChanges) {
                $dirtySuffix = [Guid]::NewGuid().ToString('N').Substring(0, 12)
                $ImageTag = "$ImageTag-dirty-$dirtySuffix"
            }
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

    if (-not $demoMode) {
        $identityOptions = @{
            TenantId = $EntraTenantId
            DisplayName = $EntraApplicationName
            OwnershipMarker = $privateIdentityOwnershipMarker
            ManagedIdentityClientId = $managedIdentityClientId
            ManagedIdentityPrincipalId = $managedIdentityPrincipalId
        }
        if (-not [string]::IsNullOrWhiteSpace($EntraClientId)) {
            $identityOptions.ApplicationClientId = $EntraClientId
        }
        if (-not [string]::IsNullOrWhiteSpace($OperatorObjectId)) {
            $identityOptions.OperatorObjectId = $OperatorObjectId
        }

        if ($BootstrapPrivateIdentity) {
            if (-not $PSCmdlet.ShouldProcess($EntraApplicationName, 'Create or reconcile the Private Forge identity')) {
                Write-Output 'Stopped before creating or reconciling the Private Forge identity.'
                return
            }
            $identityOptions.OperatorRole = $OperatorRole
            $identityOptions.GrantDirectoryRead = -not $SkipDirectoryPermissionGrant

            $privateIdentityResult = Initialize-ForgePrivateIdentity -Options $identityOptions -Confirm:$false
            $privateIdentityCreatedByDeployment = [bool]$privateIdentityResult.ApplicationCreated
            if ($privateIdentityResult.OperatorAssignment) {
                $privateIdentityRollbackAssignments.Add($privateIdentityResult.OperatorAssignment)
            }
            if (-not [string]::IsNullOrWhiteSpace([string]$privateIdentityResult.DirectoryReadAssignmentId)) {
                $privateIdentityDirectoryAssignmentId = [string]$privateIdentityResult.DirectoryReadAssignmentId
            }
            if ($privateIdentityResult.DirectoryReadAssignmentCreated) {
                $privateIdentityRollbackAssignments.Add($privateIdentityResult.DirectoryReadAssignment)
            }
            if ($privateIdentityResult.OperatorAdminAssignmentRestore) {
                $privateIdentityAdminRestore = $privateIdentityResult.OperatorAdminAssignmentRestore
            }
            $deploymentOptions.EntraClientId = $privateIdentityResult.ClientId
            $deploymentOptions.EntraTenantId = $privateIdentityResult.TenantId
        }
        else {
            $privateIdentityResult = Assert-ForgePrivateIdentityConfiguration -Options $identityOptions
        }
    }

    $deploymentOptions.DeployContainerApp = $true
    Remove-Item -LiteralPath $parameterPath -Force -Confirm:$false -WhatIf:$false
    $parameterPath = New-TemporaryParameterFile -ContainerImage $fullImage -DeploymentOptions $deploymentOptions -Confirm:$false -WhatIf:$false

    az deployment group what-if --resource-group $ResourceGroupName --subscription $SubscriptionId --template-file $templatePath --parameters "@$parameterPath" --only-show-errors
    if ($LASTEXITCODE -ne 0) {
        throw 'Real-image Bicep what-if failed.'
    }

    if (-not $PSCmdlet.ShouldProcess($ResourceGroupName, 'Deploy control-plane image')) {
        throw 'The control-plane image deployment was declined after identity reconciliation; rolling back the accepted identity changes.'
    }

    az deployment group create --resource-group $ResourceGroupName --subscription $SubscriptionId --name 'forge-control-plane' --template-file $templatePath --parameters "@$parameterPath" --only-show-errors
    if ($LASTEXITCODE -ne 0) {
        throw 'Control-plane image deployment failed.'
    }

    $fqdnOutput = az deployment group show --resource-group $ResourceGroupName --subscription $SubscriptionId --name 'forge-control-plane' --query 'properties.outputs.containerAppFqdn.value' --output tsv
    $fqdn = if ($fqdnOutput) { ([string]$fqdnOutput).Trim() } else { '' }
    $cosmosOutput = az deployment group show --resource-group $ResourceGroupName --subscription $SubscriptionId --name 'forge-control-plane' --query 'properties.outputs.cosmosAccountName.value' --output tsv
    $cosmosAccount = if ($cosmosOutput) { ([string]$cosmosOutput).Trim() } else { '' }

    if ([string]::IsNullOrWhiteSpace($fqdn)) {
        throw 'The final deployment did not return the Container App FQDN needed for health verification.'
    }

    if ($BootstrapPrivateIdentity) {
        $redirectOptions = @{}
        foreach ($entry in $identityOptions.GetEnumerator()) {
            $redirectOptions[$entry.Key] = $entry.Value
        }
        $redirectOptions.RedirectUri = "https://$fqdn/signin-oidc"
        $redirectOptions.LogoutUri = "https://$fqdn/"
        $redirectOptions.ApplicationClientId = $privateIdentityResult.ClientId
        $privateIdentityResult = Initialize-ForgePrivateIdentity -Options $redirectOptions -Confirm:$false
        if ($privateIdentityResult.OperatorAssignmentCreated -and
            -not @($privateIdentityRollbackAssignments | Where-Object {
                    [string]::Equals([string]$_.AssignmentId, [string]$privateIdentityResult.OperatorAssignment.AssignmentId, [StringComparison]::OrdinalIgnoreCase)
                }).Count) {
            $privateIdentityRollbackAssignments.Add($privateIdentityResult.OperatorAssignment)
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$privateIdentityResult.DirectoryReadAssignmentId)) {
            $privateIdentityDirectoryAssignmentId = [string]$privateIdentityResult.DirectoryReadAssignmentId
        }
        if ($privateIdentityResult.DirectoryReadAssignmentCreated -and
            -not @($privateIdentityRollbackAssignments | Where-Object {
                    [string]::Equals([string]$_.AssignmentId, [string]$privateIdentityResult.DirectoryReadAssignment.AssignmentId, [StringComparison]::OrdinalIgnoreCase)
                }).Count) {
            $privateIdentityRollbackAssignments.Add($privateIdentityResult.DirectoryReadAssignment)
        }
        if ($privateIdentityResult.OperatorAdminAssignmentRestore) {
            $privateIdentityAdminRestore = $privateIdentityResult.OperatorAdminAssignmentRestore
        }
    }

    if (-not $demoMode) {
        $validationOptions = @{}
        foreach ($entry in $identityOptions.GetEnumerator()) {
            $validationOptions[$entry.Key] = $entry.Value
        }
        $validationOptions.ApplicationClientId = $privateIdentityResult.ClientId
        $validationOptions.ExpectedRedirectUri = "https://$fqdn/signin-oidc"
        $validationOptions.ExpectedLogoutUri = "https://$fqdn/"
        $null = Assert-ForgePrivateIdentityConfiguration -Options $validationOptions
    }

    $health = Wait-ForgeControlPlaneHealth -BaseUrl "https://$fqdn"

    $deploymentResult = [pscustomobject]@{
        ResourceGroup = $ResourceGroupName
        Environment = $EnvironmentName
        Profile = $DeploymentProfile
        CosmosAccount = if ($cosmosAccount) { $cosmosAccount } else { $null }
        Image = $fullImage
        Url = "https://$fqdn"
        Health = $health.Status
        HealthAttempts = $health.Attempts
        EntraClientId = if ($privateIdentityResult) { $privateIdentityResult.ClientId } else { $EntraClientId }
        EntraTenantId = if ($privateIdentityResult) { $privateIdentityResult.TenantId } else { $EntraTenantId }
        OperatorRole = if ($privateIdentityResult) { $privateIdentityResult.OperatorRole } else { $null }
        IdentityTeardown = if ($privateIdentityResult -and $BootstrapPrivateIdentity) {
            $assignmentArgument = if ($privateIdentityDirectoryAssignmentId) {
                " -DirectoryReadAssignmentId '$privateIdentityDirectoryAssignmentId'"
            }
            else {
                ' -SkipDirectoryPermissionCleanup'
            }
            "pwsh ./deploy/Remove-ForgePrivateIdentity.ps1 -TenantId '$($privateIdentityResult.TenantId)' -ApplicationClientId '$($privateIdentityResult.ClientId)' -OwnershipMarker '$privateIdentityOwnershipMarker' -ManagedIdentityPrincipalId '$managedIdentityPrincipalId'$assignmentArgument"
        }
        else {
            $null
        }
        Teardown = "az group delete --subscription $SubscriptionId --name $ResourceGroupName --yes"
    }
    $deploymentCompleted = $true
    $deploymentResult
}
catch {
    $identityRollbackAttempted = $true
    Invoke-ForgePrivateIdentityRollback -Options @{
        IdentityResult = $privateIdentityResult
        CreatedByDeployment = $privateIdentityCreatedByDeployment
        OwnershipMarker = $privateIdentityOwnershipMarker
        ManagedIdentityPrincipalId = $managedIdentityPrincipalId
        DirectoryReadAssignmentId = $privateIdentityDirectoryAssignmentId
        AdminRestore = $privateIdentityAdminRestore
        RollbackAssignments = $privateIdentityRollbackAssignments
    }
    throw
}
finally {
    if (-not $deploymentCompleted -and -not $identityRollbackAttempted -and $privateIdentityResult) {
        $identityRollbackAttempted = $true
        Invoke-ForgePrivateIdentityRollback -Options @{
            IdentityResult = $privateIdentityResult
            CreatedByDeployment = $privateIdentityCreatedByDeployment
            OwnershipMarker = $privateIdentityOwnershipMarker
            ManagedIdentityPrincipalId = $managedIdentityPrincipalId
            DirectoryReadAssignmentId = $privateIdentityDirectoryAssignmentId
            AdminRestore = $privateIdentityAdminRestore
            RollbackAssignments = $privateIdentityRollbackAssignments
        }
    }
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
