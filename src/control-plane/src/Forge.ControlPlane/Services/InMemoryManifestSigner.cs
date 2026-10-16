using System.Security.Cryptography;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Development-only HMAC-SHA256 signer. NEVER register in production —
/// the key lives in process memory and provides no non-repudiation.
/// </summary>
public sealed class InMemoryManifestSigner : IManifestSigner, IDisposable
{
    private const string AlgorithmId = "HMAC256-DEV";
    private const string DevKeyId = "dev:in-memory";

    private readonly HMACSHA256 _hmac;

    public InMemoryManifestSigner()
    {
        var key = new byte[32];
        RandomNumberGenerator.Fill(key);
        _hmac = new HMACSHA256(key);
    }

    public Task<SignResult> SignAsync(byte[] contentHash, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(contentHash);
        var signature = _hmac.ComputeHash(contentHash);
        return Task.FromResult(new SignResult(Convert.ToBase64String(signature), AlgorithmId, DevKeyId));
    }

    public void Dispose() => _hmac.Dispose();
}
