using Forge.ControlPlane.Data;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Data;
using Microsoft.AspNetCore.Authentication;
using Microsoft.AspNetCore.Authentication.JwtBearer;
using Microsoft.AspNetCore.Authentication.OpenIdConnect;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Diagnostics.HealthChecks;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Logging;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>Hosts the real app in the configurations it is deployed with.</summary>
internal static class TestHosts
{
    /// <summary>
    /// The app with an explicit environment and, optionally, an explicit <c>Forge:DemoMode</c>.
    /// The deployed demo is <c>Staging</c> + demo mode. Framework files such as
    /// <c>_framework/blazor.web.js</c> are served in every environment, as from a published app.
    /// </summary>
    public static WebApplicationFactory<Program> Create(string environment, bool? demoMode) =>
        new SerializedStartupFactory().WithWebHostBuilder(builder =>
        {
            builder.UseEnvironment(environment);
            builder.UseStaticWebAssets();
            if (demoMode is bool enabled)
            {
                builder.UseSetting("Forge:DemoMode", enabled ? "true" : "false");
            }
        });

    /// <summary>
    /// Starts one host at a time. The MCP SDK builds its tool descriptors from state shared by every host in the
    /// process, so hosts that start together leave each other's tools describing their injected services
    /// (<c>cellService</c>, <c>eventHub</c>...) as inputs a caller must supply. Running hosts don't interfere, and a
    /// deployed app has one host, so only test processes need this.
    /// </summary>
    private sealed class SerializedStartupFactory : WebApplicationFactory<Program>
    {
        private static readonly Lock Startup = new();

        protected override IHost CreateHost(IHostBuilder builder)
        {
            lock (Startup)
            {
                return base.CreateHost(builder);
            }
        }
    }

    /// <summary>
    /// The deployed demo (Staging + demo mode) behind Container Apps built-in authentication
    /// (<c>Forge:Auth:PlatformSignIn</c>): the app reads who is signed in from the
    /// <c>X-MS-CLIENT-PRINCIPAL</c> header (<see cref="TestPlatformPrincipal"/>).
    /// </summary>
    public static WebApplicationFactory<Program> DemoBehindPlatformSignIn(CapturedLogs? logs = null) =>
        Create("Staging", demoMode: true).WithWebHostBuilder(builder =>
        {
            builder.UseSetting("Forge:Auth:PlatformSignIn", "true");
            builder.UseSetting("AzureAd:Domain", "contoso.example");
            if (logs is not null)
            {
                builder.ConfigureLogging(logging => logging.AddProvider(logs));
            }
        });

    /// <summary>
    /// A real (non-demo) Production deployment, with placeholder Azure endpoints. Clients are created
    /// but never called: the startup Cosmos initializer is removed, the readiness checks of Cosmos DB, Key Vault and the
    /// seal store are stubbed, and Entra ID is replaced by <see cref="TestIdentityProvider"/>. Should a client ask for a token
    /// anyway, <see cref="AzureCredentialsOffline"/> makes it fail at once, so no test starts <c>az</c> or waits on Azure.
    /// </summary>
    public static WebApplicationFactory<Program> RealDeployment() =>
        Create("Production", demoMode: false).WithWebHostBuilder(builder =>
        {
            builder.UseSetting("KeyVault:Uri", "https://kv-forge-test.vault.azure.net/");
            builder.UseSetting("ManifestSeal:StorageUrl", "https://stforgetest.blob.core.windows.net/");
            builder.UseSetting("CosmosDb:Endpoint", "https://cosmos-forge-test.documents.azure.com:443/");
            builder.UseSetting("AzureAd:Instance", TestIdentityProvider.Instance);
            builder.UseSetting("AzureAd:TenantId", TestIdentityProvider.TenantId);
            builder.UseSetting("AzureAd:ClientId", TestIdentityProvider.ClientId);
            builder.ConfigureTestServices(services =>
            {
                var initializers = services
                    .Where(d => d.ServiceType == typeof(IHostedService)
                        && d.ImplementationType == typeof(CosmosInitializerHostedService))
                    .ToList();
                initializers.ForEach(d => services.Remove(d));

                var fakeCosmos = new FakeCosmosContainer();
                services.RemoveAll<CosmosRepository>();
                services.AddSingleton(new CosmosRepository(_ => fakeCosmos.Container.Object));

                services.PostConfigure<HealthCheckServiceOptions>(options =>
                {
                    foreach (var check in options.Registrations.Where(r => r.Name is "cosmos" or "keyvault" or "seal-store"))
                    {
                        check.Factory = _ => new StubHealthyCheck();
                    }
                });

                services.PostConfigure<JwtBearerOptions>(
                    JwtBearerDefaults.AuthenticationScheme, TestIdentityProvider.TrustTestTokens);
                services.PostConfigure<OpenIdConnectOptions>(
                    OpenIdConnectDefaults.AuthenticationScheme, TestIdentityProvider.UseForSignIn);
            });
        });

    /// <summary>
    /// A real deployment where every portal request comes from a signed-in user with the given app
    /// roles, as if the Entra ID sign-in cookie were present.
    /// </summary>
    public static WebApplicationFactory<Program> RealDeploymentSignedIn(params string[] roles) =>
        RealDeployment().WithWebHostBuilder(builder => builder.ConfigureTestServices(services =>
        {
            services.AddAuthentication()
                .AddScheme<TestSignInOptions, TestSignInHandler>(
                    TestSignInHandler.SchemeName, options => options.Roles = roles);
            services.PostConfigure<AuthenticationOptions>(
                options => options.DefaultAuthenticateScheme = TestSignInHandler.SchemeName);
        }));

    private sealed class StubHealthyCheck : IHealthCheck
    {
        public Task<HealthCheckResult> CheckHealthAsync(HealthCheckContext context, CancellationToken cancellationToken = default) =>
            Task.FromResult(HealthCheckResult.Healthy());
    }
}
