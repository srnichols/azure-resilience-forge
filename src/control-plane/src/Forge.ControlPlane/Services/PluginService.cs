using System.Collections.Concurrent;
using System.Collections.Immutable;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Partner plugin health monitoring with consecutive failure tracking,
/// partner-scoped queries, and restart trigger logic.
/// </summary>
public sealed class PluginService : IPluginService
{
    private readonly ConcurrentDictionary<string, PluginInstance> _plugins = new();
    // One plugin per CELL, partner and stage; claiming the key (TryAdd) makes the rule atomic.
    private readonly ConcurrentDictionary<string, string> _idsByRegistration = new(StringComparer.Ordinal);
    // Immutable lists, replaced whole, so an append never races another append or a reader.
    private readonly ConcurrentDictionary<string, ImmutableList<AuditEntry>> _auditLog = new();
    private readonly TimeProvider _time;
    private readonly ICellService? _cells;

    /// <param name="timeProvider">The clock for heartbeats and audit entries.</param>
    /// <param name="cells">
    /// Finds CELLs, so a plugin is only registered on a CELL that exists. <see langword="null"/> skips the check,
    /// for tests of the other plugin rules; the app always supplies it.
    /// </param>
    public PluginService(TimeProvider timeProvider, ICellService? cells = null)
    {
        _time = timeProvider;
        _cells = cells;
    }

    private const int FailureThresholdForRestart = 5;

    private sealed record AuditEntry(string Action, DateTimeOffset Timestamp, string Actor);

    public Task<IEnumerable<PluginInstance>> ListAsync(string? cellId = null, CancellationToken ct = default)
    {
        IEnumerable<PluginInstance> results = _plugins.Values;
        if (!string.IsNullOrEmpty(cellId))
            results = results.Where(p => p.CellId == cellId);
        return Task.FromResult(results);
    }

    public Task<PluginInstance?> GetHealthAsync(string pluginId, CancellationToken ct = default)
    {
        if (!_plugins.TryGetValue(pluginId, out var plugin))
            return Task.FromResult<PluginInstance?>(null);

        // Worked out from the plugin's failures and heartbeat age and returned, never stored: a read must not
        // change what the plugin list shows, and the status follows from those facts whenever it is asked for.
        var status = DetermineHealthStatus(plugin, _time.GetUtcNow());
        return Task.FromResult<PluginInstance?>(status == plugin.Status ? plugin : plugin with { Status = status });
    }

    public Task RestartAsync(string pluginId, CancellationToken ct = default)
    {
        var restartedAt = _time.GetUtcNow();
        _plugins.Update(
            pluginId,
            plugin => plugin with { Status = PluginStatus.Healthy, ConsecutiveFailures = 0, LastHeartbeat = restartedAt },
            $"Plugin '{pluginId}' not found.");

        // The restart is simulated, so it completes at once.
        AddAuditEntry(pluginId, "restarted", "system");
        AddAuditEntry(pluginId, "restart-completed", "system");

        return Task.CompletedTask;
    }

    public Task<IEnumerable<PluginAuditEntry>> AuditAsync(string pluginId, CancellationToken ct = default)
    {
        if (!_plugins.ContainsKey(pluginId))
            throw new NotFoundException($"Plugin '{pluginId}' not found.");

        var entries = _auditLog.GetValueOrDefault(pluginId) ?? [];
        return Task.FromResult<IEnumerable<PluginAuditEntry>>(entries
            .OrderByDescending(e => e.Timestamp)
            .Select(e => new PluginAuditEntry
            {
                Action = e.Action,
                Timestamp = e.Timestamp,
                Actor = e.Actor,
            })
            .ToArray());
    }

    public async Task<PluginInstance> RegisterAsync(string cellId, string partnerName, PluginStage stage, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cellId);
        ArgumentException.ThrowIfNullOrWhiteSpace(partnerName);
        if (!Enum.IsDefined(stage))
        {
            // A number from a caller binds to any PluginStage value, defined or not.
            throw new ArgumentException($"Unknown plugin stage '{stage}'. Valid values: {string.Join(", ", Enum.GetNames<PluginStage>())}.", nameof(stage));
        }

        if (!PartnerKeys.All.Contains(partnerName.ToLowerInvariant()))
            throw new ArgumentException($"Unknown partner: '{partnerName}'. Supported: {PartnerKeys.Names}.");

        if (_cells is not null && await _cells.GetByIdAsync(cellId, ct).ConfigureAwait(false) is null)
            throw new NotFoundException($"Cell '{cellId}' not found.");

