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
/// The Register Partner blade, which replaced the Capability Partners page's dialog. It asks for a name and a contact,
/// sends what was typed, and says what happened: a refusal in the service's own words, any other failure in a fixed
/// message with the cause in the log.
/// </summary>
public sealed class RegisterPartnerBladeTests : BladeTestBase
{
    private static readonly Expression<Func<ICatalogService, Task<CapabilityPartner>>> AnyRegistration = catalog =>
        catalog.RegisterPartnerAsync(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<string>(), It.IsAny<string?>(), It.IsAny<CancellationToken>());

    private readonly Mock<ICatalogService> _catalog = new();
    private readonly RecordingLogger<RegisterPartnerBlade> _log = new();
    private int _saved;

    public RegisterPartnerBladeTests()
    {
        Services.AddSingleton(_catalog.Object);
        Services.AddSingleton<ILogger<RegisterPartnerBlade>>(_log);
        _catalog.Setup(AnyRegistration).ReturnsAsync(NewPartner("Acme Backup"));
    }

    [Fact]
    public async Task ItOffersBothTiers_StartingOnStandard()
    {
        var host = await OpenBladeAsync();

        Assert.Equal(["preferred", "standard"], OptionValues(host, "Tier"));
        Assert.Equal("standard", SelectedOf(host, "Tier"));
    }

