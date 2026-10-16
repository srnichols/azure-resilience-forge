using Bunit;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// The onboarding wizard's Finish creates the customer and onboards it once, so the customer gets exactly
/// one CELL, and the page reports the region the CELL actually landed in.
/// </summary>
public sealed class CustomerOnboardingTests : PageTestBase
{
    [Fact]
    public async Task Finish_OnboardsTheCustomerOnce_AndShowsWhereItsCellLanded()
    {
        var customer = new Customer
        {
            Id = "cust-fab",
            Name = "Fabrikam",
            Tier = RecoveryTier.Gold,
            DataResidency = "eu",
            DeploymentModel = "saas-managed",
        };
        // westus3 is full, so the CELL lands in the paired region.
        var cell = new Cell
        {
            Id = "cell-fab-01",
            CustomerId = customer.Id,
            Region = "eastus",
            Type = CellType.RecoveryTwinPersistent,
            Status = CellStatus.Provisioning,
            Size = "standard",
        };
        CustomerServiceMock
            .Setup(s => s.CreateAsync("Fabrikam", "Gold", "eu", "saas-managed", "admin@fabrikam.com", It.IsAny<CancellationToken>()))
            .ReturnsAsync(customer);
        CustomerServiceMock
            .Setup(s => s.OnboardAsync(customer.Id, "westus3", It.IsAny<CancellationToken>()))
            .ReturnsAsync(new OnboardingResult(customer with { OnboardedAt = DateTimeOffset.UtcNow }, cell));
        Render<FluentToastProvider>(); // the success toast needs the provider MainLayout hosts
        var cut = Render<CustomerOnboarding>();
        cut.Instance.Draft = new OnboardingDraft
        {
            Step = 4,
            Name = "Fabrikam",
            OwnerUpn = "admin@fabrikam.com",
            Tier = "Gold",
            DataResidency = "eu",
            Region = "westus3",
        };

        var wizard = cut.FindComponent<FluentWizard>();
        await cut.InvokeAsync(() => wizard.Instance.FinishAsync(validateEditContexts: false));

        cut.WaitForAssertion(() => Assert.Contains("CELL cell-fab-01 provisioned in eastus", cut.Markup.Replace("<strong>", "", StringComparison.Ordinal).Replace("</strong>", "", StringComparison.Ordinal)), DispatcherWait);
        CustomerServiceMock.Verify(s => s.OnboardAsync(customer.Id, "westus3", It.IsAny<CancellationToken>()), Times.Once);
        CellServiceMock.Verify(s => s.AssignAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
    }

    [Fact]
    public void TheRegionPicker_OffersExactlyTheRegionsTheServiceAccepts()
    {
        var cut = Render<CustomerOnboarding>();
        cut.Instance.Draft = new OnboardingDraft { Step = 2 };

        var picker = cut.FindComponents<FluentSelect<string, string>>().Single(s => s.Instance.Label == "Azure Region");

        Assert.Equal(CellRegions.All, picker.Instance.Items);
    }

    [Fact]
    public void ThePartnerPicker_OffersExactlyThePartnersThePluginServiceAccepts()
    {
        var cut = Render<CustomerOnboarding>();
        cut.Instance.Draft = new OnboardingDraft { Step = 2 };

        var picker = cut.FindComponents<FluentSelect<string, string>>().Single(s => s.Instance.Label == "Backup Partner");

        Assert.Equal(PartnerKeys.All, picker.Instance.Items);
        Assert.Equal(PartnerKeys.Litware, new OnboardingDraft().Partner);
    }
}
