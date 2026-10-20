---
title: What is Forge?
description: Azure Resilience Forge in plain English. What it is, how a drill works, why you would use it, and who it is for.
sidebar:
  order: 1
---

:::caution[In development]
Forge is a community project that hasn't been released yet. This page describes what it's designed to do. [What works today](/azure-resilience-forge/manual/foundations/what-works-today/) says what has been built and tested, and what is still sample data.
:::

Azure Resilience Forge (Forge for short) is a free tool that helps you find out, before a bad day, whether you can really recover a workload.

It restores a backup into a temporary, sealed environment in your own Azure subscription. It checks the restored data and that the application works, times the recovery, and keeps the results as evidence. Then the environment is cleaned up. One run of that cycle is called a **drill**.

## The problem: a backup isn't proof of recovery

A backup tells you that you have a copy. It doesn't tell you that the copy restores, how long the restore takes, or whether the data in it is clean. Until someone rehearses a restore, you're guessing.

![A five-step ladder from "backups exist" to "rehearsals are checked and recorded". Azure Backup, Azure Site Recovery, and Resiliency in Azure help on the lower steps, and Forge is built for the top two.](../../../../assets/diagrams/backup-vs-proof-1.svg)

_Figure: Each step up makes you more sure that you can recover on the day it matters._

Real rehearsals are rare. They're slow to set up by hand, and testing a restore near production is risky. [Why use Forge](/azure-resilience-forge/manual/foundations/why-forge/) goes through the gaps one by one.

## How a drill works

![A backup is restored into a temporary Forge Cell that has no network path to production. In the cell the restore is scanned and tested, recovery time is measured, and a score is produced. The score and a report go to your own workspace, and a cleanup script removes the cell afterwards.](../../../../assets/diagrams/forge-big-picture-1.svg)

_Figure: A drill. Production keeps running. The drill works on a restored copy, in a temporary, sealed environment._

1. **Create a sealed environment.** Forge deploys a *Forge Cell*. It has its own network, identities, and storage, and no network path to production.
2. **Restore a backup into it.** The restore comes from your backup, not from a live link to production.
3. **Check the restore.** Forge checks data integrity and asks Microsoft Defender for Cloud about the restored data. High or critical findings fail the drill.
4. **Test the application.** Your own smoke tests run against the restored workload. You list them in the [manifest](/azure-resilience-forge/manual/reference/manifest-schema/#minimal-example). Forge records how long recovery took and how old the restored data was.
5. **Score it, keep the evidence, clean up.** Forge turns the results into a recovery confidence score from 0 to 100 and writes them to your own Log Analytics or Microsoft Sentinel workspace. Every cell records an expiry time, and a cleanup script deletes the cell. You run the script when the drill is done, and after a real drill you should check that the cell is gone. Then you stop paying for it.

The [drill pipeline](/azure-resilience-forge/manual/foundations/drill-pipeline/) page shows how these five steps map to the six stages that the scripts run.

## What you get

| You get | In plain English |
| --- | --- |
| A recovery confidence score | A number from 0 to 100 that sums up how well the drill went. |
| Recovery time and data age | How long recovery took in the drill, and how old the restored data was, next to your targets. |
| Findings | What failed or looked wrong, so you can fix it before it matters. |
| Evidence | Results kept in your own workspace, so you can show an auditor more than a screenshot. |

## Words you'll see

| Term | In plain English |
| --- | --- |
| Forge Cell | A sealed, temporary environment in Azure where a restore is tested. Think of it as a recovery room. |
| Twin | A Forge Cell doing one job. A *Validation Twin* rehearses a restore. A *Recovery Twin* restores a workload. A *Forensic Twin* investigates suspect backups. An *Analytics Twin* analyzes recovered data. |
| Drill | One rehearsal: restore, check, test, score, clean up. |
| Recovery time objective (RTO) | How long you can afford to be down. A drill measures how long recovery takes. |
| Recovery point objective (RPO) | How much recent data you can afford to lose. A drill reports how old the restored data is. |
| Manifest | A short YAML file that says what to protect, your RTO and RPO targets, which smoke tests to run, and how often to drill. See the [manifest schema](/azure-resilience-forge/manual/reference/manifest-schema/). |
| Customer | An organization or business unit whose workloads Forge protects. One team can manage several. |
| Plug-in | A small add-on that lets a backup product take part in a drill. It's designed to run in a sandbox with no route to production. |
| Control plane | The web app and API that start drills and show the results. It includes the operations portal. |
| Clean room | A Forge Cell used in a real incident to restore a copy, check it, and have a person approve it before it goes back to production. |

The [glossary](/azure-resilience-forge/manual/reference/glossary/) has the full list.

## Who it's for

| If you are | Forge helps you |
| --- | --- |
| A cloud or platform engineer | Rehearse recoveries without building the test setup by hand. |
| Responsible for backup and disaster recovery | See whether your recovery targets hold up, workload by workload. |
| In security operations | Restore into isolation and have the restored data checked before anything goes back to production. |
| In risk or compliance | Keep evidence of recovery tests in your own Azure environment. |
| A backup platform publisher | Offer a plug-in so your product can take part in drills. |

## What Forge isn't

The core of Forge is the drill. It also has a recovery side that is in development: clean rooms for a real incident, and persistent Recovery Twins that stand ready. That side overlaps with what Azure Site Recovery does for replication and failover. Forge doesn't replace Site Recovery, and the other limits below still apply.

| Forge is not | Why that matters |
| --- | --- |
| A backup product | You still use Azure Backup, Azure Site Recovery, or another backup platform to protect workloads. Forge tests the recovery. |
| An official Microsoft product | Forge is a community project. Azure services keep their own support plans and service commitments. |
| A managed service | The documented paths deploy into subscriptions you control. You own access, cost, policies, and operations. |
| A compliance certification | Forge can help collect evidence. Certification and regulatory acceptance remain your responsibility. |
| A guarantee of recovery | It measures and improves your confidence. It doesn't make an untested workload safe by itself. |

## How Forge fits with Azure services

Forge builds on Azure services you may already use. It doesn't replace them. Some of them already include drills of their own, so [Why use Forge](/azure-resilience-forge/manual/foundations/why-forge/) says where they overlap and what Forge adds. [Microsoft services](/azure-resilience-forge/architecture/platform/microsoft-services/) lists every service Forge uses, with its status.

## Try it

You can run the operations portal on your own machine in about 10 minutes, with sample data and no Azure subscription. See [Try Forge in 10 minutes](/azure-resilience-forge/manual/get-started/explore-the-portal/).

## Related

- [Why use Forge](/azure-resilience-forge/manual/foundations/why-forge/)
- [What works today](/azure-resilience-forge/manual/foundations/what-works-today/)
- [Forge Cells and twins](/azure-resilience-forge/manual/foundations/forge-cells-and-twins/)
- [Design principles](/azure-resilience-forge/manual/foundations/principles/)
