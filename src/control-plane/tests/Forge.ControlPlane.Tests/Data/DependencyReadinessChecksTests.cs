using Azure;
using Azure.Identity;
using Azure.Security.KeyVault.Keys;
using Azure.Storage.Blobs;
using Azure.Storage.Blobs.Models;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Diagnostics.HealthChecks;
using Microsoft.Extensions.Hosting;
using Microsoft.Extensions.Options;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Data;

/// <summary>
/// Outside demo mode a replica takes traffic only once Key Vault and the manifest seal container answer, next to Cosmos DB
/// (deployment guard): a replica that cannot sign or seal a manifest stays out of rotation instead of failing the first request. Each
/// check reads and never changes anything (the signing key's metadata, the container's properties), reports an exception as
/// Unhealthy with a description that names the exception type and nothing the service said, and exists only outside demo
/// mode, so the demo's <c>/health/ready</c> is the one it has today.
/// </summary>
public sealed class DependencyReadinessChecksTests
{
    private const string SigningKeyName = "forge-manifest-signing";

    // Stands for a secret in an exception message. Short and plain on purpose: no value here is shaped like a real secret.
    private const string Marker = "marker-not-a-secret";

    private static readonly string[] ReadinessChecks = ["cosmos", "keyvault", "seal-store"];

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // What an Azure SDK error says: the request URL with its query, a signature parameter and an authorization header.
    // The pieces are joined here so that no source line holds a value shaped like a real one.
    private static string ServiceMessage(string url) =>
        $"Request to {url}?{string.Join('&', "api-version=7.5", string.Concat("si", "g=", Marker))} failed. {string.Join(' ', "Bearer", Marker)}";

    private static Exception Failure(string kind, string message) => kind switch
    {
        nameof(RequestFailedException) => new RequestFailedException(403, message),
        nameof(HttpRequestException) => new HttpRequestException(message),
        nameof(AuthenticationFailedException) => new AuthenticationFailedException(message),
        nameof(TaskCanceledException) => new TaskCanceledException(message),
        _ => throw new ArgumentOutOfRangeException(nameof(kind), kind, "This test has no exception of that kind."),
    };

    private static async Task<HealthReport> RunAsync(string name, IHealthCheck check)
    {
        await using var services = new ServiceCollection()
            .AddLogging()
            .AddHealthChecks().AddCheck(name, check).Services
            .BuildServiceProvider();
        return await services.GetRequiredService<HealthCheckService>().CheckHealthAsync(Ct);
    }

    private static HealthCheckContext ContextFor(string name, IHealthCheck check) => new()
    {
        Registration = new HealthCheckRegistration(name, check, failureStatus: null, tags: null),
    };

    // ----------------------------------------------------------------------------------------------------------------
    // Key Vault: the signing key's metadata
    // ----------------------------------------------------------------------------------------------------------------

    // The value of a reply is never read: a check only needs the service to answer.
    private static Response<T> Answer<T>() where T : class => Response.FromValue<T>(null!, Mock.Of<Response>());

    private static Mock<KeyClient> KeyVaultAnswering()
    {
        var keyVault = new Mock<KeyClient>(MockBehavior.Strict);
        keyVault
            .Setup(c => c.GetKeyAsync(SigningKeyName, null, It.IsAny<CancellationToken>()))
            .ReturnsAsync(Answer<KeyVaultKey>());
        return keyVault;
    }

    [Fact]
    public async Task KeyVault_ReportsHealthy_WhenTheSigningKeyAnswers()
    {
        var keyVault = KeyVaultAnswering();

        var report = await RunAsync("keyvault", new KeyVaultReadinessCheck(keyVault.Object, SigningKeyName));

        Assert.Equal(HealthStatus.Healthy, report.Status);
        Assert.Equal(HealthStatus.Healthy, report.Entries["keyvault"].Status);
    }

