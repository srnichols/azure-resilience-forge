using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using Forge.ControlPlane.Models;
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
public sealed class DrValidationService : IDrValidationService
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

    /// <param name="cellService">The CELLs a drill runs against.</param>
    /// <param name="timeProvider">The clock of every drill.</param>
    /// <param name="simulateDrills">Whether this host is a demo, the only place that may simulate a drill.</param>
    /// <param name="options">
    /// The settings; <c>Forge:Scoring:Engine</c> picks the formula that scores an operation that carries no stored result.
    /// Without it the interim formula scores, as before.
    /// </param>
    /// <param name="scoreInputSource">The input of ScoreV2 for a simulated operation; the simulated source when none is given.</param>
    public DrValidationService(
        ICellService cellService,
        TimeProvider timeProvider,
        bool simulateDrills = false,
        IOptions<ForgeOptions>? options = null,
        IScoreInputSource? scoreInputSource = null)
    {
        _cellService = cellService;
        _time = timeProvider;
        _simulateDrills = simulateDrills;
        _options = options;
        _scoreInputSource = scoreInputSource ?? new SimulatedScoreInputSource();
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

    public Task<Operation?> GetStatusAsync(string operationId, CancellationToken ct = default)
        => Task.FromResult<Operation?>(_operations.GetValueOrDefault(operationId));

    public Task<DrConfidenceResult?> GetConfidenceAsync(string operationId, CancellationToken ct = default)
    {
        if (!_operations.TryGetValue(operationId, out var op))
            return Task.FromResult<DrConfidenceResult?>(null);

        // A succeeded operation that carries no score (restored demo data) is scored on the fly. The score is a
        // function of the operation alone, so every read answers the same, and nothing is stored: a read must not
        // change what the operation list shows. A stored result is shown as recorded, whichever engine is set (public contract).
        var confidence = op.ConfidenceResult
            ?? (op.Status == OperationStatus.Succeeded ? ScoreOperation(op) : null);
        return Task.FromResult(confidence);
    }

    public Task<DrScanCoverage?> GetScanCoverageAsync(string operationId, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(operationId);
        if (!_operations.TryGetValue(operationId, out var op))
            throw new NotFoundException($"Operation '{ScanText.Safe(operationId)}' not found.");

        // Coverage exists once a drill has succeeded, a drill whose gate failed included (it is a succeeded operation with a failing
        // verdict); a pending, running or failed drill has none to read, and the answer says which of them this is.
        if (op.Status != OperationStatus.Succeeded)
            throw new BusinessRuleException($"Operation '{ScanText.Safe(operationId)}' has no scan coverage: coverage exists once the operation has succeeded, and its status is {op.Status}.");

        return Task.FromResult(op.ScanCoverage);
    }

    public Task<IEnumerable<Operation>> ListAllAsync(string? typeFilter = null, CancellationToken ct = default)
    {
        IEnumerable<Operation> ops = _operations.Values.OrderByDescending(o => o.StartedAt);
        if (!string.IsNullOrWhiteSpace(typeFilter))
            ops = ops.Where(o => o.OperationType.Contains(typeFilter, StringComparison.OrdinalIgnoreCase));
        return Task.FromResult(ops);
    }

    public Task<IEnumerable<Operation>> GetHistoryAsync(string cellId, int limit = 10, CancellationToken ct = default)
    {
        if (limit is < 1 or > IDrValidationService.MaxHistoryLimit)
            throw new ArgumentOutOfRangeException(nameof(limit), limit, $"limit must be between 1 and {IDrValidationService.MaxHistoryLimit}.");

        var history = _operations.Values
            .Where(o => o.CellId == cellId && o.OperationType.StartsWith("dr-", StringComparison.Ordinal))
            .OrderByDescending(o => o.StartedAt)
            .Take(limit);
        return Task.FromResult(history);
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
