using Microsoft.Extensions.Diagnostics.HealthChecks;

namespace Forge.ControlPlane.Data;

/// <summary>
/// Readiness check: a replica takes traffic only once Cosmos DB answers with its credentials.
/// Registered outside demo mode and served at <c>/health/ready</c>. A thrown exception is reported
/// as Unhealthy by the health-check service.
/// </summary>
public sealed class CosmosReadinessCheck(CosmosContainerFactory factory) : IHealthCheck
{
    public async Task<HealthCheckResult> CheckHealthAsync(HealthCheckContext context, CancellationToken cancellationToken = default)
    {
        await factory.PingAsync(cancellationToken);
        return HealthCheckResult.Healthy("Cosmos DB account reachable.");
    }
}
