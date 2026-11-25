using System.Collections.Immutable;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// In-memory implementation of <see cref="IMemoryExplorerService"/> for local development.
/// Provides seed data matching the OpenBrain memory taxonomy only when
/// <c>seedSampleData</c> is true (demo mode); on any other host the explorer starts empty, because sample thoughts
/// must not read as recorded memory.
/// Production implementation would delegate to the GraphQL-generated client calling memory_* MCP tools.
/// </summary>
public class MemoryExplorerViewService : IMemoryExplorerService
{
    private readonly TimeProvider _time;
    private readonly MemoryNamespaceSummary[] _namespaces;
    private readonly MemoryThought[] _thoughts;
    // An immutable array, replaced whole, so a release or delete never changes the list a page is rendering.
    private ImmutableArray<QuarantinedThought> _quarantine;

    public MemoryExplorerViewService(TimeProvider timeProvider, bool seedSampleData = false)
    {
        _time = timeProvider;
        var now = timeProvider.GetUtcNow();
        _namespaces = seedSampleData ? SeedNamespaces(now) : [];
        _thoughts = seedSampleData ? SeedThoughts(now) : [];
        _quarantine = seedSampleData ? [.. SeedQuarantine(now)] : ImmutableArray<QuarantinedThought>.Empty;
    }

    private static MemoryNamespaceSummary[] SeedNamespaces(DateTimeOffset now) =>
    [
        new() { Namespace = "forge/dart", CaptureCount = 23, LastWriteAt = now.AddHours(-4) },
        new() { Namespace = "forge/plugins", CaptureCount = 47, LastWriteAt = now.AddHours(-1) },
        new() { Namespace = "forge/drills", CaptureCount = 18, LastWriteAt = now.AddDays(-2) },
        new() { Namespace = "forge/sweeper", CaptureCount = 31, LastWriteAt = now.AddHours(-12) },
        new() { Namespace = "forge/runbook", CaptureCount = 9, LastWriteAt = now.AddDays(-5) },
        new() { Namespace = "forge/architecture", CaptureCount = 14, LastWriteAt = now.AddDays(-1) },
        new() { Namespace = "forge/cost", CaptureCount = 7, LastWriteAt = now.AddDays(-3) },
    ];

    private static MemoryThought[] SeedThoughts(DateTimeOffset now) =>
    [
        new()
        {
            Id = "th-001",
            Namespace = "forge/plugins",
            Content = "Litware adapter 3.x on recovery-twin-persistent hits an auth timeout roughly an hour after a SAS-policy rotation. The adapter's long-lived SAS cache holds the pre-rotation key until the next full drain. Workaround: restart after draining the recovery queue.",
            Topics = ["partner:litware", "adapter-version:3.x", "cell-type:recovery-twin-persistent", "symptom:auth-timeout", "workaround:restart-after-drain"],
            Source = "agent/plugin-health-janitor",
            CreatedBy = "forge/plugins/janitor",
            CreatedAt = now.AddDays(-3),
        },
        new()
        {
            Id = "th-002",
            Namespace = "forge/dart",
            Content = "Tier-gold customer with retention >365 days and public blob tier experienced manifest drift during off-hours. Root cause: backup policy update propagated to primary but not paired secondary CELL. Shadow Identity sync lag was 12 minutes vs expected 5.",
            Topics = ["symptom:drift", "cell-type:recovery-twin-persistent", "tier:gold", "region-class:primary"],
            Source = "agent/dart-cert",
            CreatedBy = "forge/dart/incident-agent",
            CreatedAt = now.AddDays(-7),
        },
        new()
        {
            Id = "th-003",
            Namespace = "forge/drills",
            Content = "DR drill on silver-tier ephemeral CELL showed 12% confidence drop compared to previous run. Root cause: new container image for Wingtip adapter had higher cold-start latency, pushing RTO past the silver threshold (1h).",
            Topics = ["tier:silver", "cell-type:recovery-twin-ephemeral", "drill-mode:ephemeral", "partner:wingtip", "symptom:slow-restore"],
            Source = "agent/drill-retrospective",
            CreatedBy = "forge/drills/retro",
            CreatedAt = now.AddDays(-2),
        },
        new()
        {
            Id = "th-004",
            Namespace = "forge/sweeper",
            Content = "WAF sweep found 3 storage accounts without lifecycle policies in the hub connectivity subscription. All were legacy log sinks created before the landing-zone baseline was enforced. Remediation: applied 30d cool + 365d delete policy.",
            Topics = ["framework:waf", "severity:medium", "workaround:retry-with-backoff"],
            Source = "agent/azure-sweeper",
            CreatedBy = "forge/sweeper/nightly",
            CreatedAt = now.AddHours(-12),
        },
        new()
        {
            Id = "th-005",
            Namespace = "forge/architecture",
            Content = "The capability manifest is the source of truth for agent tool bindings. CI checks Bicep references against the manifest instead of keeping per-agent JSON configuration files.",
            Topics = ["domain:agents", "contract:capability-manifest"],
            Source = "agent/adr-companion",
            CreatedBy = "forge/architecture/companion",
            CreatedAt = now.AddDays(-1),
        },
        new()
        {
            Id = "th-006",
            Namespace = "forge/plugins",
            Content = "Tailspin adapter 2.x scan stage times out on large blob containers (>50TB). The adapter lists all blobs before filtering. Workaround: pre-filter using storage inventory reports. Partner ticket filed for server-side filtering in 3.0.",
            Topics = ["partner:tailspin", "adapter-version:2.x", "stage:scan", "symptom:auth-timeout", "workload:blob"],
            Source = "agent/plugin-reviewer",
            CreatedBy = "forge/plugins/reviewer",
            CreatedAt = now.AddDays(-5),
        },
        new()
        {
            Id = "th-007",
            Namespace = "forge/cost",
            Content = "Unexpected ACR cost spike in a paired region. Plugin image replication was set to all regions instead of the approved paired regions. The replication scope was narrowed to the regional policy.",
            Topics = ["service:acr", "shape:spike", "region-class:paired"],
            Source = "agent/cost-anomaly",
            CreatedBy = "forge/cost/anomaly-detector",
            CreatedAt = now.AddDays(-3),
        },
    ];

