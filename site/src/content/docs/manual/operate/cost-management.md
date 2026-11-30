---
title: Cost management
description: Plan Forge Cell capacity, quotas, budgets, tags, and TTL cleanup without relying on business-case claims.
sidebar:
  order: 4
  badge:
    text: In development
    variant: caution
---

Forge cost management starts before deployment. A Forge Cell can create virtual machines, managed disks, public IP addresses, virtual networks, network security groups, Key Vault, storage, Log Analytics, Microsoft Sentinel content, and optional services such as Azure Bastion, Azure Firewall, Azure Chaos Studio, and Azure Confidential Ledger.

Because the project is in preview, use cost controls as guardrails, not as a promise about final operating cost.

:::note[Release boundary]
The public release can deploy the control plane and show its preview defaults. The complete Forge Cell budget, TTL, and cleanup modules are project source pending public import, so their commands and settings should not be treated as a runnable cell deployment here.
:::

## Cost drivers

| Driver | Why it matters |
| --- | --- |
| Cell size | Larger cells use more compute, disk, and monitoring capacity |
| Persistent versus ephemeral | Persistent Recovery Twins keep resources running longer; validation cells should expire |
| Confidential compute | Confidential VM SKUs may have different quota and pricing |
| Storage retention | Immutable backups and evidence retention can dominate long-term cost |
| Log ingestion | Microsoft Sentinel and Log Analytics costs depend on daily GB ingested |
| Networking | Azure Firewall, Azure Bastion, NAT, and public IP resources add fixed costs |
| Drill frequency | More validation drills create more ephemeral resources and telemetry |

## Run quota checks before deployment

Quota failures during a recovery drill are operationally expensive. Check capacity before you deploy cells or schedule concurrent drills.

1. Choose the target region, such as `eastus2`.
2. Estimate the number of persistent and ephemeral cells that may run concurrently.
3. Check vCPU quotas for the VM families you plan to use.
4. Check regional public IP, virtual network, and network security group limits.
5. Request quota increases before the deployment window.

Example Azure CLI check:

```powershell
az vm list-usage --location eastus2 --output table
```

:::tip
Use conservative concurrency assumptions. A validation drill can fail before it proves anything if the subscription can't allocate the recovery environment.
:::

## Apply budgets

Forge infrastructure modules include budget patterns for cell-scoped cost tracking. Use budgets at the resource group or subscription scope, filtered by tags where possible.

Recommended thresholds:

| Threshold | Use |
| --- | --- |
| 50% actual | Early warning |
| 80% actual | Operator review |
| 95% actual | Remediation or schedule review |
| 100% forecast | Prevent month-end surprises |

Use action groups so budget alerts reach a monitored channel.

## Tag resources for attribution

Apply tags consistently. At minimum, use tags that identify environment, workload, cell ID, cell type, cost center, and expiry.

| Tag | Example |
| --- | --- |
| `forge-cell-id` | `cell-contoso-dev-001` |
| `forge-cell-type` | `validation-twin` |
| `environment` | `dev` |
| `workload` | `forge` |
| `cost-center` | `contoso-recovery` |
| `expires-at` | `2026-10-01T20:00:00Z` |

Tagging supports Azure Cost Management grouping, budget filters, and Resource Graph cleanup queries.

## Use TTL for ephemeral cells

Ephemeral validation and recovery environments should have an expiry. The Bicep modules expose a time-to-live concept for ephemeral cells, but expiry alone does not remove resources. Assign an operator to run cleanup when the TTL is due and verify that deletion completed.

Use TTL values that are long enough for the validation window but short enough to stop abandoned resources. For example, use 480 minutes for an eight-hour validation window during preview.

:::caution
Don't deploy an ephemeral cell without a cleanup plan. Assign an owner and a manual teardown time before you start the drill; do not rely on the TTL to trigger deletion.
:::

![Qualitative timeline from cost planning and cell creation through validation, operator-run cleanup at TTL expiry, teardown, and post-cleanup verification](../../../../assets/diagrams/ttl-cost-timeline.svg)

_Figure: TTL is an operator-run cleanup boundary; expiry is not automatic teardown, a recovery objective, or a cost guarantee._

## Set platform defaults

The portal's **Platform Config** page holds the defaults the control plane applies when it creates cells and raises budget alerts.

![The Platform Configuration page with Forge Cell time-to-live defaults, budget alert thresholds, and alert settings](../../../../assets/screenshots/portal-config.png)

_Figure: Platform defaults._

| Setting | Preview default |
| --- | --- |
| Ephemeral Forge Cell TTL | 480 minutes |
| Validation Twin TTL | 480 minutes |
| Forensic Forge Cell TTL | 1,440 minutes |
| Budget warning threshold | 80% |
| Budget critical threshold | 95% |
| Default monthly budget | $10,000 |

These portal defaults are separate from the values in Bicep parameter files. For example, the development parameter file for a Validation Twin sets `ttlMinutes` to 90. Set both deliberately, and keep the default monthly budget well above what a single drill costs so alerts stay meaningful.

## Reduce avoidable spend

1. Prefer ephemeral Validation Twins for recurring proof drills.
2. Turn on persistent resources only when a workload truly needs warm standby.
3. Keep diagnostic categories focused on operational and security evidence.
4. Use archive tiers for long-retention evidence where supported.
5. Review Sentinel rule frequency and query scope before enabling every rule.
6. Deallocate or delete test environments after each validation run.

## Related

- [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/)
- [Deployment stacks](/azure-resilience-forge/manual/deploy/deployment-stacks/)
- [Forge Cell lifecycle](/azure-resilience-forge/architecture/foundation/forge-cell-lifecycle/)
- [Bicep modules](/azure-resilience-forge/manual/reference/bicep-modules/)
