using Azure.Identity;
using Azure.Monitor.Query;
using Azure.Monitor.OpenTelemetry.AspNetCore;
using Azure.Storage.Blobs;
using Forge.ControlPlane;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Mcp;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Azure.Cosmos;
using Microsoft.AspNetCore.Diagnostics.HealthChecks;
using Microsoft.Extensions.Diagnostics.HealthChecks;
using Microsoft.Extensions.Options;
using Microsoft.FluentUI.AspNetCore.Components;
using Microsoft.Identity.Web;
using Forge.ControlPlane.GraphQL;

var builder = WebApplication.CreateBuilder(args);

// ---------------------------------------------------------------------------
// Demo mode — an explicit setting, not the environment name: it picks
// the in-memory backends, demo sign-in and demo scenario seeding below. On in
// Development via appsettings.Development.json; refused in Production.
// ---------------------------------------------------------------------------
var forgeSection = builder.Configuration.GetSection(ForgeOptions.SectionName);
var forgeOptions = forgeSection.Get<ForgeOptions>() ?? new ForgeOptions();
forgeOptions.EnsureAllowedIn(builder.Environment);
forgeOptions.Licensing.EnsureValid();
var demoMode = forgeOptions.DemoMode;
builder.Services.Configure<ForgeOptions>(forgeSection);
var scanResultsSection = builder.Configuration.GetSection(ScanResultsOptions.SectionName);
var scanResultsOptions = scanResultsSection.Get<ScanResultsOptions>() ?? new ScanResultsOptions();
var scanResultsSource = scanResultsOptions.ResolveSource(demoMode);
builder.Services.Configure<ScanResultsOptions>(scanResultsSection);
builder.Services.AddSingleton(scanResultsOptions);
builder.Services.Configure<RollupLinkOptions>(builder.Configuration.GetSection(RollupLinkOptions.SectionName));
builder.Services.AddSingleton<IPostConfigureOptions<RollupLinkOptions>, RollupLinkOptionsSetup>();

// One credential for every Azure SDK client: in Azure, control-plane.bicep sets AZURE_CLIENT_ID
// (the user-assigned managed identity) and AZURE_TOKEN_CREDENTIALS=prod; locally it falls back to
// developer sign-in. Demo mode creates no Azure clients.
var azureCredential = new DefaultAzureCredential();

if (scanResultsSource == ScanResultsSources.Workspace)
{
    builder.Services.AddSingleton(_ => new LogsQueryClient(azureCredential));
    builder.Services.AddSingleton<ScanResultsQueryBuilder>();
    builder.Services.AddSingleton<ScanResultsRowParser>();
    builder.Services.AddSingleton<IScanResultsQueryRunner, LogsQueryScanResultsRunner>();
    builder.Services.AddSingleton<IScanResultsReader>(services => new WorkspaceScanResultsReader(
        new WorkspaceScanResultsReaderDependencies
        {
            Runner = services.GetRequiredService<IScanResultsQueryRunner>(),
            Builder = services.GetRequiredService<ScanResultsQueryBuilder>(),
            Parser = services.GetRequiredService<ScanResultsRowParser>(),
            Options = services.GetRequiredService<ScanResultsOptions>(),
            Clock = services.GetRequiredService<TimeProvider>(),
            Logger = services.GetRequiredService<ILogger<WorkspaceScanResultsReader>>(),
        }));
}
else if (scanResultsSource == ScanResultsSources.Demo)
{
    builder.Services.AddSingleton<IScanResultsReader, DemoScanResultsReader>();
}
else
{
    builder.Services.AddSingleton<IScanResultsReader, UnconfiguredScanResultsReader>();
}

// The GraphQL IDE (Nitro) and schema introspection are for local development and the public demo.
var graphQLToolsEnabled = demoMode || builder.Environment.IsDevelopment();

// ---------------------------------------------------------------------------
// Blazor Server + Fluent UI
// ---------------------------------------------------------------------------
builder.Services.AddRazorComponents()
    .AddInteractiveServerComponents();

