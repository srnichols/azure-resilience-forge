using System.Net;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Microsoft.Azure.Cosmos;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Cosmos-backed implementation of <see cref="ICatalogService"/> for the partner and capability-module catalog.
/// Stores partners (<c>type=partner</c>) and modules (<c>type=module</c>) in the
/// <c>catalogs</c> container, partitioned by <c>/type</c>. The rules are <see cref="CatalogRules"/>, shared with
/// the demo catalog; this class adds the storage, and an update only lands if nobody else changed the item since
/// it was read (see <see cref="ChangeAsync{T}"/>).
/// </summary>
public sealed class CosmosCatalogService : ICatalogService
{
    private const string ContainerName = "catalogs";
    private const string PartnerType = "partner";
    private const string ModuleType = "module";

    // A change that loses the race is read again and decided afresh. Two reviewers is the realistic contention,
    // so a third try is already generous; after that the caller is told to reload.
    private const int MaxUpdateAttempts = 3;

    private static readonly PartitionKey PartnerPartition = new(PartnerType);
    private static readonly PartitionKey ModulePartition = new(ModuleType);

    private readonly CosmosRepository _repo;
    private readonly TimeProvider _time;
    private readonly IPartnerAcrProvisioner _partnerRegistry;

    public CosmosCatalogService(CosmosRepository repo, TimeProvider timeProvider, IPartnerAcrProvisioner partnerRegistry)
    {
        _repo = repo;
        _time = timeProvider;
        _partnerRegistry = partnerRegistry;
    }

    // ----- Partners -----

    public async Task<IEnumerable<CapabilityPartner>> ListPartnersAsync(CancellationToken ct = default)
    {
        var items = await _repo.QueryAsync<CapabilityPartner>(
            ContainerName,
            q => q.Where(p => p.Type == PartnerType),
            ct);
        return items.OrderBy(p => p.Name);
    }

    public Task<CapabilityPartner?> GetPartnerAsync(string partnerId, CancellationToken ct = default)
        => _repo.GetAsync<CapabilityPartner>(ContainerName, partnerId, PartnerPartition, ct);

    public async Task<CapabilityPartner> RegisterPartnerAsync(string name, string tier, string contactEmail, string? notes, CancellationToken ct = default)
    {
        var partner = CatalogRules.NewPartner(new PartnerRegistration(name, tier, contactEmail, notes), _time.GetUtcNow());

        // Registry access comes first, so a registry that can't take the partner leaves nothing stored.
        await _partnerRegistry.EnsureScopeMapAsync(partner.Id, ct);

        try
        {
            return await _repo.CreateAsync(ContainerName, partner, PartnerPartition, ct);
        }
        catch (Exception storeFailure)
        {
            await RemoveScopeMapAfterAsync(partner.Id, storeFailure);
            throw;
        }
    }

    // A failed write doesn't prove that the partner was not stored: a timeout or a cancelled request may have committed
    // it, and a conflict means an earlier partner holds the id. Either way the scope map is that partner's, and deleting
    // it would lock a live partner out of the registry. So the scope map goes only when the partner reads back as absent.
    // When that can't be read, the scope map stays (an unused one costs nothing) and the caller is told about both failures.
    private async Task RemoveScopeMapAfterAsync(string partnerId, Exception storeFailure)
    {
        try
        {
            if (await GetPartnerAsync(partnerId, CancellationToken.None) is not null)
            {
                return;
            }
        }
        catch (Exception readFailure)
        {
            throw new AggregateException(
                $"Partner '{partnerId}' could not be stored, and whether it was stored could not be checked, so its registry scope map was left in place.",
                storeFailure,
                readFailure);
        }

        try
        {
            await _partnerRegistry.DeleteScopeMapAsync(partnerId, CancellationToken.None);
        }
        catch (Exception cleanupFailure)
        {
            throw new AggregateException(
                $"Partner '{partnerId}' could not be stored, and its registry scope map could not be removed afterwards.",
                storeFailure,
                cleanupFailure);
        }
    }

    public Task<CapabilityPartner> SuspendPartnerAsync(string partnerId, CancellationToken ct = default)
        => ChangeAsync<CapabilityPartner>("Partner", partnerId, PartnerPartition, p => CatalogRules.WithStatus(p, PartnerStatus.Suspended), ct);

