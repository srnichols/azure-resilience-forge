using System.ComponentModel;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>
/// The MCP tool for the protection posture of a CELL: the vaults and the counts of protected items that the recorded drills and
/// the demo samples hold. It only reads: the posture is what a source recorded or the demo invented, and nothing here calls Azure.
/// </summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class ProtectionTools
{
    [McpServerTool(Name = "protection_posture_get", ReadOnly = true), Description($"Get the protection posture of a CELL: its vaults with their protection flags, the counts of protected items and of protected items that no drill ever restored, the findings and the gate decision. The vaults and the findings stop at a cap each, and vaultsOmitted and findingsOmitted say how many the cap left out. In a workspace the posture is counts only, and only when the latest recorded drill of the CELL holds both posture measurements; otherwise the answer has no posture and its message says what is missing, and nothing is estimated. dataSource says where the answer comes from ({ScanResultsSources.Demo}, {ScanResultsSources.Workspace} or {ScanResultsSources.Unconfigured}). Fails with VALIDATION when cellId isn't an identifier, and with UNAVAILABLE when the workspace can't be read")]
    public static async Task<ProtectionPostureResult> GetProtectionPosture(
        IStageResultsService results,
        [Description("CELL identifier. List the CELLs with cell_list.")] string cellId,
        CancellationToken ct = default)
    {
        return StageSurfaceViews.Cut(await results.GetProtectionPostureAsync(StageSurfaceIds.Require(cellId, nameof(cellId)), ct));
    }
}
