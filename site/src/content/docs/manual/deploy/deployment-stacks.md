---
title: Deployment Stacks
description: Target pattern for managing Forge Cell lifecycle, deny settings, and operator cleanup after public import.
sidebar:
  order: 2
---

:::caution[Public release boundary]
The Forge Cell templates referenced here are implemented in project source and pending public import. This public preview release tree does not contain those templates, so this target procedure is not runnable here.
:::

Azure Deployment Stacks manage a group of Azure resources as a unit. They are useful for the target Forge design because a cell contains many related resources and ephemeral cells must be cleaned up reliably.

Learn more in the Azure documentation for [Deployment Stacks](https://learn.microsoft.com/azure/azure-resource-manager/bicep/deployment-stacks).

:::note[Lifecycle boundary]
A Deployment Stack is an infrastructure ownership boundary. After the templates are imported, it can create, update, list, deny, or delete managed resources, but it doesn't prove that a restore or drill succeeded.
:::

![PROJECT SOURCE: six Forge Cell modules implemented upstream and pending public import. PUBLIC PREVIEW: no runnable cell stack. TARGET: four twin workflows with live validation proof and automatic cleanup.](../../../../assets/diagrams/cell-and-twins-1.svg)

_Figure: Stack management is a target after public import. The source Validation Twin uses mock stages 2 to 5 and operator-run cleanup; the complete live flow is not available in this public preview._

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

## Target: create a subscription stack

In project source, Forge Cell templates are subscription-scoped and create their own resource group. After public import, use one subscription-scope stack per Forge Cell. The template path below is absent from this public preview and the command is not runnable from this release tree:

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

## Target: delete an ephemeral cell

After public import, an operator can delete the stack together with everything it manages, including the cell's resource group. This is not automatic cleanup and is not a live public-preview procedure:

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
