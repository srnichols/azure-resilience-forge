using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Hosting;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace Forge.ControlPlane.Tests.Hosting;

/// <summary>
/// Which <see cref="IPartnerAcrProvisioner"/> each deployment gets. Registering a partner creates its registry
/// scope map first, so a deployment that cannot create one must say so and not pretend: the in-memory provisioner is for
/// demo mode only, and a real deployment without a Premium partner registry refuses registration.
/// </summary>
public sealed class PartnerAcrSelectionTests
{
    private static IPartnerAcrProvisioner ProvisionerOf(Microsoft.AspNetCore.Mvc.Testing.WebApplicationFactory<Program> factory) =>
        factory.Services.GetRequiredService<IPartnerAcrProvisioner>();

    [Fact]
    public void DemoMode_UsesTheInMemoryProvisioner()
    {
        using var factory = TestHosts.Create("Staging", demoMode: true);

        Assert.IsType<InMemoryPartnerAcrProvisioner>(ProvisionerOf(factory));
    }

    [Fact]
    public void ARealDeploymentWithoutAPartnerRegistry_RefusesRegistration_RatherThanPretendingToProvision()
    {
        using var factory = TestHosts.RealDeployment();

        Assert.IsType<UnavailablePartnerAcrProvisioner>(ProvisionerOf(factory));
    }

    [Fact]
    public void ARealDeploymentWithAPartnerRegistry_UsesTheAzureProvisioner()
    {
        using var factory = TestHosts.RealDeployment().WithWebHostBuilder(builder =>
        {
            builder.UseSetting("PartnerAcr:RegistryName", "acrtest");
            builder.UseSetting("PartnerAcr:SubscriptionId", "00000000-0000-0000-0000-000000000000");
            builder.UseSetting("PartnerAcr:ResourceGroupName", "rg-test");
        });

        Assert.IsType<AzurePartnerAcrProvisioner>(ProvisionerOf(factory));
    }

    [Theory]
    [InlineData("PartnerAcr:RegistryName", "acrtest")]
    [InlineData("PartnerAcr:SubscriptionId", "00000000-0000-0000-0000-000000000000")]
    [InlineData("PartnerAcr:ResourceGroupName", "rg-test")]
    public void ARealDeploymentWithOnlyPartOfThePartnerRegistrySettings_IsStillUnavailable(string key, string value)
    {
        using var factory = TestHosts.RealDeployment().WithWebHostBuilder(builder => builder.UseSetting(key, value));

        Assert.IsType<UnavailablePartnerAcrProvisioner>(ProvisionerOf(factory));
    }
}
