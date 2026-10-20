using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// View-layer service for Memory Explorer and Quarantine pages.
/// Thin wrapper — only orchestration, no business logic (per Blazor guardrails).
/// Delegates to the underlying IMemoryService (MCP/GraphQL bridge) in production,
/// or provides in-memory seed data for local development.
/// </summary>
public interface IMemoryExplorerService
{
    /// <summary>List all known OpenBrain namespaces with capture counts.</summary>
    Task<IEnumerable<MemoryNamespaceSummary>> ListNamespacesAsync(CancellationToken ct = default);

    /// <summary>Search thoughts by namespace, topics, and/or free-text query.</summary>
    Task<IEnumerable<MemoryThought>> SearchAsync(
        string? ns = null,
        IReadOnlyList<string>? topics = null,
        string? query = null,
        int limit = 25,
        CancellationToken ct = default);

    /// <summary>Get a single thought by ID.</summary>
    Task<MemoryThought?> GetThoughtAsync(string id, CancellationToken ct = default);

    /// <summary>Get the controlled-vocabulary topic prefixes from the taxonomy.</summary>
    Task<IReadOnlyList<string>> GetTopicPrefixesAsync(CancellationToken ct = default);

    /// <summary>List quarantined thoughts (platform.admin only).</summary>
    Task<IEnumerable<QuarantinedThought>> ListQuarantineAsync(CancellationToken ct = default);

    /// <summary>Release a quarantined thought back to its original namespace (with optional redaction).</summary>
    Task ReleaseQuarantinedAsync(string id, string? redactedContent = null, CancellationToken ct = default);

    /// <summary>Permanently delete a quarantined thought.</summary>
    Task DeleteQuarantinedAsync(string id, string reason, CancellationToken ct = default);

    /// <summary>Send a thought to quarantine (platform.admin manual action).</summary>
    Task SendToQuarantineAsync(string thoughtId, string reason, CancellationToken ct = default);

    /// <summary>Get the quarantine backlog count and oldest age.</summary>
    Task<(int Count, TimeSpan? OldestAge)> GetQuarantineBacklogAsync(CancellationToken ct = default);
}
