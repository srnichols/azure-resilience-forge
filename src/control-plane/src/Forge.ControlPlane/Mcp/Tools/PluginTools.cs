using System.ComponentModel;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>MCP tools for partner plugin lifecycle and health monitoring.</summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class PluginTools
{
    [McpServerTool(Name = "plugin_health", ReadOnly = true), Description("Get health status of a specific plugin instance. Fails with NOT_FOUND when no plugin has that id")]
    public static async Task<PluginInstance> GetPluginHealth(
        IPluginService pluginService,
        [Description("Plugin instance identifier")] string pluginId,
        CancellationToken ct = default)
    {
        return await pluginService.GetHealthAsync(pluginId, ct)
            ?? throw new NotFoundException($"Plugin '{pluginId}' not found.");
    }

    [McpServerTool(Name = "plugin_list", ReadOnly = true), Description("List plugin instances one page at a time, ordered by id, optionally only those on one CELL. Returns items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page. Fails with VALIDATION when limit is outside 1 to 100 or cursor isn't a nextCursor")]
    public static async Task<McpPage<PluginInstance>> ListPlugins(
        IPluginService pluginService,
        [Description("CELL identifier to filter by (null for all plugins)")] string? cellId = null,
        [Description(McpPaging.LimitDescription + " Default 25.")] int limit = McpPaging.DefaultLimit,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope("plugin_list", cellId));
        var plugins = await pluginService.ListAsync(cellId, ct);
        return request.Of(
            plugins.OrderBy(plugin => plugin.Id, StringComparer.Ordinal),
            string.IsNullOrEmpty(cellId) ? "There are no plugins yet." : $"There are no plugins on CELL '{cellId}'. Omit cellId to list every plugin.");
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "plugin_restart", Destructive = true), Description("Restart a degraded or failed plugin instance")]
    public static async Task RestartPlugin(
        IPluginService pluginService,
        [Description("Plugin instance identifier to restart")] string pluginId,
        CancellationToken ct = default)
    {
        await pluginService.RestartAsync(pluginId, ct);
    }

    [McpServerTool(Name = "plugin_audit", ReadOnly = true), Description("Get the audit trail of a plugin instance one page at a time, newest entry first. Returns items, total, hasMore and nextCursor: pass nextCursor back as cursor for the next page. Fails with NOT_FOUND when no plugin has that id, and with VALIDATION when limit is outside 1 to 100 or cursor isn't a nextCursor")]
    public static async Task<McpPage<PluginAuditEntry>> AuditPlugin(
        IPluginService pluginService,
        [Description("Plugin instance identifier")] string pluginId,
        [Description(McpPaging.LimitDescription + " Default 25.")] int limit = McpPaging.DefaultLimit,
        [Description(McpPaging.CursorDescription)] string? cursor = null,
        CancellationToken ct = default)
    {
        var request = McpPaging.Request(limit, cursor, McpPaging.Scope("plugin_audit", pluginId));
        var entries = await pluginService.AuditAsync(pluginId, ct);
        return request.Of(entries, $"Plugin '{pluginId}' has no audit entries.");
    }
}
