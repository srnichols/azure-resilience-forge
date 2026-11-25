using System.Collections.Immutable;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// In-memory implementation of the agent catalog for development. It holds sample agents, confirmations and
/// audit entries only when <c>seedSampleData</c> is true (demo mode); on any other host the catalog starts empty, because
/// entries nobody recorded must not read as a real agent inventory or audit trail.
/// </summary>
public class AgentCatalogService : IAgentCatalogService
{
    // Immutable arrays, replaced whole under _gate. Readers get the array as it was, so a grid that renders while
    // someone approves or enables never sees the collection change under it.
    private readonly Lock _gate = new();
    private ImmutableArray<ForgeAgent> _agents;
    private ImmutableArray<AgentConfirmation> _confirmations;
    private readonly ImmutableArray<AgentAuditEntry> _auditEntries;
    private readonly TimeProvider _time;

    public AgentCatalogService(TimeProvider timeProvider, bool seedSampleData = false)
    {
        _time = timeProvider;
        var now = timeProvider.GetUtcNow();
        _agents = seedSampleData ? [.. SeedAgents(now)] : ImmutableArray<ForgeAgent>.Empty;
        _confirmations = seedSampleData ? [.. SeedConfirmations(now)] : ImmutableArray<AgentConfirmation>.Empty;
        _auditEntries = seedSampleData ? [.. SeedAuditEntries(now)] : ImmutableArray<AgentAuditEntry>.Empty;
    }

    public Task<IEnumerable<ForgeAgent>> ListAgentsAsync(CancellationToken ct = default)
        => Task.FromResult<IEnumerable<ForgeAgent>>(_agents.ToArray());

    public Task<ForgeAgent?> GetAgentAsync(string slug, CancellationToken ct = default)
        => Task.FromResult(_agents.FirstOrDefault(a => a.Slug == slug));

    public Task EnableAgentAsync(string slug, CancellationToken ct = default)
    {
        SetAgentStatus(slug, AgentStatus.Enabled);
        return Task.CompletedTask;
    }

    public Task DisableAgentAsync(string slug, CancellationToken ct = default)
    {
        SetAgentStatus(slug, AgentStatus.KillSwitched);
        return Task.CompletedTask;
    }

    public Task<IEnumerable<AgentConfirmation>> ListConfirmationsAsync(CancellationToken ct = default)
        => Task.FromResult<IEnumerable<AgentConfirmation>>(_confirmations.Where(c => c.Status == ConfirmationStatus.Pending).ToArray());

    public Task ApproveConfirmationAsync(string confirmationId, CancellationToken ct = default)
    {
        Decide(confirmationId, ConfirmationStatus.Approved);
        return Task.CompletedTask;
    }

    public Task RejectConfirmationAsync(string confirmationId, CancellationToken ct = default)
    {
        Decide(confirmationId, ConfirmationStatus.Rejected);
        return Task.CompletedTask;
    }

    public Task<IEnumerable<AgentAuditEntry>> GetRecentAuditAsync(
        int limit = 50, string? actorFilter = null, string? actionFilter = null,
        string? severityFilter = null, CancellationToken ct = default)
    {
        IEnumerable<AgentAuditEntry> entries = _auditEntries;
        if (!string.IsNullOrEmpty(actorFilter))
            entries = entries.Where(e => e.Actor.Contains(actorFilter, StringComparison.OrdinalIgnoreCase));
        if (!string.IsNullOrEmpty(actionFilter))
            entries = entries.Where(e => e.Action.Contains(actionFilter, StringComparison.OrdinalIgnoreCase));
        if (!string.IsNullOrEmpty(severityFilter))
            entries = entries.Where(e => e.Severity.Equals(severityFilter, StringComparison.OrdinalIgnoreCase));
        return Task.FromResult<IEnumerable<AgentAuditEntry>>(entries.OrderByDescending(e => e.Timestamp).Take(limit).ToArray());
    }

    private void SetAgentStatus(string slug, AgentStatus status)
    {
        lock (_gate)
        {
            var index = IndexWhere(_agents, a => a.Slug == slug);
            if (index >= 0)
                _agents = _agents.SetItem(index, _agents[index] with { Status = status });
        }
    }

