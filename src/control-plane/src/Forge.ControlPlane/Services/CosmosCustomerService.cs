using System.Net;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Microsoft.Azure.Cosmos;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Cosmos-backed customer lifecycle implementation. Public callers keep the <see cref="ICustomerService"/> contract;
/// this adapter owns partition-key documents, ETag concurrency, and the cross-host case-insensitive name registry.
/// </summary>
public sealed class CosmosCustomerService : ICustomerService
{
    private const string ContainerName = "customers";
    private const int MaxUpdateAttempts = 3;
    private const string StoreUnavailableMessage = "The customer store is unavailable. Try again later.";

    private readonly CosmosRepository _repo;
    private readonly ICellService _cellService;
    private readonly IDirectoryValidator _directoryValidator;
    private readonly TimeProvider _time;

    public CosmosCustomerService(
        CosmosRepository repository,
        ICellService cellService,
        IDirectoryValidator directoryValidator,
        TimeProvider timeProvider)
    {
        _repo = repository;
        _cellService = cellService;
        _directoryValidator = directoryValidator;
        _time = timeProvider;
    }

    public async Task<IEnumerable<Customer>> ListAsync(CancellationToken ct = default)
    {
        var documents = await ReadStoreAsync(() => _repo.GetAllAsync<CosmosCustomerDocument>(ContainerName, ct));
        return documents
            .Where(document => document.Kind == CosmosCustomerDocument.CustomerKind)
            .Select(document => document.ToCustomer())
            .OrderBy(customer => customer.Name, StringComparer.OrdinalIgnoreCase)
            .ToArray();
    }

    public async Task<Customer?> GetByIdAsync(string customerId, CancellationToken ct = default)
    {
        var tagged = await ReadCustomerAsync(customerId, ct);
        return tagged?.Item.ToCustomer();
    }

    public async Task<Customer> CreateAsync(
        string name,
        string tier,
        string dataResidency,
        string deploymentModel,
        string ownerUpn,
        CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(name);
        CustomerValidation.ValidateName(name);
        ArgumentException.ThrowIfNullOrWhiteSpace(tier);
        ArgumentException.ThrowIfNullOrWhiteSpace(dataResidency);
        ArgumentException.ThrowIfNullOrWhiteSpace(deploymentModel);

        var parsedTier = ParseTier(tier);
        var normalizedResidency = NormalizeDataResidency(dataResidency);
        var normalizedDeploymentModel = NormalizeDeploymentModel(deploymentModel);
        var normalizedOwnerUpn = CustomerValidation.NormalizeOwnerUpn(ownerUpn);

        if (!await _directoryValidator.UserExistsAsync(normalizedOwnerUpn, ct))
        {
            throw new ArgumentException(
                $"Owner '{normalizedOwnerUpn}' was not found in the Entra ID directory. The owner must be a valid, active user.");
        }

        var customerId = $"cust-{Guid.NewGuid():N}"[..12];
        NameReservation reservation;
        try
        {
            reservation = await ReserveNameAsync(name, customerId, ct);
        }
        catch (OperationCanceledException cancellation)
        {
            try
            {
                await ReleaseNameAsync(NormalizeName(name), customerId, CancellationToken.None);
            }
            catch (Exception cleanupFailure)
            {
                throw new OperationCanceledException(
                    "Customer creation was cancelled, and its name reservation could not be reconciled.",
                    cleanupFailure,
                    cancellation.CancellationToken);
            }

            throw;
        }

        var customer = new Customer
        {
            Id = customerId,
            Name = name,
            Tier = parsedTier,
            DataResidency = normalizedResidency,
            DeploymentModel = normalizedDeploymentModel,
            OwnerUpn = normalizedOwnerUpn,
            CreatedAt = _time.GetUtcNow(),
        };

        try
        {
            var stored = await _repo.CreateAsync(
                ContainerName,
                CosmosCustomerDocument.FromCustomer(customer),
                CustomerPartition(customerId),
                ct);
            return stored.ToCustomer();
        }
        catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
        {
            var committed = await ReadBackCustomerAfterFailureAsync(customerId, ex);
            if (committed is null)
            {
                await ReleaseNameAfterFailureAsync(reservation, customerId, ex);
            }

            throw new ConflictException($"Customer '{customerId}' already exists.", ex);
        }
        catch (OperationCanceledException cancellation)
        {
            await CosmosCancellation.ReconcileAsync(
                cancellation,
                () => _repo.GetAsync<CosmosCustomerDocument>(
                    ContainerName,
                    customerId,
                    CustomerPartition(customerId),
                    CancellationToken.None),
                () => ReleaseNameAsync(reservation.NormalizedName, customerId, CancellationToken.None));
            throw;
        }
        catch (Exception ex) when (IsStoreException(ex))
        {
            var committed = await ReadBackCustomerAfterFailureAsync(customerId, ex);
            if (committed is not null)
            {
                return committed.ToCustomer();
            }

            await ReleaseNameAfterFailureAsync(reservation, customerId, ex);
            throw StoreUnavailable(ex);
        }
        catch (Exception ex)
        {
            await ReleaseNameAfterFailureAsync(reservation, customerId, ex);
            throw;
        }
    }

