using System.Text.Json;
using System.Text.Json.Serialization;
using Forge.ControlPlane.Models;
using Path = System.IO.Path;

namespace Forge.ControlPlane.Services;

/// <summary>
/// The sample results of the demo source: invented drills, protected items and protection postures that no workspace recorded,
/// read from <c>Catalog/demo-results</c> once, when the first demo view asks for them. The control plane is their only source: no sync script writes
/// them. A sample drill carries a <c>recoverability-inventory</c> entry with the two posture counts, so the demo reads its CELL rows through the same
/// path as a workspace does; and each sample drill is a succeeded drill that <see cref="DemoScenarios"/> seeds, on the same CELL and customer, so the
/// demo tells one story. Only a host that runs as a demo may use them, and nothing here falls back from a workspace: the caller decides the source.
/// </summary>
public sealed class DemoStageSamples
{
    private static readonly JsonSerializerOptions ReadOptions = new(JsonSerializerDefaults.Web) { UnmappedMemberHandling = JsonUnmappedMemberHandling.Disallow };

    private readonly Lazy<SampleSet> samples;

    /// <summary>Reads the samples that ship with the app, from <see cref="DefaultDirectory"/>.</summary>
    public DemoStageSamples()
        : this(DefaultDirectory)
    {
    }

    internal DemoStageSamples(string directory)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(directory);
        samples = new Lazy<SampleSet>(() => SampleSet.Read(directory));
    }

    /// <summary>The folder the samples are delivered to beside the app: <c>Catalog/demo-results</c> next to the assembly, in the build output and in the publish output.</summary>
    public static string DefaultDirectory { get; } = Path.Combine(AppContext.BaseDirectory, "Catalog", "demo-results");

    /// <summary>The sample drills as recorded drills that completed the number of days before <paramref name="now"/> that the sample says.</summary>
    /// <param name="now">The time the days are counted back from.</param>
    /// <exception cref="InvalidOperationException">A sample file is missing or is not valid.</exception>
    public IReadOnlyList<RecordedStageDrill> Drills(DateTimeOffset now) => [.. samples.Value.Drills.Select(drill => ToRecordedDrill(drill, now))];

    /// <summary>The sample protected items as rows of kind workload.</summary>
    /// <param name="now">The time the days are counted back from.</param>
    /// <exception cref="InvalidOperationException">A sample file is missing or is not valid.</exception>
    public IReadOnlyList<RecoverabilityRow> WorkloadRows(DateTimeOffset now) =>
        [.. samples.Value.Items.Select(item => new RecoverabilityRow
        {
            Id = item.Id,
            Kind = RecoverabilityKinds.Workload,
            Name = item.Name,
            CellId = item.CellId,
            CustomerId = item.CustomerId,
            State = item.State,
            LastProvenAt = item.LastProvenDaysAgo is { } days ? now.AddDays(-days) : null,
            LastDrillId = item.LastDrillId,
            DataSource = ScanResultsSources.Demo,
        })];

    /// <summary>The sample protection posture of a CELL, with the vaults and findings cut at their caps, or <see langword="null"/> when the demo has none for it.</summary>
    /// <param name="cellId">The CELL id.</param>
    /// <param name="now">The time the days are counted back from.</param>
    /// <exception cref="InvalidOperationException">A sample file is missing or is not valid.</exception>
    public ProtectionPostureView? Posture(string cellId, DateTimeOffset now) =>
        samples.Value.Postures.FirstOrDefault(posture => string.Equals(posture.CellId, cellId, StringComparison.Ordinal)) is { } sample
            ? ToPostureView(sample, now)
            : null;

    private static RecordedStageDrill ToRecordedDrill(SampleDrill sample, DateTimeOffset now) => new()
    {
        Drill = new RecordedDrill
        {
            ValidationId = sample.OperationId,
            CellId = sample.CellId,
            CustomerId = sample.CustomerId,
            OverallResult = sample.OverallResult,
            TimeGenerated = now.AddDays(-sample.CompletedDaysAgo),
            ConfidenceScore = sample.Score,
            RTOTargetSeconds = sample.Rto.TargetSeconds,
            RPOTargetSeconds = sample.Rpo.TargetSeconds,
        },
        Rto = ToRecordedMeasured(sample.Rto),
        Rpo = ToRecordedMeasured(sample.Rpo),
        ScoreVersion = sample.ScoreVersion,
        Modules = [.. sample.Modules.Select(ToRecordedModule)],
    };

    private static RecordedMeasured ToRecordedMeasured(SampleMeasured sample) => new()
    {
        Basis = sample.Basis,
        ValueSeconds = sample.ValueSeconds,
        TargetSeconds = sample.TargetSeconds,
        Verdict = sample.Verdict,
        Reason = sample.Reason,
        Source = sample.Source,
        Confidence = sample.Confidence,
        Bound = sample.Bound,
    };

    private static RecordedStageModule ToRecordedModule(SampleModule sample) => new()
    {
        Stage = sample.Stage,
        Id = sample.Id,
        Version = sample.Version,
        Mode = sample.Mode,
        Required = sample.Required,
        State = sample.State,
        Reason = sample.Reason,
        Fraction = sample.Fraction,
        FindingCounts = new ScanFindingCounts(sample.FindingCounts.Critical, sample.FindingCounts.High, sample.FindingCounts.Medium, sample.FindingCounts.Low, sample.FindingCounts.Info),
        PostureProtected = PostureCount(sample, PostureMeasurementNames.Protected),
        PostureNeverDrilled = PostureCount(sample, PostureMeasurementNames.NeverDrilled),
    };

    // A posture count is read from the recoverability inventory of stage protect alone, exactly where the reader of a workspace reads it.
    private static int? PostureCount(SampleModule sample, string name) =>
        PostureMeasurementNames.IsCarrier(sample.Stage, sample.Id)
            ? sample.Measurements?.FirstOrDefault(measurement => string.Equals(measurement.Name, name, StringComparison.Ordinal))?.Value
            : null;

    private static ProtectionPostureView ToPostureView(SamplePosture sample, DateTimeOffset now) => new()
    {
        CellId = sample.CellId,
        Scope = new PostureScope(sample.Scope.SubscriptionId, sample.Scope.SourceCellRg, sample.Scope.VaultIds is null ? null : [.. sample.Scope.VaultIds.Take(StageViewLimits.Vaults)]),
        CheckedAt = now.AddDays(-sample.CheckedDaysAgo),
        Baseline = new PostureBaselineView(sample.Baseline.Id, sample.Baseline.Version),
        Vaults = [.. sample.Vaults.Take(StageViewLimits.Vaults).Select(ToVaultView)],
        VaultsOmitted = Math.Max(0, sample.Vaults.Count - StageViewLimits.Vaults),
        Items = new PostureItemsView(sample.Items.Total, sample.Items.Protected, sample.Items.NeverDrilled, now.AddDays(-sample.Items.LastDrillDaysAgo)),
        Findings = [.. sample.Findings.Take(StageViewLimits.Findings).Select(finding => new PostureFindingView(finding.Id, finding.Severity, finding.Category, finding.Title))],
        FindingsOmitted = Math.Max(0, sample.Findings.Count - StageViewLimits.Findings),
        Gate = new PostureGateView(sample.Gate.Decision, sample.Gate.Reasons),
    };

    private static PostureVaultView ToVaultView(SampleVault sample) => new()
    {
        Id = sample.Id,
        Type = sample.Type,
        Redundancy = sample.Redundancy,
        Immutability = sample.Immutability,
        ResourceGuard = sample.ResourceGuard,
        SoftDelete = sample.SoftDelete,
        Cmk = sample.Cmk,
        PublicAccess = sample.PublicAccess,
        PrivateEndpoint = sample.PrivateEndpoint,
        CrossRegionRestore = sample.CrossRegionRestore,
        CrossSubscriptionRestore = sample.CrossSubscriptionRestore,
    };

    private sealed record SampleSet(IReadOnlyList<SampleDrill> Drills, IReadOnlyList<SampleItem> Items, IReadOnlyList<SamplePosture> Postures)
    {
        public static SampleSet Read(string directory) => new(
            Load<DrillFile>(directory, "stage-drills.json").Drills,
            Load<ItemFile>(directory, "protected-items.json").Items,
            Load<PostureFile>(directory, "protection-posture.json").Postures);

        private static T Load<T>(string directory, string name)
            where T : class
        {
            var file = Path.Combine(directory, name);
            try
            {
                return JsonSerializer.Deserialize<T>(File.ReadAllBytes(file), ReadOptions)
                    ?? throw new InvalidOperationException($"The demo sample '{name}' is empty.");
            }
            catch (Exception exception) when (exception is IOException or UnauthorizedAccessException or JsonException)
            {
                throw new InvalidOperationException($"The demo sample '{name}' can't be read.", exception);
            }
        }
    }

    private sealed record DrillFile(string Description, IReadOnlyList<SampleDrill> Drills);

    private sealed record SampleDrill(
        string OperationId, string CellId, string CustomerId, int CompletedDaysAgo, string OverallResult, int Score, string ScoreVersion,
        SampleMeasured Rto, SampleMeasured Rpo, IReadOnlyList<SampleModule> Modules);

    private sealed record SampleMeasured(string Basis, int? ValueSeconds, int? TargetSeconds, string Verdict, string? Reason, string Source, string Confidence, string Bound);

    private sealed record SampleModule(
        string Stage, string Id, string Version, string Mode, bool Required, string State, double Fraction, string? Reason, SampleCounts FindingCounts,
        IReadOnlyList<SampleMeasurement>? Measurements);

    private sealed record SampleCounts(int Critical, int High, int Medium, int Low, int Info);

    private sealed record SampleMeasurement(string Name, int Value);

    private sealed record ItemFile(string Description, IReadOnlyList<SampleItem> Items);

    private sealed record SampleItem(string Id, string Name, string CellId, string CustomerId, string State, int? LastProvenDaysAgo, string? LastDrillId);

    private sealed record PostureFile(string Description, IReadOnlyList<SamplePosture> Postures);

    private sealed record SamplePosture(
        string CellId, SampleScope Scope, int CheckedDaysAgo, SampleBaseline Baseline, IReadOnlyList<SampleVault> Vaults, SampleItems Items,
        IReadOnlyList<SampleFinding> Findings, SampleGate Gate);

    private sealed record SampleScope(string SubscriptionId, string? SourceCellRg, IReadOnlyList<string>? VaultIds);

    private sealed record SampleBaseline(string Id, string Version);

    private sealed record SampleVault(
        string Id, string Type, string? Redundancy, bool? Immutability, bool? ResourceGuard, bool? SoftDelete, bool? Cmk, bool? PublicAccess,
        bool? PrivateEndpoint, bool? CrossRegionRestore, bool? CrossSubscriptionRestore);

    private sealed record SampleItems(int? Total, int Protected, int NeverDrilled, int LastDrillDaysAgo);

    private sealed record SampleFinding(string Id, string Severity, string Category, string Title);

    private sealed record SampleGate(string Decision, IReadOnlyList<string> Reasons);
}
