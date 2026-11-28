---
title: Plug-in pipeline
description: How sandboxed plug-ins move recovery data through ingest, scan, forensics, validation, and recovery stations.
sidebar:
  order: 4
  badge:
    text: In development
    variant: caution
---

The Azure Resilience Forge plug-in pipeline gives third-party backup and security tools a controlled way to participate in a validation drill or recovery workflow. Plug-ins run in an Azure Container Apps sandbox, use scoped managed identity, and report actions to Microsoft Sentinel.

:::caution[Preview]
The plug-in contract and sandbox are in development. The five-station contract and Azure Container Apps sandbox exist, but vendor adapters are prototypes or stubs and formal plug-in certification is Planned.
:::

![TARGET ARCHITECTURE / NOT LIVE PROOF: planned sandbox, five stations, Forge Cell boundary, certification, Sentinel telemetry, and recovery step](../../../../assets/diagrams/partner-plugin-pipeline-1.svg)

_Figure: Target plug-in pipeline. Formal certification, Sentinel publication, and production recovery remain planned or unvalidated._

## Contract model

The pipeline is vendor-neutral. Forge defines the station contract, security boundary, event schema, and evidence outputs. A plug-in adapter maps a backup or security platform into that contract without changing Forge Cell infrastructure.

| Layer | Responsibility |
| --- | --- |
| Control plane adapter | Handles lightweight orchestration such as health checks, operation initiation, and status polling. |
| Container Apps sandbox | Handles isolated data-plane work such as mounting backup data, scanning content, and running vendor-specific tools. |
| Forge Cell | Provides the isolated recovery environment where data is restored, validated, and retained or removed by policy. |
| Microsoft Sentinel | Receives plug-in health, audit, and station events for monitoring and investigation. |

## The five stations

| Station | Purpose | Typical output |
| --- | --- | --- |
| Ingest | Mount or restore backup data into the assigned Forge Cell context. | Recovery point metadata, mounted paths, content inventory. |
| Scan | Inspect restored or mounted data before it is trusted. | Malware scan results, suspicious file findings, data integrity signals. |
| Forensics | Correlate scan results with incident context and threat intelligence. | Timeline notes, indicators of compromise, clean restore point guidance. |
| Validate | Start the workload and measure whether recovery objectives are met. | Health check results, recovery time objective (RTO), recovery point objective (RPO), validation evidence. |
| Recover | Make validated workload resources available for the selected recovery path or produce an attestation report. | Recovery outcome, signed evidence, cleanup or retention decision. |

Stations are composable. A validation drill might stop after Validate and teardown. A Recovery Twin workflow can continue into Recover after the scan and validation evidence is acceptable.

Scan modules aren't plug-ins. They're Forge's own checks, such as the Microsoft Defender scans, and they run in the drill runner's process under its identity, outside the sandbox. A plug-in's scan result can join stage 4 as one more input. See [scan modules](/azure-resilience-forge/manual/foundations/drill-pipeline/#scan-modules).

## Sandbox controls

Plug-ins don't get broad access to the subscription. Each plug-in instance runs with a user-assigned managed identity scoped to the cell resources it needs.

| Control | Enforcement |
| --- | --- |
| Network isolation | The sandbox subnet denies broad egress. Azure Firewall allows only approved destinations such as vendor APIs, Azure Key Vault, Azure Container Registry, and Microsoft Sentinel ingestion. |
| Identity scoping | Managed identity permissions are limited to the assigned Forge Cell, storage account, Key Vault entries, and telemetry streams. |
| Resource limits | Azure Container Apps enforces CPU, memory, timeout, and scale boundaries. |
| Code source | Images are expected to come from an approved registry and pass the project review gates before use. |
| Audit trail | Plug-in actions, denied egress, health checks, and station results are written to Microsoft Sentinel tables. |

These controls are designed so a plug-in can help with a recovery workflow without directly owning the Forge Cell lifecycle.

## Audit and events

The control plane records plug-in activity as workflow events. A mutation that starts, retries, cancels, or completes a station emits a task event to the WebSocket event hub. The sandbox also writes operational telemetry to Sentinel so operators can inspect:

- station duration and result,
- plug-in health,
- denied network egress,
- failed identity or storage access,
- scan and validation summaries.

Evidence that must survive cell teardown is stored outside the ephemeral Forge Cell. Manifests can be signed with Azure Key Vault and sealed in Azure Blob Storage.

## Current status

| Capability | Status | Notes |
| --- | --- | --- |
| Five-station contract | In development | Ingest, Scan, Forensics, Validate, and Recover are the canonical stations. |
| Container Apps sandbox | In development | Sandbox infrastructure exists with scoped identity, resource limits, and controlled egress. |
| Sentinel audit trail | In development | Custom tables and analytics content exist for plug-in telemetry. |
| Vendor adapters | In development | Adapters are prototypes or stubs; they are not validated end to end with real backup platforms. |
| Plug-in certification | Planned | A formal review and certification process is designed but not complete. |

## Related

- [Control plane](/azure-resilience-forge/architecture/platform/control-plane/)
- [Network isolation](/azure-resilience-forge/architecture/patterns/network-isolation/)
- [Validation drill](/azure-resilience-forge/architecture/patterns/validation-drill/)
- [Recovery Twin ephemeral](/azure-resilience-forge/architecture/patterns/recovery-twin-ephemeral/)
- [Recovery Twin persistent](/azure-resilience-forge/architecture/patterns/recovery-twin-persistent/)
- [Plug-ins](/azure-resilience-forge/manual/extend/plug-ins/)
- [Sentinel content](/azure-resilience-forge/manual/reference/sentinel-content/)