    public async Task<OnboardingResult> OnboardAsync(string customerId, string? region = null, CancellationToken ct = default)
    {
        var tagged = await ReadCustomerAsync(customerId, ct)
            ?? throw new NotFoundException($"Customer '{customerId}' not found.");
        if (tagged.Item.ToCustomer().IsOnboarded)
            throw new ConflictException($"Customer '{customerId}' is already onboarded.");

        var customer = tagged.Item.ToCustomer();
        var cellRegion = string.IsNullOrWhiteSpace(region) ? MapDataResidencyToRegion(customer.DataResidency) : region;
        var existingCellIds = (await _cellService.ListAsync(ct: ct))
            .Where(cell => cell.CustomerId == customerId)
            .Select(cell => cell.Id)
            .ToHashSet(StringComparer.Ordinal);
        Cell? assignedCell = null;
        var onboardedAt = _time.GetUtcNow();

        try
        {
            assignedCell = await _cellService.AssignAsync(
                customerId,
                cellRegion,
                customer.Tier.ToString().ToLowerInvariant(),
                ct);
            var updated = await ChangeCustomerAsync(
                customerId,
                current => current with { OnboardedAt = onboardedAt },
                ct,
                refuse: current => current.OnboardedAt.HasValue
                    ? new ConflictException($"Customer '{customerId}' is already onboarded.")
                    : null);
            return new OnboardingResult(updated, assignedCell);
        }
        catch (OperationCanceledException cancellation)
        {
            await CosmosCancellation.ReconcileAsync(
                cancellation,
                async () =>
                {
                    var persisted = await GetByIdAsync(customerId, CancellationToken.None);
                    return persisted?.IsOnboarded == true ? persisted : null;
                },
                async () =>
                {
                    if (assignedCell is not null)
                    {
                        await _cellService.DeleteAsync(assignedCell.Id, CancellationToken.None);
                        return;
                    }

                    var createdCells = (await _cellService.ListAsync(ct: CancellationToken.None))
                        .Where(cell => cell.CustomerId == customerId && !existingCellIds.Contains(cell.Id));
                    foreach (var createdCell in createdCells)
                    {
                        await _cellService.DeleteAsync(createdCell.Id, CancellationToken.None);
                    }
                });
            throw;
        }
        catch (Exception ex) when (CosmosOutcome.IsUnknown(ex))
        {
            throw;
        }
        catch (Exception ex)
        {
            if (assignedCell is not null)
            {
                await DeleteCellAfterFailureAsync(assignedCell.Id, ex);
            }

            throw;
        }
    }