    [Fact]
    public async Task KeyVault_ReadsTheKeyMetadataOnce_AndNeverSigns()
    {
        // A strict mock fails every call that was not set up: a signature, a key creation or a crypto client would
        // surface as Unhealthy, and the check would not report Healthy.
        var keyVault = KeyVaultAnswering();

        var report = await RunAsync("keyvault", new KeyVaultReadinessCheck(keyVault.Object, SigningKeyName));

        Assert.Equal(HealthStatus.Healthy, report.Status);
        keyVault.Verify(c => c.GetKeyAsync(SigningKeyName, null, It.IsAny<CancellationToken>()), Times.Once);
        keyVault.VerifyNoOtherCalls();
    }

    [Theory]
    [InlineData(nameof(RequestFailedException))]
    [InlineData(nameof(HttpRequestException))]
    [InlineData(nameof(AuthenticationFailedException))]
    [InlineData(nameof(TaskCanceledException))]
    public async Task KeyVault_ReportsUnhealthy_NotAnException_WhenKeyVaultThrows(string kind)
    {
        var thrown = Failure(kind, "Key Vault is unreachable.");
        var keyVault = new Mock<KeyClient>(MockBehavior.Strict);
        keyVault.Setup(c => c.GetKeyAsync(SigningKeyName, null, It.IsAny<CancellationToken>())).ThrowsAsync(thrown);

        var report = await RunAsync("keyvault", new KeyVaultReadinessCheck(keyVault.Object, SigningKeyName));

        Assert.Equal(HealthStatus.Unhealthy, report.Status);
        Assert.Same(thrown, report.Entries["keyvault"].Exception);
    }

    [Fact]
    public async Task KeyVault_DescriptionNamesTheExceptionType_ButNothingTheServiceSaid()
    {
        var message = ServiceMessage($"https://kv-forge-test.vault.azure.net/keys/{SigningKeyName}");
        var keyVault = new Mock<KeyClient>(MockBehavior.Strict);
        keyVault
            .Setup(c => c.GetKeyAsync(SigningKeyName, null, It.IsAny<CancellationToken>()))
            .ThrowsAsync(new RequestFailedException(403, message));

        var report = await RunAsync("keyvault", new KeyVaultReadinessCheck(keyVault.Object, SigningKeyName));

        var description = report.Entries["keyvault"].Description;
        Assert.Contains(nameof(RequestFailedException), description, StringComparison.Ordinal);
        AssertCarriesNothingFrom(description);
    }

    [Fact]
    public async Task KeyVault_LetsACancelledProbeEnd_InsteadOfReportingIt()
    {
        using var cancelled = new CancellationTokenSource();
        await cancelled.CancelAsync();
        var keyVault = new Mock<KeyClient>(MockBehavior.Strict);
        keyVault
            .Setup(c => c.GetKeyAsync(SigningKeyName, null, It.IsAny<CancellationToken>()))
            .ThrowsAsync(new OperationCanceledException(cancelled.Token));
        var check = new KeyVaultReadinessCheck(keyVault.Object, SigningKeyName);

        await Assert.ThrowsAnyAsync<OperationCanceledException>(
            () => check.CheckHealthAsync(ContextFor("keyvault", check), cancelled.Token));
    }

    // ----------------------------------------------------------------------------------------------------------------
    // Seal store: the container's properties
    // ----------------------------------------------------------------------------------------------------------------

    private static Mock<BlobContainerClient> SealContainerAnswering()
    {
        var container = new Mock<BlobContainerClient>(MockBehavior.Strict);
        container
            .Setup(c => c.GetPropertiesAsync(null, It.IsAny<CancellationToken>()))
            .ReturnsAsync(Answer<BlobContainerProperties>());
        return container;
    }

    [Fact]
    public async Task SealStore_ReportsHealthy_WhenTheContainerAnswers()
    {
        var container = SealContainerAnswering();

        var report = await RunAsync("seal-store", new SealStoreReadinessCheck(container.Object));

        Assert.Equal(HealthStatus.Healthy, report.Status);
        Assert.Equal(HealthStatus.Healthy, report.Entries["seal-store"].Status);
    }

    [Fact]
    public async Task SealStore_ReadsTheContainerPropertiesOnce_AndNeverWrites()
    {
        // A strict mock fails every call that was not set up: a blob client, an upload, a legal hold or a container
        // creation would surface as Unhealthy, and the check would not report Healthy.
        var container = SealContainerAnswering();

        var report = await RunAsync("seal-store", new SealStoreReadinessCheck(container.Object));

        Assert.Equal(HealthStatus.Healthy, report.Status);
        container.Verify(c => c.GetPropertiesAsync(null, It.IsAny<CancellationToken>()), Times.Once);
        container.VerifyNoOtherCalls();
    }

