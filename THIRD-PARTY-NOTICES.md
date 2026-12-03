# Third-party notices

Azure Resilience Forge is built from software made by other people and projects. This file lists the components that the control plane and the documentation site are built from, and the license each one is used under. It also names two schema files that the repository carries as copies. Every component stays under its own license. Nothing here changes that.

This file is an inventory, not legal advice. The container image carries its own notices file for the .NET packages, with the full text of every license they use: [`src/control-plane/THIRD-PARTY-NOTICES.md`](src/control-plane/THIRD-PARTY-NOTICES.md), which the app publishes at `/app/THIRD-PARTY-NOTICES.md`. Before the first public release, check both files again and have them reviewed.

## Components with terms to read

Almost everything below uses a permissive license such as MIT or Apache-2.0. Four things deserve a closer look.

### ApexCharts.js, the charts library

The portal draws its charts with ApexCharts.js, which comes inside the `Blazor-ApexCharts` package. The package is MIT-licensed, and that's the license the table below shows for it. ApexCharts.js itself is dual-licensed: free under its Community License for organizations below a revenue and budget limit, and paid above it. See [Third-party licenses](site/src/content/docs/manual/reference/third-party-licenses.md) for who needs which license, and [apexcharts.com/license](https://apexcharts.com/license/) for the terms.

### Nitro, the GraphQL IDE

