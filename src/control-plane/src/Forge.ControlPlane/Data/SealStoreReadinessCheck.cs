using Azure.Storage.Blobs;
using Microsoft.Extensions.Diagnostics.HealthChecks;

namespace Forge.ControlPlane.Data;

/// <summary>
/// Readiness check: a replica takes traffic only once the manifest seal container answers, with the replica's own credential.
/// It reads the container's properties, a read the Storage Blob Data Owner role the seal store already has includes, and never
/// writes, so it creates nothing and sets no legal hold. The template creates the container; a missing one is a fault the
/// check reports. Registered outside demo mode and served at <c>/health/ready</c>.
/// </summary>
/// <remarks>
/// An exception is reported as Unhealthy, with a description that names the exception type and nothing the service said: an
/// Azure SDK message carries the request URL with its query, and a readiness answer must not repeat it. The exception stays on
/// the result for the health-check log. A cancelled probe ends the check instead of being reported.
/// </remarks>
public sealed class SealStoreReadinessCheck(BlobContainerClient container) : IHealthCheck
{
    /// <summary>The container the check reads from.</summary>
    internal Uri ContainerUri => container.Uri;

    public async Task<HealthCheckResult> CheckHealthAsync(HealthCheckContext context, CancellationToken cancellationToken = default)
    {
        try
        {
            await container.GetPropertiesAsync(cancellationToken: cancellationToken).ConfigureAwait(false);
            return HealthCheckResult.Healthy("The manifest seal container answered.");
        }
        catch (Exception exception) when (!cancellationToken.IsCancellationRequested)
        {
            return HealthCheckResult.Unhealthy(
                $"The manifest seal container did not answer ({exception.GetType().Name}).", exception);
        }
    }
}
