---
title: Prerequisites
description: Prepare Azure permissions, tools, and local environment before trying Forge deployment previews.
sidebar:
  order: 2
---

Before you use a Forge Cell from project source, prepare the Azure permissions, tools, and local environment. The full Forge Cell Bicep and drill pipeline are pending public import. The cell deployment path is not runnable from this public preview release tree. Start any target deployment work in a non-production subscription.

:::caution[Preflight boundary]
A complete preflight gives you permission to build and inspect a Forge Cell after the source templates are imported. It doesn't validate a restore, a drill, or a recovery result, and it doesn't make absent files runnable in this public release tree.
:::

![PROJECT SOURCE: six Forge Cell modules implemented upstream and pending public import. PUBLIC PREVIEW: portal simulation only. TARGET: four twin jobs, complete live validation, and automatic cleanup.](../../../../assets/diagrams/cell-and-twins-1.svg)

_Figure: These prerequisites support the source deployment path after public import. In that source path, Validation Twin stages 2 to 5 are mock and cleanup is operator-run._

## Azure access

Use a subscription dedicated to experimentation or recovery validation. Avoid running preview commands in a shared production subscription.

| Requirement | Why it is needed |
| --- | --- |
| Owner, or Contributor plus User Access Administrator | Forge templates create managed identities and role assignments. |
| Ability to create Microsoft Entra app registrations | CI/CD with workload identity federation needs app registrations and federated credentials. |
| Permission to create resource groups, VNets, storage, Key Vault, monitoring, and compute | A Forge Cell includes all of these resource types. |
| Quota for D-series virtual machines in the target region | Standard cells deploy multiple VM instances. |
| Permission to register resource providers | First deployments may need provider registration for compute, network, storage, Key Vault, monitoring, and Microsoft Sentinel resources. |

Use placeholders when documenting or testing commands:

| Placeholder | Example value |
| --- | --- |
| Subscription ID | `00000000-0000-0000-0000-000000000000` |
| Customer or workload name | `contoso` |
| Resource group | `rg-forge-dev-eastus2` |
| Location | `eastus2` |

## Tools

Install these tools locally or use a development container that includes them:

| Tool | Notes |
| --- | --- |
| Azure CLI | Required for `az login`, Bicep deployments, `what-if`, and Azure queries. |
| Bicep CLI | Install through Azure CLI with `az bicep install` when needed. |
| Azure Developer CLI (`azd`) | Used by quickstart and CI/CD-oriented workflows. |
| PowerShell 7 | Required for Forge scripts and validation helpers. |
| .NET 10 SDK | Required for the in-development control plane. |
| Node.js LTS | Required for the documentation site and related web tooling. |
| Git | Required to clone the repository and version manifests. |

The repository's development container currently includes Azure CLI with Bicep, PowerShell, Node.js, GitHub CLI, Azure Developer CLI, and .NET.

## Azure preparation checklist

1. Sign in and select the target subscription:

   ```powershell
   az login
   az account set --subscription 00000000-0000-0000-0000-000000000000
   ```

2. Confirm the current account:

   ```powershell
   az account show --output table
   ```

3. Check VM quota in the region you plan to use:

   ```powershell
   az vm list-usage --location eastus2 --output table
   ```

4. Create a resource group for experiments:

   ```powershell
   az group create `
     --name rg-forge-dev-eastus2 `
     --location eastus2 `
     --tags Environment=dev Workload=forge ManagedBy=Bicep
   ```

## What to prepare before deployment

- A naming convention for the customer or workload, such as `contoso`.
- A monthly budget for the cell. Forge design expects budget values to be explicit.
- A target region and, if needed, a paired region in the same geography.
- A Log Analytics or Microsoft Sentinel workspace plan for telemetry.
- A decision on the deployment model: on-premises-to-Azure or cloud-to-Azure standalone.

## Related

- [Quickstart](/azure-resilience-forge/manual/get-started/quickstart/)
- [Deployment models](/azure-resilience-forge/manual/get-started/deployment-models/)
- [Deployment guide](/azure-resilience-forge/manual/deploy/deployment-guide/)
