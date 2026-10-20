using Bunit;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Shared;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Microsoft.JSInterop;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// What the app shell asks its scripts for when it first renders: to clear the theme key an older build saved and to read
/// the saved density. Neither is worth taking the page down for, so a missing script is a warning and the shell renders
/// anyway; any other failure is a bug and surfaces instead of being swallowed.
/// </summary>
public sealed class MainLayoutScriptTests : MainLayoutTestBase
{
    private readonly RecordingLogger<MainLayout> _log = new();

    public MainLayoutScriptTests()
    {
        Services.AddSingleton<ILogger<MainLayout>>(_log);
        SignInWith(ForgeRoles.Operator);
    }

    [Fact]
    public void OnTheFirstRender_ItClearsTheOldThemeKey_AndReadsTheSavedDensity()
    {
        RenderRoutesAt("/not-found");

        JSInterop.VerifyInvoke("forgeShortcuts.clearStaleTheme");
        JSInterop.VerifyInvoke("forgeShortcuts.getDensity");
        Assert.Empty(_log.Entries);
    }

    [Fact]
    public void WithoutTheScripts_TheShellStillRenders_AndEachMissingCallIsAWarning()
    {
        var clearFailure = new JSException("Could not find 'forgeShortcuts.clearStaleTheme'.");
        var densityFailure = new JSException("Could not find 'forgeShortcuts.getDensity'.");
        JSInterop.SetupVoid("forgeShortcuts.clearStaleTheme").SetException(clearFailure);
        JSInterop.Setup<string>("forgeShortcuts.getDensity").SetException(densityFailure);

        var routes = RenderRoutesAt("/not-found");

        Assert.NotNull(routes.Find(".forge-app-layout"));
        Assert.Equal(2, _log.Entries.Count);
        Assert.All(_log.Entries, entry => Assert.Equal(LogLevel.Warning, entry.Level));
        Assert.Contains(_log.Entries, entry => ReferenceEquals(entry.Exception, clearFailure));
        Assert.Contains(_log.Entries, entry => ReferenceEquals(entry.Exception, densityFailure));
    }

    [Fact]
    public void AFailureThatIsNotAMissingScript_WhileClearingTheOldThemeKey_IsNotSwallowed()
    {
        JSInterop.SetupVoid("forgeShortcuts.clearStaleTheme").SetException(new InvalidOperationException("a bug, not a missing script"));

        var failure = Record.Exception(() => RenderRoutesAt("/not-found"));

        Assert.NotNull(failure);
        Assert.Contains("a bug, not a missing script", failure.ToString(), StringComparison.Ordinal);
    }

    [Fact]
    public void AFailureThatIsNotAMissingScript_WhileReadingTheDensity_IsNotSwallowed()
    {
        JSInterop.Setup<string>("forgeShortcuts.getDensity").SetException(new InvalidOperationException("a bug, not a missing script"));

        var failure = Record.Exception(() => RenderRoutesAt("/not-found"));

        Assert.NotNull(failure);
        Assert.Contains("a bug, not a missing script", failure.ToString(), StringComparison.Ordinal);
    }
}
