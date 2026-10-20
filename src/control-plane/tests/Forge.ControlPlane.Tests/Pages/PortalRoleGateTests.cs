using Bunit;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Pages.Blades;
using Microsoft.AspNetCore.Components;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// A change made in the portal needs the platform administrator role, as it does through GraphQL. The customer
/// blade and the manifest pages stay open to every signed-in user for reading, but only an administrator gets the
/// buttons that change something.
/// </summary>
public sealed class PortalRoleGateTests : PageTestBase
{
    [Theory]
    [InlineData(ForgeRoles.PlatformAdmin, true)]
    [InlineData(ForgeRoles.Operator, false)]
    public void CustomerBlade_IsEditableOnlyByAnAdministrator(string role, bool canEdit)
    {
        SignInAs(role);
        CustomerServiceMock
            .Setup(s => s.GetByIdAsync("cust-contoso", It.IsAny<CancellationToken>()))
            .ReturnsAsync(new Customer
            {
                Id = "cust-contoso",
                Name = "Contoso Ltd",
                Tier = RecoveryTier.Gold,
                DataResidency = "us",
                DeploymentModel = "saas-managed",
            });

        var cut = Render<CustomerEditBlade>(p => p.Add(x => x.CustomerId, "cust-contoso"));

        Assert.Equal(canEdit, HasButton(cut, "Save"));
        Assert.Equal(!canEdit, HasButton(cut, "Close"));
        Assert.Equal(!canEdit, cut.FindComponent<FluentTextInput>().Instance.ReadOnly);
        Assert.Equal(!canEdit, cut.Markup.Contains("read only", StringComparison.Ordinal));
    }

    [Theory]
    [InlineData(ForgeRoles.PlatformAdmin, true)]
    [InlineData(ForgeRoles.Operator, false)]
    public void ManifestDesigner_OffersSaveOnlyToAnAdministrator(string role, bool canCreate)
    {
        SignInAs(role);

        var cut = Render<ManifestDesigner>();

        Assert.Equal(canCreate, HasButton(cut, "Save"));
        Assert.Equal(!canCreate, cut.Markup.Contains("Creating a manifest requires the platform administrator role.", StringComparison.Ordinal));
        // Opening and validating an existing manifest stays open to everyone.
        Assert.True(HasButton(cut, "Validate"));
    }

    [Theory]
    [InlineData(ForgeRoles.PlatformAdmin, true)]
    [InlineData(ForgeRoles.Operator, false)]
    public void ManifestTemplates_OfferCreateOnlyToAnAdministrator(string role, bool canCreate)
    {
        SignInAs(role);
        ManifestServiceMock
            .Setup(s => s.ListTemplatesAsync(It.IsAny<CancellationToken>()))
            .ReturnsAsync(new[] { new ManifestTemplate { Id = "tmpl-enterprise", Name = "Enterprise", Description = "Full DR for a large estate" } });

        var cut = Render<ManifestTemplates>();

        cut.WaitForAssertion(() => Assert.Contains("Full DR for a large estate", cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Equal(canCreate, HasButton(cut, "Create from template"));
    }

    private void SignInAs(string role)
    {
        var auth = this.AddAuthorization();
        auth.SetAuthorized($"{role}-user");
        auth.SetRoles(role);
    }

    private static bool HasButton<TComponent>(IRenderedComponent<TComponent> cut, string text)
        where TComponent : IComponent =>
        cut.FindAll("fluent-button").Any(b => b.TextContent.Trim() == text);
}
