using Bunit;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Tests.Pages;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Microsoft.JSInterop;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// The keyboard shortcut hub registers its handler when it first renders and removes it when it goes. A missing script is
/// a warning and the page carries on without shortcuts; a circuit that has already ended leaves nothing to remove, quietly;
/// any other failure is a bug and surfaces.
/// </summary>
public sealed class ShortcutHubTests : PageTestBase
{
    private readonly RecordingLogger<ShortcutHub> _log = new();

    public ShortcutHubTests() => Services.AddSingleton<ILogger<ShortcutHub>>(_log);

    [Fact]
    public async Task ItRegistersItselfOnTheFirstRender_AndRemovesTheHandlerWhenItGoes()
    {
        Render<ShortcutHub>();

        var register = JSInterop.VerifyInvoke("forgeShortcuts.register");
        var reference = Assert.IsType<DotNetObjectReference<ShortcutHub>>(register.Arguments.Single());
        JSInterop.VerifyNotInvoke("forgeShortcuts.unregister");

        await DisposeComponentsAsync();

        JSInterop.VerifyInvoke("forgeShortcuts.unregister");
        Assert.Throws<ObjectDisposedException>(() => reference.Value);
        Assert.Empty(_log.Entries);
    }

    [Fact]
    public void WithoutTheScript_ThePageStillRenders_AndAWarningSaysShortcutsAreOff()
    {
        var missing = new JSException("Could not find 'forgeShortcuts.register'.");
        JSInterop.SetupVoid("forgeShortcuts.register", _ => true).SetException(missing);

        Render<ShortcutHub>();

        var entry = Assert.Single(_log.Entries);
        Assert.Equal(LogLevel.Warning, entry.Level);
        Assert.Same(missing, entry.Exception);
    }

    // A page rendered only statically never registers, and has no browser to call: before this, a bare catch hid the
    // InvalidOperationException that calling anyway throws, on every static render.
    [Fact]
    public async Task ADisposeWithNothingRegistered_DoesNotCallTheBrowser()
    {
        JSInterop.SetupVoid("forgeShortcuts.register", _ => true).SetException(new JSException("Could not find 'forgeShortcuts.register'."));
        Render<ShortcutHub>();

        await DisposeComponentsAsync();

        JSInterop.VerifyNotInvoke("forgeShortcuts.unregister");
    }

    [Theory]
    [InlineData(typeof(JSDisconnectedException))]
    [InlineData(typeof(OperationCanceledException))]
    public async Task WhenTheCircuitHasEnded_GoingIsQuiet(Type circuitEnded)
    {
        Render<ShortcutHub>();
        JSInterop.SetupVoid("forgeShortcuts.unregister").SetException((Exception)Activator.CreateInstance(circuitEnded, "the circuit ended")!);

        await DisposeComponentsAsync();

        Assert.Empty(_log.Entries);
    }

    [Fact]
    public async Task AFailureThatIsNotAMissingScript_WhileGoing_IsNotSwallowed()
    {
        var hub = Render<ShortcutHub>();
        JSInterop.SetupVoid("forgeShortcuts.unregister").SetException(new InvalidOperationException("a bug, not a missing script"));

        var failure = await Record.ExceptionAsync(() => hub.Instance.DisposeAsync().AsTask());

        Assert.NotNull(failure);
        Assert.Contains("a bug, not a missing script", failure.ToString(), StringComparison.Ordinal);
    }
}
