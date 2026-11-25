using Azure.ResourceManager.ContainerRegistry.Models;
using Forge.ControlPlane.Services;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Scope maps exist only on a Premium registry. The Azure provisioner reads the registry it is bound to and refuses
/// anything else with the SKU in the message, so a <c>PartnerAcr:RegistryName</c> pointing at a Basic registry is
/// reported as that, not as an opaque ARM failure.
/// </summary>
public sealed class AzurePartnerAcrProvisionerPremiumTests
{
    [Fact]
    public void APremiumRegistry_IsAccepted()
    {
        AzurePartnerAcrProvisioner.RequirePremium(ContainerRegistrySkuName.Premium, "acrforge");
    }

    [Theory]
    [InlineData("Basic")]
    [InlineData("Standard")]
    [InlineData("Classic")]
    public void AnyOtherSku_IsRefused_WithTheRegistryAndTheSkuInTheMessage(string sku)
    {
        var refusal = Assert.Throws<BusinessRuleException>(
            () => AzurePartnerAcrProvisioner.RequirePremium(new ContainerRegistrySkuName(sku), "acrforge"));

        Assert.Contains("acrforge", refusal.Message, StringComparison.Ordinal);
        Assert.Contains(sku, refusal.Message, StringComparison.Ordinal);
        Assert.Contains("Premium", refusal.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void ARegistryThatReportsNoSku_IsRefused()
    {
        var refusal = Assert.Throws<BusinessRuleException>(
            () => AzurePartnerAcrProvisioner.RequirePremium(null, "acrforge"));

        Assert.Contains("unknown SKU", refusal.Message, StringComparison.Ordinal);
    }
}
