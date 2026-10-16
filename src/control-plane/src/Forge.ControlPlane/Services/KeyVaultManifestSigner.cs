using Azure.Core;
using Azure.Security.KeyVault.Keys;
using Azure.Security.KeyVault.Keys.Cryptography;

namespace Forge.ControlPlane.Services;

/// <summary>
/// Signs manifest hashes with the ECC P-256 key in the platform Key Vault
/// (<c>forge-manifest-signing</c>, provisioned by <c>control-plane.bicep</c>).
/// The private key never leaves the HSM — signing is a remote operation.
/// </summary>
public sealed class KeyVaultManifestSigner : IManifestSigner, IDisposable
{
    private readonly SemaphoreSlim _initLock = new(1, 1);
    private readonly KeyClient _keyClient;
    private readonly TokenCredential _credential;
    private readonly string _keyName;

    private CryptographyClient? _cryptoClient;
    private string? _keyId;

    public KeyVaultManifestSigner(Uri keyVaultUri, string keyName, TokenCredential credential)
    {
        ArgumentNullException.ThrowIfNull(keyVaultUri);
        ArgumentException.ThrowIfNullOrWhiteSpace(keyName);
        ArgumentNullException.ThrowIfNull(credential);

        _keyClient = new KeyClient(keyVaultUri, credential);
        _credential = credential;
        _keyName = keyName;
    }

    public async Task<SignResult> SignAsync(byte[] contentHash, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(contentHash);

        var (crypto, keyId) = await GetOrCreateCryptoClientAsync(ct).ConfigureAwait(false);
        var result = await crypto.SignAsync(SignatureAlgorithm.ES256, contentHash, ct).ConfigureAwait(false);
        return new SignResult(Convert.ToBase64String(result.Signature), "ES256", keyId);
    }

    private async Task<(CryptographyClient Client, string KeyId)> GetOrCreateCryptoClientAsync(CancellationToken ct)
    {
        if (_cryptoClient is not null && _keyId is not null)
            return (_cryptoClient, _keyId);

        await _initLock.WaitAsync(ct).ConfigureAwait(false);
        try
        {
            if (_cryptoClient is not null && _keyId is not null)
                return (_cryptoClient, _keyId);

            var key = await _keyClient.GetKeyAsync(_keyName, cancellationToken: ct).ConfigureAwait(false);
            _keyId = key.Value.Key.Id;
            _cryptoClient = new CryptographyClient(new Uri(_keyId), _credential);
            return (_cryptoClient, _keyId);
        }
        finally
        {
            _initLock.Release();
        }
    }

    public void Dispose() => _initLock.Dispose();
}
