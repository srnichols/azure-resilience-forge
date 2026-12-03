---
title: What works today
description: A plain-English view of what Forge has built, what runs on sample data, and what is still planned.
sidebar:
  order: 3
---

Forge is a community project in public preview. It hasn't shipped a first release, so nothing here is "generally available." This page separates what you can run from the public repository, what exists in project source but is pending import or proof, and what is still planned.

## Where the project is heading

Forge has two launch goals. The recovery proof leads, and the operated service follows it. Neither goal is a customer-ready, multi-tenant, or production service.

| Goal | What it means | Status |
| --- | --- | --- |
| Recovery proof | The goal is to recover one workload, a Linux virtual machine with a simple web application protected by Azure Backup, in a disposable twin, with a result that a stranger can check. The proof needs measured recovery time and recovery point, checks inside the recovered virtual machine, a signed and anchored evidence bundle that a stand-alone verifier accepts, no resource left behind, and no simulated stage in the chain. | In development. No live end-to-end recovery drill has run on real data yet. [The recovery proof](/azure-resilience-forge/manual/foundations/recovery-proof/) has the detail. |
| Operated service | The goal is that an operator who didn't build Forge can use the control plane. It needs non-demo sign-in through a Microsoft Entra app registration in a tenant that the operator controls, persistent state, fail-closed authorization, a non-demo deployment path with rollback, and the recorded-results feed from one approved workspace. | In development. The parts are in the public release tree or in project source, and none has had its live acceptance run. |

Microsoft's own resiliency services, Resiliency in Azure and Azure Infrastructure Resiliency Manager (preview), are optional, read-only signals. Forge never starts their drills or recovery plans.

## What you can do today