    [Theory]
    [InlineData(nameof(RequestFailedException))]
    [InlineData(nameof(HttpRequestException))]
    [InlineData(nameof(AuthenticationFailedException))]
    [InlineData(nameof(TaskCanceledException))]
    public async Task SealStore_ReportsUnhealthy_NotAnException_WhenTheContainerThrows(string kind)
    {
        var thrown = Failure(kind, "The storage account is unreachable.");
        var container = new Mock<BlobContainerClient>(MockBehavior.Strict);
        container.Setup(c => c.GetPropertiesAsync(null, It.IsAny<CancellationToken>())).ThrowsAsync(thrown);

        var report = await RunAsync("seal-store", new SealStoreReadinessCheck(container.Object));

        Assert.Equal(HealthStatus.Unhealthy, report.Status);
        Assert.Same(thrown, report.Entries["seal-store"].Exception);
    }

    [Fact]
    public async Task SealStore_DescriptionNamesTheExceptionType_ButNothingTheServiceSaid()
    {
        var message = ServiceMessage("https://stforgetest.blob.core.windows.net/manifest-seals");
        var container = new Mock<BlobContainerClient>(MockBehavior.Strict);
        container
            .Setup(c => c.GetPropertiesAsync(null, It.IsAny<CancellationToken>()))
            .ThrowsAsync(new RequestFailedException(403, message));

        var report = await RunAsync("seal-store", new SealStoreReadinessCheck(container.Object));

        var description = report.Entries["seal-store"].Description;
        Assert.Contains(nameof(RequestFailedException), description, StringComparison.Ordinal);
        AssertCarriesNothingFrom(description);
    }

    [Fact]
    public async Task SealStore_LetsACancelledProbeEnd_InsteadOfReportingIt()
    {
        using var cancelled = new CancellationTokenSource();
        await cancelled.CancelAsync();
        var container = new Mock<BlobContainerClient>(MockBehavior.Strict);
        container
            .Setup(c => c.GetPropertiesAsync(null, It.IsAny<CancellationToken>()))
            .ThrowsAsync(new OperationCanceledException(cancelled.Token));
        var check = new SealStoreReadinessCheck(container.Object);

        await Assert.ThrowsAnyAsync<OperationCanceledException>(
            () => check.CheckHealthAsync(ContextFor("seal-store", check), cancelled.Token));
    }

    private static void AssertCarriesNothingFrom(string? description)
    {
        Assert.False(string.IsNullOrWhiteSpace(description));
        foreach (var fragment in new[] { Marker, "api-version", "https://", "?", "Bearer", "failed." })
        {
            Assert.DoesNotContain(fragment, description, StringComparison.Ordinal);
        }
    }

    // ----------------------------------------------------------------------------------------------------------------
    // The hosts: demo mode registers none of the three, a real deployment registers all of them
    // ----------------------------------------------------------------------------------------------------------------

    private static List<HealthCheckRegistration> Registrations(WebApplicationFactory<Program> factory) =>
        [.. factory.Services.GetRequiredService<IOptions<HealthCheckServiceOptions>>().Value.Registrations];

