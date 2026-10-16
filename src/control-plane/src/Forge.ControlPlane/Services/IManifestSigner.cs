namespace Forge.ControlPlane.Services;

/// <summary>
/// Signs the SHA-256 hash of a canonicalised manifest payload.
/// Production: Azure Key Vault (ES256 over ECC P-256). Dev: HMAC fallback.
/// </summary>
public interface IManifestSigner
{
    /// <summary>Signs a SHA-256 content hash and returns the signature, algorithm, and verification key id.</summary>
    /// <param name="contentHash">SHA-256 hash bytes for the canonical manifest payload.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentNullException"><paramref name="contentHash"/> is <see langword="null"/>.</exception>
    Task<SignResult> SignAsync(byte[] contentHash, CancellationToken ct = default);
}

/// <summary>Result of a manifest signing operation.</summary>
/// <param name="SignatureBase64">Base64-encoded raw signature bytes.</param>
/// <param name="Algorithm">Signing algorithm identifier (e.g. <c>ES256</c>).</param>
/// <param name="KeyId">Key identifier the signature can be verified against (KV key URI with version, or sentinel value in dev).</param>
public record SignResult(string SignatureBase64, string Algorithm, string KeyId);