        // Prevent duplicate registration for same cell + partner + stage
        var pluginId = $"plg-{Guid.NewGuid():N}"[..11];
        var registration = RegistrationKey(cellId, partnerName, stage);
        if (!_idsByRegistration.TryAdd(registration, pluginId))
            throw new ConflictException(
                $"Plugin '{partnerName}' stage '{stage}' already registered on cell '{cellId}' (id: {_idsByRegistration.GetValueOrDefault(registration)}).");

        var plugin = new PluginInstance
        {
            Id = pluginId,
            CellId = cellId,
            PartnerName = partnerName.ToLowerInvariant(),
            Stage = stage,
            Status = PluginStatus.Healthy,
            LastHeartbeat = _time.GetUtcNow(),
            DeployedAt = _time.GetUtcNow(),
        };
        _plugins[plugin.Id] = plugin;
        AddAuditEntry(plugin.Id, "registered", "system");

        return plugin;
    }

    public Task<object> TestConnectionAsync(string pluginId, CancellationToken ct = default)
    {
        if (!_plugins.TryGetValue(pluginId, out var plugin))
            throw new NotFoundException($"Plugin '{pluginId}' not found.");

        var latencyMs = 20 + Random.Shared.Next(0, 80);
        var connected = plugin.Status != PluginStatus.Failed;

        if (connected)
        {
            var testedAt = _time.GetUtcNow();
            _plugins.Update(pluginId, current => current with { LastHeartbeat = testedAt }, $"Plugin '{pluginId}' not found.");
            AddAuditEntry(pluginId, "connection-test-passed", "system");
        }
        else
        {
            AddAuditEntry(pluginId, "connection-test-failed", "system");
        }

        return Task.FromResult<object>(new
        {
            PluginId = pluginId,
            Connected = connected,
            LatencyMs = latencyMs,
            PartnerName = plugin.PartnerName,
            Stage = plugin.Stage.ToString(),
            TestedAt = _time.GetUtcNow(),
        });
    }

    /// <summary>Seed a plugin from external data.</summary>
    internal void SeedPlugin(PluginInstance plugin)
    {
        _plugins[plugin.Id] = plugin;
        _idsByRegistration[RegistrationKey(plugin.CellId, plugin.PartnerName, plugin.Stage)] = plugin.Id;
        AddAuditEntry(plugin.Id, "registered", "seed");
    }

    /// <summary>Clear all seeded plugins and audit history (used by scenario switching).</summary>
    internal void ClearSeed()
    {
        _plugins.Clear();
        _idsByRegistration.Clear();
        _auditLog.Clear();
    }

    // -----------------------------------------------------------------------
    // Private helpers
    // -----------------------------------------------------------------------

    internal static string DetermineHealthStatus(PluginInstance plugin, DateTimeOffset now)
    {
        if (plugin.Status == PluginStatus.Restarting)
            return PluginStatus.Restarting;

        if (!plugin.LastHeartbeat.HasValue)
            return PluginStatus.Degraded;

        if (plugin.ConsecutiveFailures >= FailureThresholdForRestart)
            return PluginStatus.Failed;

        if (plugin.ConsecutiveFailures > 0)
            return PluginStatus.Degraded;

        // Stale heartbeat (>10 minutes) → degraded
        if (plugin.LastHeartbeat.HasValue &&
            now - plugin.LastHeartbeat.Value > TimeSpan.FromMinutes(10))
            return PluginStatus.Degraded;

        return PluginStatus.Healthy;
    }

    public Task UnregisterAsync(string pluginId, CancellationToken ct = default)
    {
        if (!_plugins.TryRemove(pluginId, out var removed))
            throw new NotFoundException($"Plugin '{pluginId}' not found.");

        _idsByRegistration.TryRemove(KeyValuePair.Create(RegistrationKey(removed.CellId, removed.PartnerName, removed.Stage), pluginId));
        AddAuditEntry(pluginId, "unregistered", "system");
        return Task.CompletedTask;
    }

    internal static string RegistrationKey(string cellId, string partnerName, PluginStage stage) =>
        $"{cellId}|{partnerName.ToLowerInvariant()}|{stage}";

    private void AddAuditEntry(string pluginId, string action, string actor)
    {
        var entry = new AuditEntry(action, _time.GetUtcNow(), actor);
        _auditLog.AddOrUpdate(pluginId, _ => [entry], (_, entries) => entries.Add(entry));
    }
}
