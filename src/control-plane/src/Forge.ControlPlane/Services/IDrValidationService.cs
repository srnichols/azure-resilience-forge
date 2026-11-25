using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Service for DR validation drills and confidence scoring.</summary>
public interface IDrValidationService
{
    /// <summary>The most operations <see cref="GetHistoryAsync"/> returns.</summary>
    const int MaxHistoryLimit = 100;

    /// <summary>Runs a DR validation drill for a CELL and returns the completed operation record.</summary>
    /// <remarks>Only a demo host runs one, and it is simulated; any other host refuses (see <see cref="DrValidationService.SimulationRefusal"/>).</remarks>
    /// <param name="cellId">The CELL id to validate.</param>
    /// <param name="testProfile">Validation profile; supported profiles are normalized by <see cref="DrTestProfiles"/>.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="cellId"/> is blank or <paramref name="testProfile"/> is unsupported.</exception>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The host is not a demo (drills are only simulated), or the CELL is decommissioning or decommissioned.</exception>
    Task<Operation> TriggerAsync(string cellId, string testProfile, CancellationToken ct = default);

    /// <summary>Returns an operation by id, or <see langword="null"/> when none exists.</summary>
    /// <param name="operationId">The operation id.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<Operation?> GetStatusAsync(string operationId, CancellationToken ct = default);

    /// <summary>
    /// Returns a DR confidence result when the operation exists and has completed successfully; otherwise
    /// <see langword="null"/>. A completed operation that carries no score is scored on the fly, from its id alone,
    /// so every read gives the same answer. It changes nothing: the score isn't stored.
    /// </summary>
    /// <param name="operationId">The operation id.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<DrConfidenceResult?> GetConfidenceAsync(string operationId, CancellationToken ct = default);

    /// <summary>
    /// Returns what the scan station covered in a drill: the coverage the operation carries, or <see langword="null"/> when it
    /// succeeded but ran without scan coverage (a drill the control plane simulated, or one recorded before the scan engines
    /// existed). It changes nothing.
    /// </summary>
    /// <param name="operationId">The operation id.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="operationId"/> is blank.</exception>
    /// <exception cref="NotFoundException">The operation does not exist.</exception>
    /// <exception cref="BusinessRuleException">The operation has not succeeded: a pending, running or failed drill has no coverage to read.</exception>
    Task<DrScanCoverage?> GetScanCoverageAsync(string operationId, CancellationToken ct = default);

    /// <summary>Returns operations ordered newest first, optionally filtered by operation type text.</summary>
    /// <param name="typeFilter">Optional case-insensitive operation type substring.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<IEnumerable<Operation>> ListAllAsync(string? typeFilter = null, CancellationToken ct = default);

    /// <summary>Returns recent DR operations for a CELL, newest first, capped by <paramref name="limit"/>.</summary>
    /// <param name="cellId">The CELL id whose history should be returned.</param>
    /// <param name="limit">Maximum number of operations to return, from 1 to <see cref="MaxHistoryLimit"/>.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentOutOfRangeException"><paramref name="limit"/> is below 1 or above <see cref="MaxHistoryLimit"/>.</exception>
    Task<IEnumerable<Operation>> GetHistoryAsync(string cellId, int limit = 10, CancellationToken ct = default);

    /// <summary>Creates a pending recurring DR validation operation for a CELL.</summary>
    /// <remarks>Nothing runs the schedule, so only a demo host records one; any other host refuses (see <see cref="DrValidationService.SimulationRefusal"/>).</remarks>
    /// <param name="cellId">The CELL id to validate on the schedule.</param>
    /// <param name="cronExpression">Cron expression describing the desired schedule.</param>
    /// <param name="testProfile">Validation profile; supported profiles are normalized by <see cref="DrTestProfiles"/>.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="cellId"/> or <paramref name="cronExpression"/> is blank, or <paramref name="testProfile"/> is unsupported.</exception>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The host is not a demo (drills are only simulated).</exception>
    Task<Operation> ScheduleAsync(string cellId, string cronExpression, string testProfile, CancellationToken ct = default);
}