// One key ring for antiforgery, sign-in cookies and persisted component state; shared across replicas
// and revisions when DataProtection:BlobUri and DataProtection:KeyUri are set (ForgeDataProtection.cs).
builder.Services.AddForgeDataProtection(builder.Configuration, azureCredential);

builder.Services.AddFluentUIComponents(config =>
{
    // Fluent UI 4 gave every FluentStack a 10px gap; 5 leaves it unset. Keep the v4 spacing.
    config.DefaultStyles.FluentStackHorizontalGap = "10px";
    config.DefaultStyles.FluentStackVerticalGap = "10px";
    // Fluent UI 4 drew icons in the brand colour unless told otherwise; 5 uses the text colour.
    config.DefaultValues.ForAny<FluentIcon<Icon>>().Set(p => p.Color, Color.Primary);
    config.Toast.MaxToastCount = 5;
});

// ---------------------------------------------------------------------------
// Data Services — separated service implementations with business logic.
// Demo mode is process-local by design; every other host uses the Cosmos adapters.
// ---------------------------------------------------------------------------
// One clock for every service, page, tool and timer, so tests can drive time (FakeTimeProvider).
builder.Services.AddSingleton(TimeProvider.System);
// The input of ScoreV2 for a simulated operation: the control plane scores demo operations only, and a recorded
// result is shown as recorded, so nothing here reads the results of a workspace.
builder.Services.AddSingleton<IScoreInputSource, SimulatedScoreInputSource>();
// The scan catalog is read once, here, so a descriptor that can't be read stops the app at startup with its file name
// instead of failing the first call that needs it.
var scanCatalog = ScanCatalogService.FromDefaultDirectory();
builder.Services.AddSingleton<IScanCatalogService>(scanCatalog);
// The stage-module catalog (the descriptors of the other stages and the scan modules above) is read once for the same reason, and the
// results read model puts the stage columns of the one results reader (above) in front of the tools, the pages and the GraphQL schema:
// its source is the reader's, the demo's sample files are read only when a demo asks for them, and nothing here reads a score input.
builder.Services.AddSingleton<IStageModuleCatalogService>(StageModuleCatalogService.FromDefaultDirectory(scanCatalog));
builder.Services.AddSingleton<DemoStageSamples>();
builder.Services.AddSingleton<IStageResultsService, StageResultsService>();
// The scenario templates are read once, at startup (below), so a template that breaks a rule stops the app with its file name. The two
// resolvers are pure over the two catalogs, and the scenario service finds the manifest service on first use, because the mode of the host registers it below.
builder.Services.AddSingleton<StageProfileResolver>();
builder.Services.AddSingleton<ScenarioResolver>();
builder.Services.AddSingleton<IScenarioService>(services => ScenarioService.FromDefaultDirectory(
    services.GetRequiredService<IStageModuleCatalogService>(),
    services.GetRequiredService<ScenarioResolver>(),
    services.GetRequiredService<StageProfileResolver>(),
    () => services.GetRequiredService<IManifestService>()));

if (demoMode)
{
    // A CELL is only created for a customer that exists, but CustomerService already depends on CellService (it
    // assigns each customer's CELL), so the two can't be built from each other. The CELL service finds its customer
    // service on first use instead.
    builder.Services.AddSingleton<ICellService>(services => new CellService(
        services.GetRequiredService<TimeProvider>(),
        () => services.GetRequiredService<ICustomerService>()));
    builder.Services.AddSingleton<ICustomerService, CustomerService>();
    builder.Services.AddSingleton<IDrValidationService>(services =>
        ActivatorUtilities.CreateInstance<DrValidationService>(services, demoMode));
    builder.Services.AddSingleton<IManifestService, ManifestService>();
    builder.Services.AddSingleton<IPluginService, PluginService>();
    builder.Services.AddSingleton<IRecoveryService, RecoveryService>();
}
else
{
    builder.Services.AddSingleton<ICellService>(services => new CosmosCellService(
        services.GetRequiredService<CosmosRepository>(),
        services.GetRequiredService<TimeProvider>(),
        () => services.GetRequiredService<ICustomerService>()));
    builder.Services.AddSingleton<ICustomerService, CosmosCustomerService>();
    builder.Services.AddSingleton<IDrValidationService, CosmosDrValidationService>();
    builder.Services.AddSingleton<IManifestService, CosmosManifestService>();
    builder.Services.AddSingleton<IPluginService, CosmosPluginService>();
    builder.Services.AddSingleton<IRecoveryService, CosmosRecoveryService>();
}

