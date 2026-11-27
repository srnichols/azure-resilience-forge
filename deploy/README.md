# Deploy the control plane

This repository now includes a clean, parameterized control-plane deployment path. The installer builds the image from this clone, uses managed identity and the checked-in Bicep template, and never embeds a subscription, tenant, client ID, registry, host name, or IP address in source.

The default path is a **demo evaluation**, not a production deployment. Demo mode uses in-memory sample data and signs an admitted caller in with demo roles, so the template seals ingress unless you explicitly provide your own IPv4 range. Never put customer data into it.

## Prerequisites

- Azure CLI with Bicep
- PowerShell 7.4 or later
- Docker
- Git
- An Azure subscription and permission to deploy the control plane resources and their role assignments
- A resource group that does not contain other unrelated workloads

Sign in and select your subscription before running the installer:

```powershell
az login
az account show --query '{name:name, tenantId:tenantId, id:id}'
```

## Preview first

Create an empty resource group so `az deployment group what-if` has a scope, then run the installer without `-Apply`:

```powershell
$subscriptionId = '<your-subscription-id>'
$resourceGroup = 'rg-forge-control-plane-demo'
$location = 'eastus2'

az group create --name $resourceGroup --location $location --subscription $subscriptionId

./deploy/Deploy-ControlPlane.ps1 `
  -SubscriptionId $subscriptionId `
  -ResourceGroupName $resourceGroup `
  -Location $location
```

The preview is read-only. Review it and stop on any delete, unexpected modification, or policy denial.

## Deploy the demo control plane

After reviewing the preview, apply the deployment and image update:

```powershell
./deploy/Deploy-ControlPlane.ps1 `
  -SubscriptionId $subscriptionId `
  -ResourceGroupName $resourceGroup `
  -Location $location `
  -Apply
```

The installer performs two reviewed deployments:

1. It deploys the Bicep template with the placeholder image so Azure Container Registry exists.
2. It builds the control plane with [src/control-plane/Dockerfile](../src/control-plane/Dockerfile), pushes it to that registry, previews the real image, and redeploys the control plane.

The Docker restore uses the public NuGet feed. The installer writes its generated parameter file only to the system temporary folder and removes it afterwards.

## Open a sealed demo safely

Demo ingress is sealed by default. To inspect the portal from one machine, add that machine's public IPv4 address as a temporary `/32` allow rule, then remove it after the session:

```powershell
$appName = "ca-forge-cp-dev-$location"
$myIp = (Invoke-RestMethod https://api.ipify.org).Trim()

az containerapp ingress access-restriction set `
  --resource-group $resourceGroup `
  --name $appName `
  --rule-name local-session `
  --ip-address "$myIp/32" `
  --action Allow `
  --description 'Temporary local evaluation'

az containerapp ingress access-restriction remove `
  --resource-group $resourceGroup `
  --name $appName `
  --rule-name local-session
```

Do not expose demo mode broadly. It uses in-memory sample data and demo administrator roles.

## Non-demo private profile

A non-demo deployment uses the same installer and template with `-DeploymentProfile Private`, a required VNet prefix, and your own Entra application and tenant IDs:

```powershell
./deploy/Deploy-ControlPlane.ps1 `
  -SubscriptionId $subscriptionId `
  -ResourceGroupName 'rg-forge-control-plane-private' `
  -EnvironmentName stg `
  -Location $location `
  -DeploymentProfile Private `
  -VnetAddressPrefix '10.40.0.0/24' `
  -EntraClientId '<your-entra-app-client-id>' `
  -EntraTenantId '<your-entra-tenant-id>' `
  -EntraTenantDomain '<your-tenant-domain>' `
  -ScanResultsWorkspaceResourceId '<external-log-analytics-workspace-resource-id>'
```

The recorded-results parameter is optional and valid only with `-DeploymentProfile Private`. Choose a persistent workspace other than the control plane's own application-logging workspace. The Bicep template grants the control-plane managed identity table-limited **Log Analytics Data Reader** access to `BCDRValidationResult_CL`; it does not send drill rows to the table. The selected workspace must already receive those rows from your drill or evidence pipeline.

The private profile enables the shared Data Protection key ring because it runs with multiple replicas. The installer does **not** create an Entra application, app roles, role assignments in Entra ID, or Container Apps built-in authentication. Configure those separately in your own tenant before relying on the private profile. Outside demo mode, the control plane uses its Cosmos-backed services and requires an accepted Forge role plus the configured tenant ID.

Private networking and dependency readiness are part of the checked-in control-plane template. Live customer onboarding, customer-delegated authorization, real backup restores, and signed recovery evidence remain explicit release gates. See the [recorded-results runbook](../docs/runbooks/scan-results-feed.md) for setup, verification, failure states, and rollback.

## Verify and tear down

The installer prints the deployed Container App URL and the resource-group-unique Cosmos account name. Check the liveness and readiness endpoints, then inspect the Cosmos, Key Vault, storage, private endpoint, and role-assignment state:

```powershell
Invoke-RestMethod 'https://<container-app-fqdn>/health/live'
Invoke-RestMethod 'https://<container-app-fqdn>/health/ready'
```

For a disposable evaluation environment, delete the resource group when testing is complete:

```powershell
az group delete --subscription $subscriptionId --name $resourceGroup --yes
```

If the manifest-seal container has immutable data, Azure can refuse storage-account or resource-group deletion. Do not unlock or delete production seals. For an empty disposable demo, follow the storage-account policy in your subscription before teardown; keep the resource group until the policy allows safe deletion.

## Parameter examples

- [control-plane.demo.parameters.example.json](control-plane.demo.parameters.example.json) keeps the demo sealed and uses no real identifiers.
- The private path is generated safely by `Deploy-ControlPlane.ps1`; no committed parameter file contains real Entra or Azure environment identifiers.

For release and upgrade rules, see [docs/release-model.md](../docs/release-model.md).
