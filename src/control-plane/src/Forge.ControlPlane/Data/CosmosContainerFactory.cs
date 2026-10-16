using System.Collections.Frozen;
using Microsoft.Azure.Cosmos;

namespace Forge.ControlPlane.Data;

/// <summary>
/// Initializes and provides access to the Cosmos DB containers used by the Forge control plane.
/// Containers are created on first use with the appropriate partition key.
/// </summary>
public sealed class CosmosContainerFactory : IAsyncDisposable
{
    private readonly CosmosClient _client;
    private readonly string _databaseName;
    private Database? _database;

    // Bicep deploys every container: src/control-plane/infra/control-plane.bicep in Azure and
    // src/bicep/foundation/dev-data-plane/main.bicep for the dev data plane. Both lists must match this one
    // (CosmosContainerParityTests): CreateContainerIfNotExistsAsync rejects a different partition key, and
    // signed in with Entra ID it can't create a missing container, so any drift breaks startup.
    private static readonly FrozenDictionary<string, string> ContainerPartitionKeys = new Dictionary<string, string>
    {
        // InitializeAsync still calls CreateContainerIfNotExistsAsync, as an idempotent check.
        ["catalogs"] = "/type",
        ["customers"] = "/customerId",
        ["manifests"] = "/customerId",
        ["scenarios"] = "/scenarioId",
        ["cells"] = "/customerId",
        ["operations"] = "/customerId",
        ["plugins"] = "/cellId",
        ["recoveries"] = "/customerId",
    }.ToFrozenDictionary(StringComparer.Ordinal);

    public CosmosContainerFactory(CosmosClient client, string databaseName)
    {
        _client = client;
        _databaseName = databaseName;
    }

    /// <summary>Ensures the database and all of its containers exist.</summary>
    public async Task InitializeAsync(CancellationToken ct = default)
    {
        var dbResponse = await _client.CreateDatabaseIfNotExistsAsync(_databaseName, cancellationToken: ct);
        _database = dbResponse.Database;

        foreach (var (name, partitionKey) in ContainerPartitionKeys)
        {
            await _database.CreateContainerIfNotExistsAsync(
                new ContainerProperties(name, partitionKey),
                cancellationToken: ct);
        }
    }

    /// <summary>Gets a container by name. Call <see cref="InitializeAsync"/> first.</summary>
    public Container GetContainer(string containerName)
    {
        if (_database is null)
            throw new InvalidOperationException("CosmosContainerFactory has not been initialized. Call InitializeAsync first.");

        if (!ContainerPartitionKeys.ContainsKey(containerName))
            throw UnknownContainer(containerName);

        return _database.GetContainer(containerName);
    }

    /// <summary>
    /// The partition key path of a container, such as <c>/customerId</c>. Anything else that writes to these
    /// containers (the dev seeder) reads it from here, so it can't drift from what Bicep deploys.
    /// </summary>
    /// <exception cref="ArgumentException">The container isn't one of the control plane's.</exception>
    public static string PartitionKeyPathFor(string containerName) =>
        ContainerPartitionKeys.TryGetValue(containerName, out var path) ? path : throw UnknownContainer(containerName);

    private static ArgumentException UnknownContainer(string containerName) =>
        new($"Unknown container '{containerName}'. Valid containers: {string.Join(", ", ContainerPartitionKeys.Keys)}", nameof(containerName));

    /// <summary>Returns the set of known container names.</summary>
    public IReadOnlyCollection<string> ContainerNames => ContainerPartitionKeys.Keys;

    /// <summary>Every container the control plane uses, mapped to its partition key path.</summary>
    public static IReadOnlyDictionary<string, string> PartitionKeyPaths => ContainerPartitionKeys;

    /// <summary>
    /// Reads the account properties — a metadata call that costs no RUs — to prove the endpoint is
    /// reachable and the credential is accepted.
    /// </summary>
    public Task PingAsync(CancellationToken cancellationToken = default) =>
        _client.ReadAccountAsync().WaitAsync(cancellationToken);

    public ValueTask DisposeAsync()
    {
        _client.Dispose();
        return ValueTask.CompletedTask;
    }
}
