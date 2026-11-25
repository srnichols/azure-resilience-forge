using System.Net;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Microsoft.Azure.Cosmos;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Cosmos-backed CELL lifecycle implementation. A registry item in the existing <c>cells</c> container maps CELL ids
/// to their <c>/customerId</c> partition and reserves regional capacity, replacing process-local counters and id lookup.
/// </summary>
public sealed class CosmosCellService : ICellService
{
    private const string ContainerName = "cells";
    private const int MaxUpdateAttempts = 3;
    private const int MaxRegistryAttempts = 3;
    private const string StoreUnavailableMessage = "The CELL store is unavailable. Try again later.";

    private readonly CosmosRepository _repo;
    private readonly TimeProvider _time;
    private readonly Func<ICustomerService>? _customers;

    public CosmosCellService(
        CosmosRepository repository,
        TimeProvider timeProvider,
        Func<ICustomerService>? customers = null)
    {
        _repo = repository;
        _time = timeProvider;
        _customers = customers;
    }

    public async Task<IEnumerable<Cell>> ListAsync(string? statusFilter = null, CancellationToken ct = default)
    {
        CellStatus? status = null;
        if (!string.IsNullOrEmpty(statusFilter))
        {
            if (!EnumNames.TryParse<CellStatus>(statusFilter, out var parsedStatus))
            {
                throw new ArgumentException(
                    $"Unknown CELL status '{statusFilter}'. Valid values: {string.Join(", ", Enum.GetNames<CellStatus>())}.",
                    nameof(statusFilter));
            }

            status = parsedStatus;
        }

        var documents = await ReadStoreAsync(() => _repo.GetAllAsync<CosmosCellDocument>(ContainerName, ct));
        IEnumerable<Cell> cells = documents
            .Where(document => document.Kind == CosmosCellDocument.CellKind)
            .Select(document => document.ToCell());
        if (status is not null)
        {
            cells = cells.Where(cell => cell.Status == status);
        }

        return cells.OrderBy(cell => cell.CreatedAt).ToArray();
    }

    public async Task<Cell?> GetByIdAsync(string cellId, CancellationToken ct = default)
    {
        var tagged = await ReadCellAsync(cellId, ct);
        return tagged?.Item.ToCell();
    }

    public async Task<Cell> CreateAsync(
        string customerId,
        string region,
        CellType type,
        string size,
        CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(customerId);
        region = CellRegions.Normalize(region);
        size = CellSizes.Normalize(size);
        if (!Enum.IsDefined(type))
        {
            throw new ArgumentException(
                $"Unknown CELL type '{type}'. Valid values: {string.Join(", ", Enum.GetNames<CellType>())}.",
                nameof(type));
        }

        await RequireCustomerAsync(customerId, ct);
        var cell = NewCell(customerId, region, type, size);
        if (!await ReserveSlotAsync(new CosmosCellReservation(cell.Id, customerId, region), ct))
        {
            throw new BusinessRuleException(
                $"Region '{region}' has no available capacity ({CellService.DefaultRegionCapacity}/{CellService.DefaultRegionCapacity} CELLs used).");
        }

        try
        {
            var stored = await _repo.CreateAsync(
                ContainerName,
                CosmosCellDocument.FromCell(cell),
                CustomerPartition(customerId),
                ct);
            return stored.ToCell();
        }
        catch (OperationCanceledException cancellation)
        {
            await CosmosCancellation.ReconcileAsync(
                cancellation,
                () => _repo.GetAsync<CosmosCellDocument>(
                    ContainerName,
                    cell.Id,
                    CustomerPartition(cell.CustomerId),
                    CancellationToken.None),
                () => ReleaseSlotAsync(cell.Id, CancellationToken.None));
            throw;
        }
        catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
        {
            var committed = await ReadBackCellAfterFailureAsync(cell, ex);
            if (committed is null)
            {
                await ReleaseSlotAfterFailureAsync(cell.Id, ex);
            }

            throw new ConflictException($"Cell '{cell.Id}' already exists.", ex);
        }
        catch (Exception ex) when (IsStoreException(ex))
        {
            var committed = await ReadBackCellAfterFailureAsync(cell, ex);
            if (committed is not null)
            {
                return committed;
            }

            await ReleaseSlotAfterFailureAsync(cell.Id, ex);
            throw StoreUnavailable(ex);
        }
        catch (Exception ex)
        {
            await ReleaseSlotAfterFailureAsync(cell.Id, ex);
            throw;
        }
    }

