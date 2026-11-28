---
title: Quickstart
description: Target Forge Cell deployment steps for after public import; not runnable from the current public preview tree.
sidebar:
  order: 3
---

:::caution[Public release boundary]
The Forge Cell Bicep path below is implemented in project source and pending public import. The referenced templates do not exist in this public preview release tree, so this is a target procedure and its commands are not runnable here.
:::

The target quickstart deploys an empty Forge Cell only. It doesn't restore a backup, run a drill, or produce a score. The runnable public preview is [Try Forge in 10 minutes](/azure-resilience-forge/manual/get-started/explore-the-portal/), which shows simulated portal behavior and needs no Azure subscription.

:::note[Target quickstart boundary]
After public import, the target commands stop after infrastructure deployment and resource checks. They don't create a recovery point, restore a workload, or produce drill evidence. Project-source Validation Twin stages 2 to 5 are mock, and cleanup is operator-run.
:::

![PROJECT SOURCE: a Forge Cell and mock Validation Twin path implemented upstream and pending public import. PUBLIC PREVIEW: no runnable cell deployment. TARGET: real restore, checks, measured RTO/RPO, proof, and automatic cleanup.](../../../../assets/diagrams/cell-and-twins-1.svg)

_Figure: The diagram is a target deployment map, not a public-preview command path. The imported source path uses mock stages 2 to 5 and operator-run cleanup._

Use these steps to understand the intended flow after public import. Run any later deployment only in a non-production subscription.

## Target procedure after public import

After the Forge Cell templates are imported, complete [Prerequisites](/azure-resilience-forge/manual/get-started/prerequisites/) first. The project-source path uses Azure CLI, Bicep, PowerShell 7, Azure Developer CLI (`azd`), .NET 10 SDK, Git, and permission to create role assignments. None of the cell commands below are runnable from the public preview tree today.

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

## Target operator cleanup

After a future drill, an operator must remove the Validation Twin; automatic cleanup is not implemented in the project-source path. The public preview cannot run this command:

```powershell
az group delete --name rg-forge-vtwin-dev-001 --yes
```

## Related

- [Deployment guide](/azure-resilience-forge/manual/deploy/deployment-guide/)
- [Deployment Stacks](/azure-resilience-forge/manual/deploy/deployment-stacks/)
- [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/)
