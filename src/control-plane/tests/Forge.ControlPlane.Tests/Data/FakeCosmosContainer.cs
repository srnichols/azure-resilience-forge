using System.Net;
using Forge.ControlPlane.Data;
using Forge.ControlPlane.Models;
using Microsoft.Azure.Cosmos;
using Moq;

namespace Forge.ControlPlane.Tests.Data;

/// <summary>
/// A Cosmos container held in memory, for the partner and module documents of the catalog. It does what the service
/// does that matters here: every write gives the item a new ETag, a replace that carries <c>If-Match</c> is refused
/// with 412 when the item has changed since, and a read or replace of an item that isn't there is a 404. A test can
/// also be the other writer, by changing an item just before the service's own write (<see cref="BeforeReplace"/>).
/// </summary>
internal sealed class FakeCosmosContainer
{
    private readonly object _gate = new();
    private readonly Dictionary<string, (object Item, string ETag)> _items = [];
    private int _versions;

    public FakeCosmosContainer()
    {
        Setup<CapabilityPartner>();
        Setup<CapabilityModule>();
        Setup<CosmosCustomerDocument>();
        Setup<CosmosCellDocument>();
        Setup<CosmosManifestDocument>();
        Setup<CosmosCustomerPartitionRegistryDocument>();
        Setup<CosmosPluginDocument>();
        Setup<CosmosPluginRegistryDocument>();
        Setup<CosmosRecoverySessionDocument>();
        Setup<CosmosRecoveryRegistryDocument>();
        Setup<CosmosOperationDocument>();
        Container
            .Setup(container => container.DeleteItemAsync<object>(
                It.IsAny<string>(),
                It.IsAny<PartitionKey>(),
                It.IsAny<ItemRequestOptions>(),
                It.IsAny<CancellationToken>()))
            .Returns((string id, PartitionKey partition, ItemRequestOptions? options, CancellationToken _) =>
                Delete(partition, id, options));
    }

    /// <summary>The container to hand to the repository.</summary>
    public Mock<Container> Container { get; } = new();

    /// <summary>The <c>If-Match</c> ETag of each replace, in the order they were tried; <see langword="null"/> when none was sent.</summary>
    public List<string?> ReplaceETags { get; } = [];

    /// <summary>The <c>If-Match</c> ETag of each delete, in the order they were tried; <see langword="null"/> when none was sent.</summary>
    public List<string?> DeleteETags { get; } = [];

    /// <summary>The items created, in order.</summary>
    public List<object> Created { get; } = [];

    /// <summary>The number of reads, including those of items that aren't there.</summary>
    public int Reads { get; private set; }

    /// <summary>Runs just before a replace is judged, with the key of the item: a test uses it to be the other writer.</summary>
    public Action<PartitionKey, string>? BeforeReplace { get; set; }

    /// <summary>Runs just before a read, so a test can make one later read unavailable without replacing the SDK method.</summary>
    public Action<PartitionKey, string>? BeforeRead { get; set; }

    /// <summary>Runs just before a delete is judged, so a test can be the other writer.</summary>
    public Action<PartitionKey, string>? BeforeDelete { get; set; }

    /// <summary>Returns a failure after an item has been stored, to model a commit followed by a lost response.</summary>
    public Func<object, Exception?>? FailureAfterCreate { get; set; }

    /// <summary>Returns a failure after an item has been replaced, to model a committed state update with a lost response.</summary>
    public Func<object, Exception?>? FailureAfterReplace { get; set; }

    /// <summary>Returns a failure after an item has been deleted, to model a committed delete with a lost response.</summary>
    public Func<object, Exception?>? FailureAfterDelete { get; set; }

    /// <summary>Stores an item as if it had always been there, with the next ETag.</summary>
    public string Put<T>(PartitionKey partition, string id, T item)
        where T : class
    {
        lock (_gate)
        {
            var etag = NextETag();
            _items[Key(partition, id)] = (item, etag);
            return etag;
        }
    }

    /// <summary>The item as stored now, or <see langword="null"/>.</summary>
    public T? Peek<T>(PartitionKey partition, string id)
        where T : class
    {
        lock (_gate)
        {
            return _items.TryGetValue(Key(partition, id), out var found) ? (T)found.Item : null;
        }
    }

    /// <summary>The ETag the item has now.</summary>
    public string ETagOf(PartitionKey partition, string id)
    {
        lock (_gate)
        {
            return _items[Key(partition, id)].ETag;
        }
    }

    private static string Key(PartitionKey partition, string id) => $"{partition}/{id}";

    private string NextETag() => $"etag-{++_versions}";

    private static string IdOf(object item) => item switch
    {
        CapabilityPartner partner => partner.Id,
        CapabilityModule module => module.Id,
        CosmosCustomerDocument customer => customer.Id,
        CosmosCellDocument cell => cell.Id,
        CosmosManifestDocument manifest => manifest.Id,
        CosmosCustomerPartitionRegistryDocument registry => registry.Id,
        CosmosPluginDocument plugin => plugin.Id,
        CosmosPluginRegistryDocument pluginRegistry => pluginRegistry.Id,
        CosmosRecoverySessionDocument recovery => recovery.Id,
        CosmosRecoveryRegistryDocument recoveryRegistry => recoveryRegistry.Id,
        CosmosOperationDocument operation => operation.Id,
        _ => throw new NotSupportedException($"The fake container doesn't hold a {item.GetType().Name}."),
    };

    private static CosmosException Failure(HttpStatusCode status) =>
        new($"Cosmos answered {(int)status} {status}.", status, subStatusCode: 0, activityId: "fake-activity", requestCharge: 0);

    private static ItemResponse<T> Response<T>(T item, string etag) =>
        new TestItemResponse<T>(item, etag);

