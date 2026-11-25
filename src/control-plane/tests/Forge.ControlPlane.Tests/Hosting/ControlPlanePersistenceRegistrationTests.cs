using Forge.ControlPlane.Services;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>architecture policy implementation selection for demo and real control-plane hosts.</summary>
public sealed class ControlPlanePersistenceRegistrationTests
{
    [Fact]
    public async Task DemoHost_KeepsTheInMemoryBackends()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);

        Assert.IsType<CellService>(factory.Services.GetRequiredService<ICellService>());
        Assert.IsType<CustomerService>(factory.Services.GetRequiredService<ICustomerService>());
        Assert.IsType<DrValidationService>(factory.Services.GetRequiredService<IDrValidationService>());
        Assert.IsType<ManifestService>(factory.Services.GetRequiredService<IManifestService>());
        Assert.IsType<PluginService>(factory.Services.GetRequiredService<IPluginService>());
        Assert.IsType<RecoveryService>(factory.Services.GetRequiredService<IRecoveryService>());
    }

    [Fact]
    public async Task RealHost_SelectsEveryCosmosBackend()
    {
        await using var factory = TestHosts.RealDeployment();

        Assert.IsType<CosmosCellService>(factory.Services.GetRequiredService<ICellService>());
        Assert.IsType<CosmosCustomerService>(factory.Services.GetRequiredService<ICustomerService>());
        Assert.IsType<CosmosDrValidationService>(factory.Services.GetRequiredService<IDrValidationService>());
        Assert.IsType<CosmosManifestService>(factory.Services.GetRequiredService<IManifestService>());
        Assert.IsType<CosmosPluginService>(factory.Services.GetRequiredService<IPluginService>());
        Assert.IsType<CosmosRecoveryService>(factory.Services.GetRequiredService<IRecoveryService>());
    }
}
