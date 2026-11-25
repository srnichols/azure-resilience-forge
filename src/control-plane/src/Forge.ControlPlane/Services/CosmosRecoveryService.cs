using System.Net;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Microsoft.Azure.Cosmos;

namespace Forge.ControlPlane.Services;

/// <summary>Cosmos-backed clean-room activation, restore-point, and attestation adapter.</summary>
public sealed class CosmosRecoveryService : IRecoveryService
{
    private const string ContainerName = "recoveries";
    private const int MaxUpdateAttempts = 3;
    private const string StoreUnavailableMessage = "The recovery store is unavailable. Try again later.";

    private readonly CosmosRepository _repo;
    private readonly ICellService _cellService;
    private readonly TimeProvider _time;

    public CosmosRecoveryService(CosmosRepository repository, ICellService cellService, TimeProvider timeProvider)
    {
        _repo = repository;
        _cellService = cellService;
        _time = timeProvider;
    }

    public async Task<IEnumerable<CleanRoomSession>> ListAllAsync(CancellationToken ct = default)
    {
        var documents = await ReadStoreAsync(() => _repo.GetAllAsync<CosmosRecoverySessionDocument>(ContainerName, ct));
        return documents
            .Where(document => document.Kind == CosmosRecoverySessionDocument.SessionKind)
            .Select(document => document.ToSession())
            .OrderBy(session => session.ActivatedAt)
            .ToArray();
    }

    public async Task<CleanRoomSession> ActivateCleanRoomAsync(
        string cellId,
        string reason,
        CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cellId);
        ArgumentException.ThrowIfNullOrWhiteSpace(reason);
        var cell = await _cellService.GetByIdAsync(cellId, ct)
            ?? throw new NotFoundException($"Cell '{cellId}' not found.");
        if (cell.Status is CellStatus.Decommissioning or CellStatus.Decommissioned)
        {
            throw new BusinessRuleException($"Cannot activate clean room on cell '{cellId}' — status is {cell.Status}.");
        }

        var session = new CleanRoomSession
        {
            Id = $"rcv-{Guid.NewGuid():N}"[..11],
            CellId = cellId,
            CustomerId = cell.CustomerId,
            Status = CleanRoomStatus.Activating,
            ActivationReason = reason,
            ActivatedAt = _time.GetUtcNow(),
            ShadowIdentityProvisioned = false,
        };
        try
        {
            await ReserveActiveSessionAsync(session.Id, session.CustomerId, cellId, ct);
        }
        catch (OperationCanceledException cancellation)
        {
            try
            {
                await ReleaseActiveAsync(cellId, session.Id, CancellationToken.None);
            }
            catch (Exception cleanupFailure)
            {
                throw new OperationCanceledException(
                    "Recovery activation was cancelled, and its active-session claim could not be reconciled.",
                    cleanupFailure,
                    cancellation.CancellationToken);
            }

            throw;
        }

