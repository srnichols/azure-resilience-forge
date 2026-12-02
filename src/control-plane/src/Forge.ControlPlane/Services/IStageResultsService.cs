using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// The results read model of the stage modules: what the recorded drills say about recoverability, about one run and about the
/// protection posture of a CELL. One service over the one results reader, whose source decides everything: a workspace is read and a host that is not a
/// demo never serves a sample; the demo serves the sample files; an unconfigured host has nothing to show and says so. There is no fallback between
/// them, so an outage of the workspace is an outage and never an empty list. Every page and every row says where it comes from, the score, the RTO and
/// the RPO are the recorded ones and are never computed, and the service reads no score input.
/// </summary>
public interface IStageResultsService
{
    /// <summary>Where the results come from: the source of the results reader (<see cref="ScanResultsSources"/>), never a setting of its own.</summary>
    string Source { get; }

    /// <summary>
    /// The recoverability list: one row for each CELL with its latest recorded drill, and, in the demo only, one row for each sample protected workload.
    /// Rows are ordered by id in ordinal order.
    /// </summary>
    /// <param name="customerId">Optional customer id; blank means any.</param>
    /// <param name="state">Optional state (<see cref="RecoverabilityStates"/>); blank means any.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A filter that is not blank is not an identifier or not one of the states.</exception>
    /// <exception cref="DependencyUnavailableException">The workspace cannot be read.</exception>
    Task<StageResultsPage<RecoverabilityRow>> ListRecoverabilityAsync(string? customerId = null, string? state = null, CancellationToken ct = default);

    /// <summary>What a recorded run holds, with the pointer to its evidence bundle; <see langword="null"/> when no drill of the source has that id.</summary>
    /// <param name="operationId">The drill's operation id.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="operationId"/> is not an identifier.</exception>
    /// <exception cref="DependencyUnavailableException">The workspace cannot be read.</exception>
    Task<RunEvidence?> GetRunEvidenceAsync(string operationId, CancellationToken ct = default);

    /// <summary>
    /// The protection posture of a CELL. In a workspace it is a counts-only view and only when the latest recorded drill of the CELL holds both posture
    /// measurements; otherwise the answer has no posture and says what is missing. In the demo it is the sample posture.
    /// </summary>
    /// <param name="cellId">The CELL id.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="cellId"/> is not an identifier.</exception>
    /// <exception cref="DependencyUnavailableException">The workspace cannot be read.</exception>
    Task<ProtectionPostureResult> GetProtectionPostureAsync(string cellId, CancellationToken ct = default);
}
