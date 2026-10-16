using System.Security.Cryptography;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Forge.ControlPlane.Seed;

/// <summary>
/// Loads, validates, and snapshots dev seed files. Supports idempotent
/// round-trip: load → snapshot → load produces byte-identical output.
/// </summary>
public static partial class SeedLoader
{
    private static readonly JsonSerializerOptions SerializerOptions = new()
    {
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
        WriteIndented = true,
        DefaultIgnoreCondition = System.Text.Json.Serialization.JsonIgnoreCondition.Never,
    };

    // Matches Key Vault / Managed HSM URIs across commercial, gov, China, and Germany sovereign clouds
    [GeneratedRegex(@"https://[A-Za-z0-9-]+\.(vault|managedhsm)\.(azure\.net|azure\.cn|usgovcloudapi\.net|microsoftazure\.de)/[^""\s]*", RegexOptions.IgnoreCase)]
    private static partial Regex KeyVaultUriPattern();

    [GeneratedRegex(@"/providers/Microsoft\.KeyVault/[^""\s]*", RegexOptions.IgnoreCase)]
    private static partial Regex KeyVaultArmRefPattern();

    private const string RedactedPlaceholder = "REDACTED-KV-REF";

    /// <summary>Load a seed document from a JSON file.</summary>
    public static async Task<SeedDocument> LoadAsync(string filePath, CancellationToken ct = default)
    {
        if (!File.Exists(filePath))
            throw new FileNotFoundException($"Seed file not found: {filePath}", filePath);

        await using var stream = File.OpenRead(filePath);
        var doc = await JsonSerializer.DeserializeAsync<SeedDocument>(stream, SerializerOptions, ct)
            ?? throw new InvalidOperationException($"Failed to deserialize seed file: {filePath}");

        if (doc.SchemaVersion != "1.0")
            throw new InvalidOperationException(
                $"Unsupported schema version '{doc.SchemaVersion}'. Expected '1.0'.");

        return doc;
    }

    /// <summary>
    /// Serialize a seed document to a JSON file (snapshot).
    /// Key Vault references are redacted by default to keep snapshots safe to commit;
    /// pass <paramref name="includeKeyVaultRefs"/>=true only when the target expressly needs the live URIs.
    /// </summary>
    public static async Task SnapshotAsync(
        SeedDocument document,
        string filePath,
        bool includeKeyVaultRefs = false,
        CancellationToken ct = default)
    {
        var directory = Path.GetDirectoryName(filePath);
        if (!string.IsNullOrEmpty(directory))
            Directory.CreateDirectory(directory);

        if (includeKeyVaultRefs)
        {
            await using var stream = File.Create(filePath);
            await JsonSerializer.SerializeAsync(stream, document, SerializerOptions, ct);
            return;
        }

        var json = JsonSerializer.Serialize(document, SerializerOptions);
        var redacted = RedactKeyVaultReferences(json);
        await File.WriteAllTextAsync(filePath, redacted, ct);
    }

    /// <summary>Serialize a seed document to a JSON byte array.</summary>
    public static byte[] SerializeToBytes(SeedDocument document)
        => JsonSerializer.SerializeToUtf8Bytes(document, SerializerOptions);

    /// <summary>Compute SHA-256 hash of the canonical serialized form.</summary>
    public static string ComputeHash(SeedDocument document)
    {
        var bytes = SerializeToBytes(document);
        var hash = SHA256.HashData(bytes);
        return Convert.ToHexStringLower(hash);
    }

    /// <summary>Redact Key Vault URIs and Microsoft.KeyVault ARM refs from a JSON string.</summary>
    internal static string RedactKeyVaultReferences(string json)
    {
        var step1 = KeyVaultUriPattern().Replace(json, RedactedPlaceholder);
        return KeyVaultArmRefPattern().Replace(step1, RedactedPlaceholder);
    }
}
