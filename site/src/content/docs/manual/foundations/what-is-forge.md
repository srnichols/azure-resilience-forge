---
title: What is Forge?
description: Understand Azure Resilience Forge as a free, open-source recovery validation harness for Azure.
sidebar:
  order: 1
---

Azure Resilience Forge is a free, open-source harness and dashboard for proving recoverability on Azure. It complements Resiliency in Azure, Azure Backup, Azure Site Recovery, Microsoft Defender for Cloud, Microsoft Sentinel, and related Microsoft services by tying them into repeatable recovery drills and evidence.

Forge is not a replacement for those services. It is the glue that creates an isolated place to restore, checks whether the restore is clean and functional, measures recovery outcomes, and records the result.

## The five problems Forge targets

| Problem | What it looks like | How Forge helps |
| --- | --- | --- |
| Untested recovery | Backups exist, but no one has restored them recently. | Runs scheduled or on-demand validation drills in isolated Forge Cells. |
| Recovery drift | Production changes, but recovery environments or runbooks do not. | Uses manifests and planned drift detection to compare intended and actual state. |
| Unsafe restore paths | Restores are tested near production or in shared environments. | Creates isolated recovery environments with deny-by-default networking. |
| Weak evidence | Audit evidence is a screenshot, spreadsheet, or manually written note. | Writes drill telemetry, scores, and evidence into your monitoring estate. |
| Tool fragmentation | Backup, security, operations, and compliance workflows live in separate tools. | Provides one drill workflow across Microsoft services and optional backup platform plug-ins. |

## What Forge includes

Forge has several parts that work together:

- **Forge Cells**: isolated Azure environments used for recovery, validation, forensic investigation, or analysis.
- **Manifests**: declarative configuration for the workload, recovery targets, cell size, modules, schedules, and evidence requirements.
- **Validation drill pipeline**: PowerShell stages that deploy, restore, verify, scan, validate, and score a drill.
- **Control plane**: in-development .NET services for portal, GraphQL, Model Context Protocol (MCP), and event streaming workflows.
- **Microsoft Sentinel content**: custom tables, analytics rules, workbooks, and playbooks for telemetry and evidence.
- **Plug-in sandbox**: an in-development Azure Container Apps boundary where third-party backup platforms can participate without direct access to production or other cells.

## What Forge is not

Forge deliberately keeps its scope narrow.

| Forge is not | Why that matters |
| --- | --- |
| A backup product | You still use Azure Backup, Azure Site Recovery, or another backup platform for protection. Forge validates recovery. |
| An official Microsoft product | Forge is a community project. Azure services keep their own support plans and service commitments. |
| A managed service | The documented paths deploy into subscriptions you control. You own access, cost, policies, and operations. |
| A compliance certification | Forge can help collect evidence, but certification and regulatory acceptance remain your responsibility. |
| A guarantee of recovery | It measures and improves recovery confidence. It does not make untested workloads safe by itself. |

## How Forge relates to Microsoft services

Forge uses Microsoft services where they fit best:

| Service | Role in Forge |
| --- | --- |
| Resiliency in Azure | Source for resilience posture and protection context. |
| Azure Backup and Azure Site Recovery | Restore and test-failover sources for validation drills. |
| Microsoft Defender for Cloud | Security posture and malware scan signals for restored assets. |
| Microsoft Sentinel and Log Analytics | Drill telemetry, analytics, and operational evidence. |
| Azure Key Vault and Azure Confidential Ledger | Key handling and tamper-evident receipts for evidence workflows. |
| Azure Container Apps | Hosting pattern for control plane and sandboxed plug-ins. |

## Related

- [Design principles](/azure-resilience-forge/manual/foundations/principles/)
- [Forge Cells and twins](/azure-resilience-forge/manual/foundations/forge-cells-and-twins/)
- [Microsoft services architecture](/azure-resilience-forge/architecture/platform/microsoft-services/)
