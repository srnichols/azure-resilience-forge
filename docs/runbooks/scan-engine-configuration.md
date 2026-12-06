# Scan Catalog and Profile Operator Guide

> **Audience:** operators and integrators evaluating the control plane's scan catalog, profile-resolution, and drill-coverage surfaces.
> **Status:** public preview. The catalog and read-only control-plane interfaces are implemented. The PowerShell scan profile resolver, scan orchestrator and plan script, and the scripts of four core-security scan modules, are in the repository, built and tested offline and not yet validated live. The other twelve scan modules have no script yet. The drill driver and live Azure scan evidence are not part of this release.

## Public Release Boundary

This repository ships the following scan surfaces:

- 16 JSON scan-module descriptors in [`src/manifests/catalog/scan-engines`](../../src/manifests/catalog/scan-engines/)
- Three JSON schemas for descriptor, module-entry, and partial manifest validation in [`src/manifests/schema`](../../src/manifests/schema/)
- A generated copy of the descriptor catalog under `src/control-plane/src/Forge.ControlPlane/Catalog/scan-engines`
- Profile and descriptor fixtures under `tests/scan` and `tests/scan-parity`
- Read-only MCP and GraphQL catalog/profile/coverage surfaces
- Portal views for profile selection and demo drill coverage
- The PowerShell scan profile resolver, the scan orchestrator and the plan script `Get-ScanPlan.ps1` in [`src/scripts/dr-pipeline`](../../src/scripts/dr-pipeline/), built and tested offline and not yet validated live
- The scripts of four scan modules (`backup-threat-verdict`, `defender-posture`, `defender-storage-scan` and `defender-ti`) in [`src/scripts/dr-pipeline/scan-engines`](../../src/scripts/dr-pipeline/scan-engines/), with the query libraries that they use. They are built and tested offline against hand-written replies and not yet validated live

It does not ship the drill driver, scripts for the other twelve scan modules, partner scan implementations, live Azure RBAC grant scripts, or acceptance evidence from an operational customer environment.

## Descriptor Status

The catalog distinguishes intent from executable evidence.

| Status | Meaning |
| --- | --- |
| `available` | The descriptor names an implementation and is treated as available by the control plane. This does not prove a current tenant has the required identity, network access, or service configuration. |
| `in-development` | The descriptor names a planned implementation script, but live prerequisites and execution are not proven by the control plane. |
| `planned` | The descriptor has no implementation script. An enabled entry reports `not-implemented`. |

The control-plane `willRun` field is deliberately narrow. It is `true` only when the module is enabled and its descriptor names an implementation. It does not inspect the file system, call Azure, or prove that live prerequisites are met.

## Inspect the Catalog

The control plane exposes the same catalog over the portal, MCP, and GraphQL.

| MCP tool | GraphQL field | Result |
| --- | --- | --- |
| `scan_module_list` | `scanModules` | One ordered, paged list of descriptors. Filters include priority, class, and status. |
| `scan_module_get` | `scanModule` | One descriptor, including prerequisites, options schema, identity roles, egress, and billing metadata. |
| `scan_profile_resolve` | `scanProfile` | One resolved entry per module for a CELL type, with optional manifest overrides. |
| `dr_scan_coverage` | `drScanCoverage` | Coverage from a succeeded drill operation, or an explicit no-coverage response. |

All four MCP tools are read-only. They require `operator`, `platform.admin`, or `Forge.Automation`. Demo-mode drill coverage is sample data and must not be presented as a measured recovery result.

## Resolve a Profile

A profile is a JSON object whose keys are scan-module IDs. Unknown scan keys are rejected, while unrelated `spec.modules` keys pass through with no scan meaning.

```json
{
  "defender-storage-scan": {
    "enabled": true,
    "mode": "advisory",
    "required": false,
    "options": {
      "maxScanGb": 100
    }
  },
  "defender-ti": {
    "enabled": false
  }
}
```

