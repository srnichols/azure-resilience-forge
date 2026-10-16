using Bunit;
using Forge.ControlPlane.Components;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging;
using Microsoft.JSInterop;
using Xunit;

namespace Forge.ControlPlane.Tests.Components;

/// <summary>
/// How the portal calls its own browser scripts for something it can do without. A script that is missing or throws is a
/// deploy or code problem: it is logged as a warning and the caller carries on. A circuit that has ended is routine and
/// silent. Anything else is a bug and surfaces, which the bare <c>catch</c> blocks this replaced would have hidden.
/// </summary>
public sealed class BrowserScriptTests : BunitContext
{
    private readonly RecordingLogger<BrowserScriptTests> _log = new();

    private IJSRuntime Js => Services.GetRequiredService<IJSRuntime>();

    [Fact]
    public async Task ACallThatGoesThrough_ReturnsTrue_AndPassesItsArguments()
    {
        JSInterop.SetupVoid("forgeThing.run", _ => true).SetVoidResult();

        var wentThrough = await Js.TryCallAsync(_log, "forgeThing.run", "run the thing", "one", 2);

        Assert.True(wentThrough);
        Assert.Equal(["one", "2"], JSInterop.VerifyInvoke("forgeThing.run").Arguments.Select(argument => argument?.ToString()));
        Assert.Empty(_log.Entries);
    }

    [Fact]
    public async Task AScriptThatIsMissingOrThrows_IsALoggedWarning_AndTheCallerCarriesOn()
    {
        var failure = new JSException("Could not find 'forgeThing.run'.");
        JSInterop.SetupVoid("forgeThing.run", _ => true).SetException(failure);

        var wentThrough = await Js.TryCallAsync(_log, "forgeThing.run", "run the thing");

        Assert.False(wentThrough);
        var entry = Assert.Single(_log.Entries);
        Assert.Equal(LogLevel.Warning, entry.Level);
        Assert.Same(failure, entry.Exception);
        Assert.Contains("run the thing", entry.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(typeof(JSDisconnectedException))]
    [InlineData(typeof(OperationCanceledException))]
    public async Task ACircuitThatEnded_IsQuiet(Type circuitEnded)
    {
        JSInterop.SetupVoid("forgeThing.run", _ => true).SetException((Exception)Activator.CreateInstance(circuitEnded, "the circuit ended")!);

        var wentThrough = await Js.TryCallAsync(_log, "forgeThing.run", "run the thing");

        Assert.False(wentThrough);
        Assert.Empty(_log.Entries);
    }

    [Fact]
    public async Task AnythingElse_IsABug_AndIsThrown()
    {
        JSInterop.SetupVoid("forgeThing.run", _ => true).SetException(new InvalidOperationException("a bug, not a missing script"));

        var failure = await Assert.ThrowsAsync<InvalidOperationException>(() => Js.TryCallAsync(_log, "forgeThing.run", "run the thing"));

        Assert.Contains("a bug, not a missing script", failure.Message, StringComparison.Ordinal);
        Assert.Empty(_log.Entries);
    }

    [Fact]
    public async Task AReadThatGoesThrough_ReturnsWhatTheScriptReturned_AndPassesItsArguments()
    {
        JSInterop.Setup<string>("forgeThing.read", _ => true).SetResult("compact");

        var value = await Js.TryReadAsync<string>(_log, "forgeThing.read", "read the thing", "mode", 3);

        Assert.Equal("compact", value);
        Assert.Equal(["mode", "3"], JSInterop.VerifyInvoke("forgeThing.read").Arguments.Select(argument => argument?.ToString()));
        Assert.Empty(_log.Entries);
    }

    [Fact]
    public async Task AReadFromAScriptThatThrows_ReturnsNothing_AndIsALoggedWarning()
    {
        var failure = new JSException("Could not find 'forgeThing.read'.");
        JSInterop.Setup<string>("forgeThing.read", _ => true).SetException(failure);

        var value = await Js.TryReadAsync<string>(_log, "forgeThing.read", "read the thing");

        Assert.Null(value);
        var entry = Assert.Single(_log.Entries);
        Assert.Equal(LogLevel.Warning, entry.Level);
        Assert.Same(failure, entry.Exception);
        Assert.Contains("read the thing", entry.Message, StringComparison.Ordinal);
    }

    [Theory]
    [InlineData(typeof(JSDisconnectedException))]
    [InlineData(typeof(OperationCanceledException))]
    public async Task AReadAfterTheCircuitEnded_ReturnsNothing_Quietly(Type circuitEnded)
    {
        JSInterop.Setup<string>("forgeThing.read", _ => true).SetException((Exception)Activator.CreateInstance(circuitEnded, "the circuit ended")!);

        var value = await Js.TryReadAsync<string>(_log, "forgeThing.read", "read the thing");

        Assert.Null(value);
        Assert.Empty(_log.Entries);
    }

    [Fact]
    public async Task AReadThatFailsForAnyOtherReason_IsABug_AndIsThrown()
    {
        JSInterop.Setup<string>("forgeThing.read", _ => true).SetException(new InvalidOperationException("a bug, not a missing script"));

        await Assert.ThrowsAsync<InvalidOperationException>(() => Js.TryReadAsync<string>(_log, "forgeThing.read", "read the thing"));
    }
}
