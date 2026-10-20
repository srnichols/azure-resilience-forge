using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate.Authorization;
using HotChocolate.Subscriptions;

namespace Forge.ControlPlane.GraphQL.Mutations;

/// <summary>State-changing customer fields for platform administrators.</summary>
[ExtendObjectType("Mutation")]
public class CustomerMutations
{
    /// <summary>
    /// Creates a customer and publishes a <c>customer-created</c> task event.
    /// Requires the <c>platform.admin</c> role.
    /// </summary>
    /// <param name="customerService">Creates customer records.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="name">Customer display name; names must be unique case-insensitively.</param>
    /// <param name="tier">Recovery tier: <c>Bronze</c>, <c>Silver</c>, or <c>Gold</c>.</param>
    /// <param name="dataResidency">Data residency code: <c>us</c>, <c>eu</c>, <c>uk</c>, <c>apac</c>, or <c>au</c>.</param>
    /// <param name="deploymentModel">Deployment model: <c>standalone-otc</c>, <c>standalone-ctc</c>, or <c>saas-managed</c>.</param>
    /// <param name="ownerUpn">Owner user principal name.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A required value is blank, unsupported, or fails owner validation.</exception>
    /// <exception cref="ConflictException">A customer with the same name already exists.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<Customer> CreateCustomer(
        ICustomerService customerService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string name,
        string tier,
        string dataResidency,
        string deploymentModel,
        string ownerUpn,
        CancellationToken ct = default)
    {
        var customer = await customerService.CreateAsync(name, tier, dataResidency, deploymentModel, ownerUpn, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "customer-created",
            Source = "graphql/CustomerMutations",
            Payload = new { customer.Id, customer.Name, customer.Tier }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return customer;
    }

    /// <summary>
    /// Onboards a customer by assigning its CELL and publishes a <c>customer-onboarded</c> task event.
    /// Requires the <c>platform.admin</c> role.
    /// </summary>
    /// <param name="customerService">Onboards customers.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="customerId">Customer id to onboard.</param>
    /// <param name="region">Optional CELL region; omit to use the customer's data residency mapping.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The customer id does not exist.</exception>
    /// <exception cref="ConflictException">The customer is already onboarded.</exception>
    /// <exception cref="BusinessRuleException">CELL assignment cannot find capacity.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<Customer> OnboardCustomer(
        ICustomerService customerService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string customerId,
        string? region = null,
        CancellationToken ct = default)
    {
        var onboarding = await customerService.OnboardAsync(customerId, region, ct);
        var customer = onboarding.Customer;

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "customer-onboarded",
            Source = "graphql/CustomerMutations",
            Payload = new { customer.Id, customer.Name, customer.OnboardedAt, CellId = onboarding.Cell.Id }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return customer;
    }

    /// <summary>
    /// Updates a customer name or recovery tier and publishes a <c>customer-updated</c> task event.
    /// Requires the <c>platform.admin</c> role.
    /// </summary>
    /// <param name="customerService">Updates customer records.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="customerId">Customer id to update.</param>
    /// <param name="name">Optional replacement customer name.</param>
    /// <param name="tier">Optional replacement recovery tier: <c>Bronze</c>, <c>Silver</c>, or <c>Gold</c>.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="tier"/> is not a supported recovery tier.</exception>
    /// <exception cref="NotFoundException">The customer id does not exist.</exception>
    /// <exception cref="ConflictException">The replacement name is already used by another customer.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<Customer> UpdateCustomer(
        ICustomerService customerService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string customerId,
        string? name = null,
        string? tier = null,
        CancellationToken ct = default)
    {
        var customer = await customerService.UpdateAsync(customerId, name, tier, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "customer-updated",
            Source = "graphql/CustomerMutations",
            Payload = new { customer.Id, customer.Name, customer.Tier }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return customer;
    }
}
