namespace Forge.ControlPlane.Models;

/// <summary>
/// The health of a plugin instance. These values are stored on <see cref="PluginInstance"/> and reach MCP and GraphQL
/// callers, so they are the one place the strings are typed: the services, the workflows, the demo data and the
/// Plugin Health page all use them, and a value can't drift between them.
/// </summary>
public static class PluginStatus
{
    /// <summary>The plugin answers its heartbeat.</summary>
    public const string Healthy = "healthy";

    /// <summary>It has failed recently, or its heartbeat is stale.</summary>
    public const string Degraded = "degraded";

    /// <summary>It has failed past the restart threshold.</summary>
    public const string Failed = "failed";

    /// <summary>It is being restarted.</summary>
    public const string Restarting = "restarting";

    /// <summary>Every status, in the order the Plugin Health page lists them.</summary>
    public static IReadOnlyList<string> All { get; } = [Healthy, Degraded, Failed, Restarting];
}
