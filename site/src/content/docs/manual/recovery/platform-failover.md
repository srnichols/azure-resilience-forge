---
title: Platform failover
description: Fail over Forge's own control plane and supporting services during a platform or regional outage.
sidebar:
  order: 4
  badge:
    text: In development
    variant: caution
---

:::caution[Public release boundary]
Regional failover templates and scripts are implemented in project source and pending public import. This public preview contains design guidance and a placeholder command, but no runnable or validated production failover pipeline.
:::

Platform failover is the target procedure for Forge recovering itself. It is separate from workload recovery in a Forge Cell. A future operator run applies it when the control plane, portal, platform state store, registry, hub networking, or monitoring plane is degraded.

The project-source platform resilience design is **in development**. Treat this page as a target, operator-run decision guide for non-production testing after public import, not as a live public-preview capability.

## Target protected components

| Component | Target recovery pattern |
| --- | --- |
| Cosmos DB platform state | Continuous backup and multi-region configuration |
| Container registry | Geo-replicated images where configured |
| Key Vault | Soft-delete, purge protection, and platform geo-replication behavior |
| Container Apps control plane | Stateless redeploy or revision rollback |
| Microsoft Sentinel content | Rules, workbooks, and playbooks redeployed from source |
| Hub networking | Secondary hub or redeployment from Bicep |
| Traffic Manager or routing layer | Health-probe based routing to the active endpoint |

## Target split-brain prevention

Only one region should be active for platform writes at a time. The target operator-run design uses:

1. A failover lock stored in platform state.
2. Priority routing rather than weighted routing.
3. Manual approval for production failover.
4. Audit entries for every failover and failback operation.

If the lock can't be acquired, stop. Don't change routing manually unless you are following an emergency break-glass process.

## Target failover decision matrix

![PROJECT SOURCE: regional templates and scripts implemented upstream and pending public import. PUBLIC PREVIEW: design and placeholder only, no runnable production failover. TARGET: operator-controlled component repair or regional failover with split-brain guards.](../../../../assets/diagrams/platform-failover-decision-1.svg)

_Figure: The complete regional path is target and operator-run. Missing any guard stops failover without a routing change; the diagram is not evidence that failover completed in public preview._

| Condition | Target operator action |
| --- | --- |
| Single transient health probe failure | Wait and monitor |
| Control plane revision unhealthy | Roll back or redeploy Container Apps |
| Registry image unavailable | Pull from replica or rebuild in a controlled environment |
| Sentinel artifacts missing | Redeploy rules, workbooks, and playbooks from source |
| Primary hub unreachable | Activate or redeploy the secondary hub |
| Full regional outage confirmed | Execute regional failover with approval |

## Target operator regional failover steps

The full failover flow is a target procedure. The project-source script is pending public import, and no operator can run this complete path from the public preview tree today.

1. Confirm the outage isn't a local auth, quota, or deployment issue.
2. Confirm secondary-region capacity and quota.
3. Acquire the split-brain lock.
4. Verify the secondary hub and control plane resources are healthy.
5. Redirect the routing endpoint so the secondary region is active.
6. Initiate storage failover only where required and approved.
7. Switch monitoring ingestion to the secondary workspace if primary ingestion is unavailable.
8. Verify `/health`, `/graphql`, `/mcp`, and `/ws/events`.
9. Log the reason, operator, regions, status, and duration.

This example is a placeholder for the pending project-source script; it is not runnable from the public preview:

```powershell
pwsh -NoProfile -File .\src\scripts\Invoke-RegionalFailover.ps1 `
  -SubscriptionId "00000000-0000-0000-0000-000000000000" `
  -PrimaryRegion "eastus2" `
  -SecondaryRegion "westus3" `
  -ResourceGroupName "rg-forge-platform-prod-eastus2" `
  -SecondaryResourceGroupName "rg-forge-platform-prod-westus3" `
  -FailoverReason "Regional outage confirmed by Azure Service Health" `
  -OperatorId "operator@contoso.com"
```

## Target operator failback steps

1. Wait until the primary region is stable.
2. Verify state replication and service health.
3. Reconcile data written during failover.
4. Redirect routing back to the primary region.
5. Re-protect any storage accounts that changed redundancy during failover.
6. Switch monitoring ingestion back.
7. Release the split-brain lock.
8. Watch errors for at least 15 minutes.
9. Record actual recovery time and any data loss window.

## Target validation checklist

- [ ] Active endpoint is healthy.
- [ ] Portal loads.
- [ ] GraphQL responds.
- [ ] MCP server connects.
- [ ] WebSocket event stream connects.
- [ ] Platform state reads and writes succeed.
- [ ] Sentinel receives audit events.
- [ ] The failover lock is released after completion.

## Related

- [Operations portal](/azure-resilience-forge/manual/operate/operations-portal/)
- [Monitoring](/azure-resilience-forge/manual/operate/monitoring/)
- [Multi-region architecture](/azure-resilience-forge/architecture/foundation/multi-region/)
- [Control plane architecture](/azure-resilience-forge/architecture/platform/control-plane/)
