using System.Text.Json;
using Azure;
using Azure.Storage.Blobs;
using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Loads partner brand packages from a blob container as JSON. Each partner
/// brand is stored at <c>brands/{partnerId}.json</c> and is cached in-process
/// for <see cref="BlobPartnerBrandOptions.CacheTtl"/>.
///
/// Layer: data-access (repository). Holds zero business rules; pure I/O.
/// </summary>
public sealed partial class BlobPartnerBrandRepository : IPartnerBrandRepository
{
    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);
    private readonly BlobContainerClient _container;
    private readonly ILogger<BlobPartnerBrandRepository> _log;
    private readonly TimeProvider _time;
    private readonly TimeSpan _cacheTtl;
    private readonly Dictionary<string, CachedBrand> _cache = new(StringComparer.Ordinal);

    // Guards the cache dictionary only; the blob download happens outside it.
    private readonly Lock _cacheLock = new();

    public BlobPartnerBrandRepository(
        BlobContainerClient container,
        BlobPartnerBrandOptions options,
        ILogger<BlobPartnerBrandRepository> log,
        TimeProvider timeProvider)
    {
        _container = container ?? throw new ArgumentNullException(nameof(container));
        _log = log;
        _time = timeProvider;
        _cacheTtl = options.CacheTtl;
    }

    public async Task<BrandPackage?> GetBrandAsync(string partnerId, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(partnerId);

        if (TryGetCached(partnerId, out var cached))
        {
            return cached;
        }

        var blobName = $"brands/{partnerId}.json";
        var blob = _container.GetBlobClient(blobName);

        try
        {
            var response = await blob.DownloadContentAsync(ct).ConfigureAwait(false);
            var brand = JsonSerializer.Deserialize<BrandPackage>(
                response.Value.Content.ToStream(), JsonOptions);
            SetCache(partnerId, brand);
            LogBrandLoaded(partnerId, blobName);
            return brand;
        }
        catch (RequestFailedException ex) when (ex.Status == 404)
        {
            // Expected miss — cache the null so we don't hammer storage.
            SetCache(partnerId, null);
            return null;
        }
        catch (JsonException ex)
        {
            LogBrandUnreadable(ex, partnerId);
            return null;
        }
        catch (RequestFailedException ex)
        {
            LogBrandStorageError(ex, partnerId);
            return null;
        }
    }

    private bool TryGetCached(string partnerId, out BrandPackage? brand)
    {
        lock (_cacheLock)
        {
            if (_cache.TryGetValue(partnerId, out var entry) &&
                entry.ExpiresAt > _time.GetUtcNow())
            {
                brand = entry.Brand;
                return true;
            }
        }

        brand = null;
        return false;
    }

    private void SetCache(string partnerId, BrandPackage? brand)
    {
        lock (_cacheLock)
        {
            _cache[partnerId] = new CachedBrand(brand, _time.GetUtcNow().Add(_cacheTtl));
        }
    }

    private readonly record struct CachedBrand(BrandPackage? Brand, DateTimeOffset ExpiresAt);

    [LoggerMessage(Level = LogLevel.Debug, Message = "Loaded partner brand {PartnerId} from blob {BlobName}")]
    private partial void LogBrandLoaded(string partnerId, string blobName);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Failed to deserialize partner brand {PartnerId} from blob — falling back to catalog brand")]
    private partial void LogBrandUnreadable(Exception exception, string partnerId);

    [LoggerMessage(Level = LogLevel.Warning, Message = "Blob storage error fetching partner brand {PartnerId} — falling back to catalog brand")]
    private partial void LogBrandStorageError(Exception exception, string partnerId);
}

/// <summary>Configuration for <see cref="BlobPartnerBrandRepository"/>.</summary>
public sealed class BlobPartnerBrandOptions
{
    /// <summary>Container name. Default: <c>partner-brand-packages</c>.</summary>
    public string ContainerName { get; set; } = "partner-brand-packages";

    /// <summary>How long to cache a brand package in-process. Default: 5 minutes.</summary>
    public TimeSpan CacheTtl { get; set; } = TimeSpan.FromMinutes(5);
}
