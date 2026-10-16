using Bunit;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// A page opens its create form as a blade by naming the blade's parameters in an anonymous object, which the blade host
/// matches to the blade's parameters by name when it builds the blade. A misspelt name compiles and fails only when
/// someone clicks, so these press the real page button with a real blade host beside it, and check that the blade comes
/// up with what the page loaded, and that saving through it loads the page again.
/// </summary>
public sealed class BladeOpeningTests : BladeTestBase
{
    private static readonly CapabilityPartner ActivePartner = NewPartner("ptnr-a", "Active Partner", PartnerStatus.Active);
    private static readonly CapabilityPartner SuspendedPartner = NewPartner("ptnr-s", "Suspended Partner", PartnerStatus.Suspended);
    private static readonly ManifestTemplate Template = new() { Id = "tmpl-enterprise", Name = "Enterprise", Description = "Full DR for a large estate" };
    private static readonly Customer Contoso = new() { Id = "cust-contoso", Name = "Contoso Ltd", Tier = RecoveryTier.Gold, DataResidency = "us", DeploymentModel = "saas-managed" };

    private readonly Mock<ICatalogService> _catalog = new();

    public BladeOpeningTests()
    {
        _catalog.Setup(c => c.ListPartnersAsync(It.IsAny<CancellationToken>())).ReturnsAsync([ActivePartner, SuspendedPartner]);
        _catalog.Setup(c => c.ListModulesAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>())).ReturnsAsync([]);
        Services.AddSingleton(_catalog.Object);
        ManifestServiceMock.Setup(s => s.ListTemplatesAsync(It.IsAny<CancellationToken>())).ReturnsAsync([Template]);
        CustomerServiceMock.Setup(s => s.ListAsync(It.IsAny<CancellationToken>())).ReturnsAsync([Contoso]);
    }

    [Fact]
    public void TheModulesPage_OpensTheSubmitBlade_WithThePartnersItLoaded()
    {
        var host = Render<BladeHost>();
        var page = Render<CapabilityModules>();
        page.WaitForAssertion(() => Assert.Contains("No modules", page.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Empty(Blades.Stack);

        Button(page, "+ Submit Module").Click();

        host.WaitForAssertion(() => Assert.Contains("Submit Module", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Equal(["ptnr-a"], OptionValues(host, "Partner"));
    }

    [Fact]
    public async Task ASubmittedModule_LoadsTheModulesPageAgain_AndTheBladeCloses()
    {
        Render<FluentToastProvider>();
        _catalog
            .Setup(c => c.SubmitModuleAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<string>(), It.IsAny<string>(), It.IsAny<IReadOnlyList<string>>(), It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(new CapabilityModule { Id = "mod-new", PartnerId = "ptnr-a", Name = "scan-module", Version = "1.0.0", Kind = "data-plane", AttachmentPoints = ["onScan"], ReviewStatus = ModuleReviewStatus.Submitted });
        var host = Render<BladeHost>();
        var page = Render<CapabilityModules>();
        page.WaitForAssertion(() => Assert.Contains("No modules", page.Markup, StringComparison.Ordinal), DispatcherWait);
        Button(page, "+ Submit Module").Click();
        host.WaitForAssertion(() => Assert.Single(Blades.Stack), DispatcherWait);
        await TypeAsync(host, "Module name", "scan-module");
        await TypeAsync(host, "Attachment points (comma-separated)", "onScan");

        Button(host, "Submit").Click();

        page.WaitForAssertion(() => _catalog.Verify(c => c.ListModulesAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()), Times.AtLeast(2)), DispatcherWait);
        Assert.Empty(Blades.Stack);
    }

    [Fact]
    public void ThePartnersPage_OpensTheRegisterBlade()
    {
        var host = Render<BladeHost>();
        var page = Render<CapabilityPartners>();
        page.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);
        Assert.Empty(Blades.Stack);

        Button(page, "+ Register Partner").Click();

        host.WaitForAssertion(() => Assert.Contains("Register Partner", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Equal(["preferred", "standard"], OptionValues(host, "Tier"));
    }

    [Fact]
    public async Task ARegisteredPartner_LoadsThePartnersPageAgain_AndTheBladeCloses()
    {
        Render<FluentToastProvider>();
        _catalog
            .Setup(c => c.RegisterPartnerAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<string>(), It.IsAny<string?>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync(NewPartner("ptnr-new", "Acme Backup", PartnerStatus.Active));
        var host = Render<BladeHost>();
        var page = Render<CapabilityPartners>();
        page.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);
        Button(page, "+ Register Partner").Click();
        host.WaitForAssertion(() => Assert.Single(Blades.Stack), DispatcherWait);
        await TypeAsync(host, "Partner name", "Acme Backup");
        await TypeAsync(host, "Contact email", "ops@acme.example");

        Button(host, "Register").Click();

        page.WaitForAssertion(() => _catalog.Verify(c => c.ListPartnersAsync(It.IsAny<CancellationToken>()), Times.AtLeast(2)), DispatcherWait);
        Assert.Empty(Blades.Stack);
    }

    [Fact]
    public void TheTemplatesPage_OpensTheInstantiateBlade_ForThatTemplate_WithTheCustomersItLoaded()
    {
        var host = Render<BladeHost>();
        var page = Render<ManifestTemplates>();
        page.WaitForAssertion(() => Assert.Contains("Full DR for a large estate", page.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Empty(Blades.Stack);

        Button(page, "Create from template").Click();

        host.WaitForAssertion(() => Assert.Contains("Instantiate template — Enterprise", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Equal(["cust-contoso"], OptionValues(host, "Customer"));
    }

    private static CapabilityPartner NewPartner(string id, string name, string status) => new()
    {
        Id = id,
        Name = name,
        Tier = "standard",
        ContactEmail = $"{id}@example.com",
        Status = status,
    };
}
