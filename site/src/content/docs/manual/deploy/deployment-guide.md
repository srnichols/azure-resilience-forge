---
title: Deployment guide
description: Preview the standalone Forge deployment flow with Bicep, what-if, and post-deployment checks.
sidebar:
  order: 1
---

:::caution[Preview]
The checked-in installer deploys the control plane and its support services. It is not a production-recovery release, and it does not create an Entra application, app roles, a real backup provider, or an end-to-end recovery proof.
:::

Use [`deploy/Deploy-ControlPlane.ps1`](https://github.com/srnichols/azure-resilience-forge/blob/main/deploy/Deploy-ControlPlane.ps1) for a clean evaluation install. The script validates Bicep, previews the deployment, creates the resource group only with `-Apply`, builds the image from this clone, pushes it to the registry created by the deployment, and redeploys with that image tag.

## 1. Prerequisites

- PowerShell 7.4 or later, Azure CLI with Bicep, Docker, and Git
- A subscription where you may deploy resources and create role assignments
- A resource group dedicated to this evaluation
- Permission to build and push an image to the deployment's registry

```powershell
az login
$subscriptionId = '<your-subscription-id>'
$resourceGroup = 'rg-forge-control-plane-demo'
$location = 'eastus2'

az group create --name $resourceGroup --location $location --subscription $subscriptionId
```

The all-zero subscription, tenant, and client identifiers found in examples are placeholders and are never deployable.

## 2. Preview the demo deployment

```powershell
./deploy/Deploy-ControlPlane.ps1 `
  -SubscriptionId $subscriptionId `
  -ResourceGroupName $resourceGroup `
  -Location $location
```

Review the what-if before applying it. Stop on a delete, an unexpected modification, or a policy denial. Demo mode is in-memory and its ingress is sealed by default.

## 3. Apply and publish the image

```powershell
./deploy/Deploy-ControlPlane.ps1 `
  -SubscriptionId $subscriptionId `
  -ResourceGroupName $resourceGroup `
  -Location $location `
  -Apply
```

The installer performs two deployments. The first creates the registry with the documented placeholder image. It then runs:

```text
docker build --platform linux/amd64
```

against `src/control-plane/Dockerfile`, pushes the image, runs a second what-if, and redeploys with the image that came from this checkout. It uses the public NuGet feed and writes environment-specific parameter JSON only under the system temp folder.

## 4. Private profile

A non-demo control plane uses the Cosmos-backed services and requires your own Entra application and tenant IDs:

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

`ScanResultsWorkspaceResourceId` is optional and is accepted only by the private profile. It connects **DR Reports** to recorded rows in `BCDRValidationResult_CL` and grants the control-plane identity table-limited **Log Analytics Data Reader** access. It doesn't publish rows and doesn't make the private profile a real-recovery proof. Use a persistent workspace other than the control plane's own application-logging workspace; see [Recorded drill results](/azure-resilience-forge/manual/operate/recorded-drill-results/).

The private profile enables the shared Data Protection key ring so sessions and antiforgery state survive replica and revision changes. The script does not create that Entra application, its app roles, or its assignments. It also does not create Container Apps built-in authentication. Protected requests still require `platform.admin`, `operator`, or `Forge.Automation` and the exact configured tenant; customer-delegated authorization is not part of this profile.

## 5. Verify

```powershell
Invoke-RestMethod 'https://<container-app-fqdn>/health/live'
Invoke-RestMethod 'https://<container-app-fqdn>/health/ready'
```

For a real deployment, also verify:

| Check | Expected result |
| --- | --- |
| Managed identity | Exists with scoped role assignments. |
| Cosmos DB | Public access disabled, local authentication disabled, the eight pinned containers present, and the control-plane data role assigned. |
| Key Vault and manifest storage | Public access disabled; signing and sealed-manifest configuration present. |
| Network | Private endpoints and DNS records exist for the private profile. |
| Monitoring | Container Apps application logs route to the deployed Log Analytics workspace. Resource-level diagnostic settings for the other services are not created by this template. |

## 6. Tear down an evaluation

```powershell
az group delete --subscription $subscriptionId --name $resourceGroup --yes
```

If the manifest-seal container has immutable data, Azure may refuse deletion. Do not unlock or delete production seals. Remove an empty evaluation environment only after following its immutability policy and confirming that no evidence remains.

## Related

- [Deployment models](/azure-resilience-forge/manual/get-started/deployment-models/)
- [Deployment Stacks](/azure-resilience-forge/manual/deploy/deployment-stacks/)
- [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/)
