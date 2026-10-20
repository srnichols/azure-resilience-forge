using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Service for reading the Foundry agent capability manifest and managing agent state (ADR-018).</summary>
public interface IAgentCatalogService
{
    /// <summary>List all registered Foundry agents.</summary>
    Task<IEnumerable<ForgeAgent>> ListAgentsAsync(CancellationToken ct = default);

    /// <summary>Get a single agent by slug.</summary>
    Task<ForgeAgent?> GetAgentAsync(string slug, CancellationToken ct = default);

    /// <summary>Enable a disabled/kill-switched agent.</summary>
    Task EnableAgentAsync(string slug, CancellationToken ct = default);

    /// <summary>Disable an agent (kill switch).</summary>
    Task DisableAgentAsync(string slug, CancellationToken ct = default);

    /// <summary>List pending Type 2 confirmation queue items.</summary>
    Task<IEnumerable<AgentConfirmation>> ListConfirmationsAsync(CancellationToken ct = default);

    /// <summary>Approve a confirmation queue item.</summary>
    Task ApproveConfirmationAsync(string confirmationId, CancellationToken ct = default);

    /// <summary>Reject a confirmation queue item.</summary>
    Task RejectConfirmationAsync(string confirmationId, CancellationToken ct = default);

    /// <summary>Get recent audit entries from ForgeAgentAudit_CL.</summary>
    Task<IEnumerable<AgentAuditEntry>> GetRecentAuditAsync(int limit = 50, string? actorFilter = null, string? actionFilter = null, string? severityFilter = null, CancellationToken ct = default);
}
