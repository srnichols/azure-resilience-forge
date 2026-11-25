using System.Text.Json;
using Forge.ControlPlane.Components;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.Extensions.Time.Testing;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Behaviour that depends on the time of day, driven by a FakeTimeProvider rather than the system clock:
/// stale health checks and heartbeats, the quarantine backlog's age, confirmation TTLs, restore points,
/// relative ages and the demo scenarios.
/// </summary>
public sealed class ClockDependentBehaviourTests
{
    private static readonly DateTimeOffset Start = new(2026, 10, 6, 9, 0, 0, TimeSpan.Zero);

    [Fact]
    public async Task CellHealth_DegradesOnceTheLastRecordedCheckIsOverADayOld()
    {
        var ct = TestContext.Current.CancellationToken;
        var clock = new FakeTimeProvider(Start);
        var cells = new CellService(clock);
        var cell = await cells.CreateAsync("cust-1", "westus2", CellType.RecoveryTwinEphemeral, "standard", ct);

        // Only an assessment records the time of a check; reading the score doesn't, so reading can't hide a stale one.
        var fresh = await cells.AssessHealthAsync(cell.Id, ct);
        clock.Advance(TimeSpan.FromHours(23));
        var withinADay = await cells.GetHealthAsync(cell.Id, ct);
        clock.Advance(TimeSpan.FromHours(25));
        var stale = await cells.GetHealthAsync(cell.Id, ct);

        Assert.Equal(fresh.Infrastructure, withinADay.Infrastructure);
        Assert.Equal(Math.Round(fresh.Infrastructure * 0.9, 1), stale.Infrastructure);
        Assert.Equal(Math.Round(fresh.Plugin * 0.9, 1), stale.Plugin);
        Assert.Equal(clock.GetUtcNow(), stale.AssessedAt);
    }

    [Fact]
    public async Task PluginHealth_DegradesAfterTenMinutesWithoutAHeartbeat()
    {
        var ct = TestContext.Current.CancellationToken;
        var clock = new FakeTimeProvider(Start);
        var plugins = new PluginService(clock);
        var plugin = await plugins.RegisterAsync("cell-1", "litware", PluginStage.Ingest, ct);

        clock.Advance(TimeSpan.FromMinutes(9));
        Assert.Equal("healthy", (await plugins.GetHealthAsync(plugin.Id, ct))!.Status);

        clock.Advance(TimeSpan.FromMinutes(2));
        Assert.Equal("degraded", (await plugins.GetHealthAsync(plugin.Id, ct))!.Status);
    }

    [Fact]
    public async Task QuarantineBacklog_AgesWithTheClock()
    {
        var ct = TestContext.Current.CancellationToken;
        var clock = new FakeTimeProvider(Start);
        var memory = new MemoryExplorerViewService(clock, seedSampleData: true);

        // The oldest seeded item was quarantined a day before the service started.
        Assert.Equal(TimeSpan.FromDays(1), (await memory.GetQuarantineBacklogAsync(ct)).OldestAge);

        clock.Advance(TimeSpan.FromHours(2));
        Assert.Equal(TimeSpan.FromHours(26), (await memory.GetQuarantineBacklogAsync(ct)).OldestAge);
    }

    [Fact]
    public async Task RestorePoints_DefaultToAnHourAgo_AndNeverLieInTheFuture()
    {
        var ct = TestContext.Current.CancellationToken;
        var clock = new FakeTimeProvider(Start);
        var cells = new CellService(clock);
        var cell = await cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", ct);
        var recovery = new RecoveryService(cells, clock);

        // Points come every 30 minutes, from 12 hours before the target up to 30 minutes before it.
        var lastHour = JsonSerializer.SerializeToElement(await recovery.SelectRestorePointAsync(cell.Id, ct: ct));
        Assert.Equal(Start.AddHours(-1), lastHour.GetProperty("RequestedTime").GetDateTimeOffset());
        Assert.Equal(24, lastHour.GetProperty("AvailableCount").GetInt32());

        // A target three hours ahead keeps only the points up to now: 19 of 24, the newest at now.
        var ahead = JsonSerializer.SerializeToElement(await recovery.SelectRestorePointAsync(cell.Id, Start.AddHours(3), ct));
        Assert.Equal(19, ahead.GetProperty("AvailableCount").GetInt32());
        Assert.Equal(Start, ahead.GetProperty("SelectedRestorePoint").GetProperty("Timestamp").GetDateTimeOffset());
    }

