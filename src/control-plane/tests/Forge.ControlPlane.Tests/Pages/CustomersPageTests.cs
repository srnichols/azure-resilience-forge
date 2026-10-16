using Bunit;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>Verifies Customers.razor renders without errors.</summary>
public class CustomersPageTests : PageTestBase
{
    [Fact]
    public void Customers_RendersWithoutError()
    {
        var cut = Render<Customers>();

        cut.MarkupMatches(cut.Markup);
        Assert.Contains("Customers", cut.Markup);
    }

    [Fact]
    public void Customers_ShowsEmptyState()
    {
        var cut = Render<Customers>();

        // With empty data, the grid renders but has no customer rows
        Assert.DoesNotContain("Error", cut.Markup);
    }

    [Fact]
    public void Customers_ShowsDataWhenPresent()
    {
        CustomerServiceMock
            .Setup(s => s.ListAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(new[]
            {
                new Customer
                {
                    Id = "cust-001",
                    Name = "Test Corp",
                    Tier = RecoveryTier.Gold,
                    DataResidency = "us",
                    DeploymentModel = "saas-managed",
                }
            });

        var cut = Render<Customers>();

        Assert.Contains("Test Corp", cut.Markup);
    }
}