    public Task<CapabilityPartner> ReactivatePartnerAsync(string partnerId, CancellationToken ct = default)
        => ChangeAsync<CapabilityPartner>("Partner", partnerId, PartnerPartition, p => CatalogRules.WithStatus(p, PartnerStatus.Active), ct);

    // ----- Modules -----

    public async Task<IEnumerable<CapabilityModule>> ListModulesAsync(string? partnerId = null, CancellationToken ct = default)
    {
        var items = await _repo.QueryAsync<CapabilityModule>(
            ContainerName,
            q => string.IsNullOrWhiteSpace(partnerId)
                ? q.Where(m => m.Type == ModuleType)
                : q.Where(m => m.Type == ModuleType && m.PartnerId == partnerId),
            ct);
        return items.OrderByDescending(m => m.SubmittedAt);
    }

    public Task<CapabilityModule?> GetModuleAsync(string moduleId, CancellationToken ct = default)
        => _repo.GetAsync<CapabilityModule>(ContainerName, moduleId, ModulePartition, ct);

    public async Task<CapabilityModule> SubmitModuleAsync(
        string partnerId,
        string name,
        string version,
        string kind,
        IReadOnlyList<string> attachmentPoints,
        string? avmRef,
        CancellationToken ct = default)
    {
        var submission = new ModuleSubmission(partnerId, name, version, kind, attachmentPoints, avmRef);
        CatalogRules.Validate(submission);

        // A point-in-time check: the partner and the module sit in different partitions, so no transaction
        // spans them, and a suspension that lands a moment later doesn't recall a module already submitted.
        var partner = await GetPartnerAsync(partnerId, ct)
            ?? throw new NotFoundException($"Partner '{partnerId}' not found.");

        var module = CatalogRules.NewModule(partner, submission, _time.GetUtcNow());
        return await _repo.CreateAsync(ContainerName, module, ModulePartition, ct);
    }

    public Task<CapabilityModule> ApproveModuleAsync(string moduleId, string? reviewNotes, CancellationToken ct = default)
        => DecideAsync(moduleId, ModuleReviewStatus.Approved, reviewNotes, ct);

    public Task<CapabilityModule> RejectModuleAsync(string moduleId, string reviewNotes, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(reviewNotes);
        return DecideAsync(moduleId, ModuleReviewStatus.Rejected, reviewNotes, ct);
    }

    private Task<CapabilityModule> DecideAsync(string moduleId, string decision, string? reviewNotes, CancellationToken ct)
        => ChangeAsync<CapabilityModule>("Module", moduleId, ModulePartition, m => CatalogRules.Decide(m, decision, reviewNotes, _time.GetUtcNow()), ct);

    /// <summary>
    /// Reads an item, applies a change and writes it back only if nobody else has changed it since (If-Match with
    /// the ETag that was read). A write that loses the race is read again and the change decided afresh, so two
    /// reviewers deciding one module end with one decision, not the last write silently replacing the first.
    /// </summary>
    /// <param name="kind">What the item is, for the messages: <c>Partner</c> or <c>Module</c>.</param>
    /// <param name="id">The item id.</param>
    /// <param name="partition">The item's partition.</param>
    /// <param name="change">
    /// Returns the item as it should be stored, or the same instance when there is nothing to change (nothing is
    /// written then). It may throw to refuse the change.
    /// </param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="NotFoundException">The item doesn't exist.</exception>
    /// <exception cref="ConflictException">Another writer kept changing the item for every attempt.</exception>
    private async Task<T> ChangeAsync<T>(string kind, string id, PartitionKey partition, Func<T, T> change, CancellationToken ct)
        where T : class
    {
        for (var attempt = 1; ; attempt++)
        {
            var current = await _repo.GetWithETagAsync<T>(ContainerName, id, partition, ct)
                ?? throw new NotFoundException($"{kind} '{id}' not found.");

            var updated = change(current.Item);
            if (ReferenceEquals(updated, current.Item))
            {
                return current.Item;
            }

            try
            {
                return await _repo.UpdateAsync(ContainerName, id, updated, partition, current.ETag, ct);
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                if (attempt >= MaxUpdateAttempts)
                {
                    throw new ConflictException($"{kind} '{id}' was changed by someone else at the same time. Reload it and try again.", ex);
                }
            }
        }
    }
}
