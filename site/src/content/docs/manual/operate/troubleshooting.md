---
title: Troubleshooting
description: Diagnose common Forge deployment and operations failures in preview environments.
sidebar:
  order: 5
  badge:
    text: In development
    variant: caution
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

Use this page when a Forge deployment, validation drill, or monitoring setup fails. Start with evidence, then narrow the failing layer: subscription quota, network, private DNS, monitoring, identity, security plan, budget, or plug-in sandbox.

Use placeholders in commands until you substitute values from your environment.

## Quick diagnosis

1. Confirm your Azure CLI context.

   ```powershell
   az account show --query "{name:name, id:id}" --output table
   ```

2. Check failed deployments in the resource group.

   ```powershell
   az deployment group list `
     --resource-group rg-forge-dev-eastus2 `
     --query "[?properties.provisioningState=='Failed'].{Name:name, Error:properties.error.message}" `
     --output table
   ```

3. List resources that aren't fully provisioned.

   ```powershell
   az resource list `
     --resource-group rg-forge-dev-eastus2 `
     --query "[?provisioningState!='Succeeded'].{Name:name, Type:type, State:provisioningState}" `
     --output table
   ```

4. Check the Azure Activity Log for recent failures.

   ```powershell
   az monitor activity-log list `
     --resource-group rg-forge-dev-eastus2 `
     --status Failed `
     --max-events 20 `
     --output table
   ```

![Troubleshooting decision tree that starts with CLI context, deployment failures, resource state, and Activity Log, then routes to deployment, connectivity, monitoring, or service-specific checks](../../../../assets/diagrams/troubleshooting-decision-tree.svg)

_Figure: Capture evidence first, then narrow the failing layer before changing configuration._

## Common failures

| Symptom | Likely cause | First action |
| --- | --- | --- |
| `QuotaExceeded` during deployment | Regional vCPU quota is too low | Check `az vm list-usage` and request quota increase |
| Private endpoint resolves to public IP | Private DNS zone missing or not linked | Verify `privatelink.*` zones and VNet links |
| Microsoft Sentinel tables are empty | DCR, identity, or endpoint issue | Verify custom tables, DCR associations, RBAC, and ingestion DNS |
| **DR Reports** says **Not configured** | The non-demo control plane has no recorded-results workspace | Review the deployment parameter. This state is distinct from a failed read; see [Recorded drill results](/azure-resilience-forge/manual/operate/recorded-drill-results/). |
| The `scan-results` health entry is **Degraded** | The workspace read is unavailable with a fixed reason such as `access-denied` or `timeout` | Check the exact table-scoped role, workspace ID, table readiness, and the reason shown by `/health`; do not add a broad Reader role |
| The Azure Monitor Logs Ingestion API returns HTTP 204, but the row never appears | The request body was a single JSON object. In testing, the API accepted one with 204, and the row never showed up in queries | Send a JSON array, even for one row |
| Rows you just sent don't appear in a query or a rule | Ingestion delay. In one test, the first rows sent to a new workspace took about 5 to 7 minutes to become queryable, so a rule or a query that runs sooner may not see them | Wait and query again. See [Investigate monitoring ingestion](#investigate-monitoring-ingestion) for how long to wait before you treat ingestion as failed |
| Importing an analytics rule fails with a 400 error, although the rule file looks valid | The rule breaks a limit that Sentinel enforces at import | Read the error message, which names the limit. Limits seen in testing: at most 3 placeholders in an alert description; each technique's tactic listed in the rule; a severity of Informational, Low, Medium, or High; a query period of at most 14 days; and a query frequency of at least 1 hour when the period is 2 days or more |
| Creating a watchlist from a header row alone fails | Sentinel refuses CSV content that has no data rows | Include at least one data row, such as a placeholder row, and create the watchlist again |
| A playbook template passes validation or `what-if`, but the deployment fails | Azure Logic Apps check a workflow definition only when they create the workflow | Read the details of the failed deployment operation, fix the workflow definition it points to, and deploy again |
| Azure Bastion can't connect | Bastion subnet or NSG problem | Confirm `AzureBastionSubnet` exists and is `/26` or larger |
| Key Vault access denied | Managed identity lacks RBAC | Assign Key Vault Secrets User or required crypto role |
| A managed identity gets a 403 right after you assign it a role | A new role assignment can take several minutes to reach a managed identity | Wait several minutes and try again; if it still fails, check the role and its scope |
| Defender for Cloud stays on Free tier | Resource provider or plan not enabled | Register `Microsoft.Security` and enable relevant plans |
| Budget alerts don't fire | Wrong scope or missing contacts | Review budget scope, thresholds, action groups, and start date |
| Plug-in health endpoint returns 503 | Dependency or egress issue | Check Container Apps logs and egress allow-list |

## Investigate quota

```powershell
az vm list-usage --location eastus2 --output table
```

If the requested SKU family doesn't have enough available cores, request quota before retrying the deployment. Avoid switching regions without checking data residency, paired-region, and capacity assumptions.

## Investigate private DNS

Private endpoints require matching private DNS zones linked to the cell virtual network.

```powershell
az network private-dns zone list `
  --resource-group rg-forge-dev-eastus2 `
  --output table
```

From a VM inside the cell network, verify that Key Vault and storage names resolve to private addresses.

## Investigate monitoring ingestion

1. Confirm the custom table exists.
2. Confirm the DCR points to the correct workspace.
3. Confirm the emitting identity has Monitoring Metrics Publisher where required.
4. Confirm Azure Monitor private DNS and egress are reachable.
5. Wait 15 to 30 minutes before treating first ingestion as failed.

## Escalate with useful evidence

When you ask for help, include:

- Subscription ID placeholder or redacted value.
- Resource group name.
- Deployment name and error JSON.
- The exact command run.
- The failing resource type.
- Relevant Activity Log entries.
- Whether the issue affects deployment, monitoring, validation, or recovery.

Never include secrets, tokens, private keys, real customer identifiers, or raw backup data in an issue or support package.

## Related

- [Monitoring](/azure-resilience-forge/manual/operate/monitoring/)
- [Operations portal](/azure-resilience-forge/manual/operate/operations-portal/)
- [Cost management](/azure-resilience-forge/manual/operate/cost-management/)
- [Network isolation](/azure-resilience-forge/architecture/patterns/network-isolation/)