    private void Setup<T>()
        where T : class
    {
        Container
            .Setup(c => c.ReadItemAsync<T>(It.IsAny<string>(), It.IsAny<PartitionKey>(), It.IsAny<ItemRequestOptions>(), It.IsAny<CancellationToken>()))
            .Returns((string id, PartitionKey partition, ItemRequestOptions? _, CancellationToken _) => Read<T>(partition, id));

        Container
            .Setup(c => c.ReplaceItemAsync(It.IsAny<T>(), It.IsAny<string>(), It.IsAny<PartitionKey?>(), It.IsAny<ItemRequestOptions>(), It.IsAny<CancellationToken>()))
            .Returns((T item, string id, PartitionKey? partition, ItemRequestOptions? options, CancellationToken _) => Replace(item, partition!.Value, id, options));

        Container
            .Setup(c => c.CreateItemAsync(It.IsAny<T>(), It.IsAny<PartitionKey?>(), It.IsAny<ItemRequestOptions>(), It.IsAny<CancellationToken>()))
            .Returns((T item, PartitionKey? partition, ItemRequestOptions? _, CancellationToken _) => Create(item, partition!.Value));

        Container
            .Setup(c => c.GetItemQueryIterator<T>(It.IsAny<string>(), It.IsAny<string>(), It.IsAny<QueryRequestOptions>()))
            .Returns(() => Query<T>());
    }

    private FeedIterator<T> Query<T>()
        where T : class
    {
        List<T> items;
        lock (_gate)
        {
            items = _items.Values.Select(found => found.Item).OfType<T>().ToList();
        }

        return new TestFeedIterator<T>(items);
    }

    private Task<ItemResponse<object>> Delete(PartitionKey partition, string id, ItemRequestOptions? options)
    {
        lock (_gate)
        {
            DeleteETags.Add(options?.IfMatchEtag);
            BeforeDelete?.Invoke(partition, id);
            var key = Key(partition, id);
            if (!_items.TryGetValue(key, out var found))
            {
                return Task.FromException<ItemResponse<object>>(Failure(HttpStatusCode.NotFound));
            }

            if (options?.IfMatchEtag is { } expected && expected != found.ETag)
            {
                return Task.FromException<ItemResponse<object>>(Failure(HttpStatusCode.PreconditionFailed));
            }

            _items.Remove(key);
            var failure = FailureAfterDelete?.Invoke(found.Item);
            return failure is null
                ? Task.FromResult(Response<object>(new object(), string.Empty))
                : Task.FromException<ItemResponse<object>>(failure);
        }
    }

    private Task<ItemResponse<T>> Read<T>(PartitionKey partition, string id)
        where T : class
    {
        lock (_gate)
        {
            BeforeRead?.Invoke(partition, id);
            Reads++;
            return _items.TryGetValue(Key(partition, id), out var found)
                ? Task.FromResult(Response((T)found.Item, found.ETag))
                : Task.FromException<ItemResponse<T>>(Failure(HttpStatusCode.NotFound));
        }
    }

    private Task<ItemResponse<T>> Replace<T>(T item, PartitionKey partition, string id, ItemRequestOptions? options)
        where T : class
    {
        lock (_gate)
        {
            ReplaceETags.Add(options?.IfMatchEtag);
            BeforeReplace?.Invoke(partition, id);

            if (!_items.TryGetValue(Key(partition, id), out var current))
            {
                return Task.FromException<ItemResponse<T>>(Failure(HttpStatusCode.NotFound));
            }

            if (options?.IfMatchEtag is { } expected && expected != current.ETag)
            {
                return Task.FromException<ItemResponse<T>>(Failure(HttpStatusCode.PreconditionFailed));
            }

            var etag = NextETag();
            _items[Key(partition, id)] = (item, etag);
            var failure = FailureAfterReplace?.Invoke(item);
            return failure is null
                ? Task.FromResult(Response(item, etag))
                : Task.FromException<ItemResponse<T>>(failure);
        }
    }

    private Task<ItemResponse<T>> Create<T>(T item, PartitionKey partition)
        where T : class
    {
        lock (_gate)
        {
            var key = Key(partition, IdOf(item));
            if (_items.ContainsKey(key))
            {
                return Task.FromException<ItemResponse<T>>(Failure(HttpStatusCode.Conflict));
            }

            var etag = NextETag();
            _items[key] = (item, etag);
            Created.Add(item);
            var failure = FailureAfterCreate?.Invoke(item);
            return failure is null
                ? Task.FromResult(Response(item, etag))
                : Task.FromException<ItemResponse<T>>(failure);
        }
    }

    private sealed class TestItemResponse<T>(T resource, string etag) : ItemResponse<T>
    {
        public override T Resource => resource;
        public override string ETag => etag;
    }

    private sealed class TestFeedIterator<T>(IReadOnlyList<T> items) : FeedIterator<T>
    {
        private bool _hasMore = true;

        public override bool HasMoreResults => _hasMore;

        public override Task<FeedResponse<T>> ReadNextAsync(CancellationToken cancellationToken = default)
        {
            cancellationToken.ThrowIfCancellationRequested();
            _hasMore = false;
            return Task.FromResult<FeedResponse<T>>(new TestFeedResponse<T>(items));
        }
    }

    private sealed class TestFeedResponse<T>(IReadOnlyList<T> items) : FeedResponse<T>
    {
        public override string? ContinuationToken => null;
        public override int Count => items.Count;
        public override string IndexMetrics => string.Empty;
        public override Headers Headers { get; } = new();
        public override IEnumerable<T> Resource => items;
        public override HttpStatusCode StatusCode => HttpStatusCode.OK;
        public override CosmosDiagnostics Diagnostics => null!;
        public override IEnumerator<T> GetEnumerator() => items.GetEnumerator();
    }
}
