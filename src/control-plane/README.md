# Forge Control Plane

The Forge Operations Portal is a Blazor Server application providing the management UI, GraphQL API, and MCP Server for Azure Resilience Forge.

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
│   ├── Catalog/scan-engines/  # Generated copy of the 16 scan module descriptors (written only by scripts/Sync-ScanCatalog.ps1; never edit by hand)
│   ├── Catalog/stage-modules/ # Generated copy of the stage-module descriptors (written only by scripts/Sync-StageCatalog.ps1; never edit by hand)
│   ├── Catalog/scenarios/     # Generated copy of the scenario templates (written only by scripts/Sync-StageCatalog.ps1; never edit by hand)
│   ├── Catalog/demo-results/  # Sample stage results that demo mode shows (owned by the control plane; no script writes them)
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

Drills are simulated, which is only honest in demo mode: `dr_trigger`, `dr_schedule` and their GraphQL mutations answer `BUSINESS_RULE` on any other host, because a result nobody measured must not stand for one. Run the drill pipeline to get a real one.

To put sample data in a dev Cosmos DB account instead, use the seed CLI. `--target local` only checks the file; `--target dev` writes it:

```bash
dotnet run --project Forge.ControlPlane.Seed -- load --target dev --file seed/dev-seed.example.json `
  --cosmos-account <deployed-cosmos-account-name>
