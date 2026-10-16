namespace Forge.ControlPlane.Services;

/// <summary>Service for Azure infrastructure discovery and classification.</summary>
public interface IInfrastructureDiscoveryService
{
    /// <summary>Discovers Forge-shaped resource groups and returns scan totals, classifications, and discovery time as JSON.</summary>
    /// <param name="subscriptionId">Azure subscription id to scan.</param>
    /// <param name="resourceGroup">Optional resource group name fragment to filter discovered groups.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="subscriptionId"/> is blank.</exception>
    Task<object> DiscoverAsync(string subscriptionId, string? resourceGroup = null, CancellationToken ct = default);

    /// <summary>Returns regional compute and storage capacity totals, used amounts, available amounts, and utilization percentages as JSON.</summary>
    /// <param name="region">Azure region to assess.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="region"/> is blank.</exception>
    Task<object> GetCapacityAsync(string region, CancellationToken ct = default);

    /// <summary>Classifies one Azure resource id and returns its data classification, recovery priority, and Forge role as JSON.</summary>
    /// <param name="resourceId">Azure resource id to classify.</param>
    /// <param name="ct">Cancels the request.</param>
    /// <exception cref="ArgumentException"><paramref name="resourceId"/> is blank.</exception>
    Task<object> ClassifyAsync(string resourceId, CancellationToken ct = default);
}
