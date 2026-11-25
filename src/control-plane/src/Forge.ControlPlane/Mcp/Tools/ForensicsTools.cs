using System.ComponentModel;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>MCP tools for Station 3 (FORENSICS) — AI-assisted investigation.</summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class ForensicsTools
{
    [McpServerTool(Name = "forensics_investigate", ReadOnly = true),
     Description("Run a Security Copilot AI investigation over a backup/recovery incident. Returns a natural-language summary, likely root cause, and recommended recovery priority. Lights up the FORENSICS station on the live pipeline view. Demo mode only: on any other host it answers BUSINESS_RULE, because no live Security Copilot service is connected.")]
    public static async Task<CopilotInvestigation> Investigate(
        ISecurityCopilotService copilotService,
        [Description("Identifier of the incident or backup being investigated")] string incidentId,
        [Description("Optional free-text context (detection signal, CELL id, etc.)")] string? context = null,
        CancellationToken ct = default)
    {
        return await copilotService.InvestigateAsync(incidentId, context, ct);
    }
}