```

The installer returns the deployed Cosmos account name. You can also set `FORGE_COSMOS_ACCOUNT` and omit `--cosmos-account`. The seed tool signs in with your Azure CLI identity, refuses an account or database whose name looks like production, and writes each document with the partition key its container uses (`Data/CosmosContainerFactory.cs`).

## Recorded DR Results Feed

The optional recorded-results feed is selected at startup through `IScanResultsReader`. Its sources are `demo`, `workspace` and `unconfigured`: demo mode selects demo data; a non-demo host with a configured workspace reads recorded rows; without a workspace it remains unconfigured. Configure `ScanResults:Source` (`ScanResults__Source`) and `ScanResults:WorkspaceId` (`ScanResults__WorkspaceId`); the bounded options are `ScanResults:LookbackDays`, `ScanResults:MaxRows`, `ScanResults:QueryTimeoutSeconds`, `ScanResults:CacheSeconds` and `ScanResults:MaxConcurrentQueries` (environment names use `ScanResults__`).

The workspace reader maps validated `BCDRValidationResult_CL` rows into the existing drill operations, confidence and scan-coverage shapes. `dr-validation-recorded` is the recorded operation type. Rows without `ScanEngineResults` can appear without scan coverage. Workspace failures are `Unavailable`, not empty results. The `scan-results` health check is workspace-only, appears on `/health` and does not gate `/health/ready`. The feed adds no MCP tool, GraphQL field or REST route of its own; the stage, protection and recoverability surfaces described [below](#stage-scenario-and-recoverability-surfaces) read the same source. See the [operator runbook](../../docs/runbooks/scan-results-feed.md).

## Scan Modules

A **scan module** is one switchable capability of the Scan station of a DR validation drill. The control plane knows the catalog, validates the scan entries of a manifest, resolves a scan profile and reads what a drill covered. The catalog and scan-module operations are read-only; the scan modules themselves make no Azure calls. Separately, the optional results feed reads recorded rows from a configured Log Analytics workspace. Four of the 16 descriptors name a script (one is `available` and three are `in-development`) and twelve are `planned` and name none. Demo mode shows seeded demo drills; a configured workspace source can show recorded drills in the existing surfaces.

| What | Where |
|------|-------|
| The catalog, a generated copy of `src/manifests/catalog/scan-engines/` | `Catalog/scan-engines/`, read once at startup by `ScanCatalogService` (`IScanCatalogService`). The source of truth is `src/manifests/catalog/scan-engines/`: `scripts/Sync-ScanCatalog.ps1` is the only writer of the copy, `-Check` lists a difference and exits 1, and the test `ScanCatalogParityTests` fails on drift. Never edit a file in the copy by hand |
| `spec.modules` validation | `ManifestService` judges the scan entries of a manifest's `spec.modules` when the manifest is validated, created or published (`ScanModuleValidation`; the YAML is read by `ScanModuleYaml` with no anchors, aliases, merge keys or tags). Keys that are not scan entries pass through. A manifest is read only when its text has the key `modules` (plain, in single or double quotes, or as the complex key `? modules`; a spelling that only YAML decoding reveals, such as `"m\x6fdules"` or a complex key written as a literal or folded block scalar (`? >-` and `modules` on the next line), is not seen); one with no `spec.modules` mapping is not changed, except that a syntax error, a nesting beyond 16 levels or a read that takes more than 5 seconds is refused wherever the key was seen. At most 20 messages are listed, followed by one that says how many more were left out; the typo warnings of a resolved profile (`scan_profile_resolve`, `scanProfile`) are limited the same way, while `passThroughKeys` lists every key. The answer for a manifest text is remembered (`ScanModulesMemo`: at most 16 texts and 2,000,000 characters, least recently used first; an answer cut short by the 5 second read limit is never kept), so a manifest that is resolved again is not parsed again. The partial schema `src/manifests/schema/bcdr-manifest.schema.json` describes only this block; the full manifest schema is not implemented |
| MCP tools (read-only) | `scan_module_list`, `scan_module_get`, `scan_profile_resolve` (`Mcp/Tools/ScanTools.cs`) and `dr_scan_coverage` (`Mcp/Tools/DrTools.cs`) |
| GraphQL fields | `scanModules` (paged, with a total count), `scanModule`, `scanProfile` and `drScanCoverage` (`GraphQL/Queries/ScanQueries.cs`); `scanProfile` and `manifestValidation` each weigh 100 in HotChocolate's cost analysis (`GraphQL/ManifestResolutionCost.cs`; the limit is 1,000), so one request carries at most ten of them and the eleventh is refused with `HC0047` |
| Manifest Designer panel | `Components/ScanModulesPanel.razor`: the profile of a CELL type with each entry's source, and a snippet to paste into the manifest. It never writes the manifest |
| DR Reports coverage view | `Pages/Blades/ScanCoverageBlade.razor` with `Components/ScanCoverageGrid.razor`, opened from the Scan coverage column |

The tool `scan_module_list` takes a `limit` up to 100, while the GraphQL field `scanModules` serves at most 50 per page (the page-size ceiling of HotChocolate's paging): that is a difference, not a defect. Coverage comes from `IDrValidationService.GetScanCoverageAsync`. In demo mode, only the seeded drills `op-001`, `op-003` and `op-004` carry sample coverage and every other seeded success answers that it has no scan coverage. Outside demo mode, a configured recorded-results reader can map `ScanEngineResults` from workspace rows into the same coverage shape; rows without that payload remain visible without invented coverage. The scan-module operator steps are in the [scan configuration runbook](../../docs/runbooks/scan-engine-configuration.md), and recorded-result setup is in the [recorded-results runbook](../../docs/runbooks/scan-results-feed.md).

## Stage, scenario and recoverability surfaces

A **stage module** is one step of a drill. Its descriptor names its stage, class, prerequisites, options, cost meters and the roles it needs; the scan modules above are the modules of stage `scan`, and the other stages have their own descriptors. A **scenario template** is a bounded overlay of module entries for a named purpose, such as a ransomware response or a scheduled validation drill. Everything on this page is read-only: nothing writes a manifest, sends a request to Azure, or computes a score or a measured value.

| What | Where |
|------|-------|
| The catalogs, generated copies of `src/manifests/catalog/stage-modules/` and `src/manifests/catalog/scenarios/` | `Catalog/stage-modules/` and `Catalog/scenarios/`, read once at startup by `StageModuleCatalogService` and `ScenarioService`, so a descriptor or a template that breaks a rule stops the app with its file name. The source of truth is `src/manifests/`: `scripts/Sync-StageCatalog.ps1` is the only writer of the copies, `-Check` lists a difference and exits 1, and the test `StageCatalogParityTests` fails on drift. Never edit a file in a copy by hand |
| Resolvers | `StageProfileResolver` and `ScenarioResolver` are pure over the two catalogs and give the same rows, diff and cost summary that the PowerShell resolver gave for the same input. The PowerShell resolver is in `src/scripts/dr-pipeline` (`StageProfile.psm1` and `ScenarioTemplate.psm1`), built and tested offline and not yet validated live; the golden files it wrote are in `tests/stage-surfaces/fixtures/expected`, and the tests prove that the C# resolvers reproduce them |
| Results read model | `IStageResultsService` projects the recorded-results reader (see above) into stage evidence, protection-posture and recoverability views. It never selects another source, recomputes a score or a measured value, or creates sample data outside demo mode. `ScanResultsSourceBadge` names the source (`demo`, `workspace` or `unconfigured`), and an unavailable workspace stays an unavailable result with a safe public reason. The sample results of demo mode are in `Catalog/demo-results/` |
| MCP tools (read-only) | `stage_module_list`, `stage_module_get`, `stage_profile_resolve` (`Mcp/Tools/StageTools.cs`), `scenario_list`, `scenario_resolve` (`Mcp/Tools/ScenarioTools.cs`), `protection_posture_get` (`Mcp/Tools/ProtectionTools.cs`), `dr_run_evidence` and `dr_recoverability_list` (`Mcp/Tools/DrTools.cs`); the live catalog is the `platform_capabilities` tool |
| GraphQL fields | `stageModules`, `stageModule`, `stageProfile`, `scenarios`, `protectionPosture`, `drRunEvidence` and `drRecoverability` (`GraphQL/Queries/StageQueries.cs`); there is no field that resolves a scenario |
| Manifest Designer panel | `Components/ScenarioTemplatePicker.razor` previews the applicability, the diff, the conflicts, the prerequisites and the cost meters of a scenario, and then offers a snippet to paste into the manifest. It never writes the manifest |
| Recoverability page | `/recoverability` renders `Pages/Blades/RecoverabilityBlade.razor` over the selected source. Its workload rows exist only in demo data, because a workspace has no protection-posture inventory yet. Optional links to a Grafana dashboard and a Power BI report come from `Rollups__GrafanaUrl` and `Rollups__PowerBiUrl`; the dashboard is an importable file, and the report is a link to a customer-configured report with nothing embedded |

## Running Tests

```bash
# Unit and page render tests
dotnet test tests/Forge.ControlPlane.Tests

