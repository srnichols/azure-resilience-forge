namespace Forge.ControlPlane.Models;

/// <summary>
/// The sample backup partners the platform has a plugin for (fictional publishers), as the lower-case keys stored on a
/// plugin or a CELL. The plugin service validates against <see cref="All"/>, and the onboarding wizard, the demo data and
/// the default plugin of the onboarding workflow use the same keys, so a partner can't be offered that the service rejects.
/// </summary>
public static class PartnerKeys
{
    /// <summary>Litware, a fictional sample partner.</summary>
    public const string Litware = "litware";

    /// <summary>Tailspin, a fictional sample partner.</summary>
    public const string Tailspin = "tailspin";

    /// <summary>Proseware, a fictional sample partner.</summary>
    public const string Proseware = "proseware";

    /// <summary>Wingtip, a fictional sample partner.</summary>
    public const string Wingtip = "wingtip";

    /// <summary>The partner keys, comma-separated, for messages.</summary>
    public const string Names = Litware + ", " + Tailspin + ", " + Proseware + ", " + Wingtip;

    /// <summary>Every partner key, in the order the onboarding wizard lists them.</summary>
    public static IReadOnlyList<string> All { get; } = [Litware, Tailspin, Proseware, Wingtip];
}
