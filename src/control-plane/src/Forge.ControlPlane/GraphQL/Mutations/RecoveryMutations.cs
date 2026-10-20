using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate.Authorization;
using HotChocolate.Subscriptions;

namespace Forge.ControlPlane.GraphQL.Mutations;

/// <summary>State-changing recovery fields for platform administrators.</summary>
[ExtendObjectType("Mutation")]
public class RecoveryMutations
{
    /// <summary>
    /// Activates a clean room recovery session and publishes a <c>cleanroom-activated</c> task event.
    /// Requires the <c>platform.admin</c> role.
    /// </summary>
    /// <param name="recoveryService">Activates recovery sessions.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="cellId">CELL id to recover.</param>
    /// <param name="reason">Operator-supplied activation reason.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="cellId"/> or <paramref name="reason"/> is blank.</exception>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The CELL cannot activate a clean room in its current state.</exception>
    /// <exception cref="ConflictException">The CELL already has an active session.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<CleanRoomSession> ActivateCleanRoom(
        IRecoveryService recoveryService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string cellId,
        string reason,
        CancellationToken ct = default)
    {
        var session = await recoveryService.ActivateCleanRoomAsync(cellId, reason, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "cleanroom-activated",
            Source = "graphql/RecoveryMutations",
            Payload = new { session.Id, session.CellId, session.ActivationReason }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return session;
    }

    /// <summary>
    /// Runs clean room attestation and returns JSON with attestation status, token,
    /// check results, integrity hash, and timestamp. Requires the <c>platform.admin</c>
    /// role and publishes a <c>recovery-attested</c> task event.
    /// </summary>
    /// <param name="recoveryService">Runs recovery attestations.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="sessionId">Active recovery session id.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The recovery session id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The recovery session is not active.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    [GraphQLType<NonNullType<AnyType>>]
    public async Task<object> AttestRecovery(
        IRecoveryService recoveryService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string sessionId,
        CancellationToken ct = default)
    {
        var result = await recoveryService.AttestAsync(sessionId, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "recovery-attested",
            Source = "graphql/RecoveryMutations",
            Payload = new { SessionId = sessionId }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return result;
    }

    /// <summary>
    /// Completes post-recovery verification and returns JSON with verification status,
    /// integrity score, WORM reference, session duration, and timestamp. Requires the
    /// <c>platform.admin</c> role and publishes a <c>post-recovery-attested</c> task event.
    /// </summary>
    /// <param name="recoveryService">Runs post-recovery verification.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="sessionId">Recovery session id to verify.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The recovery session id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The recovery session is not active or attested.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    [GraphQLType<NonNullType<AnyType>>]
    public async Task<object> PostRecoveryAttestation(
        IRecoveryService recoveryService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string sessionId,
        CancellationToken ct = default)
    {
        var result = await recoveryService.PostRecoveryAttestationAsync(sessionId, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "post-recovery-attested",
            Source = "graphql/RecoveryMutations",
            Payload = new { SessionId = sessionId }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return result;
    }
}
