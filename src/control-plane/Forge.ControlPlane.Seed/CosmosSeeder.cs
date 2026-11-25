using Azure.Identity;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Forge.ControlPlane.Data;
using Microsoft.Azure.Cosmos;

namespace Forge.ControlPlane.Seed;

/// <summary>
/// Upserts seed documents into a live Cosmos DB account.
/// Uses AzureCliCredential for local developer auth (key-less).
/// </summary>
public sealed partial class CosmosSeeder : IAsyncDisposable
{
    private readonly CosmosClient _client;
    private readonly Database _database;

    /// <summary>
    /// The container each seed collection goes to, and any field a document needs before it fits there. The
    /// partition key path comes from <see cref="CosmosContainerFactory"/>, the app's copy of what Bicep deploys.
    /// </summary>
    private static readonly Dictionary<string, SeedTarget> EntityMap = new(StringComparer.Ordinal)
    {
        // Customers are partitioned by their own id.
        ["customers"] = new("customers", doc => doc["customerId"] = RequiredString(doc, "id", "customers")),
        ["cells"] = new("cells"),
        ["drReports"] = new("operations"),
        ["manifests"] = new("manifests"),
        ["pluginRegistrations"] = new("plugins"),
        // Agents have no container of their own: they're stored in catalogs, which is partitioned by
        // document type, and the slug is the document id.
        ["agents"] = new("catalogs", doc =>
        {
            doc["type"] = "agent";
            if (doc["id"] is null && doc["slug"] is not null)
                doc["id"] = doc["slug"]!.GetValue<string>();
        }),
    };

    /// <param name="Container">The Cosmos container the documents are written to.</param>
    /// <param name="Prepare">Adds or changes fields so a document fits the container; null when none are needed.</param>
    private sealed record SeedTarget(string Container, Action<JsonObject>? Prepare = null);

