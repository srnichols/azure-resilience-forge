using Bunit;
using Forge.ControlPlane.Components.Blades;
using Forge.ControlPlane.Tests.Pages;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Microsoft.JSInterop;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// The blade layer is modal while a blade is open: the page behind it is inert, focus is in the top blade, Escape closes
/// it, and focus goes back to where it was. Markup can't do that, so the host tells forge-blades.js what is open. These
/// check what the host tells it and what it does with the script's answers; BladeScriptContractTests checks the two
/// agree on their names, and the browser QA checks what a real keyboard sees.
/// </summary>
public sealed class BladeHostTests : PageTestBase
{
    private readonly RecordingLogger<BladeHost> _log = new();

    public BladeHostTests() => Services.AddSingleton<ILogger<BladeHost>>(_log);

    private IBladeService Blades => Services.GetRequiredService<IBladeService>();

    [Fact]
    public async Task TheFirstBladeToOpen_MakesTheLayerModal_AndNothingMoreIsSaidAboutIt()
    {
        await Blades.PushAsync<TestBlade>();

        Render<BladeHost>();

        var open = JSInterop.VerifyInvoke("forgeBlades.open");
        Assert.Equal(2, open.Arguments.Count);
        Assert.IsType<DotNetObjectReference<BladeHost>>(open.Arguments[1]);
        JSInterop.VerifyNotInvoke("forgeBlades.focusTop");
        JSInterop.VerifyNotInvoke("forgeBlades.close");
    }

    [Fact]
    public async Task AnotherBladeOnTop_MovesFocusToIt_AndClosingItMovesFocusBack()
    {
        await Blades.PushAsync<TestBlade>();
        var host = Render<BladeHost>();

        await Blades.PushAsync<TestBlade>();
        host.WaitForAssertion(() => JSInterop.VerifyInvoke("forgeBlades.focusTop", 1), DispatcherWait);
        await Blades.PopAsync();
        host.WaitForAssertion(() => JSInterop.VerifyInvoke("forgeBlades.focusTop", 2), DispatcherWait);

        JSInterop.VerifyInvoke("forgeBlades.open");
        JSInterop.VerifyNotInvoke("forgeBlades.close");
    }

    [Fact]
    public async Task WhenTheLastBladeCloses_ThePageIsGivenBack()
    {
        await Blades.PushAsync<TestBlade>();
        var host = Render<BladeHost>();

        await Blades.PopAsync();

        host.WaitForAssertion(() => JSInterop.VerifyInvoke("forgeBlades.close"), DispatcherWait);
    }

    [Fact]
    public async Task ARenderThatLeavesTheSameBladeOnTop_SaysNothingMore()
    {
        await Blades.PushAsync<TestBlade>();
        var host = Render<BladeHost>();

        host.Render();

        JSInterop.VerifyInvoke("forgeBlades.open");
        JSInterop.VerifyNotInvoke("forgeBlades.focusTop");
        JSInterop.VerifyNotInvoke("forgeBlades.close");
    }

    [Fact]
    public async Task Escape_ClosesOnlyTheTopBlade()
    {
        await Blades.PushAsync<TestBlade>();
        await Blades.PushAsync<TestBlade>();
        var host = Render<BladeHost>();
        var escape = ((DotNetObjectReference<BladeHost>)JSInterop.VerifyInvoke("forgeBlades.open").Arguments[1]!).Value;

        await host.InvokeAsync(escape.CloseTop);

        Assert.Single(Blades.Stack);
        host.WaitForAssertion(() => Assert.Single(host.FindAll(".forge-blade")), DispatcherWait);
        JSInterop.VerifyNotInvoke("forgeBlades.close");
    }

    [Fact]
    public async Task AClickOutsideTheBlades_ClosesTheTopOne()
    {
        await Blades.PushAsync<TestBlade>();
        await Blades.PushAsync<TestBlade>();
        var host = Render<BladeHost>();

        host.Find(".forge-blade-overlay").Click();

        Assert.Single(Blades.Stack);
    }

    [Fact]
    public async Task AClickOnTheBlades_IsNotAClickOutside()
    {
        await Blades.PushAsync<TestBlade>();
        await Blades.PushAsync<TestBlade>();
        var host = Render<BladeHost>();

        // The blades stop a click reaching the overlay, so there is no click handler for bUnit to run on them.
        Assert.Throws<MissingEventHandlerException>(() => host.Find(".forge-blade-stack").Click());

        Assert.Equal(2, Blades.Stack.Count);
    }

    [Fact]
    public async Task WithoutTheScript_TheBladesStillOpen_AndAWarningSaysWhatWasLost()
    {
        var missing = new JSException("Could not find 'forgeBlades.open'.");
        JSInterop.SetupVoid("forgeBlades.open", _ => true).SetException(missing);
        await Blades.PushAsync<TestBlade>();

        var host = Render<BladeHost>();

        Assert.Single(host.FindAll(".forge-blade"));
        var entry = Assert.Single(_log.Entries);
        Assert.Equal(LogLevel.Warning, entry.Level);
        Assert.Same(missing, entry.Exception);
    }

    [Theory]
    [InlineData(typeof(JSDisconnectedException))]
    [InlineData(typeof(OperationCanceledException))]
    public async Task WhenTheCircuitEnds_NothingIsLogged_AndNothingBreaks(Type circuitEnded)
    {
        var ended = (Exception)Activator.CreateInstance(circuitEnded, "the circuit ended")!;
        JSInterop.SetupVoid("forgeBlades.open", _ => true).SetException(ended);
        await Blades.PushAsync<TestBlade>();

        var host = Render<BladeHost>();

        Assert.Single(host.FindAll(".forge-blade"));
        Assert.Empty(_log.Entries);
    }

    [Fact]
    public async Task TheHostGoingWhileABladeIsOpen_GivesThePageBack()
    {
        await Blades.PushAsync<TestBlade>();
        Render<BladeHost>();
        JSInterop.VerifyNotInvoke("forgeBlades.close");

        await DisposeComponentsAsync();

        JSInterop.VerifyInvoke("forgeBlades.close");
    }

    [Fact]
    public async Task TheHostGoingWithNoBladeOpen_SaysNothing()
    {
        Render<BladeHost>();

        await DisposeComponentsAsync();

        JSInterop.VerifyNotInvoke("forgeBlades.open");
        JSInterop.VerifyNotInvoke("forgeBlades.close");
    }
}
