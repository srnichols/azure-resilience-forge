using Bunit;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Tests.Pages;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Microsoft.JSInterop;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// The first-visit welcome hint: shown once per browser, gone for good once dismissed, and never in the way. It sits in the
/// page flow, so it can't cover a button (a fixed corner toast covered the onboarding wizard's Next button on a short
/// window); the layout places it, and the browser check in the UX QA measures that. When the browser's storage can't be
/// read or written the hint just doesn't show, or doesn't remember, and the log says why; any other failure is not
/// swallowed.
/// </summary>
public sealed class WelcomeNudgeTests : PageTestBase
{
    private const string StorageKey = "forge.welcomeDismissed";
    private const string Title = "Welcome to the Forge";

    private readonly RecordingLogger<WelcomeNudge> _log = new();

    public WelcomeNudgeTests() => Services.AddSingleton<ILogger<WelcomeNudge>>(_log);

    [Fact]
    public void OnAFirstVisit_ItShowsTheHint_WithAWayToDismissIt()
    {
        JSInterop.Setup<string?>("localStorage.getItem", StorageKey).SetResult(null);

        var cut = Render<WelcomeNudge>();

        cut.WaitForAssertion(() => Assert.Contains(Title, cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Contains("Ctrl", cut.Markup, StringComparison.Ordinal);
        Assert.Single(GotIt(cut));
    }

    // The message bar's own dismiss button would close the hint without remembering it, so it would be back on the next
    // page; "Got it" must be the only way to dismiss it.
    [Fact]
    public void GotIt_IsTheOnlyWayToDismissIt()
    {
        JSInterop.Setup<string?>("localStorage.getItem", StorageKey).SetResult(null);

        var cut = Render<WelcomeNudge>();

        cut.WaitForAssertion(() => Assert.Contains(Title, cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Equal(["Got it"], cut.FindAll("fluent-button").Select(button => button.TextContent.Trim()));
    }

    [Fact]
    public void OnceDismissed_ItStaysHidden()
    {
        JSInterop.Setup<string?>("localStorage.getItem", StorageKey).SetResult("1");

        var cut = Render<WelcomeNudge>();

        Assert.DoesNotContain(Title, cut.Markup, StringComparison.Ordinal);
    }

    [Fact]
    public void GotIt_HidesTheHint_AndRemembersItInTheBrowser()
    {
        JSInterop.Setup<string?>("localStorage.getItem", StorageKey).SetResult(null);
        var cut = Render<WelcomeNudge>();
        cut.WaitForAssertion(() => Assert.Single(GotIt(cut)), DispatcherWait);

        GotIt(cut).Single().Click();

        cut.WaitForAssertion(() => Assert.DoesNotContain(Title, cut.Markup, StringComparison.Ordinal), DispatcherWait);
        Assert.Equal([StorageKey, "1"], JSInterop.VerifyInvoke("localStorage.setItem").Arguments.Select(argument => argument?.ToString()));
    }

    [Fact]
    public void WhenTheBrowserBlocksStorage_ItDoesNotShow_AndTheLogSaysWhy()
    {
        var blocked = new JSException("SecurityError: localStorage is disabled");
        JSInterop.Setup<string?>("localStorage.getItem", StorageKey).SetException(blocked);

        var cut = Render<WelcomeNudge>();

        Assert.DoesNotContain(Title, cut.Markup, StringComparison.Ordinal);
        var entry = Assert.Single(_log.Entries);
        Assert.Equal(LogLevel.Debug, entry.Level);
        Assert.Same(blocked, entry.Exception);
    }

    [Theory]
    [InlineData(typeof(JSDisconnectedException))]
    [InlineData(typeof(OperationCanceledException))]
    public void WhenTheCircuitEndsMidCall_ItIsQuiet_AndTheLogSaysWhy(Type circuitEnded)
    {
        var ended = (Exception)Activator.CreateInstance(circuitEnded, "the circuit ended")!;
        JSInterop.Setup<string?>("localStorage.getItem", StorageKey).SetException(ended);

        var cut = Render<WelcomeNudge>();

        Assert.DoesNotContain(Title, cut.Markup, StringComparison.Ordinal);
        var entry = Assert.Single(_log.Entries);
        Assert.Equal(LogLevel.Debug, entry.Level);
        Assert.Same(ended, entry.Exception);
    }

    [Fact]
    public void WhenTheBrowserBlocksStorageOnDismissal_TheHintStillCloses_AndTheLogSaysWhy()
    {
        var blocked = new JSException("SecurityError: localStorage is disabled");
        JSInterop.Setup<string?>("localStorage.getItem", StorageKey).SetResult(null);
        JSInterop.SetupVoid("localStorage.setItem", StorageKey, "1").SetException(blocked);
        var cut = Render<WelcomeNudge>();
        cut.WaitForAssertion(() => Assert.Single(GotIt(cut)), DispatcherWait);

        GotIt(cut).Single().Click();

        cut.WaitForAssertion(() => Assert.DoesNotContain(Title, cut.Markup, StringComparison.Ordinal), DispatcherWait);
        var entry = Assert.Single(_log.Entries);
        Assert.Equal(LogLevel.Debug, entry.Level);
        Assert.Same(blocked, entry.Exception);
    }

    [Fact]
    public void AFailureThatIsNotAboutStorage_IsNotSwallowed()
    {
        JSInterop.Setup<string?>("localStorage.getItem", StorageKey).SetException(new InvalidOperationException("a bug, not a blocked storage"));

        var failure = Record.Exception(() => Render<WelcomeNudge>());

        Assert.NotNull(failure);
        Assert.Contains("a bug, not a blocked storage", failure.ToString(), StringComparison.Ordinal);
    }

    [Fact]
    public void AFailureThatIsNotAboutStorage_WhileDismissing_IsNotSwallowed()
    {
        JSInterop.Setup<string?>("localStorage.getItem", StorageKey).SetResult(null);
        JSInterop.SetupVoid("localStorage.setItem", StorageKey, "1").SetException(new InvalidOperationException("a bug, not a blocked storage"));
        var cut = Render<WelcomeNudge>();
        cut.WaitForAssertion(() => Assert.Single(GotIt(cut)), DispatcherWait);

        var failure = Record.Exception(() => GotIt(cut).Single().Click());

        Assert.NotNull(failure);
        Assert.Contains("a bug, not a blocked storage", failure.ToString(), StringComparison.Ordinal);
    }

    private static List<AngleSharp.Dom.IElement> GotIt(IRenderedComponent<WelcomeNudge> cut) =>
        cut.FindAll("fluent-button").Where(button => button.TextContent.Trim() == "Got it").ToList();
}