Resolution starts from the CELL-type defaults in each descriptor, then applies the supplied entries. The supported cell types are:

- `validation-twin`
- `recovery-twin-ephemeral`
- `recovery-twin-persistent`
- `forensic`
- `analytics`

The validator enforces these rules:

- `enabled` must be a Boolean.
- `mode` must be `gate` or `advisory`.
- `required: true` requires `mode: gate`.
- `classification` and `ai-triage` modules are advisory only.
- Option names and values must match the descriptor's JSON schema.
- Every error is returned together in one validation response.

## Read Coverage Correctly

A drill coverage result distinguishes these states:

| State | Meaning |
| --- | --- |
| `complete` | The module inspected everything in its declared scope. |
| `partial` | It inspected only part of scope; inspect `scope`, `fraction`, and `reason`. |
| `skipped` | It did not run, commonly because the profile disabled it. |
| `unavailable` | It could not run. The reason identifies the failed prerequisite or engine condition. |
| `not-applicable` | There was nothing in scope for that module. |

`partial`, `skipped`, and `unavailable` are not substitutes for a clean recovery verdict. Do not infer malware safety, successful recovery, or live prerequisite compliance from catalog availability alone.

## Portal Workflow

1. Open **Manifest Designer** and select a CELL type.
2. Review each module's enabled, mode, required, source, and `willRun` values.
3. Change only the entries needed for the evaluation profile.
4. Copy the generated `spec.modules` snippet into the manifest. The panel does not write the manifest.
5. Validate the complete manifest through the normal manifest operation before publishing it.
6. In demo mode, treat DR Reports coverage as seeded sample data.

See the public [operations portal guide](../../site/src/content/docs/manual/operate/operations-portal.md) and [MCP guide](../../site/src/content/docs/manual/extend/mcp-and-agents.md).

## Keep the Catalog Copy in Sync

[`src/manifests/catalog/scan-engines`](../../src/manifests/catalog/scan-engines/) is the source of truth. The control-plane copy is generated and must never be edited by hand.

```powershell
./scripts/Sync-ScanCatalog.ps1
./scripts/Sync-ScanCatalog.ps1 -Check
```

After any descriptor change, run the sync command, review the generated copy, and run:

```powershell
Invoke-Pester -Path ./tests/unit/scan-catalog/SyncScanCatalog.Tests.ps1 -Output Detailed
dotnet test AzureResilienceForge.slnx --configuration Release
```

The application fails startup when a copied descriptor cannot be read, and the tests fail when the generated copy drifts.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| Unknown module | Compare the profile key with the descriptor file name and the catalog list response. |
| `required` validation error | Set `required: false` for an advisory module or change `mode` to `gate`. |
| Advisory-only class error | Use `mode: advisory` and `required: false` for `classification` or `ai-triage`. |
| `not-implemented` | The descriptor is planned and does not name an implementation, or `Get-ScanPlan.ps1` found no script for the module. The twelve planned scan modules have no script in this repository yet. Enabling one does not create an executable scan. |
| A module is skipped or reports an error in a plan that was made without a `-SubscriptionId` | A plan made without a real `-SubscriptionId` is offline (the default of `Get-ScanPlan.ps1` is an empty value; the all-zero GUID and a value that isn't a GUID count as well): it sends nothing to Azure, so a module that needs a read reports what it reports on a machine with no signed-in Azure CLI, and the table says that the plan is offline. Give the id of a real subscription and the group names that the module reads, and sign in with the Azure CLI, to let its preflight make allowed GET and read-query POST calls. A plan never sends a guest command. |
| `willRun: true` but a real drill cannot run | `willRun` does not validate runtime files, identity, network, or service configuration. |
| No scan coverage | The succeeded operation may not contain scan evidence. Demo operation IDs do not represent real scans. |
| Catalog copy drift | Run `Sync-ScanCatalog.ps1`, then verify with `-Check`. |
