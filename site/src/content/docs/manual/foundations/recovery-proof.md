---
title: The recovery proof
description: The two launch goals for Forge, a recovery proof and an operated service. What each needs, what's in development, and what hasn't run yet.
sidebar:
  order: 3
  badge:
    text: In development
    variant: caution
---

:::caution[In development]
No live end-to-end recovery drill has run on real data yet. The drills in the public demo are simulated and labelled so. This page says what the recovery proof needs. It isn't a claim that the proof has been shown, and it doesn't describe a customer-ready or production recovery service.
:::

Forge has two launch goals. The recovery proof leads, and the operated service follows it. The proof doesn't wait for the operated service, and neither goal is a customer-ready, multi-tenant, or production service.

## The recovery proof

The goal is to recover one workload in a disposable twin and to produce a result that a stranger can check. The workload is a Linux virtual machine (VM) that runs a simple web application and is protected by Azure Backup.

The proof needs every row of this table:

| It needs | What it requires | Where it stands |
| --- | --- | --- |
| A real restore | Azure Backup restores a recovery point into a disposable Validation Twin. No stage in the chain uses a mock plug-in or a simulated result. | In development. The Azure Backup restore provider for virtual machines and its cleanup handlers are in the public tree, built and tested offline against fakes. No live end-to-end restore has run. |
| Measured recovery time and recovery point | Forge measures the application recovery time and the age of the restored data, and compares them with your recovery time objective (RTO) and recovery point objective (RPO) targets. | In development. The code that computes the recovery times from clock readings, compares them with your targets and scores a drill is in the public tree, built and tested offline, and the score engine is off by default. No live measurement has been recorded. The collectors that read the job and recovery point times from Azure Backup and Azure Site Recovery are in the public tree too, built and tested offline against fakes; none has been run against a live subscription. |
| Checks inside the recovered VM | Guest checks run inside the restored virtual machine through Run Command, including an application probe whose clock is read from inside the VM. | In development for guest checks, Planned for the application probe. See [Integrity checks inside the recovered environment](/azure-resilience-forge/manual/foundations/drill-pipeline/#integrity-checks-inside-the-recovered-environment). |
| A signed and anchored evidence bundle | The drill's results are sealed in a bundle, signed with an Azure Key Vault key, and anchored in Azure Confidential Ledger. A stand-alone verifier accepts the bundle. | In development. The pack script that builds the bundle and the stand-alone verifier are in the public tree, built and tested offline against doubles of the Azure seams. Neither has run against a live service, and the verifier hasn't checked a receipt from a real ledger. See [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/). |
| Zero orphaned resources | After cleanup, a separate check finds no resource that the drill created. | In development. Cleanup is an operator-run script, and the orphan check is a separate script. |

A drill result is a recovery proof when all five hold on live evidence. A drill that uses a mock plug-in is graded Simulated, whatever its score says. See [Recovery confidence score](/azure-resilience-forge/manual/foundations/drill-pipeline/#recovery-confidence-score).

### What the proof doesn't cover

- **Other workloads.** The proof covers one Linux virtual machine with a simple web application. Windows virtual machines, databases, file shares, Kubernetes, and multi-tier applications aren't part of it. [Workload coverage](/azure-resilience-forge/architecture/patterns/workload-coverage/) has their status.
- **Checks that need a job inside the twin network.** Network probes and checks against a platform database are designed to report `unavailable(no-vnet-job)`, and a sealed result channel isn't designed yet. They never count as a pass.
- **Microsoft's resiliency drills.** Forge never starts them. See [Microsoft resiliency services](#microsoft-resiliency-services).

## The operated service

The operated service means that an operator who didn't build Forge can use the control plane. It needs five things:

| It needs | What it requires |
| --- | --- |
| Non-demo sign-in | Operators sign in through a Microsoft Entra app registration in a tenant that you control. Demo mode, which signs every visitor in as an administrator, stays off. |
| Persistent state | The control plane keeps its state in Azure Cosmos DB, not in memory. |
| Fail-closed authorization | A request needs a Forge role and has to come from the configured tenant. A dependency that's down is an error, not an empty result. |
| A non-demo deployment path with rollback | You preview the Private profile with `what-if` before you apply it. A failed install rolls back the Entra application that it created, and you roll back a release by redeploying the last known-good template. |
| The recorded-results feed | The control plane reads recorded drill rows from one Log Analytics workspace that you approve. See [Recorded drill results](/azure-resilience-forge/manual/operate/recorded-drill-results/). |

The operated service is in development. Each part is in the public release tree or in project source, and none has had its live acceptance run. [What works today](/azure-resilience-forge/manual/foundations/what-works-today/) has the status of each part.

## Microsoft resiliency services

Resiliency in Azure and Azure Infrastructure Resiliency Manager (preview) are optional, read-only signals for Forge. Forge is designed to read their posture to sharpen scope, readiness, and evidence, and to report a signal that it can't read as unavailable, never as a pass. It never starts a drill, a failover, a reprotect, or a recovery plan in them. Those drills and recovery plans are Azure usage-plan features that Microsoft bills apart from Forge. See [Microsoft services](/azure-resilience-forge/architecture/platform/microsoft-services/#protection-and-recovery).

## Related

- [What works today](/azure-resilience-forge/manual/foundations/what-works-today/)
- [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/)
- [The drill pipeline](/azure-resilience-forge/manual/foundations/drill-pipeline/)
- [Why use Forge](/azure-resilience-forge/manual/foundations/why-forge/)
