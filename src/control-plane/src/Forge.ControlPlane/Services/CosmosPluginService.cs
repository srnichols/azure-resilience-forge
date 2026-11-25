using System.Net;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Microsoft.Azure.Cosmos;

namespace Forge.ControlPlane.Services;

/// <summary>Cosmos-backed partner plug-in lifecycle and audit adapter.</summary>
public sealed class CosmosPluginService : IPluginService
{
    private const string ContainerName = "plugins";
    private const int MaxUpdateAttempts = 3;
    private const string StoreUnavailableMessage = "The plugin store is unavailable. Try again later.";

    private readonly CosmosRepository _repo;
    private readonly TimeProvider _time;
    private readonly ICellService? _cells;

    public CosmosPluginService(CosmosRepository repository, TimeProvider timeProvider, ICellService? cells = null)
    {
        _repo = repository;
        _time = timeProvider;
        _cells = cells;
    }

    public async Task<IEnumerable<PluginInstance>> ListAsync(string? cellId = null, CancellationToken ct = default)
    {
        var documents = await ReadStoreAsync(() => _repo.GetAllAsync<CosmosPluginDocument>(ContainerName, ct));
        IEnumerable<PluginInstance> plugins = documents
            .Where(document => document.Kind == CosmosPluginDocument.PluginKind)
            .Select(document => document.ToPlugin());
        if (!string.IsNullOrEmpty(cellId))
        {
            plugins = plugins.Where(plugin => plugin.CellId == cellId);
        }

        return plugins.OrderBy(plugin => plugin.DeployedAt).ToArray();
    }

    public async Task<PluginInstance?> GetHealthAsync(string pluginId, CancellationToken ct = default)
    {
        var tagged = await ReadPluginAsync(pluginId, ct);
        if (tagged is null)
        {
            return null;
        }

        var plugin = tagged.Item.ToPlugin();
        var status = PluginService.DetermineHealthStatus(plugin, _time.GetUtcNow());
        return status == plugin.Status ? plugin : plugin with { Status = status };
    }

    public async Task RestartAsync(string pluginId, CancellationToken ct = default)
    {
        var requestedAt = _time.GetUtcNow();
        await ChangePluginAsync(
            pluginId,
            document => document with
            {
                Status = PluginStatus.Restarting,
                AuditEntries =
                [
                    .. document.AuditEntries,
                    new PluginAuditEntry { Action = "restart-requested", Timestamp = requestedAt, Actor = "system" },
                ],
            },
            ct);
    }

    public async Task<IEnumerable<PluginAuditEntry>> AuditAsync(string pluginId, CancellationToken ct = default)
    {
        var tagged = await ReadPluginAsync(pluginId, ct)
            ?? throw new NotFoundException($"Plugin '{pluginId}' not found.");
        return tagged.Item.AuditEntries
            .OrderByDescending(entry => entry.Timestamp)
            .ToArray();
    }

    public async Task<PluginInstance> RegisterAsync(
        string cellId,
        string partnerName,
        PluginStage stage,
        CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cellId);
        ArgumentException.ThrowIfNullOrWhiteSpace(partnerName);
        if (!Enum.IsDefined(stage))
        {
            throw new ArgumentException(
                $"Unknown plugin stage '{stage}'. Valid values: {string.Join(", ", Enum.GetNames<PluginStage>())}.",
                nameof(stage));
        }
        if (!PartnerKeys.All.Contains(partnerName.ToLowerInvariant()))
        {
            throw new ArgumentException($"Unknown partner: '{partnerName}'. Supported: {PartnerKeys.Names}.");
        }
        if (_cells is not null && await _cells.GetByIdAsync(cellId, ct) is null)
        {
            throw new NotFoundException($"Cell '{cellId}' not found.");
        }

        var pluginId = $"plg-{Guid.NewGuid():N}"[..11];
        var registrationKey = PluginService.RegistrationKey(cellId, partnerName, stage);
        try
        {
            await ReserveRegistrationAsync(pluginId, cellId, registrationKey, partnerName, stage, ct);
        }
        catch (OperationCanceledException cancellation)
        {
            try
            {
                await ReleaseRegistrationAsync(pluginId, registrationKey, CancellationToken.None);
            }
            catch (Exception cleanupFailure)
            {
                throw new OperationCanceledException(
                    "Plugin registration was cancelled, and its durable claim could not be reconciled.",
                    cleanupFailure,
                    cancellation.CancellationToken);
            }

            throw;
        }