The control plane serves the GraphQL IDE, Nitro, in local development and in demo mode. It comes from the `ChilliCream.Nitro.App` package, which `HotChocolate.AspNetCore` depends on. Nitro is under the ChilliCream License 1.0, a custom license rather than a standard open-source one. It lets you use, copy, and distribute the software, on conditions that include keeping its notices and giving anyone who receives a copy the license terms. The full text is under [License texts](#license-texts). The package is part of the container image even when the IDE is switched off.

### Azure architecture icons

The architecture diagrams on the website include icons from Microsoft's architecture icon sets. [Microsoft permits](https://learn.microsoft.com/azure/architecture/icons/) their use in architectural diagrams, training materials, or documentation, and reserves all other rights. They appear here only in diagrams. Azure is a trademark of Microsoft, and using its icons doesn't imply that Microsoft endorses this project. Some simple shapes in the diagrams are drawn for this project.

### Build tools with copyleft licenses

The website build uses two tools with copyleft licenses: `sharp`, whose platform packages include the libvips image library (LGPL-3.0-or-later), and `lightningcss` (MPL-2.0). They run on the machine that builds the site. None of their code is part of the published pages.

## What else is in the container image

Besides the packages listed below, the container image contains the .NET runtime and ASP.NET Core (MIT) and a Linux base layer. They carry their own notices inside the image. The packages themselves are covered by the image's own [notices file](src/control-plane/THIRD-PARTY-NOTICES.md), which also reproduces the license texts. Some of them, for example `Microsoft.Azure.Cosmos` and the OpenTelemetry packages, include a notice file of their own for code they incorporate. `dotnet publish` doesn't copy those files, so they are in the packages on nuget.org and not in the image.

## Files copied into the repository

Two files in [`src/scripts/dr-pipeline/schema/vendored`](src/scripts/dr-pipeline/schema/vendored/) are schema files that other projects publish. The drill pipeline scripts use them to check the optional OSCAL and CloudEvents outputs of an evidence bundle. They aren't part of the container image or the website. The MIT license of this repository doesn't replace the license of either file. Each copy is byte for byte the file of the release named below, and the [README beside them](src/scripts/dr-pipeline/schema/vendored/README.md) records where each one came from, when it was retrieved, and its SHA-256 value. The license file next to each schema is an unchanged copy of the license file of the upstream repository.

| File | Project and release | Source | License named by its license file |
| --- | --- | --- | --- |
| `oscal_assessment-results_schema.json` | OSCAL v1.2.3, the assessment results JSON schema | National Institute of Standards and Technology (NIST) | Public domain in the United States, and public domain worldwide under the CC0 1.0 Universal dedication. License file: [`OSCAL-LICENSE.md`](src/scripts/dr-pipeline/schema/vendored/OSCAL-LICENSE.md) |
| `cloudevents.json` | CloudEvents specification v1.0.2, the JSON format schema | CloudEvents Authors | Apache License, Version 2.0. License file: [`CLOUDEVENTS-LICENSE`](src/scripts/dr-pipeline/schema/vendored/CLOUDEVENTS-LICENSE) |

What the two license files say:

- **OSCAL.** The work is in the public domain in the United States because NIST, an agency of the federal government, made it, and NIST also makes it available in the public domain worldwide under CC0 1.0 Universal. The file says the work may be subject to copyright in other countries. To the extent that NIST holds copyright there, NIST grants a non-exclusive, irrevocable, unconditional, royalty-free right to print, publish, prepare derivative works from, and distribute it. NIST provides it "AS IS" and makes no warranty. The file asks users to acknowledge NIST as the source, makes permission to use the data contingent on that acknowledgment, and asks that a modified copy carry a notice that says what changed and when. The copy here is not modified.
- **CloudEvents.** The file is the full text of the Apache License, Version 2.0, January 2004, with the notice "Copyright 2018 CloudEvents Authors" in its appendix. It grants a perpetual, worldwide, royalty-free copyright license to use, copy, modify, and distribute the work, and a patent license that ends for a user who starts patent litigation claiming that the work infringes a patent. Anyone who passes on copies has to give the recipient a copy of the license, mark a changed file with a prominent notice, and keep the copyright, patent, trademark, and attribution notices. It grants no right to use the names or marks of the licensor, and it provides the work "AS IS", without warranty. The copy here is not modified.

## How this file is made

The summary, the two package tables, and the license texts are generated by [`scripts/Update-ThirdPartyNotices.ps1`](scripts/Update-ThirdPartyNotices.ps1), which also fills in the generated parts of the image's [notices file](src/control-plane/THIRD-PARTY-NOTICES.md). Everything else is written by hand. After you add or update a dependency, run `dotnet restore AzureResilienceForge.slnx`, then `./scripts/Update-ThirdPartyNotices.ps1`, and commit the result. `./scripts/Update-ThirdPartyNotices.ps1 -Check` fails when either file is out of date.

- **.NET packages:** every package that the control plane app restores, with the license and copyright from its package metadata. Packages that only the tests or the seed tool use aren't listed.
- **npm packages:** every package in `site/package-lock.json` that the site needs to build, with the license the lockfile records. Packages used only for development aren't listed. Most of these are build tools, and only a small part of their code reaches the published pages.

## Summary

<!-- BEGIN GENERATED: summary -->
| License | .NET packages | npm packages |
| --- | ---: | ---: |
| MIT | 119 | 335 |
| Apache-2.0 | 13 | 17 |
| MPL-2.0 | 0 | 12 |
| LGPL-3.0-or-later | 0 | 10 |
| BSD-2-Clause | 0 | 9 |
| ISC | 0 | 8 |
| Apache-2.0 AND LGPL-3.0-or-later | 0 | 3 |
| BSD-3-Clause | 0 | 3 |
| BlueOak-1.0.0 | 0 | 3 |
| CC0-1.0 | 0 | 2 |
| 0BSD | 0 | 1 |
| Apache-2.0 AND LGPL-3.0-or-later AND MIT | 0 | 1 |
| Custom (see License texts) | 1 | 0 |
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

## npm packages

<!-- BEGIN GENERATED: npm -->
| Package | Version | License |
| --- | --- | --- |
| [`@astrojs/compiler-binding`](https://www.npmjs.com/package/@astrojs/compiler-binding/v/0.5.3) | 0.5.3 | MIT |
| [`@astrojs/compiler-binding-android-arm64`](https://www.npmjs.com/package/@astrojs/compiler-binding-android-arm64/v/0.5.3) | 0.5.3 | MIT |
| [`@astrojs/compiler-binding-darwin-arm64`](https://www.npmjs.com/package/@astrojs/compiler-binding-darwin-arm64/v/0.5.3) | 0.5.3 | MIT |
| [`@astrojs/compiler-binding-darwin-x64`](https://www.npmjs.com/package/@astrojs/compiler-binding-darwin-x64/v/0.5.3) | 0.5.3 | MIT |
| [`@astrojs/compiler-binding-linux-arm64-gnu`](https://www.npmjs.com/package/@astrojs/compiler-binding-linux-arm64-gnu/v/0.5.3) | 0.5.3 | MIT |
| [`@astrojs/compiler-binding-linux-arm64-musl`](https://www.npmjs.com/package/@astrojs/compiler-binding-linux-arm64-musl/v/0.5.3) | 0.5.3 | MIT |
| [`@astrojs/compiler-binding-linux-x64-gnu`](https://www.npmjs.com/package/@astrojs/compiler-binding-linux-x64-gnu/v/0.5.3) | 0.5.3 | MIT |
| [`@astrojs/compiler-binding-linux-x64-musl`](https://www.npmjs.com/package/@astrojs/compiler-binding-linux-x64-musl/v/0.5.3) | 0.5.3 | MIT |
| [`@astrojs/compiler-binding-wasm32-wasi`](https://www.npmjs.com/package/@astrojs/compiler-binding-wasm32-wasi/v/0.5.3) | 0.5.3 | MIT |
| [`@astrojs/compiler-binding-win32-arm64-msvc`](https://www.npmjs.com/package/@astrojs/compiler-binding-win32-arm64-msvc/v/0.5.3) | 0.5.3 | MIT |
| [`@astrojs/compiler-binding-win32-x64-msvc`](https://www.npmjs.com/package/@astrojs/compiler-binding-win32-x64-msvc/v/0.5.3) | 0.5.3 | MIT |
| [`@astrojs/compiler-rs`](https://www.npmjs.com/package/@astrojs/compiler-rs/v/0.5.3) | 0.5.3 | MIT |
| [`@astrojs/internal-helpers`](https://www.npmjs.com/package/@astrojs/internal-helpers/v/0.13.2) | 0.13.2 | MIT |
| [`@astrojs/markdown-satteri`](https://www.npmjs.com/package/@astrojs/markdown-satteri/v/0.4.10) | 0.4.10 | MIT |
| [`@astrojs/mdx`](https://www.npmjs.com/package/@astrojs/mdx/v/8.1.6) | 8.1.6 | MIT |
| [`@astrojs/prism`](https://www.npmjs.com/package/@astrojs/prism/v/4.1.2) | 4.1.2 | MIT |
| [`@astrojs/runtime`](https://www.npmjs.com/package/@astrojs/runtime/v/0.1.2) | 0.1.2 | MIT |
| [`@astrojs/sitemap`](https://www.npmjs.com/package/@astrojs/sitemap/v/3.7.4) | 3.7.4 | MIT |
| [`@astrojs/starlight`](https://www.npmjs.com/package/@astrojs/starlight/v/0.43.1) | 0.43.1 | MIT |
| [`@astrojs/telemetry`](https://www.npmjs.com/package/@astrojs/telemetry/v/3.4.2) | 3.4.2 | MIT |
| [`@astrojs/vite-plugin-astro`](https://www.npmjs.com/package/@astrojs/vite-plugin-astro/v/0.1.3) | 0.1.3 | MIT |
| [`@babel/helper-string-parser`](https://www.npmjs.com/package/@babel/helper-string-parser/v/7.29.7) | 7.29.7 | MIT |
| [`@babel/helper-validator-identifier`](https://www.npmjs.com/package/@babel/helper-validator-identifier/v/7.29.7) | 7.29.7 | MIT |
| [`@babel/parser`](https://www.npmjs.com/package/@babel/parser/v/7.29.9) | 7.29.9 | MIT |
| [`@babel/types`](https://www.npmjs.com/package/@babel/types/v/7.29.8) | 7.29.8 | MIT |
| [`@bruits/satteri-android-arm64`](https://www.npmjs.com/package/@bruits/satteri-android-arm64/v/0.11.7) | 0.11.7 | MIT |
| [`@bruits/satteri-darwin-arm64`](https://www.npmjs.com/package/@bruits/satteri-darwin-arm64/v/0.10.5) | 0.10.5 | MIT |
| [`@bruits/satteri-darwin-arm64`](https://www.npmjs.com/package/@bruits/satteri-darwin-arm64/v/0.11.7) | 0.11.7 | MIT |
| [`@bruits/satteri-darwin-x64`](https://www.npmjs.com/package/@bruits/satteri-darwin-x64/v/0.10.5) | 0.10.5 | MIT |
| [`@bruits/satteri-darwin-x64`](https://www.npmjs.com/package/@bruits/satteri-darwin-x64/v/0.11.7) | 0.11.7 | MIT |
| [`@bruits/satteri-freebsd-x64`](https://www.npmjs.com/package/@bruits/satteri-freebsd-x64/v/0.11.7) | 0.11.7 | MIT |
| [`@bruits/satteri-linux-arm64-gnu`](https://www.npmjs.com/package/@bruits/satteri-linux-arm64-gnu/v/0.10.5) | 0.10.5 | MIT |
| [`@bruits/satteri-linux-arm64-gnu`](https://www.npmjs.com/package/@bruits/satteri-linux-arm64-gnu/v/0.11.7) | 0.11.7 | MIT |
| [`@bruits/satteri-linux-arm64-musl`](https://www.npmjs.com/package/@bruits/satteri-linux-arm64-musl/v/0.10.5) | 0.10.5 | MIT |
| [`@bruits/satteri-linux-arm64-musl`](https://www.npmjs.com/package/@bruits/satteri-linux-arm64-musl/v/0.11.7) | 0.11.7 | MIT |
| [`@bruits/satteri-linux-x64-gnu`](https://www.npmjs.com/package/@bruits/satteri-linux-x64-gnu/v/0.10.5) | 0.10.5 | MIT |
| [`@bruits/satteri-linux-x64-gnu`](https://www.npmjs.com/package/@bruits/satteri-linux-x64-gnu/v/0.11.7) | 0.11.7 | MIT |
| [`@bruits/satteri-linux-x64-musl`](https://www.npmjs.com/package/@bruits/satteri-linux-x64-musl/v/0.10.5) | 0.10.5 | MIT |
| [`@bruits/satteri-linux-x64-musl`](https://www.npmjs.com/package/@bruits/satteri-linux-x64-musl/v/0.11.7) | 0.11.7 | MIT |
| [`@bruits/satteri-wasm32-wasi`](https://www.npmjs.com/package/@bruits/satteri-wasm32-wasi/v/0.10.5) | 0.10.5 | MIT |
| [`@bruits/satteri-wasm32-wasi`](https://www.npmjs.com/package/@bruits/satteri-wasm32-wasi/v/0.11.7) | 0.11.7 | MIT |
| [`@bruits/satteri-win32-arm64-msvc`](https://www.npmjs.com/package/@bruits/satteri-win32-arm64-msvc/v/0.10.5) | 0.10.5 | MIT |
| [`@bruits/satteri-win32-arm64-msvc`](https://www.npmjs.com/package/@bruits/satteri-win32-arm64-msvc/v/0.11.7) | 0.11.7 | MIT |
| [`@bruits/satteri-win32-x64-msvc`](https://www.npmjs.com/package/@bruits/satteri-win32-x64-msvc/v/0.10.5) | 0.10.5 | MIT |
| [`@bruits/satteri-win32-x64-msvc`](https://www.npmjs.com/package/@bruits/satteri-win32-x64-msvc/v/0.11.7) | 0.11.7 | MIT |
| [`@capsizecss/unpack`](https://www.npmjs.com/package/@capsizecss/unpack/v/4.0.1) | 4.0.1 | MIT |
| [`@clack/core`](https://www.npmjs.com/package/@clack/core/v/1.6.0) | 1.6.0 | MIT |
| [`@clack/prompts`](https://www.npmjs.com/package/@clack/prompts/v/1.9.0) | 1.9.0 | MIT |
| [`@ctrl/tinycolor`](https://www.npmjs.com/package/@ctrl/tinycolor/v/4.2.1) | 4.2.1 | MIT |
| [`@emnapi/core`](https://www.npmjs.com/package/@emnapi/core/v/1.11.1) | 1.11.1 | MIT |
| [`@emnapi/core`](https://www.npmjs.com/package/@emnapi/core/v/1.11.3) | 1.11.3 | MIT |
| [`@emnapi/core`](https://www.npmjs.com/package/@emnapi/core/v/2.0.0-beta.2) | 2.0.0-beta.2 | MIT |
| [`@emnapi/runtime`](https://www.npmjs.com/package/@emnapi/runtime/v/1.11.1) | 1.11.1 | MIT |
| [`@emnapi/runtime`](https://www.npmjs.com/package/@emnapi/runtime/v/1.11.3) | 1.11.3 | MIT |
| [`@emnapi/runtime`](https://www.npmjs.com/package/@emnapi/runtime/v/2.0.0-beta.2) | 2.0.0-beta.2 | MIT |
| [`@emnapi/wasi-threads`](https://www.npmjs.com/package/@emnapi/wasi-threads/v/1.2.2) | 1.2.2 | MIT |
| [`@emnapi/wasi-threads`](https://www.npmjs.com/package/@emnapi/wasi-threads/v/1.2.3) | 1.2.3 | MIT |
| [`@emnapi/wasi-threads`](https://www.npmjs.com/package/@emnapi/wasi-threads/v/2.2.0) | 2.2.0 | MIT |
| [`@expressive-code/core`](https://www.npmjs.com/package/@expressive-code/core/v/0.44.2) | 0.44.2 | MIT |
| [`@expressive-code/plugin-frames`](https://www.npmjs.com/package/@expressive-code/plugin-frames/v/0.44.2) | 0.44.2 | MIT |
| [`@expressive-code/plugin-shiki`](https://www.npmjs.com/package/@expressive-code/plugin-shiki/v/0.44.2) | 0.44.2 | MIT |
| [`@expressive-code/plugin-text-markers`](https://www.npmjs.com/package/@expressive-code/plugin-text-markers/v/0.44.2) | 0.44.2 | MIT |
| [`@img/colour`](https://www.npmjs.com/package/@img/colour/v/1.1.0) | 1.1.0 | MIT |
| [`@img/sharp-darwin-arm64`](https://www.npmjs.com/package/@img/sharp-darwin-arm64/v/0.35.5) | 0.35.5 | Apache-2.0 |
| [`@img/sharp-darwin-x64`](https://www.npmjs.com/package/@img/sharp-darwin-x64/v/0.35.5) | 0.35.5 | Apache-2.0 |
| [`@img/sharp-freebsd-wasm32`](https://www.npmjs.com/package/@img/sharp-freebsd-wasm32/v/0.35.5) | 0.35.5 | Apache-2.0 |
| [`@img/sharp-libvips-darwin-arm64`](https://www.npmjs.com/package/@img/sharp-libvips-darwin-arm64/v/1.3.4) | 1.3.4 | LGPL-3.0-or-later |
| [`@img/sharp-libvips-darwin-x64`](https://www.npmjs.com/package/@img/sharp-libvips-darwin-x64/v/1.3.4) | 1.3.4 | LGPL-3.0-or-later |
| [`@img/sharp-libvips-linux-arm`](https://www.npmjs.com/package/@img/sharp-libvips-linux-arm/v/1.3.4) | 1.3.4 | LGPL-3.0-or-later |
| [`@img/sharp-libvips-linux-arm64`](https://www.npmjs.com/package/@img/sharp-libvips-linux-arm64/v/1.3.4) | 1.3.4 | LGPL-3.0-or-later |
| [`@img/sharp-libvips-linux-ppc64`](https://www.npmjs.com/package/@img/sharp-libvips-linux-ppc64/v/1.3.4) | 1.3.4 | LGPL-3.0-or-later |
| [`@img/sharp-libvips-linux-riscv64`](https://www.npmjs.com/package/@img/sharp-libvips-linux-riscv64/v/1.3.4) | 1.3.4 | LGPL-3.0-or-later |
| [`@img/sharp-libvips-linux-s390x`](https://www.npmjs.com/package/@img/sharp-libvips-linux-s390x/v/1.3.4) | 1.3.4 | LGPL-3.0-or-later |
| [`@img/sharp-libvips-linux-x64`](https://www.npmjs.com/package/@img/sharp-libvips-linux-x64/v/1.3.4) | 1.3.4 | LGPL-3.0-or-later |
| [`@img/sharp-libvips-linuxmusl-arm64`](https://www.npmjs.com/package/@img/sharp-libvips-linuxmusl-arm64/v/1.3.4) | 1.3.4 | LGPL-3.0-or-later |
| [`@img/sharp-libvips-linuxmusl-x64`](https://www.npmjs.com/package/@img/sharp-libvips-linuxmusl-x64/v/1.3.4) | 1.3.4 | LGPL-3.0-or-later |
| [`@img/sharp-linux-arm`](https://www.npmjs.com/package/@img/sharp-linux-arm/v/0.35.5) | 0.35.5 | Apache-2.0 |
| [`@img/sharp-linux-arm64`](https://www.npmjs.com/package/@img/sharp-linux-arm64/v/0.35.5) | 0.35.5 | Apache-2.0 |
| [`@img/sharp-linux-ppc64`](https://www.npmjs.com/package/@img/sharp-linux-ppc64/v/0.35.5) | 0.35.5 | Apache-2.0 |
| [`@img/sharp-linux-riscv64`](https://www.npmjs.com/package/@img/sharp-linux-riscv64/v/0.35.5) | 0.35.5 | Apache-2.0 |
| [`@img/sharp-linux-s390x`](https://www.npmjs.com/package/@img/sharp-linux-s390x/v/0.35.5) | 0.35.5 | Apache-2.0 |
| [`@img/sharp-linux-x64`](https://www.npmjs.com/package/@img/sharp-linux-x64/v/0.35.5) | 0.35.5 | Apache-2.0 |
| [`@img/sharp-linuxmusl-arm64`](https://www.npmjs.com/package/@img/sharp-linuxmusl-arm64/v/0.35.5) | 0.35.5 | Apache-2.0 |
| [`@img/sharp-linuxmusl-x64`](https://www.npmjs.com/package/@img/sharp-linuxmusl-x64/v/0.35.5) | 0.35.5 | Apache-2.0 |
| [`@img/sharp-wasm32`](https://www.npmjs.com/package/@img/sharp-wasm32/v/0.35.5) | 0.35.5 | Apache-2.0 AND LGPL-3.0-or-later AND MIT |
| [`@img/sharp-webcontainers-wasm32`](https://www.npmjs.com/package/@img/sharp-webcontainers-wasm32/v/0.35.5) | 0.35.5 | Apache-2.0 |
| [`@img/sharp-win32-arm64`](https://www.npmjs.com/package/@img/sharp-win32-arm64/v/0.35.5) | 0.35.5 | Apache-2.0 AND LGPL-3.0-or-later |
| [`@img/sharp-win32-ia32`](https://www.npmjs.com/package/@img/sharp-win32-ia32/v/0.35.5) | 0.35.5 | Apache-2.0 AND LGPL-3.0-or-later |
| [`@img/sharp-win32-x64`](https://www.npmjs.com/package/@img/sharp-win32-x64/v/0.35.5) | 0.35.5 | Apache-2.0 AND LGPL-3.0-or-later |
| [`@jridgewell/sourcemap-codec`](https://www.npmjs.com/package/@jridgewell/sourcemap-codec/v/1.6.0) | 1.6.0 | MIT |
| [`@napi-rs/wasm-runtime`](https://www.npmjs.com/package/@napi-rs/wasm-runtime/v/1.2.4) | 1.2.4 | MIT |
| [`@napi-rs/wasm-runtime`](https://www.npmjs.com/package/@napi-rs/wasm-runtime/v/1.2.6) | 1.2.6 | MIT |
| [`@napi-rs/wasm-runtime`](https://www.npmjs.com/package/@napi-rs/wasm-runtime/v/1.2.7) | 1.2.7 | MIT |
| [`@oslojs/encoding`](https://www.npmjs.com/package/@oslojs/encoding/v/1.1.0) | 1.1.0 | MIT |
| [`@oxc-project/types`](https://www.npmjs.com/package/@oxc-project/types/v/0.156.0) | 0.156.0 | MIT |
| [`@oxc-project/types`](https://www.npmjs.com/package/@oxc-project/types/v/0.159.0) | 0.159.0 | MIT |
| [`@pagefind/darwin-arm64`](https://www.npmjs.com/package/@pagefind/darwin-arm64/v/1.5.2) | 1.5.2 | MIT |
| [`@pagefind/darwin-x64`](https://www.npmjs.com/package/@pagefind/darwin-x64/v/1.5.2) | 1.5.2 | MIT |
| [`@pagefind/default-ui`](https://www.npmjs.com/package/@pagefind/default-ui/v/1.5.2) | 1.5.2 | MIT |
| [`@pagefind/freebsd-x64`](https://www.npmjs.com/package/@pagefind/freebsd-x64/v/1.5.2) | 1.5.2 | MIT |
| [`@pagefind/linux-arm64`](https://www.npmjs.com/package/@pagefind/linux-arm64/v/1.5.2) | 1.5.2 | MIT |
| [`@pagefind/linux-x64`](https://www.npmjs.com/package/@pagefind/linux-x64/v/1.5.2) | 1.5.2 | MIT |
| [`@pagefind/windows-arm64`](https://www.npmjs.com/package/@pagefind/windows-arm64/v/1.5.2) | 1.5.2 | MIT |
| [`@pagefind/windows-x64`](https://www.npmjs.com/package/@pagefind/windows-x64/v/1.5.2) | 1.5.2 | MIT |
| [`@rolldown/binding-android-arm-eabi`](https://www.npmjs.com/package/@rolldown/binding-android-arm-eabi/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-android-arm-eabi`](https://www.npmjs.com/package/@rolldown/binding-android-arm-eabi/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-android-arm64`](https://www.npmjs.com/package/@rolldown/binding-android-arm64/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-android-arm64`](https://www.npmjs.com/package/@rolldown/binding-android-arm64/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-darwin-arm64`](https://www.npmjs.com/package/@rolldown/binding-darwin-arm64/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-darwin-arm64`](https://www.npmjs.com/package/@rolldown/binding-darwin-arm64/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-darwin-x64`](https://www.npmjs.com/package/@rolldown/binding-darwin-x64/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-darwin-x64`](https://www.npmjs.com/package/@rolldown/binding-darwin-x64/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-freebsd-x64`](https://www.npmjs.com/package/@rolldown/binding-freebsd-x64/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-freebsd-x64`](https://www.npmjs.com/package/@rolldown/binding-freebsd-x64/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-linux-arm-gnueabihf`](https://www.npmjs.com/package/@rolldown/binding-linux-arm-gnueabihf/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-linux-arm-gnueabihf`](https://www.npmjs.com/package/@rolldown/binding-linux-arm-gnueabihf/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-linux-arm64-gnu`](https://www.npmjs.com/package/@rolldown/binding-linux-arm64-gnu/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-linux-arm64-gnu`](https://www.npmjs.com/package/@rolldown/binding-linux-arm64-gnu/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-linux-arm64-musl`](https://www.npmjs.com/package/@rolldown/binding-linux-arm64-musl/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-linux-arm64-musl`](https://www.npmjs.com/package/@rolldown/binding-linux-arm64-musl/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-linux-ppc64-gnu`](https://www.npmjs.com/package/@rolldown/binding-linux-ppc64-gnu/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-linux-ppc64-gnu`](https://www.npmjs.com/package/@rolldown/binding-linux-ppc64-gnu/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-linux-s390x-gnu`](https://www.npmjs.com/package/@rolldown/binding-linux-s390x-gnu/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-linux-s390x-gnu`](https://www.npmjs.com/package/@rolldown/binding-linux-s390x-gnu/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-linux-x64-gnu`](https://www.npmjs.com/package/@rolldown/binding-linux-x64-gnu/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-linux-x64-gnu`](https://www.npmjs.com/package/@rolldown/binding-linux-x64-gnu/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-linux-x64-musl`](https://www.npmjs.com/package/@rolldown/binding-linux-x64-musl/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-linux-x64-musl`](https://www.npmjs.com/package/@rolldown/binding-linux-x64-musl/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-openharmony-arm64`](https://www.npmjs.com/package/@rolldown/binding-openharmony-arm64/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-openharmony-arm64`](https://www.npmjs.com/package/@rolldown/binding-openharmony-arm64/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-wasm32-wasi`](https://www.npmjs.com/package/@rolldown/binding-wasm32-wasi/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-wasm32-wasi`](https://www.npmjs.com/package/@rolldown/binding-wasm32-wasi/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-win32-arm64-msvc`](https://www.npmjs.com/package/@rolldown/binding-win32-arm64-msvc/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-win32-arm64-msvc`](https://www.npmjs.com/package/@rolldown/binding-win32-arm64-msvc/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/binding-win32-x64-msvc`](https://www.npmjs.com/package/@rolldown/binding-win32-x64-msvc/v/1.2.19) | 1.2.19 | MIT |
| [`@rolldown/binding-win32-x64-msvc`](https://www.npmjs.com/package/@rolldown/binding-win32-x64-msvc/v/1.3.3) | 1.3.3 | MIT |
| [`@rolldown/pluginutils`](https://www.npmjs.com/package/@rolldown/pluginutils/v/1.0.1) | 1.0.1 | MIT |
| [`@shikijs/core`](https://www.npmjs.com/package/@shikijs/core/v/4.6.0) | 4.6.0 | MIT |
| [`@shikijs/engine-javascript`](https://www.npmjs.com/package/@shikijs/engine-javascript/v/4.6.0) | 4.6.0 | MIT |
| [`@shikijs/engine-oniguruma`](https://www.npmjs.com/package/@shikijs/engine-oniguruma/v/4.6.0) | 4.6.0 | MIT |
| [`@shikijs/langs`](https://www.npmjs.com/package/@shikijs/langs/v/4.6.0) | 4.6.0 | MIT |
| [`@shikijs/primitive`](https://www.npmjs.com/package/@shikijs/primitive/v/4.6.0) | 4.6.0 | MIT |
| [`@shikijs/themes`](https://www.npmjs.com/package/@shikijs/themes/v/4.6.0) | 4.6.0 | MIT |
| [`@shikijs/types`](https://www.npmjs.com/package/@shikijs/types/v/4.6.0) | 4.6.0 | MIT |
| [`@shikijs/vscode-textmate`](https://www.npmjs.com/package/@shikijs/vscode-textmate/v/10.1.0) | 10.1.0 | MIT |
| [`@tybys/wasm-util`](https://www.npmjs.com/package/@tybys/wasm-util/v/0.10.4) | 0.10.4 | MIT |
| [`@types/debug`](https://www.npmjs.com/package/@types/debug/v/4.1.13) | 4.1.13 | MIT |
| [`@types/estree`](https://www.npmjs.com/package/@types/estree/v/1.0.9) | 1.0.9 | MIT |
| [`@types/estree-jsx`](https://www.npmjs.com/package/@types/estree-jsx/v/1.0.5) | 1.0.5 | MIT |
| [`@types/hast`](https://www.npmjs.com/package/@types/hast/v/3.0.5) | 3.0.5 | MIT |
| [`@types/mdast`](https://www.npmjs.com/package/@types/mdast/v/4.0.4) | 4.0.4 | MIT |
| [`@types/ms`](https://www.npmjs.com/package/@types/ms/v/2.1.0) | 2.1.0 | MIT |
| [`@types/nlcst`](https://www.npmjs.com/package/@types/nlcst/v/2.0.3) | 2.0.3 | MIT |
| [`@types/node`](https://www.npmjs.com/package/@types/node/v/24.13.6) | 24.13.6 | MIT |
| [`@types/sax`](https://www.npmjs.com/package/@types/sax/v/1.2.7) | 1.2.7 | MIT |
| [`@types/unist`](https://www.npmjs.com/package/@types/unist/v/2.0.11) | 2.0.11 | MIT |
| [`@types/unist`](https://www.npmjs.com/package/@types/unist/v/3.0.3) | 3.0.3 | MIT |
| [`@ungap/structured-clone`](https://www.npmjs.com/package/@ungap/structured-clone/v/1.4.0) | 1.4.0 | ISC |
| [`am-i-vibing`](https://www.npmjs.com/package/am-i-vibing/v/0.5.0) | 0.5.0 | MIT |
| [`ansi-escapes`](https://www.npmjs.com/package/ansi-escapes/v/7.3.0) | 7.3.0 | MIT |
| [`anymatch`](https://www.npmjs.com/package/anymatch/v/3.1.3) | 3.1.3 | ISC |
| [`arg`](https://www.npmjs.com/package/arg/v/5.0.2) | 5.0.2 | MIT |
| [`aria-query`](https://www.npmjs.com/package/aria-query/v/5.3.2) | 5.3.2 | Apache-2.0 |
| [`astro`](https://www.npmjs.com/package/astro/v/7.4.13) | 7.4.13 | MIT |
| [`astro-expressive-code`](https://www.npmjs.com/package/astro-expressive-code/v/0.44.2) | 0.44.2 | MIT |
| [`axobject-query`](https://www.npmjs.com/package/axobject-query/v/4.1.0) | 4.1.0 | Apache-2.0 |
| [`bail`](https://www.npmjs.com/package/bail/v/2.0.2) | 2.0.2 | MIT |
| [`bcp-47`](https://www.npmjs.com/package/bcp-47/v/2.1.1) | 2.1.1 | MIT |
| [`bcp-47-match`](https://www.npmjs.com/package/bcp-47-match/v/2.0.3) | 2.0.3 | MIT |
| [`boolbase`](https://www.npmjs.com/package/boolbase/v/1.0.0) | 1.0.0 | ISC |
| [`ccount`](https://www.npmjs.com/package/ccount/v/2.0.1) | 2.0.1 | MIT |
| [`character-entities`](https://www.npmjs.com/package/character-entities/v/2.0.2) | 2.0.2 | MIT |
| [`character-entities-html4`](https://www.npmjs.com/package/character-entities-html4/v/2.1.0) | 2.1.0 | MIT |
| [`character-entities-legacy`](https://www.npmjs.com/package/character-entities-legacy/v/3.0.0) | 3.0.0 | MIT |
| [`character-reference-invalid`](https://www.npmjs.com/package/character-reference-invalid/v/2.0.1) | 2.0.1 | MIT |
| [`chokidar`](https://www.npmjs.com/package/chokidar/v/5.0.0) | 5.0.0 | MIT |
| [`ci-info`](https://www.npmjs.com/package/ci-info/v/4.5.0) | 4.5.0 | MIT |
| [`clsx`](https://www.npmjs.com/package/clsx/v/2.1.1) | 2.1.1 | MIT |
| [`comma-separated-tokens`](https://www.npmjs.com/package/comma-separated-tokens/v/2.0.3) | 2.0.3 | MIT |
| [`commander`](https://www.npmjs.com/package/commander/v/11.1.0) | 11.1.0 | MIT |
| [`common-ancestor-path`](https://www.npmjs.com/package/common-ancestor-path/v/2.0.0) | 2.0.0 | BlueOak-1.0.0 |
| [`cookie`](https://www.npmjs.com/package/cookie/v/2.0.2) | 2.0.2 | MIT |
| [`cookie-es`](https://www.npmjs.com/package/cookie-es/v/1.2.3) | 1.2.3 | MIT |
| [`crossws`](https://www.npmjs.com/package/crossws/v/0.3.5) | 0.3.5 | MIT |
| [`css-select`](https://www.npmjs.com/package/css-select/v/6.0.0) | 6.0.0 | BSD-2-Clause |
| [`css-selector-parser`](https://www.npmjs.com/package/css-selector-parser/v/3.3.0) | 3.3.0 | MIT |
| [`css-tree`](https://www.npmjs.com/package/css-tree/v/2.2.1) | 2.2.1 | MIT |
| [`css-tree`](https://www.npmjs.com/package/css-tree/v/3.2.1) | 3.2.1 | MIT |
| [`css-what`](https://www.npmjs.com/package/css-what/v/7.0.0) | 7.0.0 | BSD-2-Clause |
| [`cssesc`](https://www.npmjs.com/package/cssesc/v/3.0.0) | 3.0.0 | MIT |
| [`csso`](https://www.npmjs.com/package/csso/v/5.0.5) | 5.0.5 | MIT |
| [`debug`](https://www.npmjs.com/package/debug/v/4.4.3) | 4.4.3 | MIT |
| [`decode-named-character-reference`](https://www.npmjs.com/package/decode-named-character-reference/v/1.3.0) | 1.3.0 | MIT |
| [`defu`](https://www.npmjs.com/package/defu/v/6.1.7) | 6.1.7 | MIT |
| [`dequal`](https://www.npmjs.com/package/dequal/v/2.0.3) | 2.0.3 | MIT |
| [`destr`](https://www.npmjs.com/package/destr/v/2.0.5) | 2.0.5 | MIT |
| [`detect-libc`](https://www.npmjs.com/package/detect-libc/v/2.1.2) | 2.1.2 | Apache-2.0 |
| [`devalue`](https://www.npmjs.com/package/devalue/v/6.0.3) | 6.0.3 | MIT |
| [`devlop`](https://www.npmjs.com/package/devlop/v/1.1.0) | 1.1.0 | MIT |
| [`diff`](https://www.npmjs.com/package/diff/v/9.0.0) | 9.0.0 | BSD-3-Clause |
| [`direction`](https://www.npmjs.com/package/direction/v/2.0.1) | 2.0.1 | MIT |
| [`dom-serializer`](https://www.npmjs.com/package/dom-serializer/v/2.0.0) | 2.0.0 | MIT |
| [`domelementtype`](https://www.npmjs.com/package/domelementtype/v/2.3.0) | 2.3.0 | BSD-2-Clause |
| [`domhandler`](https://www.npmjs.com/package/domhandler/v/5.0.3) | 5.0.3 | BSD-2-Clause |
| [`domutils`](https://www.npmjs.com/package/domutils/v/3.2.2) | 3.2.2 | BSD-2-Clause |
| [`dset`](https://www.npmjs.com/package/dset/v/3.1.4) | 3.1.4 | MIT |
| [`entities`](https://www.npmjs.com/package/entities/v/4.5.0) | 4.5.0 | BSD-2-Clause |
| [`entities`](https://www.npmjs.com/package/entities/v/6.0.1) | 6.0.1 | BSD-2-Clause |
| [`environment`](https://www.npmjs.com/package/environment/v/1.1.0) | 1.1.0 | MIT |
| [`es-module-lexer`](https://www.npmjs.com/package/es-module-lexer/v/3.0.5) | 3.0.5 | MIT |
| [`expressive-code`](https://www.npmjs.com/package/expressive-code/v/0.44.2) | 0.44.2 | MIT |
| [`extend`](https://www.npmjs.com/package/extend/v/3.0.2) | 3.0.2 | MIT |
| [`fast-string-truncated-width`](https://www.npmjs.com/package/fast-string-truncated-width/v/3.0.3) | 3.0.3 | MIT |
| [`fast-string-width`](https://www.npmjs.com/package/fast-string-width/v/3.0.2) | 3.0.2 | MIT |
| [`fast-wrap-ansi`](https://www.npmjs.com/package/fast-wrap-ansi/v/0.2.2) | 0.2.2 | MIT |
| [`fdir`](https://www.npmjs.com/package/fdir/v/6.5.0) | 6.5.0 | MIT |
| [`flattie`](https://www.npmjs.com/package/flattie/v/1.1.1) | 1.1.1 | MIT |
| [`fnv1a-64`](https://www.npmjs.com/package/fnv1a-64/v/0.1.2) | 0.1.2 | MIT |
| [`fontace`](https://www.npmjs.com/package/fontace/v/0.4.1) | 0.4.1 | MIT |
| [`fontkitten`](https://www.npmjs.com/package/fontkitten/v/1.0.3) | 1.0.3 | MIT |
| [`fsevents`](https://www.npmjs.com/package/fsevents/v/2.3.3) | 2.3.3 | MIT |
| [`get-tsconfig`](https://www.npmjs.com/package/get-tsconfig/v/5.0.0-beta.6) | 5.0.0-beta.6 | MIT |
| [`github-slugger`](https://www.npmjs.com/package/github-slugger/v/2.0.0) | 2.0.0 | ISC |
| [`h3`](https://www.npmjs.com/package/h3/v/1.15.11) | 1.15.11 | MIT |
| [`has-flag`](https://www.npmjs.com/package/has-flag/v/5.0.1) | 5.0.1 | MIT |
| [`hast-util-embedded`](https://www.npmjs.com/package/hast-util-embedded/v/3.0.0) | 3.0.0 | MIT |
| [`hast-util-format`](https://www.npmjs.com/package/hast-util-format/v/1.1.0) | 1.1.0 | MIT |
| [`hast-util-from-html`](https://www.npmjs.com/package/hast-util-from-html/v/2.0.3) | 2.0.3 | MIT |
| [`hast-util-from-parse5`](https://www.npmjs.com/package/hast-util-from-parse5/v/8.0.3) | 8.0.3 | MIT |
| [`hast-util-has-property`](https://www.npmjs.com/package/hast-util-has-property/v/3.0.0) | 3.0.0 | MIT |
| [`hast-util-is-body-ok-link`](https://www.npmjs.com/package/hast-util-is-body-ok-link/v/3.0.1) | 3.0.1 | MIT |
| [`hast-util-is-element`](https://www.npmjs.com/package/hast-util-is-element/v/3.0.0) | 3.0.0 | MIT |
| [`hast-util-minify-whitespace`](https://www.npmjs.com/package/hast-util-minify-whitespace/v/1.0.1) | 1.0.1 | MIT |
| [`hast-util-parse-selector`](https://www.npmjs.com/package/hast-util-parse-selector/v/4.0.0) | 4.0.0 | MIT |
| [`hast-util-phrasing`](https://www.npmjs.com/package/hast-util-phrasing/v/3.0.1) | 3.0.1 | MIT |
| [`hast-util-raw`](https://www.npmjs.com/package/hast-util-raw/v/9.1.0) | 9.1.0 | MIT |
| [`hast-util-select`](https://www.npmjs.com/package/hast-util-select/v/6.0.4) | 6.0.4 | MIT |
| [`hast-util-to-html`](https://www.npmjs.com/package/hast-util-to-html/v/9.0.7) | 9.0.7 | MIT |
| [`hast-util-to-parse5`](https://www.npmjs.com/package/hast-util-to-parse5/v/8.0.1) | 8.0.1 | MIT |
| [`hast-util-to-string`](https://www.npmjs.com/package/hast-util-to-string/v/3.0.1) | 3.0.1 | MIT |
| [`hast-util-to-text`](https://www.npmjs.com/package/hast-util-to-text/v/4.0.2) | 4.0.2 | MIT |
| [`hast-util-whitespace`](https://www.npmjs.com/package/hast-util-whitespace/v/3.0.0) | 3.0.0 | MIT |
| [`hastscript`](https://www.npmjs.com/package/hastscript/v/9.0.1) | 9.0.1 | MIT |
| [`html-escaper`](https://www.npmjs.com/package/html-escaper/v/3.0.3) | 3.0.3 | MIT |
| [`html-void-elements`](https://www.npmjs.com/package/html-void-elements/v/3.0.0) | 3.0.0 | MIT |
| [`html-whitespace-sensitive-tag-names`](https://www.npmjs.com/package/html-whitespace-sensitive-tag-names/v/3.0.1) | 3.0.1 | MIT |
| [`http-cache-semantics`](https://www.npmjs.com/package/http-cache-semantics/v/4.3.0) | 4.3.0 | BSD-2-Clause |
| [`i18next`](https://www.npmjs.com/package/i18next/v/27.2.2) | 27.2.2 | MIT |
| [`iron-webcrypto`](https://www.npmjs.com/package/iron-webcrypto/v/1.2.1) | 1.2.1 | MIT |
| [`is-absolute-url`](https://www.npmjs.com/package/is-absolute-url/v/5.0.0) | 5.0.0 | MIT |
| [`is-alphabetical`](https://www.npmjs.com/package/is-alphabetical/v/2.0.1) | 2.0.1 | MIT |
| [`is-alphanumerical`](https://www.npmjs.com/package/is-alphanumerical/v/2.0.1) | 2.0.1 | MIT |
| [`is-decimal`](https://www.npmjs.com/package/is-decimal/v/2.0.1) | 2.0.1 | MIT |
| [`is-docker`](https://www.npmjs.com/package/is-docker/v/4.0.0) | 4.0.0 | MIT |
| [`is-hexadecimal`](https://www.npmjs.com/package/is-hexadecimal/v/2.0.1) | 2.0.1 | MIT |
| [`is-plain-obj`](https://www.npmjs.com/package/is-plain-obj/v/4.1.0) | 4.1.0 | MIT |
| [`jsonc-parser`](https://www.npmjs.com/package/jsonc-parser/v/3.3.1) | 3.3.1 | MIT |
| [`klona`](https://www.npmjs.com/package/klona/v/2.0.6) | 2.0.6 | MIT |
| [`lightningcss`](https://www.npmjs.com/package/lightningcss/v/1.33.0) | 1.33.0 | MPL-2.0 |
| [`lightningcss-android-arm64`](https://www.npmjs.com/package/lightningcss-android-arm64/v/1.33.0) | 1.33.0 | MPL-2.0 |
| [`lightningcss-darwin-arm64`](https://www.npmjs.com/package/lightningcss-darwin-arm64/v/1.33.0) | 1.33.0 | MPL-2.0 |
| [`lightningcss-darwin-x64`](https://www.npmjs.com/package/lightningcss-darwin-x64/v/1.33.0) | 1.33.0 | MPL-2.0 |
| [`lightningcss-freebsd-x64`](https://www.npmjs.com/package/lightningcss-freebsd-x64/v/1.33.0) | 1.33.0 | MPL-2.0 |
| [`lightningcss-linux-arm-gnueabihf`](https://www.npmjs.com/package/lightningcss-linux-arm-gnueabihf/v/1.33.0) | 1.33.0 | MPL-2.0 |
| [`lightningcss-linux-arm64-gnu`](https://www.npmjs.com/package/lightningcss-linux-arm64-gnu/v/1.33.0) | 1.33.0 | MPL-2.0 |
| [`lightningcss-linux-arm64-musl`](https://www.npmjs.com/package/lightningcss-linux-arm64-musl/v/1.33.0) | 1.33.0 | MPL-2.0 |
| [`lightningcss-linux-x64-gnu`](https://www.npmjs.com/package/lightningcss-linux-x64-gnu/v/1.33.0) | 1.33.0 | MPL-2.0 |
| [`lightningcss-linux-x64-musl`](https://www.npmjs.com/package/lightningcss-linux-x64-musl/v/1.33.0) | 1.33.0 | MPL-2.0 |
| [`lightningcss-win32-arm64-msvc`](https://www.npmjs.com/package/lightningcss-win32-arm64-msvc/v/1.33.0) | 1.33.0 | MPL-2.0 |
| [`lightningcss-win32-x64-msvc`](https://www.npmjs.com/package/lightningcss-win32-x64-msvc/v/1.33.0) | 1.33.0 | MPL-2.0 |
| [`longest-streak`](https://www.npmjs.com/package/longest-streak/v/3.1.0) | 3.1.0 | MIT |
| [`lru-cache`](https://www.npmjs.com/package/lru-cache/v/11.5.3) | 11.5.3 | BlueOak-1.0.0 |
| [`magic-string`](https://www.npmjs.com/package/magic-string/v/1.4.5) | 1.4.5 | MIT |
| [`magicast`](https://www.npmjs.com/package/magicast/v/0.5.5) | 0.5.5 | MIT |
| [`mdast-util-directive`](https://www.npmjs.com/package/mdast-util-directive/v/3.1.0) | 3.1.0 | MIT |
| [`mdast-util-from-markdown`](https://www.npmjs.com/package/mdast-util-from-markdown/v/2.0.3) | 2.0.3 | MIT |
| [`mdast-util-mdx-jsx`](https://www.npmjs.com/package/mdast-util-mdx-jsx/v/3.2.0) | 3.2.0 | MIT |
| [`mdast-util-phrasing`](https://www.npmjs.com/package/mdast-util-phrasing/v/4.1.0) | 4.1.0 | MIT |
| [`mdast-util-to-hast`](https://www.npmjs.com/package/mdast-util-to-hast/v/13.2.1) | 13.2.1 | MIT |
| [`mdast-util-to-markdown`](https://www.npmjs.com/package/mdast-util-to-markdown/v/2.1.2) | 2.1.2 | MIT |
| [`mdast-util-to-string`](https://www.npmjs.com/package/mdast-util-to-string/v/4.0.0) | 4.0.0 | MIT |
| [`mdn-data`](https://www.npmjs.com/package/mdn-data/v/2.0.28) | 2.0.28 | CC0-1.0 |
| [`mdn-data`](https://www.npmjs.com/package/mdn-data/v/2.27.1) | 2.27.1 | CC0-1.0 |
| [`micromark`](https://www.npmjs.com/package/micromark/v/4.0.2) | 4.0.2 | MIT |
| [`micromark-core-commonmark`](https://www.npmjs.com/package/micromark-core-commonmark/v/2.0.3) | 2.0.3 | MIT |
| [`micromark-extension-directive`](https://www.npmjs.com/package/micromark-extension-directive/v/4.0.0) | 4.0.0 | MIT |
| [`micromark-factory-destination`](https://www.npmjs.com/package/micromark-factory-destination/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-factory-label`](https://www.npmjs.com/package/micromark-factory-label/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-factory-space`](https://www.npmjs.com/package/micromark-factory-space/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-factory-title`](https://www.npmjs.com/package/micromark-factory-title/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-factory-whitespace`](https://www.npmjs.com/package/micromark-factory-whitespace/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-util-character`](https://www.npmjs.com/package/micromark-util-character/v/2.1.1) | 2.1.1 | MIT |
| [`micromark-util-chunked`](https://www.npmjs.com/package/micromark-util-chunked/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-util-classify-character`](https://www.npmjs.com/package/micromark-util-classify-character/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-util-combine-extensions`](https://www.npmjs.com/package/micromark-util-combine-extensions/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-util-decode-numeric-character-reference`](https://www.npmjs.com/package/micromark-util-decode-numeric-character-reference/v/2.0.2) | 2.0.2 | MIT |
| [`micromark-util-decode-string`](https://www.npmjs.com/package/micromark-util-decode-string/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-util-encode`](https://www.npmjs.com/package/micromark-util-encode/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-util-html-tag-name`](https://www.npmjs.com/package/micromark-util-html-tag-name/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-util-normalize-identifier`](https://www.npmjs.com/package/micromark-util-normalize-identifier/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-util-resolve-all`](https://www.npmjs.com/package/micromark-util-resolve-all/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-util-sanitize-uri`](https://www.npmjs.com/package/micromark-util-sanitize-uri/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-util-subtokenize`](https://www.npmjs.com/package/micromark-util-subtokenize/v/2.1.0) | 2.1.0 | MIT |
| [`micromark-util-symbol`](https://www.npmjs.com/package/micromark-util-symbol/v/2.0.1) | 2.0.1 | MIT |
| [`micromark-util-types`](https://www.npmjs.com/package/micromark-util-types/v/2.0.2) | 2.0.2 | MIT |
| [`mri`](https://www.npmjs.com/package/mri/v/1.2.0) | 1.2.0 | MIT |
| [`mrmime`](https://www.npmjs.com/package/mrmime/v/2.0.1) | 2.0.1 | MIT |
| [`ms`](https://www.npmjs.com/package/ms/v/2.1.3) | 2.1.3 | MIT |
| [`nanoid`](https://www.npmjs.com/package/nanoid/v/3.3.20) | 3.3.20 | MIT |
| [`neotraverse`](https://www.npmjs.com/package/neotraverse/v/1.0.2) | 1.0.2 | MIT |
| [`nlcst-to-string`](https://www.npmjs.com/package/nlcst-to-string/v/4.0.0) | 4.0.0 | MIT |
| [`node-fetch-native`](https://www.npmjs.com/package/node-fetch-native/v/1.6.7) | 1.6.7 | MIT |
| [`node-mock-http`](https://www.npmjs.com/package/node-mock-http/v/1.0.5) | 1.0.5 | MIT |
| [`normalize-path`](https://www.npmjs.com/package/normalize-path/v/3.0.0) | 3.0.0 | MIT |
| [`nth-check`](https://www.npmjs.com/package/nth-check/v/2.1.1) | 2.1.1 | BSD-2-Clause |
| [`obug`](https://www.npmjs.com/package/obug/v/3.0.0) | 3.0.0 | MIT |
| [`ofetch`](https://www.npmjs.com/package/ofetch/v/1.5.1) | 1.5.1 | MIT |
| [`oniguruma-parser`](https://www.npmjs.com/package/oniguruma-parser/v/0.12.2) | 0.12.2 | MIT |
| [`oniguruma-to-es`](https://www.npmjs.com/package/oniguruma-to-es/v/4.3.6) | 4.3.6 | MIT |
| [`p-limit`](https://www.npmjs.com/package/p-limit/v/7.3.3) | 7.3.3 | MIT |
| [`p-queue`](https://www.npmjs.com/package/p-queue/v/10.0.0) | 10.0.0 | MIT |
| [`package-manager-detector`](https://www.npmjs.com/package/package-manager-detector/v/1.9.0) | 1.9.0 | MIT |
| [`pagefind`](https://www.npmjs.com/package/pagefind/v/1.5.2) | 1.5.2 | MIT |
| [`parse-entities`](https://www.npmjs.com/package/parse-entities/v/4.0.2) | 4.0.2 | MIT |
| [`parse5`](https://www.npmjs.com/package/parse5/v/7.3.0) | 7.3.0 | MIT |
| [`piccolore`](https://www.npmjs.com/package/piccolore/v/0.1.3) | 0.1.3 | ISC |
| [`picocolors`](https://www.npmjs.com/package/picocolors/v/1.1.1) | 1.1.1 | ISC |
| [`picomatch`](https://www.npmjs.com/package/picomatch/v/2.3.2) | 2.3.2 | MIT |
| [`picomatch`](https://www.npmjs.com/package/picomatch/v/4.0.7) | 4.0.7 | MIT |
| [`postcss`](https://www.npmjs.com/package/postcss/v/8.5.33) | 8.5.33 | MIT |
| [`postcss-nested`](https://www.npmjs.com/package/postcss-nested/v/7.0.2) | 7.0.2 | MIT |
| [`postcss-selector-parser`](https://www.npmjs.com/package/postcss-selector-parser/v/7.1.6) | 7.1.6 | MIT |
| [`prismjs`](https://www.npmjs.com/package/prismjs/v/1.30.0) | 1.30.0 | MIT |
| [`process-ancestry`](https://www.npmjs.com/package/process-ancestry/v/0.1.0) | 0.1.0 | MIT |
| [`property-information`](https://www.npmjs.com/package/property-information/v/7.2.0) | 7.2.0 | MIT |
| [`radix3`](https://www.npmjs.com/package/radix3/v/1.1.2) | 1.1.2 | MIT |
| [`readdirp`](https://www.npmjs.com/package/readdirp/v/5.1.1) | 5.1.1 | MIT |
| [`regex`](https://www.npmjs.com/package/regex/v/6.1.0) | 6.1.0 | MIT |
| [`regex-recursion`](https://www.npmjs.com/package/regex-recursion/v/6.0.2) | 6.0.2 | MIT |
| [`regex-utilities`](https://www.npmjs.com/package/regex-utilities/v/2.3.0) | 2.3.0 | MIT |
| [`rehype-expressive-code`](https://www.npmjs.com/package/rehype-expressive-code/v/0.44.2) | 0.44.2 | MIT |
| [`rehype-raw`](https://www.npmjs.com/package/rehype-raw/v/7.0.0) | 7.0.0 | MIT |
| [`remark-directive`](https://www.npmjs.com/package/remark-directive/v/4.0.0) | 4.0.0 | MIT |
| [`resolve-pkg-maps`](https://www.npmjs.com/package/resolve-pkg-maps/v/1.0.0) | 1.0.0 | MIT |
| [`retext-smartypants`](https://www.npmjs.com/package/retext-smartypants/v/6.2.0) | 6.2.0 | MIT |
| [`rolldown`](https://www.npmjs.com/package/rolldown/v/1.2.19) | 1.2.19 | MIT |
| [`rolldown`](https://www.npmjs.com/package/rolldown/v/1.3.3) | 1.3.3 | MIT |
| [`satteri`](https://www.npmjs.com/package/satteri/v/0.10.5) | 0.10.5 | MIT |
| [`satteri`](https://www.npmjs.com/package/satteri/v/0.11.7) | 0.11.7 | MIT |
| [`sax`](https://www.npmjs.com/package/sax/v/1.6.1) | 1.6.1 | BlueOak-1.0.0 |
| [`semver`](https://www.npmjs.com/package/semver/v/7.8.5) | 7.8.5 | ISC |
| [`sharp`](https://www.npmjs.com/package/sharp/v/0.35.5) | 0.35.5 | Apache-2.0 |
| [`shiki`](https://www.npmjs.com/package/shiki/v/4.6.0) | 4.6.0 | MIT |
| [`sisteransi`](https://www.npmjs.com/package/sisteransi/v/2.0.0) | 2.0.0 | MIT |
| [`sitemap`](https://www.npmjs.com/package/sitemap/v/9.0.1) | 9.0.1 | MIT |
| [`smol-toml`](https://www.npmjs.com/package/smol-toml/v/1.9.1) | 1.9.1 | BSD-3-Clause |
| [`source-map-js`](https://www.npmjs.com/package/source-map-js/v/1.2.2) | 1.2.2 | BSD-3-Clause |
| [`space-separated-tokens`](https://www.npmjs.com/package/space-separated-tokens/v/2.0.2) | 2.0.2 | MIT |
| [`starlight-image-zoom`](https://www.npmjs.com/package/starlight-image-zoom/v/0.16.3) | 0.16.3 | MIT |
| [`starlight-links-validator`](https://www.npmjs.com/package/starlight-links-validator/v/0.27.0) | 0.27.0 | MIT |
| [`starlight-sidebar-topics`](https://www.npmjs.com/package/starlight-sidebar-topics/v/0.9.0) | 0.9.0 | MIT |
| [`std-env`](https://www.npmjs.com/package/std-env/v/4.3.0) | 4.3.0 | MIT |
| [`stringify-entities`](https://www.npmjs.com/package/stringify-entities/v/4.0.4) | 4.0.4 | MIT |
| [`supports-color`](https://www.npmjs.com/package/supports-color/v/10.2.2) | 10.2.2 | MIT |
| [`supports-hyperlinks`](https://www.npmjs.com/package/supports-hyperlinks/v/4.5.0) | 4.5.0 | MIT |
| [`svgo`](https://www.npmjs.com/package/svgo/v/4.1.0) | 4.1.0 | MIT |
| [`terminal-link`](https://www.npmjs.com/package/terminal-link/v/5.0.0) | 5.0.0 | MIT |
| [`tiny-inflate`](https://www.npmjs.com/package/tiny-inflate/v/1.0.3) | 1.0.3 | MIT |
| [`tinyclip`](https://www.npmjs.com/package/tinyclip/v/1.0.3) | 1.0.3 | MIT |
| [`tinyexec`](https://www.npmjs.com/package/tinyexec/v/1.3.1) | 1.3.1 | MIT |
| [`tinyglobby`](https://www.npmjs.com/package/tinyglobby/v/0.2.17) | 0.2.17 | MIT |
| [`tinyps`](https://www.npmjs.com/package/tinyps/v/0.5.2) | 0.5.2 | MIT |
| [`trim-lines`](https://www.npmjs.com/package/trim-lines/v/3.0.1) | 3.0.1 | MIT |
| [`trough`](https://www.npmjs.com/package/trough/v/2.2.0) | 2.2.0 | MIT |
| [`tslib`](https://www.npmjs.com/package/tslib/v/2.8.1) | 2.8.1 | 0BSD |
| [`typescript`](https://www.npmjs.com/package/typescript/v/6.0.3) | 6.0.3 | Apache-2.0 |
| [`ufo`](https://www.npmjs.com/package/ufo/v/1.6.4) | 1.6.4 | MIT |
| [`ultrahtml`](https://www.npmjs.com/package/ultrahtml/v/1.7.0) | 1.7.0 | MIT |
| [`uncrypto`](https://www.npmjs.com/package/uncrypto/v/0.1.3) | 0.1.3 | MIT |
| [`undici`](https://www.npmjs.com/package/undici/v/8.12.2) | 8.12.2 | MIT |
| [`undici-types`](https://www.npmjs.com/package/undici-types/v/7.18.2) | 7.18.2 | MIT |
| [`unified`](https://www.npmjs.com/package/unified/v/11.0.5) | 11.0.5 | MIT |
| [`unifont`](https://www.npmjs.com/package/unifont/v/1.0.3) | 1.0.3 | MIT |
| [`unist-util-find-after`](https://www.npmjs.com/package/unist-util-find-after/v/5.0.0) | 5.0.0 | MIT |
| [`unist-util-is`](https://www.npmjs.com/package/unist-util-is/v/6.0.1) | 6.0.1 | MIT |
| [`unist-util-position`](https://www.npmjs.com/package/unist-util-position/v/5.0.0) | 5.0.0 | MIT |
| [`unist-util-stringify-position`](https://www.npmjs.com/package/unist-util-stringify-position/v/4.0.0) | 4.0.0 | MIT |
| [`unist-util-visit`](https://www.npmjs.com/package/unist-util-visit/v/5.1.0) | 5.1.0 | MIT |
| [`unist-util-visit-parents`](https://www.npmjs.com/package/unist-util-visit-parents/v/6.0.2) | 6.0.2 | MIT |
| [`unstorage`](https://www.npmjs.com/package/unstorage/v/1.17.6) | 1.17.6 | MIT |
| [`url-extras`](https://www.npmjs.com/package/url-extras/v/0.1.0) | 0.1.0 | MIT |
| [`util-deprecate`](https://www.npmjs.com/package/util-deprecate/v/1.0.2) | 1.0.2 | MIT |
| [`verkit`](https://www.npmjs.com/package/verkit/v/0.5.0) | 0.5.0 | MIT |
| [`vfile`](https://www.npmjs.com/package/vfile/v/6.0.3) | 6.0.3 | MIT |
| [`vfile-location`](https://www.npmjs.com/package/vfile-location/v/5.0.3) | 5.0.3 | MIT |
| [`vfile-message`](https://www.npmjs.com/package/vfile-message/v/4.0.3) | 4.0.3 | MIT |
| [`vite`](https://www.npmjs.com/package/vite/v/8.3.8) | 8.3.8 | MIT |
| [`vitefu`](https://www.npmjs.com/package/vitefu/v/1.1.3) | 1.1.3 | MIT |
| [`web-namespaces`](https://www.npmjs.com/package/web-namespaces/v/2.0.1) | 2.0.1 | MIT |
| [`xxhash-wasm`](https://www.npmjs.com/package/xxhash-wasm/v/1.1.0) | 1.1.0 | MIT |
| [`yaml`](https://www.npmjs.com/package/yaml/v/2.9.1) | 2.9.1 | ISC |
| [`yocto-queue`](https://www.npmjs.com/package/yocto-queue/v/1.2.2) | 1.2.2 | MIT |
| [`zod`](https://www.npmjs.com/package/zod/v/4.6.7) | 4.6.7 | MIT |
| [`zwitch`](https://www.npmjs.com/package/zwitch/v/2.0.4) | 2.0.4 | MIT |
<!-- END GENERATED: npm -->

## License texts

Standard licenses are published at [spdx.org/licenses](https://spdx.org/licenses/). A license that isn't standard is reproduced here in full.

<!-- BEGIN GENERATED: license-texts -->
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
