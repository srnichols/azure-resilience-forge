using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>The platform's overall health, worked out from the CELLs and plugins it runs.</summary>
public static class PlatformHealthStatus
{
    public const string Healthy = "healthy";
    public const string Degraded = "degraded";
    public const string Unhealthy = "unhealthy";

    /// <summary>
    /// <see cref="Unhealthy"/> when any CELL or plugin has failed, <see cref="Degraded"/> when any is
    /// degraded, otherwise <see cref="Healthy"/>.
    /// </summary>
    public static string Assess(IReadOnlyCollection<Cell> cells, IReadOnlyCollection<PluginInstance> plugins)
    {
        ArgumentNullException.ThrowIfNull(cells);
        ArgumentNullException.ThrowIfNull(plugins);

        if (cells.Any(c => c.Status == CellStatus.Failed) || plugins.Any(p => p.Status == PluginStatus.Failed))
        {
            return Unhealthy;
        }

        return cells.Any(c => c.Status == CellStatus.Degraded) || plugins.Any(p => p.Status == PluginStatus.Degraded)
            ? Degraded
            : Healthy;
    }
}
