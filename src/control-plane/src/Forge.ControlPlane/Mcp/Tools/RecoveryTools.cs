using System.ComponentModel;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using Microsoft.AspNetCore.Authorization;
using ModelContextProtocol.Server;

namespace Forge.ControlPlane.Mcp.Tools;

/// <summary>MCP tools for clean room activation, recovery, and attestation.</summary>
[Authorize(Roles = ForgeRoles.ReadAccess)]
public class RecoveryTools
{
    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "recovery_activate_cleanroom", Destructive = false), Description("Activate a clean room recovery session for a CELL")]
    public static async Task<CleanRoomSession> ActivateCleanRoom(
        IRecoveryService recoveryService,
        [Description("CELL identifier to activate the clean room for")] string cellId,
        [Description("Reason for clean room activation (e.g. ransomware incident, DR drill)")] string reason,
        CancellationToken ct = default)
    {
        return await recoveryService.ActivateCleanRoomAsync(cellId, reason, ct);
    }

    [McpServerTool(Name = "recovery_status", ReadOnly = true), Description("Get status of a clean room recovery session. Fails with NOT_FOUND when no session has that id")]
    public static async Task<CleanRoomSession> GetRecoveryStatus(
        IRecoveryService recoveryService,
        [Description("Clean room session identifier")] string sessionId,
        CancellationToken ct = default)
    {
        return await recoveryService.GetStatusAsync(sessionId, ct)
            ?? throw new NotFoundException($"Recovery session '{sessionId}' not found.");
    }

    [Authorize(Roles = ForgeRoles.PlatformAdmin)]
    [McpServerTool(Name = "recovery_attest", Destructive = false), Description("Attest an active clean room session: run the identity, network, data-integrity and audit checks and issue an attestation token")]
    public static async Task<object> AttestRecovery(
        IRecoveryService recoveryService,
        [Description("Clean room session identifier to attest")] string sessionId,
        CancellationToken ct = default)
    {
        return await recoveryService.AttestAsync(sessionId, ct);
    }
}
