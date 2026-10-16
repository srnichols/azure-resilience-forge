using AngleSharp.Dom;
using Bunit;
using Forge.ControlPlane.Components.Grid;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.FluentUI.AspNetCore.Components;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// The partner and module pages follow the catalog's rules (Batch 10c-1 / arch-review finding A-15): a module that
/// has been decided offers no decision, and a decision the service refuses becomes a toast that says why. The submit
/// form's rule, that only partners able to submit are offered, is tested with the blade (SubmitModuleBladeTests).
/// </summary>
public sealed class CapabilityCatalogPageTests : PageTestBase
{
    private static readonly CapabilityPartner ActivePartner = NewPartner("ptnr-a", "Active Partner", PartnerStatus.Active);
    private static readonly CapabilityPartner SuspendedPartner = NewPartner("ptnr-s", "Suspended Partner", PartnerStatus.Suspended);

    private readonly Mock<ICatalogService> _catalog = new();

    public CapabilityCatalogPageTests()
    {
        _catalog.Setup(c => c.ListPartnersAsync(It.IsAny<CancellationToken>())).ReturnsAsync([ActivePartner, SuspendedPartner]);
        _catalog.Setup(c => c.ListModulesAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>())).ReturnsAsync([]);
        Services.AddSingleton(_catalog.Object);
    }

    // ── modules ─────────────────────────────────────────────────────────────

    [Fact]
    public void OnlyModulesStillWaitingForReview_OfferADecision()
    {
        _catalog.Setup(c => c.ListModulesAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>())).ReturnsAsync(
        [
            NewModule("mod-submitted", ModuleReviewStatus.Submitted),
            NewModule("mod-in-review", ModuleReviewStatus.InReview),
            NewModule("mod-approved", ModuleReviewStatus.Approved),
            NewModule("mod-rejected", ModuleReviewStatus.Rejected),
        ]);

        var cut = Render<CapabilityModules>();
        cut.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);

        // Two modules are open, so there are two of each button; the decided ones have none.
        Assert.Equal(2, Buttons(cut, "Approve").Count);
        Assert.Equal(2, Buttons(cut, "Reject").Count);
    }

    // At 1440px with the navigation open, an fr share alone clipped Reject to "Rej"; the Actions column has a floor now.
    [Fact]
    public void TheActionsColumn_KeepsRoomForApproveAndReject()
    {
        _catalog.Setup(c => c.ListModulesAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>())).ReturnsAsync([NewModule("mod-1", ModuleReviewStatus.Submitted)]);

        var cut = Render<CapabilityModules>();
        cut.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);

        Assert.Contains($"minmax({GridColumns.TwoButtonsMinimum}, 1fr)", cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void ADecisionTheServiceRefuses_ShowsWhy_AndThePageLoadsAgain()
    {
        _catalog.Setup(c => c.ListModulesAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>())).ReturnsAsync([NewModule("mod-1", ModuleReviewStatus.Submitted)]);
        _catalog.Setup(c => c.ApproveModuleAsync("mod-1", null, It.IsAny<CancellationToken>()))
            .ThrowsAsync(new ConflictException("Module 'mod-1' was already rejected."));
        var toasts = Render<FluentToastProvider>();
        var cut = Render<CapabilityModules>();
        cut.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);

        Buttons(cut, "Approve").Single().Click();

        toasts.WaitForAssertion(() => Assert.Contains("Module 'mod-1' was already rejected.", toasts.Markup, StringComparison.Ordinal), DispatcherWait);
        _catalog.Verify(c => c.ListModulesAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()), Times.AtLeast(2));
    }

    [Fact]
    public void AnApproval_ShowsItDone_AndThePageLoadsAgain()
    {
        var submitted = NewModule("mod-1", ModuleReviewStatus.Submitted);
        _catalog.Setup(c => c.ListModulesAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>())).ReturnsAsync([submitted]);
        _catalog.Setup(c => c.ApproveModuleAsync("mod-1", null, It.IsAny<CancellationToken>())).ReturnsAsync(submitted with { ReviewStatus = ModuleReviewStatus.Approved });
        var toasts = Render<FluentToastProvider>();
        var cut = Render<CapabilityModules>();
        cut.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);

        Buttons(cut, "Approve").Single().Click();

        toasts.WaitForAssertion(() => Assert.Contains("Module 'mod-1' approved.", toasts.Markup, StringComparison.Ordinal), DispatcherWait);
        _catalog.Verify(c => c.ListModulesAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()), Times.AtLeast(2));
    }

    [Fact]
    public void AnUnexpectedFailureToDecide_ShowsAFixedToast_AndKeepsTheRowsAsTheyWere()
    {
        _catalog.Setup(c => c.ListModulesAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>())).ReturnsAsync([NewModule("mod-1", ModuleReviewStatus.Submitted)]);
        _catalog.Setup(c => c.RejectModuleAsync("mod-1", It.IsAny<string>(), It.IsAny<CancellationToken>()))
            .ThrowsAsync(new HttpRequestException("connection to cosmos-forge-dev refused"));
        var toasts = Render<FluentToastProvider>();
        var cut = Render<CapabilityModules>();
        cut.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);

        Buttons(cut, "Reject").Single().Click();

        toasts.WaitForAssertion(() => Assert.Contains("Couldn't reject the module.", toasts.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("cosmos-forge-dev", toasts.Markup, StringComparison.Ordinal);
        _catalog.Verify(c => c.ListModulesAsync(It.IsAny<string?>(), It.IsAny<CancellationToken>()), Times.Once);
    }

    // ── partners ────────────────────────────────────────────────────────────

    [Fact]
    public void AnActivePartnerOffersSuspend_AndASuspendedOneOffersReactivate()
    {
        var cut = Render<CapabilityPartners>();
        cut.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);

        Assert.Single(Buttons(cut, "Suspend"));
        Assert.Single(Buttons(cut, "Reactivate"));
    }

    [Fact]
    public void SuspendingAPartner_AsksTheService_ToSuspendThatPartner_ThenShowsHowItStands()
    {
        _catalog.Setup(c => c.SuspendPartnerAsync("ptnr-a", It.IsAny<CancellationToken>())).ReturnsAsync(ActivePartner with { Status = PartnerStatus.Suspended });
        var toasts = Render<FluentToastProvider>();
        var cut = Render<CapabilityPartners>();
        cut.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);

        Buttons(cut, "Suspend").Single().Click();

        toasts.WaitForAssertion(() => Assert.Contains("Partner 'Active Partner' suspended.", toasts.Markup, StringComparison.Ordinal), DispatcherWait);
        _catalog.Verify(c => c.SuspendPartnerAsync("ptnr-a", It.IsAny<CancellationToken>()), Times.Once);
        _catalog.Verify(c => c.ListPartnersAsync(It.IsAny<CancellationToken>()), Times.AtLeast(2));
    }

    [Fact]
    public void AChangeThatLostARace_ShowsWhy_AndThePageLoadsAgain()
    {
        _catalog.Setup(c => c.SuspendPartnerAsync("ptnr-a", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new ConflictException("Partner 'ptnr-a' was changed by someone else at the same time. Reload it and try again."));
        var toasts = Render<FluentToastProvider>();
        var cut = Render<CapabilityPartners>();
        cut.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);

        Buttons(cut, "Suspend").Single().Click();

        toasts.WaitForAssertion(() => Assert.Contains("Partner 'ptnr-a' was changed by someone else at the same time.", toasts.Markup, StringComparison.Ordinal), DispatcherWait);
        _catalog.Verify(c => c.ListPartnersAsync(It.IsAny<CancellationToken>()), Times.AtLeast(2));
    }

    [Fact]
    public void AnUnexpectedFailure_ShowsAFixedToast_AndKeepsTheRowsAsTheyWere()
    {
        _catalog.Setup(c => c.SuspendPartnerAsync("ptnr-a", It.IsAny<CancellationToken>()))
            .ThrowsAsync(new HttpRequestException("connection to cosmos-forge-dev refused"));
        var toasts = Render<FluentToastProvider>();
        var cut = Render<CapabilityPartners>();
        cut.WaitForElement("tbody tr.fluent-data-grid-row", DispatcherWait);

        Buttons(cut, "Suspend").Single().Click();

        toasts.WaitForAssertion(() => Assert.Contains("Couldn't suspend the partner.", toasts.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("cosmos-forge-dev", toasts.Markup, StringComparison.Ordinal);
        _catalog.Verify(c => c.ListPartnersAsync(It.IsAny<CancellationToken>()), Times.Once);
    }

    // ── helpers ─────────────────────────────────────────────────────────────

    private static List<IElement> Buttons<TComponent>(IRenderedComponent<TComponent> cut, string text)
        where TComponent : Microsoft.AspNetCore.Components.IComponent =>
        cut.FindAll("fluent-button").Where(button => button.TextContent.Trim() == text).ToList();

    private static CapabilityPartner NewPartner(string id, string name, string status) => new()
    {
        Id = id,
        Name = name,
        Tier = "standard",
        ContactEmail = $"{id}@example.com",
        Status = status,
    };

    private static CapabilityModule NewModule(string id, string status) => new()
    {
        Id = id,
        PartnerId = "ptnr-a",
        Name = id,
        Version = "1.0.0",
        Kind = "scan",
        AttachmentPoints = ["onScan"],
        ReviewStatus = status,
    };
}
