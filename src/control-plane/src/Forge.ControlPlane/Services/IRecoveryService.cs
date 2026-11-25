using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>Service for clean room activation, recovery, and attestation.</summary>
public interface IRecoveryService
{
    /// <summary>Returns all clean room recovery sessions.</summary>
    /// <param name="ct">Cancels the request.</param>
    Task<IEnumerable<CleanRoomSession>> ListAllAsync(CancellationToken ct = default);

    /// <summary>Creates a clean-room activation request. Demo mode reports an active sample; a non-demo host records `activating` without claiming identity provisioning.</summary>
    /// <param name="cellId">The CELL id to recover.</param>
    /// <param name="reason">Operator-supplied activation reason.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="cellId"/> or <paramref name="reason"/> is blank.</exception>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The CELL is decommissioning or decommissioned.</exception>
    /// <exception cref="ConflictException">The CELL already has an active clean room session.</exception>
    Task<CleanRoomSession> ActivateCleanRoomAsync(string cellId, string reason, CancellationToken ct = default);

    /// <summary>Returns a recovery session by id, or <see langword="null"/> when none exists.</summary>
    /// <param name="sessionId">The recovery session id.</param>
    /// <param name="ct">Cancels the request.</param>
    Task<CleanRoomSession?> GetStatusAsync(string sessionId, CancellationToken ct = default);

    /// <summary>Runs configured clean-room attestation checks. A host without a recovery evidence provider refuses the operation.</summary>
    /// <param name="sessionId">The active recovery session id.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The recovery session id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The recovery session is not active.</exception>
    Task<object> AttestAsync(string sessionId, CancellationToken ct = default);

    /// <summary>Chooses a measured restore point nearest the requested time. A host without a backup-provider boundary refuses the operation.</summary>
    /// <param name="cellId">The CELL id whose backup restore points should be evaluated.</param>
    /// <param name="targetTime">Optional target restore time; defaults to one hour before now.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="cellId"/> is blank.</exception>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    Task<object> SelectRestorePointAsync(string cellId, DateTimeOffset? targetTime = null, CancellationToken ct = default);

    /// <summary>Completes post-recovery verification using measured integrity and WORM evidence. A host without that provider refuses the operation.</summary>
    /// <param name="sessionId">The recovery session id to verify.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The recovery session id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The recovery session is not active or attested.</exception>
    Task<object> PostRecoveryAttestationAsync(string sessionId, CancellationToken ct = default);

    /// <summary>
    /// Ends a session that can't finish, for example when a workflow rolls back: it becomes
    /// <c>failed</c>. A session that already ended is left as it is.
    /// </summary>
    /// <param name="sessionId">The recovery session id to abort.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The recovery session id does not exist.</exception>
    Task<CleanRoomSession> AbortAsync(string sessionId, CancellationToken ct = default);
}
