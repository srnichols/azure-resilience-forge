---
title: Forge Cell lifecycle
description: How Forge Cells are requested, provisioned, used, and torn down.
sidebar:
  order: 2
  badge:
    text: In development
    variant: caution
---

A Forge Cell is temporary by default. Forge creates it for a validation drill or recovery workflow, restores data into it, validates the workload, records evidence, and removes the infrastructure when the work is done.

:::caution[Preview]
The validation drill pipeline is in development. The six-stage flow exists, and a separate cleanup script removes the cell when you run it. The flow has been exercised with a mock backup plug-in rather than real backup platforms.
:::

![TARGET ARCHITECTURE / NOT LIVE PROOF: planned Forge Cell stages from scheduled request through restore, validation, evidence, and verified cleanup](../../../../assets/diagrams/cell-lifecycle-1.svg)

_Figure: Target Forge Cell lifecycle. Scheduled triggers, live restore, measured results, Sentinel publication, and automatic cleanup aren't validated; cleanup is operator-run today._

## Components

| Component | Role in the lifecycle |
| --- | --- |
| Request source | The operations portal, MCP tool, GraphQL API, or scheduled automation starts the workflow. |
| Bicep modules | Deploy the cell network, identity, storage, monitoring, and compute resources. |
| Backup source or plug-in | Provides the recovery point and restores or mounts data into the cell. |
| Validation runner | Runs smoke tests, integrity checks, recovery time objective (RTO) measurements, and recovery point objective (RPO) checks. |
| Evidence store | Keeps signed reports and telemetry outside the cell so cleanup doesn't delete proof. |
| Cleanup automation | Deletes ephemeral resources and leaves only retained evidence. |

## How it works

1. **Schedule.** A user or automation request starts a validation drill or recovery workflow. The request includes target workloads, recovery points, location, cell size, retention settings, and expiry.
2. **Provision.** Forge deploys a cell from Bicep. The cell gets its own virtual network, deny-by-default security rules, private endpoints, managed identities, monitoring, and tags for cost and cleanup.
3. **Rehydrate.** The pipeline restores data into the cell or prepares replicated resources for testing. Integrity checks run before the workload is trusted.
4. **Validate.** Forge runs workload health checks and records measured RTO and RPO. Microsoft Defender for Cloud scanning and optional Azure Chaos Studio checks can be part of the validation flow.
5. **Report.** The workflow stores drill telemetry and evidence in Log Analytics or Microsoft Sentinel. The report can be signed with Azure Key Vault and recorded with Azure Confidential Ledger.
6. **Destroy.** Ephemeral cell resources are removed. Persistent Recovery Twin patterns can keep selected resources deallocated, but the default validation drill cleans up compute, temporary identities, and temporary storage.

## Design decisions

| Decision | Why |
| --- | --- |
| Treat cells as disposable | Cleanup controls cost and reduces the chance that stale recovery resources become a security risk. |
| Keep evidence outside the cell | Reports must survive teardown and remain available for audit, operations review, and trend analysis. |
| Use explicit expiry tags | Time-to-live policies give automation a second way to remove orphaned drill resources. |
| Validate before trust | Restored data isn't trusted until integrity checks and malware scans finish. |
| Preserve idempotency | Provisioning and cleanup can be retried safely after partial failures. |

## Current implementation status

| Stage | Status | Notes |
| --- | --- | --- |
| Provision | In development | Bicep modules for the core cell infrastructure exist and are redeployed in a test subscription. |
| Restore and verify | In development | The pipeline has mock plug-in coverage, not real backup platform validation. |
| Scan | In development | Clean-restore checks are part of the design and implementation work. |
| Validate and score | In development | Recovery confidence scoring is implemented as pipeline logic, with some inputs still simulated. |
| Report | In development | Sentinel content and evidence modules exist. |
| Cleanup | In development | A separate cleanup script removes a cell when you run it. The drill driver doesn't run it for you. |

For the drill pattern built on this lifecycle, see [Validation drill](/azure-resilience-forge/architecture/patterns/validation-drill/). For the operations view, see [Operations portal](/azure-resilience-forge/manual/operate/operations-portal/).
