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

The installer performs two reviewed deployments. For the Demo profile, the bootstrap keeps the existing sealed sample-image path. For the Private profile, the first deployment creates the registry, managed identity, Cosmos DB, private network, Key Vault, and storage but omits the Container App. The installer then builds the control plane with [src/control-plane/Dockerfile](../src/control-plane/Dockerfile), pushes it to that registry, validates or reconciles the Entra identity, previews the real image, and deploys the actual control plane as the first running image.

The Docker restore uses the public NuGet feed. The installer writes its generated parameter file only to the system temporary folder and removes it afterwards. It does not report success until `/health/live` and `/health/ready` both answer HTTP 200, and a dirty checkout receives a unique image tag.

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

A non-demo deployment uses the same installer and template with `-DeploymentProfile Private`, a required VNet prefix, and passwordless Entra bootstrap:

```powershell
./deploy/Deploy-ControlPlane.ps1 `
  -SubscriptionId $subscriptionId `
  -ResourceGroupName 'rg-forge-control-plane-private' `
  -EnvironmentName stg `
  -Location $location `
  -DeploymentProfile Private `
  -BootstrapPrivateIdentity `
  -VnetAddressPrefix '10.40.0.0/24' `
  -ScanResultsWorkspaceResourceId '<external-log-analytics-workspace-resource-id>'
```

Run that command first without `-Apply` to review the resource what-if. Preview mode performs no Entra mutation. Re-run it with `-Apply` after approval: the installer creates the support infrastructure without a sample Container App, builds and pushes only the real Forge image, then creates or reconciles the Entra app, app roles, a federated identity credential that trusts the control-plane managed identity, the operator role assignment, and the managed identity's Microsoft Graph `User.ReadBasic.All` application permission. It starts the real image, adds its redirect URI, and verifies health. It never creates or stores a client secret.

The signed-in account needs permission to create and update the app registration, add its federated credential, assign its Forge app roles, and grant the Microsoft Graph application permission. Use `-OperatorObjectId` in automation or `-OperatorRole operator` when the initial user should be read-only. Use `-SkipDirectoryPermissionGrant` only when you will grant `User.ReadBasic.All` separately; without it, owner validation during customer onboarding is unavailable.

For an already configured registration, omit `-BootstrapPrivateIdentity` and pass `-EntraClientId` and `-EntraTenantId`. Before the real image deploys, the installer requires the exact deployment ownership marker, ownership by the bootstrap operator, no long-lived app credential, the expected managed-identity federation, the exact canonical Forge roles/scope/endpoints, and a role-assignment-required service principal. The bootstrap path is recommended for a first install; an unrelated, same-name, or marker-only app is never adopted.

The recorded-results parameter is optional and valid only with `-DeploymentProfile Private`. Choose a persistent workspace other than the control plane's own application-logging workspace. The Bicep template grants the control-plane managed identity table-limited **Log Analytics Data Reader** access to `BCDRValidationResult_CL`; it does not send drill rows to the table. The selected workspace must already receive those rows from your drill or evidence pipeline.

The private profile enables the shared Data Protection key ring because it runs with multiple replicas. It still does not configure Container Apps built-in authentication; the app signs portal users in directly through Microsoft.Identity.Web and uses the managed-identity federated credential for its confidential-client authentication. Outside demo mode, the control plane uses its Cosmos-backed services and requires an accepted Forge role plus the configured tenant ID.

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

A Private bootstrap creates Entra objects outside the resource group. If a newly created app fails after publication, the installer rolls back that marker-owned app automatically. For a reused app, it rolls back only the exact role assignments created by that invocation and leaves the app for convergence. After a successful install, the result prints an `IdentityTeardown` command using the exact application client ID, ownership marker, tenant, managed-identity principal, and either the exact directory-assignment ID or `-SkipDirectoryPermissionCleanup` when no grant was requested. Review and run `pwsh ./deploy/Remove-ForgePrivateIdentity.ps1 ... -WhatIf` before successful-environment teardown. Repeating teardown after the app or grant is already gone is a safe no-op.

## Parameter examples

- [control-plane.demo.parameters.example.json](control-plane.demo.parameters.example.json) keeps the demo sealed and uses no real identifiers.
- The private path is generated safely by `Deploy-ControlPlane.ps1`; no committed parameter file contains real Entra or Azure environment identifiers.

For release and upgrade rules, see [docs/release-model.md](../docs/release-model.md).
