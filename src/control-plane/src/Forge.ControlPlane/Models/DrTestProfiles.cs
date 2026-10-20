using System.Collections.Frozen;

namespace Forge.ControlPlane.Models;

/// <summary>
/// The DR validation test profiles. The service, the <c>dr_*</c> tools, the GraphQL mutations and
/// <c>workflow_dr_drill</c> all accept exactly these, so a tool description can't offer a profile the
/// service rejects.
/// </summary>
public static class DrTestProfiles
{
    /// <summary>Deploy, restore, smoke test and chaos injection.</summary>
    public const string Full = "full";

    /// <summary>Deploy, restore and smoke test only.</summary>
    public const string Smoke = "smoke";

    /// <summary>A run focused on chaos injection.</summary>
    public const string Chaos = "chaos";

    /// <summary>The quickest run: no chaos injection.</summary>
    public const string Minimal = "minimal";

    /// <summary>The profiles, comma-separated, for tool and parameter descriptions.</summary>
    public const string Names = Full + ", " + Smoke + ", " + Chaos + ", " + Minimal;

    private static readonly FrozenSet<string> Known =
        FrozenSet.ToFrozenSet([Full, Smoke, Chaos, Minimal], StringComparer.OrdinalIgnoreCase);

    /// <summary>The profile's canonical lower-case name.</summary>
    /// <exception cref="ArgumentException">The value isn't one of the profiles.</exception>
    public static string Normalize(string testProfile)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(testProfile);
        if (!Known.Contains(testProfile))
        {
            throw new ArgumentException($"Invalid test profile: '{testProfile}'. Valid values: {Names}.", nameof(testProfile));
        }

        return testProfile.ToLowerInvariant();
    }

    /// <summary>Whether a run with this profile includes the chaos stage.</summary>
    public static bool IncludesChaos(string testProfile) => Normalize(testProfile) is Full or Chaos;
}
