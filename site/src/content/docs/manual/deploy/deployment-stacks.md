---
title: Deployment Stacks
description: Use Azure Deployment Stacks to manage Forge Cell lifecycle, deny settings, and cleanup.
sidebar:
  order: 2
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

Azure Deployment Stacks manage a group of Azure resources as a unit. They are useful for Forge because a cell contains many related resources and ephemeral cells must be cleaned up reliably.

Learn more in the Azure documentation for [Deployment Stacks](https://learn.microsoft.com/azure/azure-resource-manager/bicep/deployment-stacks).

## Why use stacks for Forge?

| Need | How stacks help |
| --- | --- |
| Complete cleanup | Delete all managed resources when an ephemeral cell is no longer needed. |
| Drift prevention | Deny settings can block portal edits and ad-hoc deletes outside the template path. |
| Lifecycle visibility | List which resources are managed by a stack. |
| Safer updates | Reapply the template through one lifecycle boundary. |

## Recommended deny settings

| Environment | Deny mode | Rationale |
| --- | --- | --- |
| Dev | `None` | Allows experimentation while templates evolve. |
| Staging | `DenyDelete` | Prevents accidental removal but allows limited investigation. |
| Production-like | `DenyWriteAndDelete` | Requires changes to flow through infrastructure as code. |

Keep break-glass access separate and audited. Do not use deny settings as a substitute for least-privilege role assignments.

## Create a subscription stack

Forge Cell templates are subscription-scoped and create their own resource group, so use one subscription-scope stack per Forge Cell:

```powershell
az stack sub create `
  --name forge-cell-dev-001 `
  --location eastus2 `
  --template-file src/bicep/foundation/cell-core/main.bicep `
  --parameters .\my-deployment.parameters.json `
  --deny-settings-mode DenyDelete `
  --action-on-unmanage deleteResources `
  --yes
```

## Preview before updating

Run `what-if` before stack updates, just as you would for normal deployments:

```powershell
az deployment sub what-if `
  --location eastus2 `
  --template-file src/bicep/foundation/cell-core/main.bicep `
  --parameters .\my-deployment.parameters.json
```

Then update the stack by rerunning `az stack sub create` with the same stack name.

## List stack resources

```powershell
az stack sub list `
  --output table

az stack sub show `
  --name forge-cell-dev-001 `
  --query "resources[].{id:id,status:status}" `
  --output table
```

## Delete an ephemeral cell

For short-lived Validation Twins, delete the stack together with everything it manages, including the cell's resource group:

```powershell
az stack sub delete `
  --name forge-cell-dev-001 `
  --action-on-unmanage deleteAll `
  --yes
```

Use `detachResources` only when you intentionally want to stop stack management but keep resources.

## Operational guidance

1. Use one stack per Forge Cell.
2. Use `deleteResources` or `deleteAll` for ephemeral cells.
3. Use stricter deny settings as environments become more production-like.
4. Review `what-if` before every update.
5. Keep stack names aligned with cell IDs and resource group names.

## Related

- [Deployment guide](/azure-resilience-forge/manual/deploy/deployment-guide/)
- [Upgrade](/azure-resilience-forge/manual/deploy/upgrade/)
- [Forge Cell lifecycle](/azure-resilience-forge/architecture/foundation/forge-cell-lifecycle/)
