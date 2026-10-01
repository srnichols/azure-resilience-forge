---
title: Deployment guide
description: Preview the standalone Forge deployment flow with Bicep, what-if, and post-deployment checks.
sidebar:
  order: 1
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

This guide shows the intended standalone deployment flow for Forge infrastructure. Use it after you have selected a deployment model and prepared prerequisites.

## Deployment layers

| Layer | Purpose |
| --- | --- |
| Foundation | Core Forge Cell modules: governance, networking, identity, storage, monitoring, and compute. |
| Workflows | Templates that compose foundation modules for Recovery Twins, Validation Twins, and related patterns. |
| Standalone | Customer-managed orchestration for on-premises-to-Azure or cloud-to-Azure deployments. |

## 1. Set variables

```powershell
$subscriptionId = '00000000-0000-0000-0000-000000000000'
$location = 'eastus2'
$resourceGroup = 'rg-forge-cell-dev-001-dev'
$deploymentName = 'forge-cell-dev-001'

az account set --subscription $subscriptionId
```

## 2. Confirm the resource group name

The Forge Cell template is subscription-scoped and creates its own resource group, so you don't create one first. By default, the group is named `rg-forge-<cellId>-<environment>`; set the `resourceGroupName` parameter to override it. Make sure `$resourceGroup` matches the name your parameters produce, because later steps use it.

## 3. Prepare parameters

Start from the parameter file that matches your model and cell type. Use placeholders in examples and keep secrets out of parameter files.

| Scenario | Parameter starting point |
| --- | --- |
| On-premises-to-Azure | `src/config/deployment-models/otc/otc.parameters.json` |
| Cloud-to-Azure | `src/config/deployment-models/ctc/ctc.parameters.json` |
| Validation Twin | `src/bicep/foundation/cell-core/validation-twin/main.bicepparam` |

Required values include location, customer ID, cell ID, cell type, data residency, monthly budget, and all required tags.

## 4. Preview with what-if

```powershell
az deployment sub what-if `
  --location $location `
  --template-file src/bicep/foundation/cell-core/main.bicep `
  --parameters .\my-deployment.parameters.json `
  --only-show-errors
```

Review the preview before applying it:

| Change type | What to do |
| --- | --- |
| Create | Confirm the resources match your target cell. |
| Modify | Confirm the property changes are expected. |
| Delete | Stop unless you intentionally planned removal. |

## 5. Deploy

```powershell
az deployment sub create `
  --location $location `
  --template-file src/bicep/foundation/cell-core/main.bicep `
  --parameters .\my-deployment.parameters.json `
  --name $deploymentName `
  --only-show-errors
```

The foundation deployment should create or configure networking, identity, storage, monitoring, and compute resources.

## 6. Verify

```powershell
az deployment sub show `
  --name $deploymentName `
  --query "properties.provisioningState" `
  --output tsv

az resource list `
  --resource-group $resourceGroup `
  --output table
```

Then verify the operational basics:

| Check | Expected result |
| --- | --- |
| Managed identity | Exists and has only scoped role assignments. |
| Storage | Public access disabled, soft delete enabled, immutable containers configured where applicable. |
| Key Vault | Purge protection and private access enabled for production-like deployments. |
| Network | No public IPs on workload VMs; private endpoints resolve as private addresses. |
| Monitoring | Diagnostic settings point to the expected workspace. |

## 7. Schedule validation

After deployment, run a validation drill in a separate Validation Twin instead of treating a successful deployment as proof of recovery.

## Related

- [Deployment models](/azure-resilience-forge/manual/get-started/deployment-models/)
- [Deployment Stacks](/azure-resilience-forge/manual/deploy/deployment-stacks/)
- [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/)