    private static List<QuarantinedThought> SeedQuarantine(DateTimeOffset now) =>
    [
        new()
        {
            Id = "qt-001",
            OriginalNamespace = "forge/dart",
            Content = "Customer acme-corp had a manifest drift at 02:14 UTC on subscription sub-acme-prod-eastus",
            Topics = ["symptom:drift", "cell-type:recovery-twin-persistent"],
            ViolatedRule = "Customer name detected (prohibited: customer identifiers)",
            Source = "agent/dart-cert",
            CreatedBy = "forge/dart/incident-agent",
            ProposedRedaction = "Customer with retention-heavy profile had a manifest drift during off-hours",
            QuarantinedAt = now.AddDays(-1),
            OriginalCreatedAt = now.AddDays(-2),
        },
        new()
        {
            Id = "qt-002",
            OriginalNamespace = "forge/plugins",
            Content = "Plugin on CELL cell-042-eastus-prod failed with connection string Data Source=10.0.5.42;...",
            Topics = ["partner:litware"],
            ViolatedRule = "Connection string / IP address detected; missing required topic 'adapter-version:*'",
            Source = "agent/plugin-health-janitor",
            CreatedBy = "forge/plugins/janitor",
            ProposedRedaction = "Plugin on recovery-twin CELL failed with connection timeout to data-plane endpoint",
            QuarantinedAt = now.AddHours(-6),
            OriginalCreatedAt = now.AddDays(-1),
        },
    ];

    private static readonly string[] TopicPrefixes =
    [
        "partner:", "adapter-version:", "cell-type:", "workload:", "region-class:",
        "tier:", "drill-mode:", "stage:", "symptom:", "severity:", "framework:",
        "procedure:", "service:", "shape:", "adr:", "spec:", "workaround:",
    ];

    public Task<IEnumerable<MemoryNamespaceSummary>> ListNamespacesAsync(CancellationToken ct = default)
        => Task.FromResult<IEnumerable<MemoryNamespaceSummary>>(_namespaces);

    public Task<IEnumerable<MemoryThought>> SearchAsync(
        string? ns = null,
        IReadOnlyList<string>? topics = null,
        string? query = null,
        int limit = 25,
        CancellationToken ct = default)
    {
        IEnumerable<MemoryThought> results = _thoughts;

        if (!string.IsNullOrWhiteSpace(ns))
            results = results.Where(t => t.Namespace == ns);

        if (topics is { Count: > 0 })
            results = results.Where(t => topics.All(tp => t.Topics.Any(tt => tt.StartsWith(tp.Split(':')[0] + ":", StringComparison.Ordinal) || tt == tp)));

        if (!string.IsNullOrWhiteSpace(query))
            results = results.Where(t => t.Content.Contains(query, StringComparison.OrdinalIgnoreCase));

        return Task.FromResult(results.Take(limit));
    }

    public Task<MemoryThought?> GetThoughtAsync(string id, CancellationToken ct = default)
        => Task.FromResult(_thoughts.FirstOrDefault(t => t.Id == id));

    public Task<IReadOnlyList<string>> GetTopicPrefixesAsync(CancellationToken ct = default)
        => Task.FromResult<IReadOnlyList<string>>(TopicPrefixes);

    public Task<IEnumerable<QuarantinedThought>> ListQuarantineAsync(CancellationToken ct = default)
        => Task.FromResult<IEnumerable<QuarantinedThought>>(_quarantine.ToArray());

    public Task ReleaseQuarantinedAsync(string id, string? redactedContent = null, CancellationToken ct = default)
    {
        RemoveFromQuarantine(id);
        return Task.CompletedTask;
    }

    public Task DeleteQuarantinedAsync(string id, string reason, CancellationToken ct = default)
    {
        RemoveFromQuarantine(id);
        return Task.CompletedTask;
    }

    public Task SendToQuarantineAsync(string thoughtId, string reason, CancellationToken ct = default)
        => Task.CompletedTask;

    public Task<(int Count, TimeSpan? OldestAge)> GetQuarantineBacklogAsync(CancellationToken ct = default)
    {
        var quarantine = _quarantine;
        var oldest = quarantine.MinBy(q => q.QuarantinedAt);
        var age = oldest is not null ? _time.GetUtcNow() - oldest.QuarantinedAt : (TimeSpan?)null;
        return Task.FromResult((quarantine.Length, age));
    }

    private void RemoveFromQuarantine(string id) =>
        ImmutableInterlocked.Update(ref _quarantine, quarantine => quarantine.RemoveAll(q => q.Id == id));
}
