---
title: Bicep modules
description: Reference the in-development Forge Bicep module families, purposes, and key parameters.
sidebar:
  order: 3
  badge:
    text: In development
    variant: caution
---

Forge infrastructure is authored in Bicep. The modules are **in development** and should be validated with lint, build, and what-if before any deployment.

:::caution[Public release boundary]
The public repository contains the control-plane Bicep path and `src/bicep/foundation/dev-data-plane/`. The Forge Cell foundation and workflow families below describe project-source modules that are pending public import, so their commands and paths aren't runnable from this release tree.
:::

This page keeps the project-source inventory next to its release boundary. It excludes demo and internal integration folders.

:::note[What has been tested]
In a test subscription, 28 Bicep entry points were checked against Azure Resource Manager with `validate` and `what-if`. Of those, 27 passed both checks. The other, the `workflows/analytics/` template, had a defect that is now fixed. It passes `validate`, but `what-if` can't preview it. Nothing was deployed, and some parameter values were placeholders, so a pass doesn't show that a deployment would succeed.

When the monitoring module creates the workspace, it enables Microsoft Sentinel on it through the Sentinel onboarding-state resource. A real deployment in a test subscription enabled Sentinel on a new workspace this way. An earlier version used the older solution resource, which didn't enable Sentinel. When you bring your own workspace, the module doesn't enable Sentinel, so you enable it yourself.
:::

## Foundation modules

| Module | Purpose | Key parameters |
| --- | --- | --- |
| `foundation/` | Shared Forge Cell infrastructure architecture and module composition | Varies by child module |
| `foundation/cell-core/` | Core networking, identity, monitoring, storage, compute, and governance | `cellSize`, TTL, VM profile, storage redundancy, networking settings |
| `foundation/chaos/` | Optional Azure Chaos Studio VM-shutdown resilience injection | `location`, `cellId`, `targetVmIds`, `faultDurationMinutes`, `abruptShutdown`, `tags` |
| `foundation/confidential-ledger/` | An Azure Confidential Ledger of type Public for the evidence chain, which writes one entry to it for each drill. The module deploys the ledger, access through Microsoft Entra ID for an operator identity and an optional read-only auditor, and diagnostic settings when you give it a workspace. It writes nothing to the ledger. In project source. Built and tested offline; not yet validated live. | `location`, `cellId`, `operatorPrincipalId`, `tenantId`, `auditorPrincipalId`, `logAnalyticsWorkspaceId`, `tags` |
| `foundation/evidence/` | Log Analytics data export of the Forge result table to a separate storage account with a time-based retention policy, for evidence bundles. The policy is created unlocked and Forge never locks it. In project source. Linted, built and tested offline; not deployed and not yet validated live. | `workspaceResourceId`, `retentionDays`, `allowedIpRanges`, `privateEndpointSubnetId`, `tables`, `tags` |
| `foundation/confidential-vm/` | Confidential VM deployment and attestation | Confidential compute toggle, VM size, attestation settings |
| `foundation/arc-recovery/` | Azure Arc hybrid recovery integration | Scaffolding; parameters are evolving |
| `foundation/landing-zone/` | Subscription baseline, policy assignments, management groups, Defender, and budgets | `deploymentModel`, region controls, policy controls |
| `foundation/openai/` | Azure OpenAI, Azure AI Search, and optional AI Foundry support for recovered data scenarios | `location`, `cellId`, model settings, search SKU, replicas, partitions, `enabled`, subnet, tags, workspace |
| `foundation/purview/` | Microsoft Purview classification support for backup data | `location`, `cellId`, `scanScope`, `classifierTypes`, `peSubnetId`, `tags` |

## Workflow modules

| Module | Purpose | Key parameters |
| --- | --- | --- |
| `workflows/` | Workflow-level composition of foundation modules | Varies by workflow |
| `workflows/recovery-twin/` | Persistent or ephemeral isolated recovery environments | `location`, `cellSize`, `recoveryMode`, `enableConfidentialCompute`, `enableArc`, `dataResidency`, TTL, budget |
| `workflows/validation-twin/` | Ephemeral scheduled validation drills and evidence generation | `location`, `dataResidency`, `monthlyBudgetUSD`, `customerId`, `environment`, `adminSshPublicKey`, `cellSize`, TTL, schedule, tags |
| `workflows/forensic/` | Ephemeral, read-only, zero-egress investigation environment | Forensic config, evidence config, foundation settings |
| `workflows/analytics/` | Ephemeral analytics environment for recovered or protected data analysis | Analytics settings, cell-core, OpenAI, Purview |

## Deployment guidance

1. Select the workflow module that matches the scenario.
2. Review required parameters and tags.
3. Keep names parameterized. Don't hardcode subscription, tenant, or real customer identifiers.
4. Use managed identity for Azure service access.
5. Mark secret parameters as secure and store secret values in Azure Key Vault.
6. Run Bicep lint and build.
7. Run Azure deployment what-if before create or update.
8. Record outputs that are used by monitoring, cleanup, or validation.

Example validation commands:

```powershell
az bicep lint --file .\src\bicep\foundation\cell-core\main.bicep
az bicep build --file .\src\bicep\foundation\cell-core\main.bicep
```

## Module selection

| Need | Start with |
| --- | --- |
| Shared infrastructure | `foundation/cell-core/` |
| Scheduled validation drill | `workflows/validation-twin/` |
| Clean-room recovery environment | `workflows/recovery-twin/` |
| Isolated forensic investigation | `workflows/forensic/` |
| Data analysis environment | `workflows/analytics/` |
| Tamper-evident evidence | `foundation/confidential-ledger/` |
| Evidence export and retention | `foundation/evidence/` |
| Classification scan | `foundation/purview/` |

## Related

- [Manifest schema](/azure-resilience-forge/manual/reference/manifest-schema/)
- [Deployment guide](/azure-resilience-forge/manual/deploy/deployment-guide/)
- [Deployment stacks](/azure-resilience-forge/manual/deploy/deployment-stacks/)
- [Stamps foundation](/azure-resilience-forge/architecture/foundation/stamps-foundation/)
