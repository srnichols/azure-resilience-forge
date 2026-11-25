# Third-party notices for the Forge control plane

The Forge control plane (the portal, the GraphQL API and the MCP server) is built from software made by other people and projects. This file lists the packages the app is made of, the license each one is used under, and the text of those licenses. The app publishes this file with itself, so the container image carries it at `/app/THIRD-PARTY-NOTICES.md`. Every component stays under its own license. Nothing here changes that.

This file is an inventory, not legal advice. The `THIRD-PARTY-NOTICES.md` at the root of the repository lists the same packages plus the tools the documentation website is built with. Before the first public release, check this file again and have it reviewed.

## Components with terms to read

Almost everything below uses a permissive license such as MIT or Apache-2.0. Two components deserve a closer look.

### ApexCharts.js, the charts library

The portal draws its charts with ApexCharts.js 5.3.6, which comes inside the `Blazor-ApexCharts` package. The package is MIT-licensed, and that's the license the table below shows for it. ApexCharts.js itself is dual-licensed: free under its Community License for organizations below a revenue and budget limit, and paid above it. The portal's Licenses page (System, then Licenses; administrators only) says which license applies and how to upgrade, and [apexcharts.com/license](https://apexcharts.com/license/) has the current terms. The license file that ships with ApexCharts.js 5.3.6 is reproduced here, because its Community License allows redistribution with attribution:

```text
## 📄 License Options for ApexCharts

ApexCharts is offered under a **dual-license model** to support individuals, startups, and commercial products of all sizes.

---

### 🔓 Community License (Free)

For individuals, non-profits, educators, and small businesses with **less than $2 million USD in annual revenue**.

✅ What’s allowed:

- Personal, educational, or non-profit use
- Commercial use by small orgs (< $2M annual revenue)
- Modifications and redistribution (with attribution)

🚫 Not allowed:

- Use by companies or entities over $2M/year revenue
- Use in competing charting products
- Sublicensing under different terms

➡ By using ApexCharts under this license, you confirm that **you qualify as a Small Organization**.

---

### 💼 Commercial License (Paid)

The Commercial License applies to all paid SKUs (Pro, Premium, and OEM/Embedded).

The **Community License** is available at no cost **only** to organizations with **annual revenue under \$2M USD**.
If your organization earns \$2M USD or more annually, you must purchase one of our paid licenses.

✅ What's included:

- Use in internal tools and commercial applications
- Modifications and app-level distribution
- 12-month subscription with updates & support

🚫 Not allowed:

- Redistribution in toolkits, SDKs, or platforms
- Use by unlicensed developers
- Competing charting products

---

### 🏛 Non-Profit Tiers

Non-Profits are treated like commercial entities:

- Annual operating budget **less than \$2 million USD**
- _Eligible for Community licenses_

or

- Annual operating budget **greater than \$2 million USD**
- _Commerical license with possible discounts for Community, Pro, Premium and OEM products_

---

### 🔄 OEM / Redistribution License (Paid)

Required if you are **embedding ApexCharts into a product or platform used by other people**, such as:

- No-code dashboards
- Developer platforms
- Embedded BI tools
- SDKs

✅ What's included:

- Redistribution rights for 1 application or product
- 12-month subscription with updates & support

✅ OEM **not required** if your app simply renders static charts and users **cannot** configure or interact with them.

---

### ⚠️ License Acceptance

By installing ApexCharts (e.g., via `npm install apexcharts`), you are agreeing to the applicable license based on your usage:

- Community License (if under $2M revenue)
- Commercial License (if over $2M revenue)
- OEM License (if redistributing to third-party users)

---

### 🛠 Need a License or Have Questions?

📧 Contact us at [sales@apexcharts.com](mailto:sales@apexcharts.com)  
📚 Read full license agreements here: [https://apexcharts.com/license](https://apexcharts.com/license)

---

Thank you for supporting ApexCharts! Your licensing helps keep it free and open for individuals and small teams.
```

### Nitro, the GraphQL IDE

The control plane serves the GraphQL IDE, Nitro, in local development and in demo mode. It comes from the `ChilliCream.Nitro.App` package, which `HotChocolate.AspNetCore` depends on. Nitro is under the ChilliCream License 1.0, a custom license rather than a standard open-source one. It lets you use, copy, and distribute the software, on conditions that include keeping its notices and giving anyone who receives a copy the license terms. The full text is under [License texts](#license-texts). The package is part of this container image even when the IDE is switched off.

## What else is in the container image

Besides the packages listed below, the image contains the .NET runtime and ASP.NET Core (MIT) and a Linux base layer. They carry their own notices inside the image. Some of the packages below, for example `Microsoft.Azure.Cosmos` and the OpenTelemetry packages, include a notice file of their own for code they incorporate. `dotnet publish` doesn't copy those files, so they are in the packages on nuget.org and not in this image.

## How this file is made

The summary, the package table, and the license texts are generated by `scripts/Update-ThirdPartyNotices.ps1` in the repository. Everything else is written by hand. After you add or update a dependency, run `dotnet restore AzureResilienceForge.slnx`, then `./scripts/Update-ThirdPartyNotices.ps1`, and commit the result. That brings this file and the repository's file up to date together, and `-Check` fails when either is stale. If a package uses a license that has no text in `scripts/license-texts`, the script stops and says which one to add. A test fails when the bundled ApexCharts.js version changes without the ApexCharts section above being updated.

- **Packages:** every package that the app restores, with the license and copyright from its package metadata. Packages that only the tests or the seed tool use aren't listed.
- **License texts:** the standard text of each license the packages use, once, and then the full text of any license that isn't standard.

## Summary

<!-- BEGIN GENERATED: summary -->
| License | Packages |
| --- | ---: |
| MIT | 119 |
| Apache-2.0 | 13 |
| Custom (see License texts) | 1 |
<!-- END GENERATED: summary -->

## .NET packages

<!-- BEGIN GENERATED: dotnet -->
| Package | Version | License | Copyright |
| --- | --- | --- | --- |
| [`Apache.Arrow`](https://www.nuget.org/packages/Apache.Arrow/22.1.0) | 22.1.0 | Apache-2.0 | Copyright 2016-2025 The Apache Software Foundation |
| [`Azure.Core`](https://www.nuget.org/packages/Azure.Core/1.63.0) | 1.63.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Azure.Extensions.AspNetCore.DataProtection.Blobs`](https://www.nuget.org/packages/Azure.Extensions.AspNetCore.DataProtection.Blobs/1.5.5) | 1.5.5 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Azure.Extensions.AspNetCore.DataProtection.Keys`](https://www.nuget.org/packages/Azure.Extensions.AspNetCore.DataProtection.Keys/1.6.5) | 1.6.5 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Azure.Identity`](https://www.nuget.org/packages/Azure.Identity/1.21.0) | 1.21.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Azure.Monitor.OpenTelemetry.AspNetCore`](https://www.nuget.org/packages/Azure.Monitor.OpenTelemetry.AspNetCore/1.6.0) | 1.6.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Azure.Monitor.OpenTelemetry.Exporter`](https://www.nuget.org/packages/Azure.Monitor.OpenTelemetry.Exporter/1.8.3) | 1.8.3 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Azure.Monitor.Query`](https://www.nuget.org/packages/Azure.Monitor.Query/1.7.1) | 1.7.1 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Azure.ResourceManager`](https://www.nuget.org/packages/Azure.ResourceManager/1.14.0) | 1.14.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Azure.ResourceManager.ContainerRegistry`](https://www.nuget.org/packages/Azure.ResourceManager.ContainerRegistry/1.4.0) | 1.4.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Azure.Security.KeyVault.Certificates`](https://www.nuget.org/packages/Azure.Security.KeyVault.Certificates/4.6.0) | 4.6.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Azure.Security.KeyVault.Keys`](https://www.nuget.org/packages/Azure.Security.KeyVault.Keys/4.10.2) | 4.10.2 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Azure.Security.KeyVault.Secrets`](https://www.nuget.org/packages/Azure.Security.KeyVault.Secrets/4.6.0) | 4.6.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Azure.Storage.Blobs`](https://www.nuget.org/packages/Azure.Storage.Blobs/12.30.1) | 12.30.1 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Azure.Storage.Common`](https://www.nuget.org/packages/Azure.Storage.Common/12.29.0) | 12.29.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Blazor-ApexCharts`](https://www.nuget.org/packages/Blazor-ApexCharts/6.1.0) | 6.1.0 | MIT | Copyright 2022 (c) Joakim Dangården. All rights reserved. |
| [`ChilliCream.Nitro.App`](https://www.nuget.org/packages/ChilliCream.Nitro.App/32.0.2) | 32.0.2 | Custom (see License texts) | - |
| [`GreenDonut`](https://www.nuget.org/packages/GreenDonut/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`GreenDonut.Abstractions`](https://www.nuget.org/packages/GreenDonut.Abstractions/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`GreenDonut.Data`](https://www.nuget.org/packages/GreenDonut.Data/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`GreenDonut.Data.Abstractions`](https://www.nuget.org/packages/GreenDonut.Data.Abstractions/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`GreenDonut.Data.Primitives`](https://www.nuget.org/packages/GreenDonut.Data.Primitives/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate`](https://www.nuget.org/packages/HotChocolate/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Abstractions`](https://www.nuget.org/packages/HotChocolate.Abstractions/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.AspNetCore`](https://www.nuget.org/packages/HotChocolate.AspNetCore/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.AspNetCore.Authorization`](https://www.nuget.org/packages/HotChocolate.AspNetCore.Authorization/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.AspNetCore.Pipeline`](https://www.nuget.org/packages/HotChocolate.AspNetCore.Pipeline/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Authorization`](https://www.nuget.org/packages/HotChocolate.Authorization/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Caching.Memory`](https://www.nuget.org/packages/HotChocolate.Caching.Memory/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.CostAnalysis`](https://www.nuget.org/packages/HotChocolate.CostAnalysis/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.CostAnalysis.Core`](https://www.nuget.org/packages/HotChocolate.CostAnalysis.Core/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Data`](https://www.nuget.org/packages/HotChocolate.Data/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Diagnostics`](https://www.nuget.org/packages/HotChocolate.Diagnostics/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Diagnostics.Core`](https://www.nuget.org/packages/HotChocolate.Diagnostics.Core/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Execution.Abstractions`](https://www.nuget.org/packages/HotChocolate.Execution.Abstractions/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Execution.Configuration.Abstractions`](https://www.nuget.org/packages/HotChocolate.Execution.Configuration.Abstractions/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Execution.Operation.Abstractions`](https://www.nuget.org/packages/HotChocolate.Execution.Operation.Abstractions/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Execution.Pipeline`](https://www.nuget.org/packages/HotChocolate.Execution.Pipeline/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Execution.Projections`](https://www.nuget.org/packages/HotChocolate.Execution.Projections/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Features`](https://www.nuget.org/packages/HotChocolate.Features/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Fusion.Language`](https://www.nuget.org/packages/HotChocolate.Fusion.Language/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Fusion.Utilities`](https://www.nuget.org/packages/HotChocolate.Fusion.Utilities/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Language`](https://www.nuget.org/packages/HotChocolate.Language/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Language.SyntaxTree`](https://www.nuget.org/packages/HotChocolate.Language.SyntaxTree/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Language.Utf8`](https://www.nuget.org/packages/HotChocolate.Language.Utf8/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Language.Utf8.SyntaxTree`](https://www.nuget.org/packages/HotChocolate.Language.Utf8.SyntaxTree/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Language.Visitors`](https://www.nuget.org/packages/HotChocolate.Language.Visitors/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Language.Web`](https://www.nuget.org/packages/HotChocolate.Language.Web/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.PersistedOperations.Abstractions`](https://www.nuget.org/packages/HotChocolate.PersistedOperations.Abstractions/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.PersistedOperations.Pipeline`](https://www.nuget.org/packages/HotChocolate.PersistedOperations.Pipeline/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Primitives`](https://www.nuget.org/packages/HotChocolate.Primitives/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Subscriptions`](https://www.nuget.org/packages/HotChocolate.Subscriptions/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Subscriptions.InMemory`](https://www.nuget.org/packages/HotChocolate.Subscriptions.InMemory/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Text.Json`](https://www.nuget.org/packages/HotChocolate.Text.Json/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Transport.Formatters`](https://www.nuget.org/packages/HotChocolate.Transport.Formatters/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Transport.Sockets`](https://www.nuget.org/packages/HotChocolate.Transport.Sockets/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Types`](https://www.nuget.org/packages/HotChocolate.Types/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Types.Abstractions`](https://www.nuget.org/packages/HotChocolate.Types.Abstractions/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Types.CursorPagination`](https://www.nuget.org/packages/HotChocolate.Types.CursorPagination/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Types.CursorPagination.Extensions`](https://www.nuget.org/packages/HotChocolate.Types.CursorPagination.Extensions/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Types.Errors`](https://www.nuget.org/packages/HotChocolate.Types.Errors/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Types.Mutations`](https://www.nuget.org/packages/HotChocolate.Types.Mutations/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Types.Queries`](https://www.nuget.org/packages/HotChocolate.Types.Queries/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Types.Scalars.Upload`](https://www.nuget.org/packages/HotChocolate.Types.Scalars.Upload/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Utilities`](https://www.nuget.org/packages/HotChocolate.Utilities/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Utilities.Base36`](https://www.nuget.org/packages/HotChocolate.Utilities.Base36/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Utilities.Buffers`](https://www.nuget.org/packages/HotChocolate.Utilities.Buffers/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Utilities.DependencyInjection`](https://www.nuget.org/packages/HotChocolate.Utilities.DependencyInjection/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Utilities.Tasks`](https://www.nuget.org/packages/HotChocolate.Utilities.Tasks/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`HotChocolate.Validation`](https://www.nuget.org/packages/HotChocolate.Validation/16.7.3) | 16.7.3 | MIT | Copyright © 2018 - present ChilliCream Inc. |
| [`Microsoft.AspNetCore.App.Internal.Assets`](https://www.nuget.org/packages/Microsoft.AspNetCore.App.Internal.Assets/10.0.15) | 10.0.15 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.AspNetCore.Authentication.JwtBearer`](https://www.nuget.org/packages/Microsoft.AspNetCore.Authentication.JwtBearer/10.0.0) | 10.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.AspNetCore.Authentication.OpenIdConnect`](https://www.nuget.org/packages/Microsoft.AspNetCore.Authentication.OpenIdConnect/10.0.0) | 10.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Azure.Cosmos`](https://www.nuget.org/packages/Microsoft.Azure.Cosmos/3.63.3) | 3.63.3 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Bcl.AsyncInterfaces`](https://www.nuget.org/packages/Microsoft.Bcl.AsyncInterfaces/10.0.10) | 10.0.10 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Bcl.Cryptography`](https://www.nuget.org/packages/Microsoft.Bcl.Cryptography/10.0.2) | 10.0.2 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Bcl.HashCode`](https://www.nuget.org/packages/Microsoft.Bcl.HashCode/1.1.0) | 1.1.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Extensions.AI.Abstractions`](https://www.nuget.org/packages/Microsoft.Extensions.AI.Abstractions/10.11.0) | 10.11.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.FluentUI.AspNetCore.Components`](https://www.nuget.org/packages/Microsoft.FluentUI.AspNetCore.Components/5.0.1) | 5.0.1 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.FluentUI.AspNetCore.Components.Icons`](https://www.nuget.org/packages/Microsoft.FluentUI.AspNetCore.Components.Icons/5.0.1) | 5.0.1 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Graph`](https://www.nuget.org/packages/Microsoft.Graph/6.9.0) | 6.9.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Graph.Core`](https://www.nuget.org/packages/Microsoft.Graph.Core/4.0.1) | 4.0.1 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Identity.Abstractions`](https://www.nuget.org/packages/Microsoft.Identity.Abstractions/12.7.0) | 12.7.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Identity.Client`](https://www.nuget.org/packages/Microsoft.Identity.Client/4.90.1) | 4.90.1 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Identity.Client.Extensions.Msal`](https://www.nuget.org/packages/Microsoft.Identity.Client.Extensions.Msal/4.90.0) | 4.90.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Identity.Web`](https://www.nuget.org/packages/Microsoft.Identity.Web/4.16.1) | 4.16.1 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Identity.Web.Certificate`](https://www.nuget.org/packages/Microsoft.Identity.Web.Certificate/4.16.1) | 4.16.1 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Identity.Web.Certificateless`](https://www.nuget.org/packages/Microsoft.Identity.Web.Certificateless/4.16.1) | 4.16.1 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Identity.Web.Diagnostics`](https://www.nuget.org/packages/Microsoft.Identity.Web.Diagnostics/4.16.1) | 4.16.1 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Identity.Web.TokenAcquisition`](https://www.nuget.org/packages/Microsoft.Identity.Web.TokenAcquisition/4.16.1) | 4.16.1 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Identity.Web.TokenCache`](https://www.nuget.org/packages/Microsoft.Identity.Web.TokenCache/4.16.1) | 4.16.1 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.IdentityModel.Abstractions`](https://www.nuget.org/packages/Microsoft.IdentityModel.Abstractions/8.23.0) | 8.23.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.IdentityModel.JsonWebTokens`](https://www.nuget.org/packages/Microsoft.IdentityModel.JsonWebTokens/8.23.0) | 8.23.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.IdentityModel.Logging`](https://www.nuget.org/packages/Microsoft.IdentityModel.Logging/8.23.0) | 8.23.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.IdentityModel.LoggingExtensions`](https://www.nuget.org/packages/Microsoft.IdentityModel.LoggingExtensions/8.23.0) | 8.23.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.IdentityModel.Protocols`](https://www.nuget.org/packages/Microsoft.IdentityModel.Protocols/8.23.0) | 8.23.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.IdentityModel.Protocols.OpenIdConnect`](https://www.nuget.org/packages/Microsoft.IdentityModel.Protocols.OpenIdConnect/8.23.0) | 8.23.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.IdentityModel.Tokens`](https://www.nuget.org/packages/Microsoft.IdentityModel.Tokens/8.23.0) | 8.23.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.IdentityModel.Validators`](https://www.nuget.org/packages/Microsoft.IdentityModel.Validators/8.23.0) | 8.23.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.IO.RecyclableMemoryStream`](https://www.nuget.org/packages/Microsoft.IO.RecyclableMemoryStream/3.0.1) | 3.0.1 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Kiota.Abstractions`](https://www.nuget.org/packages/Microsoft.Kiota.Abstractions/2.0.0) | 2.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Kiota.Authentication.Azure`](https://www.nuget.org/packages/Microsoft.Kiota.Authentication.Azure/2.0.0) | 2.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Kiota.Http.HttpClientLibrary`](https://www.nuget.org/packages/Microsoft.Kiota.Http.HttpClientLibrary/2.0.0) | 2.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Kiota.Serialization.Form`](https://www.nuget.org/packages/Microsoft.Kiota.Serialization.Form/2.0.0) | 2.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Kiota.Serialization.Json`](https://www.nuget.org/packages/Microsoft.Kiota.Serialization.Json/2.0.0) | 2.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Kiota.Serialization.Multipart`](https://www.nuget.org/packages/Microsoft.Kiota.Serialization.Multipart/2.0.0) | 2.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Kiota.Serialization.Text`](https://www.nuget.org/packages/Microsoft.Kiota.Serialization.Text/2.0.0) | 2.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`Microsoft.Win32.SystemEvents`](https://www.nuget.org/packages/Microsoft.Win32.SystemEvents/6.0.0) | 6.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`ModelContextProtocol`](https://www.nuget.org/packages/ModelContextProtocol/2.3.0) | 2.3.0 | Apache-2.0 | © Model Context Protocol a Series of LF Projects, LLC. |
| [`ModelContextProtocol.AspNetCore`](https://www.nuget.org/packages/ModelContextProtocol.AspNetCore/2.3.0) | 2.3.0 | Apache-2.0 | © Model Context Protocol a Series of LF Projects, LLC. |
| [`ModelContextProtocol.Core`](https://www.nuget.org/packages/ModelContextProtocol.Core/2.3.0) | 2.3.0 | Apache-2.0 | © Model Context Protocol a Series of LF Projects, LLC. |
| [`Newtonsoft.Json`](https://www.nuget.org/packages/Newtonsoft.Json/13.0.4) | 13.0.4 | MIT | Copyright © James Newton-King 2008 |
| [`OpenTelemetry`](https://www.nuget.org/packages/OpenTelemetry/1.15.3) | 1.15.3 | Apache-2.0 | Copyright The OpenTelemetry Authors |
| [`OpenTelemetry.Api`](https://www.nuget.org/packages/OpenTelemetry.Api/1.15.3) | 1.15.3 | Apache-2.0 | Copyright The OpenTelemetry Authors |
| [`OpenTelemetry.Api.ProviderBuilderExtensions`](https://www.nuget.org/packages/OpenTelemetry.Api.ProviderBuilderExtensions/1.15.3) | 1.15.3 | Apache-2.0 | Copyright The OpenTelemetry Authors |
| [`OpenTelemetry.Extensions.Hosting`](https://www.nuget.org/packages/OpenTelemetry.Extensions.Hosting/1.15.3) | 1.15.3 | Apache-2.0 | Copyright The OpenTelemetry Authors |
| [`OpenTelemetry.Instrumentation.AspNetCore`](https://www.nuget.org/packages/OpenTelemetry.Instrumentation.AspNetCore/1.15.2) | 1.15.2 | Apache-2.0 | Copyright The OpenTelemetry Authors |
| [`OpenTelemetry.Instrumentation.Http`](https://www.nuget.org/packages/OpenTelemetry.Instrumentation.Http/1.15.1) | 1.15.1 | Apache-2.0 | Copyright The OpenTelemetry Authors |
| [`OpenTelemetry.PersistentStorage.Abstractions`](https://www.nuget.org/packages/OpenTelemetry.PersistentStorage.Abstractions/1.0.3) | 1.0.3 | Apache-2.0 | Copyright The OpenTelemetry Authors |
| [`OpenTelemetry.PersistentStorage.FileSystem`](https://www.nuget.org/packages/OpenTelemetry.PersistentStorage.FileSystem/1.0.3) | 1.0.3 | Apache-2.0 | Copyright The OpenTelemetry Authors |
| [`Std.UriTemplate`](https://www.nuget.org/packages/Std.UriTemplate/2.0.8) | 2.0.8 | Apache-2.0 | - |
| [`System.ClientModel`](https://www.nuget.org/packages/System.ClientModel/1.16.0) | 1.16.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`System.Configuration.ConfigurationManager`](https://www.nuget.org/packages/System.Configuration.ConfigurationManager/6.0.0) | 6.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`System.Drawing.Common`](https://www.nuget.org/packages/System.Drawing.Common/6.0.0) | 6.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`System.IdentityModel.Tokens.Jwt`](https://www.nuget.org/packages/System.IdentityModel.Tokens.Jwt/8.23.0) | 8.23.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`System.IO.Hashing`](https://www.nuget.org/packages/System.IO.Hashing/10.0.9) | 10.0.9 | MIT | © Microsoft Corporation. All rights reserved. |
| [`System.Memory.Data`](https://www.nuget.org/packages/System.Memory.Data/10.0.10) | 10.0.10 | MIT | © Microsoft Corporation. All rights reserved. |
| [`System.Security.Cryptography.Pkcs`](https://www.nuget.org/packages/System.Security.Cryptography.Pkcs/10.0.14) | 10.0.14 | MIT | © Microsoft Corporation. All rights reserved. |
| [`System.Security.Cryptography.ProtectedData`](https://www.nuget.org/packages/System.Security.Cryptography.ProtectedData/6.0.0) | 6.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`System.Security.Permissions`](https://www.nuget.org/packages/System.Security.Permissions/6.0.0) | 6.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`System.Windows.Extensions`](https://www.nuget.org/packages/System.Windows.Extensions/6.0.0) | 6.0.0 | MIT | © Microsoft Corporation. All rights reserved. |
| [`YamlDotNet`](https://www.nuget.org/packages/YamlDotNet/18.1.0) | 18.1.0 | MIT | Copyright (c) Antoine Aubry and contributors |
| [`Yarp.ReverseProxy`](https://www.nuget.org/packages/Yarp.ReverseProxy/2.3.0) | 2.3.0 | MIT | © Microsoft Corporation. All rights reserved. |
<!-- END GENERATED: dotnet -->

## License texts

<!-- BEGIN GENERATED: license-texts -->
### Apache-2.0

The packages in the table above that name this license use these terms.

```text
                                 Apache License
                           Version 2.0, January 2004
                        http://www.apache.org/licenses/

   TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

   1. Definitions.

      "License" shall mean the terms and conditions for use, reproduction,
      and distribution as defined by Sections 1 through 9 of this document.

      "Licensor" shall mean the copyright owner or entity authorized by
      the copyright owner that is granting the License.

      "Legal Entity" shall mean the union of the acting entity and all
      other entities that control, are controlled by, or are under common
      control with that entity. For the purposes of this definition,
      "control" means (i) the power, direct or indirect, to cause the
      direction or management of such entity, whether by contract or
      otherwise, or (ii) ownership of fifty percent (50%) or more of the
      outstanding shares, or (iii) beneficial ownership of such entity.

      "You" (or "Your") shall mean an individual or Legal Entity
      exercising permissions granted by this License.

      "Source" form shall mean the preferred form for making modifications,
      including but not limited to software source code, documentation
      source, and configuration files.

      "Object" form shall mean any form resulting from mechanical
      transformation or translation of a Source form, including but
      not limited to compiled object code, generated documentation,
      and conversions to other media types.

      "Work" shall mean the work of authorship, whether in Source or
      Object form, made available under the License, as indicated by a
      copyright notice that is included in or attached to the work
      (an example is provided in the Appendix below).

      "Derivative Works" shall mean any work, whether in Source or Object
      form, that is based on (or derived from) the Work and for which the
      editorial revisions, annotations, elaborations, or other modifications
      represent, as a whole, an original work of authorship. For the purposes
      of this License, Derivative Works shall not include works that remain
      separable from, or merely link (or bind by name) to the interfaces of,
      the Work and Derivative Works thereof.

      "Contribution" shall mean any work of authorship, including
      the original version of the Work and any modifications or additions
      to that Work or Derivative Works thereof, that is intentionally
      submitted to Licensor for inclusion in the Work by the copyright owner
      or by an individual or Legal Entity authorized to submit on behalf of
      the copyright owner. For the purposes of this definition, "submitted"
      means any form of electronic, verbal, or written communication sent
      to the Licensor or its representatives, including but not limited to
      communication on electronic mailing lists, source code control systems,
      and issue tracking systems that are managed by, or on behalf of, the
      Licensor for the purpose of discussing and improving the Work, but
      excluding communication that is conspicuously marked or otherwise
      designated in writing by the copyright owner as "Not a Contribution."

      "Contributor" shall mean Licensor and any individual or Legal Entity
      on behalf of whom a Contribution has been received by Licensor and
      subsequently incorporated within the Work.

   2. Grant of Copyright License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      copyright license to reproduce, prepare Derivative Works of,
      publicly display, publicly perform, sublicense, and distribute the
      Work and such Derivative Works in Source or Object form.

   3. Grant of Patent License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      (except as stated in this section) patent license to make, have made,
      use, offer to sell, sell, import, and otherwise transfer the Work,
      where such license applies only to those patent claims licensable
      by such Contributor that are necessarily infringed by their
      Contribution(s) alone or by combination of their Contribution(s)
      with the Work to which such Contribution(s) was submitted. If You
      institute patent litigation against any entity (including a
      cross-claim or counterclaim in a lawsuit) alleging that the Work
      or a Contribution incorporated within the Work constitutes direct
      or contributory patent infringement, then any patent licenses
      granted to You under this License for that Work shall terminate
      as of the date such litigation is filed.

   4. Redistribution. You may reproduce and distribute copies of the
      Work or Derivative Works thereof in any medium, with or without
      modifications, and in Source or Object form, provided that You
      meet the following conditions:

      (a) You must give any other recipients of the Work or
          Derivative Works a copy of this License; and

      (b) You must cause any modified files to carry prominent notices
          stating that You changed the files; and

      (c) You must retain, in the Source form of any Derivative Works
          that You distribute, all copyright, patent, trademark, and
          attribution notices from the Source form of the Work,
          excluding those notices that do not pertain to any part of
          the Derivative Works; and

      (d) If the Work includes a "NOTICE" text file as part of its
          distribution, then any Derivative Works that You distribute must
          include a readable copy of the attribution notices contained
          within such NOTICE file, excluding those notices that do not
          pertain to any part of the Derivative Works, in at least one
          of the following places: within a NOTICE text file distributed
          as part of the Derivative Works; within the Source form or
          documentation, if provided along with the Derivative Works; or,
          within a display generated by the Derivative Works, if and
          wherever such third-party notices normally appear. The contents
          of the NOTICE file are for informational purposes only and
          do not modify the License. You may add Your own attribution
          notices within Derivative Works that You distribute, alongside
          or as an addendum to the NOTICE text from the Work, provided
          that such additional attribution notices cannot be construed
          as modifying the License.

      You may add Your own copyright statement to Your modifications and
      may provide additional or different license terms and conditions
      for use, reproduction, or distribution of Your modifications, or
      for any such Derivative Works as a whole, provided Your use,
      reproduction, and distribution of the Work otherwise complies with
      the conditions stated in this License.

   5. Submission of Contributions. Unless You explicitly state otherwise,
      any Contribution intentionally submitted for inclusion in the Work
      by You to the Licensor shall be under the terms and conditions of
      this License, without any additional terms or conditions.
      Notwithstanding the above, nothing herein shall supersede or modify
      the terms of any separate license agreement you may have executed
      with Licensor regarding such Contributions.

   6. Trademarks. This License does not grant permission to use the trade
      names, trademarks, service marks, or product names of the Licensor,
      except as required for reasonable and customary use in describing the
      origin of the Work and reproducing the content of the NOTICE file.

   7. Disclaimer of Warranty. Unless required by applicable law or
      agreed to in writing, Licensor provides the Work (and each
      Contributor provides its Contributions) on an "AS IS" BASIS,
      WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
      implied, including, without limitation, any warranties or conditions
      of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A
      PARTICULAR PURPOSE. You are solely responsible for determining the
      appropriateness of using or redistributing the Work and assume any
      risks associated with Your exercise of permissions under this License.

   8. Limitation of Liability. In no event and under no legal theory,
      whether in tort (including negligence), contract, or otherwise,
      unless required by applicable law (such as deliberate and grossly
      negligent acts) or agreed to in writing, shall any Contributor be
      liable to You for damages, including any direct, indirect, special,
      incidental, or consequential damages of any character arising as a
      result of this License or out of the use or inability to use the
      Work (including but not limited to damages for loss of goodwill,
      work stoppage, computer failure or malfunction, or any and all
      other commercial damages or losses), even if such Contributor
      has been advised of the possibility of such damages.

   9. Accepting Warranty or Additional Liability. While redistributing
      the Work or Derivative Works thereof, You may choose to offer,
      and charge a fee for, acceptance of support, warranty, indemnity,
      or other liability obligations and/or rights consistent with this
      License. However, in accepting such obligations, You may act only
      on Your own behalf and on Your sole responsibility, not on behalf
      of any other Contributor, and only if You agree to indemnify,
      defend, and hold each Contributor harmless for any liability
      incurred by, or claims asserted against, such Contributor by reason
      of your accepting any such warranty or additional liability.

   END OF TERMS AND CONDITIONS

   APPENDIX: How to apply the Apache License to your work.

      To apply the Apache License to your work, attach the following
      boilerplate notice, with the fields enclosed by brackets "[]"
      replaced with your own identifying information. (Don't include
      the brackets!)  The text should be enclosed in the appropriate
      comment syntax for the file format. We also recommend that a
      file or class name and description of purpose be included on the
      same "printed page" as the copyright notice for easier
      identification within third-party archives.

   Copyright [yyyy] [name of copyright owner]

   Licensed under the Apache License, Version 2.0 (the "License");
   you may not use this file except in compliance with the License.
   You may obtain a copy of the License at

       http://www.apache.org/licenses/LICENSE-2.0

   Unless required by applicable law or agreed to in writing, software
   distributed under the License is distributed on an "AS IS" BASIS,
   WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
   See the License for the specific language governing permissions and
   limitations under the License.
```

### MIT

The packages in the table above that name this license use these terms.

```text
MIT License

Copyright (c) the copyright holders named for each package in the table above

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### ChilliCream.Nitro.App 32.0.2

```text
Copyright (c) ChilliCream, Inc.

Source code in this repository is covered by the ChilliCream License 1.0 license as designated by a licensing file in a subdirectory or file header. The default throughout the repository is a license under the ChilliCream License 1.0, unless a file header or a licensing file in a subdirectory specifies another license.

---

# ChilliCream License 1.0

URL: https://chillicream.com/licensing/chillicream-license

## Acceptance

By using the software, you agree to all of the terms and conditions below.

## Copyright License

The licensor grants you a non-exclusive, royalty-free, worldwide,
non-sublicensable, non-transferable license to use, copy, distribute, make
available, and prepare derivative works of the software, in each case subject to
the limitations and conditions below.

## Limitations

You may not move, change, disable, or circumvent the license key functionality
in the software, and you may not remove or obscure any functionality in the
software that is protected by the license key.

You may not alter, remove, or obscure any licensing, copyright, or other notices
of the licensor in the software. Any use of the licensor’s trademarks is subject
to applicable law.

## Patents

The licensor grants you a license, under any patent claims the licensor can
license, or becomes able to license, to make, have made, use, sell, offer for
sale, import and have imported the software, in each case subject to the
limitations and conditions in this license. This license does not cover any
patent claims that you cause to be infringed by modifications or additions to
the software. If you or your company make any written claim that the software
infringes or contributes to infringement of any patent, your patent license for
the software granted under these terms ends immediately. If your company makes
such a claim, your patent license ends immediately for work on behalf of your
company.

## Notices

You must ensure that anyone who gets a copy of any part of the software from you
also gets a copy of these terms.

If you modify the software, you must include in any modified copies of the
software prominent notices stating that you have modified the software.

## No Other Rights

These terms do not imply any licenses other than those expressly granted in
these terms.

## Termination

If you use the software in violation of these terms, such use is not licensed,
and your licenses will automatically terminate. If the licensor provides you
with a notice of your violation, and you cease all violation of this license no
later than 30 days after you receive that notice, your licenses will be
reinstated retroactively. However, if you violate these terms after such
reinstatement, any additional violation of these terms will cause your licenses
to terminate automatically and permanently.

## No Liability

_As far as the law allows, the software comes as is, without any warranty or
condition, and the licensor will not be liable to you for any damages arising
out of these terms or the use or nature of the software, under any kind of
legal claim._

## Definitions

The **licensor** is the entity offering these terms, and the **software** is the
software the licensor makes available under these terms, including any portion
of it.

**you** refers to the individual or entity agreeing to these terms.

**your company** is any legal entity, sole proprietorship, or other kind of
organization that you work for, plus all organizations that have control over,
are under the control of, or are under common control with that
organization. **control** means ownership of substantially all the assets of an
entity, or the power to direct its management and policies by vote, contract, or
otherwise. Control can be direct or indirect.

**your licenses** are all the licenses granted to you for the software under
these terms.

**use** means anything you do with the software requiring one of your licenses.

**trademark** means trademarks, service marks, and similar rights.
```
<!-- END GENERATED: license-texts -->
