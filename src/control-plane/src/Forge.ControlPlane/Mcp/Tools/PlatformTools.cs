using System.Collections.Frozen;
using System.ComponentModel;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>MCP tools for platform health, status, and capability discovery.</summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class PlatformTools
{
    private const char DomainSeparator = '_';

    private static readonly FrozenDictionary<string, string> DomainDescriptions = new Dictionary<string, string>
    {
        ["catalog"] = "Partner and capability-module catalog lifecycle",
        ["cell"] = "CELL lifecycle management and health monitoring",
        ["customer"] = "Customer lifecycle management and onboarding",
        ["dr"] = "DR validation drills and confidence scoring",
        ["forensics"] = "AI-assisted incident investigation",
        ["infra"] = "Azure infrastructure discovery and classification",
        ["manifest"] = "BCDR manifest operations",
        ["platform"] = "Platform health and capability discovery",
        ["plugin"] = "Partner plugin health and lifecycle",
        ["protection"] = "Protection posture of a CELL: vaults, protected items and findings",
        ["recovery"] = "Clean room activation and attestation",
        ["scan"] = "Scan engine modules, profiles and coverage",
        ["scenario"] = "Scenario templates and what applying one to a manifest would do",
        ["stage"] = "Stage modules of a drill and the profile of one stage",
        ["workflow"] = "Composite multi-step operations",
    }.ToFrozenDictionary(StringComparer.Ordinal);

    [McpServerTool(Name = "platform_health", ReadOnly = true), Description("Get overall platform health across all CELLs and plugins. Status is unhealthy when any CELL or plugin has failed, degraded when any is degraded, otherwise healthy.")]
    public static async Task<object> GetPlatformHealth(
        ICellService cellService,
        IPluginService pluginService,
        TimeProvider timeProvider,
        CancellationToken ct = default)
    {
        var cellList = (await cellService.ListAsync(ct: ct)).ToList();
        var pluginList = (await pluginService.ListAsync(ct: ct)).ToList();

        return new
        {
            Status = PlatformHealthStatus.Assess(cellList, pluginList),
            TotalCells = cellList.Count,
            ActiveCells = cellList.Count(c => c.Status == Models.CellStatus.Active),
            DegradedCells = cellList.Count(c => c.Status == Models.CellStatus.Degraded),
            FailedCells = cellList.Count(c => c.Status == Models.CellStatus.Failed),
            TotalPlugins = pluginList.Count,
            HealthyPlugins = pluginList.Count(p => p.Status == PluginStatus.Healthy),
            DegradedPlugins = pluginList.Count(p => p.Status == PluginStatus.Degraded),
            FailedPlugins = pluginList.Count(p => p.Status == PluginStatus.Failed),
            AssessedAt = timeProvider.GetUtcNow(),
        };
    }

    [McpServerTool(Name = "platform_status", ReadOnly = true), Description("Get platform operational status summary")]
    public static async Task<object> GetPlatformStatus(
        ICellService cellService,
        ICustomerService customerService,
        TimeProvider timeProvider,
        CancellationToken ct = default)
    {
        var cells = await cellService.ListAsync(ct: ct);
        var customers = await customerService.ListAsync(ct);
        var customerList = customers.ToList();

        return new
        {
            Version = "1.0.0",
            Uptime = "operational",
            TotalCustomers = customerList.Count,
            OnboardedCustomers = customerList.Count(c => c.IsOnboarded),
            TotalCells = cells.Count(),
            Endpoints = new
            {
                Mcp = "/mcp",
                GraphQL = "/graphql",
                Events = "/ws/events",
                Health = "/health",
                Discovery = "/.well-known/forge.json",
            },
            AssessedAt = timeProvider.GetUtcNow(),
        };
    }

    /// <summary>
    /// Reports the tools this server actually registered, grouped by the <c>{domain}</c> prefix of
    /// their <c>{domain}_{action}</c> names, so the catalog cannot drift from the registrations.
    /// </summary>
    [McpServerTool(Name = "platform_capabilities", ReadOnly = true), Description("List all available MCP tool domains and their capabilities")]
    public static PlatformCapabilities GetPlatformCapabilities(IEnumerable<McpServerTool> registeredTools)
    {
        var domains = registeredTools
            .GroupBy(tool => GetDomain(tool.ProtocolTool.Name), StringComparer.Ordinal)
            .Select(group => new ToolDomain(group.Key, group.Count(), DomainDescriptions.GetValueOrDefault(group.Key)))
            .OrderByDescending(domain => domain.ToolCount)
            .ThenBy(domain => domain.Domain, StringComparer.Ordinal)
            .ToArray();

        return new PlatformCapabilities
        {
            ToolDomains = domains,
            TotalTools = domains.Sum(domain => domain.ToolCount),
            Transport = "Streamable HTTP",
            Endpoint = "/mcp",
            Authentication = "Entra ID bearer token (production) / anonymous (development)",
        };
    }

    private static string GetDomain(string toolName)
    {
        var separatorIndex = toolName.IndexOf(DomainSeparator);
        return separatorIndex > 0 ? toolName[..separatorIndex] : toolName;
    }
}

/// <summary>Result of <c>platform_capabilities</c>: the MCP tool catalog this server serves.</summary>
public sealed record PlatformCapabilities
{
    public required IReadOnlyList<ToolDomain> ToolDomains { get; init; }
    public required int TotalTools { get; init; }
    public required string Transport { get; init; }
    public required string Endpoint { get; init; }
    public required string Authentication { get; init; }
}

/// <summary>One MCP tool domain. <see cref="Description"/> is null when the domain has none registered.</summary>
public sealed record ToolDomain(string Domain, int ToolCount, string? Description);