builder.Services.AddSingleton<IInfrastructureDiscoveryService, InfrastructureDiscoveryService>();
// The agent catalog and the Memory Explorer hold sample entries only in demo mode: anywhere else they start empty,
// because an agent inventory, an audit trail or a memory nobody recorded must not look real.
builder.Services.AddSingleton<IAgentCatalogService>(services =>
    ActivatorUtilities.CreateInstance<AgentCatalogService>(services, demoMode));
builder.Services.AddSingleton<IMemoryExplorerService>(services =>
    ActivatorUtilities.CreateInstance<MemoryExplorerViewService>(services, demoMode));

// Station 3 (FORENSICS) — Security Copilot investigation. The demo implementation returns a canned investigation so
// the station works without SCU (plan D8); any other host refuses rather than answer with a made-up investigation.
if (demoMode)
{
    builder.Services.AddSingleton<ISecurityCopilotService, DemoSecurityCopilotService>();
}
else
{
    builder.Services.AddSingleton<ISecurityCopilotService, UnavailableSecurityCopilotService>();
}

// The tag that puts a health check in /health/ready, the readiness probe (see "Health checks" below).
const string ReadinessTag = "ready";

// ---------------------------------------------------------------------------
// Manifest signing and the WORM seal store.
// Real deployments: Azure Key Vault signer (ECC P-256, ES256) + Blob seal store
// (version-level immutability with per-blob legal hold).
// Demo mode: in-memory signer + in-memory seal store.
// Outside demo mode each one also gets a readiness check, built from the same settings and
// the same credential: the replica takes traffic only once the vault and the container answer.
// ---------------------------------------------------------------------------
if (!demoMode)
{
    var keyVaultUri = builder.Configuration["KeyVault:Uri"]
        ?? Environment.GetEnvironmentVariable("KEYVAULT_URI");
    var signingKeyName = builder.Configuration["KeyVault:ManifestSigningKeyName"]
        ?? Environment.GetEnvironmentVariable("MANIFEST_SIGNING_KEY_NAME")
        ?? "forge-manifest-signing";

    if (string.IsNullOrWhiteSpace(keyVaultUri))
    {
        throw new InvalidOperationException(
            "KeyVault:Uri (or KEYVAULT_URI env var) is required in non-Development environments for manifest signing.");
    }

    builder.Services.AddSingleton<IManifestSigner>(_ =>
        new KeyVaultManifestSigner(new Uri(keyVaultUri), signingKeyName, azureCredential));
    builder.Services.AddHealthChecks().AddCheck(
        "keyvault",
        new KeyVaultReadinessCheck(
            new Azure.Security.KeyVault.Keys.KeyClient(new Uri(keyVaultUri), azureCredential), signingKeyName),
        tags: [ReadinessTag]);

    var sealStorageUrl = builder.Configuration["ManifestSeal:StorageUrl"]
        ?? Environment.GetEnvironmentVariable("MANIFEST_SEAL_STORAGE_URL");
    var sealContainerName = builder.Configuration["ManifestSeal:ContainerName"]
        ?? Environment.GetEnvironmentVariable("MANIFEST_SEAL_CONTAINER_NAME")
        ?? "manifest-seals";

    if (string.IsNullOrWhiteSpace(sealStorageUrl))
    {
        throw new InvalidOperationException(
            "ManifestSeal:StorageUrl (or MANIFEST_SEAL_STORAGE_URL env var) is required in non-Development environments for the WORM seal store.");
    }

    builder.Services.AddSingleton<IManifestSealStore>(sp =>
    {
        var serviceClient = new BlobServiceClient(new Uri(sealStorageUrl), azureCredential);
        var container = serviceClient.GetBlobContainerClient(sealContainerName);
        return new BlobManifestSealStore(
            container,
            sp.GetRequiredService<ILogger<BlobManifestSealStore>>(),
            sp.GetRequiredService<TimeProvider>());
    });
    builder.Services.AddHealthChecks().AddCheck(
        "seal-store",
        new SealStoreReadinessCheck(
            new BlobServiceClient(new Uri(sealStorageUrl), azureCredential).GetBlobContainerClient(sealContainerName)),
        tags: [ReadinessTag]);
}
else
{
    builder.Services.AddSingleton<IManifestSigner, InMemoryManifestSigner>();
    builder.Services.AddSingleton<IManifestSealStore, InMemoryManifestSealStore>();
}

