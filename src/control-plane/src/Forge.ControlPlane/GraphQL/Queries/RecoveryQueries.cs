using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate.Authorization;

namespace Forge.ControlPlane.GraphQL.Queries;

/// <summary>Read-only recovery fields for authenticated GraphQL callers.</summary>
[ExtendObjectType("Query")]
public class RecoveryQueries
{
    /// <summary>Returns a clean room recovery session, or <see langword="null"/> when the id is unknown. Requires an authenticated user.</summary>
    /// <param name="recoveryService">Provides recovery sessions.</param>
    /// <param name="sessionId">Recovery session id to inspect.</param>
    /// <param name="ct">Cancels the request.</param>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    public async Task<CleanRoomSession?> GetRecoveryStatus(
        IRecoveryService recoveryService,
        string sessionId,
        CancellationToken ct = default)
    {
        return await recoveryService.GetStatusAsync(sessionId, ct);
    }

    /// <summary>
    /// Selects the restore point nearest a target time and returns JSON with requested time,
    /// selected restore point, available count, and nearest delta in minutes. Requires an authenticated user.
    /// </summary>
    /// <param name="recoveryService">Selects restore points.</param>
    /// <param name="cellId">CELL id whose restore points should be evaluated.</param>
    /// <param name="targetTime">Optional target restore time; defaults to one hour before now.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="cellId"/> is blank.</exception>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [GraphQLType<NonNullType<AnyType>>]
    public async Task<object> GetRestorePoints(
        IRecoveryService recoveryService,
        string cellId,
        DateTimeOffset? targetTime = null,
        CancellationToken ct = default)
    {
        return await recoveryService.SelectRestorePointAsync(cellId, targetTime, ct);
    }
}
