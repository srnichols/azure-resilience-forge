---
title: Prerequisites
description: Prepare Azure permissions, tools, and local environment before trying Forge deployment previews.
sidebar:
  order: 2
---

Before you run a Forge deployment preview, prepare the Azure permissions, tools, and local environment. The current deployment procedures are preview guidance and have not been validated end to end, so start in a non-production subscription.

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
