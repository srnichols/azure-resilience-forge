using System.Text.Json;
using Forge.ControlPlane.Mcp.Tools;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Moq;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Service rules the workflows and tools rely on: a status filter that names no status is refused rather
/// than matching everything, onboarding assigns one CELL, rollbacks can undo each step, the DR profiles
/// are one list everywhere, and the platform's health is worked out rather than assumed.
/// </summary>
public sealed class ServiceRuleTests
{
    private readonly CellService _cells = new(TimeProvider.System);
    private readonly CustomerService _customers;

    public ServiceRuleTests() =>
        _customers = new CustomerService(_cells, new PermissiveDirectoryValidator(), TimeProvider.System);

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Theory]
    [InlineData("actve")]
    [InlineData("99")]
    [InlineData("1")]
    [InlineData(" Active")]
    public async Task CellList_RefusesAFilterThatIsNotAStatus(string filter)
    {
        await _cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);

        var refusal = await Assert.ThrowsAsync<ArgumentException>(() => _cells.ListAsync(filter, Ct));

        Assert.Contains("Valid values: Provisioning, Active, Degraded, Failed, Decommissioning, Decommissioned", refusal.Message);
    }

    [Theory]
    [InlineData(null, 2)]
    [InlineData("", 2)]
    [InlineData("provisioning", 2)]
    [InlineData("ACTIVE", 0)]
    public async Task CellList_FiltersByStatusName_IgnoringCase(string? filter, int expected)
    {
        await _cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);
        await _cells.CreateAsync("cust-1", "westus3", CellType.ValidationTwin, "standard", Ct);

        Assert.Equal(expected, (await _cells.ListAsync(filter, Ct)).Count());
    }

    [Theory]
    [InlineData("westus3", "westus3")]
    [InlineData(null, "westeurope")]
    public async Task Onboarding_AssignsOneCell_InTheGivenRegionOrTheResidencyRegion(string? region, string expectedRegion)
    {
        var customer = await _customers.CreateAsync("Fabrikam", "Silver", "eu", "saas-managed", "admin@fabrikam.com", Ct);

        var onboarding = await _customers.OnboardAsync(customer.Id, region, Ct);

        Assert.True(onboarding.Customer.IsOnboarded);
        var cell = Assert.Single(await _cells.ListAsync(ct: Ct));
        Assert.Equal((onboarding.Cell.Id, customer.Id, expectedRegion), (cell.Id, cell.CustomerId, cell.Region));
    }

    [Fact]
    public async Task CustomerDelete_RefusesWhileTheCustomerHasCells()
    {
        var customer = await _customers.CreateAsync("Fabrikam", "Silver", "eu", "saas-managed", "admin@fabrikam.com", Ct);
        var cell = (await _customers.OnboardAsync(customer.Id, ct: Ct)).Cell;

        await Assert.ThrowsAsync<BusinessRuleException>(() => _customers.DeleteAsync(customer.Id, Ct));

        await _cells.DeleteAsync(cell.Id, Ct);
        await _customers.DeleteAsync(customer.Id, Ct);
        Assert.Empty(await _customers.ListAsync(Ct));
    }

    [Fact]
    public async Task CleanRoomAbort_FailsAnActiveSession_AndLeavesAnEndedOneAsItIs()
    {
        var recovery = new RecoveryService(_cells, TimeProvider.System);
        var cell = await _cells.CreateAsync("cust-1", "eastus2", CellType.RecoveryTwinEphemeral, "standard", Ct);
        var active = await recovery.ActivateCleanRoomAsync(cell.Id, "drill", Ct);

        var aborted = await recovery.AbortAsync(active.Id, Ct);
        var again = await recovery.AbortAsync(active.Id, Ct);

        Assert.Equal("failed", aborted.Status);
        Assert.NotNull(aborted.CompletedAt);
        Assert.Equal(aborted, again);
    }

    [Fact]
    public async Task PluginUnregister_RemovesThePlugin()
    {
        var plugins = new PluginService(TimeProvider.System);
        var plugin = await plugins.RegisterAsync("cell-1", "wingtip", PluginStage.Recover, Ct);

        await plugins.UnregisterAsync(plugin.Id, Ct);

        Assert.Empty(await plugins.ListAsync(ct: Ct));
        await Assert.ThrowsAsync<NotFoundException>(() => plugins.UnregisterAsync(plugin.Id, Ct));
    }

    [Theory]
    [InlineData(DrTestProfiles.Full)]
    [InlineData(DrTestProfiles.Smoke)]
    [InlineData(DrTestProfiles.Chaos)]
    [InlineData(DrTestProfiles.Minimal)]
    [InlineData("Smoke")]
    public async Task DrProfiles_TriggerAndScheduleAcceptTheSameProfiles(string profile)
    {
        var dr = new DrValidationService(_cells, TimeProvider.System, simulateDrills: true);
        var cell = await _cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);

        var run = await dr.TriggerAsync(cell.Id, profile, Ct);
        var scheduled = await dr.ScheduleAsync(cell.Id, "0 2 * * 0", profile, Ct);

        Assert.Equal($"dr-validation-{profile.ToLowerInvariant()}", run.OperationType);
        Assert.Equal($"dr-scheduled-{profile.ToLowerInvariant()}", scheduled.OperationType);
    }

    [Theory]
    [InlineData("standard")]
    [InlineData("comprehensive")]
    [InlineData("full-dr-drill")]
    public async Task DrProfiles_TriggerAndScheduleRefuseTheSameProfiles(string profile)
    {
        var dr = new DrValidationService(_cells, TimeProvider.System, simulateDrills: true);
        var cell = await _cells.CreateAsync("cust-1", "eastus2", CellType.ValidationTwin, "standard", Ct);

        await Assert.ThrowsAsync<ArgumentException>(() => dr.TriggerAsync(cell.Id, profile, Ct));
        await Assert.ThrowsAsync<ArgumentException>(() => dr.ScheduleAsync(cell.Id, "0 2 * * 0", profile, Ct));
    }

    [Theory]
    [InlineData(CellStatus.Active, "healthy", PlatformHealthStatus.Healthy)]
    [InlineData(CellStatus.Degraded, "healthy", PlatformHealthStatus.Degraded)]
    [InlineData(CellStatus.Active, "degraded", PlatformHealthStatus.Degraded)]
    [InlineData(CellStatus.Failed, "healthy", PlatformHealthStatus.Unhealthy)]
    [InlineData(CellStatus.Degraded, "failed", PlatformHealthStatus.Unhealthy)]
    public async Task PlatformHealth_ReportsTheWorstStateOfItsCellsAndPlugins(CellStatus cellStatus, string pluginStatus, string expected)
    {
        var cells = new Mock<ICellService>();
        cells.Setup(c => c.ListAsync(null, It.IsAny<CancellationToken>()))
            .ReturnsAsync([Cell("cell-1", CellStatus.Active), Cell("cell-2", cellStatus)]);
        var plugins = new Mock<IPluginService>();
        plugins.Setup(p => p.ListAsync(null, It.IsAny<CancellationToken>()))
            .ReturnsAsync([Plugin("plg-1", "healthy"), Plugin("plg-2", pluginStatus)]);

        var health = JsonSerializer.SerializeToElement(
            await PlatformTools.GetPlatformHealth(cells.Object, plugins.Object, TimeProvider.System, Ct));

        Assert.Equal(expected, health.GetProperty("Status").GetString());
    }

    private static Cell Cell(string id, CellStatus status) => new()
    {
        Id = id,
        CustomerId = "cust-1",
        Region = "eastus2",
        Type = CellType.ValidationTwin,
        Status = status,
        Size = "standard",
    };

    private static PluginInstance Plugin(string id, string status) => new()
    {
        Id = id,
        CellId = "cell-1",
        PartnerName = "litware",
        Stage = PluginStage.Ingest,
        Status = status,
    };
}