    [Fact]
    public async Task TheDemoHost_RegistersNoReadinessCheck()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);

        var registrations = Registrations(factory);

        Assert.DoesNotContain(registrations, r => ReadinessChecks.Contains(r.Name, StringComparer.Ordinal));
        Assert.DoesNotContain(registrations, r => r.Tags.Contains("ready"));
    }

    [Fact]
    public async Task ARealDeployment_RegistersTheCosmosKeyVaultAndSealStoreChecks_TaggedReady()
    {
        await using var factory = TestHosts.RealDeployment();

        var registrations = Registrations(factory);

        foreach (var name in ReadinessChecks)
        {
            var registration = Assert.Single(registrations, r => r.Name == name);
            Assert.Contains("ready", registration.Tags);
        }
    }

    // A non-demo host with the app's own checks: only the Cosmos DB start-up, which would call the account, is removed.
    // TestHosts.RealDeployment stubs the checks themselves, so it cannot show which vault and container they read.
    private static WebApplicationFactory<Program> NonDemoHostWithTheAppsChecks(Action<IWebHostBuilder> settings) =>
        TestHosts.Create("Production", demoMode: false).WithWebHostBuilder(builder =>
        {
            builder.UseSetting("CosmosDb:Endpoint", "https://cosmos-readiness.example.test/");
            settings(builder);
            builder.ConfigureTestServices(services =>
            {
                var initializers = services
                    .Where(d => d.ServiceType == typeof(IHostedService)
                        && d.ImplementationType == typeof(CosmosInitializerHostedService))
                    .ToList();
                initializers.ForEach(d => services.Remove(d));
            });
        });

    [Fact]
    public async Task ANonDemoHost_ProbesTheVaultKeyAndContainerItsSettingsName()
    {
        await using var factory = NonDemoHostWithTheAppsChecks(builder =>
        {
            builder.UseSetting("KeyVault:Uri", "https://kv-readiness.example.test/");
            builder.UseSetting("KeyVault:ManifestSigningKeyName", "key-from-settings");
            builder.UseSetting("ManifestSeal:StorageUrl", "https://streadiness.blob.example.test/");
            builder.UseSetting("ManifestSeal:ContainerName", "container-from-settings");
        });
        var registrations = Registrations(factory);

        var keyVault = Assert.IsType<KeyVaultReadinessCheck>(
            Assert.Single(registrations, r => r.Name == "keyvault").Factory(factory.Services));
        var sealStore = Assert.IsType<SealStoreReadinessCheck>(
            Assert.Single(registrations, r => r.Name == "seal-store").Factory(factory.Services));

        Assert.Equal(new Uri("https://kv-readiness.example.test/"), keyVault.VaultUri);
        Assert.Equal("key-from-settings", keyVault.KeyName);
        Assert.Equal(new Uri("https://streadiness.blob.example.test/container-from-settings"), sealStore.ContainerUri);
    }

    // The three readiness checks of a real deployment, each answering as the test says: no client is called.
    private static WebApplicationFactory<Program> RealDeploymentWhere(Func<string, HealthStatus> answer) =>
        TestHosts.RealDeployment().WithWebHostBuilder(builder => builder.ConfigureTestServices(services =>
            services.PostConfigure<HealthCheckServiceOptions>(options =>
            {
                foreach (var registration in options.Registrations.Where(r => ReadinessChecks.Contains(r.Name, StringComparer.Ordinal)))
                {
                    var status = answer(registration.Name);
                    registration.Factory = _ => new FixedCheck(status);
                }
            })));

    [Fact]
    public async Task ARealDeployment_IsReady_WhenTheThreeChecksAnswer()
    {
        await using var factory = RealDeploymentWhere(_ => HealthStatus.Healthy);
        using var client = factory.CreateClient();

        using var ready = await client.GetAsync("/health/ready", Ct);

        Assert.Equal(System.Net.HttpStatusCode.OK, ready.StatusCode);
    }

    [Theory]
    [InlineData("cosmos")]
    [InlineData("keyvault")]
    [InlineData("seal-store")]
    public async Task ARealDeployment_IsAliveButNotReady_WhenOneOfTheThreeChecksDoesNotAnswer(string unhealthy)
    {
        await using var factory = RealDeploymentWhere(name => name == unhealthy ? HealthStatus.Unhealthy : HealthStatus.Healthy);
        using var client = factory.CreateClient();

        using var live = await client.GetAsync("/health/live", Ct);
        using var ready = await client.GetAsync("/health/ready", Ct);

        Assert.Equal(System.Net.HttpStatusCode.OK, live.StatusCode);
        Assert.Equal(System.Net.HttpStatusCode.ServiceUnavailable, ready.StatusCode);
    }

    private sealed class FixedCheck(HealthStatus status) : IHealthCheck
    {
        public Task<HealthCheckResult> CheckHealthAsync(HealthCheckContext context, CancellationToken cancellationToken = default) =>
            Task.FromResult(new HealthCheckResult(status));
    }
}