    /// <summary>Records a decision on a pending confirmation. A confirmation is decided once.</summary>
    private void Decide(string confirmationId, string decision)
    {
        lock (_gate)
        {
            var index = IndexWhere(_confirmations, c => c.Id == confirmationId);
            if (index < 0)
                return;

            var confirmation = _confirmations[index];
            if (confirmation.Status != ConfirmationStatus.Pending)
                throw new ConflictException($"Confirmation '{confirmationId}' was already {confirmation.Status}.");

            _confirmations = _confirmations.SetItem(index, confirmation with { Status = decision, ResolvedAt = _time.GetUtcNow() });
        }
    }

    private static int IndexWhere<T>(ImmutableArray<T> items, Func<T, bool> match)
    {
        for (var i = 0; i < items.Length; i++)
        {
            if (match(items[i]))
                return i;
        }

        return -1;
    }

    private static List<ForgeAgent> SeedAgents(DateTimeOffset now) =>
    [
        new ForgeAgent
        {
            Slug = "arf-command",
            Name = "ARF Command Agent",
            Type = AgentType.Operator,
            Owner = "Platform Operations Lead",
            Status = AgentStatus.Enabled,
            Schedule = "on-demand",
            LastRunAt = now.AddMinutes(-35),
            RecentFailures24h = 0,
            AllowedTools = ["cell_list", "cell_get", "cell_health", "customer_list", "dr_status", "plugin_health"],
            OpenBrainReadNamespaces = ["forge/architecture", "forge/runbook", "forge/dart"],
            OpenBrainWriteNamespaces = ["forge/runbook"],
            RateLimitEnvelope = "10 concurrent · 300 calls/hr · 30 captures/hr",
            DataClassificationCeiling = "Internal",
            ModelSku = "gpt-4o",
        },
        new ForgeAgent
        {
            Slug = "customer-success",
            Name = "Customer Success Agent",
            Type = AgentType.Operator,
            Owner = "Customer Success Director",
            Status = AgentStatus.Enabled,
            Schedule = "on-demand",
            LastRunAt = now.AddHours(-2),
            RecentFailures24h = 0,
            AllowedTools = ["customer_list", "customer_get", "dr_confidence", "cost_report"],
            OpenBrainReadNamespaces = ["forge/drills", "forge/cost"],
            OpenBrainWriteNamespaces = [],
            RateLimitEnvelope = "5 concurrent · 120 calls/hr · 0 captures/hr",
            DataClassificationCeiling = "Internal",
            ModelSku = "gpt-4o-mini",
        },
        new ForgeAgent
        {
            Slug = "dart-cert",
            Name = "DART/CERT Incident Agent",
            Type = AgentType.Operator,
            Owner = "DART Duty Officer rotation",
            Status = AgentStatus.Enabled,
            Schedule = "on-demand",
            LastRunAt = now.AddDays(-1),
            RecentFailures24h = 1,
            AllowedTools = ["plugin_health", "plugin_audit", "plugin_restart", "recovery_status"],
            OpenBrainReadNamespaces = ["forge/dart", "forge/drills", "forge/runbook"],
            OpenBrainWriteNamespaces = ["forge/dart", "forge/runbook"],
            RateLimitEnvelope = "3 concurrent · 500 calls/hr · 100 captures/hr",
            DataClassificationCeiling = "Internal",
            ModelSku = "gpt-4o",
        },
        new ForgeAgent
        {
            Slug = "nightly-sweeper",
            Name = "Nightly Sweeper Agent",
            Type = AgentType.Autonomous,
            Owner = "Platform Security Lead",
            Status = AgentStatus.Enabled,
            Schedule = "0 2 * * * (02:00 UTC daily)",
            LastRunAt = now.AddHours(-8),
            RecentFailures24h = 0,
            AllowedTools = ["platform_health", "cell_list", "cell_health", "infra_discover", "drift_cross_cell"],
            OpenBrainReadNamespaces = ["forge/sweeper", "forge/architecture"],
            OpenBrainWriteNamespaces = ["forge/sweeper"],
            RateLimitEnvelope = "1 concurrent · 2000 calls/hr · 500 captures/hr",
            DataClassificationCeiling = "Internal",
            ModelSku = "gpt-4o",
        },
        new ForgeAgent
        {
            Slug = "drift-sentinel",
            Name = "Drift Sentinel Agent",
            Type = AgentType.Autonomous,
            Owner = "Platform Operations Lead",
            Status = AgentStatus.Enabled,
            Schedule = "0 */4 * * * (every 4h)",
            LastRunAt = now.AddHours(-3),
            RecentFailures24h = 2,
            AllowedTools = ["infra_discover", "manifest_get", "manifest_diff", "drift_cross_cell"],
            OpenBrainReadNamespaces = ["forge/sweeper", "forge/architecture"],
            OpenBrainWriteNamespaces = ["forge/sweeper"],
            RateLimitEnvelope = "1 concurrent · 200 calls/hr · 20 captures/hr",
            DataClassificationCeiling = "Internal",
            ModelSku = "gpt-4o-mini",
        },
        new ForgeAgent
        {
            Slug = "dr-drill-scheduler",
            Name = "DR Drill Scheduler Agent",
            Type = AgentType.Autonomous,
            Owner = "DR Program Manager",
            Status = AgentStatus.Disabled,
            Schedule = "0 6 * * MON (Mondays 06:00 UTC)",
            LastRunAt = now.AddDays(-7),
            RecentFailures24h = 0,
            AllowedTools = ["customer_list", "dr_history", "dr_confidence", "cell_list", "dr_schedule"],
            OpenBrainReadNamespaces = ["forge/drills", "forge/runbook"],
            OpenBrainWriteNamespaces = ["forge/drills"],
            RateLimitEnvelope = "1 concurrent · 100 calls/hr · 20 captures/hr",
            DataClassificationCeiling = "Internal",
            ModelSku = "gpt-4o-mini",
        },
        new ForgeAgent
        {
            Slug = "plugin-health-janitor",
            Name = "Plugin Health Janitor",
            Type = AgentType.Autonomous,
            Owner = "Plugin Governance Lead",
            Status = AgentStatus.KillSwitched,
            Schedule = "event-triggered (plugin-degraded)",
            LastRunAt = now.AddDays(-2),
            RecentFailures24h = 0,
            AllowedTools = ["plugin_health", "plugin_audit", "plugin_restart"],
            OpenBrainReadNamespaces = ["forge/plugins", "forge/runbook"],
            OpenBrainWriteNamespaces = ["forge/plugins"],
            RateLimitEnvelope = "2 concurrent · 60 calls/hr · 30 captures/hr",
            DataClassificationCeiling = "Internal",
            ModelSku = "gpt-4o-mini",
        },
    ];

