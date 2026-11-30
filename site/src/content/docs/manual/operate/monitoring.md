---
title: Monitoring
description: Configure Log Analytics, Microsoft Sentinel, diagnostic settings, DCRs, alerts, and workbooks for Forge monitoring.
sidebar:
  order: 2
  badge:
    text: In development
    variant: caution
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

Forge monitoring combines Azure Monitor, Log Analytics, Microsoft Sentinel, diagnostic settings, Data Collection Rules (DCRs), custom tables, analytics rules, workbooks, and playbooks. The full content is **in development** and should be tested in a non-production subscription before use.

:::note[What is in the public preview]
The public control plane can read and health-check an existing `BCDRValidationResult_CL` table. The larger DCR, custom-table, Microsoft Sentinel, workbook, playbook, and drill-publication source tree is pending public import, so the deployment steps below need that import before they are runnable end to end.
:::

Forge complements Microsoft Sentinel and Azure Monitor. It doesn't replace your existing monitoring strategy.

## Monitoring architecture

| Layer | Purpose |
| --- | --- |
| Diagnostic settings | Forward Key Vault, storage, virtual machine, network, and platform logs |
| Data Collection Rules | Route custom telemetry into Forge custom tables |
| Custom tables | Store drill results, plug-in health, lifecycle events, forensic audit, and agent audit data |
| Analytics rules | Detect degraded recovery posture, suspicious access, plug-in failures, and evidence tampering |
| Workbooks | Show recovery confidence, backup health, security posture, clean-room operations, forensic hunting, and agent activity |
| Playbooks | Run response workflows such as isolation, validation, restore-point selection, and attestation |

![Monitoring data flow separating the current read-only reader, an external evidence publisher, lab-imported rows, and the planned target Forge publisher](../../../../assets/diagrams/monitoring-data-flow.svg)

_Figure: The current reader only displays existing rows. External publication and lab import are separate row sources; direct Forge publication remains a target capability._

## Set up a workspace

1. Choose a dedicated Log Analytics workspace for Forge telemetry.
2. Use a placeholder resource group during preview, such as `rg-forge-dev-eastus2`.
3. Enable Microsoft Sentinel on the workspace if you want analytics rules, playbooks, incidents, and workbooks.
4. Set retention based on your evidence and cost requirements.
5. Record the workspace resource ID and workspace ID. You need both for DCR deployment and role assignments.

:::tip
Keep the workspace in the same region as the cell where possible. If your monitoring workspace is in another subscription, verify cross-subscription role assignments and private DNS links.
:::

## Configure collection

1. Deploy or verify the Forge monitoring module.
2. Create custom tables before you attach DCR streams.
3. Create DCRs for platform, validation, plug-in, clean-room, forensic, and agent audit data.
4. Grant the cell managed identity the minimum roles needed to publish telemetry:
   - Monitoring Metrics Publisher for DCR ingestion.
   - Log Analytics Contributor only where table management is required.
5. Add diagnostic settings for Key Vault, storage, virtual machines, network security groups, and Container Apps.
6. Wait 15 to 30 minutes for initial ingestion before troubleshooting missing data.

## Verify ingestion

Use Kusto Query Language (KQL) in Logs or Microsoft Sentinel.

```kusto
AcfrCellLifecycle_CL
| sort by TimeGenerated desc
| take 10
```

```kusto
BCDRValidationResult_CL
| summarize Runs=count() by bin(TimeGenerated, 1d)
```

```kusto
AcfrPluginHealth_CL
| where HealthStatus != "healthy"
| sort by TimeGenerated desc
```

The public recovery pipeline doesn't send results to `BCDRValidationResult_CL` yet. Existing rows must come from an external evidence publisher or an explicitly lab-imported dataset; the current control-plane reader is read-only and doesn't publish or trigger either source. Lab-imported rows validate the read path only, not live recoverability. Direct Forge publication remains the target state. Until rows exist, read a local drill's result in its console output and stage 6 result file.

If a table is empty, verify the table exists, the DCR is associated with the emitting identity or resource, and private endpoint DNS resolves to Azure Monitor ingestion endpoints. To connect a non-demo portal to existing rows, follow [Recorded drill results](/azure-resilience-forge/manual/operate/recorded-drill-results/).

## Deploy content

Forge doesn't include a script that deploys this content to a workspace yet, so you import it yourself.

| Content type | Examples | Purpose |
| --- | --- | --- |
| Analytics rules | Ransomware findings, policy violations, plug-in health, forensic tampering, agent rollback | Turn telemetry into alerts |
| Workbooks | DR confidence, backup health, clean-room operations, forensic threat hunting, agent activity | Operational dashboards |
| Playbooks | Auto-isolate cell, trigger validation, select restore point, post-recovery attestation | Response orchestration |

All playbooks should use managed identity. Don't store API keys, client secrets, or connection strings in templates.

## Review drill results in the portal

The portal's **DR Reports** page charts the recovery confidence score over time and lists each drill's result: confidence, recovery time achieved, applications that passed testing, and status. Select a row for details. Select **Export CSV** to keep a copy of the results with your audit records.

![The DR Reports page with a recovery confidence trend chart and a history table of drills with confidence, RTO achieved, applications passed, and status](../../../../assets/screenshots/portal-dr-reports.png)

_Figure: Drill results in demo mode, with sample data._

The page also lists attestation records for clean-room recoveries. Demo confidence values come from the control-plane drill workflow and are simulated. In a private deployment, the page can instead show recorded operations from an external Log Analytics workspace while its source badge says **Workspace results**. The reader does not make those rows evidence unless the upstream drill and ingestion path measured them. See [Recorded drill results](/azure-resilience-forge/manual/operate/recorded-drill-results/) and [The drill pipeline](/azure-resilience-forge/manual/foundations/drill-pipeline/#recovery-confidence-score).

## Operational checks

Run these checks after deploying monitoring:

1. The workspace exists and retention matches your policy.
2. Microsoft Sentinel is enabled if you use Sentinel artifacts.
3. Custom tables exist.
4. DCRs exist and point to the right workspace.
5. Managed identities have the expected roles.
6. Diagnostic settings exist on core resources.
7. At least one lifecycle or health event has arrived.
8. Workbooks render without query errors.

## Related

- [Sentinel content](/azure-resilience-forge/manual/reference/sentinel-content/)
- [Troubleshooting](/azure-resilience-forge/manual/operate/troubleshooting/)
- [Operations portal](/azure-resilience-forge/manual/operate/operations-portal/)
- [Microsoft services architecture](/azure-resilience-forge/architecture/platform/microsoft-services/)
