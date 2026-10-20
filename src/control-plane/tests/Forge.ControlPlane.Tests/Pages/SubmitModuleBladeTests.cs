using System.Linq.Expressions;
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
/// The Submit Module blade, which replaced the Capability Modules page's dialog. It offers only the partners that can
/// submit, asks for what a submission needs, sends what was typed, and says what happened: a refusal in the service's
/// own words, any other failure in a fixed message with the cause in the log.
/// </summary>
public sealed class SubmitModuleBladeTests : BladeTestBase
{
    private static readonly CapabilityPartner ActivePartner = NewPartner("ptnr-a", "Active Partner", PartnerStatus.Active);
    private static readonly CapabilityPartner SuspendedPartner = NewPartner("ptnr-s", "Suspended Partner", PartnerStatus.Suspended);
    private static readonly string[] SubmittedPoints = ["onIngest", "onScan"];

    private static readonly Expression<Func<ICatalogService, Task<CapabilityModule>>> AnySubmission = catalog =>
        catalog.SubmitModuleAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<string>(), It.IsAny<string>(), It.IsAny<IReadOnlyList<string>>(), It.IsAny<string?>(), It.IsAny<CancellationToken>());

    private readonly Mock<ICatalogService> _catalog = new();
    private readonly RecordingLogger<SubmitModuleBlade> _log = new();
    private int _saved;

    public SubmitModuleBladeTests()
    {
        Services.AddSingleton(_catalog.Object);
        Services.AddSingleton<ILogger<SubmitModuleBlade>>(_log);
        _catalog.Setup(AnySubmission).ReturnsAsync(NewModule("scan-module", "1.0.0"));
    }

    [Fact]
    public async Task ItOffersOnlyPartnersThatCanSubmit_StartingOnTheFirstOfThem()
    {
        var host = await OpenBladeAsync(SuspendedPartner, ActivePartner);

        Assert.Equal(["ptnr-a"], OptionValues(host, "Partner"));
        Assert.Equal(["Active Partner"], OptionTexts(host, "Partner"));
        Assert.Equal("ptnr-a", SelectedOf(host, "Partner"));
        Assert.DoesNotContain("No partner is active", host.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public async Task ItOffersTheFiveKinds_StartingOnDataPlane()
    {
        var host = await OpenBladeAsync(ActivePartner);

        Assert.Equal(["data-plane", "scan", "forensics", "runbook", "avm"], OptionValues(host, "Kind"));
        Assert.Equal("data-plane", SelectedOf(host, "Kind"));
    }

    [Fact]
    public async Task WithNoActivePartner_ItOffersNone_AndSaysWhy()
    {
        var host = await OpenBladeAsync(SuspendedPartner);

        Assert.Empty(OptionValues(host, "Partner"));
        Assert.Contains("No partner is active. Register or reactivate a partner before submitting a module.", host.Markup, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(true, "")]
    [InlineData(true, "   ")]
    [InlineData(false, "scan-module")]
    public async Task WithoutAPartnerOrAName_ItSaysSo_AndSubmitsNothing(bool anActivePartner, string name)
    {
        var host = anActivePartner ? await OpenBladeAsync(ActivePartner) : await OpenBladeAsync(SuspendedPartner);
        await TypeAsync(host, "Module name", name);
        await TypeAsync(host, "Attachment points (comma-separated)", "onScan");

        Button(host, "Submit").Click();

        host.WaitForAssertion(() => Assert.Contains("Partner and name are required.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        _catalog.Verify(AnySubmission, Times.Never);
        Assert.Single(Blades.Stack);
    }

    [Theory]
    [InlineData("")]
    [InlineData(" , ,")]
    public async Task WithoutAttachmentPoints_ItSaysSo_AndSubmitsNothing(string typed)
    {
        var host = await OpenBladeAsync(ActivePartner);
        await TypeAsync(host, "Module name", "scan-module");
        await TypeAsync(host, "Attachment points (comma-separated)", typed);

        Button(host, "Submit").Click();

        host.WaitForAssertion(() => Assert.Contains("At least one attachment point is required.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        _catalog.Verify(AnySubmission, Times.Never);
        Assert.Single(Blades.Stack);
    }

    [Fact]
    public async Task ItSubmitsWhatWasEntered_ThenSaysSo_TellsThePage_AndCloses()
    {
        var toasts = Render<FluentToastProvider>();
        _catalog.Setup(AnySubmission).ReturnsAsync(NewModule("scan-module", "2.1.0"));
        var host = await OpenBladeAsync(ActivePartner);
        await TypeAsync(host, "Module name", "scan-module");
        await TypeAsync(host, "Version (SemVer)", "2.1.0");
        await PickAsync(host, "Kind", "scan");
        await TypeAsync(host, "Attachment points (comma-separated)", " onIngest, ,onScan ,");

        Button(host, "Submit").Click();

        toasts.WaitForAssertion(() => Assert.Contains("Module 'scan-module' v2.1.0 submitted.", toasts.Markup, StringComparison.Ordinal), DispatcherWait);
        _catalog.Verify(
            c => c.SubmitModuleAsync("ptnr-a", "scan-module", "2.1.0", "scan", It.Is<IReadOnlyList<string>>(points => points.SequenceEqual(SubmittedPoints)), null, It.IsAny<CancellationToken>()),
            Times.Once);
        Assert.Equal(1, _saved);
        Assert.Empty(Blades.Stack);
    }

    [Theory]
    [InlineData("", null)]
    [InlineData("   ", null)]
    [InlineData("avm/res/network/virtual-network", "avm/res/network/virtual-network")]
    public async Task TheAvmReference_IsSentOnlyWhenOneWasTyped(string typed, string? sent)
    {
        var host = await OpenBladeAsync(ActivePartner);
        await TypeAsync(host, "Module name", "scan-module");
        await TypeAsync(host, "Attachment points (comma-separated)", "onScan");
        await TypeAsync(host, "AVM reference (optional)", typed);

        Button(host, "Submit").Click();

        host.WaitForAssertion(
            () => _catalog.Verify(c => c.SubmitModuleAsync("ptnr-a", "scan-module", "1.0.0", "data-plane", It.IsAny<IReadOnlyList<string>>(), sent, It.IsAny<CancellationToken>()), Times.Once),
            DispatcherWait);
    }

    [Fact]
    public async Task AServiceRefusal_ShowsItsOwnWords_AndKeepsTheBladeOpen()
    {
        _catalog.Setup(AnySubmission).ThrowsAsync(new BusinessRuleException("Partner 'ptnr-a' is suspended, so it can't submit modules."));
        var host = await OpenBladeAsync(ActivePartner);
        await TypeAsync(host, "Module name", "scan-module");
        await TypeAsync(host, "Attachment points (comma-separated)", "onScan");

        Button(host, "Submit").Click();

        host.WaitForAssertion(() => Assert.Contains("is suspended, so it can't submit modules.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Equal(0, _saved);
        Assert.Single(Blades.Stack);
    }

    [Fact]
    public async Task AnUnexpectedFailure_ShowsAFixedMessage_LogsWhy_AndKeepsTheBladeOpen()
    {
        var failure = new HttpRequestException("connection to cosmos-forge-dev refused");
        _catalog.Setup(AnySubmission).ThrowsAsync(failure);
        var host = await OpenBladeAsync(ActivePartner);
        await TypeAsync(host, "Module name", "scan-module");
        await TypeAsync(host, "Attachment points (comma-separated)", "onScan");

        Button(host, "Submit").Click();

        host.WaitForAssertion(() => Assert.Contains("Couldn't submit the module.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("cosmos-forge-dev", host.Markup, StringComparison.Ordinal);
        Assert.Contains(_log.Entries, entry => entry.Level == LogLevel.Error && ReferenceEquals(entry.Exception, failure));
        Assert.Equal(0, _saved);
        Assert.Single(Blades.Stack);
        Assert.False(IsDisabled(Button(host, "Submit")));
    }

    [Fact]
    public async Task WhileSubmitting_BothButtonsAreOff_SoItCannotGoTwice()
    {
        Render<FluentToastProvider>();
        var pending = new TaskCompletionSource<CapabilityModule>();
        _catalog.Setup(AnySubmission).Returns(pending.Task);
        var host = await OpenBladeAsync(ActivePartner);
        await TypeAsync(host, "Module name", "scan-module");
        await TypeAsync(host, "Attachment points (comma-separated)", "onScan");

        Button(host, "Submit").Click();

        Assert.True(IsDisabled(Button(host, "Submit")));
        Assert.True(IsDisabled(Button(host, "Cancel")));

        pending.SetResult(NewModule("scan-module", "1.0.0"));
        host.WaitForAssertion(() => Assert.Empty(Blades.Stack), DispatcherWait);
    }

    [Fact]
    public async Task ARetryAfterAFix_NoLongerShowsTheEarlierMessage()
    {
        Render<FluentToastProvider>();
        var pending = new TaskCompletionSource<CapabilityModule>();
        _catalog.Setup(AnySubmission).Returns(pending.Task);
        var host = await OpenBladeAsync(ActivePartner);
        Button(host, "Submit").Click();
        host.WaitForAssertion(() => Assert.Contains("Partner and name are required.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        await TypeAsync(host, "Module name", "scan-module");
        await TypeAsync(host, "Attachment points (comma-separated)", "onScan");

        Button(host, "Submit").Click();

        host.WaitForAssertion(() => Assert.True(IsDisabled(Button(host, "Submit"))), DispatcherWait);
        Assert.DoesNotContain("Partner and name are required.", host.Markup, StringComparison.Ordinal);

        pending.SetResult(NewModule("scan-module", "1.0.0"));
        host.WaitForAssertion(() => Assert.Empty(Blades.Stack), DispatcherWait);
    }

    [Fact]
    public async Task Cancel_ClosesTheBlade_WithoutSubmitting()
    {
        var host = await OpenBladeAsync(ActivePartner);

        Button(host, "Cancel").Click();

        Assert.Empty(Blades.Stack);
        _catalog.Verify(AnySubmission, Times.Never);
        Assert.Equal(0, _saved);
    }

    private Task<IRenderedComponent<BladeHost>> OpenBladeAsync(params CapabilityPartner[] partners) =>
        OpenAsync<SubmitModuleBlade>(new { Partners = (IReadOnlyList<CapabilityPartner>)partners, OnSaved = EventCallback.Factory.Create(this, Saved) });

    private void Saved() => _saved++;

    private static CapabilityPartner NewPartner(string id, string name, string status) => new()
    {
        Id = id,
        Name = name,
        Tier = "standard",
        ContactEmail = $"{id}@example.com",
        Status = status,
    };

    private static CapabilityModule NewModule(string name, string version) => new()
    {
        Id = "mod-new",
        PartnerId = "ptnr-a",
        Name = name,
        Version = version,
        Kind = "scan",
        AttachmentPoints = ["onScan"],
        ReviewStatus = ModuleReviewStatus.Submitted,
    };
}