    public async Task DeleteAsync(string cellId, CancellationToken ct = default)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadCellAsync(cellId, ct);
            if (tagged is null)
            {
                await ReleaseSlotAsync(cellId, CancellationToken.None);
                throw new NotFoundException($"Cell '{cellId}' not found.");
            }

            var cell = tagged.Item.ToCell();
            try
            {
                await _repo.DeleteWithETagAsync(
                    ContainerName,
                    cellId,
                    CustomerPartition(cell.CustomerId),
                    tagged.ETag,
                    ct);
                await ReleaseSlotAsync(cellId, CancellationToken.None);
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
                    () => _repo.GetAsync<CosmosCellDocument>(
                        ContainerName,
                        cellId,
                        CustomerPartition(cell.CustomerId),
                        CancellationToken.None),
                    () => ReleaseSlotAsync(cellId, CancellationToken.None));
                throw;
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var persisted = await ReadBackCellAfterFailureAsync(cell, ex);
                if (persisted is null)
                {
                    await ReleaseSlotAsync(cellId, CancellationToken.None);
                    return;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException(
            $"Cell '{cellId}' was changed by someone else at the same time. Reload it and try again.",
            lastFailure);
    }

    public async Task<CellHealthScore> GetHealthAsync(string cellId, CancellationToken ct = default)
    {
        var cell = await GetByIdAsync(cellId, ct)
            ?? throw new NotFoundException($"Cell '{cellId}' not found.");
        return CellService.ComputeHealthScore(cell, _time.GetUtcNow());
    }

    public async Task<CellHealthScore> AssessHealthAsync(string cellId, CancellationToken ct = default)
    {
        var now = _time.GetUtcNow();
        var assessed = await ChangeCellAsync(
            cellId,
            current => current with
            {
                HealthScore = CellService.ComputeHealthScore(current, now),
                LastHealthCheck = now,
            },
            ct);
        return assessed.HealthScore!;
    }

    public async Task<Cell> AssignAsync(string customerId, string region, string tier, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(customerId);
        region = CellRegions.Normalize(region);
        ArgumentException.ThrowIfNullOrWhiteSpace(tier);
        var (cellType, size) = CellService.MapTierToCellSpec(tier);

        await RequireCustomerAsync(customerId, ct);
        var selectedRegion = region;
        var cell = NewCell(customerId, selectedRegion, cellType, size);
        if (!await ReserveSlotAsync(new CosmosCellReservation(cell.Id, customerId, selectedRegion), ct))
        {
            selectedRegion = CellRegions.PairOf(region);
            cell = cell with { Region = selectedRegion };
            if (!await ReserveSlotAsync(new CosmosCellReservation(cell.Id, customerId, selectedRegion), ct))
            {
                throw new BusinessRuleException($"No capacity in '{region}' or paired region '{selectedRegion}'.");
            }
        }

        try
        {
            var stored = await _repo.CreateAsync(
                ContainerName,
                CosmosCellDocument.FromCell(cell),
                CustomerPartition(customerId),
                ct);
            return stored.ToCell();
        }
        catch (OperationCanceledException cancellation)
        {
            await CosmosCancellation.ReconcileAsync(
                cancellation,
                () => _repo.GetAsync<CosmosCellDocument>(
                    ContainerName,
                    cell.Id,
                    CustomerPartition(cell.CustomerId),
                    CancellationToken.None),
                () => ReleaseSlotAsync(cell.Id, CancellationToken.None));
            throw;
        }
        catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
        {
            var committed = await ReadBackCellAfterFailureAsync(cell, ex);
            if (committed is null)
            {
                await ReleaseSlotAfterFailureAsync(cell.Id, ex);
            }

            throw new ConflictException($"Cell '{cell.Id}' already exists.", ex);
        }
        catch (Exception ex) when (IsStoreException(ex))
        {
            var committed = await ReadBackCellAfterFailureAsync(cell, ex);
            if (committed is not null)
            {
                return committed;
            }

            await ReleaseSlotAfterFailureAsync(cell.Id, ex);
            throw StoreUnavailable(ex);
        }
        catch (Exception ex)
        {
            await ReleaseSlotAfterFailureAsync(cell.Id, ex);
            throw;
        }
    }

