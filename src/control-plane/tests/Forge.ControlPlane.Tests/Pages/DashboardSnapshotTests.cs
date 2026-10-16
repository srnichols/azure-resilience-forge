using System.Text;
using System.Text.Json;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Pages;
using Xunit;

namespace Forge.ControlPlane.Tests.Pages;

/// <summary>
/// The dashboard's persisted state ([PersistentState]): it summarizes the fleet correctly, survives
/// the JSON round trip from prerendering to the circuit, and stays far below the 32 KB SignalR
/// message that carries it back, however many CELLs there are.
/// </summary>
public sealed class DashboardSnapshotTests
{
    [Fact]
    public void Snapshot_CountsTheFleet()
    {
        var cells = new[]
        {
            Cell("c1", CellType.ValidationTwin, CellStatus.Active),
            Cell("c2", CellType.ValidationTwin, CellStatus.Degraded),
            Cell("c3", CellType.Forensic, CellStatus.Failed),
            Cell("c4", CellType.RecoveryTwinPersistent, CellStatus.Provisioning),
        };

        var snapshot = DashboardSnapshot.From([Customer("a"), Customer("b")], cells);

        Assert.Equal(2, snapshot.CustomerCount);
        Assert.Equal(4, snapshot.CellCount);
        Assert.Equal(
            [new CellTypeCount(CellType.ValidationTwin, 2), new CellTypeCount(CellType.Forensic, 1), new CellTypeCount(CellType.RecoveryTwinPersistent, 1)],
            snapshot.CellsByType);
        Assert.Equal(
            [new ChartSlice("Healthy", 1), new ChartSlice("Degraded", 1), new ChartSlice("Failed", 1), new ChartSlice("Other", 1)],
            snapshot.HealthDistribution);
        Assert.Equal([new DashboardAlert("c3", "westus", IsFailed: true), new DashboardAlert("c2", "westus", IsFailed: false)], snapshot.Alerts);
        Assert.Equal(0, snapshot.MoreAlerts);
    }

    [Fact]
    public void Snapshot_ListsFailedCellsFirst_AndCountsTheAlertsItLeavesOut()
    {
        var cells = Enumerable.Range(0, 4).Select(i => Cell($"degraded-{i}", CellType.ValidationTwin, CellStatus.Degraded))
            .Concat(Enumerable.Range(0, 12).Select(i => Cell($"failed-{i}", CellType.Forensic, CellStatus.Failed)))
            .ToList();

        var snapshot = DashboardSnapshot.From([], cells);

        Assert.Equal(DashboardSnapshot.MaxAlerts, snapshot.Alerts.Count);
        Assert.All(snapshot.Alerts, alert => Assert.True(alert.IsFailed));
        Assert.Equal(16 - DashboardSnapshot.MaxAlerts, snapshot.MoreAlerts);
    }

    [Fact]
    public void Snapshot_SurvivesThePersistedStateRoundTrip()
    {
        var snapshot = DashboardSnapshot.From(
            [Customer("a")],
            [Cell("c1", CellType.Forensic, CellStatus.Failed), Cell("c2", CellType.Analytics, CellStatus.Active)]);

        var restored = JsonSerializer.Deserialize<DashboardSnapshot>(
            JsonSerializer.Serialize(snapshot, JsonSerializerOptions.Web), JsonSerializerOptions.Web);

        Assert.Equivalent(snapshot, restored, strict: true);
    }

    [Fact]
    public void Snapshot_StaysSmall_WhateverTheFleetSize()
    {
        var types = Enum.GetValues<CellType>();
        var statuses = new[] { CellStatus.Active, CellStatus.Degraded, CellStatus.Failed, CellStatus.Provisioning };
        var cells = Enumerable.Range(0, 5_000)
            .Select(i => Cell($"cell-{i:D5}-with-a-long-identifier", types[i % types.Length], statuses[i % statuses.Length]))
            .ToList();
        var customers = Enumerable.Range(0, 1_000).Select(i => Customer($"customer-{i}")).ToList();

        var json = JsonSerializer.Serialize(DashboardSnapshot.From(customers, cells), JsonSerializerOptions.Web);

        // Persisted state is protected and base64-encoded on the way, so keep a wide margin under 32 KB.
        Assert.True(Encoding.UTF8.GetByteCount(json) < 4 * 1024, $"Dashboard state is {Encoding.UTF8.GetByteCount(json)} bytes.");
    }

    private static Cell Cell(string id, CellType type, CellStatus status) => new()
    {
        Id = id,
        CustomerId = "cust-1",
        Region = "westus",
        Type = type,
        Status = status,
        Size = "standard",
    };

    private static Customer Customer(string id) => new()
    {
        Id = id,
        Name = id,
        Tier = RecoveryTier.Silver,
        DataResidency = "US",
        DeploymentModel = "SaaS",
    };
}