// ---------------------------------------------------------------------------
// Partner ACR scope-map provisioner.
// Registering a partner creates its scope map first (CatalogService / CosmosCatalogService).
//   Demo mode: the in-memory provisioner.
//   Real, with PARTNER_ACR_REGISTRY_NAME (and subscription and resource group) set: the Azure provisioner. The Bicep
//   emits the registry name only when the registry is Premium, which scope maps require, and the provisioner
//   checks the SKU again before it creates anything.
//   Real, without them: the unavailable provisioner, which refuses registration with what to configure. The
//   in-memory one would tell a partner it has registry access that does not exist.
// ---------------------------------------------------------------------------
var partnerAcrSubscription = builder.Configuration["PartnerAcr:SubscriptionId"]
    ?? Environment.GetEnvironmentVariable("PARTNER_ACR_SUBSCRIPTION_ID");
var partnerAcrResourceGroup = builder.Configuration["PartnerAcr:ResourceGroupName"]
    ?? Environment.GetEnvironmentVariable("PARTNER_ACR_RESOURCE_GROUP");
var partnerAcrRegistryName = builder.Configuration["PartnerAcr:RegistryName"]
    ?? Environment.GetEnvironmentVariable("PARTNER_ACR_REGISTRY_NAME");

if (demoMode)
{
    builder.Services.AddSingleton<IPartnerAcrProvisioner, InMemoryPartnerAcrProvisioner>();
}
else if (!string.IsNullOrWhiteSpace(partnerAcrRegistryName)
    && !string.IsNullOrWhiteSpace(partnerAcrSubscription)
    && !string.IsNullOrWhiteSpace(partnerAcrResourceGroup))
{
    builder.Services.Configure<PartnerAcrOptions>(o =>
    {
        o.SubscriptionId = partnerAcrSubscription!;
        o.ResourceGroupName = partnerAcrResourceGroup!;
        o.RegistryName = partnerAcrRegistryName!;
    });
    builder.Services.AddSingleton(_ => new Azure.ResourceManager.ArmClient(azureCredential));
    builder.Services.AddSingleton<IPartnerAcrProvisioner, AzurePartnerAcrProvisioner>();
}
else
{
    builder.Services.AddSingleton<IPartnerAcrProvisioner, UnavailablePartnerAcrProvisioner>();
}

if (!demoMode)
{
    var databaseName = builder.Configuration["CosmosDb:DatabaseName"]
        ?? Environment.GetEnvironmentVariable("COSMOS_DATABASE")
        ?? "forge-control-plane";
    var cosmosEndpoint = builder.Configuration["CosmosDb:Endpoint"]
        ?? Environment.GetEnvironmentVariable("COSMOS_ENDPOINT");
    var cosmosConnectionString = builder.Configuration.GetConnectionString("CosmosDb");

    var clientOptions = new CosmosClientOptions
    {
        SerializerOptions = new CosmosSerializationOptions
        {
            PropertyNamingPolicy = CosmosPropertyNamingPolicy.CamelCase,
        },
    };

    // Prefer Entra ID (Managed Identity / DefaultAzureCredential) when an
    // endpoint is configured. Fall back to a connection string only for
    // legacy environments — the deployed dev account has disableLocalAuth=true
    // so the connection-string path will throw on first request.
    CosmosClient cosmosClient;
    if (!string.IsNullOrWhiteSpace(cosmosEndpoint))
    {
        cosmosClient = new CosmosClient(cosmosEndpoint, azureCredential, clientOptions);
    }
    else if (!string.IsNullOrWhiteSpace(cosmosConnectionString))
    {
        cosmosClient = new CosmosClient(cosmosConnectionString, clientOptions);
    }
    else
    {
        throw new InvalidOperationException(
            "Either CosmosDb:Endpoint (preferred, Entra ID) or ConnectionStrings:CosmosDb is required in production.");
    }

    var factory = new CosmosContainerFactory(cosmosClient, databaseName);
    builder.Services.AddSingleton(factory);
    builder.Services.AddSingleton<CosmosRepository>();

    // Durable partner and module catalog backed by Cosmos
    // (catalogs container, /type partition key).
    builder.Services.AddSingleton<ICatalogService, CosmosCatalogService>();

    // Initialize Cosmos database + containers on startup.
    builder.Services.AddHostedService<CosmosInitializerHostedService>();
}
else
{
    // Demo mode: in-memory catalog seeded with the four canonical backup partners.
    builder.Services.AddSingleton<ICatalogService, CatalogService>();
}

