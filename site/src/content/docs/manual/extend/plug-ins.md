---
title: Plug-ins
description: Extend Forge with sandboxed backup platform plug-ins that participate in ingest, scan, forensics, validate, and recover stations.
sidebar:
  order: 1
  badge:
    text: In development
    variant: caution
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

Forge plug-ins let backup platforms and supporting tools participate in validation and recovery workflows without changing the Forge Cell foundation. The plug-in contract is **in development**. Vendor adapters are prototypes or stubs, and the certification process is planned.

:::note[What has run on real Azure]
A stand-in reference plug-in, which isn't a backup product and returns sample data, was signed, installed in the sandbox, and uninstalled on real Azure in a test subscription. Its container app reported a healthy revision while it was installed. An earlier attempt found defects and didn't get past the install. The defects were fixed, and a later attempt on the fixed code completed. The run involved no backup platform and no real backup data.
:::

Use plug-ins when you need a backup platform to mount restore data, scan it, provide forensic evidence, validate workloads, or support recovery cutover.

## The five stations

| Station | Input | Output | Required |
| --- | --- | --- | --- |
| Ingest | Backup snapshot reference | Mounted or copied data in the cell | Yes |
| Scan | Mounted data | Threat scan results and malware indicators | Yes |
| Forensics | Scan results and mounted data | Evidence package and indicators | Optional |
| Validate | Restored workloads | Smoke test results and RTO/RPO measurements | Yes |
| Recover | Validated workloads | Recovery confirmation or cutover status | Yes |

Use station names exactly: Ingest, Scan, Forensics, Validate, Recover.

## Architecture

Forge uses a two-layer integration pattern:

| Layer | Runs where | Purpose |
| --- | --- | --- |
| Control plane provider | .NET control plane | Lightweight API orchestration, health checks, provider registration, status |
| Container Apps sandbox | Inside the Forge Cell boundary | Heavy data-plane work such as mounting data, scanning, and recovery operations |

The sandbox isolates plug-in code from production and from other cells. It uses scoped managed identity, resource limits, deny-by-default egress, and audit logging.

## Sandbox controls

| Control | Preview rule |
| --- | --- |
| CPU and memory | 1 vCPU with 2 GiB, or 2 vCPU with 4 GiB. The install script refuses any other pair before it calls Azure |
| Runtime | Linux containers |
| Egress | Deny by default; allow only approved FQDNs |
| Identity | User-assigned managed identity scoped to the cell or sandbox |
| Secrets | Stored in Azure Key Vault; referenced by name |
| Telemetry | Structured logs and health events to Log Analytics. The sandbox workspace keeps data for 90 days by default |
| Audit | Actions logged to `AcfrPluginAudit_CL` |
| Health | `/health` endpoint returns status, dependencies, and metrics |

## Create a plug-in package

1. Define a manifest with the plug-in's identity and version, image, platform version range, resource limits, capabilities, egress allow-list, health contract, and signature method.
2. Implement each station entry point.
3. Add a health endpoint.
4. Emit structured logs that don't include raw backup data.
5. Build a signed container image.
6. Define required Key Vault secret names, not secret values.
7. Add tests for successful and failed station execution.

Minimal manifest shape:

```yaml
id: contoso-backup
version: 0.1.0
displayName: Contoso Backup
description: Mounts Contoso backup data and scans it for threats.
partner:
  name: Contoso
pillar: protect
image:
  registry: contosoregistry.azurecr.io
  repository: plugins/contoso-backup
  tag: "0.1.0"
  digest: "sha256:0000000000000000000000000000000000000000000000000000000000000000"
platform:
  minVersion: ">=0.1.0"
  maxVersion: "<1.0.0"
resources:
  cpu: 1
  memoryGiB: 2
  timeoutMinutes: 15
healthContract: ./health-contract.json
capabilities:
  - backup-mount
  - threat-scan
egressAllowList:
  - destination: api.contoso.example
    port: 443
    protocol: HTTPS
    purpose: Backup platform API
signature:
  method: cosign-key
  verifyScript: ./verify-signature.ps1
```

Every field shown is required. `pillar` is `protect`, `secure`, or `analyze`, and `signature.method` is `cosign-key` or `cosign-keyless`.

## Install and validate

1. Verify the image signature. Stop if verification fails. The install script does this before it deploys anything, and it also requires the image to be pinned by digest.
2. Lint the sandbox Bicep module.
3. Deploy the sandbox to a dedicated resource group.
4. Confirm no resources were added to the cell-core resource group.
5. Run health probes for at least 15 minutes.
6. Verify `AcfrPluginAudit_CL` and `AcfrPluginHealth_CL` receive events.
7. Run a backup mount test with non-production data.
8. Run a validation drill.
9. Uninstall and confirm no orphaned resources remain.

## Monitor plug-ins in the portal

The portal's **Plugins** page lists every plug-in instance with its Forge Cell, vendor, station, health, consecutive failures, resource use, and last health check. Filter by vendor or status to find degraded or failed instances.

![The Plugin Health page listing plug-in instances with their cell, vendor, station, health status, failure count, CPU and memory use, and last health check](../../../../assets/screenshots/portal-plugins.png)

_Figure: Plug-in health, with sample data and fictional vendor names._

## Plug-in catalog

The **Capabilities** pages are the plug-in catalog. **Partners** lists the plug-in publishers registered to supply modules, and **Modules** lists each submitted module with its version, kind, attachment points (such as `onIngest`, `onScan`, or `onRecover`), and review status. An administrator approves or rejects submitted modules before cells can use them.

![The Capability Modules page listing submitted modules with vendor, version, kind, attachment points, review status, and approve and reject actions](../../../../assets/screenshots/portal-capability-modules.png)

_Figure: The module catalog, with fictional vendor names._

The catalog is in development. Approval in the catalog isn't the same as certification, which is planned.

## Certification status

The certification process is **planned**. The intended checks include interface compliance, security review, functional testing, performance testing, and production readiness review. Until that process exists, treat every adapter as preview-only.

Any third-party backup platform could integrate through this contract by publishing an adapter. No partnership, endorsement, or vendor support is implied. Don't assume any vendor-specific feature is available unless the adapter exists and passes your own tests.

## Related

- [Plugin pipeline architecture](/azure-resilience-forge/architecture/platform/plugin-pipeline/)
- [MCP and agents](/azure-resilience-forge/manual/extend/mcp-and-agents/)
- [Sentinel content](/azure-resilience-forge/manual/reference/sentinel-content/)
- [Workload coverage](/azure-resilience-forge/architecture/patterns/workload-coverage/)