    public async Task<Customer> UpdateAsync(
        string customerId,
        string? name = null,
        string? tier = null,
        CancellationToken ct = default)
    {
        if (name is not null)
            CustomerValidation.ValidateName(name);

        var parsedTier = tier is null ? (RecoveryTier?)null : ParseTier(tier);
        var current = await ReadCustomerAsync(customerId, ct)
            ?? throw new NotFoundException($"Customer '{customerId}' not found.");
        var existing = current.Item.ToCustomer();
        var renaming = name is not null && !name.Equals(existing.Name, StringComparison.OrdinalIgnoreCase);
        NameReservation? reservation = null;
        if (renaming)
        {
            try
            {
                reservation = await ReserveNameAsync(name!, customerId, ct);
            }
            catch (OperationCanceledException cancellation)
            {
                try
                {
                    await ReleaseNameAsync(NormalizeName(name!), customerId, CancellationToken.None);
                }
                catch (Exception cleanupFailure)
                {
                    throw new OperationCanceledException(
                        "Customer rename was cancelled, and its new name reservation could not be reconciled.",
                        cleanupFailure,
                        cancellation.CancellationToken);
                }

                throw;
            }
        }

        var customerUpdated = false;
        try
        {
            var updated = await ChangeCustomerAsync(
                customerId,
                customer => customer with
                {
                    Name = name ?? customer.Name,
                    Tier = parsedTier ?? customer.Tier,
                },
                ct);
            customerUpdated = true;
            await ReconcileNameReservationsAsync(customerId, updated.Name, ct);
            return updated;
        }
        catch (OperationCanceledException cancellation)
        {
            var persisted = await GetByIdAsync(customerId, CancellationToken.None);
            if (reservation is not null && !customerUpdated)
            {
                await CosmosCancellation.ReconcileAsync(
                    cancellation,
                    () => Task.FromResult<Customer?>(
                        persisted is not null
                        && (name is null || persisted.Name.Equals(name, StringComparison.Ordinal))
                        && (parsedTier is null || persisted.Tier == parsedTier)
                            ? persisted
                            : null),
                    () => ReleaseNameAsync(reservation.NormalizedName, customerId, CancellationToken.None));
            }

            if (persisted is not null
                && (name is null || persisted.Name.Equals(name, StringComparison.Ordinal))
                && (parsedTier is null || persisted.Tier == parsedTier))
            {
                await ReconcileNameReservationsAsync(customerId, persisted.Name, CancellationToken.None);
            }

            throw;
        }
        catch (Exception ex) when (CosmosOutcome.IsUnknown(ex))
        {
            throw;
        }
        catch (Exception ex)
        {
            if (reservation is not null && !customerUpdated)
            {
                await ReleaseNameAfterFailureAsync(reservation, customerId, ex);
            }
            throw;
        }
    }

    public async Task DeleteAsync(string customerId, CancellationToken ct = default)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadCustomerAsync(customerId, ct);
            if (tagged is null)
            {
                _ = await ReleaseNameByCustomerIdAsync(customerId, CancellationToken.None);
                throw new NotFoundException($"Customer '{customerId}' not found.");
            }

            var cells = await _cellService.ListAsync(ct: ct);
            if (cells.Any(cell => cell.CustomerId == customerId))
                throw new BusinessRuleException($"Customer '{customerId}' still has CELLs; delete them first.");

