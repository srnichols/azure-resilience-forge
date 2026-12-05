---
title: Glossary
description: Definitions for Azure Resilience Forge terms, Microsoft service names, and preview status labels.
sidebar:
  order: 1
---

This glossary defines the public vocabulary used across the Forge Manual and Architecture Center. Use these terms consistently in issues, pull requests, documentation, and operator notes.

## Terms

**Analytics Twin**
: A Forge Cell used to analyze recovered or archived data away from production.

**Azure Resilience Forge**
: A public, MIT-licensed community preview for Azure customers. Forge is designed to run isolated recovery drills, measure recovery time objective (RTO) and recovery point objective (RPO), check restored data for threats, and store evidence.

**Clean room**
: A Forge Cell used in a real incident to restore a copy, check it, and have a person approve it before it goes back to production. It's a hardened Recovery Twin.

**Clean-room session**
: One clean-room recovery, tracked in the portal's **Clean Room** page with its Forge Cell, reason, status (`active`, `attesting`, `completed`, or `failed`), and attestation.

**Control plane**
: The web app and API that start drills and show the results. It's a .NET service that hosts the Blazor operations portal, GraphQL API, MCP server, WebSocket event hub, health endpoint, and discovery document.

**Coverage**
: What a scan module inspected: complete, partial, skipped, unavailable, or not applicable, with a reason when it isn't complete. A drill can't look cleaner than its coverage.

**Customer**
: In the control plane, an organization or business unit whose workloads Forge protects. A customer has an owner, a recovery tier, a data residency, and one or more Forge Cells.

**Data Collection Rule (DCR)**
: Azure Monitor configuration that routes logs or custom telemetry into a Log Analytics workspace table.

**Demo mode**
: A control-plane setting (`Forge:DemoMode`) for exploring Forge without sign-in or Azure. It signs every visitor in as a demo operator with the `platform.admin` and `operator` roles, keeps data in memory, and loads a sample scenario. It's on in the Development environment, and the control plane refuses to start with it on in the Production environment.

**Deployment Stamps pattern**
: A repeatable Azure architecture pattern where a workload is deployed as independent stamps. Forge uses the idea for isolated recovery environments.

**Evidence**
: The record a drill leaves behind: results, scores, timings, and findings, kept in your own Log Analytics or Microsoft Sentinel workspace. The evidence chain is designed to seal a drill's results into an evidence bundle that you can check offline. In development.

**Evidence bundle**
: The files and hashes that record one drill. The evidence chain is designed to sign the bundle's hash with an Azure Key Vault key, anchor it in Azure Confidential Ledger, and keep the bundle in storage with a time-based retention policy, so that you can check it offline. Its live validation hasn't run. See [Evidence and verification](/azure-resilience-forge/architecture/platform/evidence-and-verification/). In development.

**Evidence pack**
: What an operator builds after a drill: the evidence bundle, its signature, a ledger entry that holds the bundle's hash, a mapping of evidence to Microsoft control identifiers, an auditor report, and a copy in storage that has a time-based retention policy. A drill doesn't build one by itself. The script that builds it, `Invoke-EvidencePack.ps1`, is in the public tree, built and tested offline and not yet validated live. In development.

**Forensic Twin**
: An isolated investigation environment with read-only mounts, zero egress, audit logging, and evidence packaging.

**Forge**
: Short form for Azure Resilience Forge after the first mention.

**Forge Cell**
: A sealed, temporary environment in Azure where a restore is tested or a recovery is run. It has its own network, identity, storage, monitoring, and compute, plus optional modules. A Forge Cell can be a Recovery Twin, Validation Twin, Forensic Twin, or Analytics Twin.

**Gate, advisory, required**
: The mode of a scan module. A gate module fails stage 4 on a high or critical finding. An advisory module reports and never blocks. A required module has to be a gate module, and it must be complete or stage 4 fails.

**GraphQL API**
: Control-plane API exposed at `/graphql` for portal and integration queries.

**In development**
: The implementation exists in project source, but the complete public path, evidence, or end-to-end validation is incomplete.

**Manifest**
: A short YAML file that describes a Forge Cell and the recovery targets and drill schedule that go with it. See the [manifest schema](/azure-resilience-forge/manual/reference/manifest-schema/).

**Microsoft Entra ID**
: Microsoft's identity platform. Forge uses Microsoft Entra ID for authentication and role-based access to the control plane.

**Microsoft Sentinel**
: Microsoft's cloud-native security information and event management (SIEM) service. Forge uses Microsoft Sentinel for custom tables, analytics rules, workbooks, and playbooks.

**Model Context Protocol (MCP)**
: A protocol that lets tools such as GitHub Copilot connect to external tool surfaces. Forge exposes an MCP server at `/mcp`.

**Operation**
: A long-running control-plane action, such as a validation drill, a scheduled drill, cell provisioning, a plug-in restart, or a recovery activation. The portal lists operations on its **Operations** page.

**Operations portal**
: The Blazor user interface for operators to view cells, operations, reports, plug-ins, manifests, agent queues, and configuration.

**Partial**
: For one scan module, it inspected only part of what was in scope. For a drill, the overall result `partial` means that nothing failed but a scored scan module wasn't complete. It's never a pass.

