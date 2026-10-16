using System.Net;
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
    }

    /// <summary>The container to hand to the repository.</summary>
    public Mock<Container> Container { get; } = new();

    /// <summary>The <c>If-Match</c> ETag of each replace, in the order they were tried; <see langword="null"/> when none was sent.</summary>
    public List<string?> ReplaceETags { get; } = [];

    /// <summary>The items created, in order.</summary>
    public List<object> Created { get; } = [];

    /// <summary>The number of reads, including those of items that aren't there.</summary>
    public int Reads { get; private set; }

    /// <summary>Runs just before a replace is judged, with the key of the item: a test uses it to be the other writer.</summary>
    public Action<PartitionKey, string>? BeforeReplace { get; set; }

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
        _ => throw new NotSupportedException($"The fake container doesn't hold a {item.GetType().Name}."),
    };

    private static CosmosException Failure(HttpStatusCode status) =>
        new($"Cosmos answered {(int)status} {status}.", status, subStatusCode: 0, activityId: "fake-activity", requestCharge: 0);

    private static ItemResponse<T> Response<T>(T item, string etag)
    {
        var response = new Mock<ItemResponse<T>>();
        response.SetupGet(r => r.Resource).Returns(item);
        response.SetupGet(r => r.ETag).Returns(etag);
        return response.Object;
    }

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
    }

    private Task<ItemResponse<T>> Read<T>(PartitionKey partition, string id)
        where T : class
    {
        lock (_gate)
        {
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
            return Task.FromResult(Response(item, etag));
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
            return Task.FromResult(Response(item, etag));
        }
    }
}
