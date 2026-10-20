using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// DR validation drills: runs a drill (the in-memory version completes it at once, with simulated timings),
/// computes the DR Confidence Score, and schedules recurring drills.
/// </summary>
public sealed class DrValidationService : IDrValidationService
{
    private readonly ConcurrentDictionary<string, Operation> _operations = new();
    private readonly ICellService _cellService;
    private readonly TimeProvider _time;

    public DrValidationService(ICellService cellService, TimeProvider timeProvider)
    {
        _cellService = cellService;
        _time = timeProvider;
    }

    public async Task<Operation> TriggerAsync(string cellId, string testProfile, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cellId);
        var profile = DrTestProfiles.Normalize(testProfile);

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
        // change what the operation list shows.
        var confidence = op.ConfidenceResult
            ?? (op.Status == OperationStatus.Succeeded ? ComputeConfidenceScore(op) : null);
        return Task.FromResult(confidence);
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
                return completed with { ConfidenceResult = ComputeConfidenceScore(completed) };
            },
            $"DR operation '{opId}' was removed before it completed.");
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
