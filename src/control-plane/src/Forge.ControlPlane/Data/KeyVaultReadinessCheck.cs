using Azure.Security.KeyVault.Keys;
using Microsoft.Extensions.Diagnostics.HealthChecks;

namespace Forge.ControlPlane.Data;

/// <summary>
/// Readiness check: a replica takes traffic only once Key Vault answers, with the replica's own credential, for the manifest
/// signing key. It reads the key's metadata, the call <c>KeyVaultManifestSigner</c> makes before its first signature, and never
/// signs, so the Key Vault Crypto User role the signer already has is enough. Registered outside demo mode and served at
/// <c>/health/ready</c>.
/// </summary>
/// <remarks>
/// An exception is reported as Unhealthy, with a description that names the exception type and nothing the service said: an
/// Azure SDK message carries the request URL with its query, and a readiness answer must not repeat it. The exception stays on
/// the result for the health-check log. A cancelled probe ends the check instead of being reported.
/// </remarks>
public sealed class KeyVaultReadinessCheck(KeyClient client, string keyName) : IHealthCheck
{
    /// <summary>The vault the check reads from.</summary>
    internal Uri VaultUri => client.VaultUri;

    /// <summary>The key the check reads.</summary>
    internal string KeyName => keyName;

    public async Task<HealthCheckResult> CheckHealthAsync(HealthCheckContext context, CancellationToken cancellationToken = default)
    {
        try
        {
            await client.GetKeyAsync(keyName, cancellationToken: cancellationToken).ConfigureAwait(false);
            return HealthCheckResult.Healthy("Key Vault answered for the manifest signing key.");
        }
        catch (Exception exception) when (!cancellationToken.IsCancellationRequested)
        {
            return HealthCheckResult.Unhealthy(
                $"Key Vault did not answer for the manifest signing key ({exception.GetType().Name}).", exception);
        }
    }
}