    public async Task<CellCapacity> GetCapacityAsync(string region, CancellationToken ct = default)
    {
        region = CellRegions.Normalize(region);
        var registry = await ReadRegistryAsync(ct);
        var used = registry?.Item.Cells.Values.Count(cell => cell.Region.Equals(region, StringComparison.OrdinalIgnoreCase)) ?? 0;
        return new CellCapacity(
            region,
            CellService.DefaultRegionCapacity - used,
            CellService.DefaultRegionCapacity,
            used,
            Math.Round(used * 100.0 / CellService.DefaultRegionCapacity, 1));
    }

    public async Task<Cell> PairAsync(
        string primaryCellId,
        string secondaryRegion,
        string pairingMode,
        CancellationToken ct = default)
    {
        secondaryRegion = CellRegions.Normalize(secondaryRegion, nameof(secondaryRegion));
        pairingMode = PairingModes.Normalize(pairingMode);
        var primary = await GetByIdAsync(primaryCellId, ct)
            ?? throw new NotFoundException($"Cell '{primaryCellId}' not found.");

        if (primary.PairedCellId is not null)
            throw new ConflictException($"Cell '{primaryCellId}' is already paired with '{primary.PairedCellId}'.");
        if (primary.Region.Equals(secondaryRegion, StringComparison.OrdinalIgnoreCase))
        {
            throw new ArgumentException("Secondary region must differ from primary region for CELL pairing.", nameof(secondaryRegion));
        }

        var secondaryId = CellService.NewCellId();
        var reservation = new CosmosCellReservation(secondaryId, primary.CustomerId, secondaryRegion);
        if (!await ReserveSlotAsync(reservation, ct))
            throw new BusinessRuleException($"Region '{secondaryRegion}' has no available capacity for the secondary CELL.");

        Cell? updatedPrimary = null;
        try
        {
            updatedPrimary = await ChangeCellAsync(
                primaryCellId,
                current => current.PairedCellId is null
                    ? current with
                    {
                        PairedCellId = secondaryId,
                        PairedRegion = secondaryRegion,
                        PairingMode = pairingMode,
                    }
                    : throw new ConflictException($"Cell '{primaryCellId}' is already paired with '{current.PairedCellId}'."),
                ct);

            var secondary = new Cell
            {
                Id = secondaryId,
                CustomerId = updatedPrimary.CustomerId,
                Region = secondaryRegion,
                Type = updatedPrimary.Type,
                Status = CellStatus.Provisioning,
                Size = updatedPrimary.Size,
                PairedCellId = primaryCellId,
                PairedRegion = updatedPrimary.Region,
                PairingMode = pairingMode,
                PartnerName = updatedPrimary.PartnerName,
                CreatedAt = _time.GetUtcNow(),
            };
            var stored = await _repo.CreateAsync(
                ContainerName,
                CosmosCellDocument.FromCell(secondary),
                CustomerPartition(updatedPrimary.CustomerId),
                ct);

            Cell? persistedPrimary;
            try
            {
                persistedPrimary = await GetByIdAsync(primaryCellId, ct);
            }
            catch (DependencyUnavailableException verificationFailure)
            {
                throw StoreUnavailable(new CosmosOutcomeUnknownException(
                    "CELL pairing could not verify the primary after the secondary was created.",
                    verificationFailure));
            }

            if (persistedPrimary is null)
            {
                await DeleteCreatedSecondaryAfterFailureAsync(secondary, new NotFoundException($"Cell '{primaryCellId}' not found."));
                throw new NotFoundException($"Cell '{primaryCellId}' not found.");
            }

            return stored.ToCell();
        }
        catch (OperationCanceledException cancellation)
        {
            await CosmosCancellation.ReconcileAsync(
                cancellation,
                () => _repo.GetAsync<CosmosCellDocument>(
                    ContainerName,
                    secondaryId,
                    CustomerPartition(primary.CustomerId),
                    CancellationToken.None),
                async () =>
                {
                    var persistedPrimary = await GetByIdAsync(primaryCellId, CancellationToken.None);
                    if (persistedPrimary?.PairedCellId == secondaryId)
                    {
                        await ChangeCellAsync(
                            primaryCellId,
                            current => current.PairedCellId == secondaryId
                                ? current with { PairedCellId = null, PairedRegion = null, PairingMode = null }
                                : current,
                            CancellationToken.None);
                    }

                    await ReleaseSlotAsync(secondaryId, CancellationToken.None);
                });
            throw;
        }
        catch (Exception ex) when (CosmosOutcome.IsUnknown(ex))
        {
            throw;
        }
        catch (Exception ex)
        {
            if (IsStoreException(ex))
            {
                var committed = await ReadBackCellAfterFailureAsync(
                    new Cell
                    {
                        Id = secondaryId,
                        CustomerId = primary.CustomerId,
                        Region = secondaryRegion,
                        Type = primary.Type,
                        Status = CellStatus.Provisioning,
                        Size = primary.Size,
                        PairedCellId = primaryCellId,
                        PairedRegion = primary.Region,
                        PairingMode = pairingMode,
                        PartnerName = primary.PartnerName,
                        CreatedAt = _time.GetUtcNow(),
                    },
                    ex);
                if (committed is not null)
                {
                    return committed;
                }
            }

            if (updatedPrimary is not null)
            {
                try
                {
                    await ChangeCellAsync(
                        primaryCellId,
                        current => current.PairedCellId == secondaryId
                            ? current with { PairedCellId = null, PairedRegion = null, PairingMode = null }
                            : current,
                        CancellationToken.None);
                }
                catch (Exception rollbackFailure)
                {
                    throw StoreUnavailable(new AggregateException(
                        "CELL pairing failed and the primary pairing could not be rolled back.",
                        ex,
                        rollbackFailure));
                }
            }

            await ReleaseSlotAfterFailureAsync(secondaryId, ex);
            if (IsStoreException(ex))
            {
                throw StoreUnavailable(ex);
            }

            throw;
        }
    }