    [Theory]
    [InlineData("", "ops@acme.example")]
    [InlineData("   ", "ops@acme.example")]
    [InlineData("Acme Backup", "")]
    [InlineData("Acme Backup", "   ")]
    public async Task WithoutANameOrAContactEmail_ItSaysSo_AndRegistersNothing(string name, string contact)
    {
        var host = await OpenBladeAsync();
        await TypeAsync(host, "Partner name", name);
        await TypeAsync(host, "Contact email", contact);

        Button(host, "Register").Click();

        host.WaitForAssertion(() => Assert.Contains("Name and contact email are required.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        _catalog.Verify(AnyRegistration, Times.Never);
        Assert.Single(Blades.Stack);
    }

    [Fact]
    public async Task ItRegistersWhatWasEntered_ThenSaysSo_TellsThePage_AndCloses()
    {
        var toasts = Render<FluentToastProvider>();
        var host = await OpenBladeAsync();
        await TypeAsync(host, "Partner name", "Acme Backup");
        await PickAsync(host, "Tier", "preferred");
        await TypeAsync(host, "Contact email", "ops@acme.example");
        await TypeInAreaAsync(host, "Notes (optional)", "Primary vendor");

        Button(host, "Register").Click();

        toasts.WaitForAssertion(() => Assert.Contains("Partner 'Acme Backup' registered.", toasts.Markup, StringComparison.Ordinal), DispatcherWait);
        _catalog.Verify(c => c.RegisterPartnerAsync("Acme Backup", "preferred", "ops@acme.example", "Primary vendor", It.IsAny<CancellationToken>()), Times.Once);
        Assert.Equal(1, _saved);
        Assert.Empty(Blades.Stack);
    }

    [Theory]
    [InlineData("", null)]
    [InlineData("   ", null)]
    public async Task TheNotes_AreSentOnlyWhenSomeWereTyped(string typed, string? sent)
    {
        var host = await OpenBladeAsync();
        await TypeAsync(host, "Partner name", "Acme Backup");
        await TypeAsync(host, "Contact email", "ops@acme.example");
        await TypeInAreaAsync(host, "Notes (optional)", typed);

        Button(host, "Register").Click();

        host.WaitForAssertion(
            () => _catalog.Verify(c => c.RegisterPartnerAsync("Acme Backup", "standard", "ops@acme.example", sent, It.IsAny<CancellationToken>()), Times.Once),
            DispatcherWait);
    }

    [Fact]
    public async Task AServiceRefusal_ShowsItsOwnWords_AndKeepsTheBladeOpen()
    {
        _catalog.Setup(AnyRegistration).ThrowsAsync(new ConflictException("A partner named 'Acme Backup' is already registered."));
        var host = await OpenBladeAsync();
        await TypeAsync(host, "Partner name", "Acme Backup");
        await TypeAsync(host, "Contact email", "ops@acme.example");

        Button(host, "Register").Click();

        host.WaitForAssertion(() => Assert.Contains("A partner named 'Acme Backup' is already registered.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Equal(0, _saved);
        Assert.Single(Blades.Stack);
    }

    [Fact]
    public async Task AnArgumentRefusal_ShowsTheServicesWordsWithoutTheFrameworksAdditions_AndKeepsTheBladeOpen()
    {
        _catalog.Setup(AnyRegistration).ThrowsAsync(new ArgumentException("Partner name is too long (300 characters; the most is 200).", "name"));
        var host = await OpenBladeAsync();
        await TypeAsync(host, "Partner name", "Acme Backup");
        await TypeAsync(host, "Contact email", "ops@acme.example");

        Button(host, "Register").Click();

        host.WaitForAssertion(() => Assert.Contains("Partner name is too long (300 characters; the most is 200).", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("(Parameter", host.Markup, StringComparison.Ordinal);
        Assert.Equal(0, _saved);
        Assert.Single(Blades.Stack);
    }

    [Fact]
    public async Task AnUnexpectedFailure_ShowsAFixedMessage_LogsWhy_AndKeepsTheBladeOpen()
    {
        var failure = new HttpRequestException("connection to cosmos-forge-dev refused");
        _catalog.Setup(AnyRegistration).ThrowsAsync(failure);
        var host = await OpenBladeAsync();
        await TypeAsync(host, "Partner name", "Acme Backup");
        await TypeAsync(host, "Contact email", "ops@acme.example");

        Button(host, "Register").Click();

        host.WaitForAssertion(() => Assert.Contains("Couldn't register the partner.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.DoesNotContain("cosmos-forge-dev", host.Markup, StringComparison.Ordinal);
        Assert.Contains(_log.Entries, entry => entry.Level == LogLevel.Error && ReferenceEquals(entry.Exception, failure));
        Assert.Equal(0, _saved);
        Assert.Single(Blades.Stack);
        Assert.False(IsDisabled(Button(host, "Register")));
    }

    [Fact]
    public async Task WhileRegistering_BothButtonsAreOff_SoItCannotGoTwice()
    {
        Render<FluentToastProvider>();
        var pending = new TaskCompletionSource<CapabilityPartner>();
        _catalog.Setup(AnyRegistration).Returns(pending.Task);
        var host = await OpenBladeAsync();
        await TypeAsync(host, "Partner name", "Acme Backup");
        await TypeAsync(host, "Contact email", "ops@acme.example");

        Button(host, "Register").Click();

        Assert.True(IsDisabled(Button(host, "Register")));
        Assert.True(IsDisabled(Button(host, "Cancel")));

        pending.SetResult(NewPartner("Acme Backup"));
        host.WaitForAssertion(() => Assert.Empty(Blades.Stack), DispatcherWait);
    }

    [Fact]
    public async Task ARetryAfterAFix_NoLongerShowsTheEarlierMessage()
    {
        Render<FluentToastProvider>();
        var pending = new TaskCompletionSource<CapabilityPartner>();
        _catalog.Setup(AnyRegistration).Returns(pending.Task);
        var host = await OpenBladeAsync();
        Button(host, "Register").Click();
        host.WaitForAssertion(() => Assert.Contains("Name and contact email are required.", host.Markup, StringComparison.Ordinal), DispatcherWait);
        await TypeAsync(host, "Partner name", "Acme Backup");
        await TypeAsync(host, "Contact email", "ops@acme.example");

        Button(host, "Register").Click();

        host.WaitForAssertion(() => Assert.True(IsDisabled(Button(host, "Register"))), DispatcherWait);
        Assert.DoesNotContain("Name and contact email are required.", host.Markup, StringComparison.Ordinal);

        pending.SetResult(NewPartner("Acme Backup"));
        host.WaitForAssertion(() => Assert.Empty(Blades.Stack), DispatcherWait);
    }

    [Fact]
    public async Task Cancel_ClosesTheBlade_WithoutRegistering()
    {
        var host = await OpenBladeAsync();

        Button(host, "Cancel").Click();

        Assert.Empty(Blades.Stack);
        _catalog.Verify(AnyRegistration, Times.Never);
        Assert.Equal(0, _saved);
    }

    private Task<IRenderedComponent<BladeHost>> OpenBladeAsync() =>
        OpenAsync<RegisterPartnerBlade>(new { OnSaved = EventCallback.Factory.Create(this, Saved) });

    private void Saved() => _saved++;

    private static CapabilityPartner NewPartner(string name) => new()
    {
        Id = "ptnr-new",
        Name = name,
        Tier = "standard",
        ContactEmail = "ops@acme.example",
        Status = PartnerStatus.Active,
    };
}
