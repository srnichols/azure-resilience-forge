---
title: What is Forge?
description: Azure Resilience Forge in plain English. What it is, how a drill works, why you would use it, and who it is for.
sidebar:
  order: 1
---

:::caution[Public release boundary]
The Forge Cell Bicep and drill pipeline are implemented in project source but are pending public import. This public preview can run the portal, its sample workflows, and the plan scripts that print what a drill would run; it cannot run that full Bicep/drill pipeline. [What works today](/azure-resilience-forge/manual/foundations/what-works-today/) has the release inventory, while this page describes the target design.
:::

Azure Resilience Forge (Forge for short) is a free, native-first resilience layer intended to help you find out, before a bad day, whether you can really recover a workload. Its goal is a recovery proof: a real recovery of one workload in a disposable environment, with evidence that someone else can check. It's designed to drive your own Azure Backup and Azure Site Recovery services, to read Microsoft's resiliency services as optional, read-only signals that it never acts on, and to use open-source tools in defined gaps when those tools write to your own storage with a time-based retention policy.

The target drill restores a backup into a temporary, sealed environment, checks the restored application, measures recovery time and data age, and publishes retained evidence. In project source, the drill driver uses a mock plug-in for stages 2 to 5 and a separate operator-run cleanup script. Those files are pending public import, so the public preview cannot run that source pipeline or prove a real restore, RTO/RPO, or Sentinel publication. One run of the complete target cycle is called a **drill**.

## The problem: a backup isn't proof of recovery

A backup tells you that you have a copy. It doesn't tell you that the copy restores, how long the restore takes, or whether the data in it is clean. Until someone rehearses a restore, you're guessing.

![CURRENT evidence at the lower three proof steps: backups, monitoring, and a one-off restore. TARGET at the upper two: a real live restore measured against RTO/RPO, then complete evidence retained as validation proof; mock stages 2-5 cannot supply that proof today.](../../../../assets/diagrams/backup-vs-proof-1.svg)

_Figure: The top two steps are targets, not current Forge capability. Mock stages 2-5 do not measure RTO/RPO or produce publishable live validation proof._

Real rehearsals are rare. They're slow to set up by hand, and testing a restore near production is risky. [Why use Forge](/azure-resilience-forge/manual/foundations/why-forge/) goes through the gaps one by one.

## How a drill works

![PROJECT SOURCE: a mock-backed Bicep and PowerShell drill path, implemented upstream and pending public import. PUBLIC PREVIEW: simulated portal workflows only. TARGET: real restore, complete checks, measured RTO/RPO, Sentinel publication, retained validation proof, and automatic cleanup.](../../../../assets/diagrams/forge-big-picture-1.svg)

_Figure: The implemented source path is pending public import and is not runnable in this public preview. Its mock stages are not recovery proof; the complete live flow remains a target._

1. **Project source: create a sealed environment.** The source driver deploys a _Forge Cell_ with its own network, identities, and storage, but those Bicep and script files are not imported into this public release tree.
2. **Target: restore a backup into it.** The intended restore comes from your backup, not a live link to production. The project-source stage 2 uses mock plug-in evidence.
3. **Target: check the restore.** The intended integrity and security checks evaluate restored data; project-source stages 3 and 4 use mock evidence.
4. **Target: test the application and measure it.** The manifest names smoke tests, and a live drill should record RTO and restored-data age. Project-source stage 5 is mock, so neither measurement is available from the public preview.
5. **Target: score, retain evidence, and clean up automatically.** Project-source stage 6 can score mock or unverified results, but that is not validation proof. Sentinel publication remains a target. The source cleanup script is operator-run, separate from the pipeline, and not present in this public release tree.

The [drill pipeline](/azure-resilience-forge/manual/foundations/drill-pipeline/) page shows how these five target steps map to six stages in the project-source implementation pending public import.

## The goal: a recovery proof

