# Contributing

Thanks for helping build Azure Resilience Forge.

## Before you start

- Read the [content policy](docs/content-policy.md). It defines what must never be committed, because this repository will become public, history included.
- Open an issue to discuss significant changes before you start work.

## Development workflow

1. Create a branch from `main`: `feat/<short-name>`, `fix/<short-name>`, or `docs/<short-name>`.
2. Make focused changes, with tests.
3. Run the local checks.
4. Open a pull request using the template. Squash merge is preferred.

## Local checks

| Check | Command |
|---|---|
| Content gate | `./scripts/Test-ContentGate.ps1` (no output means clean) |
| PowerShell analysis | `Invoke-ScriptAnalyzer -Path . -Recurse -Severity Error` |
| Pester tests | `./scripts/Invoke-UnitTestSuite.ps1` runs `tests/unit` as CI does (one process, one Invoke-Pester call for each folder; `-Include 'scan*'` runs part of it). `Invoke-Pester -Path ./tests/unit/<folder>` runs one folder |
| Third-party notices | `dotnet restore AzureResilienceForge.slnx`, then `./scripts/Update-ThirdPartyNotices.ps1`. Run it after you add or update a dependency; it updates `THIRD-PARTY-NOTICES.md` and the container image's `src/control-plane/THIRD-PARTY-NOTICES.md`. `-Check` only verifies |
| .NET build | `dotnet build AzureResilienceForge.slnx -c Release -warnaserror` |
| .NET tests | `dotnet test AzureResilienceForge.slnx -c Release` |
| Bicep lint and build | With the Bicep CLI version that `.github/workflows/ci-bicep.yml` pins, run `bicep lint <file>` and `bicep build <file> --stdout` for each file that `git ls-files '*.bicep'` lists. The `CI - Bicep` workflow fails on an error and not on a warning |

To check your own environment-specific values locally (for example, your subscription IDs), list them one per line in `.content-gate/local-denylist.txt`. Git ignores that file.

## Commit messages

Use [Conventional Commits](https://www.conventionalcommits.org/), for example `feat(drills): measure recovery time`, `fix(bicep): pin VM image`, or `docs(site): add quick start`.

## Contribution terms

By submitting a contribution you agree that it is licensed under the project's [MIT License](LICENSE) and that you have the right to submit it. There is no contributor license agreement. Everyone taking part follows the [Code of Conduct](CODE_OF_CONDUCT.md).

## How review works

The project has one maintainer, who reviews every pull request and is the only person who can approve and merge one. Review is best effort, and small, focused pull requests that follow the template are reviewed fastest. A change must pass every required check before it can be merged.

To contribute, fork the repository, create a branch, make your change, run the local checks above, and open a pull request against `main`. Workflow runs for a pull request from a fork start only after the maintainer approves them.

## Coding standards

- **Bicep:** `@description` on every parameter, `@secure()` on secrets, and no hardcoded names, locations, or SKUs.
- **PowerShell:** PowerShell 7.2 or later, `$ErrorActionPreference = 'Stop'`, zero PSScriptAnalyzer errors, and no empty `catch` blocks.
- **.NET:** async I/O throughout, structured logging, and no secrets in configuration files.
- **Security:** managed identities and OpenID Connect (OIDC) federation; never commit credentials.
