using System.ComponentModel;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>MCP tools for Azure infrastructure discovery and classification.</summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class InfraTools
{
    [McpServerTool(Name = "infra_discover", ReadOnly = true), Description("Discover Azure infrastructure in a subscription or resource group")]
    public static async Task<object> DiscoverInfra(
        IInfrastructureDiscoveryService infraService,
        [Description("Azure subscription identifier")] string subscriptionId,
        [Description("Resource group name to scope discovery (null for full subscription)")] string? resourceGroup = null,
        CancellationToken ct = default)
    {
        return await infraService.DiscoverAsync(subscriptionId, resourceGroup, ct);
    }

    [McpServerTool(Name = "infra_capacity", ReadOnly = true), Description("Get infrastructure capacity in a region")]
    public static async Task<object> GetInfraCapacity(
        IInfrastructureDiscoveryService infraService,
        [Description("Azure region to check capacity for")] string region,
        CancellationToken ct = default)
    {
        return await infraService.GetCapacityAsync(region, ct);
    }

    [McpServerTool(Name = "infra_classify", ReadOnly = true), Description("Classify an Azure resource for BCDR planning")]
    public static async Task<object> ClassifyResource(
        IInfrastructureDiscoveryService infraService,
        [Description("Azure resource identifier (full ARM resource ID)")] string resourceId,
        CancellationToken ct = default)
    {
        return await infraService.ClassifyAsync(resourceId, ct);
    }
}