    private static readonly JsonSerializerOptions CamelCaseOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        WriteIndented = false,
    };

    private CosmosSeeder(CosmosClient client, Database database)
    {
        _client = client;
        _database = database;
    }

    /// <summary>Source of a resolved configuration value (for logging).</summary>
    public enum ResolutionSource
    {
        /// <summary>Value came from an explicit CLI argument (--cosmos-account / --cosmos-database).</summary>
        CliArg,
        /// <summary>Value came from environment variable (FORGE_COSMOS_ACCOUNT / FORGE_COSMOS_DATABASE).</summary>
        EnvVar,
        /// <summary>Value came from the built-in non-prod fallback default.</summary>
        Default,
    }

    /// <summary>Default Cosmos database name used when no arg or env var is supplied.</summary>
    public const string DefaultDatabaseName = "forge-control-plane";

    /// <summary>
    /// Resolve account name + provenance from an explicit argument or environment variable.
    /// Internal for unit testing; safe to call with null values and throws when both are absent.
    /// </summary>
    internal static (string Value, ResolutionSource Source) ResolveAccountName(string? argValue, string? envValue)
    {
        if (!string.IsNullOrWhiteSpace(argValue))
        {
            return (argValue, ResolutionSource.CliArg);
        }

        if (!string.IsNullOrWhiteSpace(envValue))
        {
            return (envValue, ResolutionSource.EnvVar);
        }

        throw new InvalidOperationException(
            "A Cosmos account name is required for dev seed operations. Pass --cosmos-account or set FORGE_COSMOS_ACCOUNT.");
    }

    /// <summary>
    /// Resolve database name + provenance from (in order): explicit arg, env var, default.
    /// Internal for unit testing; safe to call with null env vars.
    /// </summary>
    internal static (string Value, ResolutionSource Source) ResolveDatabaseName(string? argValue, string? envValue)
        => Resolve(argValue, envValue, DefaultDatabaseName);

    private static (string Value, ResolutionSource Source) Resolve(string? argValue, string? envValue, string fallback)
    {
        if (!string.IsNullOrWhiteSpace(argValue)) return (argValue, ResolutionSource.CliArg);
        if (!string.IsNullOrWhiteSpace(envValue)) return (envValue, ResolutionSource.EnvVar);
        return (fallback, ResolutionSource.Default);
    }

    /// <summary>
    /// Returns true if the given Cosmos account or database name appears to target a production resource.
    /// Defensive check: even though the CLI gates target at local|dev, the account could still be
    /// pointed at prod via env var or arg. We fail-loud instead of silently writing to prod.
    /// </summary>
    internal static bool LooksLikeProductionTarget(string accountName, string databaseName)
    {
        var combined = $"{accountName} {databaseName}".ToLowerInvariant();
        return ProductionToken().IsMatch(combined);
    }

    // Whole tokens "prod" or "production" (hyphen-, dot-, underscore- or space-delimited);
    // not "product" or "approved".
    [GeneratedRegex(@"(^|[-_.\s])(prod|production)([-_.\s]|$)")]
    private static partial Regex ProductionToken();

    /// <summary>
    /// Connect to Cosmos DB.
    /// The account name is required as an explicit parameter or environment variable. The database name
    /// may use its non-production fallback.
    /// Env vars: FORGE_COSMOS_ACCOUNT, FORGE_COSMOS_DATABASE.
    /// Uses AzureCliCredential (keyless — works with logged-in az CLI identity).
    /// Refuses to connect when the resolved account or database name suggests a production target.
    /// </summary>
    public static async Task<CosmosSeeder> ConnectAsync(
        string? accountName = null,
        string? databaseName = null,
        CancellationToken ct = default)
    {
        var envAccount = Environment.GetEnvironmentVariable("FORGE_COSMOS_ACCOUNT");
        var envDatabase = Environment.GetEnvironmentVariable("FORGE_COSMOS_DATABASE");

        var (resolvedAccount, accountSource) = ResolveAccountName(accountName, envAccount);
        var (resolvedDatabase, databaseSource) = ResolveDatabaseName(databaseName, envDatabase);

        Console.WriteLine($"  Cosmos account:  {resolvedAccount}  (source: {accountSource})");
        Console.WriteLine($"  Cosmos database: {resolvedDatabase}  (source: {databaseSource})");

        if (LooksLikeProductionTarget(resolvedAccount, resolvedDatabase))
        {
            throw new InvalidOperationException(
                $"Refusing to seed a production-looking target: account='{resolvedAccount}', database='{resolvedDatabase}'. " +
                "Seed operations are restricted to local|dev. Override the --cosmos-account / --cosmos-database CLI flags " +
                "or FORGE_COSMOS_ACCOUNT / FORGE_COSMOS_DATABASE env vars with a non-prod target.");
        }

        var endpoint = $"https://{resolvedAccount}.documents.azure.com:443/";

        Console.WriteLine($"  Connecting to {resolvedAccount} via AzureCliCredential...");
        var credential = new AzureCliCredential();
        var client = new CosmosClient(endpoint, credential, new CosmosClientOptions
        {
            SerializerOptions = new CosmosSerializationOptions
            {
                PropertyNamingPolicy = CosmosPropertyNamingPolicy.CamelCase,
            },
        });

        var db = client.GetDatabase(resolvedDatabase);
        await db.ReadAsync(cancellationToken: ct);
        Console.WriteLine($"  Connected to Cosmos DB: {resolvedDatabase}");

        return new CosmosSeeder(client, db);
    }

    /// <summary>Upsert all entities from a seed document into Cosmos containers.</summary>
    public async Task<SeedResult> UpsertAsync(SeedDocument doc, CancellationToken ct = default)
    {
        var result = new SeedResult();
        var json = JsonSerializer.Serialize(doc, CamelCaseOptions);
        var root = JsonNode.Parse(json)!.AsObject();

        foreach (var (entityKey, target) in EntityMap)
        {
            if (root[entityKey] is not JsonArray items || items.Count == 0)
                continue;

            var container = _database.GetContainer(target.Container);
            Console.WriteLine($"  Upserting {items.Count} {entityKey} → {target.Container}...");

            foreach (var item in items)
            {
                if (item is not JsonObject obj)
                    continue;

                // Detach from parent array so we can serialize independently
                var copy = JsonNode.Parse(obj.ToJsonString())!.AsObject();
                var partitionKeyValue = PreparePartitionKey(entityKey, copy);

                try
                {
                    using var stream = new MemoryStream(System.Text.Encoding.UTF8.GetBytes(copy.ToJsonString()));
                    await container.UpsertItemStreamAsync(stream, new PartitionKey(partitionKeyValue), cancellationToken: ct);
                    result.Upserted++;
                }
                catch (CosmosException ex)
                {
                    var id = copy["id"]?.GetValue<string>() ?? "unknown";
                    Console.Error.WriteLine($"    WARN: Failed to upsert {entityKey}/{id}: {ex.StatusCode} — {ex.Message}");
                    result.Failed++;
                }
            }
        }

        // memoryEntries are skipped — they belong to OpenBrain, not Cosmos
        if (doc.MemoryEntries.Count > 0)
        {
            Console.WriteLine($"  Skipped {doc.MemoryEntries.Count} memoryEntries (OpenBrain data, not Cosmos)");
            result.Skipped += doc.MemoryEntries.Count;
        }

        return result;
    }

    /// <summary>
    /// Readies a seed document for its container and returns its partition key value: the field the
    /// container's partition key path names. Internal for unit testing.
    /// </summary>
    /// <param name="entityKey">The seed collection the document came from, such as <c>cells</c>.</param>
    /// <param name="doc">The document; <see cref="SeedTarget.Prepare"/> may add or change fields.</param>
    /// <exception cref="InvalidOperationException">The document lacks its partition key field.</exception>
    internal static string PreparePartitionKey(string entityKey, JsonObject doc)
    {
        var target = EntityMap[entityKey];
        target.Prepare?.Invoke(doc);
        // Every container's partition key is a top-level property, such as /customerId.
        var property = CosmosContainerFactory.PartitionKeyPathFor(target.Container).TrimStart('/');
        return RequiredString(doc, property, entityKey);
    }

    /// <summary>The seed collections the seeder writes. Internal for unit testing.</summary>
    internal static IEnumerable<string> EntityKeys => EntityMap.Keys;

    private static string RequiredString(JsonObject doc, string property, string entityKey) =>
        doc[property]?.GetValue<string>()
        ?? throw new InvalidOperationException($"A {entityKey} seed document has no '{property}'.");

    public ValueTask DisposeAsync()
    {
        _client.Dispose();
        return ValueTask.CompletedTask;
    }
}

/// <summary>Result summary from a seed upsert operation.</summary>
public record SeedResult
{
    public int Upserted { get; set; }
    public int Failed { get; set; }
    public int Skipped { get; set; }
    public int Total => Upserted + Failed + Skipped;
}