# With verbose output
dotnet test tests/Forge.ControlPlane.Tests --verbosity normal

# With code coverage (Cobertura XML under tests/Forge.ControlPlane.Tests/TestResults/)
dotnet test tests/Forge.ControlPlane.Tests --collect:"XPlat Code Coverage"
```

The tests use xUnit v3, bUnit and Moq. They run through VSTest (the `xunit.v3.mtp-off` package), so `--filter` and `--collect` work as before. Pass `TestContext.Current.CancellationToken` to async calls so a cancelled run stops them; analyzer xUnit1051 enforces this. CI publishes the coverage table in the `CI — .NET` job summary.

The app reads the time through an injected `TimeProvider` (`TimeProvider.System`), so tests decide what time it is. Page tests share a `FakeTimeProvider` (`PageTestBase.Clock`) and advance it to fire polls, delays and expiry without sleeping; service tests pass their own (`Services/ClockDependentBehaviourTests.cs`). Two clock reads are left on purpose: model defaults such as `CreatedAt = DateTimeOffset.UtcNow`, which apply only when a caller doesn't set the time, and the MCP workflows' `Stopwatch` timings, which measure real elapsed time.

The build enables the recommended .NET analyzer rules (`AnalysisLevel` in `Directory.Build.props`), and CI's `-warnaserror` turns any hit into an error. Test names keep their `Method_Scenario_Expected` underscores (CA1707 is off for tests in `.editorconfig`).

## Docker

```bash
# Build the container image
docker build -t forge-control-plane -f Dockerfile .

