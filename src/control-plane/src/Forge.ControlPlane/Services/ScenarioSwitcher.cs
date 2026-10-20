using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Swaps the active demo data in-memory at runtime.</summary>
public interface IScenarioSwitcher
{
    /// <summary>The id of the currently applied scenario.</summary>
    string CurrentScenarioId { get; }

    /// <summary>Apply a scenario by id — clears existing data and re-seeds.</summary>
    Task<DemoScenario> ApplyAsync(string scenarioId, CancellationToken cancellationToken = default);
}

/// <summary>
/// Default in-memory implementation. Resets each service's store and re-seeds
/// from a <see cref="DemoScenario"/>. Not intended for production (Cosmos) use.
/// </summary>
public sealed partial class ScenarioSwitcher : IScenarioSwitcher
{
    private readonly ICustomerService _customers;
    private readonly ICellService _cells;
    private readonly IDrValidationService _operations;
    private readonly IPluginService _plugins;
    private readonly IManifestService _manifests;
    private readonly IRecoveryService _recoveries;
    private readonly ILogger<ScenarioSwitcher> _log;
    private readonly TimeProvider _time;
    private readonly object _sync = new();

    private string _currentId = "default";

    public ScenarioSwitcher(
        ICustomerService customers,
        ICellService cells,
        IDrValidationService operations,
        IPluginService plugins,
        IManifestService manifests,
        IRecoveryService recoveries,
        ILogger<ScenarioSwitcher> log,
        TimeProvider timeProvider)
    {
        _customers = customers;
        _cells = cells;
        _operations = operations;
        _plugins = plugins;
        _manifests = manifests;
        _recoveries = recoveries;
        _log = log;
        _time = timeProvider;
    }

    public string CurrentScenarioId => _currentId;

    public Task<DemoScenario> ApplyAsync(string scenarioId, CancellationToken cancellationToken = default)
    {
        var scenario = DemoScenarios.ById(scenarioId, _time.GetUtcNow());

        // Reset + re-seed under a single lock so concurrent callers cannot
        // observe a half-applied state.
        lock (_sync)
        {
            ClearAll();
            SeedAll(scenario);
            _currentId = scenario.Id;
        }

        LogScenarioApplied(scenario.Id, scenario.Name,
            scenario.Customers.Count, scenario.Cells.Count, scenario.Operations.Count,
            scenario.Plugins.Count, scenario.Manifests.Count, scenario.Sessions.Count);

        return Task.FromResult(scenario);
    }

    private void ClearAll()
    {
        (_customers as CustomerService)?.ClearSeed();
        (_cells as CellService)?.ClearSeed();
        (_operations as DrValidationService)?.ClearSeed();
        (_plugins as PluginService)?.ClearSeed();
        (_manifests as ManifestService)?.ClearSeed();
        (_recoveries as RecoveryService)?.ClearSeed();
    }

    private void SeedAll(DemoScenario scenario)
    {
        var custSvc = (CustomerService)_customers;
        var cellSvc = (CellService)_cells;
        var opSvc = (DrValidationService)_operations;
        var pluginSvc = (PluginService)_plugins;
        var manifestSvc = (ManifestService)_manifests;
        var recoverySvc = (RecoveryService)_recoveries;

        foreach (var c in scenario.Customers) custSvc.SeedCustomer(c);
        foreach (var c in scenario.Cells) cellSvc.SeedCell(c);
        foreach (var o in scenario.Operations) opSvc.SeedOperation(o);
        foreach (var p in scenario.Plugins) pluginSvc.SeedPlugin(p);
        foreach (var m in scenario.Manifests) manifestSvc.SeedManifest(m);
        foreach (var s in scenario.Sessions) recoverySvc.SeedSession(s);
    }

    [LoggerMessage(Level = LogLevel.Information, Message = "Applied demo scenario {ScenarioId} ({Name}): {CustomerCount} customers, {CellCount} cells, {OperationCount} operations, {PluginCount} plugins, {ManifestCount} manifests, {SessionCount} sessions")]
    private partial void LogScenarioApplied(string scenarioId, string name, int customerCount, int cellCount, int operationCount, int pluginCount, int manifestCount, int sessionCount);
}
