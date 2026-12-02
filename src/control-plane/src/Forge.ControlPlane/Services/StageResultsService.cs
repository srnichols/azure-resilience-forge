using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// The results read model over the one results reader. The source is the reader's: a workspace is read through
/// <see cref="IScanResultsReader.ListStageDrillsAsync"/> and <see cref="IScanResultsReader.GetStageDrillAsync"/>, the demo serves
/// <see cref="DemoStageSamples"/> without touching the reader, and any other source has no results. The service never catches what the reader throws,
/// so a workspace outage reaches the caller as the <see cref="DependencyUnavailableException"/> that it is, and it never reads a score input: the
/// score, the RTO and the RPO of a view are the recorded ones.
/// </summary>
public sealed class StageResultsService : IStageResultsService
{
    private const int MaxRowsCap = 100;

    private readonly IScanResultsReader reader;
    private readonly ScanResultsOptions options;
    private readonly DemoStageSamples samples;
    private readonly TimeProvider clock;

    /// <summary>Creates the service over the results reader.</summary>
    /// <param name="reader">The one results reader; its <see cref="IScanResultsReader.Source"/> is the source of every answer.</param>
    /// <param name="options">The options of the results feed, for the row limit of a read.</param>
    /// <param name="samples">The sample results of the demo, read only when the source is the demo.</param>
    /// <param name="clock">The clock the sample days are counted back from.</param>
    public StageResultsService(IScanResultsReader reader, ScanResultsOptions options, DemoStageSamples samples, TimeProvider clock)
    {
        ArgumentNullException.ThrowIfNull(reader);
        ArgumentNullException.ThrowIfNull(options);
        ArgumentNullException.ThrowIfNull(samples);
        ArgumentNullException.ThrowIfNull(clock);
        this.reader = reader;
        this.options = options;
        this.samples = samples;
        this.clock = clock;
    }

    /// <inheritdoc />
    public string Source => reader.Source;

    /// <inheritdoc />
    public async Task<StageResultsPage<RecoverabilityRow>> ListRecoverabilityAsync(string? customerId = null, string? state = null, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        var customer = string.IsNullOrWhiteSpace(customerId) ? null : RequireId(customerId, nameof(customerId));
        var wantedState = string.IsNullOrWhiteSpace(state) ? null : RecoverabilityStates.Normalize(state, nameof(state));
        var filter = new RowFilter(customer, wantedState);
        var source = Source;
        switch (source)
        {
            case ScanResultsSources.Demo:
                return Page(DemoRows(), filter, hasMore: false, source);
            case ScanResultsSources.Workspace:
                var limit = Limit();
                var drills = await reader.ListStageDrillsAsync(new ScanResultsQuery(null, limit), ct);
                return Page(StageResultsMapper.ToCellRows(drills, source), filter, drills.Count >= limit, source);
            default:
                return new StageResultsPage<RecoverabilityRow>([], false, StageResultsMessages.Unconfigured, source);
        }
    }

    /// <inheritdoc />
    public async Task<RunEvidence?> GetRunEvidenceAsync(string operationId, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        RequireId(operationId, nameof(operationId));
        var source = Source;
        switch (source)
        {
            case ScanResultsSources.Demo:
                return samples.Drills(clock.GetUtcNow()).FirstOrDefault(drill => string.Equals(drill.Drill.ValidationId, operationId, StringComparison.Ordinal)) is { } sample
                    ? StageResultsMapper.ToRunEvidence(sample, source)
                    : null;
            case ScanResultsSources.Workspace:
                return await reader.GetStageDrillAsync(operationId, ct) is { } recorded ? StageResultsMapper.ToRunEvidence(recorded, source) : null;
            default:
                return null;
        }
    }

    /// <inheritdoc />
    public async Task<ProtectionPostureResult> GetProtectionPostureAsync(string cellId, CancellationToken ct = default)
    {
        ct.ThrowIfCancellationRequested();
        RequireId(cellId, nameof(cellId));
        var source = Source;
        switch (source)
        {
            case ScanResultsSources.Demo:
                return samples.Posture(cellId, clock.GetUtcNow()) is { } sample
                    ? new ProtectionPostureResult(sample, null, source)
                    : new ProtectionPostureResult(null, StageResultsMessages.NoSamplePosture, source);
            case ScanResultsSources.Workspace:
                var drills = await reader.ListStageDrillsAsync(new ScanResultsQuery(cellId, Limit()), ct);
                var latest = drills.Where(drill => string.Equals(drill.Drill.CellId, cellId, StringComparison.Ordinal)).MaxBy(drill => drill.Drill.TimeGenerated);
                if (latest is null)
                {
                    return new ProtectionPostureResult(null, StageResultsMessages.NoDrillForCell, source);
                }

                return StageResultsMapper.ToCountsOnlyPosture(latest) is { } posture
                    ? new ProtectionPostureResult(posture, null, source)
                    : new ProtectionPostureResult(null, StageResultsMessages.NoPostureMeasurement, source);
            default:
                return new ProtectionPostureResult(null, StageResultsMessages.Unconfigured, source);
        }
    }

    // The sample rows: the CELLs of the sample drills, read through the path of a workspace, and the sample workloads.
    private IReadOnlyList<RecoverabilityRow> DemoRows()
    {
        var now = clock.GetUtcNow();
        return [.. StageResultsMapper.ToCellRows(samples.Drills(now), ScanResultsSources.Demo).Concat(samples.WorkloadRows(now)).OrderBy(row => row.Id, StringComparer.Ordinal)];
    }

    // The filters of the list: a customer and a state, each null for any.
    private readonly record struct RowFilter(string? CustomerId, string? State);

    // The rows that the filters keep, with what to say when there are none: that nothing was recorded, or that the filters leave nothing.
    private static StageResultsPage<RecoverabilityRow> Page(IReadOnlyList<RecoverabilityRow> rows, RowFilter filter, bool hasMore, string source)
    {
        var kept = rows
            .Where(row => filter.CustomerId is null || string.Equals(row.CustomerId, filter.CustomerId, StringComparison.Ordinal))
            .Where(row => filter.State is null || string.Equals(row.State, filter.State, StringComparison.Ordinal))
            .ToList();
        var message = kept.Count > 0 ? null : rows.Count == 0 ? StageResultsMessages.NoRecordedDrills : StageResultsMessages.NoRowsMatch;
        return new StageResultsPage<RecoverabilityRow>(kept, hasMore, message, source);
    }

    // The limit the reader's builder applies to a plan: the rows of the option, between 1 and 100.
    private int Limit() => Math.Clamp(options.MaxRows, 1, MaxRowsCap);

    private static string RequireId(string id, string paramName) =>
        ScanResultsQueryBuilder.IsValidId(id)
            ? id
            : throw new ArgumentException("The identifier must contain only permitted characters and be 1 to 128 characters long.", paramName);
}