| You can | What you need | What you get | In this repository |
| --- | --- | --- | --- |
| Look around the operations portal | The .NET 10 SDK and about 10 minutes. No Azure subscription. | A running portal with sample data, the public release's 63 MCP tools in 15 domains, GraphQL, events, scan-surface views, the scenario picker, and the Recoverability page. [Try Forge in 10 minutes](/azure-resilience-forge/manual/get-started/explore-the-portal/). | Yes |
| Deploy the control plane to Azure | Azure CLI, Bicep, Docker, PowerShell 7.4, and a subscription where you may create resources, Entra applications, and role assignments. | A parameterized, managed-identity control plane. Demo mode is sealed by default; the Private profile can bootstrap its Entra app, app roles, operator assignment, and passwordless managed-identity federation. [Deployment guide](/azure-resilience-forge/manual/deploy/deployment-guide/). | Yes. A dev deployment completed all 6 read-only smoke checks. The Private bootstrap has offline coverage; live sign-in and Cosmos restart/scale-out evidence are still release gates. |
| Run a simulated drill | The same, plus PowerShell 7 or an MCP client such as GitHub Copilot. | A drill that appears in the portal with a score. The results are simulated. See [first validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/#watch-a-drill-in-the-portal). | Yes |
| Validate and resolve scan profiles | The control plane and a saved manifest. | Bounded `spec.modules` validation, Forge Cell type defaults, resolved scan-module entries, skip reasons, and a Designer snippet. [Manifest schema](/azure-resilience-forge/manual/reference/manifest-schema/#scan-modules-in-the-manifest). | Yes |
| Print what a drill would run | PowerShell 7.4 or later. | The plan scripts `Get-ScanPlan.ps1`, `Get-StagePlan.ps1` and `Get-ScenarioPlan.ps1` print which scan and stage modules a drill would run for a Forge Cell type, which it would skip and why, and the plan and diff of a scenario template. They read the catalogs and the files you give them, create no folder, and call no Azure API of their own. For a module that is switched on and has a script, the scan and stage plans run that module's preflight, and a preflight can read from Azure through your Azure CLI sign-in: the preflight of the posture scan module sends a Resource Graph query when you give it a subscription and a twin resource group. A module that is switched on but has no script reports `not-implemented`; that is the case for the twelve planned scan modules and for most stage modules. Built and tested offline, not yet validated live. | Yes. The resolvers, orchestrators, plan scripts and some module scripts are in `src/scripts/dr-pipeline`. The drill driver and most module scripts are a later import. |
| Read recorded drill rows | A non-demo deployment and an existing `BCDRValidationResult_CL` table. | A read-only Log Analytics feed, explicit source badge, bounded query, health state, and stored drill views. [Recorded drill results](/azure-resilience-forge/manual/operate/recorded-drill-results/). | Yes. Connecting the feed doesn't create or prove a drill result. |
| Deploy a Forge Cell | A non-production Azure subscription, Azure CLI, Bicep, and permission to create role assignments. | An empty, isolated Forge Cell. No restore, no scan, and no score. [Quickstart](/azure-resilience-forge/manual/get-started/quickstart/). | Later import. The full Forge Cell module set is not yet in this public release tree. |
| Run the drill scripts | The Forge Cell above and PowerShell 7. | A six-stage run against a mock backup. [First validation drill](/azure-resilience-forge/manual/recovery/first-validation-drill/). | Later import. The complete pipeline is not yet in this public release tree. |

## What you can't do yet

- Restore a real backup end to end and get a real score. No live end-to-end recovery drill has run on real data yet, and the drills in the demo are simulated and labelled so.
- Check a recovery with a signed, anchored evidence bundle. The evidence chain is in development, and its live validation hasn't run.
- Use Forge for production recovery.

The public release contains the control-plane deployment, its small development data-plane entry point, the control-plane application, and the PowerShell resolvers, orchestrators, plan scripts, evidence libraries and some scan and stage modules of the drill pipeline (`src/scripts/dr-pipeline`). The larger Forge Cell, the rest of the pipeline, and the plug-in and Sentinel source sets are added through reviewed imports; a page that says "project source" is describing work outside this release tree, not a command you can run here.

## Which workloads

Forge is designed to restore and validate a range of workloads. The recovery proof starts with one: a Linux virtual machine that runs a simple web application and is protected by Azure Backup. For virtual machines and managed disks, the Forge Cell infrastructure is in development and a real backup restore hasn't been validated. File shares, databases on virtual machines, and Kubernetes workloads are planned. Microsoft 365 data, physical servers, and Azure PaaS services are future. [Workload coverage](/azure-resilience-forge/architecture/patterns/workload-coverage/) has the detail.

## How far along each part is

The status table uses four capability-maturity labels. **Preview** means a path is present and usable from the public release, with the stated limitations. **In development** means the implementation exists in project source, but the complete public path, evidence, or end-to-end validation is incomplete. **Planned** means it is designed but not built. **Future** means it is an idea on the roadmap.

![Forge readiness ladder separating public preview, implemented and tested code, in-development recovery capabilities, and missing live acceptance](../../../../assets/diagrams/status-readiness-key-1.svg)

_Figure: Read capability maturity together with the available evidence. A Preview badge does not mean a real recovery has been proven._

| Part | Status | Where it stands |
| --- | --- | --- |
| Forge Cell infrastructure (Bicep) | In development | The larger six-module cell foundation is implemented in project source and has been deployed and re-deployed in a test subscription. It isn't present in the public release tree. A monitoring deployment enabled Microsoft Sentinel, and 28 project-source entry points received offline `validate`/`what-if` checks; those checks weren't a production deployment claim. |
| Validation drill pipeline (PowerShell) | In development | The six-stage project-source driver has been exercised with mock backup behavior. Its deploy and cleanup ends ran in a test subscription, but restored-data stages and scores were simulated. The drill driver, the six stage scripts, the restore providers and most module scripts remain pending public import. The public tree (`src/scripts/dr-pipeline`) includes the scan, stage and scenario resolvers, the scan and stage orchestrators, the manifest extension validator, three plan scripts, four scan modules with the query libraries that they use, the evidence libraries with the ten stage modules that write, seal and check the evidence of a drill, and the stage modules for the Resiliency in Azure posture and the Grafana roll-up, all built and tested offline and not yet validated live. |
| Scan modules | In development | The project-source Stage 4 path resolves configurable scan modules, modes, required gates, findings, and coverage. The scripts of four modules are in the public tree, built and tested offline against hand-written replies and not yet validated live. Twelve descriptors are planned and have no script. No real malware or restored-data acceptance exists. |
| Stage modules and restore providers | In development | The deploy, restore, scan, and score stages of the project-source drill can run switchable modules. The integrity and functional stages still call the plug-in until their modules are built. Stage 2 has provider adapters and cleanup handlers for several Azure recovery paths, all tested offline; the provider framework is fail-closed and role/scoped. Live end-to-end restore acceptance is not complete. The restore providers and most module scripts aren't imported publicly. The stage-profile resolver, the stage orchestrator and some stage modules (the Resiliency in Azure posture, the Grafana roll-up, and ten that write, seal and check the evidence of a drill) are in the public tree, built and tested offline and not yet validated live. |
| Integrity checks inside the recovered environment | In development | Live lab runs on Windows and Linux virtual machines measured how Run Command behaves in a sealed network, and the lab resources were removed afterwards. The runner and the modules that send integrity checks aren't built yet, so stage 3 still calls the plug-in. Checks that need a job inside the twin network are designed to report `unavailable(no-vnet-job)`, and a sealed result channel isn't designed yet. See [Integrity checks inside the recovered environment](/azure-resilience-forge/manual/foundations/drill-pipeline/#integrity-checks-inside-the-recovered-environment). |
| Evidence bundle, signed report, and ledger anchor | In development | Project source can write a drill's results as an evidence bundle, export them to storage with a time-based retention policy, sign the bundle's hash with an Azure Key Vault key, and anchor it in Azure Confidential Ledger. It has offline tests, and the end-to-end live validation hasn't run. The evidence libraries and the ten stage modules that write, seal and check the evidence of a drill are in the public tree, built and tested offline and not yet validated live. The evidence pack script that an operator runs isn't imported yet. The stand-alone verifier is Planned. [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/) has the detail. |
| Configuration drift detection | In development | A project-source drift engine and result contract compare the twin with its source and have offline coverage. Live evidence, a complete source import, and end-to-end release acceptance remain open. The public control-plane drift workflow is not the detector itself. |
| Control plane and operations portal (.NET) | Preview | Public source includes the operations portal, GraphQL API, MCP server with 63 tools in 15 domains, WebSocket events, 16 scan descriptors, scan-profile validation/resolution, drill scan coverage, and fail-closed role and persistence wiring. Demo mode uses in-memory sample data. Eight of the 63 tools, the stage, scenario, protection, run-evidence, and recoverability tools, are In development: see the scenario and recoverability row below. Live Cosmos restart/scale-out, customer-delegated authorization, and production sign-in acceptance remain release gates. |
| Recorded drill-results reader | Preview | A non-demo control plane can read an existing `BCDRValidationResult_CL` table through a bounded, table-scoped role and show source, health, failures, recorded score, and scan coverage. It doesn't publish rows, start a drill, or turn upstream records into proof. |
| Manifests and scan-profile surfaces | Preview | The public control plane accepts saved manifests, validates `spec.modules`, resolves Forge Cell type defaults plus overrides, and exposes the result in GraphQL, MCP, and the Manifest Designer. It doesn't run a drill; the public PowerShell holds the resolvers, the orchestrators and the plan scripts, not the drill driver. |
| Microsoft Sentinel content | In development | Project source contains 15 custom tables, 24 analytics rules, 7 playbooks, and workbooks. In a test workspace, 22 of 24 rules imported and all 7 playbooks deployed. The content still needs import, broader data runs, and a deployment script in the public release. [Sentinel content](/azure-resilience-forge/manual/reference/sentinel-content/#what-has-been-tested) has the detail. |
| Plug-in contract and sandbox | In development | A five-station contract and an Azure Container Apps sandbox. Adapters for backup products are prototypes or stubs. A stand-in reference plug-in, which isn't a backup product, was signed, installed, and removed on real Azure in a test subscription. No real backup data was involved. See [Plug-ins](/azure-resilience-forge/manual/extend/plug-ins/). |
| Confidential Ledger and Chaos Studio modules | In development | The Bicep modules exist. |
| Clean-room recovery, forensic and analytics cells | In development | Workflows and templates exist. Orchestration is partly simulated. |
| Multi-region platform | In development | Secondary hub and Azure Traffic Manager templates and regional failover scripts exist, but they haven't been validated end to end. Standby cell activation is planned. |
| Scheduled drills | Planned | The manifest has a place for a drill schedule, and the `dr_schedule` tool records a request. Nothing runs a drill on a schedule yet, so drills start on demand. |
| Scenario templates and Recoverability dashboard | In development | The public release validates five scenario templates, previews a diff, a plan, and cost meters (what is metered, never a price), and reads recorded score, RTO/RPO, stage results, and protection-posture values without source fallback. Its surfaces are eight read-only MCP tools, seven GraphQL fields, the scenario picker of the Manifest Designer, and the Recoverability page. The portal still uses sample data. Built and tested offline, not yet validated live. |
| Resiliency in Azure signal | Planned | An optional, read-only adapter for Resiliency in Azure posture is off by default and reports `unavailable(shape-unconfirmed)` until a reviewed, sanitized capture confirms the response shape. Forge never starts a drill or recovery plan in Microsoft's resiliency services. |
| REST API, `forge` CLI, and SDKs | Planned | Only MCP, GraphQL, and WebSocket interfaces exist today. |

## About the numbers in the portal

The confidence scores and recovery times shown by the public demo are simulated. Outside demo mode, an operator can opt in to recorded drill results from an Azure Log Analytics workspace; until that connection is configured, the portal remains in a **Demo data** or **Not configured** state. A **Workspace results** badge identifies the reader source, not the quality of upstream evidence. The portal still uses an interim formula by default (recovery time 30%, recovery point 30%, application pass rate 40%). It also has an evidence-based score behind the opt-in `Forge:Scoring:Engine` setting, which is off by default and never treats an unknown measurement as met. See [the drill pipeline](/azure-resilience-forge/manual/foundations/drill-pipeline/#recovery-confidence-score).

## Project status

The repository and site are public. The source is MIT-licensed, but Forge is not a shipped, generally available recovery product. Forge isn't an official Microsoft product, and it isn't supported under any Microsoft support program. The Azure services it uses keep their own terms, pricing, and service commitments.

## Related

- [What is Forge?](/azure-resilience-forge/manual/foundations/what-is-forge/)
- [Why use Forge](/azure-resilience-forge/manual/foundations/why-forge/)
- [The recovery proof](/azure-resilience-forge/manual/foundations/recovery-proof/)
- [Microsoft services](/azure-resilience-forge/architecture/platform/microsoft-services/)
