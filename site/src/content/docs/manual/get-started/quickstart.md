---
title: Quickstart
description: Preview the fastest path to a first Forge Cell deployment in a non-production subscription.
sidebar:
  order: 3
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

This quickstart deploys an empty Forge Cell. It doesn't restore a backup, run a drill, or produce a score. To see what a drill looks like, start with [Try Forge in 10 minutes](/azure-resilience-forge/manual/get-started/explore-the-portal/), which needs no Azure subscription.

Use this quickstart to understand the intended flow for deploying a first Forge Cell. Run it only in a non-production subscription.

## Before you start

Complete [Prerequisites](/azure-resilience-forge/manual/get-started/prerequisites/) first. You need Azure CLI, Bicep, PowerShell 7, Azure Developer CLI (`azd`), .NET 10 SDK, Git, and permission to create role assignments.

## 1. Clone and sign in

```powershell
git clone https://github.com/srnichols/azure-resilience-forge.git
Set-Location azure-resilience-forge

az login
az account set --subscription 00000000-0000-0000-0000-000000000000
azd auth login
```

## 2. Review the parameter file

The Validation Twin template is subscription-scoped and creates its own resource group. Its development parameter file is `src/bicep/foundation/cell-core/validation-twin/main.bicepparam`, which binds to the template next to it.

| Parameter | Value in the dev file | Change it when |
| --- | --- | --- |
| `location` | `westus3` | You want a different region |
| `resourceGroupName` | `rg-forge-vtwin-dev-001` | The name collides with an existing resource group |
| `ttlMinutes` | `90` | Your drill needs more time before the cell's expiry time. The cell isn't deleted automatically. |
| `monthlyBudgetUSD` | `200` | You want a different budget alert threshold |

To learn how Validation Twins differ from other cell types, see [Forge Cells and twins](/azure-resilience-forge/manual/foundations/forge-cells-and-twins/).

## 3. Preview with what-if

Always preview before you deploy:

```powershell
az deployment sub what-if `
  --location westus3 `
  --parameters src/bicep/foundation/cell-core/validation-twin/main.bicepparam
```

Review the output for unexpected delete or modify operations. Stop if the changes don't match your intent.

## 4. Deploy the Validation Twin

```powershell
az deployment sub create `
  --name forge-dev-validation-001 `
  --location westus3 `
  --parameters src/bicep/foundation/cell-core/validation-twin/main.bicepparam
```

## 5. Verify the deployment

```powershell
az deployment sub show `
  --name forge-dev-validation-001 `
  --query properties.provisioningState `
  --output tsv

az resource list `
  --resource-group rg-forge-vtwin-dev-001 `
  --output table
```

The provisioning state should be `Succeeded`, and the resource group should contain networking, identity, storage, and monitoring resources. Exact names and counts may change before release.

## Clean up

A Validation Twin is designed to be torn down after a drill. To remove it now:

```powershell
az group delete --name rg-forge-vtwin-dev-001 --yes
```
## Related

- [Deployment guide](/azure-resilience-forge/manual/deploy/deployment-guide/)
- [Deployment Stacks](/azure-resilience-forge/manual/deploy/deployment-stacks/)
- [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/)
