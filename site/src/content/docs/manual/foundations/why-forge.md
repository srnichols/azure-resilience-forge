---
title: Why use Forge
description: The gaps Forge fills next to Azure Backup, Azure Site Recovery, Resiliency in Azure, and Microsoft Defender for Cloud, in plain English.
sidebar:
  order: 2
---

:::caution[In development]
This page describes what Forge is designed to do. [What works today](/azure-resilience-forge/manual/foundations/what-works-today/) says what has been built and tested.
:::

Azure already gives you strong tools to protect workloads and to see how well they're protected. Forge doesn't replace them. Forge is a free, native-first resilience layer that aims to add a recovery proof on top: restore a backup into a sealed environment, check it from inside, test the application, measure the recovery, and keep evidence that someone else can check. [The recovery proof](/azure-resilience-forge/manual/foundations/recovery-proof/) says what that needs and where it stands.

Some of those Azure services include drills of their own. This page says where they overlap with Forge, and where Forge adds something.

## Six questions a backup doesn't answer on its own

| Question | Why it's hard to answer | What Forge does about it |
| --- | --- | --- |
| Does the restore actually work? | Restore tests are manual and slow, so they're easy to postpone. | Runs drills on demand, so a broken restore shows up in a drill and not in an incident. Scheduled drills are planned. |
| How long will recovery take, and how much data would we lose? | Your recovery time objective (RTO) and recovery point objective (RPO) are targets you set. Nobody measures them until the day it matters. | Reports both in every drill, next to your targets. |
| Does the whole application come back? | Restoring a machine isn't the same as restoring a working application. | Runs your own smoke tests against the restored workload. The checks are designed to run inside the recovered virtual machine, which is in development. |
| Is the restored data clean? | A backup can contain the malware you're trying to recover from. [Azure Backup can flag suspect Azure VM restore points](https://learn.microsoft.com/azure/backup/threat-detection-overview) by using scans of the source machine when the backup is taken. That doesn't check what a restore produces. | Checks the restore for integrity problems and asks Microsoft Defender for Cloud about it before anything trusts it. For a real incident, a clean room adds a person's approval before anything goes back to production. |
| Is it safe to test? | Testing a restore near production can disturb production, or let an infected restore reach it. | Restores into a sealed Forge Cell with no network path to production, then cleans the cell up. |
| Can we prove it? | Evidence is often a screenshot, a spreadsheet, or a note. | Keeps the results in your own Log Analytics or Microsoft Sentinel workspace. The evidence chain, which is in development, is also designed to seal each drill into a signed evidence bundle that is anchored in Azure Confidential Ledger, so that you can check the bundle offline. A stand-alone script that uses no Forge code is in the public tree, built and tested offline. Nothing in the chain has run on a real drill yet. See [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/). |

## Where Forge fits

![Four columns. Protect: Azure Backup and Azure Site Recovery. See your posture: Resiliency in Azure. Detect threats: Microsoft Defender for Cloud and Microsoft Sentinel. Rehearse and prove: Azure Resilience Forge, which reads data from the other services and drives them.](../../../../assets/diagrams/where-forge-fits-1.svg)

_Figure: Each service has a main job, and Forge's is the last one. Where services overlap, the table below says so._

