using System.Collections.Frozen;

namespace Forge.ControlPlane.Models;

/// <summary>
/// The CELL sizes. The service, the <c>cell_create</c> tool, the GraphQL mutation and the pages all use exactly
/// these, so a tool description can't offer a size the service rejects.
/// </summary>
public static class CellSizes
{
    /// <summary>The default size.</summary>
    public const string Standard = "standard";

    /// <summary>Roughly twice a standard CELL.</summary>
    public const string Large = "large";

    /// <summary>The largest CELL.</summary>
    public const string XLarge = "xlarge";

    /// <summary>The sizes, comma-separated, for tool and parameter descriptions.</summary>
    public const string Names = Standard + ", " + Large + ", " + XLarge;

    private static readonly FrozenSet<string> Known =
        FrozenSet.ToFrozenSet([Standard, Large, XLarge], StringComparer.OrdinalIgnoreCase);

    /// <summary>The size's canonical lower-case name.</summary>
    /// <param name="size">The size as the caller wrote it; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the caller's parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value isn't one of the sizes.</exception>
    public static string Normalize(string size, string paramName = "size")
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(size, paramName);
        var trimmed = size.Trim();
        if (!Known.Contains(trimmed))
        {
            throw new ArgumentException($"Unknown CELL size '{size}'. Valid values: {Names}.", paramName);
        }

        return trimmed.ToLowerInvariant();
    }
}