Forge's near-term goal is a recovery proof: one workload, a Linux virtual machine that runs a simple web application and is protected by Azure Backup, recovered in a disposable twin, with a result that a stranger can check. The proof needs measured recovery time and recovery point, checks inside the recovered virtual machine, a signed and anchored evidence bundle that a stand-alone verifier accepts, no resource left behind, and no simulated stage in the chain.

No live end-to-end recovery drill has run on real data yet, and the drills in the public demo are simulated and labelled so. [The recovery proof](/azure-resilience-forge/manual/foundations/recovery-proof/) says what each part needs and where it stands. An operated service, which an operator who didn't build Forge can use, follows it. Neither goal is a customer-ready or production recovery service.

## What Forge is intended to produce

| You get | In plain English |
| --- | --- |
| A recovery confidence score | A number from 0 to 100. It is simulated or unverified until every contributing stage uses live evidence. |
| Recovery time and data age | Target measurements for RTO and RPO; the mock drill path does not measure them today. |
| Findings | Results from the checks that ran, with their source and coverage stated. |
| Evidence | A signed evidence bundle of complete live results, anchored in Azure Confidential Ledger and kept in your own storage with a time-based retention policy, plus results in your workspace. It's in development. Mock results are not recovery proof. See [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/). |

## Words you'll see

| Term | In plain English |
| --- | --- |
| Forge Cell | A sealed, temporary environment in Azure where a restore is tested. Think of it as a recovery room. |
| Twin | A Forge Cell doing one job. A _Validation Twin_ rehearses a restore. A _Recovery Twin_ restores a workload. A _Forensic Twin_ investigates suspect backups. An _Analytics Twin_ analyzes recovered data. |
| Drill | One rehearsal: restore, check, test, score, clean up. |
| Recovery proof | A drill result that a stranger can check: a real restore, measured recovery time and recovery point, checks inside the recovered virtual machine, a signed and anchored evidence bundle, and no simulated stage. |
| Evidence bundle | The files and hashes that record one drill, signed and anchored so that you can check them offline. |
| Recovery time objective (RTO) | How long you can afford to be down. A live drill is intended to measure it; the mock stages in the pending project-source path do not. |
| Recovery point objective (RPO) | How much recent data you can afford to lose. A live drill is intended to report restored-data age; the mock stages in the pending project-source path do not. |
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
| A customer-ready recovery service | The recovery proof and an operated service are launch goals, not shipped capabilities. Don't depend on Forge for production recovery yet. |
| A replacement for Microsoft's resiliency services | Forge is designed to read their posture as an optional signal. It never starts their drills or recovery plans, which are Azure usage-plan features that Microsoft bills. |
| A compliance certification | Forge can help collect evidence. Certification and regulatory acceptance remain your responsibility. |
| A guarantee of recovery | It measures and improves your confidence. It doesn't make an untested workload safe by itself. |

## How Forge fits with Azure services

Forge builds on Azure services you may already use. It doesn't replace them. Some of them already include drills of their own, so [Why use Forge](/azure-resilience-forge/manual/foundations/why-forge/) says where they overlap and what Forge adds. Resiliency in Azure and Azure Infrastructure Resiliency Manager (preview) are optional, read-only signals: Forge never starts their drills or recovery plans. [Microsoft services](/azure-resilience-forge/architecture/platform/microsoft-services/) lists every service Forge uses, with its status.

## Try it

You can run the operations portal on your own machine in about 10 minutes, with sample data and no Azure subscription. See [Try Forge in 10 minutes](/azure-resilience-forge/manual/get-started/explore-the-portal/).

## Related

- [Why use Forge](/azure-resilience-forge/manual/foundations/why-forge/)
- [What works today](/azure-resilience-forge/manual/foundations/what-works-today/)
- [The recovery proof](/azure-resilience-forge/manual/foundations/recovery-proof/)
- [Forge Cells and twins](/azure-resilience-forge/manual/foundations/forge-cells-and-twins/)
- [Design principles](/azure-resilience-forge/manual/foundations/principles/)