    private static List<AgentConfirmation> SeedConfirmations(DateTimeOffset now) =>
    [
        new AgentConfirmation
        {
            Id = "conf-001",
            AgentSlug = "drift-sentinel",
            Action = "plugin_restart",
            ImpactSummary = "Restart litware-adapter on CELL-042 after 30min degraded state",
            Status = ConfirmationStatus.Pending,
            CreatedAt = now.AddHours(-6),
        },
        new AgentConfirmation
        {
            Id = "conf-002",
            AgentSlug = "dr-drill-scheduler",
            Action = "dr_schedule",
            ImpactSummary = "Schedule DR drill for customer ACME on Monday 06:00 UTC — confidence trending down",
            Status = ConfirmationStatus.Pending,
            CreatedAt = now.AddHours(-2),
        },
    ];

    private static List<AgentAuditEntry> SeedAuditEntries(DateTimeOffset now)
    {
        var entries = new List<AgentAuditEntry>();

        var agents = new[] { "agent/arf-command", "agent/nightly-sweeper", "agent/drift-sentinel", "agent/dart-cert", "agent/plugin-health-janitor" };
        var actions = new[] { "cell_list", "cell_health", "plugin_health", "dr_status", "infra_discover", "search_thoughts", "capture_thought", "plugin_restart" };
        var severities = new[] { EventSeverity.Info, EventSeverity.Info, EventSeverity.Info, EventSeverity.Warning, EventSeverity.Info, EventSeverity.Info, EventSeverity.Info, EventSeverity.Warning };

        for (var i = 0; i < 50; i++)
        {
            entries.Add(new AgentAuditEntry
            {
                Id = $"audit-{i:D3}",
                Actor = agents[i % agents.Length],
                Action = actions[i % actions.Length],
                Severity = severities[i % severities.Length],
                Target = i % 3 == 0 ? "cell-042" : i % 3 == 1 ? "cell-017" : null,
                Details = $"Executed {actions[i % actions.Length]} during routine operation",
                Timestamp = now.AddMinutes(-i * 15),
            });
        }

        return entries;
    }
}
