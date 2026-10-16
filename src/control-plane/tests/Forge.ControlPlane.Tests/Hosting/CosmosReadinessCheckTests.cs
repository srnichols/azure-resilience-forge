using Forge.ControlPlane.Data;
using Microsoft.Azure.Cosmos;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Diagnostics.HealthChecks;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// The readiness check keeps a replica out of rotation while Cosmos DB cannot be reached, and
/// lets it in once the account answers.
/// </summary>
public sealed class CosmosReadinessCheckTests
{
    [Fact]
    public async Task ReportsHealthy_WhenTheAccountAnswers()
    {
        var cosmos = new Mock<CosmosClient>();
        cosmos.Setup(c => c.ReadAccountAsync()).ReturnsAsync((AccountProperties)null!);

        var report = await RunAsync(cosmos.Object);

        Assert.Equal(HealthStatus.Healthy, report.Status);
    }

    [Fact]
    public async Task ReportsUnhealthy_WhenTheAccountIsUnreachable()
    {
        var cosmos = new Mock<CosmosClient>();
        cosmos.Setup(c => c.ReadAccountAsync()).ThrowsAsync(new HttpRequestException("Cosmos DB unreachable"));

        var report = await RunAsync(cosmos.Object);

        Assert.Equal(HealthStatus.Unhealthy, report.Status);
        Assert.IsType<HttpRequestException>(report.Entries["cosmos"].Exception);
    }

    private static async Task<HealthReport> RunAsync(CosmosClient cosmos)
    {
        await using var services = new ServiceCollection()
            .AddLogging()
            .AddSingleton(new CosmosContainerFactory(cosmos, "forge-control-plane"))
            .AddHealthChecks().AddCheck<CosmosReadinessCheck>("cosmos").Services
            .BuildServiceProvider();
        return await services.GetRequiredService<HealthCheckService>().CheckHealthAsync();
    }
}
