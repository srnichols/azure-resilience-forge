---
title: Third-party licenses
description: Which license the charts library in the Forge portal is used under, who needs a paid license, and how to upgrade and record it.
sidebar:
  order: 5
---

Almost everything Forge is built from asks nothing of you. The charts library is the exception. It's free for some organizations and paid for others, so someone has to decide which applies to you. This page explains that decision and how to act on it from the portal.

:::note[Not legal advice]
This page summarizes the terms that ApexCharts publishes at [apexcharts.com/license](https://apexcharts.com/license/), as read on 20 October 2026. ApexCharts can change its terms, and its license text is what applies. If you aren't sure which license you need, ask your legal team or ApexCharts.
:::

## The short version

- The portal draws its charts with **ApexCharts.js 5.3.6**, which comes inside the MIT-licensed `Blazor-ApexCharts` package.
- ApexCharts.js has two licenses. The **Community License** is free for organizations that, together with their parent company, affiliates and any entity under common control, are under $2 million USD in annual revenue, operating budget, funding or equivalent financial resources (non-profits and schools included), and for individuals using it for a qualifying purpose. At or above that threshold, ApexCharts requires a **paid license**.
- If you qualify for the free license, there's nothing to buy. Keep ApexCharts' copyright and license notices intact, and move to a paid license if you grow past the limit.
- If you don't, the portal's **Licenses** page shows you where to buy a license and how to record it.
- Forge doesn't check or enforce any of this. The ApexCharts.js version it bundles has no license key to enter. Forge records the license you say you hold, so your administrators and auditors can see it.

## Which license do I need?

| Your situation | License | What to do |
| --- | --- | --- |
| You qualify for the free license: your organization, its parent company, affiliates, and entities under common control are all under $2 million USD (non-profits and schools count their operating budget), or you're an individual using ApexCharts for a qualifying purpose | Community (free) | Nothing to buy. It's the default. Keep ApexCharts' notices intact, and move to a paid license if you grow past the limit. |
| You're at or above $2 million USD, counting your parent company, affiliates, and any entity under common control. Non-profits and schools above it are included | Commercial (paid) | Buy a Commercial license from ApexCharts, then record it. |
| You ship Forge inside a product or platform that other people use or configure | OEM / Redistribution (paid) | Ask ApexCharts whether this license applies to you. If it does, buy it, then record it. |

## Upgrade from the portal

![The Licenses page in the operations portal, showing the free Community License, a short guide to which license applies, and buttons to upgrade or read the license terms](../../../../assets/screenshots/portal-licenses.png)

_Figure: The Licenses page with the default free license recorded._

1. Sign in with the `platform.admin` role. See [Sign-in and roles](/azure-resilience-forge/manual/operate/operations-portal/#sign-in-and-roles).
2. In the navigation, open **System**, then **Licenses**.
3. Select **Upgrade your license**. ApexCharts' plans and prices open in a new tab.
4. Buy the license from ApexCharts.
5. [Record the license](#record-the-license-you-hold) in Forge.

Select **Read the license terms** at any time to open ApexCharts' side-by-side description of the Community, Commercial, and OEM licenses.

## Record the license you hold

Forge can't activate a license for you, because there's no key to enter. Recording is for you: it makes the license you hold visible to your administrators and auditors, and it stops the page offering an upgrade you've already made.

Set `Forge__Licensing__ChartsEdition` on the control plane app to one of these values, then redeploy:

| Value | Meaning |
| --- | --- |
| `Community` | The free Community License. This is the default. |
| `Commercial` | You hold a paid ApexCharts Commercial license. |
| `Oem` | You hold a paid ApexCharts OEM / Redistribution license. |

Choose the way that matches how you deploy:

- **Bicep (recommended).** Set the `chartsLicenseEdition` parameter of `control-plane.bicep` in your `.bicepparam` file:

  ```bicep
  param chartsLicenseEdition = 'Commercial'
  ```

- **Azure CLI, for a quick change to a running app.** A later deployment from the Bicep template sets the value again from its parameter, so set the parameter as well.

  ```powershell
  az containerapp update --name <app-name> --resource-group <resource-group> --set-env-vars Forge__Licensing__ChartsEdition=Commercial
  ```

- **Local runs.** Set `Forge:Licensing:ChartsEdition` in `appsettings.Development.json`, or set the environment variable.

The value isn't case-sensitive. A value that isn't one of the three stops the app at startup with a message that names the setting, so a typo can't leave the page showing something you didn't mean.

After the app restarts, the Licenses page shows the paid license and no longer offers the upgrade.

## Other components

Everything else Forge is built from has its own license. [`THIRD-PARTY-NOTICES.md`](https://github.com/srnichols/azure-resilience-forge/blob/main/THIRD-PARTY-NOTICES.md) in the repository lists every .NET and npm package that the control plane and this website are built from, with its license. It also points out the few that deserve a closer look:

- **The GraphQL IDE (Nitro)** is under the ChilliCream License 1.0, a custom license rather than a standard open-source one. It lets you use, copy, and distribute the software if you keep its notices and give anyone who gets a copy its terms.
- **The Azure architecture icons** in the diagrams are Microsoft's. They're used under [Microsoft's icon terms](https://learn.microsoft.com/azure/architecture/icons/) for architectural diagrams, training materials, and documentation.
- **Two website build tools**, `sharp` (through its libvips image library) and `lightningcss`, have copyleft licenses. They run on the build machine, and none of their code is in the published pages.

The files are generated from the packages the repository restores: the repository-wide `THIRD-PARTY-NOTICES.md`, and the container image's copy at `src/control-plane/THIRD-PARTY-NOTICES.md`, which the app publishes at `/app/THIRD-PARTY-NOTICES.md` and which also reproduces the full text of every license the packages use. After you add or update a dependency, run `dotnet restore AzureResilienceForge.slnx` and then `./scripts/Update-ThirdPartyNotices.ps1`, and commit the result. One run updates both files.

## For contributors: keeping this page accurate

ApexCharts.js 4.x was MIT. Version 5.x and later are dual-licensed. So an update to `Blazor-ApexCharts` can change what this page needs to say, even when nothing else changes.

`ChartsLicenseTests` fails when the pinned `Blazor-ApexCharts` version, or the ApexCharts.js version inside it, differs from the one the summary was written for. When it fails:

1. Read the current terms at [apexcharts.com/license](https://apexcharts.com/license/).
2. Update `Licensing/ChartsLicense.cs` in the control plane: the two versions and the date the terms were checked.
3. Update this page, and the comment above the pin in `Directory.Packages.props`.
