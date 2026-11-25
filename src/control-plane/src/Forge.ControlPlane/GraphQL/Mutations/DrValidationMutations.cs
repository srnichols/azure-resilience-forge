using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate.Authorization;
using HotChocolate.Subscriptions;

namespace Forge.ControlPlane.GraphQL.Mutations;

/// <summary>State-changing DR validation fields for platform administrators.</summary>
[ExtendObjectType("Mutation")]
public class DrValidationMutations
{
    /// <summary>
    /// Starts a DR validation drill and publishes a <c>dr-started</c> task event.
    /// Requires the <c>platform.admin</c> role.
    /// </summary>
    /// <param name="drService">Runs DR validations.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="cellId">CELL id to validate.</param>
    /// <param name="testProfile">Validation profile, such as <c>smoke</c>, <c>full</c>, or <c>chaos</c>.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="cellId"/> is blank or <paramref name="testProfile"/> is unsupported.</exception>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The host is not a demo (drills are only simulated), or the CELL cannot accept a DR validation drill in its current status.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<Operation> TriggerDrValidation(
        IDrValidationService drService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string cellId,
        string testProfile,
        CancellationToken ct = default)
    {
        var operation = await drService.TriggerAsync(cellId, testProfile, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "dr-started",
            Source = "graphql/DrValidationMutations",
            Payload = new { operation.Id, operation.CellId, TestProfile = testProfile }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return operation;
    }

    /// <summary>
    /// Creates a pending scheduled DR validation operation and publishes a <c>dr-scheduled</c> task event.
    /// Requires the <c>platform.admin</c> role.
    /// </summary>
    /// <param name="drService">Schedules DR validations.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="cellId">CELL id to validate on the schedule.</param>
    /// <param name="cronExpression">Cron expression for the recurring schedule.</param>
    /// <param name="testProfile">Validation profile, such as <c>smoke</c>, <c>full</c>, or <c>chaos</c>.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="cellId"/> or <paramref name="cronExpression"/> is blank, or <paramref name="testProfile"/> is unsupported.</exception>
    /// <exception cref="NotFoundException">The CELL id does not exist.</exception>
    /// <exception cref="BusinessRuleException">The host is not a demo (nothing runs a schedule outside one).</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<Operation> ScheduleDrValidation(
        IDrValidationService drService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string cellId,
        string cronExpression,
        string testProfile,
        CancellationToken ct = default)
    {
        var operation = await drService.ScheduleAsync(cellId, cronExpression, testProfile, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "dr-scheduled",
            Source = "graphql/DrValidationMutations",
            Payload = new { operation.Id, operation.CellId, CronExpression = cronExpression }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return operation;
    }
}
