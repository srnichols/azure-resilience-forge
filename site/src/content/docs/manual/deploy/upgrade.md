---
title: Upgrade
description: Preview safe upgrade practices for Forge templates, scripts, cells, and operational maintenance.
sidebar:
  order: 3
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

Forge upgrades should be treated like infrastructure changes: review the difference, preview with `what-if`, test in non-production, and only then apply to production-like cells.

:::tip[Decision rule]
A successful command is not a completed validation. Promote only after the intended resources, health checks, and environment-specific drill evidence are reviewed; otherwise return to the last known-good template and parameters.
:::

![Forge upgrade flow from target review, local validation, and what-if through stop, apply, promote, or previewed code rollback decisions](../../../../assets/diagrams/upgrade-rollback-flow.svg)

_Figure: The intended upgrade flow stops on unexpected destructive change and uses a previewed code rollback when environment checks are unacceptable. It is guidance, not evidence that an upgrade or rollback completed._

## Upgrade principles

| Principle | Practice |
| --- | --- |
| Start with evidence | Read release notes, changed templates, and parameter changes before applying. |
| Preview first | Run `what-if` and stop on unexpected deletes. |
| Promote gradually | Test dev, then staging, then production-like cells. |
| Preserve evidence | Keep drill reports, manifests, and Sentinel exports before major changes. |
| Roll back through code | Reapply a known-good template version instead of editing resources manually. |

## 1. Review the target version

Check the repository release notes or changelog for:

- Bicep parameter changes.
- Module name or output changes.
- Sentinel schema changes.
- PowerShell script changes.
- Plug-in contract changes.
- Breaking changes that require manual migration.

## 2. Validate templates locally

```powershell
az bicep lint --file src/bicep/foundation/cell-core/main.bicep
az bicep build --file src/bicep/foundation/cell-core/main.bicep
```

If PowerShell scripts changed, run the relevant analyzer and tests when available:

```powershell
Invoke-ScriptAnalyzer -Path .\src\scripts -Recurse -Severity Error
Invoke-Pester -Path .\tests -Output Detailed
```

## 3. Preview the target cell

```powershell
az deployment sub what-if `
  --location eastus2 `
  --template-file src/bicep/foundation/cell-core/main.bicep `
  --parameters .\my-deployment.parameters.json
```

Use this review table:

| Finding | Action |
| --- | --- |
| New resource | Confirm it is expected for the new version. |
| Modified resource | Confirm the changed property is documented. |
| Deleted resource | Stop unless deletion is explicitly part of the upgrade. |
| Replacement | Treat as a potential outage and plan a maintenance window. |

## 4. Apply to dev or staging

```powershell
az deployment sub create `
  --location eastus2 `
  --template-file src/bicep/foundation/cell-core/main.bicep `
  --parameters .\my-deployment.parameters.json `
  --name forge-upgrade-dev-001
```

Run smoke tests and a validation drill before promoting the same change.

## 5. Rotate secrets and certificates

Forge should prefer managed identities. When secrets or certificates exist, keep them in Azure Key Vault and rotate them on a schedule.

```powershell
az keyvault secret list `
  --vault-name kv-forge-dev-eastus2 `
  --query "[].{name:name, expires:attributes.expires}" `
  --output table
```

Do not store rotated values in source control or parameter files.

## 6. Roll back if needed

Rollback means redeploying the last known-good template and parameters:

```powershell
az deployment sub create `
  --location eastus2 `
  --template-file src/bicep/foundation/cell-core/main.bicep `
  --parameters .\known-good.parameters.json `
  --name forge-rollback-dev-001
```

If you use Deployment Stacks, update the existing stack with the known-good template. The stack will reconcile managed resources back to that declared state.

## Related

- [Deployment guide](/azure-resilience-forge/manual/deploy/deployment-guide/)
- [Deployment Stacks](/azure-resilience-forge/manual/deploy/deployment-stacks/)
- [CI/CD](/azure-resilience-forge/manual/deploy/ci-cd/)
