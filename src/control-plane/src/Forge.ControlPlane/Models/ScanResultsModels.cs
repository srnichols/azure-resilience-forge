using System.Collections.Immutable;
using System.Text.Json.Serialization;

namespace Forge.ControlPlane.Models;

/// <summary>Sources of recorded drill results.</summary>
public static class ScanResultsSources
{
    public const string Demo = "demo";
    public const string Workspace = "workspace";
    public const string Unconfigured = "unconfigured";
}

[JsonConverter(typeof(JsonStringEnumConverter<ScanResultsState>))]
public enum ScanResultsState { NotRead, Ok, Unavailable, NotConfigured }

[JsonConverter(typeof(JsonStringEnumConverter<ScanResultsReason>))]
public enum ScanResultsReason
{
    [JsonStringEnumMemberName("access-denied")] AccessDenied,
    [JsonStringEnumMemberName("not-found")] NotFound,
    [JsonStringEnumMemberName("query-rejected")] QueryRejected,
    [JsonStringEnumMemberName("throttled")] Throttled,
    [JsonStringEnumMemberName("timeout")] Timeout,
    [JsonStringEnumMemberName("partial-result")] PartialResult,
    [JsonStringEnumMemberName("service-error")] ServiceError,
}

public sealed record ScanResultsQuery(string? CellId, int Limit);

public sealed record ScanResultsStatus(
    string Source, ScanResultsState State, DateTimeOffset? CheckedAt = null, ScanResultsReason? Reason = null);

/// <summary>Validated, bounded values retained from a recorded drill.</summary>
public sealed record RecordedDrill
{
    public required string ValidationId { get; init; }
    public required string CellId { get; init; }
    public required string CustomerId { get; init; }
    public DateTimeOffset TimeGenerated { get; init; }
    public required string OverallResult { get; init; }
    public int? RTOActualSeconds { get; init; }
    public int? RTOTargetSeconds { get; init; }
    public int? RPOActualSeconds { get; init; }
    public int? RPOTargetSeconds { get; init; }
    public bool RTOMet { get; init; }
    public bool RPOMet { get; init; }
    public int ConfidenceScore { get; init; }
    public int DataHealthScore { get; init; }
    public int InfraHealthScore { get; init; }
    public int RecoveryHealthScore { get; init; }
    public int SecurityHealthScore { get; init; }
    public int SmokeTestsTotal { get; init; }
    public int SmokeTestsPassed { get; init; }
    public CellType? CellType { get; init; }
    public ImmutableArray<RecordedScanModule>? ScanModules { get; init; }
}

/// <summary>Validated tokens and bounded coverage retained from one recorded scan module.</summary>
public sealed record RecordedScanModule
{
    public required string Id { get; init; }
    public required string Mode { get; init; }
    public bool Required { get; init; }
    public required string State { get; init; }
    public string? Reason { get; init; }
    public double Fraction { get; init; }
    public ScanFindingCounts FindingCounts { get; init; } = new(0, 0, 0, 0, 0);
}
