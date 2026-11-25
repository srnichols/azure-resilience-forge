using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Forge.ControlPlane.Tests.Hosting;
using Microsoft.Extensions.DependencyInjection;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// A drill the control plane starts is simulated: it completes at once with made-up timings and a made-up score. That
/// is only honest in demo mode. Anywhere else the same result would read as a measured one, so a service built
/// without <c>simulateDrills</c> (the default) and every non-demo host refuse to start or schedule a drill.
/// </summary>
public sealed class DrSimulationGateTests
{
    private const string DemoCell = "cell-con-eus-01";

    private readonly CellService _cells = new(TimeProvider.System);

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private async Task<Cell> NewCellAsync() =>
        await _cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);

    [Fact]
    public async Task Trigger_WithoutSimulation_IsABusinessRuleRefusal_AndRecordsNothing()
    {
        var dr = new DrValidationService(_cells, TimeProvider.System);
        var cell = await NewCellAsync();

        var refusal = await Assert.ThrowsAsync<BusinessRuleException>(() => dr.TriggerAsync(cell.Id, DrTestProfiles.Smoke, Ct));

        Assert.Equal(DrValidationService.SimulationRefusal, refusal.Message);
        Assert.Empty(await dr.ListAllAsync(ct: Ct));
    }

    [Fact]
    public async Task Schedule_WithoutSimulation_IsABusinessRuleRefusal_AndRecordsNothing()
    {
        var dr = new DrValidationService(_cells, TimeProvider.System);
        var cell = await NewCellAsync();

        var refusal = await Assert.ThrowsAsync<BusinessRuleException>(() => dr.ScheduleAsync(cell.Id, "0 2 * * 0", DrTestProfiles.Smoke, Ct));

        Assert.Equal(DrValidationService.SimulationRefusal, refusal.Message);
        Assert.Empty(await dr.ListAllAsync(ct: Ct));
    }

    [Fact]
    public void TheRefusal_NamesDemoModeAndTheRealWayToRunADrill_AndNoInternals()
    {
        Assert.Contains("outside demo mode", DrValidationService.SimulationRefusal, StringComparison.Ordinal);
        Assert.Contains("drill pipeline", DrValidationService.SimulationRefusal, StringComparison.Ordinal);
        Assert.DoesNotContain("System.", DrValidationService.SimulationRefusal, StringComparison.Ordinal);
    }

    [Fact]
    public async Task ABadRequest_IsStillAnArgumentError_NotTheSimulationRefusal()
    {
        var dr = new DrValidationService(_cells, TimeProvider.System);
        var cell = await NewCellAsync();

        await Assert.ThrowsAsync<ArgumentException>(() => dr.TriggerAsync(" ", DrTestProfiles.Smoke, Ct));
        await Assert.ThrowsAsync<ArgumentException>(() => dr.TriggerAsync(cell.Id, "standard", Ct));
        await Assert.ThrowsAsync<ArgumentException>(() => dr.ScheduleAsync(cell.Id, " ", DrTestProfiles.Smoke, Ct));
        await Assert.ThrowsAsync<ArgumentException>(() => dr.ScheduleAsync(cell.Id, "0 2 * * 0", "standard", Ct));
    }

    [Fact]
    public async Task Reads_StillWorkWithoutSimulation()
    {
        var dr = new DrValidationService(_cells, TimeProvider.System);
        var cell = await NewCellAsync();

        Assert.Empty(await dr.ListAllAsync(ct: Ct));
        Assert.Empty(await dr.GetHistoryAsync(cell.Id, ct: Ct));
        Assert.Null(await dr.GetStatusAsync("op-nobody", Ct));
        Assert.Null(await dr.GetConfidenceAsync("op-nobody", Ct));
    }

    [Fact]
    public async Task WithSimulation_ADrillCompletesWithASimulatedScore()
    {
        var dr = new DrValidationService(_cells, TimeProvider.System, simulateDrills: true);
        var cell = await NewCellAsync();

        var drill = await dr.TriggerAsync(cell.Id, DrTestProfiles.Smoke, Ct);

        Assert.Equal(OperationStatus.Succeeded, drill.Status);
        Assert.NotNull(drill.ConfidenceResult);
    }

    [Fact]
    public async Task TheDemoHost_SimulatesDrills()
    {
        await using var factory = TestHosts.Create("Staging", demoMode: true);
        var dr = factory.Services.GetRequiredService<IDrValidationService>();

        var drill = await dr.TriggerAsync(DemoCell, DrTestProfiles.Smoke, Ct);
        var scheduled = await dr.ScheduleAsync(DemoCell, "0 2 * * 0", DrTestProfiles.Smoke, Ct);

        Assert.Equal(OperationStatus.Succeeded, drill.Status);
        Assert.Equal(OperationStatus.Pending, scheduled.Status);
    }

    [Fact]
    public async Task ARealDeployment_RefusesToStartOrScheduleADrill_ThroughTheDeployedWiring()
    {
        await using var factory = TestHosts.RealDeployment();
        var dr = factory.Services.GetRequiredService<IDrValidationService>();

        var trigger = await Assert.ThrowsAsync<BusinessRuleException>(() => dr.TriggerAsync(DemoCell, DrTestProfiles.Smoke, Ct));
        var schedule = await Assert.ThrowsAsync<BusinessRuleException>(() => dr.ScheduleAsync(DemoCell, "0 2 * * 0", DrTestProfiles.Smoke, Ct));

        Assert.Equal(DrValidationService.SimulationRefusal, trigger.Message);
        Assert.Equal(DrValidationService.SimulationRefusal, schedule.Message);
        Assert.Empty(await dr.ListAllAsync(ct: Ct));
    }
}
