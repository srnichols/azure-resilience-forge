namespace Forge.ControlPlane.Services;

/// <summary>
/// Persists a signed manifest payload to an immutable (WORM) store.
/// Real deployments use <see cref="BlobManifestSealStore"/> with Azure Blob Storage,
/// version-level immutability, and a legal hold per blob. Demo mode uses
/// <see cref="InMemoryManifestSealStore"/>, which keeps seals only in memory.
/// </summary>
public interface IManifestSealStore
{
    /// <summary>
    /// Persists one signed manifest payload and returns the immutable seal location and timestamp. A manifest is
    /// sealed at most once: the store refuses a second seal for the same manifest.
    /// </summary>
    /// <param name="manifestId">Manifest id used to address the sealed payload.</param>
    /// <param name="payload">Canonical manifest payload bytes that were signed.</param>
    /// <param name="signature">Signature metadata produced for <paramref name="payload"/>.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="manifestId"/> is blank.</exception>
    /// <exception cref="ArgumentNullException"><paramref name="payload"/> or <paramref name="signature"/> is <see langword="null"/>.</exception>
    /// <exception cref="ConflictException">The store already holds a seal for this manifest.</exception>
    Task<SealResult> SealAsync(string manifestId, byte[] payload, SignResult signature, CancellationToken ct = default);
}

/// <summary>Result of a manifest seal operation.</summary>
/// <param name="SealUri">URI of the sealed payload (blob URI in prod, <c>memory://...</c> in dev).</param>
/// <param name="SealedAt">UTC timestamp the seal was written.</param>
public record SealResult(string SealUri, DateTimeOffset SealedAt);
