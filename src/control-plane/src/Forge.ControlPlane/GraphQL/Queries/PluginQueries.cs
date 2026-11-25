using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate.Authorization;

namespace Forge.ControlPlane.GraphQL.Queries;

/// <summary>Read-only plugin fields for authenticated GraphQL callers.</summary>
[ExtendObjectType("Query")]
public class PluginQueries
{
    /// <summary>
    /// Returns registered plugins, optionally scoped to a CELL. Requires an authenticated user;
    /// the list supports paging, filtering, and sorting.
    /// </summary>
    /// <param name="pluginService">Provides plugin records.</param>
    /// <param name="cellId">Optional CELL id to filter by.</param>
    /// <param name="ct">Cancels the request.</param>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [UsePaging(IncludeTotalCount = true)]
    [UseFiltering]
    [UseSorting]
    public async Task<IEnumerable<PluginInstance>> GetPlugins(
        IPluginService pluginService,
        string? cellId = null,
        CancellationToken ct = default)
    {
        return await pluginService.ListAsync(cellId, ct);
    }

    /// <summary>Returns current plugin health, or <see langword="null"/> when the plugin id is unknown. Requires an authenticated user.</summary>
    /// <param name="pluginService">Provides plugin health.</param>
    /// <param name="pluginId">Plugin id to inspect.</param>
    /// <param name="ct">Cancels the request.</param>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<PluginInstance?> GetPluginHealth(
        IPluginService pluginService,
        string pluginId,
        CancellationToken ct = default)
    {
        return await pluginService.GetHealthAsync(pluginId, ct);
    }

    /// <summary>Returns plugin audit entries ordered newest first. Requires an authenticated user.</summary>
    /// <param name="pluginService">Provides plugin audit entries.</param>
    /// <param name="pluginId">Plugin id whose audit entries should be returned.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The plugin id does not exist.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<IEnumerable<PluginAuditEntry>> GetPluginAudit(
        IPluginService pluginService,
        string pluginId,
        CancellationToken ct = default)
    {
        return await pluginService.AuditAsync(pluginId, ct);
    }
}
