using System.Net;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Microsoft.Azure.Cosmos;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Durable reader and internal writer for real DR operation records. Starting or scheduling a drill remains refused
/// outside demo mode; the public interface never gains a simulated production write path.
/// </summary>
public sealed class CosmosDrValidationService : IDrValidationService
{
    private const string ContainerName = "operations";
    private const int MaxUpdateAttempts = 3;
    private const string StoreUnavailableMessage = "The operation store is unavailable. Try again later.";

    private readonly CosmosRepository _repo;
    private readonly IScanResultsReader? _scanResultsReader;
    private readonly IScanCatalogService? _scanCatalogService;
    private readonly ICellService? _cellService;

    public CosmosDrValidationService(
        CosmosRepository repository,
        IScanResultsReader? scanResultsReader = null,
        IScanCatalogService? scanCatalogService = null,
        ICellService? cellService = null)
    {
        _repo = repository;
        _scanResultsReader = scanResultsReader;
        _scanCatalogService = scanCatalogService;
        _cellService = cellService;
    }

    public Task<Operation> TriggerAsync(string cellId, string testProfile, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cellId);
        _ = DrTestProfiles.Normalize(testProfile);
        throw new BusinessRuleException(DrValidationService.SimulationRefusal);
    }

    public async Task<Operation?> GetStatusAsync(string operationId, CancellationToken ct = default)
    {
        var tagged = await ReadOperationAsync(operationId, ct);
        if (tagged is not null)
        {
            return tagged.Item.ToOperation();
        }

        var recorded = await ReadRecordedAsync(operationId, ct);
        return recorded is null ? null : await MapRecordedAsync(recorded, ct);
    }

    public async Task<DrConfidenceResult?> GetConfidenceAsync(string operationId, CancellationToken ct = default)
    {
        var tagged = await ReadOperationAsync(operationId, ct);
        if (tagged is not null)
        {
            return tagged.Item.ToOperation().ConfidenceResult;
        }

        var recorded = await ReadRecordedAsync(operationId, ct);
        return recorded is null ? null : RecordedDrillMapper.ToConfidenceResult(recorded);
    }

    public async Task<DrScanCoverage?> GetScanCoverageAsync(string operationId, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(operationId);
        var tagged = await ReadOperationAsync(operationId, ct);
        if (tagged is not null)
        {
            var operation = tagged.Item.ToOperation();
            EnsureCoverageCanBeRead(operation, operationId);
            return operation.ScanCoverage;
        }

        var recorded = await ReadRecordedAsync(operationId, ct)
            ?? throw new NotFoundException($"Operation '{ScanText.Safe(operationId)}' not found.");
        EnsureCoverageCanBeRead(RecordedDrillMapper.ToOperation(recorded), operationId);
        return await MapCoverageAsync(recorded, ct);
    }

    public async Task<IEnumerable<Operation>> ListAllAsync(string? typeFilter = null, CancellationToken ct = default)
    {
        var stored = await ReadStoredOperationsAsync(ct);
        var recorded = await ReadRecordedListAsync(
            new ScanResultsQuery(null, IDrValidationService.MaxHistoryLimit),
            ct);
        IEnumerable<Operation> operations = MergeOperations(stored, recorded);
        if (!string.IsNullOrWhiteSpace(typeFilter))
        {
            operations = operations.Where(operation =>
                operation.OperationType.Contains(typeFilter, StringComparison.OrdinalIgnoreCase));
        }

        return operations.ToArray();
    }

    public async Task<IEnumerable<Operation>> GetHistoryAsync(
        string cellId,
        int limit = 10,
        CancellationToken ct = default)
    {
        if (limit is < 1 or > IDrValidationService.MaxHistoryLimit)
        {
            throw new ArgumentOutOfRangeException(
                nameof(limit),
                limit,
                $"limit must be between 1 and {IDrValidationService.MaxHistoryLimit}.");
        }

        var stored = await ReadStoredOperationsAsync(ct);
        var recorded = ScanResultsQueryBuilder.IsValidId(cellId)
            ? await ReadRecordedListAsync(new ScanResultsQuery(cellId, limit), ct)
            : [];
        return MergeOperations(stored, recorded)
            .Where(operation => operation.CellId == cellId && operation.OperationType.StartsWith("dr-", StringComparison.Ordinal))
            .Take(limit)
            .ToArray();
    }

    public Task<Operation> ScheduleAsync(
        string cellId,
        string cronExpression,
        string testProfile,
        CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cellId);
        ArgumentException.ThrowIfNullOrWhiteSpace(cronExpression);
        _ = DrTestProfiles.Normalize(testProfile);
        throw new BusinessRuleException(DrValidationService.SimulationRefusal);
    }

    /// <summary>Records a measured operation supplied by a real orchestration boundary.</summary>
    internal async Task<Operation> RecordAsync(Operation operation, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(operation.Id);
        ArgumentException.ThrowIfNullOrWhiteSpace(operation.CustomerId);
        ArgumentException.ThrowIfNullOrWhiteSpace(operation.CellId);
        try
        {
            await ReservePartitionAsync(operation.Id, operation.CustomerId, ct);
        }
        catch (OperationCanceledException cancellation)
        {
            try
            {
                await ReleasePartitionAsync(operation.Id, CancellationToken.None);
            }
            catch (Exception cleanupFailure)
            {
                throw new OperationCanceledException(
                    "Operation recording was cancelled, and its partition reservation could not be reconciled.",
                    cleanupFailure,
                    cancellation.CancellationToken);
            }

            throw;
        }

        try
        {
            var stored = await _repo.CreateAsync(
                ContainerName,
                CosmosOperationDocument.FromOperation(operation),
                CustomerPartition(operation.CustomerId),
                ct);
            return stored.ToOperation();
        }
        catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
        {
            var committed = await ReadBackOperationAfterFailureAsync(operation.Id, operation.CustomerId, ex);
            if (committed is null)
            {
                await ReleasePartitionAfterFailureAsync(operation.Id, ex);
            }

            throw new ConflictException($"DR operation '{operation.Id}' already exists.", ex);
        }
        catch (OperationCanceledException cancellation)
        {
            await CosmosCancellation.ReconcileAsync(
                cancellation,
                () => _repo.GetAsync<CosmosOperationDocument>(
                    ContainerName,
                    operation.Id,
                    CustomerPartition(operation.CustomerId),
                    CancellationToken.None),
                () => ReleasePartitionAsync(operation.Id, CancellationToken.None));
            throw;
        }
        catch (Exception ex) when (IsStoreException(ex))
        {
            var committed = await ReadBackOperationAfterFailureAsync(operation.Id, operation.CustomerId, ex);
            if (committed is not null)
            {
                return committed.ToOperation();
            }

            await ReleasePartitionAfterFailureAsync(operation.Id, ex);
            throw StoreUnavailable(ex);
        }
        catch (Exception ex)
        {
            await ReleasePartitionAfterFailureAsync(operation.Id, ex);
            throw;
        }
    }

    /// <summary>Continues a recorded operation by applying a transition to the freshly read state.</summary>
    internal async Task<Operation> UpdateRecordedAsync(
        string operationId,
        Func<Operation, Operation> transition,
        CancellationToken ct = default)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadOperationAsync(operationId, ct)
                ?? throw new NotFoundException($"DR operation '{operationId}' not found.");
            var current = tagged.Item.ToOperation();
            var updated = transition(current);
            if (updated == current)
            {
                return current;
            }
            if (updated.Id != current.Id || updated.CustomerId != current.CustomerId || updated.CellId != current.CellId)
            {
                throw new BusinessRuleException("A recorded operation cannot change its id, customer, or CELL partition.");
            }

            var expectedDocument = CosmosOperationDocument.FromOperation(updated);
            try
            {
                var stored = await _repo.UpdateAsync(
                    ContainerName,
                    operationId,
                    expectedDocument,
                    CustomerPartition(current.CustomerId),
                    tagged.ETag,
                    ct);
                return stored.ToOperation();
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
            {
                throw new ConflictException($"DR operation '{operationId}' conflicts with another operation record.", ex);
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.NotFound)
            {
                throw new NotFoundException($"DR operation '{operationId}' not found.", ex);
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var committed = await ReadBackOperationAfterFailureAsync(operationId, current.CustomerId, ex);
                if (committed is not null
                    && CosmosDocumentEquality.ContainsTransition(
                        tagged.Item,
                        expectedDocument,
                        committed,
                        document => document.OperationType,
                        document => document.Status,
                        document => document.CompletedAt,
                        document => document.DurationMs,
                        document => document.ErrorMessage,
                        document => document.ConfidenceResult,
                        document => document.ScanCoverage))
                {
                    return committed.ToOperation();
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException(
            $"DR operation '{operationId}' was changed by someone else at the same time. Reload it and try again.",
            lastFailure);
    }

    private async Task<ETagged<CosmosOperationDocument>?> ReadOperationAsync(string operationId, CancellationToken ct)
    {
        var registry = await ReadRegistryAsync(ct);
        if (registry?.Item.Partitions.TryGetValue(operationId, out var customerId) == true)
        {
            return await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosOperationDocument>(
                ContainerName,
                operationId,
                CustomerPartition(customerId),
                ct));
        }

        var documents = await ReadStoreAsync(() => _repo.GetAllAsync<CosmosOperationDocument>(ContainerName, ct));
        var match = documents.FirstOrDefault(document =>
            document.Kind == CosmosOperationDocument.OperationKind && document.Id == operationId);
        return match is null
            ? null
            : await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosOperationDocument>(
                ContainerName,
                operationId,
                CustomerPartition(match.CustomerId),
                ct));
    }

    private async Task<IReadOnlyList<Operation>> ReadStoredOperationsAsync(CancellationToken ct)
    {
        var documents = await ReadStoreAsync(() => _repo.GetAllAsync<CosmosOperationDocument>(ContainerName, ct));
        return documents
            .Where(document => document.Kind == CosmosOperationDocument.OperationKind)
            .Select(document => document.ToOperation())
            .ToArray();
    }

    private async Task<RecordedDrill?> ReadRecordedAsync(string operationId, CancellationToken ct)
    {
        if (_scanResultsReader is null || !ScanResultsQueryBuilder.IsValidId(operationId))
        {
            return null;
        }

        return await _scanResultsReader.GetValidationAsync(operationId, ct);
    }

    private async Task<IReadOnlyList<Operation>> ReadRecordedListAsync(
        ScanResultsQuery query,
        CancellationToken ct)
    {
        if (_scanResultsReader is null)
        {
            return [];
        }

        var drills = await _scanResultsReader.ListValidationsAsync(query, ct);
        var operations = new List<Operation>(drills.Count);
        foreach (var drill in drills)
        {
            operations.Add(await MapRecordedAsync(drill, ct));
        }

        return operations;
    }

    private async Task<Operation> MapRecordedAsync(RecordedDrill drill, CancellationToken ct) =>
        RecordedDrillMapper.ToOperation(drill, await MapCoverageAsync(drill, ct));

    private async Task<DrScanCoverage?> MapCoverageAsync(RecordedDrill drill, CancellationToken ct)
    {
        if (drill.ScanModules is not { } modules || modules.IsDefaultOrEmpty)
        {
            return null;
        }

        CellType? fallbackCellType = null;
        if (drill.CellType is null && _cellService is not null)
        {
            fallbackCellType = (await _cellService.GetByIdAsync(drill.CellId, ct))?.Type;
        }

        var effectiveCellType = drill.CellType ?? fallbackCellType;
        var cellTypeName = ScanTelemetryCoverageMapper.CellTypeName(effectiveCellType);
        var defaults = cellTypeName is not null
            ? _scanCatalogService?.GetDefaults(cellTypeName)
            : null;
        return ScanTelemetryCoverageMapper.ToCoverage(drill, fallbackCellType, defaults);
    }

    private static IEnumerable<Operation> MergeOperations(
        IEnumerable<Operation> stored,
        IEnumerable<Operation> recorded) => stored
            .Concat(recorded)
            .GroupBy(operation => operation.Id, StringComparer.Ordinal)
            .Select(group => group.First())
            .OrderByDescending(operation => operation.StartedAt);

    private static void EnsureCoverageCanBeRead(Operation operation, string operationId)
    {
        if (operation.Status != OperationStatus.Succeeded)
        {
            throw new BusinessRuleException(
                $"Operation '{ScanText.Safe(operationId)}' has no scan coverage: coverage exists once the operation has succeeded, and its status is {operation.Status}.");
        }
    }

    private async Task ReservePartitionAsync(string operationId, string customerId, CancellationToken ct)
    {
        await ChangeRegistryAsync(
            registry => registry.Partitions.TryGetValue(operationId, out var owner)
                ? owner == customerId ? registry : throw new ConflictException($"DR operation '{operationId}' already exists.")
                : registry.WithItem(operationId, customerId),
            registry => registry.HasPartition(operationId, customerId),
            ct);
    }

    private async Task ReleasePartitionAsync(string operationId, CancellationToken ct) =>
        await ChangeRegistryAsync(
            registry => registry.WithoutItem(operationId),
            registry => !registry.Partitions.ContainsKey(operationId),
            ct);

    private async Task<CosmosCustomerPartitionRegistryDocument> ChangeRegistryAsync(
        Func<CosmosCustomerPartitionRegistryDocument, CosmosCustomerPartitionRegistryDocument> change,
        Func<CosmosCustomerPartitionRegistryDocument, bool> isCommitted,
        CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadRegistryAsync(ct);
            if (tagged is null)
            {
                var created = change(CosmosCustomerPartitionRegistryDocument.New(
                    CosmosCustomerPartitionRegistryDocument.OperationRegistryId));
                try
                {
                    return await _repo.CreateAsync(ContainerName, created, OperationRegistryPartition(), ct);
                }
                catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
                {
                    lastFailure = ex;
                    continue;
                }
                catch (Exception ex) when (IsStoreException(ex))
                {
                    var committed = await CosmosOutcome.ReadBackAsync(
                        "The operation partition registry create could not be reconciled after the store failed.",
                        ex,
                        () => ReadRegistryAsync(CancellationToken.None),
                        failure => StoreUnavailable(failure));
                    if (committed is not null && isCommitted(committed.Item))
                    {
                        return committed.Item;
                    }

                    throw StoreUnavailable(ex);
                }
            }

            var updated = change(tagged.Item);
            if (ReferenceEquals(updated, tagged.Item))
            {
                return tagged.Item;
            }

            try
            {
                return await _repo.UpdateAsync(
                    ContainerName,
                    tagged.Item.Id,
                    updated,
                    OperationRegistryPartition(),
                    tagged.ETag,
                    ct);
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var committed = await CosmosOutcome.ReadBackAsync(
                    "The operation partition registry update could not be reconciled after the store failed.",
                    ex,
                    () => ReadRegistryAsync(CancellationToken.None),
                    failure => StoreUnavailable(failure));
                if (committed is not null && isCommitted(committed.Item))
                {
                    return committed.Item;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException("Operation partition registry changed repeatedly. Try again.", lastFailure);
    }

    private async Task ReleasePartitionAfterFailureAsync(string operationId, Exception failure)
    {
        try
        {
            await ReleasePartitionAsync(operationId, CancellationToken.None);
        }
        catch (Exception cleanupFailure)
        {
            throw StoreUnavailable(new AggregateException(
                "The operation failed and its partition reservation could not be released.",
                failure,
                cleanupFailure));
        }
    }

    private async Task<CosmosOperationDocument?> ReadBackOperationAfterFailureAsync(
        string operationId,
        string customerId,
        Exception failure)
    {
        try
        {
            return await _repo.GetAsync<CosmosOperationDocument>(
                ContainerName,
                operationId,
                CustomerPartition(customerId),
                CancellationToken.None);
        }
        catch (Exception readbackFailure)
        {
            throw StoreUnavailable(new CosmosOutcomeUnknownException(
                "The operation write could not be reconciled after the store failed.",
                failure,
                readbackFailure));
        }
    }

    private async Task<ETagged<CosmosCustomerPartitionRegistryDocument>?> ReadRegistryAsync(CancellationToken ct) =>
        await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosCustomerPartitionRegistryDocument>(
            ContainerName,
            CosmosCustomerPartitionRegistryDocument.OperationRegistryId,
            OperationRegistryPartition(),
            ct));

    private static PartitionKey CustomerPartition(string customerId) => new(customerId);

    private static PartitionKey OperationRegistryPartition() =>
        new(CosmosCustomerPartitionRegistryDocument.OperationRegistryPartition);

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
