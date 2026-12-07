---
title: Hybrid connect
description: Operate the offline-tested hybrid discovery, reviewed installation, package, restore, ingest and egress surfaces.
sidebar:
  order: 6
  badge:
    text: In development
    variant: caution
---

:::caution[Validation status]
The hybrid-connect source, tests and synthetic fixtures are **built and tested offline, not yet validated live**. No live host install, MARS or MABS restore, package token, Arc gateway onboarding, Bicep deployment or end-to-end drill has run.
:::

## Discovery

`Get-ForgeHostDiscovery.ps1` and the `connect-discovery` module are read-only. Their host and file checks do not change the machine. The Azure half uses GET and Resource Graph through the shared Azure wrappers, and is built and tested offline, not yet validated live.

## Recommendation

Recommendation is a partner-neutral Tier A decision path. It produces ordered steps for Arc, Arc Gateway, connectivity, MARS, MABS, File Sync or Storage Mover, and it keeps Arc-enabled SCVMM onboarding and Arc SQL outside the supported Tier A on-ramp. The recommendation code is built and tested offline, not yet validated live.

## Reviewed installation

Preview an installation with:

```powershell
./src/scripts/Install-ForgeConnect.ps1 -PlanPath <file> -WhatIf
```

`-ApprovedPlanSha256` is required before apply. `-VerifyOnly` checks without making a change. The installer is an explicit operator tool: it is not a stage module and no plan or test runs it automatically. The public release has no legacy Tier AB path, and the installer is built and tested offline, not yet validated live.

## Package

`ConnectPackage.psm1` accepts an exact closed list of 15 source members. It copies those members byte for byte, records each byte count and SHA-256, and keeps a Key Vault token reference rather than a credential value in the package. Generated output contains 18 files, package expiry is 1 to 72 hours, and the package bytes are checked for credential shapes. There is no signing or live-token claim; the package is built and tested offline, not yet validated live.

## Restore

`mars-restore` and the optional `mabs-restore` provider are off in every Forge Cell type. A real MARS drill preflight may perform exactly one host-side Azure VM Run Command `Check`; a plan never does. Plans permit only GET and the three named query POSTs: Resource Graph, Log Analytics and `findRestorableTimeRanges`. Those query POSTs are reads; a Run Command POST executes code on the configured guest. MABS remains unavailable unless a documented scripted restore exists. The provider code is built and tested offline, not yet validated live.

## Ingest and egress

The public modules read Storage Mover and File Sync health, return `ingest.lag`, and use dated westus reference rates. A rate from another cloud or an internet provider is never guessed: the estimator returns `unavailable(rate-missing)` when it has no committed rate. Source modules, retained tests and synthetic fixtures are present and are built and tested offline, not yet validated live.

## Safety boundary

No live host installation, MARS or MABS restore, package-token creation, Arc gateway onboarding, Bicep deployment or end-to-end drill occurred. The public test suite uses fakes and synthetic inputs, so its pass evidence is **built and tested offline, not yet validated live**. Package signing, live identity/RBAC tooling, API recordings and live drivers are not part of this surface.
