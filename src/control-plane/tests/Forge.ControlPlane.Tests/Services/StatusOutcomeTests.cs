using System.Text.Json;
using Forge.ControlPlane.Mcp.Tools;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// The status each service operation acts on or leaves behind: a plugin's connection test and restart, which clean-room
/// sessions block a new one or can be closed, the decision recorded on a confirmation, and the plugin counts the platform
/// health tool reports. Batch 10c-3a typed those strings once, and its red-check found that none of these was asserted
/// anywhere, so a swapped status passed every test.
/// </summary>
public sealed class StatusOutcomeTests
{
    private readonly CellService _cells = new(TimeProvider.System);

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    // ── plugins ────────────────────────────────────────────────────────────

    [Theory]
    [InlineData(PluginStatus.Healthy, true)]
    [InlineData(PluginStatus.Degraded, true)]
    [InlineData(PluginStatus.Restarting, true)]
    [InlineData(PluginStatus.Failed, false)]
    public async Task AConnectionTest_FailsOnlyForAFailedPlugin_AndAuditsTheOutcome(string status, bool connected)
    {
        var plugins = new PluginService(TimeProvider.System);
        plugins.SeedPlugin(Plugin("plg-1", status));

        var result = JsonSerializer.SerializeToElement(await plugins.TestConnectionAsync("plg-1", Ct));

        Assert.Equal(connected, result.GetProperty("Connected").GetBoolean());
        var audit = (await plugins.AuditAsync("plg-1", Ct)).Select(entry => entry.Action).ToList();
        Assert.Contains(connected ? "connection-test-passed" : "connection-test-failed", audit);
        Assert.DoesNotContain(connected ? "connection-test-failed" : "connection-test-passed", audit);
    }

    [Theory]
    [InlineData(PluginStatus.Failed, 7)]
    [InlineData(PluginStatus.Degraded, 3)]
    [InlineData(PluginStatus.Restarting, 0)]
    public async Task ARestart_LeavesThePluginHealthyWithNoFailures(string status, int failures)
    {
        var plugins = new PluginService(TimeProvider.System);
        plugins.SeedPlugin(Plugin("plg-1", status) with { ConsecutiveFailures = failures, LastHeartbeat = DateTimeOffset.UtcNow.AddHours(-2) });
        var before = DateTimeOffset.UtcNow;

        await plugins.RestartAsync("plg-1", Ct);

        var restarted = Assert.Single(await plugins.ListAsync(ct: Ct));
        Assert.Equal(PluginStatus.Healthy, restarted.Status);
        Assert.Equal(0, restarted.ConsecutiveFailures);
        Assert.True(restarted.LastHeartbeat >= before, "a restart records a fresh heartbeat");
    }

    // ── clean rooms ────────────────────────────────────────────────────────

    // Only the statuses the rule names are asserted: a session that is attesting, attested or attestation-failed
    // doesn't block a new activation today, and whether it should is a separate question.
    [Theory]
    [InlineData(CleanRoomStatus.Active, true)]
    [InlineData(CleanRoomStatus.Activating, true)]
    [InlineData(CleanRoomStatus.Completed, false)]
    [InlineData(CleanRoomStatus.Failed, false)]
    public async Task ACellWithAnOpenSession_RefusesASecondActivation_ButNotOnceTheFirstHasEnded(string existing, bool refused)
    {
        var recovery = new RecoveryService(_cells, TimeProvider.System);
        var cell = await _cells.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinEphemeral, "standard", Ct);
        recovery.SeedSession(Session("rcv-1", cell, existing));

        var second = recovery.ActivateCleanRoomAsync(cell.Id, "again", Ct);

