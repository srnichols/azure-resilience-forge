using System.Collections.Frozen;

namespace Forge.ControlPlane.Models;

/// <summary>
/// How a primary CELL and its secondary relate (SPEC-018). The service records the mode on both CELLs, and the
/// GraphQL <c>pairCell</c> mutation accepts exactly these.
/// </summary>
public static class PairingModes
{
    /// <summary>A secondary kept warm, ready to take over.</summary>
    public const string WarmStandby = "warm-standby";

    /// <summary>A passive secondary that takes over on failover.</summary>
    public const string ActivePassive = "active-passive";

    /// <summary>An active secondary kept in sync with the primary.</summary>
    public const string ActiveSync = "active-sync";

    /// <summary>The modes, comma-separated, for tool and parameter descriptions.</summary>
    public const string Names = WarmStandby + ", " + ActivePassive + ", " + ActiveSync;

    private static readonly FrozenSet<string> Known =
        FrozenSet.ToFrozenSet([WarmStandby, ActivePassive, ActiveSync], StringComparer.OrdinalIgnoreCase);

    /// <summary>The mode's canonical lower-case name.</summary>
    /// <param name="pairingMode">The mode as the caller wrote it; any case, and surrounding spaces are ignored.</param>
    /// <param name="paramName">The name of the caller's parameter, for the exception.</param>
    /// <exception cref="ArgumentException">The value isn't one of the modes.</exception>
    public static string Normalize(string pairingMode, string paramName = "pairingMode")
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(pairingMode, paramName);
        var trimmed = pairingMode.Trim();
        if (!Known.Contains(trimmed))
        {
            throw new ArgumentException($"Unknown pairing mode '{pairingMode}'. Valid values: {Names}.", paramName);
        }

        return trimmed.ToLowerInvariant();
    }
}