// ---------------------------------------------------------------------------
// Authentication — Entra ID for real deployments; demo sign-in in demo mode
// (ForgeAuthentication: fallback policy, agent bearer tokens, RFC 9728 metadata)
// ---------------------------------------------------------------------------
builder.Services.AddForgeAuthentication(builder.Configuration, demoMode);
if (!demoMode)
{
    // Directory validation — owners must resolve to a real Entra ID user
    // (mirrors Azure RBAC). Uses the control plane's managed identity; requires
    // the User.ReadBasic.All application permission granted to that identity.
    builder.Services.AddSingleton(_ => new Microsoft.Graph.GraphServiceClient(
        azureCredential,
        ["https://graph.microsoft.com/.default"]));
    builder.Services.AddSingleton<IDirectoryValidator, GraphDirectoryValidator>();
}
else
{
    // Demo mode: no Entra credential available — format-only owner validation.
    builder.Services.AddSingleton<IDirectoryValidator, PermissiveDirectoryValidator>();
}

// ---------------------------------------------------------------------------
// GraphQL — Hot Chocolate
// ---------------------------------------------------------------------------
builder.Services
    .AddGraphQLServer()
    .AddQueryType<Query>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Queries.CellQueries>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Queries.CustomerQueries>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Queries.OperationQueries>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Queries.PluginQueries>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Queries.ManifestQueries>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Queries.ScanQueries>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Queries.StageQueries>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Queries.RecoveryQueries>()
    .AddMutationType<Mutation>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Mutations.CellMutations>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Mutations.CustomerMutations>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Mutations.DrValidationMutations>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Mutations.ManifestMutations>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Mutations.RecoveryMutations>()
    .AddSubscriptionType<Subscription>()
        .AddTypeExtension<Forge.ControlPlane.GraphQL.Subscriptions.TaskEventSubscription>()
    .AddTypeExtension<Forge.ControlPlane.GraphQL.Types.CellTypeExtension>()
    .AddTypeExtension<Forge.ControlPlane.GraphQL.Types.CustomerTypeExtension>()
    .AddTypeExtension<Forge.ControlPlane.GraphQL.Types.OperationTypeExtension>()
    .AddTypeExtension<Forge.ControlPlane.GraphQL.Queries.DrRunEvidenceViewExtension>()
    .AddTypeExtension<Forge.ControlPlane.GraphQL.Queries.StageProfileRowExtension>()
    .AddAuthorization()
    .AddErrorFilter<Forge.ControlPlane.GraphQL.ForgeGraphQLErrorFilter>()
    .AddInMemorySubscriptions()
    .AddFiltering()
    .AddSorting()
    .AddProjections()
    .AddJsonTypeConverter()
    .AddMaxExecutionDepthRule(10)
    .AddInstrumentation(ForgeTelemetry.ConfigureGraphQL)
    .DisableIntrospection(!graphQLToolsEnabled);

