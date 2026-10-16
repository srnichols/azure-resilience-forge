using System.Collections.Frozen;

namespace Forge.ControlPlane.Models;

/// <summary>
/// The Azure regions a CELL can be placed in, and the region each one pairs with. The service, the <c>cell_*</c>
/// tools, the GraphQL mutations, the onboarding wizard and the demo data all use exactly these, so a tool
/// description can't offer a region the service rejects, and a region that isn't one of them can't be given
/// capacity.
/// </summary>
public static class CellRegions
{
    /// <summary>The regions, comma-separated, for tool and parameter descriptions.</summary>
    public const string Names =
        "eastus, eastus2, westus2, westus3, westeurope, northeurope, uksouth, ukwest, southeastasia, eastasia, australiaeast, australiasoutheast";

    /// <summary>The regions in the order a picker lists them.</summary>
    public static IReadOnlyList<string> All { get; } = Names.Split(", ");

    // Each region's capacity overflows to its pair, and a CELL fails over to a CELL in it.
    private static readonly FrozenDictionary<string, string> Pairs = new Dictionary<string, string>
    {
        ["eastus"] = "westus2",
        ["westus2"] = "eastus",
        ["eastus2"] = "westus3",
        ["westus3"] = "eastus2",
        ["westeurope"] = "northeurope",
        ["northeurope"] = "westeurope",
        ["uksouth"] = "ukwest",
        ["ukwest"] = "uksouth",
        ["southeastasia"] = "eastasia",
        ["eastasia"] = "southeastasia",
        ["australiaeast"] = "australiasoutheast",
        ["australiasoutheast"] = "australiaeast",
    }.ToFrozenDictionary(StringComparer.Ordinal);

    /// <summary>The region's canonical lower-case name.</summary>
    /// <param name="region">The region as the caller wrote it; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the caller's parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value isn't one of the regions.</exception>
    public static string Normalize(string region, string paramName = "region")
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(region, paramName);
        var normalized = region.Trim().ToLowerInvariant();
        if (!Pairs.ContainsKey(normalized))
        {
            throw new ArgumentException($"Unknown region '{region}'. Valid values: {Names}.", paramName);
        }

        return normalized;
    }

    /// <summary>The region a CELL's capacity overflows to, and fails over to.</summary>
    /// <exception cref="ArgumentException">The value isn't one of the regions.</exception>
    public static string PairOf(string region) => Pairs[Normalize(region)];
}