# Run locally the way the deployed demo runs (Staging + demo mode)
docker run -p 8080:8080 -e ASPNETCORE_ENVIRONMENT=Staging -e Forge__DemoMode=true forge-control-plane
```

## Environment Configuration

| Variable | Description | Default |
|----------|-------------|---------|
| `ASPNETCORE_ENVIRONMENT` | `Development` (local only) / `Staging` / `Production` | `Production` |
| `Forge__DemoMode` | Demo mode: in-memory sample data, every admitted request signed in with demo `platform.admin` and `operator` roles, scenario and brand pickers. Refused in `Production`. Every caller is an administrator, so a deployed demo needs a gate in front of it: either built-in authentication, or the sealed ingress that `infra/control-plane.bicep` sets up (`demoAllowedIpRanges`) | `false` (`true` in Development via `appsettings.Development.json`) |
| `Forge__Scenario` | Demo scenario loaded at startup in demo mode | `default` |
| `Forge__Scoring__Engine` | Selects the engine for a control-plane operation without a stored confidence result. `interim` keeps the existing simulated formula; `v2` uses the C# ScoreV2 implementation and simulated `forge-timer` inputs. A stored result is returned as recorded under either setting. | `interim` |
| `ScanResults__Source` | Empty, `demo` or `workspace`; empty selects `demo` in demo mode and `workspace` only when a non-demo host also has a workspace ID | _(empty)_ |
| `ScanResults__WorkspaceId` | Workspace GUID for recorded `BCDRValidationResult_CL` queries; the Bicep deployment supplies it from the external workspace resource ID | _(empty)_ |
| `ScanResults__LookbackDays` | Query lookback | `30` (`1`-`90`) |
| `ScanResults__MaxRows` | Maximum rows returned by one list query | `50` (`1`-`100`) |
| `ScanResults__QueryTimeoutSeconds` | Per-query timeout | `30` (`5`-`120`) |
| `ScanResults__CacheSeconds` | In-process cache duration; zero disables caching | `30` (`0`-`300`) |
| `ScanResults__MaxConcurrentQueries` | Concurrency cap for workspace queries | `4` (`1`-`8`) |
| `Rollups__GrafanaUrl` | Optional absolute HTTPS URL of a Grafana dashboard that the Recoverability page links to (the importable dashboard is `src/manifests/catalog/rollups/grafana/forge-recoverability.dashboard.json`). A value that is not an absolute HTTPS URL without credentials is ignored and logged once | _(unset: no link)_ |
| `Rollups__PowerBiUrl` | Optional absolute HTTPS URL of a Power BI report that the Recoverability page links to. Forge links to it and never embeds it. Validated like the Grafana URL | _(unset: no link)_ |
| `Forge__Auth__PlatformSignIn` | The app runs behind Container Apps built-in authentication: demo mode signs in the identity it passes (`X-MS-CLIENT-PRINCIPAL`) with the demo roles, treats requests without it as anonymous, and sign-out ends the platform session. Turn on only together with built-in authentication | `false` |
| `Forge__Licensing__ChartsEdition` | The ApexCharts license your organization holds for the portal's charts, shown on the admin-only Licenses page: `Community`, `Commercial` or `Oem`. Forge doesn't verify it: the bundled ApexCharts.js has no license key. Bicep: `chartsLicenseEdition`. An unknown value stops the app at startup. The public terms are summarized in the [third-party licenses page](../../site/src/content/docs/manual/reference/third-party-licenses.md) | `Community` |
| `AzureAd__Domain` | Directory domain shown in the account menu, for example `contoso.onmicrosoft.com` | _(optional)_ |
| `CosmosDb__Endpoint` | Cosmos DB endpoint used with `DefaultAzureCredential` / managed identity (preferred outside demo mode) | _(required without demo mode unless `ConnectionStrings__CosmosDb` is set)_ |
| `ConnectionStrings__CosmosDb` | Cosmos DB connection-string fallback for local/dev scenarios | _(optional when `CosmosDb__Endpoint` is set)_ |
| `CosmosDb__DatabaseName` | Cosmos DB database name | `forge-control-plane` |
| `AzureAd__Instance` | Entra ID instance URL | _(required without demo mode)_ |
| `AzureAd__TenantId` | Entra ID tenant ID. Outside demo mode, authenticated principals without this exact tenant ID are rejected before authorization. | _(required without demo mode)_ |
| `AzureAd__ClientId` | App registration client ID | _(required without demo mode)_ |
| `AzureAd__ClientCredentials__0__SourceType` | `SignedAssertionFromManagedIdentity`, so the OIDC sign-in and token redemption use the Azure host identity without a client secret | `control-plane.bicep` sets it outside demo mode |
| `AzureAd__ClientCredentials__0__ManagedIdentityClientId` | Client ID of the user-assigned managed identity trusted by the Entra app's federated credential | `control-plane.bicep` sets it outside demo mode |
| `APPLICATIONINSIGHTS_CONNECTION_STRING` | App Insights connection. When set, traces, metrics and logs go to Azure Monitor, including the MCP workflow spans and the Blazor, sign-in, GraphQL and MCP SDK instrumentation (`ForgeTelemetry.cs`) | _(optional)_ |
| `DataProtection__BlobUri` | Blob that holds the shared Data Protection key ring, for example `https://<account>.blob.core.windows.net/dataprotection-keys/keys.xml`. Set together with `DataProtection__KeyUri` (Bicep: `persistDataProtectionKeys`) | _(unset: keys stay with each container)_ |
| `DataProtection__KeyUri` | Key Vault key that wraps the key ring, for example `https://<vault>.vault.azure.net/keys/forge-dataprotection` | _(unset)_ |

