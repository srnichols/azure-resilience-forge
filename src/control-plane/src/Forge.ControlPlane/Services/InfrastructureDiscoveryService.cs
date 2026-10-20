namespace Forge.ControlPlane.Services;

/// <summary>
/// Azure infrastructure discovery service that scans rg-forge-* resource group patterns,
/// classifies resources, and computes capacity utilization per region.
/// In-memory implementation simulates ARM scan responses.
/// </summary>
public sealed class InfrastructureDiscoveryService : IInfrastructureDiscoveryService
{
    // Simulated resource group classifications, in display order
    private static readonly (string Name, string Classification)[] ResourceGroupPatterns =
    [
        ("rg-forge-cell", "cell-core"),
        ("rg-forge-hub", "hub"),
        ("rg-forge-sentinel", "sentinel"),
        ("rg-forge-plugin", "plugin"),
        ("rg-forge-openai", "openai"),
        ("rg-forge-purview", "purview"),
    ];

    private readonly TimeProvider _time;

    public InfrastructureDiscoveryService(TimeProvider timeProvider)
    {
        _time = timeProvider;
    }

    public Task<object> DiscoverAsync(string subscriptionId, string? resourceGroup = null, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(subscriptionId);

        // Simulate ARM resource group scan for rg-forge-* patterns
        var discoveredGroups = ResourceGroupPatterns
            .Where(rg => resourceGroup is null || rg.Name.Contains(resourceGroup, StringComparison.OrdinalIgnoreCase))
            .Select(rg => new
            {
                Name = $"{rg.Name}-prod-eastus2",
                rg.Classification,
                ResourceCount = ClassifyResourceCount(rg.Classification),
                Location = "eastus2",
            })
            .ToList();

        return Task.FromResult<object>(new
        {
            SubscriptionId = subscriptionId,
            ResourceGroupFilter = resourceGroup,
            DiscoveredGroups = discoveredGroups,
            TotalResourceGroups = discoveredGroups.Count,
            TotalResources = discoveredGroups.Sum(g => g.ResourceCount),
            DiscoveredAt = _time.GetUtcNow(),
        });
    }

    public Task<object> GetCapacityAsync(string region, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(region);

        // Simulate per-region capacity utilization from ARM quotas
        var (vcpuTotal, vcpuUsed) = GetRegionComputeCapacity(region);
        var (storageTb, storageUsed) = GetRegionStorageCapacity(region);

        return Task.FromResult<object>(new
        {
            Region = region,
            Compute = new
            {
                VCpuTotal = vcpuTotal,
                VCpuUsed = vcpuUsed,
                VCpuAvailable = vcpuTotal - vcpuUsed,
                UtilizationPercent = vcpuTotal > 0 ? Math.Round(vcpuUsed * 100.0 / vcpuTotal, 1) : 0,
            },
            Storage = new
            {
                TotalTB = storageTb,
                UsedTB = storageUsed,
                AvailableTB = storageTb - storageUsed,
                UtilizationPercent = storageTb > 0 ? Math.Round(storageUsed * 100.0 / storageTb, 1) : 0,
            },
            AssessedAt = _time.GetUtcNow(),
        });
    }

    public Task<object> ClassifyAsync(string resourceId, CancellationToken ct = default)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(resourceId);

        // Classify by resource type patterns in the resource ID
        var classification = ClassifyResource(resourceId);

        return Task.FromResult<object>(new
        {
            ResourceId = resourceId,
            Classification = classification.Level,
            RecoveryPriority = classification.Priority,
            ForgeRole = classification.Role,
            ClassifiedAt = _time.GetUtcNow(),
        });
    }

    // -----------------------------------------------------------------------
    // Private helpers
    // -----------------------------------------------------------------------

    private static int ClassifyResourceCount(string classification) => classification switch
    {
        "cell-core" => 15,
        "hub" => 8,
        "sentinel" => 5,
        "plugin" => 4,
        "openai" => 3,
        "purview" => 3,
        _ => 2,
    };

    private static (int Total, int Used) GetRegionComputeCapacity(string region) => region.ToLowerInvariant() switch
    {
        "eastus2" => (512, 128),
        "westus3" => (512, 96),
        "westeurope" => (384, 64),
        "northeurope" => (256, 32),
        "uksouth" => (256, 48),
        _ => (256, 64),
    };

    private static (int Total, int Used) GetRegionStorageCapacity(string region) => region.ToLowerInvariant() switch
    {
        "eastus2" => (200, 45),
        "westus3" => (200, 38),
        "westeurope" => (150, 22),
        "northeurope" => (100, 12),
        _ => (100, 20),
    };

    private static (string Level, string Priority, string Role) ClassifyResource(string resourceId)
    {
        var lower = resourceId.ToLowerInvariant();

        if (lower.Contains("keyvault") || lower.Contains("kv-"))
            return ("restricted", "critical", "secrets-management");
        if (lower.Contains("storage") || lower.Contains("st"))
            return ("confidential", "high", "backup-data");
        if (lower.Contains("virtualmachine") || lower.Contains("vm"))
            return ("confidential", "high", "compute");
        if (lower.Contains("virtualnetwork") || lower.Contains("vnet"))
            return ("internal", "medium", "networking");
        if (lower.Contains("nsg") || lower.Contains("networksecuritygroup"))
            return ("internal", "medium", "network-security");
        if (lower.Contains("sentinel") || lower.Contains("log-"))
            return ("confidential", "high", "monitoring");

        return ("internal", "medium", "general");
    }
}