            try
            {
                await _repo.DeleteWithETagAsync(
                    ContainerName,
                    customerId,
                    CustomerPartition(customerId),
                    tagged.ETag,
                    ct);
                await ReleaseAllNamesAsync(customerId, CancellationToken.None);
                return;
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (OperationCanceledException cancellation)
            {
                await CosmosCancellation.ReconcileAsync(
                    cancellation,
                    () => _repo.GetAsync<CosmosCustomerDocument>(
                        ContainerName,
                        customerId,
                        CustomerPartition(customerId),
                        CancellationToken.None),
                    () => ReleaseAllNamesAsync(customerId, CancellationToken.None));
                throw;
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var persisted = await ReadBackCustomerAfterFailureAsync(customerId, ex);
                if (persisted is null)
                {
                    await ReleaseAllNamesAsync(customerId, CancellationToken.None);
                    return;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException(
            $"Customer '{customerId}' was changed by someone else at the same time. Reload it and try again.",
            lastFailure);
    }

    private async Task<Customer> ChangeCustomerAsync(
        string customerId,
        Func<Customer, Customer> change,
        CancellationToken ct,
        Func<Customer, Exception?>? refuse = null)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadCustomerAsync(customerId, ct)
                ?? throw new NotFoundException($"Customer '{customerId}' not found.");
            var current = tagged.Item.ToCustomer();
            if (refuse?.Invoke(current) is { } refusal)
            {
                throw refusal;
            }

            var updated = change(current);
            if (updated == current)
            {
                return current;
            }

            var expectedDocument = CosmosCustomerDocument.FromCustomer(updated);
            try
            {
                var stored = await _repo.UpdateAsync(
                    ContainerName,
                    customerId,
                    expectedDocument,
                    CustomerPartition(customerId),
                    tagged.ETag,
                    ct);
                return stored.ToCustomer();
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
            {
                throw new ConflictException($"Customer '{customerId}' conflicts with another customer record.", ex);
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.NotFound)
            {
                throw new NotFoundException($"Customer '{customerId}' not found.", ex);
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                CosmosCustomerDocument? committed;
                try
                {
                    committed = await _repo.GetAsync<CosmosCustomerDocument>(
                        ContainerName,
                        customerId,
                        CustomerPartition(customerId),
                        CancellationToken.None);
                }
                catch (Exception readbackFailure)
                {
                    throw StoreUnavailable(new CosmosOutcomeUnknownException(
                        "The customer update could not be reconciled after the store failed.",
                        ex,
                        readbackFailure));
                }

                if (committed is not null
                    && CosmosDocumentEquality.ContainsTransition(
                        tagged.Item,
                        expectedDocument,
                        committed,
                        document => document.Name,
                        document => document.Tier,
                        document => document.ContactEmail,
                        document => document.OwnerUpn,
                        document => document.DataResidency,
                        document => document.DeploymentModel,
                        document => document.OnboardedAt))
                {
                    return committed.ToCustomer();
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException(
            $"Customer '{customerId}' was changed by someone else at the same time. Reload it and try again.",
            lastFailure);
    }

    private async Task<ETagged<CosmosCustomerDocument>?> ReadCustomerAsync(string customerId, CancellationToken ct) =>
        await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosCustomerDocument>(
            ContainerName,
            customerId,
            CustomerPartition(customerId),
            ct));

    private async Task<NameReservation> ReserveNameAsync(string name, string customerId, CancellationToken ct)
    {
        var normalizedName = NormalizeName(name);
        CosmosException? lastFailure = null;

        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            ETagged<CosmosCustomerDocument>? tagged;
            try
            {
                tagged = await _repo.GetWithETagAsync<CosmosCustomerDocument>(
                    ContainerName,
                    CosmosCustomerDocument.NameRegistryId,
                    NameRegistryPartition(),
                    ct);
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                throw StoreUnavailable(ex);
            }

            if (tagged is null)
            {
                var registry = CosmosCustomerDocument.NewNameRegistry().WithNameOwner(normalizedName, customerId);
                try
                {
                    await _repo.CreateAsync(ContainerName, registry, NameRegistryPartition(), ct);
                    return new NameReservation(normalizedName);
                }
                catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
                {
                    lastFailure = ex;
                    continue;
                }
                catch (Exception ex) when (IsStoreException(ex))
                {
                    var committed = await ReadBackNameRegistryAfterFailureAsync(ex);
                    if (committed?.NameOwners.TryGetValue(normalizedName, out var committedOwner) == true
                        && committedOwner == customerId)
                    {
                        return new NameReservation(normalizedName);
                    }

                    throw StoreUnavailable(ex);
                }
            }

            if (tagged.Item.NameOwners.TryGetValue(normalizedName, out var owner))
            {
                if (owner == customerId)
                {
                    return new NameReservation(normalizedName);
                }

                throw new ConflictException($"Customer with name '{name}' already exists.");
            }

            var updated = tagged.Item.WithNameOwner(normalizedName, customerId);
            try
            {
                await _repo.UpdateAsync(
                    ContainerName,
                    CosmosCustomerDocument.NameRegistryId,
                    updated,
                    NameRegistryPartition(),
                    tagged.ETag,
                    ct);
                return new NameReservation(normalizedName);
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var committed = await ReadBackNameRegistryAfterFailureAsync(ex);
                if (committed is not null
                    && committed.NameOwners.TryGetValue(normalizedName, out var committedOwner)
                    && committedOwner == customerId)
                {
                    return new NameReservation(normalizedName);
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException(
            "Customer name registry was changed by someone else at the same time. Reload it and try again.",
            lastFailure);
    }

    private async Task ReleaseNameAsync(string name, string customerId, CancellationToken ct)
    {
        var normalizedName = NormalizeName(name);
        CosmosException? lastFailure = null;

        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            ETagged<CosmosCustomerDocument>? tagged;
            try
            {
                tagged = await _repo.GetWithETagAsync<CosmosCustomerDocument>(
                    ContainerName,
                    CosmosCustomerDocument.NameRegistryId,
                    NameRegistryPartition(),
                    ct);
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                throw StoreUnavailable(ex);
            }

            if (tagged is null)
            {
                return;
            }

            var updated = tagged.Item.WithoutNameOwner(normalizedName, customerId);
            if (ReferenceEquals(updated, tagged.Item))
            {
                return;
            }

            try
            {
                await _repo.UpdateAsync(
                    ContainerName,
                    CosmosCustomerDocument.NameRegistryId,
                    updated,
                    NameRegistryPartition(),
                    tagged.ETag,
                    ct);
                return;
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var committed = await ReadBackNameRegistryAfterFailureAsync(ex);
                if (committed is not null
                    && (!committed.NameOwners.TryGetValue(normalizedName, out var committedOwner)
                        || committedOwner != customerId))
                {
                    return;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException(
            "Customer name registry was changed by someone else at the same time. Reload it and try again.",
            lastFailure);
    }

    private async Task<bool> ReleaseNameByCustomerIdAsync(string customerId, CancellationToken ct)
    {
        var changed = await ReleaseAllNamesAsync(customerId, ct);
        return changed;
    }

    private async Task<bool> ReleaseAllNamesAsync(string customerId, CancellationToken ct) =>
        await UpdateNameRegistryAsync(
            registry => registry.WithoutAllNames(customerId),
            registry => !registry.NameOwners.ContainsValue(customerId),
            ct);

    private async Task ReconcileNameReservationsAsync(string customerId, string currentName, CancellationToken ct)
    {
        var normalizedName = NormalizeName(currentName);
        await UpdateNameRegistryAsync(
            registry => registry.KeepingOnlyName(customerId, normalizedName),
            registry => registry.NameOwners.TryGetValue(normalizedName, out var owner)
                && owner == customerId
                && registry.NameOwners.All(pair =>
                    pair.Value != customerId
                    || pair.Key.Equals(normalizedName, StringComparison.OrdinalIgnoreCase)),
            ct);
    }

    private async Task<bool> UpdateNameRegistryAsync(
        Func<CosmosCustomerDocument, CosmosCustomerDocument> change,
        Func<CosmosCustomerDocument, bool> isCommitted,
        CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            ETagged<CosmosCustomerDocument>? tagged;
            try
            {
                tagged = await _repo.GetWithETagAsync<CosmosCustomerDocument>(
                    ContainerName,
                    CosmosCustomerDocument.NameRegistryId,
                    NameRegistryPartition(),
                    ct);
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                throw StoreUnavailable(ex);
            }

            if (tagged is null)
            {
                return false;
            }

            var updated = change(tagged.Item);
            if (ReferenceEquals(updated, tagged.Item))
            {
                return false;
            }

            try
            {
                await _repo.UpdateAsync(
                    ContainerName,
                    CosmosCustomerDocument.NameRegistryId,
                    updated,
                    NameRegistryPartition(),
                    tagged.ETag,
                    ct);
                return true;
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var committed = await ReadBackNameRegistryAfterFailureAsync(ex);
                if (committed is not null && isCommitted(committed))
                {
                    return true;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException(
            "Customer name registry was changed by someone else at the same time. Reload it and try again.",
            lastFailure);
    }

    private async Task<CosmosCustomerDocument?> ReadBackNameRegistryAfterFailureAsync(Exception failure)
    {
        try
        {
            return await _repo.GetAsync<CosmosCustomerDocument>(
                ContainerName,
                CosmosCustomerDocument.NameRegistryId,
                NameRegistryPartition(),
                CancellationToken.None);
        }
        catch (Exception readbackFailure)
        {
            throw StoreUnavailable(new CosmosOutcomeUnknownException(
                "The customer name registry could not be reconciled after the store failed.",
                failure,
                readbackFailure));
        }
    }

    private async Task ReleaseNameAfterFailureAsync(NameReservation reservation, string customerId, Exception failure)
    {
        try
        {
            await ReleaseNameAsync(reservation.NormalizedName, customerId, CancellationToken.None);
        }
        catch (Exception cleanupFailure)
        {
            throw StoreUnavailable(new AggregateException(
                "The customer operation failed and its reserved name could not be released.",
                failure,
                cleanupFailure));
        }
    }

    private async Task<CosmosCustomerDocument?> ReadBackCustomerAfterFailureAsync(string customerId, Exception failure)
    {
        try
        {
            return await _repo.GetAsync<CosmosCustomerDocument>(
                ContainerName,
                customerId,
                CustomerPartition(customerId),
                CancellationToken.None);
        }
        catch (Exception readbackFailure)
        {
            throw StoreUnavailable(new CosmosOutcomeUnknownException(
                "The customer write could not be reconciled after the store failed.",
                failure,
                readbackFailure));
        }
    }

    private async Task DeleteCellAfterFailureAsync(string cellId, Exception failure)
    {
        try
        {
            await _cellService.DeleteAsync(cellId, CancellationToken.None);
        }
        catch (Exception cleanupFailure)
        {
            throw StoreUnavailable(new AggregateException(
                $"Customer onboarding failed and CELL '{cellId}' could not be removed.",
                failure,
                cleanupFailure));
        }
    }

    private static RecoveryTier ParseTier(string tier) => EnumNames.TryParse<RecoveryTier>(tier, out var parsed)
        ? parsed
        : throw new ArgumentException($"Invalid recovery tier: '{tier}'. Valid values: Bronze, Silver, Gold.", nameof(tier));

    private static string NormalizeDataResidency(string dataResidency)
    {
        var valid = new[] { "us", "eu", "uk", "apac", "au" };
        var normalized = dataResidency.ToLowerInvariant();
        return valid.Contains(normalized)
            ? normalized
            : throw new ArgumentException($"Invalid data residency: '{dataResidency}'. Valid values: {string.Join(", ", valid)}.");
    }

    private static string NormalizeDeploymentModel(string deploymentModel)
    {
        var valid = new[] { "standalone-otc", "standalone-ctc", "saas-managed" };
        var normalized = deploymentModel.ToLowerInvariant();
        return valid.Contains(normalized)
            ? normalized
            : throw new ArgumentException($"Invalid deployment model: '{deploymentModel}'. Valid values: {string.Join(", ", valid)}.");
    }

    private static string NormalizeName(string name) => name.ToUpperInvariant();

    private static PartitionKey CustomerPartition(string customerId) => new(customerId);

    private static PartitionKey NameRegistryPartition() => new(CosmosCustomerDocument.NameRegistryPartition);

    private static string MapDataResidencyToRegion(string dataResidency) => dataResidency.ToLowerInvariant() switch
    {
        "us" => "eastus2",
        "eu" => "westeurope",
        "uk" => "uksouth",
        "apac" => "southeastasia",
        "au" => "australiaeast",
        _ => "eastus2",
    };

    private static async Task<T> ReadStoreAsync<T>(Func<Task<T>> operation)
    {
        try
        {
            return await operation();
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch (Exception ex) when (IsStoreException(ex))
        {
            throw StoreUnavailable(ex);
        }
    }

    private static bool IsStoreException(Exception exception) =>
        exception is CosmosException or IOException or HttpRequestException or TimeoutException;

    private static DependencyUnavailableException StoreUnavailable(Exception exception) =>
        new(StoreUnavailableMessage, exception);

    private sealed record NameReservation(string NormalizedName);
}