The corresponding configuration key is `Forge:Scoring:Engine`. ScoreV2 shares the PowerShell definition and fixture suite, but the control-plane input source is simulated; this setting does not recompute recorded workspace results.

### What persists outside demo mode

The six core control-plane aggregates now select Cosmos-backed services outside demo mode; the implementation is offline-validated and has not yet run against a live Cosmos account.

- **Stored** (survives a restart, revision, or scale-out when Cosmos is reachable): customers, CELLs, manifests, plug-in instances and their audit log, clean-room sessions and attestation state, drill operations, and the partner/capability catalog.
- **No silent fallback**: outside demo mode a store failure is reported as `UNAVAILABLE`; the in-memory implementations are selected only in demo mode.
- **Provider-bound operations fail closed**: recovery activation is a durable `activating` request without a provisioned-identity claim; attestation, restore-point selection, and post-recovery verification return `BUSINESS_RULE` until a recovery evidence provider exists. Plug-in registration has no synthetic heartbeat, restart remains `restarting`, and connection testing is refused until a provider can measure the connection.
- **Other persisted state**: the manifest signing key (Key Vault), sealed manifests (Blob seal store), and partner brand packages (Blob, when `BlobStorage` is configured).
- **Still required before the first non-demo customer**: live Entra sign-in with the bootstrap's managed-identity federation, a production identity and approval model, customer-facing delegated-role/per-customer authorization, live Cosmos restart and scale-out evidence, and a real restore/evidence provider. The one configured-tenant Forge role boundary and the credential-free bootstrap path are implemented and offline-validated.
- **Sample data, demo mode only**: the agent catalog, the Memory Explorer and the Security Copilot investigation hold sample entries or a canned answer only in demo mode. On any other host the first two start empty, `forensics_investigate` answers `BUSINESS_RULE`, and the Agents, Memory and Quarantine pages are left out of the navigation and the command palette.

### Keys, sessions and the VNet prerequisite

