using Forge.ControlPlane.Models;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Repository for partner brand packages stored outside the catalog (e.g. blob
/// storage). Returns <c>null</c> when no override exists for the partner — the
/// caller must then fall back to the in-catalog <see cref="BrandPackage"/>
/// (or the Forge default). Implementations must never throw for "not found".
/// </summary>
public interface IPartnerBrandRepository
{
    /// <summary>
    /// Fetch a brand package override for a partner. Returns <c>null</c> when
    /// no override is configured.
    /// </summary>
    /// <param name="partnerId">Partner id whose override should be loaded.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException">Blob-backed implementations reject a blank partner id.</exception>
    Task<BrandPackage?> GetBrandAsync(string partnerId, CancellationToken ct = default);
}

/// <summary>
/// No-op implementation used when no external brand store is configured.
/// Always returns <c>null</c> so the caller falls back to the catalog brand.
/// </summary>
public sealed class NullPartnerBrandRepository : IPartnerBrandRepository
{
    /// <inheritdoc />
    public Task<BrandPackage?> GetBrandAsync(string partnerId, CancellationToken ct = default)
        => Task.FromResult<BrandPackage?>(null);
}