// ---------------------------------------------------------------------------
// MCP Server — Streamable HTTP at /mcp, all Forge tools registered.
// Stateless (SDK 2.x default): no server sessions, so any replica can serve any
// request and scale-to-zero cannot strand a client session.
// Authorization filters apply each tool's [Authorize] roles to tools/list and
// tools/call (read needs operator, change needs platform.admin).
// ---------------------------------------------------------------------------
builder.Services.AddMcpServer()
    .WithHttpTransport()
    .AddAuthorizationFilters()
    .WithForgeTools();

// ---------------------------------------------------------------------------
// API errors — RFC 9457 problem details for /api, /mcp, /graphql and /.well-known, instead of the HTML error
// page (ApiExceptionHandler leaves page requests alone).
// ---------------------------------------------------------------------------
builder.Services.AddProblemDetails();
builder.Services.AddExceptionHandler<ApiExceptionHandler>();

// ---------------------------------------------------------------------------
// WebSocket Event Hub
// ---------------------------------------------------------------------------
builder.Services.AddSingleton<ForgeEventHub>();

// ---------------------------------------------------------------------------
// OpenTelemetry — traces, metrics, logs → Azure Monitor. The distro covers HTTP,
// Azure SDK and runtime; ForgeTelemetry adds the workflow spans and the Blazor,
// auth, GraphQL and MCP instrumentation (anything unregistered is dropped).
// ---------------------------------------------------------------------------
if (!string.IsNullOrEmpty(builder.Configuration["APPLICATIONINSIGHTS_CONNECTION_STRING"]))
{
    builder.Services.AddOpenTelemetry().UseAzureMonitor().AddForgeInstrumentation();
}

// ---------------------------------------------------------------------------
// Health checks — /health/live: the process answers (liveness probe);
// /health/ready: its dependencies answer (readiness probe — Cosmos DB, Key Vault and the
// manifest seal container outside demo mode; the last two are registered with the signer and
// the seal store above); /health: every check (smoke tests, Traffic Manager, availability test).
// ---------------------------------------------------------------------------
var healthChecks = builder.Services.AddHealthChecks();
if (!demoMode)
{
    healthChecks.AddCheck<CosmosReadinessCheck>("cosmos", tags: [ReadinessTag]);
}
if (scanResultsSource == ScanResultsSources.Workspace)
{
    healthChecks.AddCheck<ScanResultsHealthCheck>(
        "scan-results",
        failureStatus: HealthStatus.Degraded);
}

// Blade panel stack — Azure Portal–style side panels
builder.Services.AddScoped<Forge.ControlPlane.Components.Blades.IBladeService,
    Forge.ControlPlane.Components.Blades.BladeService>();

// Demo scenario switcher — lets the portal load different seed bundles at runtime.
builder.Services.AddSingleton<IScenarioSwitcher, ScenarioSwitcher>();

// ---------------------------------------------------------------------------
// Partner branding — IBrandingService skins the portal per active partner.
// IPartnerBrandRepository selects implementation by config:
//   • BlobStorage:ServiceUri          → Blob repo via DefaultAzureCredential (Azure)
//   • ConnectionStrings:BlobStorage   → Blob repo via connection string (Azurite/dev)
//   • neither                         → NullPartnerBrandRepository (catalog brand only)
// ---------------------------------------------------------------------------
var brandBlobOptions = new BlobPartnerBrandOptions
{
    ContainerName = builder.Configuration["BlobStorage:ContainerName"] ?? "partner-brand-packages",
};
var brandBlobServiceUri = builder.Configuration["BlobStorage:ServiceUri"];
var brandBlobConnectionString = builder.Configuration.GetConnectionString("BlobStorage");
if (!string.IsNullOrWhiteSpace(brandBlobServiceUri))
{
    builder.Services.AddSingleton<IPartnerBrandRepository>(sp =>
    {
        var serviceClient = new BlobServiceClient(new Uri(brandBlobServiceUri), azureCredential);
        var container = serviceClient.GetBlobContainerClient(brandBlobOptions.ContainerName);
        return new BlobPartnerBrandRepository(
            container,
            brandBlobOptions,
            sp.GetRequiredService<ILogger<BlobPartnerBrandRepository>>(),
            sp.GetRequiredService<TimeProvider>());
    });
}
else if (!string.IsNullOrWhiteSpace(brandBlobConnectionString))
{
    builder.Services.AddSingleton<IPartnerBrandRepository>(sp =>
    {
        var serviceClient = new BlobServiceClient(brandBlobConnectionString);
        var container = serviceClient.GetBlobContainerClient(brandBlobOptions.ContainerName);
        return new BlobPartnerBrandRepository(
            container,
            brandBlobOptions,
            sp.GetRequiredService<ILogger<BlobPartnerBrandRepository>>(),
            sp.GetRequiredService<TimeProvider>());
    });
}
else
{
    builder.Services.AddSingleton<IPartnerBrandRepository, NullPartnerBrandRepository>();
}
builder.Services.AddSingleton<IBrandingService, BrandingService>();

