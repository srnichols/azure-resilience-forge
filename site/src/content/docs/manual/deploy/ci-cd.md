---
title: CI/CD
description: Preview Forge CI/CD patterns with OIDC, what-if before apply, environment approvals, and validation gates.
sidebar:
  order: 4
---

:::caution[Preview]
This procedure hasn't been validated end to end yet. Commands and parameters may change before the first release.
:::

Forge CI/CD is designed around GitHub Actions, Azure workload identity federation, Bicep validation, `what-if` before apply, and environment approvals. The public guidance focuses on patterns you can adapt in your own repository.

## Pipeline goals

| Goal | Pattern |
| --- | --- |
| Avoid stored Azure credentials | Use OpenID Connect (OIDC) workload identity federation. |
| Catch template errors early | Run `az bicep lint` and `az bicep build` on pull requests. |
| Review infrastructure changes | Run `az deployment ... what-if` before deployment. |
| Promote safely | Deploy dev automatically, then require approvals for staging and production-like environments. |
| Keep validation focused | Trigger pipelines by path so Bicep, PowerShell, .NET, and Sentinel checks run only when relevant. |

## Suggested pull request checks

| Area | Checks |
| --- | --- |
| Bicep | Lint, build, and optional dev `what-if`. |
| PowerShell | PSScriptAnalyzer and Pester. |
| .NET control plane | Restore, build, test, and container build when project files exist. |
| Microsoft Sentinel content | Schema checks, JSON validation, and Kusto Query Language (KQL) sanity checks. |

These checks are in development in the source material. Treat them as starting points and adapt them to your branch protection model.

## Configure OIDC

Create one Microsoft Entra app registration per environment or a carefully scoped shared registration. Add a federated credential for the GitHub environment.

```powershell
az ad app create --display-name forge-deploy-dev

az ad app federated-credential create `
  --id <app-object-id> `
  --parameters '{
    "name": "github-dev",
    "issuer": "https://token.actions.githubusercontent.com",
    "subject": "repo:contoso/azure-resilience-forge:environment:dev",
    "audiences": ["api://AzureADTokenExchange"]
  }'
```

Grant only the roles required for deployment, such as Contributor plus a role that can create role assignments when your templates need them.

## GitHub Actions login pattern

```yaml
permissions:
  id-token: write
  contents: read

steps:
  - uses: actions/checkout@v4
  - uses: azure/login@v2
    with:
      client-id: ${{ secrets.AZURE_CLIENT_ID }}
      tenant-id: ${{ secrets.AZURE_TENANT_ID }}
      subscription-id: ${{ secrets.AZURE_SUBSCRIPTION_ID }}
```

Do not use client secrets for deployment pipelines.

## What-if before apply

```yaml
- name: Preview infrastructure
  run: |
    az deployment sub what-if \
      --location eastus2 \
      --template-file infra/main.bicep \
      --parameters infra/main.parameters.json
```

Only run the apply step after the preview is reviewed or gated by your environment policy.

## Promotion model

| Environment | Trigger | Approval |
| --- | --- | --- |
| Dev | Merge to main or manual dispatch | None |
| Staging | Successful dev deployment or manual dispatch | One approver |
| Production-like | Successful staging deployment or manual dispatch | Two approvers or your organization's standard gate |

Each environment should use its own Azure subscription or resource group scope, GitHub environment, federated credential, and secret set.

## Azure Developer CLI

`azd` can provide the developer path for provisioning and deploying a complete environment. The intended pattern is:

1. Define services and infrastructure in `azure.yaml`.
2. Use pre-provision hooks for quota and parameter validation.
3. Run `azd provision` or `azd up` in dev.
4. Keep staging and production-like deployment controlled by CI/CD approvals.

## Related

- [Deployment guide](/azure-resilience-forge/manual/deploy/deployment-guide/)
- [Upgrade](/azure-resilience-forge/manual/deploy/upgrade/)
- [Prerequisites](/azure-resilience-forge/manual/get-started/prerequisites/)
