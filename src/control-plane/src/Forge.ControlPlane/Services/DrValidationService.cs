using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using Forge.ControlPlane.Models;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;

namespace Forge.ControlPlane.Services;

/// <summary>
/// DR validation drills: runs a drill (the in-memory version completes it at once, with simulated timings),
/// computes the DR Confidence Score, and schedules recurring drills.
/// </summary>
/// <remarks>
/// A simulated drill is only honest in demo mode. Anywhere else a drill started or scheduled here would report a
/// score nobody measured, and a recovery product must not offer that as assurance, so without
/// <c>simulateDrills</c> <see cref="TriggerAsync"/> and <see cref="ScheduleAsync"/> refuse. The default is off: a
/// service built without the flag can't fabricate a result.
/// </remarks>
public sealed partial class DrValidationService : IDrValidationService
{
    /// <summary>The refusal outside demo mode (a <see cref="BusinessRuleException"/>, so MCP reports <c>BUSINESS_RULE</c>).</summary>
    public const string SimulationRefusal =
        "Drills can't be started or scheduled from the control plane outside demo mode: it only simulates them, "
        + "and a result nobody measured must not stand for one. Run the drill pipeline instead.";

    private readonly ConcurrentDictionary<string, Operation> _operations = new();
    private readonly ICellService _cellService;
    private readonly TimeProvider _time;
    private readonly bool _simulateDrills;
    private readonly IOptions<ForgeOptions>? _options;
    private readonly IScoreInputSource _scoreInputSource;
    private readonly IScanResultsReader? _scanResultsReader;
    private readonly IScanCatalogService? _scanCatalogService;
    private readonly ILogger<DrValidationService> _logger;

    /// <param name="cellService">The CELLs a drill runs against.</param>
    /// <param name="timeProvider">The clock of every drill.</param>
    /// <param name="simulateDrills">Whether this host is a demo, the only place that may simulate a drill.</param>
    /// <param name="options">
    /// The settings; <c>Forge:Scoring:Engine</c> picks the formula that scores an operation that carries no stored result.
    /// Without it the interim formula scores, as before.
    /// </param>
    /// <param name="scoreInputSource">The input of ScoreV2 for a simulated operation; the simulated source when none is given.</param>
    /// <param name="scanResultsReader">The optional reader of drills recorded by the pipeline.</param>
    /// <param name="scanCatalogService">The optional catalog whose defaults fill the recorded coverage read model.</param>
    /// <param name="logger">The optional logger for bounded recorded-read counts.</param>
    public DrValidationService(
        ICellService cellService,
        TimeProvider timeProvider,
        bool simulateDrills = false,
        IOptions<ForgeOptions>? options = null,
        IScoreInputSource? scoreInputSource = null,
        IScanResultsReader? scanResultsReader = null,
        IScanCatalogService? scanCatalogService = null,
        ILogger<DrValidationService>? logger = null)
    {
        _cellService = cellService;
        _time = timeProvider;
        _simulateDrills = simulateDrills;
        _options = options;
        _scoreInputSource = scoreInputSource ?? new SimulatedScoreInputSource();
        _scanResultsReader = scanResultsReader;
        _scanCatalogService = scanCatalogService;
        _logger = logger ?? NullLogger<DrValidationService>.Instance;
    }

    public async Task<Operation> TriggerAsync(string cellId, string testProfile, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cellId);
        var profile = DrTestProfiles.Normalize(testProfile);
        RefuseUnlessSimulating();

        var cell = await _cellService.GetByIdAsync(cellId, ct)
            ?? throw new NotFoundException($"Cell '{cellId}' not found.");

        if (cell.Status is CellStatus.Decommissioning or CellStatus.Decommissioned)
            throw new BusinessRuleException($"Cannot trigger DR validation on cell '{cellId}' — status is {cell.Status}.");

        var op = new Operation
        {
            Id = $"op-{Guid.NewGuid():N}"[..10],
            CellId = cellId,
            CustomerId = cell.CustomerId,
            OperationType = $"dr-validation-{profile}",
            Status = OperationStatus.InProgress,
            StartedAt = _time.GetUtcNow(),
        };
        _operations[op.Id] = op;