var app = builder.Build();
// Resolve once at startup so an invalid optional roll-up setting is ignored and warned about before the first page request.
_ = app.Services.GetRequiredService<IOptions<RollupLinkOptions>>().Value;
// The scenario templates are read once, here, so a template that breaks a rule stops the app at startup instead of failing the first call that needs it.
_ = app.Services.GetRequiredService<IScenarioService>();
ScanResultsStartupLog.SourceSelected(app.Logger, scanResultsSource);
if (scanResultsSource == ScanResultsSources.Unconfigured)
    ScanResultsStartupLog.Unconfigured(app.Logger);

// ---------------------------------------------------------------------------
// Demo-mode seed data — load the configured scenario via IScenarioSwitcher so
// the portal, GraphQL, and MCP all have data without an external seed step.
// The scenario can be switched at runtime from the header picker or
// /api/scenarios/switch.
// ---------------------------------------------------------------------------
if (demoMode)
{
    var switcher = app.Services.GetRequiredService<IScenarioSwitcher>();
    await switcher.ApplyAsync(forgeOptions.Scenario);
}

// ---------------------------------------------------------------------------
// Middleware pipeline
// ---------------------------------------------------------------------------
if (!app.Environment.IsDevelopment())
{
    app.UseExceptionHandler("/Error", createScopeForErrors: true);
    app.UseHsts();
}

app.UseSecurityHeaders();

// Bodyless 4xx/5xx responses (e.g. an unknown URL) render the Not Found page.
app.UseStatusCodePagesWithReExecute("/not-found", createScopeForStatusCodePages: true);

// No UseHttpsRedirection: TLS ends at the Container Apps ingress, which already redirects HTTP to HTTPS
// (allowInsecure: false). Behind it every request reaches the app as plain HTTP, so the middleware could
// only log "Failed to determine the https port". UseHsts above still applies: forwarded headers mark
// ingress traffic as HTTPS.

app.UseAuthentication();
app.UseAuthorization();

// After authentication: antiforgery tokens are bound to the signed-in user.
app.UseAntiforgery();

app.UseWebSockets();

// ---------------------------------------------------------------------------
// Endpoints
// ---------------------------------------------------------------------------

// Static web assets with fingerprinted URLs and cache headers, so browsers never pair a new
// page with stale cached JavaScript after a deployment. Anonymous: the error page needs them.
app.MapStaticAssets().AllowAnonymous();

// Blazor Server — pages need a signed-in user (fallback policy) plus any [Authorize] roles.
app.MapRazorComponents<Forge.ControlPlane.App>()
    .AddInteractiveServerRenderMode();

// Sign-out for the app's own Entra ID sign-in (real deployments).
app.MapForgeAccountEndpoints(demoMode);

// API and transport endpoints answer with their own status codes; the HTML
// Not Found page is for browsers only.
var api = app.MapGroup(string.Empty).WithMetadata(new Microsoft.AspNetCore.Mvc.SkipStatusCodePagesAttribute());

// GraphQL
api.MapGraphQL().WithOptions(nitro => nitro.Enable = graphQLToolsEnabled)
    .RequireAuthorization(ForgeAuthentication.ApiPolicy);

// MCP (Streamable HTTP)
api.MapMcp("/mcp").RequireAuthorization(ForgeAuthentication.ApiPolicy);

