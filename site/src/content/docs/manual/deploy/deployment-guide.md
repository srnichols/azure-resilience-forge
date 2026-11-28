---
title: Deployment guide
description: Preview the standalone Forge deployment flow with Bicep, what-if, and post-deployment checks.
sidebar:
  order: 1
---

:::caution[Preview]
The checked-in installer can deploy the control plane and bootstrap its Entra application and managed-identity federation. It is not a production-recovery release: the real backup provider and end-to-end recovery proof are still release gates.
:::

Use [`deploy/Deploy-ControlPlane.ps1`](https://github.com/srnichols/azure-resilience-forge/blob/main/deploy/Deploy-ControlPlane.ps1) for a clean evaluation install. The script validates Bicep, previews the deployment, creates the resource group only with `-Apply`, builds the image from this clone, pushes it to the registry created by the deployment, and redeploys with that image tag.

:::tip[Choose a profile before you deploy]
Use `Demo` for an in-memory evaluation with sealed ingress. Use `Private` when you need the Cosmos-backed control plane, Microsoft Entra sign-in, managed-identity federation, and private service access. A profile is a control-plane choice, not a recovery-readiness rating.
:::

![Deployment profile choice between an in-memory Demo control plane and a private Cosmos-backed control plane, with both paths requiring preview, review, deliberate apply, and health checks](../../../../assets/diagrams/deployment-profiles.svg)

_Figure: Deployment profiles shape the control plane. Neither profile proves a backup restore or workload recovery._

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

The installer performs two deployments. For Demo, the first keeps the sealed sample-image path so the registry can be bootstrapped. For Private, the first deployment creates support infrastructure but no Container App; the actual Forge image is the first app image. The installer runs:

```text
docker build --platform linux/amd64
```

against `src/control-plane/Dockerfile`, pushes the image, runs a second what-if, deploys it, and waits for `/health/live` and `/health/ready` to answer HTTP 200. It uses the public NuGet feed and writes environment-specific parameter JSON only under the system temp folder. Dirty checkouts receive unique image tags.

## 4. Private profile

A non-demo control plane uses the Cosmos-backed services. The recommended path lets the installer create or reuse the dedicated Entra application without a client secret:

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

Run the command without `-Apply` first. It shows the infrastructure what-if and performs no Entra mutation. After approval, re-run it with `-Apply`. The installer creates support infrastructure without a Container App, builds and pushes the real image, then registers or reconciles the app and Forge roles, adds a federated credential for the control-plane managed identity, assigns the signed-in operator as `platform.admin`, and grants the identity Microsoft Graph `User.ReadBasic.All`. It deploys that Container App image, adds its redirect URI, and waits for both health endpoints. No client secret is created. `-OperatorObjectId`, `-OperatorRole` and `-SkipDirectoryPermissionGrant` are available when the deployment runs under automation or your organization separates those approvals.

If `-BootstrapPrivateIdentity` is omitted, pass `-EntraClientId` and `-EntraTenantId` for an app previously configured by this installer. Before the real image deploys, Forge validates the exact deployment ownership marker and bootstrap-operator ownership, refuses long-lived app credentials, verifies the expected managed-identity federation and audience, checks the exact canonical Forge role/scope/redirect manifest, and requires the service principal's role assignment gate. Same-name, unrelated, and marker-only apps are never adopted. The bootstrap path is recommended because the identity principal exists only after the infrastructure's first deployment.

`ScanResultsWorkspaceResourceId` is optional and is accepted only by the private profile. It connects **DR Reports** to recorded rows in `BCDRValidationResult_CL` and grants the control-plane identity table-limited **Log Analytics Data Reader** access. It doesn't publish rows and doesn't make the private profile a real-recovery proof. Use a persistent workspace other than the control plane's own application-logging workspace; see [Recorded drill results](/azure-resilience-forge/manual/operate/recorded-drill-results/).

The private profile enables the shared Data Protection key ring so sessions and antiforgery state survive replica and revision changes. The app signs portal users in directly through Microsoft.Identity.Web and uses the managed-identity federated credential for confidential-client authentication. Protected requests still require `platform.admin`, `operator`, or `Forge.Automation` and the exact configured tenant; customer-delegated authorization is not part of this profile.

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

A successful Private bootstrap creates Entra objects outside the resource group. Preserve and review the installer's `IdentityTeardown` command; it binds cleanup to the exact app, ownership marker, managed identity, and either the exact directory-assignment ID or `-SkipDirectoryPermissionCleanup`. Run it with `-WhatIf` before deletion; repeating a completed teardown is idempotent. A failed install rolls back an app created by that invocation. On a reused app it removes only exact grants created by that invocation and never deletes the app.

## Related

- [Deployment models](/azure-resilience-forge/manual/get-started/deployment-models/)
- [Deployment Stacks](/azure-resilience-forge/manual/deploy/deployment-stacks/)
- [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/)