    public async Task<object> GetPairStatusAsync(string cellId, CancellationToken ct = default)
    {
        var cell = await GetByIdAsync(cellId, ct)
            ?? throw new NotFoundException($"Cell '{cellId}' not found.");
        var syncStatus = "none";
        if (cell.PairedCellId is not null)
        {
            var paired = await GetByIdAsync(cell.PairedCellId, ct);
            syncStatus = paired?.Status == CellStatus.Active ? "synchronized" : "syncing";
        }

        return new
        {
            CellId = cellId,
            IsPaired = cell.PairedCellId is not null,
            cell.PairedCellId,
            cell.PairedRegion,
            cell.PairingMode,
            SyncStatus = syncStatus,
        };
    }

    public async Task<object> FailoverAsync(string cellId, string reason, CancellationToken ct = default)
    {
        var primary = await GetByIdAsync(cellId, ct)
            ?? throw new NotFoundException($"Cell '{cellId}' not found.");
        if (primary.PairedCellId is null)
            throw new BusinessRuleException($"Cell '{cellId}' has no paired CELL - failover requires CELL pairing.");

        Cell? failed = null;
        try
        {
            failed = await ChangeCellAsync(cellId, current => current with { Status = CellStatus.Failed }, ct);
            await ChangeCellAsync(
                primary.PairedCellId,
                current => current with { Status = CellStatus.Active },
                ct);
        }
        catch (OperationCanceledException cancellation)
        {
            await ReconcileFailoverCancellationAsync(primary, cancellation);
            throw;
        }
        catch (Exception ex) when (CosmosOutcome.IsUnknown(ex))
        {
            throw;
        }
        catch (Exception ex)
        {
            if (failed is not null)
            {
                try
                {
                    await ChangeCellAsync(cellId, current => current with { Status = primary.Status }, CancellationToken.None);
                }
                catch (Exception rollbackFailure)
                {
                    throw StoreUnavailable(new AggregateException(
                        "CELL failover failed and the primary status could not be rolled back.",
                        ex,
                        rollbackFailure));
                }
            }

            throw;
        }

        return new
        {
            CellId = cellId,
            FailedOverTo = failed.PairedCellId,
            Status = "failover-initiated",
            Reason = reason,
            InitiatedAt = _time.GetUtcNow(),
        };
    }

