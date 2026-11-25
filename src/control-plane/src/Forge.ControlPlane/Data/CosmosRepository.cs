using System.Net;
using System.Runtime.CompilerServices;
using Microsoft.Azure.Cosmos;
using Microsoft.Azure.Cosmos.Linq;

namespace Forge.ControlPlane.Data;

/// <summary>An item and the ETag it had when it was read.</summary>
/// <param name="Item">The item.</param>
/// <param name="ETag">
/// The item's version. Pass it back to <see cref="CosmosRepository.UpdateAsync{T}"/> so the update is refused when
/// someone else changed the item in between.
/// </param>
public sealed record ETagged<T>(T Item, string ETag);

/// <summary>
/// Generic Cosmos DB repository providing CRUD, LINQ query, and pagination support.
/// An update is optimistic only when the caller passes the ETag it read (see <see cref="GetWithETagAsync{T}"/>);
/// without one it replaces whatever is there.
/// </summary>
public sealed class CosmosRepository
{
    private readonly Func<string, Container> _containerFor;

    public CosmosRepository(CosmosContainerFactory factory)
        : this(factory.GetContainer)
    {
    }

    /// <summary>Takes the containers from a function, so a test can use this repository without an account.</summary>
    internal CosmosRepository(Func<string, Container> containerFor)
    {
        _containerFor = containerFor;
    }

    /// <summary>Read a single item by ID and partition key.</summary>
    public async Task<T?> GetAsync<T>(string containerName, string id, PartitionKey partitionKey, CancellationToken ct = default)
    {
        var found = await GetWithETagAsync<T>(containerName, id, partitionKey, ct);
        return found is null ? default : found.Item;
    }

    /// <summary>
    /// Read a single item by ID and partition key together with its ETag, or <see langword="null"/> when there is
    /// no such item. Read-then-update callers pass the ETag to <see cref="UpdateAsync{T}"/>.
    /// </summary>
    public async Task<ETagged<T>?> GetWithETagAsync<T>(string containerName, string id, PartitionKey partitionKey, CancellationToken ct = default)
    {
        var container = _containerFor(containerName);
        try
        {
            var response = await container.ReadItemAsync<T>(id, partitionKey, cancellationToken: ct);
            return new ETagged<T>(response.Resource, response.ETag);
        }
        catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.NotFound)
        {
            return null;
        }
    }

    /// <summary>Read all items in a container (use sparingly — prefer QueryAsync with filters).</summary>
    public async Task<IReadOnlyList<T>> GetAllAsync<T>(string containerName, CancellationToken ct = default)
    {
        var container = _containerFor(containerName);
        var query = container.GetItemQueryIterator<T>("SELECT * FROM c");
        var results = new List<T>();

        while (query.HasMoreResults)
        {
            var response = await query.ReadNextAsync(ct);
            results.AddRange(response);
        }

        return results;
    }

    /// <summary>Create a new item. Throws if the item already exists.</summary>
    public async Task<T> CreateAsync<T>(string containerName, T item, PartitionKey partitionKey, CancellationToken ct = default)
    {
        var container = _containerFor(containerName);
        var response = await container.CreateItemAsync(item, partitionKey, cancellationToken: ct);
        return response.Resource;
    }

    /// <summary>
    /// Replace an existing item with ETag-based optimistic concurrency.
    /// Pass <paramref name="etag"/> to enforce concurrency; omit for unconditional replace.
    /// </summary>
    public async Task<T> UpdateAsync<T>(string containerName, string id, T item, PartitionKey partitionKey, string? etag = null, CancellationToken ct = default)
    {
        var container = _containerFor(containerName);
        var options = new ItemRequestOptions();

        if (!string.IsNullOrEmpty(etag))
        {
            options.IfMatchEtag = etag;
        }

        var response = await container.ReplaceItemAsync(item, id, partitionKey, options, ct);
        return response.Resource;
    }

    /// <summary>Delete an item by ID and partition key.</summary>
    public async Task DeleteAsync(string containerName, string id, PartitionKey partitionKey, CancellationToken ct = default) =>
        await DeleteItemAsync(containerName, id, partitionKey, etag: null, ct);

    /// <summary>Delete an item only if its ETag still matches the version that was read.</summary>
    public async Task DeleteWithETagAsync(
        string containerName,
        string id,
        PartitionKey partitionKey,
        string etag,
        CancellationToken ct = default) =>
        await DeleteItemAsync(containerName, id, partitionKey, etag, ct);

    private async Task DeleteItemAsync(
        string containerName,
        string id,
        PartitionKey partitionKey,
        string? etag,
        CancellationToken ct)
    {
        var container = _containerFor(containerName);
        var options = etag is null ? null : new ItemRequestOptions { IfMatchEtag = etag };
        try
        {
            await container.DeleteItemAsync<object>(id, partitionKey, options, ct);
        }
        catch (CosmosException ex) when (ex.StatusCode == HttpStatusCode.NotFound)
        {
            // Idempotent — already deleted
        }
    }

    /// <summary>Execute a LINQ query against a container.</summary>
    public async Task<IReadOnlyList<T>> QueryAsync<T>(
        string containerName,
        Func<IQueryable<T>, IQueryable<T>> queryBuilder,
        CancellationToken ct = default)
    {
        var container = _containerFor(containerName);
        var queryable = container.GetItemLinqQueryable<T>();
        var filtered = queryBuilder(queryable);
        var iterator = filtered.ToFeedIterator();

        var results = new List<T>();
        while (iterator.HasMoreResults)
        {
            var response = await iterator.ReadNextAsync(ct);
            results.AddRange(response);
        }

        return results;
    }

    /// <summary>Paginated query returning items and a continuation token.</summary>
    public async Task<(IReadOnlyList<T> Items, string? ContinuationToken)> QueryPagedAsync<T>(
        string containerName,
        string query,
        int pageSize,
        string? continuationToken = null,
        CancellationToken ct = default)
    {
        var container = _containerFor(containerName);
        var options = new QueryRequestOptions { MaxItemCount = pageSize };
        var iterator = container.GetItemQueryIterator<T>(query, continuationToken, options);

        var results = new List<T>();
        string? nextToken = null;

        if (iterator.HasMoreResults)
        {
            var response = await iterator.ReadNextAsync(ct);
            results.AddRange(response);
            nextToken = response.ContinuationToken;
        }

        return (results, nextToken);
    }
}