    [Fact]
    public void ConfirmationTtl_CountsDownFromCreation()
    {
        var confirmation = new AgentConfirmation
        {
            Id = "conf-1",
            AgentSlug = "arf-command",
            Action = "cell_delete",
            ImpactSummary = "Deletes one CELL",
            Status = "pending",
            CreatedAt = Start,
            TtlSeconds = 3600,
        };

        Assert.Equal(TimeSpan.FromMinutes(45), confirmation.TtlRemainingAt(Start.AddMinutes(15)));
        Assert.True(confirmation.TtlRemainingAt(Start.AddHours(2)) < TimeSpan.Zero);
    }

    [Theory]
    [InlineData(42, "42m")]
    [InlineData(5 * 60, "5h")]
    [InlineData(3 * 24 * 60, "3d")]
    public void RelativeAge_UsesTheLargestWholeUnit(int minutesAgo, string expected)
    {
        Assert.Equal(expected, RelativeTime.Age(Start.AddMinutes(-minutesAgo), Start));
    }

    [Theory]
    [InlineData(42, "42m")]
    [InlineData(5 * 60, "5h")]
    [InlineData(2 * 24 * 60, "2d")]
    [InlineData(0, "expired")]
    [InlineData(-30, "expired")]
    public void RelativeRemaining_ReadsExpired_OnceNoTimeIsLeft(int minutesLeft, string expected)
    {
        Assert.Equal(expected, RelativeTime.Remaining(TimeSpan.FromMinutes(minutesLeft)));
    }

    [Fact]
    public void DemoScenarios_AreAnchoredOnTheClockAlone()
    {
        // Moving the clock moves every timestamp by exactly as much and changes nothing else. A model
        // default (= DateTimeOffset.UtcNow) or randomness leaking into a scenario breaks this.
        var shift = TimeSpan.FromDays(1);
        var before = JsonSerializer.SerializeToElement(DemoScenarios.All(Start));
        var after = JsonSerializer.SerializeToElement(DemoScenarios.All(Start + shift));

        Assert.NotEqual(0, AssertShiftedBy(before, after, shift, "$"));
    }

    /// <summary>Compares two JSON trees; returns the number of timestamps, each of which must differ by <paramref name="shift"/>.</summary>
    private static int AssertShiftedBy(JsonElement before, JsonElement after, TimeSpan shift, string path)
    {
        Assert.True(before.ValueKind == after.ValueKind, $"{path}: {before.ValueKind} became {after.ValueKind}");
        switch (before.ValueKind)
        {
            case JsonValueKind.Object:
                return before.EnumerateObject().Sum(property =>
                    AssertShiftedBy(property.Value, after.GetProperty(property.Name), shift, $"{path}.{property.Name}"));
            case JsonValueKind.Array:
                Assert.True(before.GetArrayLength() == after.GetArrayLength(), $"{path}: the array length changed");
                return before.EnumerateArray().Zip(after.EnumerateArray())
                    .Select((pair, index) => AssertShiftedBy(pair.First, pair.Second, shift, $"{path}[{index}]"))
                    .Sum();
            case JsonValueKind.String when before.TryGetDateTimeOffset(out var was):
                var now = after.GetDateTimeOffset();
                Assert.True(now - was == shift, $"{path}: {was:O} became {now:O}, not shifted by {shift}");
                return 1;
            default:
                Assert.True(before.GetRawText() == after.GetRawText(), $"{path}: {before.GetRawText()} became {after.GetRawText()}");
                return 0;
        }
    }
}