    private async Task ReconcileFailoverCancellationAsync(Cell primary, OperationCanceledException cancellation)
    {
        try
        {
            var persistedPrimary = await GetByIdAsync(primary.Id, CancellationToken.None);
            if (persistedPrimary?.Status != CellStatus.Failed)
            {
                return;
            }

            var persistedSecondary = await GetByIdAsync(primary.PairedCellId!, CancellationToken.None);
            if (persistedSecondary?.Status == CellStatus.Active)
            {
                return;
            }

            await ChangeCellAsync(
                primary.Id,
                current => current.Status == CellStatus.Failed
                    ? current with { Status = primary.Status }
                    : current,
                CancellationToken.None);
        }
        catch (Exception reconciliationFailure)
        {
            throw new OperationCanceledException(
                "CELL failover was cancelled, and the primary status could not be reconciled.",
                reconciliationFailure,
                cancellation.CancellationToken);
        }
    }

    private async Task<Cell> ChangeCellAsync(string cellId, Func<Cell, Cell> change, CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadCellAsync(cellId, ct)
                ?? throw new NotFoundException($"Cell '{cellId}' not found.");
            var current = tagged.Item.ToCell();
            var updated = change(current);
            if (updated == current)
            {
                return current;
            }

            var expectedDocument = CosmosCellDocument.FromCell(updated);
            try
            {
                var stored = await _repo.UpdateAsync(
                    ContainerName,
                    cellId,
                    expectedDocument,
                    CustomerPartition(current.CustomerId),
                    tagged.ETag,
                    ct);
                return stored.ToCell();
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
            {
                throw new ConflictException($"Cell '{cellId}' conflicts with another CELL record.", ex);
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.NotFound)
            {
                throw new NotFoundException($"Cell '{cellId}' not found.", ex);
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                try
                {
                    var committed = await _repo.GetAsync<CosmosCellDocument>(
                        ContainerName,
                        cellId,
                        CustomerPartition(current.CustomerId),
                        CancellationToken.None);
                    if (committed is not null
                        && CosmosDocumentEquality.ContainsTransition(
                            tagged.Item,
                            expectedDocument,
                            committed,
                            document => document.Region,
                            document => document.Type,
                            document => document.Status,
                            document => document.Size,
                            document => document.PairedCellId,
                            document => document.PairedRegion,
                            document => document.PairingMode,
                            document => document.PartnerName,
                            document => document.LastHealthCheck,
                            document => document.HealthScore))
                    {
                        return committed.ToCell();
                    }
                }
                catch (Exception readbackFailure)
                {
                    throw StoreUnavailable(new CosmosOutcomeUnknownException(
                        "The CELL update could not be reconciled after the store failed.",
                        ex,
                        readbackFailure));
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException(
            $"Cell '{cellId}' was changed by someone else at the same time. Reload it and try again.",
            lastFailure);
    }

    private async Task<ETagged<CosmosCellDocument>?> ReadCellAsync(string cellId, CancellationToken ct)
    {
        var registry = await ReadRegistryAsync(ct);
        if (registry?.Item.Cells.TryGetValue(cellId, out var reservation) == true)
        {
            return await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosCellDocument>(
                ContainerName,
                cellId,
                CustomerPartition(reservation.CustomerId),
                ct));
        }

        var documents = await ReadStoreAsync(() => _repo.GetAllAsync<CosmosCellDocument>(ContainerName, ct));
        var match = documents.FirstOrDefault(document => document.Kind == CosmosCellDocument.CellKind && document.Id == cellId);
        return match is null
            ? null
            : await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosCellDocument>(
                ContainerName,
                cellId,
                CustomerPartition(match.CustomerId),
                ct));
    }

    private async Task<bool> ReserveSlotAsync(CosmosCellReservation reservation, CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxRegistryAttempts; attempt++)
        {
            var tagged = await ReadRegistryAsync(ct);
            if (tagged is null)
            {
                var registry = CosmosCellDocument.NewRegistry().WithReservation(reservation);
                try
                {
                    await _repo.CreateAsync(ContainerName, registry, RegistryPartition(), ct);
                    return true;
                }
                catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
                {
                    lastFailure = ex;
                    continue;
                }
                catch (OperationCanceledException cancellation)
                {
                    try
                    {
                        await ReleaseSlotAsync(reservation.CellId, CancellationToken.None);
                    }
                    catch (Exception cleanupFailure)
                    {
                        throw new OperationCanceledException(
                            "CELL creation was cancelled and its capacity claim could not be reconciled.",
                            cleanupFailure,
                            cancellation.CancellationToken);
                    }

                    throw;
                }
                catch (Exception ex) when (IsStoreException(ex))
                {
                    var committed = await CosmosOutcome.ReadBackAsync(
                        "The CELL registry create could not be reconciled after the store failed.",
                        ex,
                        () => ReadRegistryAsync(CancellationToken.None),
                        failure => StoreUnavailable(failure));
                    if (committed?.Item.Cells.TryGetValue(reservation.CellId, out var owner) == true
                        && owner == reservation)
                    {
                        return true;
                    }

                    throw StoreUnavailable(ex);
                }
            }

            if (tagged.Item.Cells.TryGetValue(reservation.CellId, out var existingReservation))
            {
                if (existingReservation == reservation)
                {
                    return true;
                }

                throw new ConflictException($"Cell '{reservation.CellId}' already has another capacity reservation.");
            }

            var used = tagged.Item.Cells.Values.Count(cell => cell.Region == reservation.Region);
            if (used >= CellService.DefaultRegionCapacity)
            {
                return false;
            }

            var expected = tagged.Item.WithReservation(reservation);
            try
            {
                await _repo.UpdateAsync(
                    ContainerName,
                    CosmosCellDocument.RegistryId,
                    expected,
                    RegistryPartition(),
                    tagged.ETag,
                    ct);
                return true;
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (OperationCanceledException cancellation)
            {
                try
                {
                    await ReleaseSlotAsync(reservation.CellId, CancellationToken.None);
                }
                catch (Exception cleanupFailure)
                {
                    throw new OperationCanceledException(
                        "CELL creation was cancelled and its capacity claim could not be reconciled.",
                        cleanupFailure,
                        cancellation.CancellationToken);
                }

                throw;
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var committed = await CosmosOutcome.ReadBackAsync(
                    "The CELL registry update could not be reconciled after the store failed.",
                    ex,
                    () => ReadRegistryAsync(CancellationToken.None),
                    failure => StoreUnavailable(failure));
                if (committed?.Item.Cells.TryGetValue(reservation.CellId, out var owner) == true
                    && owner == reservation)
                {
                    return true;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException("CELL capacity was changed by another host repeatedly. Try again.", lastFailure);
    }

    private async Task<bool> ReleaseSlotAsync(string cellId, CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxRegistryAttempts; attempt++)
        {
            var tagged = await ReadRegistryAsync(ct);
            if (tagged is null || !tagged.Item.Cells.ContainsKey(cellId))
            {
                return false;
            }

            try
            {
                await _repo.UpdateAsync(
                    ContainerName,
                    CosmosCellDocument.RegistryId,
                    tagged.Item.WithoutReservation(cellId),
                    RegistryPartition(),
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
                var committed = await CosmosOutcome.ReadBackAsync(
                    "The CELL registry release could not be reconciled after the store failed.",
                    ex,
                    () => ReadRegistryAsync(CancellationToken.None),
                    failure => StoreUnavailable(failure));
                if (committed is not null && !committed.Item.Cells.ContainsKey(cellId))
                {
                    return true;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException("CELL capacity was changed by another host repeatedly. Try again.", lastFailure);
    }

    private async Task ReleaseSlotAfterFailureAsync(string cellId, Exception failure)
    {
        try
        {
            await ReleaseSlotAsync(cellId, CancellationToken.None);
        }
        catch (Exception cleanupFailure)
        {
            throw StoreUnavailable(new AggregateException(
                "The CELL operation failed and its capacity reservation could not be released.",
                failure,
                cleanupFailure));
        }
    }

    private async Task<Cell?> ReadBackCellAfterFailureAsync(Cell cell, Exception failure)
    {
        try
        {
            var stored = await _repo.GetAsync<CosmosCellDocument>(
                ContainerName,
                cell.Id,
                CustomerPartition(cell.CustomerId),
                CancellationToken.None);
            return stored?.ToCell();
        }
        catch (Exception readbackFailure)
        {
            throw StoreUnavailable(new CosmosOutcomeUnknownException(
                "The CELL write could not be reconciled after the store failed.",
                failure,
                readbackFailure));
        }
    }

    private async Task DeleteCreatedSecondaryAfterFailureAsync(Cell secondary, Exception failure)
    {
        try
        {
            await DeleteAsync(secondary.Id, CancellationToken.None);
        }
        catch (NotFoundException)
        {
            await ReleaseSlotAsync(secondary.Id, CancellationToken.None);
        }
        catch (Exception cleanupFailure)
        {
            throw StoreUnavailable(new AggregateException(
                "CELL pairing failed and the secondary could not be removed.",
                failure,
                cleanupFailure));
        }
    }

    private async Task RequireCustomerAsync(string customerId, CancellationToken ct)
    {
        if (_customers is not null && await _customers().GetByIdAsync(customerId, ct) is null)
        {
            throw new NotFoundException($"Customer '{customerId}' not found.");
        }
    }

    private Cell NewCell(string customerId, string region, CellType type, string size) => new()
    {
        Id = CellService.NewCellId(),
        CustomerId = customerId,
        Region = region,
        Type = type,
        Status = CellStatus.Provisioning,
        Size = size,
        CreatedAt = _time.GetUtcNow(),
    };

    private async Task<ETagged<CosmosCellDocument>?> ReadRegistryAsync(CancellationToken ct) =>
        await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosCellDocument>(
            ContainerName,
            CosmosCellDocument.RegistryId,
            RegistryPartition(),
            ct));

    private static PartitionKey CustomerPartition(string customerId) => new(customerId);

    private static PartitionKey RegistryPartition() => new(CosmosCellDocument.RegistryPartition);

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
}