        var now = _time.GetUtcNow();
        var plugin = new PluginInstance
        {
            Id = pluginId,
            CellId = cellId,
            PartnerName = partnerName.ToLowerInvariant(),
            Stage = stage,
            Status = PluginStatus.Degraded,
            LastHeartbeat = null,
            DeployedAt = now,
        };
        var audit = new PluginAuditEntry { Action = "registered", Timestamp = now, Actor = "system" };

        try
        {
            var stored = await _repo.CreateAsync(
                ContainerName,
                CosmosPluginDocument.FromPlugin(plugin, [audit]),
                CellPartition(cellId),
                ct);
            return stored.ToPlugin();
        }
        catch (OperationCanceledException cancellation)
        {
            await CosmosCancellation.ReconcileAsync(
                cancellation,
                () => _repo.GetAsync<CosmosPluginDocument>(
                    ContainerName,
                    pluginId,
                    CellPartition(cellId),
                    CancellationToken.None),
                () => ReleaseRegistrationAsync(pluginId, registrationKey, CancellationToken.None));
            throw;
        }
        catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
        {
            var committed = await ReadBackPluginAfterFailureAsync(pluginId, cellId, ex);
            if (committed is null)
            {
                await ReleaseRegistrationAfterFailureAsync(pluginId, registrationKey, ex);
            }

            throw new ConflictException($"Plugin '{pluginId}' already exists.", ex);
        }
        catch (Exception ex) when (IsStoreException(ex))
        {
            var committed = await ReadBackPluginAfterFailureAsync(pluginId, cellId, ex);
            if (committed is not null)
            {
                return committed.ToPlugin();
            }

            await ReleaseRegistrationAfterFailureAsync(pluginId, registrationKey, ex);
            throw StoreUnavailable(ex);
        }
        catch (Exception ex)
        {
            await ReleaseRegistrationAfterFailureAsync(pluginId, registrationKey, ex);
            throw;
        }
    }

    public async Task<object> TestConnectionAsync(string pluginId, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(pluginId);
        _ = await ReadPluginAsync(pluginId, ct)
            ?? throw new NotFoundException($"Plugin '{pluginId}' not found.");

        throw new BusinessRuleException(
            "Plugin connection testing is unavailable until a partner-runtime provider can measure the connection. No result, latency, or heartbeat was recorded.");
    }

    public async Task UnregisterAsync(string pluginId, CancellationToken ct = default)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadPluginAsync(pluginId, ct);
            if (tagged is null)
            {
                await ReleaseRegistrationByPluginIdAsync(pluginId, CancellationToken.None);
                throw new NotFoundException($"Plugin '{pluginId}' not found.");
            }

            var plugin = tagged.Item.ToPlugin();
            var registrationKey = PluginService.RegistrationKey(plugin.CellId, plugin.PartnerName, plugin.Stage);
            try
            {
                await _repo.DeleteWithETagAsync(
                    ContainerName,
                    pluginId,
                    CellPartition(plugin.CellId),
                    tagged.ETag,
                    ct);
                await ReleaseRegistrationAsync(pluginId, registrationKey, CancellationToken.None);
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
                    () => _repo.GetAsync<CosmosPluginDocument>(
                        ContainerName,
                        pluginId,
                        CellPartition(plugin.CellId),
                        CancellationToken.None),
                    () => ReleaseRegistrationAsync(pluginId, registrationKey, CancellationToken.None));
                throw;
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var persisted = await ReadBackPluginAfterFailureAsync(pluginId, plugin.CellId, ex);
                if (persisted is null)
                {
                    await ReleaseRegistrationAsync(pluginId, registrationKey, CancellationToken.None);
                    return;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException(
            $"Plugin '{pluginId}' was changed by someone else at the same time. Reload it and try again.",
            lastFailure);
    }

    private async Task<CosmosPluginDocument> ChangePluginAsync(
        string pluginId,
        Func<CosmosPluginDocument, CosmosPluginDocument> change,
        CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadPluginAsync(pluginId, ct)
                ?? throw new NotFoundException($"Plugin '{pluginId}' not found.");
            var updated = change(tagged.Item);
            try
            {
                return await _repo.UpdateAsync(
                    ContainerName,
                    pluginId,
                    updated,
                    CellPartition(tagged.Item.CellId),
                    tagged.ETag,
                    ct);
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.PreconditionFailed)
            {
                lastFailure = ex;
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.Conflict)
            {
                throw new ConflictException($"Plugin '{pluginId}' conflicts with another plugin record.", ex);
            }
            catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.NotFound)
            {
                throw new NotFoundException($"Plugin '{pluginId}' not found.", ex);
            }
            catch (Exception ex) when (IsStoreException(ex))
            {
                var committed = await ReadPluginDocumentDirectAsync(pluginId, tagged.Item.CellId, ex);
                if (committed is not null
                    && CosmosDocumentEquality.ContainsTransition(
                        tagged.Item,
                        updated,
                        committed,
                        document => document.PartnerName,
                        document => document.Stage,
                        document => document.Status,
                        document => document.ContainerAppId,
                        document => document.ConsecutiveFailures,
                        document => document.LastHeartbeat,
                        document => document.DeployedAt)
                    && updated.AuditEntries
                        .Skip(tagged.Item.AuditEntries.Count)
                        .All(committed.AuditEntries.Contains))
                {
                    return committed;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException(
            $"Plugin '{pluginId}' was changed by someone else at the same time. Reload it and try again.",
            lastFailure);
    }

    private async Task<ETagged<CosmosPluginDocument>?> ReadPluginAsync(string pluginId, CancellationToken ct)
    {
        var registry = await ReadRegistryAsync(ct);
        if (registry?.Item.Partitions.TryGetValue(pluginId, out var cellId) == true)
        {
            return await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosPluginDocument>(
                ContainerName,
                pluginId,
                CellPartition(cellId),
                ct));
        }

        var documents = await ReadStoreAsync(() => _repo.GetAllAsync<CosmosPluginDocument>(ContainerName, ct));
        var match = documents.FirstOrDefault(document => document.Kind == CosmosPluginDocument.PluginKind && document.Id == pluginId);
        return match is null
            ? null
            : await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosPluginDocument>(
                ContainerName,
                pluginId,
                CellPartition(match.CellId),
                ct));
    }

    private async Task ReserveRegistrationAsync(
        string pluginId,
        string cellId,
        string registrationKey,
        string partnerName,
        PluginStage stage,
        CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadRegistryAsync(ct);
            if (tagged is null)
            {
                var registry = CosmosPluginRegistryDocument.New().WithRegistration(pluginId, cellId, registrationKey);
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
                        "The plugin registry create could not be reconciled after the store failed.",
                        ex,
                        () => ReadRegistryAsync(CancellationToken.None),
                        failure => StoreUnavailable(failure));
                    if (committed?.Item.Partitions.TryGetValue(pluginId, out var partition) == true
                        && partition == cellId
                        && committed.Item.Registrations.TryGetValue(registrationKey, out var registration)
                        && registration == pluginId)
                    {
                        return;
                    }

                    throw StoreUnavailable(ex);
                }
            }

            if (tagged.Item.Registrations.TryGetValue(registrationKey, out var owner))
            {
                throw new ConflictException(
                    $"Plugin '{partnerName}' stage '{stage}' already registered on cell '{cellId}' (id: {owner}).");
            }

            var expected = tagged.Item.WithRegistration(pluginId, cellId, registrationKey);
            try
            {
                await _repo.UpdateAsync(
                    ContainerName,
                    CosmosPluginRegistryDocument.RegistryId,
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
                    "The plugin registry update could not be reconciled after the store failed.",
                    ex,
                    () => ReadRegistryAsync(CancellationToken.None),
                    failure => StoreUnavailable(failure));
                if (committed?.Item.Partitions.TryGetValue(pluginId, out var partition) == true
                    && partition == cellId
                    && committed.Item.Registrations.TryGetValue(registrationKey, out var registration)
                    && registration == pluginId)
                {
                    return;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException("Plugin registrations changed repeatedly. Try again.", lastFailure);
    }

    private async Task ReleaseRegistrationAsync(string pluginId, string registrationKey, CancellationToken ct)
    {
        CosmosException? lastFailure = null;
        for (var attempt = 1; attempt <= MaxUpdateAttempts; attempt++)
        {
            var tagged = await ReadRegistryAsync(ct);
            if (tagged is null)
            {
                return;
            }

            var updated = tagged.Item.WithoutPlugin(pluginId, registrationKey);
            if (ReferenceEquals(updated, tagged.Item))
            {
                return;
            }

            try
            {
                await _repo.UpdateAsync(
                    ContainerName,
                    CosmosPluginRegistryDocument.RegistryId,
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
                    "The plugin registry release could not be reconciled after the store failed.",
                    ex,
                    () => ReadRegistryAsync(CancellationToken.None),
                    failure => StoreUnavailable(failure));
                if (committed is not null
                    && !committed.Item.Partitions.ContainsKey(pluginId)
                    && !committed.Item.Registrations.ContainsValue(pluginId))
                {
                    return;
                }

                throw StoreUnavailable(ex);
            }
        }

        throw new ConflictException("Plugin registrations changed repeatedly. Try again.", lastFailure);
    }

    private async Task<bool> ReleaseRegistrationByPluginIdAsync(string pluginId, CancellationToken ct)
    {
        var tagged = await ReadRegistryAsync(ct);
        var registration = tagged?.Item.Registrations.FirstOrDefault(pair => pair.Value == pluginId);
        if (registration is null || string.IsNullOrEmpty(registration.Value.Key))
        {
            return false;
        }

        await ReleaseRegistrationAsync(pluginId, registration.Value.Key, ct);
        return true;
    }

    private async Task ReleaseRegistrationAfterFailureAsync(string pluginId, string registrationKey, Exception failure)
    {
        try
        {
            await ReleaseRegistrationAsync(pluginId, registrationKey, CancellationToken.None);
        }
        catch (Exception cleanupFailure)
        {
            throw StoreUnavailable(new AggregateException(
                "The plugin operation failed and its registration could not be released.",
                failure,
                cleanupFailure));
        }
    }

    private async Task<CosmosPluginDocument?> ReadBackPluginAfterFailureAsync(
        string pluginId,
        string cellId,
        Exception failure)
    {
        try
        {
            return await _repo.GetAsync<CosmosPluginDocument>(
                ContainerName,
                pluginId,
                CellPartition(cellId),
                CancellationToken.None);
        }
        catch (Exception readbackFailure)
        {
            throw StoreUnavailable(new CosmosOutcomeUnknownException(
                "The plugin write could not be reconciled after the store failed.",
                failure,
                readbackFailure));
        }
    }

    private async Task<CosmosPluginDocument?> ReadPluginDocumentDirectAsync(
        string pluginId,
        string cellId,
        Exception failure)
    {
        try
        {
            return await _repo.GetAsync<CosmosPluginDocument>(
                ContainerName,
                pluginId,
                CellPartition(cellId),
                CancellationToken.None);
        }
        catch (Exception readbackFailure)
        {
            throw StoreUnavailable(new CosmosOutcomeUnknownException(
                "The plugin update could not be reconciled after the store failed.",
                failure,
                readbackFailure));
        }
    }

    private async Task<ETagged<CosmosPluginRegistryDocument>?> ReadRegistryAsync(CancellationToken ct) =>
        await ReadStoreAsync(() => _repo.GetWithETagAsync<CosmosPluginRegistryDocument>(
            ContainerName,
            CosmosPluginRegistryDocument.RegistryId,
            RegistryPartition(),
            ct));

    private static PartitionKey CellPartition(string cellId) => new(cellId);

    private static PartitionKey RegistryPartition() => new(CosmosPluginRegistryDocument.RegistryPartition);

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
