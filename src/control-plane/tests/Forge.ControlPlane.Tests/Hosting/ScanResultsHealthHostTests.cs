using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.AspNetCore.TestHost;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Diagnostics.HealthChecks;
using Microsoft.Extensions.Options;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

public sealed class ScanResultsHealthHostTests
{
    private const string ReadinessTag = "ready";
    private static readonly string[] ReadinessChecks = ["cosmos", "keyvault", "seal-store"];
    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task WorkspaceHostRegistersScanResultsForAggregateOnly()
    {
        var reader = new FixedReader(new ScanResultsStatus(
            ScanResultsSources.Workspace,
            ScanResultsState.Unavailable,
            DateTimeOffset.UtcNow,
            ScanResultsReason.AccessDenied));
        await using var host = WorkspaceHost(reader);

        var registrations = Registrations(host);
        var registration = Assert.Single(registrations, item => item.Name == "scan-results");
        Assert.Equal(HealthStatus.Degraded, registration.FailureStatus);
        Assert.DoesNotContain(ReadinessTag, registration.Tags);

        using var client = host.CreateClient();
        Assert.Equal("Degraded", await client.GetStringAsync("/health", Ct));
        Assert.Equal(1, reader.ProbeCalls);

        Assert.Equal("Healthy", await client.GetStringAsync("/health/ready", Ct));
        Assert.Equal(1, reader.ProbeCalls);
    }

    [Fact]
    public async Task DemoHostKeepsItsExistingHealthOutputWithoutScanResults()
    {
        await using var host = TestHosts.Create("Staging", demoMode: true);

        AssertNoScanResultsRegistration(host);
        var aggregate = await host.Services.GetRequiredService<HealthCheckService>().CheckHealthAsync(Ct);
        var readiness = await host.Services.GetRequiredService<HealthCheckService>()
            .CheckHealthAsync(item => item.Tags.Contains(ReadinessTag), Ct);
        Assert.Equal(HealthStatus.Healthy, aggregate.Status);
        Assert.Empty(aggregate.Entries);
        Assert.Equal(HealthStatus.Healthy, readiness.Status);
        Assert.Empty(readiness.Entries);

        using var client = host.CreateClient();
        Assert.Equal("Healthy", await client.GetStringAsync("/health", Ct));
    }

    [Fact]
    public async Task UnconfiguredHostKeepsItsExistingHealthOutputWithoutScanResults()
    {
        await using var host = TestHosts.RealDeployment();

        AssertNoScanResultsRegistration(host);
        var health = host.Services.GetRequiredService<HealthCheckService>();
        var aggregate = await health.CheckHealthAsync(Ct);
        var readiness = await health.CheckHealthAsync(item => item.Tags.Contains(ReadinessTag), Ct);
        Assert.Equal(HealthStatus.Healthy, aggregate.Status);
        Assert.Equal(ReadinessChecks.Order(), aggregate.Entries.Keys.Order());
        Assert.Equal(HealthStatus.Healthy, readiness.Status);
        Assert.Equal(ReadinessChecks.Order(), readiness.Entries.Keys.Order());

        using var client = host.CreateClient();
        Assert.Equal("Healthy", await client.GetStringAsync("/health", Ct));
    }

    private static WebApplicationFactory<Program> WorkspaceHost(FixedReader reader) =>
        TestHosts.RealDeployment().WithWebHostBuilder(builder =>
        {
            builder.UseSetting("ScanResults:WorkspaceId", Guid.NewGuid().ToString());
            builder.ConfigureTestServices(services =>
            {
                services.RemoveAll<IScanResultsReader>();
                services.AddSingleton<IScanResultsReader>(reader);
            });
        });

    private static List<HealthCheckRegistration> Registrations(WebApplicationFactory<Program> host) =>
        [.. host.Services.GetRequiredService<IOptions<HealthCheckServiceOptions>>().Value.Registrations];

    private static void AssertNoScanResultsRegistration(WebApplicationFactory<Program> host)
    {
        Assert.DoesNotContain(Registrations(host), item => item.Name == "scan-results");
    }

    private sealed class FixedReader(ScanResultsStatus status) : IScanResultsReader
    {
        public string Source => ScanResultsSources.Workspace;
        public int ProbeCalls { get; private set; }

        public ScanResultsStatus GetStatus() => status;

        public Task<IReadOnlyList<RecordedDrill>> ListValidationsAsync(
            ScanResultsQuery query, CancellationToken ct = default) =>
            Task.FromResult<IReadOnlyList<RecordedDrill>>([]);

        public Task<RecordedDrill?> GetValidationAsync(string validationId, CancellationToken ct = default) =>
            Task.FromResult<RecordedDrill?>(null);

        public Task<ScanResultsStatus> ProbeAsync(CancellationToken ct = default)
        {
            ProbeCalls++;
            return Task.FromResult(status);
        }
    }
}
