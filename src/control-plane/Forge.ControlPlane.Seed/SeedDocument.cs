using System.Text.Json.Serialization;

namespace Forge.ControlPlane.Seed;

/// <summary>
/// Schema v1.0 for the dev seed file. Each developer can maintain a personal
/// seed file (dev-seed.{name}.json) while the committed example provides the
/// canonical field reference.
/// </summary>
public sealed record SeedDocument
{
    [JsonPropertyName("schemaVersion")]
    public required string SchemaVersion { get; init; }

    [JsonPropertyName("generatedAt")]
    public DateTimeOffset GeneratedAt { get; init; } = DateTimeOffset.UtcNow;

    [JsonPropertyName("developer")]
    public required string Developer { get; init; }

    [JsonPropertyName("environment")]
    public required string Environment { get; init; }

    [JsonPropertyName("customers")]
    public IReadOnlyList<SeedCustomer> Customers { get; init; } = [];

    [JsonPropertyName("cells")]
    public IReadOnlyList<SeedCell> Cells { get; init; } = [];

    [JsonPropertyName("agents")]
    public IReadOnlyList<SeedAgent> Agents { get; init; } = [];

    [JsonPropertyName("manifests")]
    public IReadOnlyList<SeedManifest> Manifests { get; init; } = [];

    [JsonPropertyName("drReports")]
    public IReadOnlyList<SeedDrReport> DrReports { get; init; } = [];

    [JsonPropertyName("pluginRegistrations")]
    public IReadOnlyList<SeedPluginRegistration> PluginRegistrations { get; init; } = [];

    [JsonPropertyName("memoryEntries")]
    public IReadOnlyList<SeedMemoryEntry> MemoryEntries { get; init; } = [];
}

public sealed record SeedCustomer
{
    [JsonPropertyName("id")] public required string Id { get; init; }
    [JsonPropertyName("name")] public required string Name { get; init; }
    [JsonPropertyName("tier")] public required string Tier { get; init; }
    [JsonPropertyName("contactEmail")] public string? ContactEmail { get; init; }
    [JsonPropertyName("ownerUpn")] public string? OwnerUpn { get; init; }
    [JsonPropertyName("dataResidency")] public required string DataResidency { get; init; }
    [JsonPropertyName("deploymentModel")] public required string DeploymentModel { get; init; }
    [JsonPropertyName("createdAt")] public DateTimeOffset CreatedAt { get; init; }
    [JsonPropertyName("onboardedAt")] public DateTimeOffset? OnboardedAt { get; init; }
}

public sealed record SeedCell
{
    [JsonPropertyName("id")] public required string Id { get; init; }
    [JsonPropertyName("customerId")] public required string CustomerId { get; init; }
    [JsonPropertyName("region")] public required string Region { get; init; }
    [JsonPropertyName("type")] public required string Type { get; init; }
    [JsonPropertyName("status")] public required string Status { get; init; }
    [JsonPropertyName("size")] public required string Size { get; init; }
    [JsonPropertyName("pairedCellId")] public string? PairedCellId { get; init; }
    [JsonPropertyName("pairedRegion")] public string? PairedRegion { get; init; }
    [JsonPropertyName("partnerName")] public string? PartnerName { get; init; }
    [JsonPropertyName("createdAt")] public DateTimeOffset CreatedAt { get; init; }
}

public sealed record SeedAgent
{
    [JsonPropertyName("slug")] public required string Slug { get; init; }
    [JsonPropertyName("name")] public required string Name { get; init; }
    [JsonPropertyName("type")] public int Type { get; init; }
    [JsonPropertyName("owner")] public required string Owner { get; init; }
    [JsonPropertyName("status")] public required string Status { get; init; }
    [JsonPropertyName("schedule")] public string? Schedule { get; init; }
    [JsonPropertyName("allowedTools")] public IReadOnlyList<string> AllowedTools { get; init; } = [];
    [JsonPropertyName("openBrainReadNamespaces")] public IReadOnlyList<string> OpenBrainReadNamespaces { get; init; } = [];
    [JsonPropertyName("openBrainWriteNamespaces")] public IReadOnlyList<string> OpenBrainWriteNamespaces { get; init; } = [];
}

public sealed record SeedManifest
{
    [JsonPropertyName("id")] public required string Id { get; init; }
    [JsonPropertyName("customerId")] public required string CustomerId { get; init; }
    [JsonPropertyName("name")] public required string Name { get; init; }
    [JsonPropertyName("version")] public required string Version { get; init; }
    [JsonPropertyName("templateType")] public required string TemplateType { get; init; }
    [JsonPropertyName("isValid")] public bool IsValid { get; init; }
    [JsonPropertyName("createdAt")] public DateTimeOffset CreatedAt { get; init; }
}

public sealed record SeedDrReport
{
    [JsonPropertyName("id")] public required string Id { get; init; }
    [JsonPropertyName("cellId")] public required string CellId { get; init; }
    [JsonPropertyName("customerId")] public required string CustomerId { get; init; }
    [JsonPropertyName("operationType")] public required string OperationType { get; init; }
    [JsonPropertyName("status")] public required string Status { get; init; }
    [JsonPropertyName("startedAt")] public DateTimeOffset StartedAt { get; init; }
    [JsonPropertyName("completedAt")] public DateTimeOffset? CompletedAt { get; init; }
    [JsonPropertyName("durationMs")] public long? DurationMs { get; init; }
    [JsonPropertyName("confidenceResult")] public SeedConfidenceResult? ConfidenceResult { get; init; }
}

public sealed record SeedConfidenceResult
{
    [JsonPropertyName("operationId")] public required string OperationId { get; init; }
    [JsonPropertyName("confidenceScore")] public double ConfidenceScore { get; init; }
    [JsonPropertyName("rtoAchievedMinutes")] public double RtoAchievedMinutes { get; init; }
    [JsonPropertyName("rpoAchievedMinutes")] public double RpoAchievedMinutes { get; init; }
    [JsonPropertyName("applicationsTested")] public int ApplicationsTested { get; init; }
    [JsonPropertyName("applicationsPassed")] public int ApplicationsPassed { get; init; }
    [JsonPropertyName("assessedAt")] public DateTimeOffset AssessedAt { get; init; }
    [JsonPropertyName("findings")] public IReadOnlyList<string> Findings { get; init; } = [];
}

public sealed record SeedPluginRegistration
{
    [JsonPropertyName("id")] public required string Id { get; init; }
    [JsonPropertyName("cellId")] public required string CellId { get; init; }
    [JsonPropertyName("partnerName")] public required string PartnerName { get; init; }
    [JsonPropertyName("stage")] public required string Stage { get; init; }
    [JsonPropertyName("status")] public required string Status { get; init; }
    [JsonPropertyName("consecutiveFailures")] public int ConsecutiveFailures { get; init; }
    [JsonPropertyName("deployedAt")] public DateTimeOffset DeployedAt { get; init; }
}

public sealed record SeedMemoryEntry
{
    [JsonPropertyName("id")] public required string Id { get; init; }
    [JsonPropertyName("namespace")] public required string Namespace { get; init; }
    [JsonPropertyName("content")] public required string Content { get; init; }
    [JsonPropertyName("topics")] public IReadOnlyList<string> Topics { get; init; } = [];
    [JsonPropertyName("source")] public string? Source { get; init; }
    [JsonPropertyName("createdBy")] public string? CreatedBy { get; init; }
    [JsonPropertyName("createdAt")] public DateTimeOffset CreatedAt { get; init; }
}
