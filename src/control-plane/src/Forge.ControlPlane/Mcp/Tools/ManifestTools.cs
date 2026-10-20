using System.ComponentModel;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>MCP tools for BCDR manifest operations.</summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class ManifestTools
{
    [McpServerTool(Name = "manifest_get", ReadOnly = true), Description("Get a BCDR manifest by its identifier. Fails with NOT_FOUND when no manifest has that id")]
    public static async Task<Manifest> GetManifest(
        IManifestService manifestService,
        [Description("Manifest identifier")] string manifestId,
        CancellationToken ct = default)
    {
        return await manifestService.GetByIdAsync(manifestId, ct)
            ?? throw new NotFoundException($"Manifest '{manifestId}' not found.");
    }

    [McpServerTool(Name = "manifest_validate", ReadOnly = true), Description("Validate a BCDR manifest for correctness and completeness")]
    public static async Task<object> ValidateManifest(
        IManifestService manifestService,
        [Description("Manifest identifier to validate")] string manifestId,
        CancellationToken ct = default)
    {
        return await manifestService.ValidateAsync(manifestId, ct);
    }

    [McpServerTool(Name = "manifest_diff", ReadOnly = true), Description("Compare two manifests and show differences")]
    public static async Task<object> DiffManifests(
        IManifestService manifestService,
        [Description("First manifest identifier")] string manifestIdA,
        [Description("Second manifest identifier")] string manifestIdB,
        CancellationToken ct = default)
    {
        return await manifestService.DiffAsync(manifestIdA, manifestIdB, ct);
    }
}
