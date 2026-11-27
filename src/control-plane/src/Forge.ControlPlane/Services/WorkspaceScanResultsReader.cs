using System.Collections.Immutable;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

internal sealed class WorkspaceScanResultsReaderDependencies
{
    public required IScanResultsQueryRunner Runner { get; init; }
    public required ScanResultsQueryBuilder Builder { get; init; }
    public required ScanResultsRowParser Parser { get; init; }
    public required ScanResultsOptions Options { get; init; }
    public required TimeProvider Clock { get; init; }
    public required ILogger<WorkspaceScanResultsReader> Logger { get; init; }
}

/// <summary>Reads and caches validated recorded drills from a workspace.</summary>
public sealed partial class WorkspaceScanResultsReader : IScanResultsReader, IDisposable
{
    private readonly IScanResultsQueryRunner runner;
    private readonly ScanResultsQueryBuilder builder;
    private readonly ScanResultsRowParser parser;
    private readonly ScanResultsOptions options;
    private readonly TimeProvider clock;
    private readonly ILogger<WorkspaceScanResultsReader> logger;
    private readonly SemaphoreSlim querySlots;
    private readonly SemaphoreSlim probeLock = new(1, 1);
    private readonly Lock stateLock = new();
    private const int MaxCacheEntries = 1024;
    private static readonly TimeSpan ProbeInterval = TimeSpan.FromMinutes(1);
    private readonly Dictionary<ScanResultsQueryPlan, CacheEntry> cache = [];
    private ScanResultsStatus status = new(ScanResultsSources.Workspace, ScanResultsState.NotRead);
    private ScanResultsStatus? probeStatus;
    private DateTimeOffset? lastProbe;

    internal WorkspaceScanResultsReader(WorkspaceScanResultsReaderDependencies dependencies)
    {
        ArgumentNullException.ThrowIfNull(dependencies);
        runner = dependencies.Runner;
        builder = dependencies.Builder;
        parser = dependencies.Parser;
        options = dependencies.Options;
        clock = dependencies.Clock;
        logger = dependencies.Logger;
        querySlots = new SemaphoreSlim(options.MaxConcurrentQueries, options.MaxConcurrentQueries);
    }

    public string Source => ScanResultsSources.Workspace;

    public ScanResultsStatus GetStatus()
    {
        lock (stateLock) return status;
    }

    public Task<IReadOnlyList<RecordedDrill>> ListValidationsAsync(ScanResultsQuery query, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(query);
        if (query.CellId is not null && !ScanResultsQueryBuilder.IsValidId(query.CellId))
            return Task.FromResult<IReadOnlyList<RecordedDrill>>([]);
        return ReadAsync(builder.List(query), ct);
    }

    public async Task<RecordedDrill?> GetValidationAsync(string validationId, CancellationToken ct = default)
    {
        if (!ScanResultsQueryBuilder.IsValidId(validationId)) return null;
        var drills = await ReadAsync(builder.Detail(validationId), ct);
        return drills.Count == 0 ? null : drills[0];
    }

    public async Task<ScanResultsStatus> ProbeAsync(CancellationToken ct = default)
    {
        await probeLock.WaitAsync(ct);
        try
        {
            if (lastProbe is { } last && clock.GetUtcNow() - last < ProbeInterval)
                return probeStatus!;
            try
            {
                await ReadAsync(builder.Probe(), ct, useCache: false);
            }
            catch (DependencyUnavailableException)
            {
                // The probe reports the recorded failure as status instead of raising it.
            }
            probeStatus = GetStatus();
            lastProbe = clock.GetUtcNow();
            return probeStatus;
        }
        finally
        {
            probeLock.Release();
        }
    }

    private async Task<IReadOnlyList<RecordedDrill>> ReadAsync(ScanResultsQueryPlan plan, CancellationToken ct, bool useCache = true)
    {
        ct.ThrowIfCancellationRequested();
        lock (stateLock)
        {
            if (useCache && options.CacheSeconds > 0 && cache.TryGetValue(plan, out var entry) && entry.ExpiresAt > clock.GetUtcNow())
            {
                status = new(Source, ScanResultsState.Ok, clock.GetUtcNow());
                return entry.Drills;
            }
        }

        await querySlots.WaitAsync(ct);
        try
        {
            var table = await runner.RunAsync(plan, ct);
            var parsed = parser.Parse(table);
            IReadOnlyList<RecordedDrill> drills = parsed.Drills.ToImmutableArray();
            var now = clock.GetUtcNow();
            lock (stateLock)
            {
                status = new(Source, ScanResultsState.Ok, now);
                if (useCache && options.CacheSeconds > 0)
                {
                    foreach (var expired in cache.Where(pair => pair.Value.ExpiresAt <= now).Select(pair => pair.Key).ToArray())
                        cache.Remove(expired);
                    if (cache.Count >= MaxCacheEntries && !cache.ContainsKey(plan))
                        cache.Remove(cache.MinBy(pair => pair.Value.ExpiresAt).Key);
                    cache[plan] = new CacheEntry(drills, now.AddSeconds(options.CacheSeconds));
                }
            }
            LogRead(logger, Source, table.Rows.Count, parsed.RejectedCount);
            return drills;
        }
        catch (DependencyUnavailableException error)
        {
            var reason = LogsQueryScanResultsRunner.ReasonOf(error);
            lock (stateLock) status = new(Source, ScanResultsState.Unavailable, clock.GetUtcNow(), reason);
            LogFailure(logger, Source, LogsQueryScanResultsRunner.ReasonName(reason));
            throw;
        }
        finally
        {
            querySlots.Release();
        }
    }

    public void Dispose()
    {
        querySlots.Dispose();
        probeLock.Dispose();
    }

    [LoggerMessage(Level = LogLevel.Information, Message = "Scan results read from {Source}: {RowCount} rows, {RejectedCount} rejected.")]
    private static partial void LogRead(ILogger logger, string source, int rowCount, int rejectedCount);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Scan results from {Source} unavailable: {Reason}.")]
    private static partial void LogFailure(ILogger logger, string source, string reason);

    private sealed record CacheEntry(IReadOnlyList<RecordedDrill> Drills, DateTimeOffset ExpiresAt);
}