        try
        {
            var stored = await _repo.CreateAsync(
                ContainerName,
                CosmosRecoverySessionDocument.FromSession(session),
                CustomerPartition(session.CustomerId),
                ct);
            return stored.ToSession();
        }
        catch (OperationCanceledException cancellation)
        {
            await CosmosCancellation.ReconcileAsync(
                cancellation,
                () => _repo.GetAsync<CosmosRecoverySessionDocument>(
                    ContainerName,
                    session.Id,
                    CustomerPartition(session.CustomerId),
                    CancellationToken.None),
                () => ReleaseActiveAsync(cellId, session.Id, CancellationToken.None));
            throw;
        }
        catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
        {
            var committed = await ReadBackSessionAfterFailureAsync(session.Id, session.CustomerId, ex);
            if (committed is null)
            {
                await ReleaseActiveAfterFailureAsync(session.CellId, session.Id, ex);
            }

            throw new ConflictException($"Recovery session '{session.Id}' already exists.", ex);
        }
        catch (Exception ex) when (IsStoreException(ex))
        {
            var committed = await ReadBackSessionAfterFailureAsync(session.Id, session.CustomerId, ex);
            if (committed is not null)
            {
                return committed.ToSession();
            }

            await ReleaseActiveAfterFailureAsync(session.CellId, session.Id, ex);
            throw StoreUnavailable(ex);
        }
        catch (Exception ex)
        {
            await ReleaseActiveAfterFailureAsync(session.CellId, session.Id, ex);
            throw;
        }
    }

    public async Task<CleanRoomSession?> GetStatusAsync(string sessionId, CancellationToken ct = default)
    {
        var tagged = await ReadSessionAsync(sessionId, ct);
        return tagged?.Item.ToSession();
    }

    public async Task<object> AttestAsync(string sessionId, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(sessionId);
        _ = await ReadSessionAsync(sessionId, ct)
            ?? throw new NotFoundException($"Recovery session '{sessionId}' not found.");

        throw new BusinessRuleException(
            "Recovery attestation is unavailable until a recovery evidence provider supplies identity, network, data-integrity, and audit checks. No checks or attestation were recorded.");
    }

    public async Task<object> SelectRestorePointAsync(
        string cellId,
        DateTimeOffset? targetTime = null,
        CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cellId);
        _ = await _cellService.GetByIdAsync(cellId, ct)
            ?? throw new NotFoundException($"Cell '{cellId}' not found.");

        throw new BusinessRuleException(
            "Restore-point selection is unavailable until a backup-provider integration supplies measured recovery points. No restore point was invented or selected.");
    }

    public async Task<object> PostRecoveryAttestationAsync(string sessionId, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(sessionId);
        _ = await ReadSessionAsync(sessionId, ct)
            ?? throw new NotFoundException($"Recovery session '{sessionId}' not found.");

        throw new BusinessRuleException(
            "Post-recovery verification is unavailable until an evidence provider records a real integrity result and WORM reference. No completion or storage attestation was recorded.");
    }

    public async Task<CleanRoomSession> AbortAsync(string sessionId, CancellationToken ct = default)
    {
        var abortedAt = _time.GetUtcNow();
        var updated = await ChangeSessionAsync(
            sessionId,
            document => document.Status is CleanRoomStatus.Completed or CleanRoomStatus.Failed
                ? document
                : document with { Status = CleanRoomStatus.Failed, CompletedAt = abortedAt },
            ct);
        await ReleaseActiveAsync(updated.CellId!, sessionId, ct);
        return updated.ToSession();
    }

    private async Task<CosmosRecoverySessionDocument> ChangeSessionAsync(
        string sessionId,
        Func<CosmosRecoverySessionDocument, CosmosRecoverySessionDocument> change,
        CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadSessionAsync(sessionId, ct)
                ?? throw new NotFoundException($"Recovery session '{sessionId}' not found.");
            var updated = change(tagged.Item);
            if (ReferenceEquals(updated, tagged.Item))
            {
                return tagged.Item;
            }

            try
            {
                return await _repo.UpdateAsync(
                    ContainerName,
                    sessionId,
                    updated,
                    CustomerPartition(tagged.Item.CustomerId),
                    tagged.ETag,
                    ct);
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
            {
                throw new ConflictException($"Recovery session '{sessionId}' conflicts with another session record.", ex);
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.NotFound)
            {
                throw new NotFoundException($"Recovery session '{sessionId}' not found.", ex);
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var committed = await ReadBackSessionAfterFailureAsync(sessionId, tagged.Item.CustomerId, ex);
                if (committed is not null
                    && CosmosDocumentEquality.ContainsTransition(
                        tagged.Item,
                        updated,
                        committed,
                        document => document.Status,
                        document => document.CompletedAt,
                        document => document.AttestationToken,
                        document => document.ShadowIdentityProvisioned,
                        document => document.IdentityVerified,
                        document => document.NetworkIsolated,
                        document => document.DataIntegrityConfirmed,
                        document => document.AuditTrailComplete,
                        document => document.IntegrityHash,
                        document => document.AttestedAt))
                {
                    return committed;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException(
            $"Recovery session '{sessionId}' was changed by someone else at the same time. Reload it and try again.",
            lastFailure);
    }

    private async Task<ETagged<CosmosRecoverySessionDocument>?> ReadSessionAsync(string sessionId, CancellationToken ct)
    {
        var registry = await ReadRegistryAsync(ct);
        if (registry?.Item.Partitions.TryGetValue(sessionId, out var customerId) == true)
        {
            return await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosRecoverySessionDocument>(
                ContainerName,
                sessionId,
                CustomerPartition(customerId),
                ct));
        }

        var documents = await ReadStoreAsync(() => _repo.GetAllAsync<CosmosRecoverySessionDocument>(ContainerName, ct));
        var match = documents.FirstOrDefault(document =>
            document.Kind == CosmosRecoverySessionDocument.SessionKind && document.Id == sessionId);
        return match is null
            ? null
            : await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosRecoverySessionDocument>(
                ContainerName,
                sessionId,
                CustomerPartition(match.CustomerId),
                ct));
    }

    private async Task ReserveActiveSessionAsync(
        string sessionId,
        string customerId,
        string cellId,
        CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadRegistryAsync(ct);
            if (tagged is null)
            {
                var registry = CosmosRecoveryRegistryDocument.New().WithSession(sessionId, customerId, cellId);
                try
                {
                    await _repo.CreateAsync(ContainerName, registry, RegistryPartition(), ct);
                    return;
                }
                catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
                {
                    lastFailure = ex;
                    continue;
                }
                catch (Exception ex) when (IsStoreException(ex))
                {
                    var committed = await CosmosOutcome.ReadBackAsync(
                        "The recovery registry create could not be reconciled after the store failed.",
                        ex,
                        () => ReadRegistryAsync(CancellationToken.None),
                        failure => StoreUnavailable(failure));
                    if (committed?.Item.Partitions.TryGetValue(sessionId, out var partition) == true
                        && partition == customerId
                        && committed.Item.ActiveByCell.TryGetValue(cellId, out var activeSession)
                        && activeSession == sessionId)
                    {
                        return;
                    }

                    throw StoreUnavailable(ex);
                }
            }

            if (tagged.Item.ActiveByCell.TryGetValue(cellId, out var existingSessionId))
            {
                CosmosRecoverySessionDocument? existing = null;
                if (tagged.Item.Partitions.TryGetValue(existingSessionId, out var existingCustomerId))
                {
                    try
                    {
                        existing = await _repo.GetAsync<CosmosRecoverySessionDocument>(
                            ContainerName,
                            existingSessionId,
                            CustomerPartition(existingCustomerId),
                            ct);
                    }
                    catch (Exception ex) when (IsStoreException(ex))
                    {
                        throw StoreUnavailable(ex);
                    }
                }

                if (existing is null || existing.Status is CleanRoomStatus.Completed or CleanRoomStatus.Failed)
                {
                    try
                    {
                        await _repo.UpdateAsync(
                            ContainerName,
                            CosmosRecoveryRegistryDocument.RegistryId,
                            tagged.Item.WithoutActive(cellId, existingSessionId),
                            RegistryPartition(),
                            tagged.ETag,
                            ct);
                        continue;
                    }
                    catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
                    {
                        lastFailure = ex;
                        continue;
                    }
                    catch (Exception ex) when (IsStoreException(ex))
                    {
                        var reconciled = await CosmosOutcome.ReadBackAsync(
                            "The stale recovery claim release could not be reconciled after the store failed.",
                            ex,
                            () => ReadRegistryAsync(CancellationToken.None),
                            failure => StoreUnavailable(failure));
                        if (reconciled is not null
                            && (!reconciled.Item.ActiveByCell.TryGetValue(cellId, out var activeSession)
                                || activeSession != existingSessionId))
                        {
                            continue;
                        }

                        throw StoreUnavailable(ex);
                    }
                }

                throw new ConflictException($"Cell '{cellId}' already has an active clean room session: '{existingSessionId}'.");
            }

            var expected = tagged.Item.WithSession(sessionId, customerId, cellId);
            try
            {
                await _repo.UpdateAsync(
                    ContainerName,
                    CosmosRecoveryRegistryDocument.RegistryId,
                    expected,
                    RegistryPartition(),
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
                var committed = await CosmosOutcome.ReadBackAsync(
                    "The recovery registry update could not be reconciled after the store failed.",
                    ex,
                    () => ReadRegistryAsync(CancellationToken.None),
                    failure => StoreUnavailable(failure));
                if (committed?.Item.Partitions.TryGetValue(sessionId, out var partition) == true
                    && partition == customerId
                    && committed.Item.ActiveByCell.TryGetValue(cellId, out var activeSession)
                    && activeSession == sessionId)
                {
                    return;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException("Recovery activation registry changed repeatedly. Try again.", lastFailure);
    }

    private async Task ReleaseActiveAsync(string cellId, string sessionId, CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadRegistryAsync(ct);
            if (tagged is null)
            {
                return;
            }

            var updated = tagged.Item.WithoutActive(cellId, sessionId);
            if (ReferenceEquals(updated, tagged.Item))
            {
                return;
            }

            try
            {
                await _repo.UpdateAsync(
                    ContainerName,
                    CosmosRecoveryRegistryDocument.RegistryId,
                    updated,
                    RegistryPartition(),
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
                var committed = await CosmosOutcome.ReadBackAsync(
                    "The recovery registry release could not be reconciled after the store failed.",
                    ex,
                    () => ReadRegistryAsync(CancellationToken.None),
                    failure => StoreUnavailable(failure));
                if (committed is not null
                    && (!committed.Item.ActiveByCell.TryGetValue(cellId, out var activeSession)
                        || activeSession != sessionId))
                {
                    return;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException("Recovery activation registry changed repeatedly. Try again.", lastFailure);
    }

    private async Task ReleaseActiveAfterFailureAsync(string cellId, string sessionId, Exception failure)
    {
        try
        {
            await ReleaseActiveAsync(cellId, sessionId, CancellationToken.None);
        }
        catch (Exception cleanupFailure)
        {
            throw StoreUnavailable(new AggregateException(
                "Recovery activation failed and its active-session claim could not be released.",
                failure,
                cleanupFailure));
        }
    }

    private async Task<CosmosRecoverySessionDocument?> ReadBackSessionAfterFailureAsync(
        string sessionId,
        string customerId,
        Exception failure)
    {
        try
        {
            return await _repo.GetAsync<CosmosRecoverySessionDocument>(
                ContainerName,
                sessionId,
                CustomerPartition(customerId),
                CancellationToken.None);
        }
        catch (Exception readbackFailure)
        {
            throw StoreUnavailable(new CosmosOutcomeUnknownException(
                "The recovery write could not be reconciled after the store failed.",
                failure,
                readbackFailure));
        }
    }

    private async Task<ETagged<CosmosRecoveryRegistryDocument>?> ReadRegistryAsync(CancellationToken ct) =>
        await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosRecoveryRegistryDocument>(
            ContainerName,
            CosmosRecoveryRegistryDocument.RegistryId,
            RegistryPartition(),
            ct));

    private static PartitionKey CustomerPartition(string customerId) => new(customerId);

    private static PartitionKey RegistryPartition() => new(CosmosRecoveryRegistryDocument.RegistryPartition);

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
