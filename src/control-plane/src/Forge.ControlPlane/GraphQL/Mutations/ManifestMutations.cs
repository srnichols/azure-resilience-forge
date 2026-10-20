using Forge.ControlPlane.Events;
using Forge.ControlPlane.Models;
using Forge.ControlPlane.Services;
using HotChocolate.Authorization;
using HotChocolate.Subscriptions;

namespace Forge.ControlPlane.GraphQL.Mutations;

/// <summary>State-changing manifest fields for platform administrators.</summary>
[ExtendObjectType("Mutation")]
public class ManifestMutations
{
    /// <summary>
    /// Creates a custom manifest and publishes a <c>manifest-created</c> task event.
    /// Requires the <c>platform.admin</c> role.
    /// </summary>
    /// <param name="manifestService">Creates manifests.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="customerId">Customer id that will own the manifest.</param>
    /// <param name="name">Manifest display name, at most <see cref="ManifestService.MaxNameLength"/> characters.</param>
    /// <param name="yamlContent">Manifest YAML content, at most <see cref="ManifestService.MaxYamlContentLength"/> characters; valid content includes <c>recovery:</c> and <c>mode:</c>.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">A required text argument is blank, or the name or the content is too long.</exception>
    /// <exception cref="NotFoundException">The customer id does not exist.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<Manifest> CreateManifest(
        IManifestService manifestService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string customerId,
        string name,
        string yamlContent,
        CancellationToken ct = default)
    {
        var manifest = await manifestService.CreateAsync(customerId, name, yamlContent, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "manifest-created",
            Source = "graphql/ManifestMutations",
            Payload = new { manifest.Id, manifest.CustomerId, manifest.Name }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return manifest;
    }

    /// <summary>
    /// Creates a manifest from a built-in template and publishes a <c>manifest-created-from-template</c> task event.
    /// Requires the <c>platform.admin</c> role.
    /// </summary>
    /// <param name="manifestService">Creates manifests from templates.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="templateId">Built-in template id.</param>
    /// <param name="customerId">Customer id that will own the manifest.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="templateId"/> or <paramref name="customerId"/> is blank.</exception>
    /// <exception cref="NotFoundException">The template id or the customer id does not exist.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<Manifest> CreateManifestFromTemplate(
        IManifestService manifestService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string templateId,
        string customerId,
        CancellationToken ct = default)
    {
        var manifest = await manifestService.CreateFromTemplateAsync(templateId, customerId, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "manifest-created-from-template",
            Source = "graphql/ManifestMutations",
            Payload = new { manifest.Id, manifest.CustomerId, TemplateId = templateId }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return manifest;
    }

    /// <summary>
    /// Seals a valid manifest, publishes immutable seal metadata, and emits a
    /// <c>manifest-published</c> task event. Requires the <c>platform.admin</c> role.
    /// </summary>
    /// <param name="manifestService">Publishes manifests.</param>
    /// <param name="eventHub">Publishes live task events to connected clients.</param>
    /// <param name="sender">Publishes GraphQL subscription events.</param>
    /// <param name="manifestId">Manifest id to publish.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="manifestId"/> is blank.</exception>
    /// <exception cref="NotFoundException">The manifest id does not exist.</exception>
    /// <exception cref="ConflictException">The manifest is already sealed or being sealed, or changed while it was being sealed.</exception>
    /// <exception cref="BusinessRuleException">The manifest is invalid.</exception>
    [Authorize(Roles = [ForgeRoles.PlatformAdmin])]
    public async Task<Manifest> PublishManifest(
        IManifestService manifestService,
        ForgeEventHub eventHub,
        [Service] ITopicEventSender sender,
        string manifestId,
        CancellationToken ct = default)
    {
        var manifest = await manifestService.PublishAsync(manifestId, ct);

        var evt = new TaskEvent
        {
            Id = Guid.NewGuid().ToString(),
            Type = "manifest-published",
            Source = "graphql/ManifestMutations",
            Payload = new
            {
                manifest.Id,
                manifest.CustomerId,
                manifest.SealUri,
                manifest.SignatureAlgorithm,
                manifest.SignatureKeyId,
                manifest.SealedAt
            }
        };
        await eventHub.BroadcastAsync(evt);
        await sender.SendAsync(nameof(Subscriptions.TaskEventSubscription.OnTaskEvent), evt, ct);

        return manifest;
    }
}