- **Data Protection keys** protect antiforgery tokens, sign-in cookies, and the state Blazor hands from prerendering to the circuit or keeps for a paused circuit. With both `DataProtection__*` settings, every replica and revision shares one key ring in Blob Storage, wrapped by a Key Vault key (`ForgeDataProtection.cs`); setting only one, or a non-https URI, stops the app at startup. Without them, keys stay with each container: sign-ins and forms don't survive a restart or a deployment, and sticky sessions keep each browser on its replica.
- **Circuit state persistence** (.NET 10): when a circuit is paused or evicted, the Manifest Designer's unsaved manifest and the onboarding wizard's answers and step are kept (`[PersistentState]`), and the reconnect dialog's resume restores them. They're held in memory on the replica (up to 1,000 circuits for 2 hours), so they don't survive scale-in, scale to zero or a deployment.
- **Prerequisite for real deployments**: the shared key ring, a distributed circuit store (HybridCache on Redis) and the non-demo data path (Cosmos DB, Key Vault, seal storage) all need private network access, because policy disables public network access on those services. That takes a VNet-integrated Container Apps environment with private endpoints. The dev demo has neither, so it runs in demo mode with per-container keys.

## Authentication

- **Demo mode** (`Forge__DemoMode=true`): no app login. Every request that reaches the app is signed in with the `platform.admin` and `operator` roles. Locally that is a synthetic demo operator. A deployed demo is gated by its ingress: `infra/control-plane.bicep` seals it by default (one Allow rule for an address nobody has, so every request is refused), lets through only the `demoAllowedIpRanges` you give it, and resets the rules on every deployment. To open it for a session, add your address next to the sealed rule with `az containerapp ingress access-restriction set --rule-name me --ip-address <your-ip>/32 --action Allow`, and remove that rule with `... access-restriction remove --rule-name me` afterwards; leave the sealed rule alone, because a Container App with no rules at all is open to the internet. Behind Container Apps built-in authentication, set `Forge__Auth__PlatformSignIn=true` instead, so it signs in the person or app that Easy Auth admitted, and a request without that identity is anonymous. Never put real customer data in it.
- **Real deployments**: Microsoft Entra ID through `Microsoft.Identity.Web`, configured by the `AzureAd__*` settings (`ForgeAuthentication.cs`):
  - **Portal**: people sign in with OpenID Connect, then hold a session cookie. A signed-in user who lacks a page's role sees `/access-denied`.
  - **Agents and API clients**: `/mcp`, `/graphql` and `/ws/events` accept only `Authorization: Bearer` Entra ID access tokens issued for the app registration (audience `AzureAd__ClientId`; request the scope `api://<client-id>/.default`). Portal cookies don't work there, so no cross-site request can ride on a browser session. A 401 from `/mcp` points to the RFC 9728 protected resource metadata, which names Entra ID as the authorization server, so MCP clients can sign in on their own.
  - Every other endpoint requires a signed-in caller with a Forge role, except the explicitly anonymous health probes, `/.well-known/forge.json`, `/api/health/auth`, static assets, sign-out and error/not-found pages.
  - Outside demo mode, the principal's Entra tenant id must exactly match `AzureAd__TenantId`. Missing or different tenant ids are treated as unauthenticated before role authorization.

Entra ID app roles (`ForgeRoles.cs`; mutations need `platform.admin`, while read tools accept `operator` or above):

| Role | Grants |
|------|--------|
| `platform.admin` | Everything: GraphQL mutations, admin pages, and the state-changing MCP tools |
| `operator` | Read access, including the read-only MCP tools and the Memory page |
| `Forge.Automation` | Application-only role for pipelines and other unattended callers: the same read access as `operator`, never a mutation |
| _(signed in, no role)_ | No protected access; the portal sends the caller to access denied and bearer endpoints return `401`/`403` |

MCP `tools/list` is reachable only to callers with a Forge role, then shows only the tools those roles allow. Every tool declares the MCP `readOnlyHint`, `destructiveHint` and `idempotentHint` annotations, so agents can ask before a destructive call.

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
