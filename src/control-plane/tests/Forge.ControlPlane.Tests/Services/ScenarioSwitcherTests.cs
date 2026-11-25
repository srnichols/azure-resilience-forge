using Forge.ControlPlane.Services;
using Microsoft.Extensions.Logging.Abstractions;
using Xunit;

namespace Forge.ControlPlane.Tests.Services;

/// <summary>
/// Verifies <see cref="ScenarioSwitcher"/> resets and re-seeds every
/// in-memory service store. Uses the real service implementations because
/// the switcher downcasts to the concrete types to call internal Seed/Clear.
/// </summary>
public class ScenarioSwitcherTests
{
    private sealed record Fixture(
        ScenarioSwitcher Switcher,
        CustomerService Customers,
        CellService Cells,
        DrValidationService Operations,
        PluginService Plugins,
        ManifestService Manifests,
        RecoveryService Recoveries);

    private static Fixture CreateFixture()
    {
        var cells = new CellService(TimeProvider.System);
        var customers = new CustomerService(cells, new PermissiveDirectoryValidator(), TimeProvider.System);
        var operations = new DrValidationService(cells, TimeProvider.System, simulateDrills: true);
        var plugins = new PluginService(TimeProvider.System);
        var manifests = new ManifestService(new InMemoryManifestSigner(), new InMemoryManifestSealStore(TimeProvider.System), TimeProvider.System);
        var recoveries = new RecoveryService(cells, TimeProvider.System);

        var switcher = new ScenarioSwitcher(
            customers, cells, operations, plugins, manifests, recoveries,
            NullLogger<ScenarioSwitcher>.Instance, TimeProvider.System);

        return new Fixture(switcher, customers, cells, operations, plugins, manifests, recoveries);
    }

    [Fact]
    public async Task ApplyAsync_DefaultScenario_PopulatesAllStores()
    {
        var f = CreateFixture();

        var scenario = await f.Switcher.ApplyAsync("default", TestContext.Current.CancellationToken);

        Assert.Equal("default", f.Switcher.CurrentScenarioId);
        Assert.Equal(scenario.Customers.Count, (await f.Customers.ListAsync(TestContext.Current.CancellationToken)).Count());
        Assert.Equal(scenario.Cells.Count, (await f.Cells.ListAsync(ct: TestContext.Current.CancellationToken)).Count());
        Assert.Equal(scenario.Operations.Count, (await f.Operations.ListAllAsync(ct: TestContext.Current.CancellationToken)).Count());
        Assert.Equal(scenario.Plugins.Count, (await f.Plugins.ListAsync(ct: TestContext.Current.CancellationToken)).Count());
        Assert.Equal(scenario.Sessions.Count, (await f.Recoveries.ListAllAsync(TestContext.Current.CancellationToken)).Count());
    }

    [Fact]
    public async Task ApplyAsync_UnknownScenarioId_FallsBackToDefault()
    {
        var f = CreateFixture();

        var scenario = await f.Switcher.ApplyAsync("does-not-exist", TestContext.Current.CancellationToken);

        Assert.Equal("default", scenario.Id);
        Assert.Equal("default", f.Switcher.CurrentScenarioId);
    }

    [Fact]
    public async Task ApplyAsync_SwitchScenarios_ClearsPreviousData()
    {
        // Default has 3 customers; Greenfield has 1. After switching, the old
        // Contoso/Fabrikam/Northwind rows must be gone — not merged.
        var f = CreateFixture();

        await f.Switcher.ApplyAsync("default", TestContext.Current.CancellationToken);
        Assert.Equal(3, (await f.Customers.ListAsync(TestContext.Current.CancellationToken)).Count());

        await f.Switcher.ApplyAsync("greenfield", TestContext.Current.CancellationToken);

        var remaining = (await f.Customers.ListAsync(TestContext.Current.CancellationToken)).ToList();
        Assert.Single(remaining);
        Assert.Equal("cust-adatum", remaining[0].Id);
        Assert.Single(await f.Cells.ListAsync(ct: TestContext.Current.CancellationToken));
        Assert.Single(await f.Operations.ListAllAsync(ct: TestContext.Current.CancellationToken));
        Assert.Empty(await f.Plugins.ListAsync(ct: TestContext.Current.CancellationToken));
        Assert.Empty(await f.Recoveries.ListAllAsync(TestContext.Current.CancellationToken));
    }

    [Fact]
    public async Task ApplyAsync_RansomwareScenario_HasIncidentData()
    {
        var f = CreateFixture();

        await f.Switcher.ApplyAsync("ransomware", TestContext.Current.CancellationToken);

        var allCells = await f.Cells.ListAsync(ct: TestContext.Current.CancellationToken);
        var allSessions = await f.Recoveries.ListAllAsync(TestContext.Current.CancellationToken);
        Assert.Contains(allCells, c => c.Status == Forge.ControlPlane.Models.CellStatus.Failed);
        Assert.Equal(3, allSessions.Count());
        Assert.Contains(allSessions, s => s.Status == "active");
    }

    [Fact]
    public async Task ApplyAsync_IdempotentOnRepeatedApply_YieldsStableCounts()
    {
        var f = CreateFixture();

        await f.Switcher.ApplyAsync("default", TestContext.Current.CancellationToken);
        var customerCount1 = (await f.Customers.ListAsync(TestContext.Current.CancellationToken)).Count();
        var cellCount1 = (await f.Cells.ListAsync(ct: TestContext.Current.CancellationToken)).Count();

        await f.Switcher.ApplyAsync("default", TestContext.Current.CancellationToken);
        var customerCount2 = (await f.Customers.ListAsync(TestContext.Current.CancellationToken)).Count();
        var cellCount2 = (await f.Cells.ListAsync(ct: TestContext.Current.CancellationToken)).Count();

        Assert.Equal(customerCount1, customerCount2);
        Assert.Equal(cellCount1, cellCount2);
    }
}