**Planned**
: Designed, but not built.

**Preview**
: A constrained path is present and usable from the public repository. It may use demo data or external evidence and it isn't a general-availability or live-recovery claim.

**Plug-in**
: A small add-on that lets a backup product take part in a drill. It runs in a sandbox, so it can't reach production. In development.

**Plug-in pipeline**
: The five-station pipeline used by plug-ins: Ingest, Scan, Forensics, Validate, Recover.

**Recovery confidence score**
: A number from 0 to 100 that sums up how well a drill went. In the preview it combines data, infrastructure, recovery, and security health. The preview portal labels it **DR Confidence**.

**Recovery point objective (RPO)**
: How much recent data you can afford to lose, measured as a length of time. A drill is designed to report how old the restored data is.

**Recovery proof**
: A drill result that a stranger can check: a real restore, measured recovery time and recovery point, checks inside the recovered virtual machine, a signed and anchored evidence bundle, and no simulated stage. No live end-to-end recovery drill has run on real data yet. See [The recovery proof](/azure-resilience-forge/manual/foundations/recovery-proof/). In development.

**Recovery time objective (RTO)**
: How long you can afford to be down. A drill is designed to measure how long recovery takes.

**Recovery Twin**
: A Forge Cell used to restore a workload for recovery or for a recovery rehearsal. It may be persistent or ephemeral.

**Restore provider**
: The part of Forge that restores a recovery point into the Validation Twin in stage 2. The manifest's `source.backupProvider` picks a specific provider and never silently falls through to another kind. The fail-closed framework that chooses and runs a provider, the four Azure Backup providers (virtual machine, managed disk, Azure Files and Blob), the six data-service providers (Azure SQL, Cosmos DB, PostgreSQL and MySQL flexible servers, SQL Server on a VM and AKS), and the three replication providers (an Azure Site Recovery test failover, an optional Azure Local variant of it, and an Azure Migrate test migration) are in the public tree, built and tested offline and not yet validated live. The adapters for hybrid backup are in project source, and live restore acceptance and their public import are incomplete. In development.

**Sample scenario**
: A set of sample data that the control plane loads in demo mode, such as **Default — mixed fleet** or **Ransomware — active incident**. Select one with the portal's **Scenario** picker.

**Scan module**
: One check that stage 4 can run on restored data or the recovered environment, such as Defender for Storage malware scanning. It returns findings together with its coverage. It's a stage module, not a plug-in. In development.

**Scan profile**
: What a drill runs with for each scan module: whether it's on, its mode, whether it's required, and its options. It starts from the defaults of the Forge Cell type, and a JSON file given with `-ScanProfilePath` can override them.

**Stage**
: One script in the PowerShell drill pipeline. There are six. A stage isn't the same as a station. Stage modules run inside a stage.

**Stage module**
: A switchable module that runs inside one stage of the drill pipeline and returns measurements, findings, and coverage. A scan module is a stage module for stage 4. A stage module isn't a plug-in. In development.

**Stand-alone verifier**
: A single PowerShell script that checks an evidence bundle without any Forge code: the file hashes, the signature against a public key that you give it, and the ledger receipt against the ledger's identity certificate. It makes no network call, and a check that it can't make is reported as `not-checked`, which isn't a pass. It's in the public tree as `Test-EvidenceBundleStandalone.ps1`, built and tested offline, and it hasn't checked a receipt from a real ledger. In development.

**Station**
: One of five jobs a plug-in can do in the control plane's pipeline view: Ingest, Scan, Forensics, Validate, and Recover.

**Twin**
: A Forge Cell doing one job. See Recovery Twin, Validation Twin, Forensic Twin, and Analytics Twin.

**Validation Twin**
: An ephemeral Forge Cell used to run validation drills on demand. Scheduled drills are planned.

**Validation drill**
: A rehearsal of a recovery. It deploys an isolated environment, restores data, scans it, runs smoke tests, scores the outcome, and cleans up.

**WebSocket event hub**
: Control-plane event stream exposed at `/ws/events` for real-time portal and agent updates.

## Status labels

| Label | Meaning |
| --- | --- |
| Preview | A documented path is usable from the public repository, with the stated limits; it is not generally available |
| In development | The implementation is in project source, but the public path, evidence, or end-to-end validation is incomplete |
| Planned | Designed, but not built |
| Future | An idea on the roadmap |

## Names you'll see in the preview portal

The preview operations portal still uses some older labels. The documentation uses the names in the second column.

| In the portal | In the documentation |
| --- | --- |
| CELL | Forge Cell |
| Forensic CELL | Forensic Twin |
| Analytics CELL | Analytics Twin |
| DR Confidence | recovery confidence score |
| Plugins, Plugin Health | plug-ins, plug-in health |

## Related

- [What is Forge?](/azure-resilience-forge/manual/foundations/what-is-forge/)
- [Why use Forge](/azure-resilience-forge/manual/foundations/why-forge/)
- [Forge cells and twins](/azure-resilience-forge/manual/foundations/forge-cells-and-twins/)
- [Architecture center](/azure-resilience-forge/architecture/)
- [Data model reference](/azure-resilience-forge/architecture/reference/data-model/)
