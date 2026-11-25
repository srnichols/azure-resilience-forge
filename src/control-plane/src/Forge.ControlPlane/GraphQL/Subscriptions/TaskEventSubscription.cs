using Forge.ControlPlane.Models;
using HotChocolate.Authorization;

namespace Forge.ControlPlane.GraphQL.Subscriptions;

/// <summary>Real-time task event subscriptions for authenticated GraphQL callers.</summary>
[ExtendObjectType("Subscription")]
public class TaskEventSubscription
{
    /// <summary>
    /// Subscribe to real-time task events for operation progress updates.
    /// Events are published by mutations and workflow operations.
    /// </summary>
    /// <param name="taskEvent">The event delivered to the subscription topic.</param>
    [Authorize(Policy = ForgeAuthentication.ReadPolicy)]
    [Subscribe]
    public TaskEvent OnTaskEvent([EventMessage] TaskEvent taskEvent) => taskEvent;
}
