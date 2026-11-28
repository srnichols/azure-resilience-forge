---
title: What works today
description: A plain-English view of what Forge has built, what runs on sample data, and what is still planned.
sidebar:
  order: 3
---

Forge is a community project in public preview. It hasn't shipped a first release, so nothing here is "generally available." This page says what is implemented, what runs locally or in demo mode, and what still needs live Azure proof.

## What you can do today

| You can | What you need | What you get | In this repository |
| --- | --- | --- | --- |
| Look around the operations portal | The .NET 10 SDK and about 10 minutes. No Azure subscription. | A running portal with sample data, 55 MCP tools, GraphQL, events, and the scan-surface views. [Try Forge in 10 minutes](/azure-resilience-forge/manual/get-started/explore-the-portal/). | Yes |
| Deploy the control plane to Azure | Azure CLI, Bicep, Docker, PowerShell 7.4, and a subscription where you may create resources, Entra applications, and role assignments. | A parameterized, managed-identity control plane. Demo mode is sealed by default; the Private profile can bootstrap its Entra app, app roles, operator assignment, and passwordless managed-identity federation. [Deployment guide](/azure-resilience-forge/manual/deploy/deployment-guide/). | Yes. A dev deployment completed all 6 read-only smoke checks. The Private bootstrap has offline coverage; live sign-in and Cosmos restart/scale-out evidence are still release gates. |
| Run a simulated drill | The same, plus PowerShell 7 or an MCP client such as GitHub Copilot. | A drill that appears in the portal with a score. The results are simulated. See [first validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/#watch-a-drill-in-the-portal). | Yes |
| Deploy a Forge Cell | A non-production Azure subscription, Azure CLI, Bicep, and permission to create role assignments. | An empty, isolated Forge Cell. No restore, no scan, and no score. [Quickstart](/azure-resilience-forge/manual/get-started/quickstart/). | Later import. The full Forge Cell module set is not yet in this public release tree. |
| Run the drill scripts | The Forge Cell above and PowerShell 7. | A six-stage run against a mock backup. [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/). | Later import. The complete pipeline is not yet in this public release tree. |

## What you can't do yet

- Restore a real backup end to end and get a real score.
- Use Forge for production recovery.

The Bicep modules and the drill scripts are being added to this repository in stages, so some folders aren't here yet. The README lists what's present.

## Which workloads

Forge is designed to restore and validate a range of workloads, but the first target is Azure virtual machines and managed disks. For those, the Forge Cell infrastructure is in development and a real backup restore hasn't been validated. File shares, databases on virtual machines, and Kubernetes workloads are planned. Microsoft 365 data, physical servers, and Azure PaaS services are future. [Workload coverage](/azure-resilience-forge/architecture/patterns/workload-coverage/) has the detail.

## How far along each part is

The status table uses three capability-maturity labels. **In development** means the code exists but has not completed end-to-end or live validation. **Planned** means it is designed but not built. **Future** means it is an idea on the roadmap. A public-preview surface can be usable now while a recovery capability still needs live acceptance.

![Forge readiness ladder separating public preview, implemented and tested code, in-development recovery capabilities, and missing live acceptance](../../../../assets/diagrams/status-readiness-key-1.svg)

_Figure: Read capability maturity together with the available evidence. A Preview badge does not mean a real recovery has been proven._

| Part | Status | Where it stands |
| --- | --- | --- |
| Forge Cell infrastructure (Bicep) | In development | Network isolation, deny-by-default network rules, private endpoints, optional Azure Bastion, firewall-controlled plug-in access, Azure Key Vault, immutable storage, managed identities, and monitoring. Deployed and re-deployed in a test subscription. A real deployment of the monitoring module enabled Microsoft Sentinel on the new workspace it created. In a test subscription, 28 Bicep entry points were also checked against Azure Resource Manager with `validate` and `what-if`. One defect was found and fixed, and those checks deployed nothing. |
| Validation drill pipeline (PowerShell) | In development | Six stages: deploy, restore, verify integrity, scan, validate, and score. Every Forge Cell records an expiry time, and a separate cleanup script deletes the cell when you run it. Nothing sweeps expired cells automatically yet. Exercised with a mock backup plug-in, not yet with real backups. The deploy and cleanup steps have run on real Azure in a test subscription: the drill deployed a Validation Twin, the mock stages ran, the score was graded Simulated and marked not quotable, and a cleanup removed the twin in about five minutes. That score isn't evidence that anything can be recovered. Sending drill results to Microsoft Sentinel is planned: nothing in the pipeline sends them yet. Stage 4 can run configurable scan modules, and stage 2 has a restore-provider mode; the next two rows say how far each has got. |
| Scan modules | In development | Stage 4 can run configurable scan modules instead of one plug-in call. Each module has a mode (gate, advisory, or required) and reports its coverage, so a drill can't look cleaner than what was inspected. Four modules exist: Microsoft Defender for Storage malware scanning, Microsoft Defender for Cloud posture, an Azure Backup threat-detection reader, and Microsoft Defender Threat Intelligence matching. Twelve more are planned. They're tested on recorded answers and have run against Azure once, in a reduced check on a disposable account: read-only calls and one scan of a clean file. No malware detection has been verified. A drill still restores through the mock plug-in, so the modules that read restored data answer `unavailable` today. [The drill pipeline](/azure-resilience-forge/manual/foundations/drill-pipeline/#scan-modules) has the detail. |
| Stage modules and restore providers | In development | Every stage can run switchable modules, and stage 2 has a restore-provider mode that tries an Azure service first, then an open-source tool, then a third-party adapter, and never falls through silently to another kind. A manifest names its source with `source.backupProvider`. No restore provider exists yet, so the framework is tested only against mock providers and a fake of Azure Resource Manager, and nothing has created or deleted a resource in Azure. [The drill pipeline](/azure-resilience-forge/manual/foundations/drill-pipeline/#stage-modules-and-restore-providers) has the detail. |
| Control plane and operations portal (.NET) | In development | Operations portal, GraphQL API, MCP server with 55 tools in 12 domains, WebSocket events, 16 scan-module descriptors, manifest scan-profile validation/resolution, drill scan-coverage views, and an optional recorded-results reader for an external `BCDRValidationResult_CL` table. The Passwordless Private installer can reconcile Entra app roles and managed-identity federation, and the control plane has tested Cosmos and authorization adapters. Demo mode uses sample in-memory state. Outside demo mode, live workspace access, Cosmos restart/scale-out, customer-delegated authorization, and real sign-in acceptance remain release gates. Some back ends remain simulated: infrastructure discovery, the default drill, and Security Copilot responses. |
| Microsoft Sentinel content | In development | 15 custom tables, 24 analytics rules, 7 playbooks, and workbooks for recovery confidence, backup health, and security posture. In a test workspace, 22 of the 24 rules imported and all 7 playbooks deployed. Most rules haven't been run against data, and Forge doesn't include a script that deploys this content yet. [Sentinel content](/azure-resilience-forge/manual/reference/sentinel-content/#what-has-been-tested) has the detail. |
| Plug-in contract and sandbox | In development | A five-station contract and an Azure Container Apps sandbox. Adapters for backup products are prototypes or stubs. A stand-in reference plug-in, which isn't a backup product, was signed, installed, and removed on real Azure in a test subscription. No real backup data was involved. See [Plug-ins](/azure-resilience-forge/manual/extend/plug-ins/). |
| Confidential Ledger and Chaos Studio modules | In development | The Bicep modules exist. |
| Clean-room recovery, forensic and analytics cells | In development | Workflows and templates exist. Orchestration is partly simulated. |
| Multi-region platform | In development | Secondary hub and Azure Traffic Manager templates and regional failover scripts exist, but they haven't been validated end to end. Standby cell activation is planned. |
| Configuration drift detection | Planned | Specified, not implemented. |
| Scheduled drills | Planned | The manifest has a place for a drill schedule, and the `dr_schedule` tool records a request. Nothing runs a drill on a schedule yet, so drills start on demand. |
| Recoverability dashboard | Planned | A "protected but never proven restorable" view. |
| REST API, `forge` CLI, and SDKs | Planned | Only MCP, GraphQL, and WebSocket interfaces exist today. |

## About the numbers in the portal

The confidence scores and recovery times shown by the public demo are simulated. Outside demo mode, an operator can opt in to recorded drill results from an Azure Log Analytics workspace; until that connection is configured, the portal remains in a **Demo data** or **Not configured** state. The portal still uses an interim formula by default (recovery time 30%, recovery point 30%, application pass rate 40%). It also has an evidence-based score behind the opt-in `Forge:Scoring:Engine` setting, which is off by default and never treats an unknown measurement as met. See [the drill pipeline](/azure-resilience-forge/manual/foundations/drill-pipeline/#recovery-confidence-score).

## Project status

The repository and site are public. The source is MIT-licensed, but Forge is not a shipped, generally available recovery product. Forge isn't an official Microsoft product, and it isn't supported under any Microsoft support program. The Azure services it uses keep their own terms, pricing, and service commitments.

## Related

- [What is Forge?](/azure-resilience-forge/manual/foundations/what-is-forge/)
- [Why use Forge](/azure-resilience-forge/manual/foundations/why-forge/)
- [Microsoft services](/azure-resilience-forge/architecture/platform/microsoft-services/)
