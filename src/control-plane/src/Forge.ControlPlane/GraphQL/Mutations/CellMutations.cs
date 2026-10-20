using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate.Authorization;
using HotChocolate.Subscriptions;

namespace Forge.ControlPlane.GraphQL.Mutations;

/// <summary>State-changing CELL fields for platform administrators.</summary>
[ExtendObjectType("Mutation")]
public class CellMutations
{
    /// <summary>
    /// Creates a provisioning CELL and publishes a <c>cell-created</c> task event.
    /// Requires the <c>platform.admin</c> role.
    /// </summary>
    /// <param name="cellService">Creates CELL records.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="customerId">Customer id that will own the CELL.</param>
    /// <param name="region">Azure region for the CELL, one of <see cref="CellRegions"/> (any case).</param>
    /// <param name="type">CELL workload type.</param>
    /// <param name="size">CELL size, one of <see cref="CellSizes"/> (any case).</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A required text argument is blank, or the region or size isn't a known one.</exception>
    /// <exception cref="NotFoundException">The customer id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The region has no available CELL capacity.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<Cell> CreateCell(
        ICellService cellService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string customerId,
        string region,
        CellType type,
        string size,
        CancellationToken ct = default)
    {
        var cell = await cellService.CreateAsync(customerId, region, type, size, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "cell-created",
            Source = "graphql/CellMutations",
            Payload = new { cell.Id, cell.Region, cell.Type, cell.CustomerId }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return cell;
    }

    /// <summary>
    /// Deletes a CELL, releases its capacity, and publishes a <c>cell-deleted</c> task event.
    /// Requires the <c>platform.admin</c> role.
    /// </summary>
    /// <param name="cellService">Deletes CELL records.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="cellId">CELL id to delete.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<bool> DeleteCell(
        ICellService cellService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string cellId,
        CancellationToken ct = default)
    {
        await cellService.DeleteAsync(cellId, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "cell-deleted",
            Source = "graphql/CellMutations",
            Payload = new { CellId = cellId }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return true;
    }

    /// <summary>
    /// Assigns a CELL by recovery tier and publishes a <c>cell-assigned</c> task event.
    /// Requires the <c>platform.admin</c> role.
    /// </summary>
    /// <param name="cellService">Assigns CELL records.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="customerId">Customer id that will own the CELL.</param>
    /// <param name="region">Preferred Azure region, one of <see cref="CellRegions"/> (any case).</param>
    /// <param name="tier">Recovery tier: <c>gold</c>, <c>silver</c>, or <c>bronze</c>.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A required text argument is blank, the region isn't a known one, or the tier is unknown.</exception>
    /// <exception cref="NotFoundException">The customer id does not exist.</exception>
    /// <exception cref="BusinessRuleException">No capacity is available in the preferred or paired region.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<Cell> AssignCell(
        ICellService cellService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string customerId,
        string region,
        string tier,
        CancellationToken ct = default)
    {
        var cell = await cellService.AssignAsync(customerId, region, tier, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "cell-assigned",
            Source = "graphql/CellMutations",
            Payload = new { cell.Id, cell.CustomerId, cell.Region }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return cell;
    }

    /// <summary>
    /// Creates a secondary CELL in another region and publishes a <c>cell-paired</c> task event.
    /// Requires the <c>platform.admin</c> role.
    /// </summary>
    /// <param name="cellService">Pairs CELL records.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="primaryCellId">Primary CELL id.</param>
    /// <param name="secondaryRegion">Azure region for the secondary CELL, one of <see cref="CellRegions"/>.</param>
    /// <param name="pairingMode">How the pair relates, one of <see cref="PairingModes"/>: <c>warm-standby</c>, <c>active-passive</c> or <c>active-sync</c>. Recorded on both CELLs.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The primary CELL id does not exist.</exception>
    /// <exception cref="ConflictException">The primary CELL is already paired.</exception>
    /// <exception cref="ArgumentException">The secondary region or the pairing mode isn't a known one, or the secondary region matches the primary region.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<Cell> PairCell(
        ICellService cellService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string primaryCellId,
        string secondaryRegion,
        string pairingMode,
        CancellationToken ct = default)
    {
        var cell = await cellService.PairAsync(primaryCellId, secondaryRegion, pairingMode, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "cell-paired",
            Source = "graphql/CellMutations",
            Payload = new { cell.Id, cell.PairedCellId, cell.PairedRegion }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return cell;
    }

    /// <summary>
    /// Initiates failover from a paired CELL and returns JSON with <c>cellId</c>,
    /// <c>failedOverTo</c>, <c>status</c>, <c>reason</c>, and <c>initiatedAt</c>.
    /// Requires the <c>platform.admin</c> role and publishes a <c>cell-failover</c> task event.
    /// </summary>
    /// <param name="cellService">Runs CELL failover.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="cellId">CELL id to fail over from.</param>
    /// <param name="reason">Operator-supplied failover reason.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The CELL has no paired secondary CELL.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    [GraphQLType<NonNullType<AnyType>>]
    public async Task<object> FailoverCell(
        ICellService cellService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string cellId,
        string reason,
        CancellationToken ct = default)
    {
        var result = await cellService.FailoverAsync(cellId, reason, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "cell-failover",
            Source = "graphql/CellMutations",
            Payload = new { CellId = cellId, Reason = reason }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return result;
    }

    /// <summary>
    /// Assesses a CELL's health, records the score and the time of the check on the CELL, and publishes a
    /// <c>cell-health-assessed</c> task event. Requires the <c>platform.admin</c> role. The <c>cellHealth</c> query
    /// reads the score without recording it.
    /// </summary>
    /// <param name="cellService">Assesses and records CELL health.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="cellId">CELL id to assess.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<CellHealthScore> AssessCellHealth(
        ICellService cellService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string cellId,
        CancellationToken ct = default)
    {
        var health = await cellService.AssessHealthAsync(cellId, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "cell-health-assessed",
            Source = "graphql/CellMutations",
            Payload = new { CellId = cellId, health.Overall }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return health;
    }
}
