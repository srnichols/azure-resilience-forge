---
title: Deployment models
description: Choose between standalone on-premises-to-Azure and cloud-to-Azure deployment models.
sidebar:
  order: 3
---

Forge documentation currently describes standalone deployment models that run in an Azure subscription you control. The historical partner-operated model is not part of the public manual.

Choose the model based on where the protected workload runs and how the recovery cell connects to it.

## Model summary

| Model | Source environment | Recovery location | Connectivity | Use when |
| --- | --- | --- | --- | --- |
| On-premises-to-Azure | Datacenter, VMware, Hyper-V, physical servers, or on-premises databases | Azure subscription you control | Site-to-site VPN or ExpressRoute, optionally Azure Arc | Your primary workload is on-premises and recovery lands in Azure. |
| Cloud-to-Azure | Azure or another cloud | Isolated Azure subscription or resource group you control | VNet peering, private connectivity, or outbound TLS depending on source | Your primary workload is already cloud-hosted and you want recovery validation in Azure. |

Both models use the same core principles: Bicep templates, explicit parameters, managed identities, private networking, immutable storage, monitoring, and `what-if` before apply.

## On-premises-to-Azure

Use the on-premises-to-Azure model when production lives in a datacenter or edge environment and Azure hosts the Forge Cell.

Typical characteristics:

- Site-to-site VPN or ExpressRoute connects the cell to the on-premises network.
- Azure Arc may help manage or observe on-premises restore targets.
- The target subscription can use your existing Azure Landing Zone policies and monitoring.
- A Recovery Twin can be persistent, while Validation Twins can be ephemeral for drills.

Prepare these inputs:

| Input | Example |
| --- | --- |
| Target region | `eastus2` |
| On-premises address space | `10.0.0.0/16` |
| Connectivity type | `s2s-vpn` or `expressroute` |
| Existing workspace | Log Analytics or Microsoft Sentinel workspace resource ID |
| Cell size | `standard`, `large`, or `xlarge` |

## Cloud-to-Azure

Use the cloud-to-Azure model when production is already in Azure or another cloud and a Forge Cell in Azure validates recovery.

Typical characteristics:

- Azure-to-Azure scenarios can use VNet peering when address spaces do not overlap.
- Cross-cloud scenarios usually use outbound API or data-plane access instead of inbound network access.
- The cell should remain isolated even when peered to a production network.
- Private endpoints and deny-by-default rules should remain in place.

Prepare these inputs:

| Input | Example |
| --- | --- |
| Target subscription | `00000000-0000-0000-0000-000000000000` |
| Production VNet resource ID | `/subscriptions/.../virtualNetworks/vnet-prod-eastus2` |
| Target resource group | `rg-forge-dev-eastus2` |
| Cell type | `recovery-twin-persistent` or `validation-twin` |
| Monitoring workspace | Customer-owned workspace resource ID |

## Common parameters

| Parameter | Guidance |
| --- | --- |
| `deploymentModel` | Use `standalone` for both public deployment models. |
| `customerId` | Use a placeholder such as `contoso` in examples. |
| `dataResidency` | Set explicitly. Do not rely on defaults. |
| `monthlyBudgetUSD` | Set explicitly before deployment. |
| `storageRedundancy` | Use geo-redundant storage for production-like recovery data. |
| `enableConfidentialCompute` | Enable only when your workload and region support it. |

## Choosing a model

1. If the source workload is on-premises, start with on-premises-to-Azure.
2. If the source workload is in Azure, start with cloud-to-Azure and VNet peering.
3. If the source workload is in another cloud, start with cloud-to-Azure and an outbound-only integration pattern.
4. If you only want to learn Forge, start with a dev Validation Twin in a single Azure resource group.

## Related

- [Prerequisites](/azure-resilience-forge/manual/get-started/prerequisites/)
- [Deployment guide](/azure-resilience-forge/manual/deploy/deployment-guide/)
- [Multi-region architecture](/azure-resilience-forge/architecture/foundation/multi-region/)