| Service | What it does today | Where Forge fits |
| --- | --- | --- |
| [Azure Backup](https://learn.microsoft.com/azure/backup/backup-overview) | Backs up workloads to vaults and restores them. It protects backups from deletion and tampering, and it can flag Azure VM restore points that may be compromised. | Forge doesn't back anything up. It drives a restore into a sealed cell and checks the whole result: the data, the application, the timing, and the evidence. |
| [Azure Site Recovery](https://learn.microsoft.com/azure/site-recovery/site-recovery-overview) | Replicates virtual machines. A [test failover](https://learn.microsoft.com/azure/site-recovery/site-recovery-test-failover-to-azure) is a disaster recovery drill into an isolated virtual network that validates your replication and recovery plan. | **This overlaps.** A test failover already rehearses a VM failover. Forge can use it as an input (in development, and not yet run against Azure) and adds the application checks, the security check, timings, and evidence in one place. It also covers workloads that are protected by backup instead of replication. Forge's own recovery side (clean rooms and standing Recovery Twins) also overlaps with failover, and Site Recovery is the established service for it. |
| [Resiliency in Azure](https://learn.microsoft.com/azure/resiliency/resiliency-overview) | Shows protection gaps and resiliency posture across backup and replication. It also runs [zone-outage drills](https://learn.microsoft.com/azure/resiliency/availability-zone-down-drills-about) and orchestrates recovery. Its [Azure Infrastructure Resiliency Manager](https://learn.microsoft.com/azure/resiliency/infrastructure-resiliency-manager-overview) (preview) offers goals, posture, and recommendations without a usage plan and at no extra cost, and it bills drills and recovery plans through a usage plan. | **This overlaps.** Resiliency shows where you're exposed and rehearses zone failures. Forge rehearses restoring from backup. Forge is designed to read Resiliency posture as an optional, read-only signal (planned), and it never starts a Resiliency drill or recovery plan. Use Resiliency to find unprotected workloads, then use Forge to prove the protected ones restore. |
| [Microsoft Defender for Cloud](https://learn.microsoft.com/azure/defender-for-cloud/defender-for-cloud-introduction) | Detects threats and posture problems across Azure workloads. | Forge uses Defender findings in the drill's check and in the score. |
| [Microsoft Sentinel](https://learn.microsoft.com/azure/sentinel/overview) and Log Analytics | Collect security data, run analytics, and host workbooks. | Forge writes drill results there, next to your other operational and security data. |

Forge's side of each row is in development or planned. The descriptions of the Azure services come from their public Microsoft Learn pages and can change, so check those pages for what each service covers today. [Microsoft services](/azure-resilience-forge/architecture/platform/microsoft-services/) gives the status of each integration.

## Three short examples

These examples use made-up companies and numbers to show the idea.

**Contoso has to show an auditor that it can recover.** The auditor asks how Contoso knows its order system can be restored within four hours. Today the answer is a runbook and a note from last year's test. With Forge, Contoso runs a monthly drill and keeps every result, so the answer is a dated record with a measured recovery time.

**Fabrikam finds out a restore is too slow.** A drill measures 95 minutes to bring the order system back, against a 60-minute target. Fabrikam finds the slow step and fixes it in a quiet week instead of during an outage.

**Northwind has a ransomware scare.** Northwind suspects that its newest backups contain the attacker's tools. It restores older recovery points into a clean room, scans them in isolation, and promotes only a copy that a person has approved. Clean-room recovery is in development.

![TARGET ARCHITECTURE / NOT LIVE PROOF: planned drill and clean-room lanes. The portal currently demonstrates sample data, not live recovery proof.](../../../../assets/diagrams/drill-vs-incident-1.svg)

_Figure: Target drill and clean-room flows. Cleanup is operator-run today; automatic cleanup and live production promotion remain planned._

## When Forge may not be worth it

- If you already rehearse restores on a schedule and keep the evidence, Forge may add little.
- Forge shows you where a recovery plan is weak. It doesn't fix a weak backup design for you.
- Forge is in development. Don't depend on it for production recovery yet.

## What to expect on cost and effort

Forge has no license fee, and the source is MIT-licensed. The first production-recovery release is still not shipped. You pay for the Azure resources Forge uses. A drill's Forge Cell costs money while it exists. Every cell records an expiry time (480 minutes by default, 30 to 1,440 allowed), and a cleanup script deletes it when you run it. Nothing in this repository sweeps expired cells for you yet, so after a real drill, check that the cell is gone. The always-on parts cost money too: the control plane (Azure Container Apps), its data store, Azure Key Vault, and the Log Analytics or Microsoft Sentinel workspace that holds your results. The cost depends on the size of the workload and the length of the drill. See [Cost management](/azure-resilience-forge/manual/operate/cost-management/).

You deploy Forge into your own subscription with Bicep, so you need permission to create resource groups and role assignments. See [Prerequisites](/azure-resilience-forge/manual/get-started/prerequisites/).

Drills and recovery plans in Azure Infrastructure Resiliency Manager (preview) are paid usage-plan features. Microsoft bills them to the subscription of the usage plan, apart from what Forge costs you, and Forge never starts them.

## Related

- [What is Forge?](/azure-resilience-forge/manual/foundations/what-is-forge/)
- [What works today](/azure-resilience-forge/manual/foundations/what-works-today/)
- [The recovery proof](/azure-resilience-forge/manual/foundations/recovery-proof/)
- [Microsoft services](/azure-resilience-forge/architecture/platform/microsoft-services/)
- [Clean-room recovery](/azure-resilience-forge/manual/recovery/clean-room-recovery/)