        return CompleteSimulatedDrill(op.Id, profile);
    }

    public async Task<Operation?> GetStatusAsync(string operationId, CancellationToken ct = default)
    {
        if (_operations.TryGetValue(operationId, out var operation))
        {
            return operation;
        }

        var recorded = await ReadRecordedAsync(operationId, ct);
        return recorded is null ? null : await MapRecordedAsync(recorded, ct);
    }

    public async Task<DrConfidenceResult?> GetConfidenceAsync(string operationId, CancellationToken ct = default)
    {
        if (_operations.TryGetValue(operationId, out var operation))
        {
            return operation.ConfidenceResult
                ?? (operation.Status == OperationStatus.Succeeded ? ScoreOperation(operation) : null);
        }

        var recorded = await ReadRecordedAsync(operationId, ct);
        return recorded is null ? null : RecordedDrillMapper.ToConfidenceResult(recorded);
    }

    public async Task<DrScanCoverage?> GetScanCoverageAsync(string operationId, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(operationId);
        if (_operations.TryGetValue(operationId, out var operation))
        {
            if (operation.Status != OperationStatus.Succeeded)
            {
                throw CoverageRefusal(operationId, operation.Status);
            }

            return operation.ScanCoverage;
        }

        var recorded = await ReadRecordedAsync(operationId, ct)
            ?? throw new NotFoundException($"Operation '{ScanText.Safe(operationId)}' not found.");
        var mapped = RecordedDrillMapper.ToOperation(recorded);
        if (mapped.Status != OperationStatus.Succeeded)
        {
            throw CoverageRefusal(operationId, mapped.Status);
        }

        return await MapCoverageAsync(recorded, ct);
    }

    public async Task<IEnumerable<Operation>> ListAllAsync(string? typeFilter = null, CancellationToken ct = default)
    {
        var recorded = _scanResultsReader is null
            ? []
            : await ReadRecordedListAsync(new ScanResultsQuery(null, IDrValidationService.MaxHistoryLimit), ct);
        var operations = MergeOperations(_operations.Values, recorded);
        if (!string.IsNullOrWhiteSpace(typeFilter))
        {
            operations = operations.Where(operation =>
                operation.OperationType.Contains(typeFilter, StringComparison.OrdinalIgnoreCase));
        }

        return operations;
    }

    public async Task<IEnumerable<Operation>> GetHistoryAsync(string cellId, int limit = 10, CancellationToken ct = default)
    {
        if (limit is < 1 or > IDrValidationService.MaxHistoryLimit)
            throw new ArgumentOutOfRangeException(nameof(limit), limit, $"limit must be between 1 and {IDrValidationService.MaxHistoryLimit}.");

        var recorded = _scanResultsReader is not null && ScanResultsQueryBuilder.IsValidId(cellId)
            ? await ReadRecordedListAsync(new ScanResultsQuery(cellId, limit), ct)
            : [];
        return MergeOperations(_operations.Values, recorded)
            .Where(operation => operation.CellId == cellId && operation.OperationType.StartsWith("dr-", StringComparison.Ordinal))
            .Take(limit);
    }

    public async Task<Operation> ScheduleAsync(string cellId, string cronExpression, string testProfile, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cellId);
        ArgumentException.ThrowIfNullOrWhiteSpace(cronExpression);
        var profile = DrTestProfiles.Normalize(testProfile);
        RefuseUnlessSimulating();

        // A schedule for a CELL that doesn't exist would never run, and nothing would say why.
        var cell = await _cellService.GetByIdAsync(cellId, ct).ConfigureAwait(false)
            ?? throw new NotFoundException($"Cell '{cellId}' not found.");

        var op = new Operation
        {
            Id = $"op-{Guid.NewGuid():N}"[..10],
            CellId = cellId,
            CustomerId = cell.CustomerId,
            OperationType = $"dr-scheduled-{profile}",
            Status = OperationStatus.Pending,
            StartedAt = _time.GetUtcNow(),
        };
        _operations[op.Id] = op;
        return op;
    }

    /// <summary>Seed an operation from external data.</summary>
    internal void SeedOperation(Operation operation) => _operations[operation.Id] = operation;

    /// <summary>Clear all seeded operations (used by scenario switching).</summary>
    internal void ClearSeed() => _operations.Clear();

    // -----------------------------------------------------------------------
    // Private helpers
    // -----------------------------------------------------------------------

    private async Task<RecordedDrill?> ReadRecordedAsync(string operationId, CancellationToken ct)
    {
        if (_scanResultsReader is null || !ScanResultsQueryBuilder.IsValidId(operationId))
        {
            return null;
        }

        var drill = await _scanResultsReader.GetValidationAsync(operationId, ct);
        LogRecordedRead(_logger, _scanResultsReader.Source, drill is null ? 0 : 1);
        return drill;
    }

    private async Task<IReadOnlyList<Operation>> ReadRecordedListAsync(ScanResultsQuery query, CancellationToken ct)
    {
        var drills = await _scanResultsReader!.ListValidationsAsync(query, ct);
        LogRecordedRead(_logger, _scanResultsReader.Source, drills.Count);
        var operations = new List<Operation>(drills.Count);
        foreach (var drill in drills)
        {
            operations.Add(await MapRecordedAsync(drill, ct));
        }

        return operations;
    }

    private async Task<Operation> MapRecordedAsync(RecordedDrill drill, CancellationToken ct) =>
        RecordedDrillMapper.ToOperation(drill, await MapCoverageAsync(drill, ct));

    private async Task<DrScanCoverage?> MapCoverageAsync(RecordedDrill drill, CancellationToken ct)
    {
        if (drill.ScanModules is not { } modules || modules.IsDefaultOrEmpty)
        {
            return null;
        }

        CellType? fallbackCellType = null;
        if (drill.CellType is null)
        {
            fallbackCellType = (await _cellService.GetByIdAsync(drill.CellId, ct))?.Type;
        }

        var effectiveCellType = drill.CellType ?? fallbackCellType;
        var cellTypeName = ScanTelemetryCoverageMapper.CellTypeName(effectiveCellType);
        var defaults = cellTypeName is not null
            ? _scanCatalogService?.GetDefaults(cellTypeName)
            : null;
        return ScanTelemetryCoverageMapper.ToCoverage(drill, fallbackCellType, defaults);
    }

    private static IEnumerable<Operation> MergeOperations(
        IEnumerable<Operation> inMemory,
        IEnumerable<Operation> recorded) => inMemory
            .Concat(recorded)
            .GroupBy(operation => operation.Id, StringComparer.Ordinal)
            .Select(group => group.First())
            .OrderByDescending(operation => operation.StartedAt);

    private static BusinessRuleException CoverageRefusal(string operationId, OperationStatus status) => new(
        $"Operation '{ScanText.Safe(operationId)}' has no scan coverage: coverage exists once the operation has succeeded, and its status is {status}.");

    [LoggerMessage(Level = LogLevel.Information, Message = "Recorded drill results read from {Source}: {OperationCount} operations.")]
    private static partial void LogRecordedRead(ILogger logger, string source, int operationCount);

    /// <summary>Refuses to start or schedule a drill that would be simulated when this host isn't a demo.</summary>
    private void RefuseUnlessSimulating()
    {
        if (!_simulateDrills)
        {
            throw new BusinessRuleException(SimulationRefusal);
        }
    }

    /// <summary>
    /// Completes a drill at once with simulated timings; a real implementation would deploy, restore, test and tear
    /// down a CELL. The completion is applied to the current record, so it can't undo another change to it.
    /// </summary>
    private Operation CompleteSimulatedDrill(string opId, string testProfile)
    {
        var durationMs = (long)(testProfile switch
        {
            DrTestProfiles.Full => TimeSpan.FromMinutes(45).TotalMilliseconds,
            DrTestProfiles.Smoke => TimeSpan.FromMinutes(15).TotalMilliseconds,
            DrTestProfiles.Chaos => TimeSpan.FromMinutes(60).TotalMilliseconds,
            _ => TimeSpan.FromMinutes(10).TotalMilliseconds,
        });

        return _operations.Update(
            opId,
            op =>
            {
                var completed = op with
                {
                    Status = OperationStatus.Succeeded,
                    CompletedAt = op.StartedAt.AddMilliseconds(durationMs),
                    DurationMs = durationMs,
                };
                return completed with { ConfidenceResult = ScoreOperation(completed) };
            },
            $"DR operation '{opId}' was removed before it completed.");
    }

    /// <summary>
    /// Scores an operation that carries no stored result with the engine that <c>Forge:Scoring:Engine</c> names: ScoreV2
    /// over the simulated input for <see cref="ScoreEngines.V2"/>, the interim formula otherwise. The setting is read at
    /// each call and checked again here, because the options object can change after the startup check; an unknown value
    /// throws rather than fall back, so a typo can't quietly pick a formula.
    /// </summary>
    private DrConfidenceResult ScoreOperation(Operation op) =>
        ScoreOperation(op, _options?.Value.Scoring, _scoreInputSource);

    internal static DrConfidenceResult ScoreOperation(
        Operation op,
        ForgeScoringOptions? scoring,
        IScoreInputSource? scoreInputSource)
    {
        scoring ??= new ForgeScoringOptions();
        scoring.EnsureValid();
        if (scoring.Engine != ScoreEngines.V2)
        {
            return ComputeConfidenceScore(op);
        }

        var input = (scoreInputSource ?? new SimulatedScoreInputSource()).GetInput(op);
        return ScoreV2Mapper.ToConfidenceResult(op.Id, op.CompletedAt ?? op.StartedAt, input, ScoreV2.Compute(input));
    }

    /// <summary>
    /// The simulated outcome of a drill. It is drawn from a generator seeded by the operation's id, so one operation
    /// always scores the same: the score stored when a drill completes is the one a later read recomputes.
    /// </summary>
    private static DrConfidenceResult ComputeConfidenceScore(Operation op)
    {
        var random = new Random(BitConverter.ToInt32(SHA256.HashData(Encoding.UTF8.GetBytes(op.Id))));

        // DR Confidence Score computation:
        // Weighted average of RTO achievement, RPO achievement, application pass rate
        var rtoTarget = 60.0;  // minutes
        var rpoTarget = 15.0;  // minutes
        var rtoAchieved = 42.0 + random.NextDouble() * 20;
        var rpoAchieved = 10.0 + random.NextDouble() * 8;

        var appsTested = 12 + random.Next(0, 5);
        var appsPassed = appsTested - random.Next(0, 2);

        var rtoScore = rtoAchieved <= rtoTarget ? 100.0 : Math.Max(0, 100 - (rtoAchieved - rtoTarget) * 5);
        var rpoScore = rpoAchieved <= rpoTarget ? 100.0 : Math.Max(0, 100 - (rpoAchieved - rpoTarget) * 10);
        var passRate = appsTested > 0 ? (appsPassed * 100.0 / appsTested) : 0;

        // Weighted: RTO 30%, RPO 30%, pass rate 40%
        var confidenceScore = Math.Round(rtoScore * 0.3 + rpoScore * 0.3 + passRate * 0.4, 1);

        var findings = new List<string>();
        if (rtoAchieved > rtoTarget) findings.Add($"RTO exceeded target ({rtoAchieved:F0}m vs {rtoTarget:F0}m target)");
        if (rpoAchieved > rpoTarget) findings.Add($"RPO exceeded target ({rpoAchieved:F0}m vs {rpoTarget:F0}m target)");
        if (appsPassed < appsTested) findings.Add($"{appsTested - appsPassed} application(s) failed validation");

        return new DrConfidenceResult(
            OperationId: op.Id,
            ConfidenceScore: confidenceScore,
            RtoAchievedMinutes: Math.Round(rtoAchieved, 1),
            RpoAchievedMinutes: Math.Round(rpoAchieved, 1),
            ApplicationsTested: appsTested,
            ApplicationsPassed: appsPassed,
            AssessedAt: op.CompletedAt ?? op.StartedAt,
            Findings: findings);
    }
}
