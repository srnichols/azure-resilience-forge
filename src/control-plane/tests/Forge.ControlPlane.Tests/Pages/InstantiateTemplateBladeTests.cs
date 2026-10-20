using Bunit;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages.Blades;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Components;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// The Instantiate Template blade, which replaced the Manifest Templates page's dialog. It names the template, offers
/// the customers by name and tier, creates the manifest for the one picked and opens it in the designer. The page offers
/// it only to an administrator and the blade checks the role again, so a change in the meantime still creates nothing.
/// </summary>
public sealed class InstantiateTemplateBladeTests : BladeTestBase
{
    private static readonly ManifestTemplate Template = new() { Id = "tmpl-enterprise", Name = "Enterprise", Description = "Full DR for a large estate" };
    private static readonly Customer Contoso = NewCustomer("cust-contoso", "Contoso Ltd", RecoveryTier.Gold);
    private static readonly Customer Fabrikam = NewCustomer("cust-fabrikam", "Fabrikam", RecoveryTier.Silver);

    private readonly RecordingLogger<InstantiateTemplateBlade> _log = new();

    public InstantiateTemplateBladeTests()
    {
        Services.AddSingleton<ILogger<InstantiateTemplateBlade>>(_log);
        ManifestServiceMock
            .Setup(s => s.CreateFromTemplateAsync("tmpl-enterprise", It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ReturnsAsync((string _, string customerId, CancellationToken _) => NewManifest(customerId));
    }

    [Fact]
    public async Task ItNamesTheTemplate_AndOffersEachCustomerByNameAndTier_StartingOnTheFirst()
    {
        var host = await OpenBladeAsync(Contoso, Fabrikam);

        Assert.Contains("Instantiate template — Enterprise", host.Markup, StringComparison.Ordinal);
        Assert.Equal(["cust-contoso", "cust-fabrikam"], OptionValues(host, "Customer"));
        Assert.Equal(["Contoso Ltd (Gold)", "Fabrikam (Silver)"], OptionTexts(host, "Customer"));
        Assert.Equal("cust-contoso", SelectedOf(host, "Customer"));
    }

    [Fact]
    public async Task WithNoCustomer_CreateIsOff()
    {
        var host = await OpenBladeAsync();

        Assert.True(IsDisabled(Button(host, "Create")));
    }

    [Fact]
    public async Task ItCreatesTheManifestForTheCustomerPicked_ThenSaysSo_Closes_AndOpensItInTheDesigner()
    {
        var toasts = Render<FluentToastProvider>();
        var host = await OpenBladeAsync(Contoso, Fabrikam);
        await PickAsync(host, "Customer", "cust-fabrikam");

        Button(host, "Create").Click();

        toasts.WaitForAssertion(() => Assert.Contains("Manifest 'DR for cust-fabrikam' created from Enterprise.", toasts.Markup, StringComparison.Ordinal), DispatcherWait);
        ManifestServiceMock.Verify(s => s.CreateFromTemplateAsync("tmpl-enterprise", "cust-fabrikam", It.IsAny<CancellationToken>()), Times.Once);
        Assert.Empty(Blades.Stack);
        Assert.EndsWith("/manifests/designer?id=man-cust-fabrikam", Services.GetRequiredService<NavigationManager>().Uri, StringComparison.Ordinal);
    }

    [Fact]
    public async Task ForAnOperator_ItSaysWhyAnAdministratorIsNeeded_AndCreatesNothing()
    {
        var auth = this.AddAuthorization();
        auth.SetAuthorized("operator-user");
        auth.SetRoles(ForgeRoles.Operator);
        var host = await OpenBladeAsync(Contoso);
        var before = Services.GetRequiredService<NavigationManager>().Uri;

        Button(host, "Create").Click();

        host.WaitForAssertion(() => Assert.Contains("Creating a manifest requires the platform administrator role.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        ManifestServiceMock.Verify(s => s.CreateFromTemplateAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
        Assert.Single(Blades.Stack);
        Assert.Equal(before, Services.GetRequiredService<NavigationManager>().Uri);
    }

    [Fact]
    public async Task AServiceRefusal_ShowsItsOwnWords_AndKeepsTheBladeOpen()
    {
        ManifestServiceMock
            .Setup(s => s.CreateFromTemplateAsync("tmpl-enterprise", "cust-contoso", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new NotFoundException("Customer 'cust-contoso' was not found."));
        var host = await OpenBladeAsync(Contoso);

        Button(host, "Create").Click();

        host.WaitForAssertion(() => Assert.Contains("Customer 'cust-contoso' was not found.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Single(Blades.Stack);
    }

    [Fact]
    public async Task AnUnexpectedFailure_ShowsAFixedMessage_LogsWhy_AndKeepsTheBladeOpen()
    {
        var failure = new HttpRequestException("connection to cosmos-forge-dev refused");
        ManifestServiceMock
            .Setup(s => s.CreateFromTemplateAsync("tmpl-enterprise", "cust-contoso", It.IsAny<CancellationToken>()))
            .ThrowsAsync(failure);
        var host = await OpenBladeAsync(Contoso);
        var before = Services.GetRequiredService<NavigationManager>().Uri;

        Button(host, "Create").Click();

        host.WaitForAssertion(() => Assert.Contains("Couldn't create the manifest.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("cosmos-forge-dev", host.Markup, StringComparison.Ordinal);
        Assert.Contains(_log.Entries, entry => entry.Level == LogLevel.Error && ReferenceEquals(entry.Exception, failure));
        Assert.Single(Blades.Stack);
        Assert.Equal(before, Services.GetRequiredService<NavigationManager>().Uri);
        Assert.False(IsDisabled(Button(host, "Create")));
    }

    [Fact]
    public async Task WhileCreating_BothButtonsAreOff_SoItCannotGoTwice()
    {
        Render<FluentToastProvider>();
        var pending = new TaskCompletionSource<Manifest>();
        ManifestServiceMock
            .Setup(s => s.CreateFromTemplateAsync("tmpl-enterprise", "cust-contoso", It.IsAny<CancellationToken>()))
            .Returns(pending.Task);
        var host = await OpenBladeAsync(Contoso);

        Button(host, "Create").Click();

        host.WaitForAssertion(() => Assert.True(IsDisabled(Button(host, "Create"))), DispatcherWait);
        Assert.True(IsDisabled(Button(host, "Cancel")));

        pending.SetResult(NewManifest("cust-contoso"));
        host.WaitForAssertion(() => Assert.Empty(Blades.Stack), DispatcherWait);
    }

    [Fact]
    public async Task ARetryAfterAFailure_NoLongerShowsTheEarlierMessage()
    {
        Render<FluentToastProvider>();
        ManifestServiceMock
            .Setup(s => s.CreateFromTemplateAsync("tmpl-enterprise", "cust-contoso", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new HttpRequestException("connection to cosmos-forge-dev refused"));
        var host = await OpenBladeAsync(Contoso);
        Button(host, "Create").Click();
        host.WaitForAssertion(() => Assert.Contains("Couldn't create the manifest.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        var pending = new TaskCompletionSource<Manifest>();
        ManifestServiceMock
            .Setup(s => s.CreateFromTemplateAsync("tmpl-enterprise", "cust-contoso", It.IsAny<CancellationToken>()))
            .Returns(pending.Task);

        Button(host, "Create").Click();

        host.WaitForAssertion(() => Assert.True(IsDisabled(Button(host, "Create"))), DispatcherWait);
        Assert.DoesNotContain("Couldn't create the manifest.", host.Markup, StringComparison.Ordinal);

        pending.SetResult(NewManifest("cust-contoso"));
        host.WaitForAssertion(() => Assert.Empty(Blades.Stack), DispatcherWait);
    }

    [Fact]
    public async Task Cancel_ClosesTheBlade_WithoutCreatingAnything()
    {
        var host = await OpenBladeAsync(Contoso);

        Button(host, "Cancel").Click();

        Assert.Empty(Blades.Stack);
        ManifestServiceMock.Verify(s => s.CreateFromTemplateAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<CancellationToken>()), Times.Never);
    }

    private Task<IRenderedComponent<BladeHost>> OpenBladeAsync(params Customer[] customers) =>
        OpenAsync<InstantiateTemplateBlade>(new { Template, Customers = (IReadOnlyList<Customer>)customers });

    private static Customer NewCustomer(string id, string name, RecoveryTier tier) => new()
    {
        Id = id,
        Name = name,
        Tier = tier,
        DataResidency = "us",
        DeploymentModel = "saas-managed",
    };

    private static Manifest NewManifest(string customerId) => new()
    {
        Id = $"man-{customerId}",
        CustomerId = customerId,
        Name = $"DR for {customerId}",
        Version = "1.0.0",
        TemplateType = "enterprise",
    };
}
