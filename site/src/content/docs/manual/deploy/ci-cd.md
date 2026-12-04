---
title: CI/CD
description: Preview Forge CI/CD patterns with OIDC, what-if before apply, environment approvals, and validation gates.
sidebar:
  order: 4
---

:::note[Current scope]
The public repository validates code, scripts, documentation, and publication content in GitHub Actions. Azure deployment remains an operator-driven step through the preview-before-apply installer; no public workflow signs in to or changes an Azure environment.
:::

![Public validation and downstream Azure deployment flow, showing public CI stopping before a separate operator lane previews, reviews, applies, and verifies changes](../../../../assets/diagrams/deployment-ci-cd.svg)

_Figure: Public CI validates the repository and stops. A separate operator or downstream path must preview, review, apply, and verify independently._

## Current pull request checks

| Workflow | Trigger and scope | Validation performed |
| --- | --- | --- |
| `Content Gate` | Every pull request, pushes to `main`, and manual dispatch | Runs the content-gate Pester suite, rejects private data and disallowed artifacts, then scans full Git history with gitleaks. |
| `CI - .NET` | Every pull request; relevant pushes to `main`; manual dispatch | Restores and builds the `.NET` solution with warnings as errors, runs tests and coverage, and builds the Linux container image without pushing it. It also verifies that the image carries the third-party notices. |
| `CI - PowerShell` | Every pull request; PowerShell/test/workflow pushes; manual dispatch | Runs PSScriptAnalyzer at error severity, then the unit suite in four shards. `scripts/Invoke-UnitTestSuite.ps1` deals the folders of `tests/unit` to the shards by planned run time, and each shard makes one `Invoke-Pester` call for each of its folders and uploads its test results, kept for 14 days. A last job, `PSScriptAnalyzer and Pester`, always runs and fails unless the analyzer and every shard succeeded. It is the job that the required check of the same name stands for. |
| `CI - Bicep` | Every pull request, pushes to `main`, and manual dispatch | Installs a pinned Bicep CLI (the version and the SHA-256 of the download are fixed in the workflow, and a download that doesn't match fails the job), then runs `bicep lint` and `bicep build` on every tracked `.bicep` file. An error fails the check; a warning is shown and doesn't. |
| `Site` | Every pull request; site/workflow pushes; manual dispatch | Installs locked Node dependencies, runs Astro's check, builds all 52 pages, and validates internal links. When `SITE_PUBLISH` is enabled, non-PR runs also deploy GitHub Pages. |

All five workflows cancel stale runs for the same ref. The .NET, PowerShell, Bicep, and Site workflows intentionally run on every pull request, whatever files it changes, so required checks do not disappear from unrelated pull requests. The Bicep workflow also runs on every push to `main`, while the .NET, PowerShell, and Site workflows filter pushes by path.

## Local release gates

Run the same validation boundaries before opening or merging an import pull request:

```powershell
./scripts/Test-ContentGate.ps1
./scripts/Invoke-UnitTestSuite.ps1

dotnet restore AzureResilienceForge.slnx
dotnet build AzureResilienceForge.slnx --configuration Release --warnaserror
dotnet test AzureResilienceForge.slnx --no-build --configuration Release

docker build --file src/control-plane/Dockerfile --tag forge-control-plane:local src/control-plane/
npm --prefix site ci
npm --prefix site run check
npm --prefix site run build
```

`Invoke-UnitTestSuite.ps1` runs all of `tests/unit` in one process, with one `Invoke-Pester` call for each folder, as each CI shard does for its own folders. Add `-Include 'scan*'` to run part of the suite, or `-ShardCount 4 -ShardIndex 2` to run one shard as CI deals it; `-ListOnly` prints the deal without running a test.

The `CI - Bicep` workflow runs `bicep lint` and `bicep build --stdout` on each file that `git ls-files '*.bicep'` lists. To check your own Bicep changes the same way, install the Bicep CLI version that `.github/workflows/ci-bicep.yml` pins and run those two commands on the files that you changed.

For an actual Azure change, use `Deploy-ControlPlane.ps1` without `-Apply` first. The script runs Bicep lint, validates parameter handling, and executes the resource-group `what-if`. Add `-Apply` only after reviewing that preview.

## Adding an Azure deployment workflow

The public repository intentionally does not include environment credentials or an Azure deployment workflow. A downstream deployment should use OpenID Connect rather than a client secret:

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

Create a separate federated identity and GitHub Environment for each environment. Scope its subscription or resource-group role assignments to the deployment operation, including only the extra role-assignment permission required by the templates.

A safe downstream promotion model is:

| Environment | Trigger | Approval |
| --- | --- | --- |
| Dev | Manual dispatch or a protected merge | None, or the team standard |
| Staging | After the dev deployment and checks | One approver |
| Production-like | Explicit manual dispatch after staging evidence | The organization's required reviewers |

Keep the preview as a separate step, publish its output as review evidence, and require an environment decision before the apply step. Never commit generated subscription, tenant, application, registry, hostname, or network values to the repository.

## Related

- [Deployment guide](/azure-resilience-forge/manual/deploy/deployment-guide/)
- [Upgrade](/azure-resilience-forge/manual/deploy/upgrade/)
- [Prerequisites](/azure-resilience-forge/manual/get-started/prerequisites/)
