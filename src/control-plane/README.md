# Forge Control Plane

The Forge Operations Portal is a Blazor Server application providing the management UI, GraphQL API, and MCP server for Azure Resilience Forge.

## Prerequisites

- [.NET 10 SDK](https://dotnet.microsoft.com/download/dotnet/10.0)
- [Azure CLI](https://learn.microsoft.com/en-us/cli/azure/install-azure-cli) (for production mode)
- [Docker](https://www.docker.com/) (optional — for containerised deployment)

## Project Structure

```
src/control-plane/
├── src/Forge.ControlPlane/    # Main application
│   ├── Pages/                 # Blazor pages (16 pages)
│   ├── Components/            # Reusable Blazor components
│   ├── Shared/                # Layout, NavMenu
│   ├── Models/                # Domain records
│   ├── Services/              # Business logic (interfaces + implementations)
│   ├── Data/                  # Cosmos DB repository
│   ├── GraphQL/               # Hot Chocolate resolvers
│   ├── Mcp/                   # MCP Server tools & workflows
│   ├── Events/                # WebSocket event hub
│   ├── ForgeDataProtection.cs # Data Protection key ring: per container, or shared in Blob Storage + Key Vault
│   └── ForgeTelemetry.cs      # OpenTelemetry: exported sources and meters, GraphQL tracing
├── Forge.ControlPlane.Seed/   # Seed CLI: loads a seed file (seed/) into a dev Cosmos DB account
├── tests/                     # bUnit + integration tests
├── infra/                     # Bicep infrastructure
├── Directory.Build.props      # Shared settings: net10.0, nullable, implicit usings, NuGet audit, analyzer level
├── Directory.Packages.props   # Every package version (Central Package Management)
└── Dockerfile                 # Container build (runs as the base image's non-root app user)
```

Package versions are centrally managed: add a `<PackageVersion>` to `Directory.Packages.props` and a versionless `<PackageReference>` to the project. The solution is `AzureResilienceForge.slnx` at the repository root.

## Quick Start (Local Development)

```bash
# Clone and navigate
cd src/control-plane

# Restore and run (Development: demo mode — in-memory sample data, demo sign-in)
dotnet run --project src/Forge.ControlPlane

# The portal is available at:
#   Blazor UI:  https://localhost:5001
#   GraphQL:    https://localhost:5001/graphql
#   MCP:        https://localhost:5001/mcp  (Streamable HTTP)
#   Health:     https://localhost:5001/health
#   Discovery:  https://localhost:5001/.well-known/forge.json
```

## Sample Data

Demo mode serves built-in sample scenarios (`Services/DemoScenarios.cs`): customers, CELLs, operations, plugins, manifests and clean-room sessions. `Forge__Scenario` picks the scenario loaded at startup, and the header's scenario picker switches it while the app runs, for everyone using that deployment.

To put sample data in a dev Cosmos DB account instead, use the seed CLI. `--target local` only checks the file; `--target dev` writes it:

```bash
dotnet run --project Forge.ControlPlane.Seed -- load --target dev --file seed/dev-seed.example.json
```

It signs in with your Azure CLI identity, refuses an account or database whose name looks like production, and writes each document with the partition key its container uses (`Data/CosmosContainerFactory.cs`).

## Running Tests

```bash
# Unit and page render tests
dotnet test tests/Forge.ControlPlane.Tests

# With verbose output
dotnet test tests/Forge.ControlPlane.Tests --verbosity normal

# With code coverage (Cobertura XML under tests/Forge.ControlPlane.Tests/TestResults/)
dotnet test tests/Forge.ControlPlane.Tests --collect:"XPlat Code Coverage"
```

The tests use xUnit v3, bUnit and Moq. They run through VSTest (the `xunit.v3.mtp-off` package), so `--filter` and `--collect` work as before. Pass `TestContext.Current.CancellationToken` to async calls so a cancelled run stops them; analyzer xUnit1051 enforces this. CI publishes the coverage table in the `CI - .NET` job summary.

The app reads the time through an injected `TimeProvider` (`TimeProvider.System`), so tests decide what time it is. Page tests share a `FakeTimeProvider` (`PageTestBase.Clock`) and advance it to fire polls, delays and expiry without sleeping; service tests pass their own (`Services/ClockDependentBehaviourTests.cs`). Two clock reads are left on purpose: model defaults such as `CreatedAt = DateTimeOffset.UtcNow`, which apply only when a caller doesn't set the time, and the MCP workflows' `Stopwatch` timings, which measure real elapsed time.

The build enables the recommended .NET analyzer rules (`AnalysisLevel` in `Directory.Build.props`), and CI's `-warnaserror` turns any hit into an error. Test names keep their `Method_Scenario_Expected` underscores (CA1707 is off for tests in `.editorconfig`).

## Docker

```bash
# Build the container image
docker build -t forge-control-plane -f Dockerfile .

# Run locally the way the deployed demo runs (Staging + demo mode)
docker run -p 8080:8080 -e ASPNETCORE_ENVIRONMENT=Staging -e Forge__DemoMode=true forge-control-plane
```

The image carries the third-party notices, with the text of every license the app's packages use, at `/app/THIRD-PARTY-NOTICES.md` (the file is [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) in this folder). `scripts/Update-ThirdPartyNotices.ps1` at the repository root regenerates it, and CI checks that the built image has it.

## Environment Configuration

| Variable | Description | Default |
|----------|-------------|---------|
| `ASPNETCORE_ENVIRONMENT` | `Development` (local only) / `Staging` / `Production` | `Production` |
| `Forge__DemoMode` | Demo mode: in-memory sample data, every request signed in as `platform.admin`, scenario and brand pickers. Refused in `Production`. Every caller is an administrator, so a deployed demo needs a gate in front of it: either built-in authentication, or the sealed ingress that `infra/control-plane.bicep` sets up (`demoAllowedIpRanges`) | `false` (`true` in Development via `appsettings.Development.json`) |
| `Forge__Scenario` | Demo scenario loaded at startup in demo mode | `default` |
| `Forge__Auth__PlatformSignIn` | The app runs behind Container Apps built-in authentication: demo mode signs in the identity it passes (`X-MS-CLIENT-PRINCIPAL`) with the demo roles, treats requests without it as anonymous, and sign-out ends the platform session. Turn on only together with built-in authentication | `false` |
| `Forge__Licensing__ChartsEdition` | The ApexCharts license your organization holds for the portal's charts, shown on the admin-only Licenses page: `Community` (free, for organizations under $2 million USD, counting their parent company and affiliates), `Commercial` or `Oem`. Forge doesn't verify it: the bundled ApexCharts.js has no license key. Bicep: `chartsLicenseEdition`. An unknown value stops the app at startup. See [Third-party licenses](../../site/src/content/docs/manual/reference/third-party-licenses.md) | `Community` |
| `AzureAd__Domain` | Directory domain shown in the account menu, for example `contoso.onmicrosoft.com` | _(optional)_ |
| `ConnectionStrings__CosmosDb` | Cosmos DB connection string | _(required without demo mode)_ |
| `CosmosDb__DatabaseName` | Cosmos DB database name | `forge-control-plane` |
| `AzureAd__Instance` | Entra ID instance URL | _(required without demo mode)_ |
| `AzureAd__TenantId` | Entra ID tenant ID | _(required without demo mode)_ |
| `AzureAd__ClientId` | App registration client ID | _(required without demo mode)_ |
| `APPLICATIONINSIGHTS_CONNECTION_STRING` | App Insights connection. When set, traces, metrics and logs go to Azure Monitor, including the MCP workflow spans and the Blazor, sign-in, GraphQL and MCP SDK instrumentation (`ForgeTelemetry.cs`) | _(optional)_ |
| `DataProtection__BlobUri` | Blob that holds the shared Data Protection key ring, for example `https://<account>.blob.core.windows.net/dataprotection-keys/keys.xml`. Set together with `DataProtection__KeyUri` (Bicep: `persistDataProtectionKeys`) | _(unset: keys stay with each container)_ |
| `DataProtection__KeyUri` | Key Vault key that wraps the key ring, for example `https://<vault>.vault.azure.net/keys/forge-dataprotection` | _(unset)_ |

### Keys, sessions and the VNet prerequisite

- **Data Protection keys** protect antiforgery tokens, sign-in cookies, and the state Blazor hands from prerendering to the circuit or keeps for a paused circuit. With both `DataProtection__*` settings, every replica and revision shares one key ring in Blob Storage, wrapped by a Key Vault key (`ForgeDataProtection.cs`); setting only one, or a non-https URI, stops the app at startup. Without them, keys stay with each container: sign-ins and forms don't survive a restart or a deployment, and sticky sessions keep each browser on its replica.
- **Circuit state persistence** (.NET 10): when a circuit is paused or evicted, the Manifest Designer's unsaved manifest and the onboarding wizard's answers and step are kept (`[PersistentState]`), and the reconnect dialog's resume restores them. They're held in memory on the replica (up to 1,000 circuits for 2 hours), so they don't survive scale-in, scale to zero or a deployment.
- **Prerequisite for real deployments**: the shared key ring, a distributed circuit store (HybridCache on Redis) and the non-demo data path (Cosmos DB, Key Vault, seal storage) all need private network access, because policy disables public network access on those services. That takes a VNet-integrated Container Apps environment with private endpoints. The dev demo has neither, so it runs in demo mode with per-container keys.

## Authentication

- **Demo mode** (`Forge__DemoMode=true`): no app login. Every request that reaches the app is signed in with the `platform.admin` and `operator` roles. Locally that is a synthetic demo operator. A deployed demo is gated by its ingress: `infra/control-plane.bicep` seals it by default (one Allow rule for an address nobody has, so every request is refused), lets through only the `demoAllowedIpRanges` you give it, and resets the rules on every deployment. To open it for a session, add your address next to the sealed rule with `az containerapp ingress access-restriction set --rule-name me --ip-address <your-ip>/32 --action Allow`, and remove that rule with `... access-restriction remove --rule-name me` afterwards; leave the sealed rule alone, because a Container App with no rules at all is open to the internet. Behind Container Apps built-in authentication, set `Forge__Auth__PlatformSignIn=true` instead, so it signs in the person or app that Easy Auth admitted, and a request without that identity is anonymous. Never put real customer data in it.
- **Real deployments**: Microsoft Entra ID through `Microsoft.Identity.Web`, configured by the `AzureAd__*` settings (`ForgeAuthentication.cs`):
  - **Portal**: people sign in with OpenID Connect, then hold a session cookie. A signed-in user who lacks a page's role sees `/access-denied`.
  - **Agents and API clients**: `/mcp`, `/graphql` and `/ws/events` accept only `Authorization: Bearer` Entra ID access tokens issued for the app registration (audience `AzureAd__ClientId`; request the scope `api://<client-id>/.default`). Portal cookies don't work there, so no cross-site request can ride on a browser session. A 401 from `/mcp` points to the RFC 9728 protected resource metadata, which names Entra ID as the authorization server, so MCP clients can sign in on their own.
  - Every other endpoint needs a signed-in caller, except the health probes, `/.well-known/forge.json`, `/api/health/auth`, static assets and the error page.

Entra ID app roles (`ForgeRoles.cs`: mutations need `platform.admin`, read tools need `operator` or above):

| Role | Grants |
|------|--------|
| `platform.admin` | Everything: GraphQL mutations, admin pages, and the state-changing MCP tools |
| `operator` | Read access, including the read-only MCP tools and the Memory page |
| `Forge.Automation` | Application-only role for pipelines and other unattended callers: the same read access as `operator`, never a mutation |
| _(signed in, no role)_ | Dashboard pages and GraphQL queries only |

MCP `tools/list` shows a caller only the tools its roles allow, and every tool declares the MCP `readOnlyHint`, `destructiveHint` and `idempotentHint` annotations, so agents can ask before a destructive call.

The header's **account menu** (Azure portal style) shows who is signed in: name, sign-in name, directory (`AzureAd__Domain` and tenant ID), object ID, how they signed in, and roles. It is display only. Sign-out goes through `/.auth/logout` behind Container Apps built-in authentication, or through an antiforgery-protected `POST /account/sign-out` with the app's own Entra ID sign-in; the local demo operator has none.

## Endpoints

| Endpoint | Protocol | Description |
|----------|----------|-------------|
| `/` | HTTP | Blazor Server UI |
| `/graphql` | HTTP | Hot Chocolate GraphQL API (bearer token). The Nitro IDE and schema introspection are available only in Development and demo mode |
| `/mcp` | Streamable HTTP | MCP Server for AI agents (bearer token; tools filtered by role) |
| `/.well-known/oauth-protected-resource/mcp` | HTTP | RFC 9728 protected resource metadata for `/mcp` (real deployments) |
| `/ws/events` | WebSocket | Real-time event hub (bearer token) |
| `/api/health/auth` | HTTP | Reports whether the caller's token (or the demo sign-in) authenticates, and its tenant; never challenges |
| `/account/sign-out` | HTTP POST | Ends the app's Entra ID sign-in (real deployments; antiforgery token required) |
| `/health` | HTTP | All health checks (smoke tests, Traffic Manager, availability test) |
| `/health/live` | HTTP | Liveness probe: the process answers (no dependency checks) |
| `/health/ready` | HTTP | Readiness probe: dependencies answer (Cosmos DB outside demo mode) |
| `/.well-known/forge.json` | HTTP | Agent discovery surface |
