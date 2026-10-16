using Bunit;
using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// Verifies Pipeline.razor renders the five stations and reacts to live
/// ForgeEventHub broadcasts by advancing station state.
/// </summary>
public class PipelinePageTests : PageTestBase
{
    private readonly ForgeEventHub _hub = Events.TestEventHub.Create();

    public PipelinePageTests()
    {
        Services.AddSingleton(_hub);
    }

    [Fact]
    public void Pipeline_RendersFiveStations()
    {
        var cut = Render<Pipeline>();

        Assert.Contains("Recovery Pipeline", cut.Markup);
        Assert.Contains("Ingest", cut.Markup);
        Assert.Contains("Scan", cut.Markup);
        Assert.Contains("Forensics", cut.Markup);
        Assert.Contains("Validate", cut.Markup);
        Assert.Contains("Recover", cut.Markup);
    }

    [Fact]
    public void Pipeline_StartsWithEmptyActivity()
    {
        var cut = Render<Pipeline>();

        Assert.Contains("No pipeline activity yet", cut.Markup);
    }

    [Fact]
    public async Task Pipeline_AdvancesStation_OnMatchingEvent()
    {
        var cut = Render<Pipeline>();

        await _hub.BroadcastAsync(new TaskEvent
        {
            Id = "e1",
            Type = "scan.malware.completed",
            Source = "defender"
        });

        cut.WaitForAssertion(() =>
        {
            // The scan event should appear in the activity log and mark the
            // scan station complete (it contains "completed").
            Assert.Contains("scan.malware.completed", cut.Markup);
            Assert.Contains("Complete", cut.Markup);
        });
    }

    [Fact]
    public async Task Pipeline_IncrementsEventCount_OnBroadcast()
    {
        var cut = Render<Pipeline>();

        await _hub.BroadcastAsync(new TaskEvent
        {
            Id = "e2",
            Type = "ingest.backup.started",
            Source = "mars"
        });

        cut.WaitForAssertion(() => Assert.Contains("1 events", cut.Markup));
    }

    [Fact]
    public async Task Pipeline_UnsubscribesOnDispose()
    {
        var cut = Render<Pipeline>();
        cut.Instance.Dispose();

        // After dispose, a broadcast must not throw (no dangling handler).
        var ex = await Record.ExceptionAsync(() => _hub.BroadcastAsync(new TaskEvent
        {
            Id = "e3",
            Type = "recover.attest.completed",
            Source = "ledger"
        }));

        Assert.Null(ex);
    }
}