// Health — anonymous for platform probes, Traffic Manager and availability tests
api.MapHealthChecks("/health").AllowAnonymous();
api.MapHealthChecks("/health/live", new HealthCheckOptions { Predicate = _ => false }).AllowAnonymous();
api.MapHealthChecks("/health/ready", new HealthCheckOptions { Predicate = check => check.Tags.Contains(ReadinessTag) })
    .AllowAnonymous();

// Auth health endpoint — reports who the caller's bearer token (or demo sign-in) authenticates,
// without requiring one: the API policy authenticates, AllowAnonymous skips the challenge.
api.MapGet("/api/health/auth", (HttpContext context) =>
{
    var authenticated = context.User.Identity?.IsAuthenticated == true;
    return Results.Json(new
    {
        status = authenticated ? "authenticated" : "unauthenticated",
        // Bearer tokens and platform sign-ins carry the tenant ID as "tid" or its long claim type; the local demo operator has none.
        tenant = context.User.GetTenantId() ?? "unknown",
        environment = app.Environment.EnvironmentName,
        demoMode,
    });
}).RequireAuthorization(ForgeAuthentication.ApiPolicy).AllowAnonymous();

// Discovery endpoint for AI agents
api.MapGet("/.well-known/forge.json", () => Results.Json(new
{
    name = "forge-control-plane",
    version = "1.0.0",
    mcp = new { endpoint = "/mcp", transport = "streamable-http" },
    graphql = new { endpoint = "/graphql" },
    events = new { endpoint = "/ws/events", transport = "websocket" },
    health = new { endpoint = "/health" }
})).AllowAnonymous();

// Demo scenarios — list available + switch the active one. Demo-mode-only
// surface, so real deployments never expose the data-reset capability.
if (demoMode)
{
    api.MapGet("/api/scenarios", (IScenarioSwitcher switcher, TimeProvider time) => Results.Json(new
    {
        current = switcher.CurrentScenarioId,
        scenarios = DemoScenarios.All(time.GetUtcNow())
            .Select(s => new { s.Id, s.Name, s.Description })
            .ToArray(),
    }));

    api.MapPost("/api/scenarios/switch", async (
        ScenarioSwitchRequest request,
        IScenarioSwitcher switcher,
        CancellationToken ct) =>
    {
        if (string.IsNullOrWhiteSpace(request.ScenarioId))
        {
            return Results.Problem(
                statusCode: StatusCodes.Status400BadRequest,
                title: "The request isn't valid.",
                detail: "scenarioId is required.",
                extensions: new Dictionary<string, object?> { ["code"] = ServiceErrors.CodeOf(ServiceErrorKind.Validation) });
        }

        var applied = await switcher.ApplyAsync(request.ScenarioId, ct);
        return Results.Json(new
        {
            id = applied.Id,
            name = applied.Name,
            description = applied.Description,
            customerCount = applied.Customers.Count,
            cellCount = applied.Cells.Count,
            operationCount = applied.Operations.Count,
            pluginCount = applied.Plugins.Count,
            manifestCount = applied.Manifests.Count,
            sessionCount = applied.Sessions.Count,
        });
    });
}

// WebSocket event hub — app shutdown closes connections gracefully so clients reconnect
// to the next revision instead of seeing a dropped socket.
api.Map("/ws/events", (HttpContext context, ForgeEventHub hub, IHostApplicationLifetime lifetime) =>
    hub.AcceptAsync(context, lifetime.ApplicationStopping))
    .RequireAuthorization(ForgeAuthentication.ApiPolicy);

app.Run();

/// <summary>Payload for POST /api/scenarios/switch.</summary>
internal sealed record ScenarioSwitchRequest(string ScenarioId);

/// <summary>Entry point; public so integration tests can host the app with WebApplicationFactory.</summary>
public partial class Program;

internal static partial class ScanResultsStartupLog
{
    [LoggerMessage(Level = LogLevel.Information, Message = "Scan results source is {Source}.")]
    internal static partial void SourceSelected(ILogger logger, string source);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Recorded drill results are unavailable because no ScanResults workspace is configured.")]
    internal static partial void Unconfigured(ILogger logger);
}