        if (refused)
        {
            await Assert.ThrowsAsync<ConflictException>(() => second);
        }
        else
        {
            Assert.Equal(CleanRoomStatus.Active, (await second).Status);
        }
    }

    [Theory]
    [InlineData(CleanRoomStatus.Active, true)]
    [InlineData(CleanRoomStatus.Attested, true)]
    [InlineData(CleanRoomStatus.Activating, false)]
    [InlineData(CleanRoomStatus.Attesting, false)]
    [InlineData(CleanRoomStatus.AttestationFailed, false)]
    [InlineData(CleanRoomStatus.Completed, false)]
    [InlineData(CleanRoomStatus.Failed, false)]
    public async Task TheFinalAttestation_ClosesAnActiveOrAttestedSession_AndRefusesEveryOtherStatus(string status, bool closes)
    {
        var recovery = new RecoveryService(_cells, TimeProvider.System);
        var cell = await _cells.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinEphemeral, "standard", Ct);
        recovery.SeedSession(Session("rcv-1", cell, status));

        if (closes)
        {
            await recovery.PostRecoveryAttestationAsync("rcv-1", Ct);

            var closed = (await recovery.GetStatusAsync("rcv-1", Ct))!;
            Assert.Equal(CleanRoomStatus.Completed, closed.Status);
            Assert.NotNull(closed.CompletedAt);
        }
        else
        {
            await Assert.ThrowsAsync<BusinessRuleException>(() => recovery.PostRecoveryAttestationAsync("rcv-1", Ct));
            Assert.Equal(status, (await recovery.GetStatusAsync("rcv-1", Ct))!.Status);
        }
    }

    // ── confirmations ──────────────────────────────────────────────────────

    // A decided confirmation leaves the pending list, so its recorded decision shows only in the refusal of a second one.
    [Theory]
    [InlineData(true, ConfirmationStatus.Approved)]
    [InlineData(false, ConfirmationStatus.Rejected)]
    public async Task ADecidedConfirmation_RecordsTheDecisionMade_AndRefusesAnother(bool approve, string recorded)
    {
        var agents = new AgentCatalogService(TimeProvider.System);
        var id = (await agents.ListConfirmationsAsync(Ct)).First().Id;

        await (approve ? agents.ApproveConfirmationAsync(id, Ct) : agents.RejectConfirmationAsync(id, Ct));

        Assert.DoesNotContain(await agents.ListConfirmationsAsync(Ct), confirmation => confirmation.Id == id);
        var refusal = await Assert.ThrowsAsync<ConflictException>(() => agents.ApproveConfirmationAsync(id, Ct));
        Assert.Equal($"Confirmation '{id}' was already {recorded}.", refusal.Message);
    }

    // ── platform health ────────────────────────────────────────────────────

    [Fact]
    public async Task PlatformHealth_CountsEachKindOfPlugin()
    {
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.ListAsync(null, It.IsAny<CancellationToken>())).ReturnsAsync([]);
        // A different number of each, so that counting one kind as another changes a count.
        var plugins = new Mock<IPluginService>();
        plugins.Setup(p => p.ListAsync(null, It.IsAny<CancellationToken>()))
            .ReturnsAsync(
            [
                Plugin("plg-1", PluginStatus.Healthy),
                Plugin("plg-2", PluginStatus.Healthy),
                Plugin("plg-3", PluginStatus.Healthy),
                Plugin("plg-4", PluginStatus.Degraded),
                Plugin("plg-5", PluginStatus.Failed),
                Plugin("plg-6", PluginStatus.Failed),
                Plugin("plg-7", PluginStatus.Restarting),
            ]);

        var health = JsonSerializer.SerializeToElement(
            await PlatformTools.GetPlatformHealth(cells.Object, plugins.Object, TimeProvider.System, Ct));

        Assert.Equal(
            (7, 3, 1, 2),
            (health.GetProperty("TotalPlugins").GetInt32(), health.GetProperty("HealthyPlugins").GetInt32(), health.GetProperty("DegradedPlugins").GetInt32(), health.GetProperty("FailedPlugins").GetInt32()));
    }

    private static PluginInstance Plugin(string id, string status) => new()
    {
        Id = id,
        CellId = "cell-1",
        PartnerName = PartnerKeys.Litware,
        Stage = PluginStage.Ingest,
        Status = status,
    };

    private static CleanRoomSession Session(string id, Cell cell, string status) => new()
    {
        Id = id,
        CellId = cell.Id,
        CustomerId = cell.CustomerId,
        Status = status,
        ActivationReason = "seeded for the test",
        ShadowIdentityProvisioned = true,
    };
}
