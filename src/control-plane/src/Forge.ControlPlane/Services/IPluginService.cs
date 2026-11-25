using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Service for partner plugin lifecycle and health monitoring.</summary>
public interface IPluginService
{
    /// <summary>Returns registered plugins, optionally limited to one CELL.</summary>
    /// <param name="cellId">Optional CELL id to filter by.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<IEnumerable<PluginInstance>> ListAsync(string? cellId = null, CancellationToken ct = default);

    /// <summary>
    /// Returns the plugin as it stands now, with its status worked out from its consecutive failures and the age of
    /// its last heartbeat, or <see langword="null"/> when none exists. It changes nothing: the status isn't stored,
    /// so <see cref="ListAsync"/> keeps showing the status last set by a registration, restart or connection test.
    /// </summary>
    /// <param name="pluginId">The plugin id.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<PluginInstance?> GetHealthAsync(string pluginId, CancellationToken ct = default);

    /// <summary>Requests a plugin restart and persists the restart state. Demo mode completes synchronously; a non-demo host waits for provider evidence.</summary>
    /// <param name="pluginId">The plugin id to restart.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The plugin id does not exist.</exception>
    Task RestartAsync(string pluginId, CancellationToken ct = default);

    /// <summary>Returns plugin audit entries newest first.</summary>
    /// <param name="pluginId">The plugin id whose audit entries should be returned.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The plugin id does not exist.</exception>
    Task<IEnumerable<PluginAuditEntry>> AuditAsync(string pluginId, CancellationToken ct = default);

    /// <summary>Registers one partner plugin stage for a CELL and records an audit entry. A non-demo registration remains degraded until a real heartbeat arrives.</summary>
    /// <param name="cellId">CELL id where the plugin is deployed.</param>
    /// <param name="partnerName">Supported partner name: <c>litware</c>, <c>tailspin</c>, <c>proseware</c>, or <c>wingtip</c>.</param>
    /// <param name="stage">Pipeline stage handled by the plugin.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A required text argument is blank, the partner is unsupported, or the stage isn't a <see cref="PluginStage"/> member.</exception>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    /// <exception cref="ConflictException">The same partner stage is already registered on the CELL.</exception>
    Task<PluginInstance> RegisterAsync(string cellId, string partnerName, PluginStage stage, CancellationToken ct = default);

    /// <summary>Tests plugin connectivity through a configured provider. A host without that boundary refuses the operation instead of inventing latency or heartbeat evidence.</summary>
    /// <param name="pluginId">The plugin id to test.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The plugin id does not exist.</exception>
    Task<object> TestConnectionAsync(string pluginId, CancellationToken ct = default);

    /// <summary>Removes a registered plugin, for example when a rollout or onboarding rolls back.</summary>
    /// <param name="pluginId">The plugin id to unregister.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The plugin id does not exist.</exception>
    Task UnregisterAsync(string pluginId, CancellationToken ct = default);
}
